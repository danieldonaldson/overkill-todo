// -*- mode: Bluespec; -*-
//
// Loads beside the lists queue (OT-013 design D7, D13): one tab of
// apps/web/src/lib/lists/engine.ts with two lists and the overview
// (`GET /lists`), its saves going out one at a time, and other tabs changing
// the lists meanwhile. models/list_queue.qnt covers versions, conflicts and
// accounts; this model covers when a load's answer is used, dropped or
// repeated:
//
//   - a newer load of a list replaces an older one, whose answer is dropped
//     and not repeated
//   - a save to the list sent, answered or in flight since the load started
//     makes its answer stale: dropped, and loaded again once no save to the
//     list is queued (flushReloads); the overview follows the same rule across
//     all lists
//   - loads and saves are counted apart (one counter made overlapping loads
//     repeat each other without end)
//   - a failed load, or a save with an unknown outcome, is fetched again on
//     retry(): after any answered save, and on `online` or focus, until a load
//     of it succeeds
//   - the overview's count of a list comes from its loaded todos with the
//     queue applied, unless `GET /lists` answered later and nothing is queued
//     for it
//
// A save adds a todo to a list (refused at MAX_TODOS: a limit); its contents
// here are the list's todo count. Steps:
//
//   Member   add (to list 1 or 2), open (the panel loads a list), overview
//            (the panel loads the overview)
//   request  apply (at the server, at any time after it was sent), answer,
//            timeOut (the first repeats with the same key, the second is an
//            unknown outcome)
//   load     read (at the server), answer, fail
//   browser  retry (online or focus)
//   others   external (another tab adds or deletes a todo)
//
// Sends and the reloads flushReloads starts happen inside the step that makes
// them due, as in the engine.
//
// Bounds: two lists with 1 todo each to start, MAX_TODOS = 3, 4 additions,
// 8 requests, 7 loads, 3 changes by other tabs.
//
// Checks (scripts/models.sh; measured 2026-11-27 on the developer machine):
// random simulation, every invariant over 100,000 traces of 30 steps, about
// 10 s; each broken variant fails within seconds. Not Apalache (design D13).
module list_loads {
  // ── Broken variants (scripts/models.sh) ─────────────────────────────────
  const APPLY_STALE_LOAD: bool          // a load overlapping a save is used anyway
  const SHARED_LOAD_SAVE_COUNTER: bool  // loads and saves share one counter

  pure val LISTS = Set(1, 2)
  pure val OVERVIEW = 0                 // the overview, where a list number is expected
  pure val MAX_TODOS = 3
  pure val MAX_ADDS = 4
  pure val MAX_REQUESTS = 8
  pure val MAX_LOADS = 7
  pure val MAX_EXTERNAL = 3

  type Detail = { present: bool, status: str, loaded: bool, refreshFailed: bool, count: int,
                  knownAt: int }
  type Req = { list: int, uid: int, status: str, attempt: int, kind: str, count: int,
               // Ghost: this tab's epoch... there is one; the tab still waits for it.
               awaited: bool }
  // `what`: a list, or OVERVIEW. `counts`: what the server read (the overview
  // reads both lists).
  type Load = { what: int, seq: int, saves: int, status: str, kind: str, counts: int -> int,
                // Ghosts: a save to what it reads was sent, answered or in flight
                // since it started; the server changed what it read since.
                overlapped: bool, changedAfter: bool, auto: bool }
  type Tab = {
    q: List[{ list: int, uid: int }], request: int, attempt: int,
    details: int -> Detail, lists: int -> int, listsLoaded: bool, listsStatus: str,
    clock: int, listsKnownAt: int,
    listsLoad: int, listsSaves: int, listLoads: int -> int, listSaves: int -> int,
    inFlight: int -> int, savesInFlight: int,
    reloads: Set[int], recovery: Set[int],
  }
  type Act = { kind: str, index: int }
  type State = {
    server: int -> int, tab: Tab, requests: List[Req], loads: List[Load],
    nextUid: int, adds: int, external: int,
    // Ghosts. `fresh`: what the tab holds for a list (its todos, or the
    // overview's row) has seen every change since; `reasons`: automatic loads
    // owed (a real overlap, a failure); `autoLoads`: those started.
    freshDetail: int -> bool, freshRow: int -> bool,
    reasons: int -> int, autoLoads: int -> int,
    staleApplied: bool, crossList: bool,
    act: Act,
  }

  var s: State

  pure val NO_DETAIL: Detail = { present: false, status: "idle", loaded: false,
                                 refreshFailed: false, count: 0, knownAt: 0 }
  pure val ZERO: int -> int = Set(0, 1, 2).mapBy(_ => 0)
  pure val ALL: Set[int] = Set(0, 1, 2)

  // ── Views ───────────────────────────────────────────────────────────────

  pure def queuedFor(me: Tab, l: int): int = me.q.select(x => x.list == l).length()

  // The todos on screen for an open list: the confirmed ones with the queue.
  pure def shownCount(me: Tab, l: int): int = me.details.get(l).count + queuedFor(me, l)

  // listsView: a loaded list's count comes from its todos with the queue
  // applied, unless the overview answered later and nothing is queued for it.
  pure def usesDetail(me: Tab, l: int): bool = {
    val d = me.details.get(l)
    d.loaded and (queuedFor(me, l) > 0 or d.knownAt >= me.listsKnownAt)
  }
  pure def overviewCount(me: Tab, l: int): int =
    if (usesDetail(me, l)) shownCount(me, l) else me.lists.get(l)

  // ── Counters (countSave; loads count apart unless the variant) ──────────

  pure def countSave(me: Tab, l: int): Tab =
    me.with("listsSaves", me.listsSaves + 1)
      .with("listSaves", me.listSaves.set(l, me.listSaves.get(l) + 1))

  // A save to `l` marks every load in flight that reads it.
  pure def overlap(loads: List[Load], l: int): List[Load] =
    loads.foldl(List(), (acc, x) => acc.append(
      if (x.status != "answered" and (x.what == OVERVIEW or x.what == l))
        x.with("overlapped", true) else x))

  // ── Loads ───────────────────────────────────────────────────────────────

  pure def startLoad(st: State, what: int, auto: bool): State = {
    val me = st.tab
    val shared = SHARED_LOAD_SAVE_COUNTER
    val seq = if (what == OVERVIEW) me.listsLoad + 1 else me.listLoads.get(what) + 1
    // With one counter a load is counted like a save, and captures it after.
    val me1 =
      if (what == OVERVIEW)
        if (shared) me.with("listsLoad", seq).with("listsSaves", me.listsSaves + 1)
        else me.with("listsLoad", seq)
      else {
        val m = me.with("listLoads", me.listLoads.set(what, seq))
        val m2 = if (shared) m.with("listSaves", m.listSaves.set(what, m.listSaves.get(what) + 1))
          else m
        if (m2.details.get(what).loaded) m2 else m2.with("details", m2.details.set(what,
          NO_DETAIL.with("present", true).with("status", "loading")))
      }
    val saves = if (what == OVERVIEW) me1.listsSaves else me1.listSaves.get(what)
    val busy = if (what == OVERVIEW) me.savesInFlight > 0 else me.inFlight.get(what) > 0
    val me2 = if (what == OVERVIEW) me1.with("listsStatus", if (me1.listsLoaded) "ready" else "loading")
      else me1
    st.with("tab", me2)
      .with("loads", st.loads.append({ what: what, seq: seq, saves: saves, status: "sent",
        kind: "none", counts: ZERO, overlapped: busy, changedAfter: false, auto: auto }))
      .with("autoLoads", if (auto) st.autoLoads.set(what, st.autoLoads.get(what) + 1)
        else st.autoLoads)
  }

  // flushReloads: nothing while a save is in flight; the overview once the
  // queue is empty; a list once nothing is queued for it.
  pure def flush(st: State): State = {
    val me = st.tab
    if (me.savesInFlight > 0) st
    else {
      val st1 =
        if (me.reloads.contains(OVERVIEW) and me.q.length() == 0)
          startLoad(st.with("tab", me.with("reloads", me.reloads.exclude(Set(OVERVIEW)))),
            OVERVIEW, true)
        else st
      LISTS.fold(st1, (acc, l) =>
        if (acc.tab.reloads.contains(l) and queuedFor(acc.tab, l) == 0)
          startLoad(acc.with("tab", acc.tab.with("reloads", acc.tab.reloads.exclude(Set(l)))),
            l, true)
        else acc)
    }
  }

  // retry(): whatever failed or has an unknown outcome is fetched again; each
  // is a reason for one automatic load.
  pure def retryLoads(st: State): State = {
    val me = st.tab
    val due = me.recovery.exclude(me.reloads)
    flush(st.with("tab", me.with("reloads", me.reloads.union(me.recovery)))
      .with("reasons", ALL.mapBy(x => st.reasons.get(x) + if (due.contains(x)) 1 else 0)))
  }

  // ── Saves ───────────────────────────────────────────────────────────────

  pure def launch(st: State, attempt: int): State = {
    val me = st.tab
    val save = me.q.head()
    val l = save.list
    val counted = attempt == 1
    val me1 = if (counted) countSave(me, l).with("savesInFlight", me.savesInFlight + 1)
      .with("inFlight", me.inFlight.set(l, me.inFlight.get(l) + 1)) else me
    st.with("requests", st.requests.append({ list: l, uid: save.uid, status: "sent",
        attempt: attempt, kind: "none", count: 0, awaited: true }))
      .with("tab", me1.with("request", st.requests.length()).with("attempt", attempt))
      .with("loads", if (counted) overlap(st.loads, l) else st.loads)
  }

  pure def drain(st: State): State =
    if (st.tab.request == -1 and st.tab.q.length() > 0) launch(st, 1) else st

  // The drain loop after a save: counted again, off the queue, the answer
  // applied, then retry() or flushReloads, then the next save.
  pure def settle(st: State, kind: str, r: Req): State = {
    val me = st.tab
    val l = me.q.head().list
    val me1 = countSave(me, l).with("q", me.q.tail()).with("request", -1).with("attempt", 0)
      .with("savesInFlight", me.savesInFlight - 1)
      .with("inFlight", me.inFlight.set(l, me.inFlight.get(l) - 1))
    val d = me1.details.get(l)
    val clock = me1.clock + 1
    val me2 =
      if (kind == "ok" and d.present)
        me1.with("clock", clock).with("details", me1.details.set(l,
          d.with("count", d.count + 1).with("knownAt", clock)))
      else if (kind == "unknown")
        me1.with("recovery", me1.recovery.union(Set(l))).with("reloads", me1.reloads.union(Set(l)))
      else me1
    val st1 = st.with("tab", me2).with("loads", overlap(st.loads, l))
      // An unknown outcome is a reason to load the list again.
      .with("reasons", if (kind == "unknown" and not(me1.reloads.contains(l)))
        st.reasons.set(l, st.reasons.get(l) + 1) else st.reasons)
      // Its own answered save moves the list's todos on, not the overview's row.
      .with("freshRow", if (kind == "ok") st.freshRow.set(l, false) else st.freshRow)
    drain(if (kind == "unknown") flush(st1) else retryLoads(st1))
  }

  // ── Steps ───────────────────────────────────────────────────────────────

  pure def act(kind: str, index: int): Act = { kind: kind, index: index }
  pure def bounded(st: State): bool =
    st.requests.length() <= MAX_REQUESTS and st.loads.length() <= MAX_LOADS
  action go(st: State): bool = all { bounded(st), s' = st }

  action add(l: int): bool = all {
    s.adds < MAX_ADDS,
    s.tab.details.get(l).loaded,
    go(drain(s.with("tab", s.tab.with("q", s.tab.q.append({ list: l, uid: s.nextUid }))))
      .with("nextUid", s.nextUid + 1).with("adds", s.adds + 1).with("act", act("add", l))),
  }

  action open(what: int): bool = go(startLoad(s, what, false).with("act", act("open", what)))

  action retry: bool = all {
    s.tab.recovery.size() > 0,
    go(retryLoads(s).with("act", act("retry", 0))),
  }

  // Another tab adds a todo to a list, or deletes one.
  action external(l: int, delta: int): bool = {
    val n = s.server.get(l) + delta
    all {
      s.external < MAX_EXTERNAL,
      n >= 0, n <= MAX_TODOS,
      go(s.with("server", s.server.set(l, n)).with("external", s.external + 1)
        .with("freshDetail", s.freshDetail.set(l, false)).with("freshRow", s.freshRow.set(l, false))
        .with("loads", s.loads.foldl(List(), (acc, x) => acc.append(
          if (x.status == "read" and (x.what == l or x.what == OVERVIEW))
            x.with("changedAfter", true) else x)))
        .with("act", act("external", l))),
    }
  }

  action apply(r: int): bool = {
    val req = s.requests[r]
    val n = s.server.get(req.list)
    // The same key twice stores one row (list_queue checks that): here the
    // repeat of an applied addition changes nothing.
    val repeat = s.requests.indices().exists(i => i != r and s.requests[i].uid == req.uid and
      s.requests[i].status != "sent" and s.requests[i].kind == "ok")
    val ok = repeat or n < MAX_TODOS
    val changes = ok and not(repeat)
    val waiting = s.tab.request != -1 and s.requests[s.tab.request].uid == req.uid
    all {
      req.status == "sent",
      go(s.with("server", if (changes) s.server.set(req.list, n + 1) else s.server)
        .with("requests", s.requests.replaceAt(r, req.with("status", "applied")
          .with("kind", if (ok) "ok" else "limit")))
        // A late one (the tab gave up on it) is a change the tab hasn't seen.
        .with("freshDetail", if (changes and not(waiting))
          s.freshDetail.set(req.list, false) else s.freshDetail)
        .with("freshRow", if (changes) s.freshRow.set(req.list, false) else s.freshRow)
        .with("loads", if (not(changes)) s.loads else s.loads.foldl(List(), (acc, x) => acc.append(
          if (x.status == "read" and (x.what == req.list or x.what == OVERVIEW))
            x.with("changedAfter", true) else x)))
        .with("act", act("apply", r))),
    }
  }

  action answer: bool = {
    val r = s.tab.request
    val req = s.requests[r]
    all {
      r != -1,
      req.status == "applied",
      go(settle(s.with("requests", s.requests.replaceAt(r, req.with("status", "answered"))),
        req.kind, req).with("act", act("answer", r))),
    }
  }

  action timeOut: bool = {
    val r = s.tab.request
    all {
      r != -1,
      s.requests[r].status != "answered",
      go((if (s.tab.attempt == 1) launch(s.with("tab", s.tab.with("request", -1)), 2)
          else settle(s, "unknown", s.requests[r])).with("act", act("timeOut", r))),
    }
  }

  action loadRead(l: int): bool = {
    val ld = s.loads[l]
    all {
      ld.status == "sent",
      go(s.with("loads", s.loads.replaceAt(l, ld.with("status", "read").with("kind", "ok")
          .with("counts", ZERO.set(1, s.server.get(1)).set(2, s.server.get(2)))))
        .with("act", act("loadRead", l))),
    }
  }

  // loadLists / loadList after the answer (or a failure).
  pure def loaded(st: State, l: int, failed: bool): State = {
    val ld = st.loads[l]
    val me = st.tab
    val what = ld.what
    val st0 = st.with("loads", st.loads.replaceAt(l, ld.with("status", "answered")))
    val current = if (what == OVERVIEW) me.listsLoad else me.listLoads.get(what)
    val saves = if (what == OVERVIEW) me.listsSaves else me.listSaves.get(what)
    val busy = if (what == OVERVIEW) me.savesInFlight > 0 else me.inFlight.get(what) > 0
    // dropped(): a newer load replaced it; or a save made it stale, so it is
    // loaded again later. With one counter the two can't be told apart.
    val replaced = if (SHARED_LOAD_SAVE_COUNTER) false else ld.seq != current
    val stale = not(APPLY_STALE_LOAD) and (ld.saves != saves or busy)
    if (replaced) flush(st0)
    else if (stale)
      flush(st0.with("tab", me.with("reloads", me.reloads.union(Set(what))))
        // A real overlap owes one reload; one that only looks stale doesn't.
        .with("reasons", if (ld.overlapped and not(me.reloads.contains(what)))
          st.reasons.set(what, st.reasons.get(what) + 1) else st.reasons))
    else {
      val clock = me.clock + 1
      val me1 =
        if (what == OVERVIEW)
          if (failed) me.with("listsStatus", "error").with("recovery", me.recovery.union(Set(OVERVIEW)))
          else me.with("lists", ld.counts).with("listsLoaded", true).with("listsKnownAt", clock)
            .with("clock", clock).with("listsStatus", "ready")
            .with("recovery", me.recovery.exclude(Set(OVERVIEW)))
        else {
          val d = me.details.get(what)
          if (failed) me.with("recovery", me.recovery.union(Set(what))).with("details",
            me.details.set(what, if (d.loaded) d.with("refreshFailed", true)
              else NO_DETAIL.with("present", true).with("status", "error")))
          // putList: the overview's row for the list too.
          else me.with("lists", me.lists.set(what, ld.counts.get(what))).with("clock", clock)
            .with("details", me.details.set(what, { present: true, status: "ready", loaded: true,
              refreshFailed: false, count: ld.counts.get(what), knownAt: clock }))
            .with("recovery", me.recovery.exclude(Set(what)))
        }
      // The tab's other lists: unchanged by this answer.
      val others = LISTS.exclude(Set(what))
      val crossed = others.exists(x => me1.details.get(x) != me.details.get(x))
      val fresh = not(failed) and not(ld.changedAfter)
      val st1 = st0.with("tab", me1)
        .with("staleApplied", st.staleApplied or (not(failed) and ld.overlapped))
        .with("crossList", st.crossList or crossed)
        .with("freshDetail", if (failed or what == OVERVIEW) st.freshDetail
          else st.freshDetail.set(what, fresh))
        .with("freshRow", if (failed) st.freshRow
          else if (what == OVERVIEW) LISTS.fold(st.freshRow, (m, x) => m.set(x, not(ld.changedAfter)))
          else st.freshRow.set(what, fresh))
      flush(st1)
    }
  }

  action loadAnswer(l: int): bool = all {
    s.loads[l].status == "read",
    go(loaded(s, l, false).with("act", act("loadAnswer", l))),
  }

  action loadFail(l: int): bool = all {
    s.loads[l].status != "answered",
    go(loaded(s, l, true).with("act", act("loadFail", l))),
  }

  action init = {
    val detail = { present: true, status: "ready", loaded: true, refreshFailed: false,
                   count: 1, knownAt: 1 }
    s' = {
      server: ZERO.set(1, 1).set(2, 1),
      tab: { q: List(), request: -1, attempt: 0,
             details: ALL.mapBy(_ => NO_DETAIL).set(1, detail),
             lists: ZERO.set(1, 1).set(2, 1), listsLoaded: true, listsStatus: "ready",
             clock: 1, listsKnownAt: 1,
             listsLoad: 0, listsSaves: 0, listLoads: ZERO, listSaves: ZERO,
             inFlight: ZERO, savesInFlight: 0, reloads: Set(), recovery: Set() },
      requests: List(), loads: List(), nextUid: 1, adds: 0, external: 0,
      freshDetail: ALL.mapBy(_ => true), freshRow: ALL.mapBy(_ => true),
      reasons: ZERO, autoLoads: ZERO, staleApplied: false, crossList: false,
      act: act("init", 0),
    }
  }

  action step = {
    val sent = s.loads.indices().filter(i => s.loads[i].status == "sent")
    val read = s.loads.indices().filter(i => s.loads[i].status == "read")
    any {
      all { nondet l = LISTS.oneOf() add(l) },
      all { nondet what = ALL.oneOf() open(what) },
      retry, answer, timeOut,
      all { nondet l = LISTS.oneOf() nondet d = Set(-1, 1).oneOf() external(l, d) },
      all { s.requests.length() > 0,
        nondet r = s.requests.indices().filter(i => s.requests[i].status == "sent").oneOf()
        apply(r) },
      all { sent.size() > 0, nondet l = sent.oneOf() loadRead(l) },
      all { read.size() > 0, nondet l = read.oneOf() loadAnswer(l) },
      all { sent.union(read).size() > 0, nondet l = sent.union(read).oneOf() loadFail(l) },
    }
  }

  // ── Invariants ──────────────────────────────────────────────────────────

  // D7: a load overlapping a save of what it reads is never used.
  val staleLoadIsDropped = not(s.staleApplied)

  // D7: overlapping loads don't repeat each other: every load the engine
  // starts by itself is owed (a real overlap, a failure, an unknown outcome).
  // The bound on reloads, per list and for the overview.
  val reloadsAreOwed = ALL.forall(x => s.autoLoads.get(x) <= s.reasons.get(x))

  // D7: an answer affects only the list it names.
  val answersStayWithTheirList = not(s.crossList)

  // Nothing left to do: no save queued or in flight, no load in flight, no
  // reload or recovery due.
  val quiet = and {
    s.tab.q.length() == 0, s.tab.request == -1, s.tab.reloads == Set(), s.tab.recovery == Set(),
    s.loads.indices().forall(i => s.loads[i].status == "answered"),
  }

  // Convergence (D13): when quiet, an open list that has seen every change
  // shows the server's todos, and the overview's count of a list is right
  // when the value it uses has seen every change.
  val quietTabMatchesTheServer = quiet implies LISTS.forall(l => and {
    (s.tab.details.get(l).loaded and s.freshDetail.get(l)) implies
      shownCount(s.tab, l) == s.server.get(l),
    (s.tab.listsLoaded and (if (usesDetail(s.tab, l)) s.freshDetail.get(l) else s.freshRow.get(l)))
      implies overviewCount(s.tab, l) == s.server.get(l),
  })

  val safety = and {
    staleLoadIsDropped, reloadsAreOwed, answersStayWithTheirList, quietTabMatchesTheServer,
  }

  // ── Witnesses: each must be reachable ───────────────────────────────────

  val noDroppedLoad = not(s.act.kind == "loadAnswer" and s.tab.reloads.size() > 0)
  val noReload = ALL.forall(x => s.autoLoads.get(x) == 0)
  val noRecovery = s.tab.recovery == Set()
  val noLimit = s.requests.indices().forall(i => s.requests[i].kind != "limit")
  val noQuietOverview = not(quiet and s.tab.listsLoaded and s.freshRow.get(2) and
    s.freshRow.get(1) and s.external > 0)
}

// The code as it stands.
module loads {
  import list_loads(APPLY_STALE_LOAD = false, SHARED_LOAD_SAVE_COUNTER = false).*
}

// A load overlapping a save of its list is used anyway.
module apply_stale_load {
  import list_loads(APPLY_STALE_LOAD = true, SHARED_LOAD_SAVE_COUNTER = false).*
}

// Loads and saves share one counter, as first built.
module shared_load_save_counter {
  import list_loads(APPLY_STALE_LOAD = false, SHARED_LOAD_SAVE_COUNTER = true).*
}

// -*- mode: Bluespec; -*-
//
// The lists client queue (OT-013 design D7, D13): two browser tabs editing one
// list through apps/web/src/lib/lists/engine.ts and the account check in
// apps/web/src/lib/auth/session.svelte.ts, against a server that follows D4-D6
// (apps/web/src/lib/lists/memory-server.ts, itself replayed against
// models/list_writes.qnt).
//
// The whole state is one variable, `s`, so a trace step is one record. Each
// step is one of:
//
//   Member   add, mark, rename (startDraft, submitDraft, cancelDraft), delete,
//            move, renameList (startListDraft, submitDraft), deleteList, open
//            (the panel loads the list: on opening it, or after an account
//            switch)
//   request  apply (at the server, at any time after it was sent: also after a
//            timeout, a retry, a refetch or a reset), answer, timeOut (the
//            first repeats with the same key or version; the second is an
//            unknown outcome)
//   load     loadRead (at the server), loadAnswer, loadFail (a network failure
//            or timeout)
//   browser  retry (online or focus), check (the account check: before a save
//            when another account was confirmed in some tab, or on the storage
//            event), signIn (another window signs in as account 1 or 2, or
//            signs out: 0)
//
// Sends are not steps of their own: the engine calls the API synchronously
// when a save is queued with none in flight, and when the previous save is
// answered (the drain loop), so `launch` runs inside those steps. Likewise a
// reload starts inside the step that makes it due (flushReloads). A request
// whose tab's confirmed account isn't its own waits for `check` before it
// reaches the network ("checking").
//
// Accounts: only account 1 has the list. Account 2 gets 404 for it, and a
// signed-out cookie (0) ends the session: the HTTP client calls sessionEnded(),
// which resets the store before the engine sees the answer, and the tab leaves
// for the sign-in page.
//
// Bounds: two tabs, one list, todo IDs 1 to 5 with MAX_TODOS = 3 (the real
// limit is 1,000), two additions, titles and names 0 to 3 (3 is invalid: the
// server answers 400), queues of 3, 8 requests, 5 loads, 2 sign-ins. Six
// initial states: two open todos; two open and one done (the list is full);
// three open; each also with tab 2 having ticked and then renamed todo 1
// since tab 1 loaded it.
//
// A save to another list (`elsewhere`) shares the queue but isn't a save to
// this list: only behind one can a load of this list land while its edits are
// queued.
//
// Checks (scripts/models.sh; measured 2026-11-27 on the developer machine):
// random simulation (`quint run`) is the gate, every invariant over 100,000
// traces of 30 steps, about 40 s; each broken variant must fail within 200,000
// and fails within seconds. Not Apalache: it refuses lists whose length isn't
// constant (design D13).
//
// Traces are replayed through ListsEngine and MemoryListsServer by
// apps/web/src/lib/lists/client-model.replay.ts (`just models`).
module list_queue {
  // ── Broken variants: each must fail an invariant (scripts/models.sh) ────
  const REFETCH_ADVANCES_QUEUE: bool  // a load moves queued edits to its versions
  const REFETCH_ADVANCES_DRAFT: bool  // a load moves an open rename to its version
  const SEND_STALE_VERSION: bool      // send the version queued, ignoring rebases
  const APPLY_UNMATCHED_VERSION: bool // rebase on a success at any version, not only n + 1
  const NO_REBASE: bool               // a save never moves later edits on
  const RETRY_NEW_KEY: bool           // the repeat of an addition uses a new key
  const RETRY_AFTER_RESET: bool       // the repeat is sent even after a reset
  const KEEP_DEPENDENTS: bool         // a failure drops only the failed save
  const DROP_TEXT: bool               // a failure offers only the failed save's text
  const IGNORE_404: bool              // a todo's 404 leaves it on screen
  const IGNORE_MOVE_MISMATCH: bool    // a move answer naming other todos is applied as is

  pure val TABS = Set(1, 2)
  pure val LIST = 0                   // the list's item number; todos are 1 to 5
  pure val ELSEWHERE = -100           // the item number of saves to another list
  pure val TODO_IDS = 1.to(5)
  pure val MAX_TODOS = 3
  pure val MAX_KEYS = 2               // additions per trace
  pure val ALL_KEYS = 0.to(2 * MAX_KEYS) // 0: none; the broken retry uses key + MAX_KEYS
  pure val TITLES = Set(0, 1, 2, 3)
  pure val INVALID = 3
  pure val MAX_QUEUE = 3
  pure val MAX_REQUESTS = 8
  pure val MAX_LOADS = 5
  pure val MAX_SIGN_INS = 2

  // ── Types ───────────────────────────────────────────────────────────────

  type STodo = { exists: bool, used: bool, title: int, done: bool, version: int, origin: int }
  type SList = { exists: bool, name: int, version: int }
  type Server = { list: SList, todos: int -> STodo, open: List[int], done: List[int],
                  keys: int -> int }

  // A todo on screen: `id` 0 while it is being added, `key` 0 if this tab
  // didn't add it.
  type Entry = { id: int, key: int, title: int, version: int, done: bool, pending: bool }
  type Ref = { todo: int, key: int }
  // `version`: the version on screen when the Member acted, moved on by this
  // tab's saves. Ghosts: `queued` (that version before any move on), `seen`
  // (the confirmed version then), `text` (names a typed text), `uid`.
  type Op = { kind: str, todo: int, key: int, version: int, queued: int, title: int,
              done: bool, count: int, above: List[Ref], below: List[Ref],
              seen: int, text: int, uid: int, refreshed: bool }
  type Row = { present: bool, name: int, version: int }
  type Detail = { present: bool, status: str, loaded: bool, refreshFailed: bool,
                  todos: List[Entry] }
  type Draft = { open: bool, kind: str, todo: int, key: int, version: int, before: int,
                 seen: int }
  type Tab = { account: int, epoch: int, left: bool, opened: bool,
               row: Row, detail: Detail, q: List[Op], request: int, attempt: int,
               draft: Draft, idByKey: int -> int,
               loadSeq: int, saves: int, inFlight: int, reload: bool, recovery: bool,
               // Ghosts: another tab's change (or a late one of this tab's) was
               // stored since this tab's last load; a move answer named other
               // todos since then.
               others: bool, mismatch: bool, dataEpoch: int }

  type TodoAns = { id: int, title: int, version: int, done: bool }
  type ListAns = { name: int, version: int, count: int }
  type Ans = { kind: str, code: str, todo: TodoAns, list: ListAns, order: List[int] }
  // What was sent: the operation with IDs filled in. `made`: ghost, the
  // version this request made, or found made as it asked.
  type Req = { tab: int, epoch: int, account: int, status: str, attempt: int,
               kind: str, todo: int, key: int, version: int, title: int, done: bool,
               count: int, above: List[int], below: List[int],
               uid: int, seen: int, text: int, answer: Ans, made: int, refreshed: bool,
               // Ghost: the tab's epoch when this request went out.
               sentIn: int }
  type Load = { tab: int, epoch: int, account: int, seq: int, saves: int, status: str,
                kind: str, row: Row, todos: List[Entry], changedAfter: bool }

  type Hist = { itm: int, version: int, title: int, done: bool }
  type Own = { tab: int, itm: int, version: int }
  // The answer or timeout this step handled, for the invariants about it.
  type Last = { tab: int, kind: str, opKind: str, itm: int, code: str, notices: int,
                text: Set[int], droppedOthers: bool, declined: bool }
  // What this step was, for the replay.
  type Act = { kind: str, tab: int, index: int, title: int, account: int }

  type State = {
    server: Server, cookie: int, confirmed: int, signIns: int,
    tabs: int -> Tab, requests: List[Req], loads: List[Load],
    nextKey: int, nextText: int, nextUid: int,
    // Ghosts: what each version held; versions a tab made (`own`, also late
    // ones) and those it was answered about (`known`); typed texts.
    history: Set[Hist], own: Set[Own], known: Set[Own],
    submitted: Set[int], saved: Set[int], offered: Set[int], discarded: Set[int],
    overwrote: bool, selfConflict: bool,
    last: Last, act: Act,
    // Ghost, for the replay: each tab's screen (viewTodos, viewRow).
    views: int -> { todos: List[Entry], row: Row },
  }

  var s: State

  // ── Helpers ─────────────────────────────────────────────────────────────

  pure val NO_ANS: Ans = { kind: "none", code: "",
    todo: { id: 0, title: 0, version: 0, done: false },
    list: { name: 0, version: 0, count: 0 }, order: List() }
  pure val NO_DRAFT: Draft = { open: false, kind: "", todo: 0, key: 0, version: 0, before: 0,
                               seen: 0 }
  pure val NO_ROW: Row = { present: false, name: 0, version: 0 }
  pure val NO_DETAIL: Detail = { present: false, status: "idle", loaded: false,
                                 refreshFailed: false, todos: List() }
  pure val NO_LAST: Last = { tab: 0, kind: "none", opKind: "", itm: 0, code: "", notices: 0,
                             text: Set(), droppedOthers: false, declined: false }
  pure val NO_KEYS: int -> int = ALL_KEYS.mapBy(_ => 0)

  pure def insertAt(l: List[Entry], i: int, e: Entry): List[Entry] =
    l.slice(0, i).append(e).concat(l.slice(i, l.length()))
  pure def removeAt(l: List[Entry], i: int): List[Entry] =
    l.slice(0, i).concat(l.slice(i + 1, l.length()))
  pure def firstWhere(l: List[Entry], p: (Entry) => bool): int =
    range(0, l.length()).foldl(-1, (f, i) => if (f == -1 and p(l[i])) i else f)
  pure def has(l: List[int], x: int): bool = l.foldl(false, (f, y) => f or y == x)
  pure def without(l: List[int], x: int): List[int] = l.select(y => y != x)
  pure def reversed(l: List[Ref]): List[Ref] = l.foldl(List(), (acc, x) => List(x).concat(acc))

  pure def matches(e: Entry, id: int, key: int): bool =
    (id != 0 and e.id == id) or (key != 0 and e.key == key)

  // insertTodo: open todos, then done ones newest first. An added or unticked
  // todo goes last among the open ones, a ticked one first among the done.
  pure def insertTodo(l: List[Entry], e: Entry): List[Entry] = {
    val at = firstWhere(l, x => x.done)
    insertAt(l, if (at == -1) l.length() else at, e)
  }
  pure def removeTodo(l: List[Entry], id: int, key: int): List[Entry] = {
    val i = firstWhere(l, x => matches(x, id, key))
    if (i == -1) l else removeAt(l, i)
  }
  // putTodo: the server's answer for a todo, moved only if its state changed.
  pure def putTodo(l: List[Entry], e: Entry): List[Entry] = {
    val i = firstWhere(l, x => x.id == e.id)
    if (i != -1 and l[i].done == e.done) l.replaceAt(i, e)
    else insertTodo(if (i == -1) l else removeAt(l, i), e)
  }

  // The engine's keyById, kept beside idByKey.
  pure def keyOf(me: Tab, id: int): int =
    ALL_KEYS.fold(0, (k0, k) => if (k != 0 and id != 0 and me.idByKey.get(k) == id) k else k0)
  pure def idOf(me: Tab, todo: int, key: int): int =
    if (todo != 0) todo else me.idByKey.get(key)

  // itemKey: one name per itm, whether or not it had an ID when queued.
  pure def itemOf(me: Tab, kind: str, todo: int, key: int): int =
    if (kind == "renameList" or kind == "deleteList") LIST
    else {
      val id = idOf(me, todo, key)
      if (id != 0) id else -key
    }
  pure def opItem(me: Tab, op: Op): int =
    if (op.kind == "elsewhere") ELSEWHERE else itemOf(me, op.kind, op.todo, op.key)
  pure def hasVersion(kind: str): bool = kind != "add" and kind != "move" and kind != "elsewhere"
  // A save to this list, not to another one.
  pure def ours(op: Op): bool = op.kind != "elsewhere"
  // dropListOperations: the list's saves leave the queue, other lists' stay.
  pure def elsewhereOnly(q: List[Op]): List[Op] = q.select(o => not(ours(o)))
  pure def hasText(op: Op): bool = op.text != 0
  pure def texts(ops: List[Op]): Set[int] =
    ops.foldl(Set(), (acc, o) => if (hasText(o)) acc.union(Set(o.text)) else acc)

  pure def entryOf(t: TodoAns, key: int): Entry =
    { id: t.id, key: key, title: t.title, version: t.version, done: t.done, pending: false }

  // ── The engine's view (applyQueueToTodos) ───────────────────────────────

  pure def applyMove(me: Tab, op: Op, todos: List[Entry]): List[Entry] = {
    val from = firstWhere(todos, e => not(e.done) and matches(e, idOf(me, op.todo, op.key), op.key))
    if (from == -1) todos
    else {
      val moved = todos[from]
      val rest = removeAt(todos, from)
      pure def first(refs: List[Ref]): int = refs.foldl(-1, (f, r) =>
        if (f != -1) f
        else firstWhere(rest, e => not(e.done) and matches(e, idOf(me, r.todo, r.key), r.key)))
      val above = first(op.above)
      val below = first(op.below)
      if (op.above.length() == 0) insertAt(rest, 0, moved)
      else if (above != -1) insertAt(rest, above + 1, moved)
      else if (below != -1) insertAt(rest, below, moved)
      else insertTodo(rest, moved)
    }
  }

  pure def applyOp(me: Tab, todos: List[Entry], op: Op): List[Entry] = {
    val id = idOf(me, op.todo, op.key)
    val i = firstWhere(todos, e => matches(e, id, op.key))
    if (op.kind == "add")
      insertTodo(todos, { id: 0, key: op.key, title: op.title, version: 1, done: false,
                          pending: true })
    else if (op.kind == "rename")
      if (i == -1) todos else todos.replaceAt(i, todos[i].with("title", op.title)
        .with("version", op.version))
    else if (op.kind == "delete") removeTodo(todos, id, op.key)
    else if (op.kind == "move") applyMove(me, op, todos)
    else if (op.kind == "mark")
      if (i == -1) todos
      else {
        val e = todos[i].with("version", op.version)
        if (e.done == op.done) todos.replaceAt(i, e)
        else insertTodo(removeAt(todos, i), e.with("done", op.done))
      }
    else todos
  }

  pure def viewTodos(me: Tab): List[Entry] =
    if (not(me.detail.loaded)) me.detail.todos
    else me.q.foldl(me.detail.todos, (todos, op) => applyOp(me, todos, op))

  // listsView: a queued rename shows its name; the version stays confirmed.
  pure def viewRow(me: Tab): Row =
    me.q.foldl(me.row, (row, op) => if (op.kind == "renameList" and row.present)
      row.with("name", op.title) else row)

  // ── The server (memory-server.ts, D4-D6) ────────────────────────────────

  pure def todoAns(srv: Server, id: int): TodoAns = {
    val t = srv.todos.get(id)
    { id: id, title: t.title, version: t.version, done: t.done }
  }
  pure def listAns(srv: Server): ListAns =
    { name: srv.list.name, version: srv.list.version,
      count: srv.open.length() + srv.done.length() }
  pure def serverEntries(srv: Server): List[Entry] =
    srv.open.concat(srv.done).foldl(List(), (l, id) => l.append(entryOf(todoAns(srv, id), 0)))
  pure def refused(kind: str, code: str): Ans = NO_ANS.with("kind", kind).with("code", code)
  pure def okTodo(srv: Server, id: int): Ans = NO_ANS.with("kind", "ok").with("todo", todoAns(srv, id))
  pure def staleTodo(srv: Server, id: int): Ans =
    NO_ANS.with("kind", "stale").with("todo", todoAns(srv, id))
  pure def okList(srv: Server): Ans = NO_ANS.with("kind", "ok").with("list", listAns(srv))
  pure def staleList(srv: Server): Ans = NO_ANS.with("kind", "stale").with("list", listAns(srv))

  // D6: below the first `above` still open in the list, else above the first
  // such `below`, else at the bottom; an empty `above` means the top.
  pure def placed(srv: Server, id: int, above: List[int], below: List[int]): List[int] = {
    val others = without(srv.open, id)
    pure def rank(ids: List[int]): int = ids.foldl(-1, (f, x) =>
      if (f != -1) f else range(0, others.length()).foldl(-1, (g, i) =>
        if (g == -1 and others[i] == x) i else g))
    val under = rank(above)
    val over = rank(below)
    val slot = if (above.length() == 0) 0 else if (under != -1) under + 1
      else if (over != -1) over else others.length()
    others.slice(0, slot).append(id).concat(others.slice(slot, others.length()))
  }

  type Served = { srv: Server, ans: Ans, changed: bool, checked: bool, made: int, itm: int }

  // A request at the server: 401, 400, 404, then the operation's own rules.
  pure def serve(srv: Server, cookie: int, r: Req): Served = {
    val t = srv.todos.get(r.todo)
    val itm = if (r.kind == "renameList" or r.kind == "deleteList") LIST else r.todo
    val same = { srv: srv, ans: NO_ANS, changed: false, checked: false, made: 0, itm: itm }
    val texted = r.kind == "add" or r.kind == "rename" or r.kind == "renameList"
    if (cookie == 0 or r.account == 0) same.with("ans", refused("ended", ""))
    else if (texted and r.title == INVALID) same.with("ans", refused("invalid", ""))
    else if (r.kind == "elsewhere")
      same.with("ans", if (r.account == 1) refused("ok", "") else refused("gone", "list"))
    else if (r.account != 1 or not(srv.list.exists)) same.with("ans", refused("gone", "list"))
    else if (r.kind == "add") {
      val existing = srv.keys.get(r.key)
      val count = srv.open.length() + srv.done.length()
      val fresh = TODO_IDS.filter(i => not(srv.todos.get(i).used))
      val id = fresh.fold(100, (m, i) => if (i < m) i else m)
      if (existing != 0 and srv.todos.get(existing).exists)
        same.with("ans", okTodo(srv, existing)).with("itm", existing)
      else if (count >= MAX_TODOS) same.with("ans", refused("limit", ""))
      else {
        val after = srv.with("todos", srv.todos.set(id,
            { exists: true, used: true, title: r.title, done: false, version: 1, origin: r.uid }))
          .with("open", srv.open.append(id)).with("keys", srv.keys.set(r.key, id))
        { srv: after, ans: okTodo(after, id), changed: true, checked: false, made: 1, itm: id }
      }
    }
    else if (r.kind == "renameList" or r.kind == "deleteList") {
      val l = srv.list
      val count = srv.open.length() + srv.done.length()
      if (r.kind == "renameList")
        if (l.name == r.title)
          same.with("ans", okList(srv))
            .with("made", if (l.version == r.version + 1) l.version else 0)
        else if (l.version != r.version) same.with("ans", staleList(srv))
        else {
          val after = srv.with("list", l.with("name", r.title).with("version", l.version + 1))
          { srv: after, ans: okList(after), changed: true, checked: true, made: l.version + 1,
            itm: LIST }
        }
      else if (l.version != r.version or count != r.count) same.with("ans", staleList(srv))
      else {
        val after = srv.with("list", l.with("exists", false))
          .with("todos", srv.todos.keys().mapBy(i => srv.todos.get(i).with("exists", false)))
          .with("open", List()).with("done", List())
        { srv: after, ans: refused("ok", ""), changed: true, checked: true, made: 0, itm: LIST }
      }
    }
    else if (not(t.exists)) same.with("ans", refused("gone", "todo"))
    else if (r.kind == "move")
      if (t.done) same.with("ans", staleTodo(srv, r.todo))
      else {
        val order = placed(srv, r.todo, r.above, r.below)
        { srv: srv.with("open", order), ans: refused("ok", "").with("order", order),
          changed: order != srv.open, checked: false, made: 0, itm: itm }
      }
    else if (r.kind == "delete")
      if (t.version != r.version) same.with("ans", staleTodo(srv, r.todo))
      else {
        val after = srv.with("todos", srv.todos.set(r.todo, t.with("exists", false)))
          .with("open", without(srv.open, r.todo)).with("done", without(srv.done, r.todo))
        { srv: after, ans: refused("ok", ""), changed: true, checked: true, made: 0, itm: itm }
      }
    else {
      // mark or rename: the state already stored succeeds at any version.
      val stored = if (r.kind == "mark") t.done == r.done else t.title == r.title
      if (stored)
        same.with("ans", okTodo(srv, r.todo))
          .with("made", if (t.version == r.version + 1) t.version else 0)
      else if (t.version != r.version) same.with("ans", staleTodo(srv, r.todo))
      else {
        val changedTodo = (if (r.kind == "mark") t.with("done", r.done) else t.with("title", r.title))
          .with("version", t.version + 1)
        val open =
          if (r.kind != "mark") srv.open
          else if (r.done) without(srv.open, r.todo) else srv.open.append(r.todo)
        val done =
          if (r.kind != "mark") srv.done
          else if (r.done) List(r.todo).concat(srv.done) else without(srv.done, r.todo)
        val after = srv.with("todos", srv.todos.set(r.todo, changedTodo)).with("open", open)
          .with("done", done)
        { srv: after, ans: okTodo(after, r.todo), changed: true, checked: true,
          made: t.version + 1, itm: itm }
      }
    }
  }

  // ── Ghost judgements ────────────────────────────────────────────────────

  // Every version after the one seen, up to the one sent, is in `mine`.
  pure def allIn(st: State, mine: Set[Own], tab: int, itm: int, seen: int, version: int): bool =
    st.history.forall(h => (h.itm == itm and h.version > seen and h.version <= version) implies
      mine.contains({ tab: tab, itm: itm, version: h.version }))
  pure def mayEdit(st: State, tab: int, itm: int, seen: int, version: int): bool =
    allIn(st, st.own, tab, itm, seen, version)

  // The request is the one its tab is waiting for (or a repeat of it).
  pure def awaited(st: State, r: int): bool = {
    val req = st.requests[r]
    val me = st.tabs.get(req.tab)
    me.epoch == req.epoch and me.request != -1 and st.requests[me.request].uid == req.uid
  }

  // ── Starting requests and loads ─────────────────────────────────────────

  // The head of the queue goes out (drain): counted as a save to the list.
  pure def launch(st: State, c: int, attempt: int): State = {
    val me = st.tabs.get(c)
    val op = me.q.head()
    val id = idOf(me, op.todo, op.key)
    pure def ids(refs: List[Ref]): List[int] = refs.foldl(List(), (l, r) => {
      val x = idOf(me, r.todo, r.key)
      if (x != 0) l.append(x) else l
    })
    val above = if (ids(op.above).length() == 0 and op.above.length() > 0) List(id) else ids(op.above)
    val version = if (SEND_STALE_VERSION) op.queued else op.version
    val key = if (RETRY_NEW_KEY and attempt == 2) op.key + MAX_KEYS else op.key
    // An edit of a todo whose addition never got an ID fails at once (only
    // the broken variants that keep dependents reach this).
    val unresolved = op.kind != "add" and op.kind != "renameList" and op.kind != "deleteList" and
      op.kind != "elsewhere" and id == 0
    val counted = attempt == 1 and ours(op)
    val req = { tab: c, epoch: me.epoch, account: st.cookie,
                status: if (unresolved) "applied" else if (st.confirmed == me.account) "sent"
                  else "checking",
                attempt: attempt, kind: op.kind, todo: id, key: key, version: version,
                title: op.title, done: op.done, count: op.count, above: above,
                below: ids(op.below), uid: op.uid, seen: op.seen, text: op.text,
                refreshed: op.refreshed,
                answer: if (unresolved) refused("gone", "") else NO_ANS, made: 0,
                sentIn: me.epoch }
    st.with("requests", st.requests.append(req))
      .with("tabs", st.tabs.set(c, me.with("request", st.requests.length()).with("attempt", attempt)
        .with("saves", if (counted) me.saves + 1 else me.saves)
        .with("inFlight", if (counted) me.inFlight + 1 else me.inFlight)))
  }

  pure def startLoad(st: State, c: int): State = {
    val me = st.tabs.get(c)
    val detail = if (me.detail.loaded) me.detail else NO_DETAIL.with("present", true)
      .with("status", "loading")
    st.with("loads", st.loads.append({ tab: c, epoch: me.epoch, account: st.cookie,
        seq: me.loadSeq + 1, saves: me.saves, status: "sent", kind: "none", row: NO_ROW,
        todos: List(), changedAfter: false }))
      .with("tabs", st.tabs.set(c, me.with("loadSeq", me.loadSeq + 1).with("detail", detail)))
  }

  // flushReloads: once no save is in flight (to any list) or queued for this one.
  pure def flush(st: State, c: int): State = {
    val me = st.tabs.get(c)
    if (me.request != -1 or not(me.reload) or me.q.select(o => ours(o)).length() > 0) st
    else startLoad(st.with("tabs", st.tabs.set(c, me.with("reload", false))), c)
  }

  // retry(): whatever failed or has an unknown outcome is fetched again.
  pure def retryLoads(st: State, c: int): State = {
    val me = st.tabs.get(c)
    flush(st.with("tabs", st.tabs.set(c, me.with("reload", me.reload or me.recovery))), c)
  }

  // After a save is answered (or given up), the drain loop sends the next.
  pure def drain(st: State, c: int): State = {
    val me = st.tabs.get(c)
    if (me.request == -1 and me.q.length() > 0 and not(me.left)) launch(st, c, 1) else st
  }

  // ── Resetting a tab ─────────────────────────────────────────────────────

  // reset(): sign-out, session end or another account. The request on its way
  // isn't recalled; its answer is ignored.
  pure def reset(st: State, c: int, account: int, left: bool): State = {
    val me = st.tabs.get(c)
    st.with("discarded", st.discarded.union(texts(me.q)))
      .with("tabs", st.tabs.set(c, me.with("account", account).with("epoch", me.epoch + 1)
        .with("left", left).with("opened", false).with("row", NO_ROW).with("detail", NO_DETAIL)
        .with("q", List()).with("request", -1).with("attempt", 0).with("draft", NO_DRAFT)
        .with("idByKey", NO_KEYS).with("loadSeq", 0).with("saves", 0).with("inFlight", 0)
        .with("reload", false).with("recovery", false).with("others", true)
        .with("mismatch", false)))
      .with("requests", st.requests.foldl(List(), (l, r) => l.append(
        if (r.tab == c and r.status == "checking") r.with("status", "aborted") else r)))
  }

  // ── Answers (applySuccess, applyFailure) ────────────────────────────────

  // rebaseQueuedVersions: a save that moved n → n + 1 moves later queued
  // edits of the itm, and an open rename of it, from n to n + 1.
  pure def rebase(me: Tab, op: Op, newVersion: int): Tab = {
    val itm = opItem(me, op)
    val moves = not(NO_REBASE) and (APPLY_UNMATCHED_VERSION or newVersion == op.version + 1)
    val d = me.draft
    if (not(moves)) me
    else me.with("q", me.q.foldl(List(), (l, o) => l.append(
        if (hasVersion(o.kind) and opItem(me, o) == itm and o.version == op.version)
          o.with("version", newVersion) else o)))
      .with("draft", if (d.open and itemOf(me, d.kind, d.todo, d.key) == itm and
          d.version == op.version) d.with("version", newVersion) else d)
  }

  pure def withLast(st: State, c: int, kind: str, op: Op, itm: int, code: str, notices: int,
                    offered: Set[int]): State =
    st.with("offered", st.offered.union(offered))
      .with("last", { tab: c, kind: kind, opKind: op.kind, itm: itm, code: code,
                      notices: notices, text: offered, droppedOthers: false, declined: false })

  pure def success(st: State, c: int, op: Op, r: Req): State = {
    val me = st.tabs.get(c)
    val a = r.answer
    val itm = opItem(me, op)
    val saved = if (hasText(op)) st.saved.union(Set(op.text)) else st.saved
    val known = if (r.made > 0) st.known.union(Set({ tab: c, itm: if (op.kind == "renameList")
      LIST else a.todo.id, version: r.made })) else st.known
    val st1 = st.with("saved", saved).with("known", known)
    if (op.kind == "renameList") {
      val row = { present: true, name: a.list.name, version: a.list.version }
      withLast(st1.with("tabs", st.tabs.set(c, rebase(me.with("row", row), op, a.list.version))),
        c, "ok", op, itm, "", 0, Set())
    }
    else if (op.kind == "deleteList") {
      // listDeleted: nothing may follow it.
      val dropped = texts(me.q.select(o => ours(o)))
      withLast(st1.with("tabs", st.tabs.set(c, me.with("q", elsewhereOnly(me.q)).with("row", NO_ROW)
          .with("detail", NO_DETAIL).with("recovery", false).with("reload", false)
          .with("mismatch", false))),
        c, "ok", op, itm, "", if (dropped.size() > 0) 1 else 0, dropped)
    }
    else if (op.kind == "add") {
      val keyed = me.with("idByKey", me.idByKey.set(op.key, a.todo.id))
      val detail = if (me.detail.present)
        me.detail.with("todos", putTodo(me.detail.todos, entryOf(a.todo, op.key)))
        else me.detail
      withLast(st1.with("tabs", st.tabs.set(c, keyed.with("detail", detail))),
        c, "ok", op, a.todo.id, "", 0, Set())
    }
    else if (op.kind == "mark" or op.kind == "rename") {
      val i = firstWhere(me.detail.todos, e => e.id == a.todo.id)
      val k = if (i == -1) NO_ANS.todo else
        { id: a.todo.id, title: me.detail.todos[i].title, version: me.detail.todos[i].version,
          done: me.detail.todos[i].done }
      // Only a save that changed something made n → n + 1 (D7).
      val changed = i != -1 and k.version == op.version and
        (if (op.kind == "mark") k.done != op.done else k.title != op.title)
      val detail = if (me.detail.present)
        me.detail.with("todos", putTodo(me.detail.todos, entryOf(a.todo, keyOf(me, a.todo.id))))
        else me.detail
      val after = me.with("detail", detail)
      // Ghost, for the replay's witnesses: a success at n + 1 that changed
      // nothing, with a later edit of the item at n that it doesn't move on.
      val declined = not(changed) and a.todo.version == op.version + 1 and
        me.q.foldl(false, (f, o) => f or (hasVersion(o.kind) and opItem(me, o) == itm and
          o.version == op.version))
      val st2 = withLast(st1.with("tabs", st.tabs.set(c,
          if (changed) rebase(after, op, a.todo.version) else after)),
        c, "ok", op, itm, "", 0, Set())
      st2.with("last", st2.last.with("declined", declined))
    }
    else if (op.kind == "delete") {
      val id = idOf(me, op.todo, op.key)
      val detail = if (me.detail.present)
        me.detail.with("todos", removeTodo(me.detail.todos, id, op.key)) else me.detail
      val byKey = if (op.key != 0) me.idByKey.set(op.key, 0) else me.idByKey
      withLast(st1.with("tabs", st.tabs.set(c, me.with("detail", detail).with("idByKey", byKey))),
        c, "ok", op, itm, "", 0, Set())
    }
    else {
      // A move: the answered order, beneath what is queued. Todos that came or
      // went elsewhere need a load.
      val order = a.order
      val open = me.detail.todos.select(e => not(e.done))
      val sorted = order.foldl(List(), (l, x) => l.concat(open.select(e => e.id == x)))
        .concat(open.select(e => not(has(order, e.id))))
      val differs = open.length() != order.length() or open.foldl(false, (f, e) =>
        f or not(has(order, e.id)))
      val reorder = me.detail.loaded
      val detail = if (not(reorder)) me.detail else me.detail.with("todos",
        sorted.concat(me.detail.todos.select(e => e.done)))
      val reload = reorder and differs and not(IGNORE_MOVE_MISMATCH)
      withLast(st1.with("tabs", st.tabs.set(c, me.with("detail", detail)
          .with("reload", me.reload or reload)
          .with("mismatch", me.mismatch or (reorder and differs)))),
        c, "ok", op, itm, "", 0, Set())
    }
  }

  // listGone: the list was deleted, or isn't this account's.
  pure def listGone(me: Tab): Tab =
    me.with("detail", NO_DETAIL.with("present", true).with("status", "not_found"))
      .with("row", NO_ROW).with("recovery", false).with("mismatch", false)

  pure def failure(st: State, c: int, op: Op, kind: str, a: Ans): State = {
    val after = failed(st, c, op, kind, a)
    val me = st.tabs.get(c)
    val left = after.tabs.get(c).q
    // Saves of other items taken off the queue, when the list itself is still there.
    val others = me.q.select(o => opItem(me, o) != opItem(me, op) and
      not(left.foldl(false, (f, x) => f or x.uid == o.uid)))
    val listGoneToo = not(after.tabs.get(c).detail.loaded) and not(after.tabs.get(c).row.present)
    after.with("last", after.last.with("droppedOthers", others.length() > 0 and not(listGoneToo)))
  }

  pure def failed(st: State, c: int, op: Op, kind: str, a: Ans): State = {
    val me = st.tabs.get(c)
    val itm = opItem(me, op)
    // Later edits of the same itm depend on this one: dropped together, with
    // one message holding every text.
    val deps = if (KEEP_DEPENDENTS) List() else me.q.select(o => opItem(me, o) == itm)
    val rest = if (KEEP_DEPENDENTS) me.q else me.q.select(o => opItem(me, o) != itm)
    val restore = if (DROP_TEXT) texts(List(op)) else texts(List(op).concat(deps))
    val me1 = me.with("q", rest)
    if (kind == "stale") {
      val me2 =
        if (op.kind == "renameList" or op.kind == "deleteList")
          me1.with("row", { present: true, name: a.list.name, version: a.list.version })
        else if (me1.detail.present)
          me1.with("detail", me1.detail.with("todos",
            putTodo(me1.detail.todos, entryOf(a.todo, keyOf(me, a.todo.id)))))
        else me1
      withLast(st.with("tabs", st.tabs.set(c, me2)), c, kind, op, itm, "", 1, restore)
    }
    else if (kind == "gone") {
      if (op.kind == "deleteList") {
        // Deleting what is already deleted simply removes it (listDeleted,
        // with the list's own later edits and every other one on it).
        val more = if (DROP_TEXT) Set() else texts(deps).union(texts(me1.q.select(o => ours(o))))
        withLast(st.with("tabs", st.tabs.set(c, me1.with("q", elsewhereOnly(me1.q)).with("row", NO_ROW)
            .with("detail", NO_DETAIL).with("recovery", false).with("reload", false)
          .with("mismatch", false))),
          c, kind, op, itm, a.code, if (more.size() > 0) 1 else 0, more)
      }
      else if (op.kind == "add" or op.kind == "renameList" or a.code == "list") {
        val more = texts(me1.q.select(o => ours(o)))
        withLast(st.with("tabs", st.tabs.set(c, listGone(me1.with("q", elsewhereOnly(me1.q))))),
          c, kind, op, itm, "list", 1, restore.union(more))
      }
      else {
        val id = idOf(me, op.todo, op.key)
        val detail = if (not(me1.detail.present) or IGNORE_404) me1.detail
          else me1.detail.with("todos", removeTodo(me1.detail.todos, id, op.key))
        withLast(st.with("tabs", st.tabs.set(c, me1.with("detail", detail))), c, kind, op, itm,
          "todo", if (op.kind == "delete" and restore.size() == 0) 0 else 1, restore)
      }
    }
    else if (kind == "unknown") {
      // Fetched at once, then again by retry() until a load succeeds.
      withLast(st.with("tabs", st.tabs.set(c, me1.with("recovery", true).with("reload", true))),
        c, kind, op, itm, "", 1, restore)
    }
    else withLast(st.with("tabs", st.tabs.set(c, me1)), c, kind, op, itm, "", 1, restore)
  }

  // The drain loop after a save: off the queue, the answer applied, then
  // retry() (any answer means the server is reachable) or flushReloads, then
  // the next save.
  pure def settle(st: State, c: int, kind: str, r: Req): State = {
    val me = st.tabs.get(c)
    val op = me.q.head()
    val st1 = st.with("tabs", st.tabs.set(c, me.with("q", me.q.tail()).with("request", -1)
      .with("dataEpoch", r.epoch)
      .with("attempt", 0)
      .with("inFlight", if (ours(op)) me.inFlight - 1 else me.inFlight)
      .with("saves", if (ours(op)) me.saves + 1 else me.saves)))
    val st2 =
      if (not(ours(op)))
        if (kind == "ok") st1.with("last", NO_LAST)
        else {
          // The other list isn't this account's: it and its saves are dropped,
          // with one message.
          val other = st1.tabs.get(c)
          st1.with("tabs", st1.tabs.set(c, other.with("q", other.q.select(o => ours(o)))))
            .with("last", NO_LAST.with("tab", c).with("kind", "otherGone").with("notices", 1))
        }
      else if (kind == "ok") success(st1, c, op, r) else failure(st1, c, op, kind, r.answer)
    val st3 = if (kind == "unknown") flush(st2, c) else retryLoads(st2, c)
    drain(st3, c)
  }

  // ── Steps ───────────────────────────────────────────────────────────────

  pure def act(kind: str, c: int, index: int, title: int, account: int): Act =
    { kind: kind, tab: c, index: index, title: title, account: account }

  pure def bounded(st: State): bool =
    st.requests.length() <= MAX_REQUESTS and st.loads.length() <= MAX_LOADS

  pure def withViews(st: State): State =
    st.with("views", st.tabs.keys().mapBy(c =>
      { todos: viewTodos(st.tabs.get(c)), row: viewRow(st.tabs.get(c)) }))

  action go(st: State): bool = all { bounded(st), s' = withViews(st) }

  pure def member(st: State, c: int): bool = {
    val me = st.tabs.get(c)
    not(me.left) and me.account == 1 and me.opened and me.detail.loaded and
      me.q.length() < MAX_QUEUE
  }

  // The Member queues an operation; it goes out at once if nothing is in flight.
  pure def enqueue(st: State, c: int, op: Op, a: Act): State = {
    val me = st.tabs.get(c)
    drain(st.with("tabs", st.tabs.set(c, me.with("q", me.q.append(op))))
      .with("nextUid", st.nextUid + 1).with("last", NO_LAST).with("act", a), c)
  }

  pure def confirmedVersion(me: Tab, id: int): int = {
    val i = firstWhere(me.detail.todos, e => e.id == id)
    if (id == 0 or i == -1) 1 else me.detail.todos[i].version
  }

  pure def blankOp(st: State, kind: str): Op =
    { kind: kind, todo: 0, key: 0, version: 0, queued: 0, title: 0, done: false, count: 0,
      above: List(), below: List(), seen: 0, text: 0, uid: st.nextUid, refreshed: false }

  action add(c: int, title: int): bool = {
    val op = blankOp(s, "add").with("key", s.nextKey).with("title", title).with("text", s.nextText)
    all {
      member(s, c),
      s.nextKey <= MAX_KEYS,
      go(enqueue(s.with("nextKey", s.nextKey + 1).with("nextText", s.nextText + 1)
        .with("submitted", s.submitted.union(Set(s.nextText))), c, op,
        act("add", c, 0, title, 0))),
    }
  }

  // A todo added to another list: queued with this list's saves, but neither
  // counted as a save to this list nor ever lost (its answers are prompt).
  action elsewhere(c: int): bool = all {
    member(s, c),
    go(enqueue(s, c, blankOp(s, "elsewhere"), act("elsewhere", c, 0, 0, 0))),
  }

  // mark, delete: on a todo on screen, at its version on screen.
  action edit(c: int, i: int, kind: str): bool = {
    val me = s.tabs.get(c)
    val todos = viewTodos(me)
    val e = todos[i]
    val target = if (e.id != 0) { todo: e.id, key: 0 } else { todo: 0, key: e.key }
    val op = blankOp(s, kind).with("todo", target.todo).with("key", target.key)
      .with("version", e.version).with("queued", e.version).with("done", not(e.done))
      .with("seen", confirmedVersion(me, e.id))
    all {
      member(s, c),
      i < todos.length(),
      go(enqueue(s, c, op, act(kind, c, i, 0, 0))),
    }
  }

  // moveTodo: to `index` among the open todos on screen, with its neighbours
  // there, nearest first (at most 20 each way: never more than 4 here).
  action move(c: int, i: int, index: int): bool = {
    val me = s.tabs.get(c)
    val open = viewTodos(me).select(e => not(e.done))
    val dest = if (index > open.length() - 1) open.length() - 1 else index
    pure def refOf(e: Entry): Ref = if (e.id != 0) { todo: e.id, key: 0 } else { todo: 0, key: e.key }
    val others = removeAt(open, i)
    pure def refs(l: List[Entry]): List[Ref] = l.foldl(List(), (acc, e) => acc.append(refOf(e)))
    val target = refOf(open[i])
    val op = blankOp(s, "move").with("todo", target.todo).with("key", target.key)
      .with("above", reversed(refs(others.slice(0, dest))))
      .with("below", refs(others.slice(dest, others.length())))
    all {
      member(s, c),
      i < open.length(),
      i != dest,
      go(enqueue(s, c, op, act("move", c, i, index, 0))),
    }
  }

  action startDraft(c: int, i: int): bool = {
    val me = s.tabs.get(c)
    val todos = viewTodos(me)
    val e = todos[i]
    all {
      member(s, c),
      not(me.draft.open),
      i < todos.length(),
      go(s.with("tabs", s.tabs.set(c, me.with("draft",
          { open: true, kind: "rename", todo: e.id, key: if (e.id != 0) 0 else e.key,
            version: e.version, before: e.title, seen: confirmedVersion(me, e.id) })))
        .with("last", NO_LAST).with("act", act("startDraft", c, i, 0, 0))),
    }
  }

  action startListDraft(c: int): bool = {
    val me = s.tabs.get(c)
    val row = viewRow(me)
    all {
      member(s, c),
      not(me.draft.open),
      row.present,
      go(s.with("tabs", s.tabs.set(c, me.with("draft",
          { open: true, kind: "renameList", todo: 0, key: 0, version: row.version,
            before: row.name, seen: me.row.version })))
        .with("last", NO_LAST).with("act", act("startListDraft", c, 0, 0, 0))),
    }
  }

  // submitRename: a text equal to the one the form opened with saves nothing.
  action submitDraft(c: int, title: int): bool = {
    val me = s.tabs.get(c)
    val d = me.draft
    val op = blankOp(s, d.kind).with("todo", d.todo).with("key", d.key).with("version", d.version)
      .with("queued", d.version).with("title", title).with("seen", d.seen)
      .with("text", s.nextText)
    val closed = s.with("tabs", s.tabs.set(c, me.with("draft", NO_DRAFT)))
    all {
      member(s, c),
      d.open,
      go(if (title == d.before)
          closed.with("last", NO_LAST).with("act", act("submitDraft", c, 0, title, 0))
        else enqueue(closed.with("nextText", s.nextText + 1)
          .with("submitted", s.submitted.union(Set(s.nextText))), c, op,
          act("submitDraft", c, 0, title, 0))),
    }
  }

  action cancelDraft(c: int): bool = {
    val me = s.tabs.get(c)
    all {
      me.draft.open,
      not(me.left),
      go(s.with("tabs", s.tabs.set(c, me.with("draft", NO_DRAFT)))
        .with("last", NO_LAST).with("act", act("cancelDraft", c, 0, 0, 0))),
    }
  }

  // The panel offers deletion on the open list, with its version and count.
  action deleteList(c: int): bool = {
    val me = s.tabs.get(c)
    val row = viewRow(me)
    val op = blankOp(s, "deleteList").with("version", row.version).with("queued", row.version)
      .with("count", viewTodos(me).length()).with("seen", me.row.version)
    all {
      member(s, c),
      row.present,
      go(enqueue(s, c, op, act("deleteList", c, 0, 0, 0))),
    }
  }

  // The panel loads the list: on opening it, or after an account switch.
  action open(c: int): bool = {
    val me = s.tabs.get(c)
    all {
      not(me.left),
      go(startLoad(s.with("tabs", s.tabs.set(c, me.with("opened", true))), c)
        .with("last", NO_LAST).with("act", act("open", c, 0, 0, 0))),
    }
  }

  action retry(c: int): bool = {
    val me = s.tabs.get(c)
    all {
      not(me.left),
      me.recovery,
      go(retryLoads(s, c).with("last", NO_LAST).with("act", act("retry", c, 0, 0, 0))),
    }
  }

  // At the server.
  action apply(r: int): bool = {
    val req = s.requests[r]
    val out = serve(s.server, s.cookie, req)
    val mine = awaited(s, r)
    val current = if (out.itm == LIST) s.server.list.version
      else if (req.kind == "add") 1 else s.server.todos.get(req.todo).version
    val stale = out.ans.kind == "stale"
    val hist = if (not(out.changed) or req.kind == "delete" or req.kind == "deleteList" or
        req.kind == "move") Set()
      else if (out.itm == LIST) Set({ itm: LIST, version: out.srv.list.version,
        title: out.srv.list.name, done: false })
      else Set({ itm: out.itm, version: out.made, title: out.srv.todos.get(out.itm).title,
        done: out.srv.todos.get(out.itm).done })
    // A success at version + 1 that asked for what the version sent didn't hold.
    val askedFor = not(out.changed) and out.made > 0 and s.history.exists(h =>
      h.itm == out.itm and h.version == req.version and
        (if (req.kind == "mark") h.done != req.done else h.title != req.title))
    val made = if (out.changed or askedFor) out.made else 0
    val st = s.with("server", out.srv)
      .with("requests", s.requests.replaceAt(r, req.with("status", "applied")
        .with("answer", out.ans).with("made", made)))
      .with("history", s.history.union(hist))
      .with("own", if (made > 0) s.own.union(Set({ tab: req.tab, itm: out.itm, version: made }))
        else s.own)
      .with("overwrote", s.overwrote or (out.checked and
        not(mayEdit(s, req.tab, out.itm, req.seen, req.version))))
      // Only while its list is shown: with no confirmed todo to compare with,
      // the engine can't tell a save that changed something from one that
      // didn't, so it moves nothing on (a needless note, never an overwrite).
      // And not around a refresh that landed while edits were queued (behind
      // a save to another list): an edit queued before it, or made after it on
      // the older version an earlier queued edit shows, follows an edit that
      // may find its state stored and can't tell it made the new version, so
      // moves nothing on (also a note, never an overwrite).
      .with("selfConflict", s.selfConflict or (stale and mine and req.version < current and
        s.tabs.get(req.tab).detail.loaded and not(req.refreshed) and req.seen <= req.version and
        allIn(s, s.known, req.tab, out.itm, req.seen, current)))
      .with("tabs", if (not(out.changed)) s.tabs else s.tabs.keys().mapBy(t =>
        if (t == req.tab and mine) s.tabs.get(t) else s.tabs.get(t).with("others", true)))
      .with("loads", if (not(out.changed)) s.loads else s.loads.foldl(List(), (l, x) =>
        l.append(if (x.status == "read") x.with("changedAfter", true) else x)))
    all {
      r < s.requests.length(),
      req.status == "sent",
      go(st.with("last", NO_LAST).with("act", act("apply", req.tab, r, 0, 0))),
    }
  }

  action answer(c: int): bool = {
    val me = s.tabs.get(c)
    val r = me.request
    val req = s.requests[r]
    val kind = req.answer.kind
    all {
      not(me.left),
      r != -1,
      req.status == "applied",
      go(
        if (kind == "ended") reset(s, c, 0, true)
          .with("requests", s.requests.replaceAt(r, req.with("status", "answered")))
          .with("last", { tab: c, kind: "ended", opKind: me.q.head().kind, itm: 0, code: "",
                          notices: 0, text: Set(), droppedOthers: false, declined: false })
          .with("act", act("answer", c, r, 0, 0))
        else settle(s.with("requests", s.requests.replaceAt(r, req.with("status", "answered"))),
          c, kind, req).with("act", act("answer", c, r, 0, 0))),
    }
  }

  // No answer in time: repeat once with the same key or version, then give up
  // (an unknown outcome). The earlier request may still be applied later.
  action timeOut(c: int): bool = {
    val me = s.tabs.get(c)
    val r = me.request
    val req = s.requests[r]
    all {
      not(me.left),
      r != -1,
      req.status != "answered",
      req.kind != "elsewhere",
      go(
        if (me.attempt == 1)
          launch(s.with("tabs", s.tabs.set(c, me.with("request", -1))), c, 2)
            .with("last", NO_LAST).with("act", act("timeOut", c, r, 0, 0))
        else settle(s, c, "unknown", req).with("act", act("timeOut", c, r, 0, 0))),
    }
  }

  // Broken variant only: a tab reset while its first attempt was unanswered
  // still sends the repeat.
  action orphanRetry(r: int): bool = {
    val req = s.requests[r]
    val me = s.tabs.get(req.tab)
    val op = blankOp(s, req.kind).with("todo", req.todo).with("key", req.key)
      .with("version", req.version).with("title", req.title).with("done", req.done)
    all {
      RETRY_AFTER_RESET,
      r < s.requests.length(),
      req.attempt == 1,
      req.epoch != me.epoch,
      req.status != "answered",
      not(s.requests.foldl(false, (f, x) => f or (x.uid == req.uid and x.attempt == 2))),
      go(s.with("requests", s.requests.append(req.with("attempt", 2).with("status", "sent")
          .with("answer", NO_ANS).with("sentIn", me.epoch)))
        .with("last", NO_LAST)
        .with("act", act("orphanRetry", req.tab, r, 0, 0))),
    }
  }

  action loadRead(l: int): bool = {
    val ld = s.loads[l]
    val srv = s.server
    // Sent without a session, or the session was signed out since: 401, and
    // the refresh fails.
    val kind = if (ld.account == 0 or s.cookie == 0) "ended"
      else if (ld.account != 1 or not(srv.list.exists)) "gone" else "ok"
    all {
      l < s.loads.length(),
      ld.status == "sent",
      go(s.with("loads", s.loads.replaceAt(l, ld.with("status", "read").with("kind", kind)
          .with("row", if (kind == "ok") { present: true, name: srv.list.name,
            version: srv.list.version } else NO_ROW)
          .with("todos", if (kind == "ok") serverEntries(srv) else List())))
        .with("last", NO_LAST).with("act", act("loadRead", ld.tab, l, 0, 0))),
    }
  }

  // loadList's answer: ignored after a reset or a newer load; dropped, and
  // loaded again later, if a save to the list went out meanwhile.
  pure def loaded(st: State, l: int, failed: bool): State = {
    val ld = st.loads[l]
    val c = ld.tab
    val me = st.tabs.get(c)
    val kind = if (failed) "failed" else ld.kind
    val loads = st.loads.replaceAt(l, ld.with("status", "answered"))
    val st0 = st.with("loads", loads)
    if (ld.epoch != me.epoch) st0
    else if (kind == "ended") reset(st0, c, 0, true)
    else if (ld.seq != me.loadSeq) st0
    else if (ld.saves != me.saves or me.inFlight > 0)
      flush(st0.with("tabs", st0.tabs.set(c, me.with("reload", true))), c)
    else {
      val me2 =
        if (kind == "ok") {
          val todos = ld.todos.foldl(List(), (acc, e) => acc.append(e.with("key", keyOf(me, e.id))))
          val q = if (REFETCH_ADVANCES_QUEUE) me.q.foldl(List(), (acc, o) => {
              val i = firstWhere(todos, e => matches(e, idOf(me, o.todo, o.key), o.key))
              acc.append(if (o.kind != "mark" and o.kind != "rename" and o.kind != "delete") o
                else if (i == -1) o else o.with("version", todos[i].version))
            }) else me.q
          // Ghost: a refresh landed while these were queued.
          val marked = q.foldl(List(), (acc, o) => acc.append(o.with("refreshed", true)))
          val d = me.draft
          val di = firstWhere(todos, e => matches(e, idOf(me, d.todo, d.key), d.key))
          val draft = if (REFETCH_ADVANCES_DRAFT and d.open and d.kind == "rename" and di != -1)
            d.with("version", todos[di].version) else d
          me.with("row", ld.row).with("detail", { present: true, status: "ready", loaded: true,
              refreshFailed: false, todos: todos })
            .with("recovery", false).with("q", marked).with("draft", draft)
            .with("others", ld.changedAfter or ld.account != me.account).with("mismatch", false)
            .with("dataEpoch", ld.epoch)
        }
        // Sent with another account's cookie (loads aren't checked, D7): what
        // it shows isn't this account's.
        else if (kind == "gone") listGone(me).with("others", ld.changedAfter or
          ld.account != me.account)
        else me.with("recovery", true).with("detail",
          if (me.detail.loaded) me.detail.with("refreshFailed", true)
          else NO_DETAIL.with("present", true).with("status", "error"))
      flush(st0.with("tabs", st0.tabs.set(c, me2)), c)
    }
  }

  action loadAnswer(l: int): bool = {
    val ld = s.loads[l]
    all {
      l < s.loads.length(),
      ld.status == "read",
      not(s.tabs.get(ld.tab).left),
      go(loaded(s, l, false).with("last", NO_LAST).with("act", act("loadAnswer", ld.tab, l, 0, 0))),
    }
  }

  action loadFail(l: int): bool = {
    val ld = s.loads[l]
    all {
      l < s.loads.length(),
      ld.status == "sent" or ld.status == "read",
      not(s.tabs.get(ld.tab).left),
      go(loaded(s, l, true).with("last", NO_LAST).with("act", act("loadFail", ld.tab, l, 0, 0))),
    }
  }

  // The account check (ensureSameAccount, or the storage event): /auth/me
  // answers with the cookie's account. The same one lets waiting saves go
  // out; none ends the session; another clears the store.
  action check(c: int): bool = {
    val me = s.tabs.get(c)
    val waiting = s.requests.foldl(false, (f, r) => f or (r.tab == c and r.status == "checking"))
    all {
      not(me.left),
      waiting or s.confirmed != me.account,
      go((
        if (s.cookie == me.account)
          s.with("confirmed", s.cookie).with("requests", s.requests.foldl(List(), (l, r) =>
            l.append(if (r.tab == c and r.status == "checking")
              r.with("status", "sent").with("account", s.cookie) else r)))
        else reset(s, c, s.cookie, s.cookie == 0)
      ).with("last", NO_LAST).with("act", act("check", c, 0, 0, s.cookie))),
    }
  }

  // Another window signs in (as account 1 or 2) or out (0); the cookie and the
  // confirmed account change together.
  action signIn(a: int): bool = all {
    a != s.cookie,
    s.signIns < MAX_SIGN_INS,
    go(s.with("cookie", a).with("confirmed", a).with("signIns", s.signIns + 1)
      .with("last", NO_LAST).with("act", act("signIn", 0, 0, 0, a))),
  }

  // ── Initial states ──────────────────────────────────────────────────────

  pure def serverWith(open: List[int], done: List[int]): Server = {
    pure def todo(i: int): STodo = { exists: has(open, i) or has(done, i), used: has(open, i) or has(done, i),
      title: 0, done: has(done, i), version: 1, origin: 0 }
    { list: { exists: true, name: 0, version: 1 }, todos: TODO_IDS.mapBy(todo),
      open: open, done: done, keys: NO_KEYS }
  }

  // Tab 2 ticked todo 1 and then renamed it (versions 2 and 3); tab 1 loaded
  // before that, so it still shows version 1.
  pure def changedByTab2(srv: Server): Server =
    srv.with("todos", srv.todos.set(1, srv.todos.get(1).with("done", true).with("title", 1)
      .with("version", 3))).with("open", without(srv.open, 1))
      .with("done", List(1).concat(srv.done))

  action init = {
    nondet base = Set(serverWith(List(1, 2), List()), serverWith(List(1, 2), List(3)),
      serverWith(List(1, 2, 3), List())).oneOf()
    nondet behind = Set(false, true).oneOf()
    val srv = if (behind) changedByTab2(base) else base
    pure def tab(todos: List[Entry], others: bool): Tab =
      { account: 1, epoch: 0, left: false, opened: true,
        row: { present: true, name: 0, version: 1 },
        detail: { present: true, status: "ready", loaded: true, refreshFailed: false,
                  todos: todos },
        q: List(), request: -1, attempt: 0, draft: NO_DRAFT, idByKey: NO_KEYS,
        loadSeq: 0, saves: 0, inFlight: 0, reload: false, recovery: false,
        others: others, mismatch: false, dataEpoch: 0 }
    val tab2s = if (behind) Set({ tab: 2, itm: 1, version: 2 }, { tab: 2, itm: 1, version: 3 })
      else Set()
    s' = { server: srv, cookie: 1, confirmed: 1, signIns: 0,
      tabs: Map(1 -> tab(serverEntries(base), behind), 2 -> tab(serverEntries(srv), false)),
      requests: List(), loads: List(),
      nextKey: 1, nextText: 1, nextUid: 1,
      history: TODO_IDS.filter(i => base.todos.get(i).exists)
        .map(i => { itm: i, version: 1, title: 0, done: base.todos.get(i).done })
        .union(Set({ itm: LIST, version: 1, title: 0, done: false }))
        .union(if (behind) Set({ itm: 1, version: 2, title: 0, done: true },
          { itm: 1, version: 3, title: 1, done: true }) else Set()),
      own: tab2s, known: tab2s,
      submitted: Set(), saved: Set(), offered: Set(), discarded: Set(),
      overwrote: false, selfConflict: false,
      last: NO_LAST, act: act("init", 0, 0, 0, 0),
      views: Map() }.withViews()
  }

  // Parameters are drawn from what is valid in the current state: random
  // simulation slows a hundredfold when most draws leave every step disabled.
  action step = {
    nondet c = TABS.oneOf()
    val me = s.tabs.get(c)
    val n = viewTodos(me).length()
    val nOpen = viewTodos(me).select(e => not(e.done)).length()
    any {
      all { member(s, c), s.nextKey <= MAX_KEYS, nondet title = TITLES.oneOf() add(c, title) },
      all { member(s, c), n > 0, nondet i = 0.to(n - 1).oneOf() edit(c, i, "mark") },
      all { member(s, c), n > 0, nondet i = 0.to(n - 1).oneOf() edit(c, i, "delete") },
      all { member(s, c), nOpen > 1,
        nondet i = 0.to(nOpen - 1).oneOf()
        nondet index = 0.to(nOpen - 1).oneOf()
        move(c, i, index) },
      all { member(s, c), n > 0, nondet i = 0.to(n - 1).oneOf() startDraft(c, i) },
      startListDraft(c),
      all { me.draft.open, nondet title = TITLES.oneOf() submitDraft(c, title) },
      cancelDraft(c), deleteList(c), elsewhere(c), open(c), retry(c), answer(c), timeOut(c),
      check(c),
      all { s.requests.length() > 0, nondet r = s.requests.indices().filter(x => s.requests[x].status == "sent").oneOf() apply(r) },
      all { RETRY_AFTER_RESET, s.requests.length() > 0,
        nondet r = s.requests.indices().oneOf() orphanRetry(r) },
      all { s.loads.length() > 0, nondet l = s.loads.indices().filter(x => s.loads[x].status == "sent").oneOf() loadRead(l) },
      all { s.loads.length() > 0, nondet l = s.loads.indices().filter(x => s.loads[x].status == "read").oneOf() loadAnswer(l) },
      all { s.loads.length() > 0, nondet l = s.loads.indices().filter(x => s.loads[x].status != "answered").oneOf() loadFail(l) },
      all { s.signIns < MAX_SIGN_INS, nondet a = 0.to(2).filter(x => x != s.cookie).oneOf() signIn(a) },
    }
  }

  // ── Invariants ──────────────────────────────────────────────────────────

  // Spec (lists): edits made elsewhere are never silently overwritten, late
  // applies included.
  val noSilentOverwrite = not(s.overwrote)

  // D7: a queued edit or an open rename holds the version the Member saw,
  // moved on only by this tab's own saves; a refetch moves neither.
  val versionsAreSeenOrOwn = TABS.forall(c => {
    val me = s.tabs.get(c)
    val d = me.draft
    and {
      me.q.indices().forall(i => {
        val o = me.q[i]
        hasVersion(o.kind) implies mayEdit(s, c, opItem(me, o), o.seen, o.version)
      }),
      (d.open and d.version > 0) implies
        mayEdit(s, c, itemOf(me, d.kind, d.todo, d.key), d.seen, d.version),
    }
  })

  // Spec (dashboard, rapid edits): a tab's edits never conflict with its own
  // earlier saves, once it was told they succeeded.
  val noSelfConflict = not(s.selfConflict)

  // D7: every typed text is waiting, saved, offered again or dropped with the
  // account (reset, session end), and only one of these.
  val noTextIsLost = {
    val waiting = TABS.map(c => texts(s.tabs.get(c).q)).flatten()
    val parts = List(waiting, s.saved, s.offered, s.discarded)
    and {
      s.submitted == waiting.union(s.saved).union(s.offered).union(s.discarded),
      0.to(3).forall(i => 0.to(3).forall(j =>
        i < j implies parts[i].intersect(parts[j]) == Set())),
    }
  }

  // D7: a refused or failed save drops every later edit of its itm, with one
  // message; deleting what is already gone is a success, without one.
  val oneMessagePerFailure = {
    val x = s.last
    // A todo's own 404 on deleting it, or the list's on deleting the list.
    val deletedAlready = x.kind == "gone" and
      ((x.opKind == "delete" and x.code == "todo") or x.opKind == "deleteList")
    val silent = deletedAlready or x.kind == "ended" or x.kind == "ok"
    and {
      x.notices <= 1,
      (x.kind != "none" and not(silent)) implies x.notices == 1,
      (x.kind == "gone" and x.opKind == "delete" and x.code == "todo" and x.text.size() == 0)
        implies x.notices == 0,
      x.text.size() > 0 implies x.notices == 1,
    }
  }

  // Spec (dashboard): one failed save undoes only its own item's changes,
  // unless the list itself is gone.
  val onlyDependentsAreDropped = not(s.last.droppedOthers)

  // Spec (dashboard): a change appears at once: a queued mark or rename of a
  // todo on screen shows, as its latest one.
  val queuedChangesAreShown = TABS.forall(c => {
    val me = s.tabs.get(c)
    val todos = viewTodos(me)
    me.detail.loaded implies me.q.indices().forall(i => {
      val o = me.q[i]
      val later = me.q.indices().exists(j => j > i and opItem(me, me.q[j]) == opItem(me, o))
      val k = firstWhere(todos, e => matches(e, idOf(me, o.todo, o.key), o.key))
      ((o.kind == "mark" or o.kind == "rename") and not(later) and k != -1) implies
        (if (o.kind == "mark") todos[k].done == o.done else todos[k].title == o.title)
    })
  })

  val dependentsAreDropped = {
    val x = s.last
    val me = s.tabs.get(x.tab)
    (x.kind != "none" and x.kind != "ok" and x.kind != "ended") implies
      // The head may already be the next save, of another itm.
      me.q.indices().forall(i => opItem(me, me.q[i]) != x.itm)
  }

  // A 404 removes the itm: the todo, or for its list the whole list, which
  // is then reported deleted.
  val notFoundRemovesTheItem = {
    val x = s.last
    val me = s.tabs.get(x.tab)
    x.kind == "gone" implies (
      if (x.code == "list" or x.opKind == "deleteList")
        not(me.row.present) and not(me.detail.loaded) and me.q.select(o => ours(o)).length() == 0
      else viewTodos(me).concat(me.detail.todos).foldl(true, (f, e) => f and e.id != x.itm))
  }

  // A lost answer is repeated once, with the same key or version.
  val repeatsAreTheSame = s.requests.indices().forall(i => s.requests.indices().forall(j => {
    val a = s.requests[i]
    val b = s.requests[j]
    (i < j and a.uid == b.uid) implies and {
      a.key == b.key, a.version == b.version, a.todo == b.todo, b.attempt == 2,
      s.requests.indices().forall(k => (k > j) implies s.requests[k].uid != a.uid),
    }
  }))

  // Spec: a repeated save takes effect once (one row per addition while it exists).
  val oneRowPerAddition = TODO_IDS.forall(i => TODO_IDS.forall(j => {
    val a = s.server.todos.get(i)
    val b = s.server.todos.get(j)
    (i < j and a.exists and b.exists and a.origin != 0) implies a.origin != b.origin
  }))

  // After a reset no request starts for the old account, and nothing of it is
  // shown.
  val nothingAfterReset = and {
    // A request goes out only for the epoch its tab is in.
    s.requests.indices().forall(i => s.requests[i].epoch == s.requests[i].sentIn),
    // What a tab shows came from answers sent since its last reset. (Which
    // account they were for is the shared cookie's: loads aren't checked, D7.)
    TABS.forall(c => {
      val me = s.tabs.get(c)
      (me.row.present or me.detail.todos.length() > 0) implies me.dataEpoch == me.epoch
    }),
  }

  // Nothing left to do: queue drained, nothing in flight, no load or reload
  // due, and the list has been opened.
  def quiet(c: int): bool = {
    val me = s.tabs.get(c)
    and {
      not(me.left), me.opened, me.q.length() == 0, me.request == -1, not(me.reload),
      not(me.recovery),
      s.loads.indices().forall(l => s.loads[l].tab != c or s.loads[l].epoch != me.epoch or
        s.loads[l].status == "answered"),
    }
  }

  // D6: a move answer naming other todos than the tab knew leads to a load.
  val moveMismatchReloads = TABS.forall(c => quiet(c) implies not(s.tabs.get(c).mismatch))

  // Convergence (D13): a quiet tab of account 1 that has seen every change
  // made since its last load (no other tab's, no late one of its own) shows
  // exactly the server: the list, its todos, their versions and order.
  val quietTabsMatchTheServer = TABS.forall(c => {
    val me = s.tabs.get(c)
    val srv = s.server
    val due = quiet(c) and me.account == 1 and s.confirmed == 1 and not(me.others)
    due implies (
      if (srv.list.exists)
        me.detail.loaded and viewRow(me) == { present: true, name: srv.list.name,
          version: srv.list.version } and
        viewTodos(me).foldl(List(), (l, e) => l.append(e.with("key", 0))) == serverEntries(srv)
      else not(me.row.present) and not(me.detail.loaded))
  })

  val safety = and {
    noSilentOverwrite, versionsAreSeenOrOwn, noSelfConflict, noTextIsLost,
    oneMessagePerFailure, dependentsAreDropped, onlyDependentsAreDropped, queuedChangesAreShown,
    notFoundRemovesTheItem, repeatsAreTheSame,
    oneRowPerAddition, nothingAfterReset, moveMismatchReloads, quietTabsMatchTheServer,
  }

  // ── Witnesses: each must be reachable (its negation has a counterexample) ─

  def answered(kind: str): bool = s.last.kind == kind
  val noStale = not(answered("stale"))
  val noGone = not(answered("gone"))
  val noListGone = not(s.last.kind == "gone" and s.last.code == "list" and
    s.last.opKind != "deleteList")
  val noLimit = not(answered("limit"))
  val noInvalid = not(answered("invalid"))
  val noUnknown = not(answered("unknown"))
  val noEnded = not(answered("ended"))
  val noRetryAnswered = not(s.act.kind == "answer" and s.requests[s.act.index].attempt == 2)
  val noLateApply = not(s.act.kind == "apply" and s.requests[s.act.index].epoch ==
    s.tabs.get(s.requests[s.act.index].tab).epoch and not(awaited(s, s.act.index)))
  val noMoveMismatch = TABS.forall(c => not(s.tabs.get(c).mismatch))
  val noStaleLoad = not(s.act.kind == "loadAnswer" and s.tabs.get(s.act.tab).reload)
  val noSwitch = TABS.forall(c => s.tabs.get(c).account != 2)
  val noDeclinedRebase = not(s.last.declined)
  // Convergence is checked somewhere: a quiet, up-to-date tab of account 1.
  val noConvergedTab = TABS.forall(c => not(quiet(c) and s.tabs.get(c).account == 1 and
    s.confirmed == 1 and not(s.tabs.get(c).others) and s.tabs.get(c).q.length() == 0 and
    s.requests.length() > 2))
  // A save moved a later queued edit on (n → n + 1).
  val noRebase = TABS.forall(c => s.tabs.get(c).q.foldl(true, (f, o) => f and o.version == o.queued))
}

// The code as it stands.
module queue {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A load moves queued edits to the versions it read.
module refetch_advances_queue {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = true, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A load moves an open rename to the version it read.
module refetch_advances_draft {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = true, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// Saves go out at the version queued, ignoring this tab's own saves since.
module send_stale_version {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = true,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A success moves later edits to its version even when that isn't n + 1.
module apply_unmatched_version {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = true, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A save never moves later queued edits on.
module no_rebase {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = true,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// The repeat of an addition uses a new key.
module retry_new_key {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = true, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A repeat is sent after the store was reset.
module retry_after_reset {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = true, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A failure drops only the failed save, not later edits of the item.
module keep_dependents {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = true,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A failure offers only the failed save's own text again.
module drop_text {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = true, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = false).*
}

// A todo's 404 leaves it on screen.
module ignore_404 {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = true, IGNORE_MOVE_MISMATCH = false).*
}

// A move answer naming other todos is applied without a load.
module ignore_move_mismatch {
  import list_queue(
    REFETCH_ADVANCES_QUEUE = false, REFETCH_ADVANCES_DRAFT = false, SEND_STALE_VERSION = false,
    APPLY_UNMATCHED_VERSION = false, NO_REBASE = false,
    RETRY_NEW_KEY = false, RETRY_AFTER_RESET = false, KEEP_DEPENDENTS = false,
    DROP_TEXT = false, IGNORE_404 = false, IGNORE_MOVE_MISMATCH = true).*
}

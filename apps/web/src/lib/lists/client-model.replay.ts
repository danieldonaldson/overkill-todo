// Replays models/list_queue.qnt's traces through ListsEngine and
// MemoryListsServer (OT-013 task 8.4): two tabs, each its own engine, against
// one server, through a transport whose requests are sent, applied and
// answered in separate steps, as in the model.
//
// The model's steps become engine calls (the Member's), transport steps (a
// request applied at the server, answered, or timed out; a load read, answered
// or failed) and the account check, which lives in the store and is tested
// there (lib/auth/session.test.ts): here it is the model's decision, carried
// out as the store would (engine.reset() on a switch or a session end).
//
// After every step: every request and load the engines made matches the
// model's (arguments and outcome), and each tab's todos (order, IDs, keys,
// titles, versions, done, pending), list row, queue, open rename and messages
// (count and the texts offered again) are the model's.
//
// Timeouts: the engine runs without its timer, and a timeout step rejects the
// request as that timer would ('request timed out'); engine.test.ts checks the
// timer itself. Not part of `just test-web`: `just models` runs it.

import { readdirSync, readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'
import { ApiErrorException, SessionEndedError } from '../api/errors'
import { ListsEngine, type ListsApi, type Notice, type RenameDraft } from './engine'
import { MemoryListsServer } from './memory-server'

// ── The model's state (ITF) ───────────────────────────────────────────────

interface Entry {
  id: number
  key: number
  title: number
  version: number
  done: boolean
  pending: boolean
}
interface Row {
  present: boolean
  name: number
  version: number
}
interface Op {
  kind: string
  todo: number
  key: number
  version: number
  title: number
  done: boolean
  count: number
  text: number
}
interface Tab {
  account: number
  epoch: number
  left: boolean
  row: Row
  detail: { present: boolean; status: string; loaded: boolean; todos: Entry[] }
  q: Op[]
  request: number
  draft: { open: boolean; kind: string; version: number }
  mismatch: boolean
  reload: boolean
}
interface Req {
  tab: number
  epoch: number
  status: string
  attempt: number
  kind: string
  todo: number
  key: number
  version: number
  title: number
  done: boolean
  count: number
  above: number[]
  below: number[]
  answer: { kind: string; code: string; todo: { id: number }; order: number[] }
}
interface Load {
  tab: number
  epoch: number
  status: string
  kind: string
}
interface State {
  server: { todos: Map<number, { exists: boolean }> }
  cookie: number
  confirmed: number
  tabs: Map<number, Tab>
  requests: Req[]
  loads: Load[]
  views: Map<number, { todos: Entry[]; row: Row }>
  last: { tab: number; kind: string; notices: number; text: number[] }
  act: { kind: string; tab: number; index: number; title: number; account: number }
}

/** Decodes ITF values: big integers, maps, sets, tuples and records. */
function decode(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(decode)
  if (value && typeof value === 'object') {
    const object = value as Record<string, unknown>
    if ('#bigint' in object) return Number(object['#bigint'])
    if ('#map' in object)
      return new Map(
        (object['#map'] as [unknown, unknown][]).map(([k, v]) => [decode(k), decode(v)])
      )
    if ('#set' in object) return (object['#set'] as unknown[]).map(decode)
    if ('#tup' in object) return (object['#tup'] as unknown[]).map(decode)
    return Object.fromEntries(Object.entries(object).map(([key, v]) => [key, decode(v)]))
  }
  return value
}

function statesOf(file: string): State[] {
  const trace = JSON.parse(readFileSync(file, 'utf8')) as { states: Record<string, unknown>[] }
  return trace.states.map((state) => {
    const key = Object.keys(state).find((name) => name.endsWith('::s'))
    if (!key) throw new Error(`${file}: no state variable s`)
    return decode(state[key]) as State
  })
}

// ── The replay ────────────────────────────────────────────────────────────

const LIST = 'list-a'
const OTHER = 'list-b'
const TABS = [1, 2]
const text = (n: number) => `t${n}`
const INVALID = text(3)

const KINDS: Record<string, string> = {
  add: 'add_todo',
  mark: 'mark_todo',
  rename: 'rename_todo',
  delete: 'delete_todo',
  move: 'move_todo',
  renameList: 'rename_list',
  deleteList: 'delete_list',
  elsewhere: 'add_todo',
}
const VERSIONED = new Set(['mark', 'rename', 'delete', 'renameList', 'deleteList'])

type Outcome = { kind: string; code?: string; value?: unknown; error?: unknown }

/** A request or load the engine made, held until the trace moves it on. */
interface Call {
  tab: number
  op: string
  args: unknown[]
  run: () => unknown
  texted: boolean
  status: 'held' | 'sent' | 'applied' | 'done'
  account: number
  outcome?: Outcome
  resolve: (value: unknown) => void
  reject: (error: unknown) => void
}

const settle = () => new Promise<void>((resolve) => setImmediate(resolve))

function notFound(code: string): ApiErrorException {
  return new ApiErrorException(
    { code, message: 'Not found' },
    { status: 404, message: 'Not found' }
  )
}

async function replay(file: string, coverage: Map<string, number>): Promise<void> {
  const states = statesOf(file)
  const at = (index: number, what: string) =>
    `${file} step ${index} (${states[index].act.kind}) ${what}`
  const count = (what: string) => coverage.set(what, (coverage.get(what) ?? 0) + 1)

  const server = new MemoryListsServer({ todos: 3, idPrefix: 'new-' })
  // Model todo IDs to the server's, and model keys to the engines'.
  const ids = new Map<number, string>()
  const modelId = (id: string) => [...ids].find(([, real]) => real === id)?.[0]
  const keys = new Map<number, string>()
  const texts = new Map<number, string>()
  let lastKey = ''
  let nextKey = 0
  const newKey = () => (lastKey = `key-${++nextKey}`)

  let cookie = states[0].cookie
  let confirmed = states[0].confirmed
  let setup = true
  const saves: Call[] = []
  const loads: Call[] = []
  const notices = new Map<number, Notice[]>(TABS.map((t) => [t, []]))
  const seen = new Map<number, number>(TABS.map((t) => [t, 0]))
  const drafts = new Map<number, RenameDraft | undefined>()
  const accounts = new Map<number, number>(TABS.map((t) => [t, states[0].tabs.get(t)!.account]))
  const left = new Set<number>()

  function call(
    tab: number,
    load: boolean,
    op: string,
    args: unknown[],
    run: () => unknown,
    texted = false
  ) {
    if (setup) return Promise.resolve().then(run)
    const held = !load && confirmed !== accounts.get(tab)
    const entry: Call = {
      tab,
      op,
      args,
      run,
      texted,
      status: held ? 'held' : 'sent',
      account: cookie,
      resolve: () => {},
      reject: () => {},
    }
    ;(load ? loads : saves).push(entry)
    return new Promise((resolve, reject) => {
      entry.resolve = resolve
      entry.reject = reject
    })
  }

  const transport = (tab: number): ListsApi => ({
    list: () => {
      throw new Error('the model has no overview load')
    },
    getList: (id) => call(tab, true, 'getList', [id], () => server.getList(id)) as never,
    createList: () => {
      throw new Error('the model creates no list')
    },
    renameList: (id, version, name) =>
      call(
        tab,
        false,
        'renameList',
        [id, version, name],
        () => server.renameList(id, version, name),
        true
      ) as never,
    deleteList: (id, version, todoCount) =>
      call(tab, false, 'deleteList', [id, version, todoCount], () =>
        server.deleteList(id, version, todoCount)
      ) as never,
    addTodo: (listId, key, title) =>
      call(
        tab,
        false,
        listId === OTHER ? 'elsewhere' : 'addTodo',
        [listId, key, title],
        () => {
          const todo = server.addTodo(listId, key, title)
          // The other list only stands in for "a save elsewhere": keep it empty.
          if (listId === OTHER) server.removeTodo(OTHER, todo.id)
          return todo
        },
        listId !== OTHER
      ) as never,
    markTodo: (listId, todoId, version, done) =>
      call(tab, false, 'markTodo', [listId, todoId, version, done], () =>
        server.markTodo(listId, todoId, version, done)
      ) as never,
    renameTodo: (listId, todoId, version, title) =>
      call(
        tab,
        false,
        'renameTodo',
        [listId, todoId, version, title],
        () => server.renameTodo(listId, todoId, version, title),
        true
      ) as never,
    deleteTodo: (listId, todoId, version) =>
      call(tab, false, 'deleteTodo', [listId, todoId, version], () =>
        server.deleteTodo(listId, todoId, version)
      ) as never,
    moveTodo: (listId, todoId, above, below) =>
      call(tab, false, 'moveTodo', [listId, todoId, above, below], () =>
        server.moveTodo(listId, todoId, above, below)
      ) as never,
  })

  // At the server: 401, 400, 404, then the operation (as the model's serve).
  function serve(entry: Call): Outcome {
    if (entry.account === 0 || cookie === 0) return { kind: 'ended' }
    if (entry.texted && entry.args[entry.args.length - 1] === INVALID)
      return {
        kind: 'invalid',
        error: new ApiErrorException(
          { code: 'validation', message: 'Invalid' },
          { status: 400, message: 'Invalid' }
        ),
      }
    if (entry.account !== 1)
      return { kind: 'gone', code: 'list', error: notFound('list_not_found') }
    try {
      return { kind: 'ok', value: entry.run() }
    } catch (error) {
      if (!(error instanceof ApiErrorException)) throw error
      if (error.status === 404)
        return { kind: 'gone', code: error.code === 'todo_not_found' ? 'todo' : 'list', error }
      if (error.code === 'stale') return { kind: 'stale', error }
      if (error.code === 'limit_reached') return { kind: 'limit', error }
      throw error
    }
  }

  // ── The initial state: tab 1 may have loaded before tab 2's two changes ──

  const first = states[0]
  const entries = (tab: number) => first.tabs.get(tab)!.detail.todos
  for (const e of [...entries(1), ...entries(2)]) ids.set(e.id, `todo-${e.id}`)
  server.restore([
    {
      id: LIST,
      key: 'list-key-a',
      name: text(0),
      version: 1,
      todos: entries(1).map((e) => ({
        id: ids.get(e.id)!,
        key: `seed-${e.id}`,
        title: text(e.title),
        version: e.version,
        done: e.done,
      })),
    },
    { id: OTHER, key: 'list-key-b', name: 'other', version: 1, todos: [] },
  ])
  const engines = new Map(
    TABS.map((t) => [
      t,
      new ListsEngine({
        api: transport(t),
        newKey,
        timeoutMs: Number.POSITIVE_INFINITY,
        onNotice: (notice) => notices.get(t)!.push(notice),
      }),
    ])
  )
  await engines.get(1)!.loadList(LIST)
  const behind = JSON.stringify(entries(1)) !== JSON.stringify(entries(2))
  if (behind) {
    server.markTodo(LIST, ids.get(1)!, 1, true)
    server.renameTodo(LIST, ids.get(1)!, 2, text(1))
  }
  await engines.get(2)!.loadList(LIST)
  setup = false

  // ── Comparing ───────────────────────────────────────────────────────────

  const realId = (id: number) => (id === 0 ? null : (ids.get(id) ?? `unknown-${id}`))
  const realKey = (key: number) => (key === 0 ? undefined : keys.get(key))

  function compare(index: number) {
    const state = states[index]
    expect(saves.length, at(index, 'requests made')).toBe(state.requests.length)
    expect(loads.length, at(index, 'loads made')).toBe(state.loads.length)
    for (const t of TABS) {
      const tab = state.tabs.get(t)!
      const fresh = notices.get(t)!.slice(seen.get(t))
      seen.set(t, notices.get(t)!.length)
      if (tab.left) continue
      const where = (what: string) => at(index, `tab ${t} ${what}`)
      const view = state.views.get(t)!
      const snapshot = engines.get(t)!.snapshot()
      const detail = snapshot.details[LIST]
      if (!tab.detail.present) expect(detail, where('detail')).toBeUndefined()
      else {
        expect(detail?.status, where('status')).toBe(tab.detail.status)
        expect(
          detail.todos.map((todo) => [
            todo.id,
            todo.key,
            todo.title,
            todo.version,
            todo.done,
            todo.pending,
          ]),
          where('todos')
        ).toEqual(
          view.todos.map((e) => [
            realId(e.id),
            realKey(e.key),
            text(e.title),
            e.version,
            e.done,
            e.pending,
          ])
        )
      }
      const row = snapshot.lists.find((list) => list.id === LIST)
      if (!view.row.present) expect(row, where('list row')).toBeUndefined()
      else
        expect([row?.name, row?.version], where('list row')).toEqual([
          text(view.row.name),
          view.row.version,
        ])
      expect(snapshot.queue, where('queue')).toEqual(
        tab.q.map((op) => ({
          kind: KINDS[op.kind],
          version: VERSIONED.has(op.kind) ? op.version : undefined,
        }))
      )
      if (tab.draft.open)
        expect(drafts.get(t)?.version, where('open rename')).toBe(tab.draft.version)
      const mine = state.last.tab === t
      expect(fresh.length, where('messages')).toBe(mine ? state.last.notices : 0)
      expect(
        fresh.flatMap((notice) => (notice.restore ?? []).map((item) => item.text)).sort(),
        where('texts offered again')
      ).toEqual(mine ? state.last.text.map((id) => texts.get(id)).sort() : [])
    }
  }

  /** The request the model sent: the engine's call must match it. */
  function sent(index: number, r: number) {
    const req = states[index].requests[r]
    const entry = saves[r]
    const where = at(index, `request ${r}`)
    if (!req)
      throw new Error(
        `${where}: the engine sent ${entry.op}(${JSON.stringify(entry.args)}), the model nothing`
      )
    const todo = realId(req.todo)
    const neighbours = (list: number[]) => list.map((id) => realId(id))
    const expected: Record<string, [string, unknown[]]> = {
      add: ['addTodo', [LIST, keys.get(req.key), text(req.title)]],
      elsewhere: ['elsewhere', [OTHER, entry?.args[1], 'x']],
      mark: ['markTodo', [LIST, todo, req.version, req.done]],
      rename: ['renameTodo', [LIST, todo, req.version, text(req.title)]],
      delete: ['deleteTodo', [LIST, todo, req.version]],
      move: ['moveTodo', [LIST, todo, neighbours(req.above), neighbours(req.below)]],
      renameList: ['renameList', [LIST, req.version, text(req.title)]],
      deleteList: ['deleteList', [LIST, req.version, req.count]],
    }
    expect([entry?.op, entry?.args], where).toEqual(expected[req.kind])
    expect(entry.status === 'held' ? 'checking' : 'sent', `${where} status`).toBe(
      req.status === 'checking' ? 'checking' : 'sent'
    )
  }

  function deliver(entry: Call, reset: boolean) {
    const outcome = entry.outcome!
    entry.status = 'done'
    if (outcome.kind === 'ended') {
      // The HTTP client calls sessionEnded(), which resets the store first.
      if (reset) engines.get(entry.tab)!.reset()
      entry.reject(new SessionEndedError('Signed out'))
    } else if (outcome.kind === 'ok') entry.resolve(outcome.value)
    else if (outcome.kind === 'failed') entry.reject(new TypeError('load failed'))
    else entry.reject(outcome.error)
    count(`answer ${outcome.kind}${outcome.code ? ` ${outcome.code}` : ''}`)
  }

  compare(0)
  for (let index = 1; index < states.length; index++) {
    const before = states[index - 1]
    const state = states[index]
    const { kind, tab: t, index: i, title } = state.act
    const engine = engines.get(t)
    const todosOf = () => engine!.snapshot().details[LIST]?.todos ?? []
    const savesBefore = saves.length
    const lastOp = () => state.tabs.get(t)!.q[state.tabs.get(t)!.q.length - 1]
    switch (kind) {
      case 'add':
        engine!.addTodo(LIST, text(title))
        keys.set(lastOp().key, lastKey)
        texts.set(lastOp().text, text(title))
        break
      case 'elsewhere':
        engine!.addTodo(OTHER, 'x')
        break
      case 'mark': {
        const todo = todosOf()[i]
        engine!.markTodo(LIST, todo, !todo.done)
        break
      }
      case 'delete':
        engine!.deleteTodo(LIST, todosOf()[i])
        break
      case 'move':
        engine!.moveTodo(LIST, todosOf().filter((todo) => !todo.done)[i], title)
        break
      case 'startDraft':
        drafts.set(t, engine!.startTodoRename(LIST, todosOf()[i]))
        break
      case 'startListDraft':
        drafts.set(t, engine!.startListRename(LIST))
        break
      case 'submitDraft': {
        const grew =
          state.tabs.get(t)!.q.length > before.tabs.get(t)!.q.length ||
          state.requests.length > before.requests.length
        engine!.submitRename(drafts.get(t)!, text(title))
        drafts.set(t, undefined)
        if (grew) {
          const op = lastOp() ?? state.requests[state.requests.length - 1]
          texts.set((op as Op).text, text(title))
        }
        break
      }
      case 'cancelDraft':
        engine!.cancelRename(drafts.get(t)!)
        drafts.set(t, undefined)
        break
      case 'deleteList': {
        const op = lastOp()
        void engine!.deleteList(LIST, op.version, op.count)
        break
      }
      case 'open':
        void engine!.loadList(LIST)
        break
      case 'retry':
        engine!.retry()
        break
      case 'apply': {
        const entry = saves[i]
        entry.outcome = serve(entry)
        entry.status = 'applied'
        const answer = state.requests[i].answer
        expect(entry.outcome.kind, at(index, `request ${i} outcome`)).toBe(answer.kind)
        if (answer.kind === 'gone')
          expect(entry.outcome.code, at(index, `request ${i} 404`)).toBe(answer.code || 'todo')
        if (entry.op === 'addTodo' && entry.outcome.kind === 'ok') {
          const id = (entry.outcome.value as { id: string }).id
          const known = modelId(id)
          if (known === undefined) ids.set(answer.todo.id, id)
          else expect(known, at(index, 'todo answered')).toBe(answer.todo.id)
        }
        if (entry.op === 'moveTodo' && entry.outcome.kind === 'ok')
          expect(entry.outcome.value, at(index, 'order answered')).toEqual(
            answer.order.map((id) => realId(id))
          )
        const req = before.requests[i]
        const tab = before.tabs.get(req.tab)!
        const awaited = tab.epoch === req.epoch && tab.request !== -1
        if (!awaited) count('late apply')
        break
      }
      case 'answer': {
        const r = before.tabs.get(t)!.request
        if (saves[r].args && before.requests[r].attempt === 2) count('repeat answered')
        deliver(saves[r], state.tabs.get(t)!.epoch > before.tabs.get(t)!.epoch)
        break
      }
      case 'timeOut': {
        const entry = saves[before.tabs.get(t)!.request]
        if (entry.status !== 'done') {
          // Its outcome may still come at the server; the engine has given up.
          entry.reject(new Error('request timed out'))
          entry.resolve = () => {}
          entry.reject = () => {}
        }
        count('timeout')
        break
      }
      case 'loadRead': {
        const entry = loads[i]
        entry.outcome =
          entry.account === 0 || cookie === 0
            ? { kind: 'ended' }
            : entry.account !== 1
              ? { kind: 'gone', error: notFound('list_not_found') }
              : (() => {
                  try {
                    return { kind: 'ok', value: structuredClone(entry.run()) }
                  } catch (error) {
                    return { kind: 'gone', error }
                  }
                })()
        entry.status = 'applied'
        expect(entry.outcome.kind, at(index, `load ${i}`)).toBe(state.loads[i].kind)
        break
      }
      case 'loadAnswer':
      case 'loadFail': {
        const entry = loads[i]
        const tab = entry.tab
        if (kind === 'loadFail') entry.outcome = { kind: 'failed' }
        if (kind === 'loadAnswer' && state.tabs.get(tab)!.reload && !before.tabs.get(tab)!.reload)
          count('stale load')
        deliver(entry, state.tabs.get(tab)!.epoch > before.tabs.get(tab)!.epoch)
        break
      }
      case 'check': {
        const account = accounts.get(t)!
        if (cookie === account) {
          confirmed = cookie
          for (const entry of saves)
            if (entry.tab === t && entry.status === 'held') {
              entry.status = 'sent'
              entry.account = cookie
            }
        } else {
          // Another account (store.switchAccount) or none (session ended).
          engine!.reset()
          drafts.set(t, undefined)
          for (const entry of saves)
            if (entry.tab === t && entry.status === 'held') {
              entry.status = 'done'
              entry.reject(new SessionEndedError('Another account'))
            }
          accounts.set(t, cookie)
          if (cookie === 0) left.add(t)
          if (cookie === 2) count('account switched')
        }
        break
      }
      case 'signIn':
        cookie = state.act.account
        confirmed = cookie
        break
      default:
        throw new Error(at(index, `no replay for ${kind}`))
    }
    await settle()
    // Every request the step sent matches the model's.
    for (let r = savesBefore; r < saves.length; r++) sent(index, r)
    if (state.tabs.get(t)?.mismatch && !before.tabs.get(t)?.mismatch) count('move mismatch')
    compare(index)
    count('steps')
  }
}

describe('ListsEngine follows models/list_queue.qnt', () => {
  it('replays every exported trace, step by step', async () => {
    const dir = process.env.MODEL_TRACES_DIR
    if (!dir) throw new Error('MODEL_TRACES_DIR is unset: run this replay with `just models`')
    const files = readdirSync(dir)
      .filter((file) => file.startsWith('list_queue') && file.endsWith('.itf.json'))
      .sort()
    expect(files.length, `no list_queue traces in ${dir}`).toBeGreaterThan(0)
    const coverage = new Map<string, number>()
    for (const file of files) await replay(join(dir, file), coverage)
    console.log(`list_queue on the engine: ${files.length} traces,`, Object.fromEntries(coverage))
    for (const outcome of [
      'answer ok',
      'answer stale',
      'answer gone todo',
      'answer gone list',
      'answer limit',
      'answer invalid',
      'answer ended',
      'answer failed',
      'repeat answered',
      'late apply',
      'move mismatch',
      'stale load',
      'account switched',
      'timeout',
    ])
      expect(coverage.get(outcome) ?? 0, `no trace reached ${outcome}`).toBeGreaterThan(0)
  })
})

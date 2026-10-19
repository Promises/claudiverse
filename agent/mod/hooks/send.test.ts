// The apps' Send and Send now (claudiverse-seat 0.12.0): a JSON inbox answer
// carries each prompt's id and interrupt flag; Send queues behind main's turn,
// Send now ends that turn first; the queue is reported as prompt_queue rows,
// and only to a server that answers in JSON.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'
const ok = (status: number, text = '', type = 'text/plain') => ({ value: { status, ok: status < 300, headers: { 'content-type': type }, text } })

// A registered seat whose first inbox poll answers with `answer` once
// `release` is called. Records what the mod submits, aborts and mirrors.
function seat(on: any, answer: { text: string; type: string }) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h' })
  const clock = mock.clock(on)
  const log = { submitted: [] as string[], aborted: [] as string[], queues: [] as any[][], status: [] as (string | undefined)[] }
  let release!: () => void
  const answered = new Promise<void>((r) => (release = r))
  let polls = 0
  on('http.fetch', async (_$: any, e: any) => {
    if (e.url === `${URL}/api/sessions`) return ok(200, JSON.stringify({ id: 7 }))
    if (e.url.includes('/inbox?')) {
      expect(e.url).toContain('format=json')
      if (polls++ === 0) {
        await answered
        return ok(200, answer.text, answer.type)
      }
      return new Promise(() => {}) // later polls hold, as the server's long-poll does
    }
    if (e.url === `${URL}/api/sessions/7/mirror`)
      for (const m of JSON.parse(e.init.body).messages) if (m.type === 'prompt_queue') log.queues.push(m.queue)
    return ok(200, '{}')
  })
  // A $ noun's method is answered as { value } (the kit refuses anything else).
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.300' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async (_$: any, e: any) => { log.status.push(e.text); return { value: undefined } as any })
  on('ui.log', async () => ({ value: undefined }) as any)
  on('turn.abort', async (_$: any, e: any) => { log.aborted.push(e.turnId); return { value: undefined } as any })
  on('prompt.submit', async (_$: any, e: any) => { log.submitted.push(e.text); return { text: e.text } })
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  on('turn.start', async (_$: any, e: any) => ({ turnId: e.turnId }))
  on('turn.complete', async () => ({ text: '' }))
  return { clock, log, release }
}

const json = (prompts: unknown[]) => ({ text: JSON.stringify({ prompts }), type: 'application/json; charset=utf-8' })
const done = (turnId: string, reason: 'answer' | 'aborted' = 'answer') => ({
  turnId, answer: '', durationMs: 1, isAborted: reason === 'aborted', reason,
})
const ids = (q: any[]) => q.map((p) => `${p.id}:${p.state}`)

test("Send now ends main's turn first, then submits; the queue shows it interrupting, then gone", async ($, on) => {
  const s = seat(on, json([{ text: 'stop and do this', id: 'm1', interrupt: true }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400) // the delivery, then a flush window
  expect(s.log.aborted).toEqual(['main-1'])
  expect(s.log.submitted).toEqual([]) // not before the turn has ended
  expect(ids(s.log.queues.at(-1)!)).toEqual(['m1:interrupting'])

  await $.turn.complete(done('main-1', 'aborted'))
  await s.clock.advance(400)
  expect(s.log.submitted).toEqual(['stop and do this'])

  await $.turn.start({ text: 'stop and do this', turnId: 'main-2' })
  await s.clock.advance(400)
  expect(s.log.queues.at(-1)).toEqual([])
})

test("Send queues behind main's turn without interrupting, and leaves the queue when its turn starts", async ($, on) => {
  const s = seat(on, json([{ text: 'after this, that', id: 'm2' }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  expect(s.log.aborted).toEqual([])
  expect(s.log.submitted).toEqual(['after this, that'])
  expect(ids(s.log.queues.at(-1)!)).toEqual(['m2:queued'])

  await $.turn.complete(done('main-1'))
  await $.turn.start({ text: 'after this, that', turnId: 'main-2' })
  await s.clock.advance(400)
  expect(s.log.queues.at(-1)).toEqual([])
})

test('a queued prompt that never starts is taken off the queue once main is idle', async ($, on) => {
  const s = seat(on, json([{ text: 'dropped by some hook', id: 'm3' }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  await $.turn.complete(done('main-1'))
  await s.clock.advance(11_000)
  expect(s.log.queues.at(-1)).toEqual([])
})

test('an older server answers in text: the prompt is submitted whole and no queue row is sent', async ($, on) => {
  const s = seat(on, { text: 'plain prompt', type: 'text/plain' })
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  expect(s.log.submitted).toEqual(['plain prompt'])
  expect(s.log.aborted).toEqual([])
  expect(s.log.queues).toEqual([])
})

test('a queued prompt delivered into the running turn (no turn.start) leaves the queue on its user row', async ($, on) => {
  const s = seat(on, json([{ text: 'and name it beta', id: 'q1' }, { text: 'no pw this time', id: 'q2' }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  expect(ids(s.log.queues.at(-1)!)).toEqual(['q1:queued', 'q2:queued'])
  // Claude Code attaches both to the running turn as user rows, mid-turn.
  for (const text of ['and name it beta', 'no pw this time'])
    await $.session.append({ message: { type: 'user', role: 'user', content: [{ type: 'text', text }] }, door: 'delivery', origin: { kind: 'engine' }, uuid: `u-${text}` } as any)
  await s.clock.advance(400)
  expect(s.log.queues.at(-1)).toEqual([])
})

test('two queued prompts merged into one turn both leave the queue', async ($, on) => {
  const s = seat(on, json([{ text: 'first ask', id: 'r1' }, { text: 'second ask', id: 'r2' }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  await $.turn.complete(done('main-1'))
  await $.turn.start({ text: 'first ask\nsecond ask', turnId: 'main-2' })
  await s.clock.advance(400)
  expect(s.log.queues.at(-1)).toEqual([])
})

// The status line counts the app's sends waiting in Claude's queue (0.12.3):
// a seat's prompt box can't show it, as virtualText is not drawn in an empty box.
test('the status line counts queued app sends, and drops the count once they have started', async ($, on) => {
  const s = seat(on, json([{ text: 'first', id: 'a1' }, { text: 'second', id: 'a2' }]))
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'long work', turnId: 'main-1' })
  s.release()
  await s.clock.advance(400)
  expect(s.log.status.at(-1)).toBe('claudiverse · seat-1 · 2 queued from the app')

  await $.turn.complete(done('main-1'))
  await $.turn.start({ text: 'first', turnId: 'main-2' })
  await s.clock.advance(400)
  expect(s.log.status.at(-1)).toBe('claudiverse · seat-1 · 1 queued from the app')

  await $.turn.complete(done('main-2'))
  await $.turn.start({ text: 'second', turnId: 'main-3' })
  await s.clock.advance(400)
  expect(s.log.status.at(-1)).toBe('claudiverse · seat-1')
})

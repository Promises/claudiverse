// Every inbox poll carries the seat's readiness (claudiverse-seat 0.13.1):
// "Stop" while no turn runs, "UserPromptSubmit" while one does. A server copy
// that has just become live knows no seat's state; one that stayed idle
// through the switch must still be read idle on its next poll.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'
const ok = (status: number, text = '', type = 'text/plain') => ({ value: { status, ok: status < 300, headers: { 'content-type': type }, text } })

// A registered seat whose polls each answer 204 (nothing to deliver) once
// `release` is called; records the event each poll carried.
function seat(on: any) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h' })
  const clock = mock.clock(on)
  const events: (string | null)[] = []
  const waiting: (() => void)[] = []
  on('http.fetch', async (_$: any, e: any) => {
    if (e.url === `${URL}/api/sessions`) return ok(200, JSON.stringify({ id: 7 }))
    if (e.url.includes('/inbox?')) {
      events.push(new globalThis.URL(e.url).searchParams.get('event'))
      await new Promise<void>((r) => waiting.push(r))
      return ok(204)
    }
    return ok(200, '{}')
  })
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.316' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async () => ({ value: undefined }) as any)
  on('ui.log', async () => ({ value: undefined }) as any)
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  on('turn.start', async (_$: any, e: any) => ({ turnId: e.turnId }))
  on('turn.complete', async () => ({ text: '' }))
  // Answer the poll in flight; the mod then sends the next one.
  const answer = async () => {
    waiting.shift()?.()
    await clock.advance(50)
  }
  return { clock, events, answer }
}

const done = (turnId: string) => ({ turnId, answer: '', durationMs: 1, isAborted: false, reason: 'answer' })

test('an idle seat says Stop on every poll, not only the first', async ($, on) => {
  const s = seat(on)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await s.clock.advance(50)
  await s.answer()
  await s.answer()
  expect(s.events).toEqual(['SessionStart', 'Stop', 'Stop'])
})

test('a poll sent while a turn runs says UserPromptSubmit, and Stop again once it ends', async ($, on) => {
  const s = seat(on)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await s.clock.advance(50)
  await $.turn.start({ text: 'work', turnId: 't1' })
  await s.answer()
  await $.turn.complete(done('t1'))
  await s.answer()
  expect(s.events).toEqual(['SessionStart', 'UserPromptSubmit', 'Stop'])
})

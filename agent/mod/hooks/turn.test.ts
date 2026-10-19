// The app's Interrupt reaches main's turn, whatever an agent's turns do.
// Since 2.1.299 turn.start fires for a subagent's turns as well; up to 0.11.0
// the mod took that agent's turnId as the running turn.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'

// A registered seat whose inbox answers the first poll after `release` with
// the Interrupt (205). Returns what turn.abort was asked to abort.
function seat($: any, on: any) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h' })
  const clock = mock.clock(on)
  const aborted: string[] = []
  let release!: () => void
  const interrupt = new Promise<void>((r) => (release = r))
  let polls = 0
  on('http.fetch', async (_$: any, e: any) => {
    const ok = (status: number, text = '') => ({ value: { status, ok: status < 300, headers: {}, text } })
    if (e.url === `${URL}/api/sessions`) return ok(200, JSON.stringify({ id: 7 }))
    if (e.url.includes('/inbox?')) {
      if (polls++ === 0) {
        await interrupt
        return ok(205)
      }
      return new Promise(() => {}) // later polls hold, as the server's long-poll does
    }
    return ok(200, '{}')
  })
  // A $ noun's method is answered as { value } (the kit refuses anything else).
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.300' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async () => ({ value: undefined }) as any)
  on('ui.log', async () => ({ value: undefined }) as any)
  on('turn.abort', async (_$: any, e: any) => { aborted.push(e.turnId); return { value: undefined } as any })
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  on('turn.start', async (_$: any, e: any) => ({ turnId: e.turnId }))
  on('turn.complete', async () => ({ text: '' }))
  return { clock, aborted, release }
}

const done = (turnId: string, agentId?: string) => ({
  turnId, agentId, answer: '', durationMs: 1, isAborted: false, reason: 'answer' as const,
})

test("an Interrupt during a subagent's turn aborts main's turn", async ($, on) => {
  const s = seat($, on)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'go', turnId: 'main-1' })
  await $.turn.start({ text: 'sub', turnId: 'sub-1', agentId: 'agent-a' })
  await $.turn.complete(done('sub-1', 'agent-a'))
  s.release()
  await s.clock.settle()
  expect(s.aborted).toEqual(['main-1'])
})

test("an agent's turn after main's has ended leaves no running turn", async ($, on) => {
  const s = seat($, on)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await $.turn.start({ text: 'go', turnId: 'main-1' })
  await $.turn.complete(done('main-1'))
  await $.turn.start({ text: 'bg', turnId: 'sub-2', agentId: 'agent-b' })
  s.release()
  await s.clock.settle()
  expect(s.aborted).toEqual([])
})

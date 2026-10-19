// claudiverse-seat 0.12.1: the seat reports its mod version (the server
// restarts a seat on an older mod), and a background task leaves the apps'
// list on its completion notice, not at main's next turn end.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'
const ok = (status: number, text = '') => ({ value: { status, ok: status < 300, headers: { 'content-type': 'application/json' }, text } })

// A seat that registers (recording the registration) and mirrors (recording
// background_tasks rows). `manifest`: what its plugin.json reads as.
function seat(on: any, manifest: string | null) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h' })
  const clock = mock.clock(on)
  const log = { registration: null as any, background: [] as any[][] }
  on('http.fetch', async (_$: any, e: any) => {
    if (e.url === `${URL}/api/sessions`) {
      log.registration = JSON.parse(e.init.body)
      return ok(200, JSON.stringify({ id: 7 }))
    }
    if (e.url.includes('/inbox?')) return new Promise(() => {})
    if (e.url === `${URL}/api/sessions/7/mirror`)
      for (const m of JSON.parse(e.init.body).messages) if (m.type === 'background_tasks') log.background.push(m.tasks)
    return ok(200, '{}')
  })
  on('fs.read', async (_$: any, e: any) => {
    if (manifest !== null && e.path.endsWith('/.claude-plugin/plugin.json')) return { value: manifest } as any
    return { deny: 'no such file' } as any
  })
  // A $ noun's method is answered as { value } (the kit refuses anything else).
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.300' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async () => ({ value: undefined }) as any)
  on('ui.log', async () => ({ value: undefined }) as any)
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  on('prompt.submit', async (_$: any, e: any) => ({ text: e.text }))
  on('classic.Stop', async () => ({}))
  return { clock, log }
}

const start = ($: any) => $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })

test('the registration names the mod version from its plugin.json', async ($, on) => {
  const s = seat(on, JSON.stringify({ name: 'claudiverse-seat', version: '0.12.1' }))
  await start($)
  expect(s.log.registration.client_version).toBe('2.1.300 (Claude Code) [claudiverse-mod 0.12.1]')
})

test('an unreadable plugin.json registers as before, with no version', async ($, on) => {
  const s = seat(on, null)
  await start($)
  expect(s.log.registration.client_version).toBe('2.1.300 (Claude Code) [claudiverse-mod]')
})

test("a finished task leaves the list on its notice, and stays off when a later Stop still counts it", async ($, on) => {
  const s = seat(on, null)
  await start($)
  const shell = { id: 'b1', type: 'shell', status: 'running', description: 'long job', command: 'python3 -c ...' }
  await $.classic.Stop({ stop_hook_active: false, background_tasks: [shell] } as any)
  await s.clock.advance(400)
  expect(s.log.background.at(-1)!.map((t: any) => t.id)).toEqual(['b1'])

  await $.prompt.submit({
    text: '<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>',
    origin: { kind: 'task-notification' }, wait: false,
  } as any)
  await s.clock.advance(400)
  expect(s.log.background.at(-1)).toEqual([])

  await $.classic.Stop({ stop_hook_active: false, background_tasks: [shell] } as any)
  await s.clock.advance(400)
  expect(s.log.background.at(-1)).toEqual([])
})

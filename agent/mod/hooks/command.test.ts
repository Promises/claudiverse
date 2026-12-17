// Slash commands from the inbox (claudiverse-seat 0.13.0): /compact and
// /mcp reconnect|enable|disable <server|all> run as commands, never as
// prompts; bare /mcp and any other command are refused; a "[FROM -> TO] "
// label in front of the command (an older server's) is skipped.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'
const ok = (status: number, text = '', type = 'text/plain') => ({ value: { status, ok: status < 300, headers: { 'content-type': type }, text } })

// A registered, idle seat whose first inbox poll answers with `text`. Records
// what the mod submits as prompts, runs as commands, logs and mirrors.
function seat(on: any, text: string) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h' })
  const clock = mock.clock(on)
  const log = { submitted: [] as string[], ran: [] as string[], logged: [] as string[], idle: 0 }
  let polls = 0
  on('http.fetch', async (_$: any, e: any) => {
    if (e.url === `${URL}/api/sessions`) return ok(200, JSON.stringify({ id: 7 }))
    if (e.url.includes('/inbox?')) {
      if (polls++ === 0) return ok(200, JSON.stringify({ prompts: [{ text, id: 'c1' }] }), 'application/json')
      return new Promise(() => {}) // later polls hold, as the server's long-poll does
    }
    if (e.url === `${URL}/api/sessions/7/mirror`)
      for (const m of JSON.parse(e.init.body).messages) if (m.type === 'idle') log.idle += 1
    return ok(200, '{}')
  })
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.316' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async () => ({ value: undefined }) as any)
  on('ui.log', async (_$: any, e: any) => { log.logged.push(e.text); return { value: undefined } as any })
  on('command.run', async (_$: any, e: any) => {
    log.ran.push(`${e.command} ${e.args}`.trim())
    return { text: e.command === 'mcp' ? 'Reconnected 2 MCP servers.' : undefined }
  })
  on('prompt.submit', async (_$: any, e: any) => { log.submitted.push(e.text); return { text: e.text } })
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  return { clock, log }
}

async function deliver($: any, on: any, text: string) {
  const s = seat(on, text)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  await s.clock.advance(400)
  return s.log
}

test('/mcp reconnect all runs as a command, its answer is logged, and the seat reports idle', async ($, on) => {
  const log = await deliver($, on, '/mcp reconnect all')
  expect(log.ran).toEqual(['mcp reconnect all'])
  expect(log.submitted).toEqual([])
  expect(log.logged.some((l) => l.includes('Reconnected 2 MCP servers.'))).toBe(true)
  expect(log.idle).toBeGreaterThan(0)
})

test('/mcp enable and disable name one server', async ($, on) => {
  expect((await deliver($, on, '/mcp disable playwright')).ran).toEqual(['mcp disable playwright'])
})

test('bare /mcp would open a panel nobody can answer: refused, not run, not submitted', async ($, on) => {
  const log = await deliver($, on, '/mcp')
  expect(log.ran).toEqual([])
  expect(log.submitted).toEqual([])
  expect(log.logged.some((l) => l.includes('/mcp from the inbox was not run'))).toBe(true)
  expect(log.idle).toBeGreaterThan(0)
})

test('/mcp with a verb it does not know is refused', async ($, on) => {
  const log = await deliver($, on, '/mcp remove playwright')
  expect(log.ran).toEqual([])
  expect(log.submitted).toEqual([])
})

test('any other command is refused', async ($, on) => {
  const log = await deliver($, on, '/model opus')
  expect(log.ran).toEqual([])
  expect(log.submitted).toEqual([])
})

test('an older server\'s "[FROM -> TO] " label in front of the command is skipped', async ($, on) => {
  expect((await deliver($, on, '[Failover -> seat-1] /compact')).ran).toEqual(['compact'])
})

test('a labelled prompt that only mentions a command stays a prompt', async ($, on) => {
  const log = await deliver($, on, '[Failover -> seat-1] please run /mcp reconnect all')
  expect(log.ran).toEqual([])
  expect(log.submitted).toEqual(['[Failover -> seat-1] please run /mcp reconnect all'])
})

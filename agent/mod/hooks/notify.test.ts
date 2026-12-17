// claudiverse-seat 0.13.2: a launcher's paging opt-in (CLAUDIVERSE_NOTIFY=1) reaches the
// server at registration as notify "1"; without it the registration says nothing, so a row
// that has paging from a profile or the operator's switch is left as it is.
import { expect, mock, test } from 'claude-code/testing'

const URL = 'http://cv.test'
const ok = (status: number, text = '') => ({ value: { status, ok: status < 300, headers: { 'content-type': 'application/json' }, text } })

function seat(on: any, extraEnv: Record<string, string>) {
  mock.env(on, { CLAUDIVERSE_URL: URL, CLAUDIVERSE_TOKEN: 'tok', CLAUDIVERSE_TITLE: 'seat-1', CLAUDIVERSE_HOST: 'h', ...extraEnv })
  mock.clock(on)
  const log = { registration: null as any }
  on('http.fetch', async (_$: any, e: any) => {
    if (e.url === `${URL}/api/sessions`) {
      log.registration = JSON.parse(e.init.body)
      return ok(200, JSON.stringify({ id: 7 }))
    }
    if (e.url.includes('/inbox?')) return new Promise(() => {})
    return ok(200, '{}')
  })
  on('fs.read', async () => ({ deny: 'no such file' }) as any)
  on('session.id', async () => ({ value: 'sid-1' }) as any)
  on('session.version', async () => ({ value: { version: '2.1.332' } }) as any)
  on('command.register', async () => ({ value: {} }) as any)
  on('ui.status', async () => ({ value: undefined }) as any)
  on('ui.log', async () => ({ value: undefined }) as any)
  on('session.start', async (_$: any, e: any) => ({ cwd: e.cwd }))
  return log
}

const start = ($: any) => $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })

test('a seat launched with CLAUDIVERSE_NOTIFY=1 registers notify "1"', async ($, on) => {
  const log = seat(on, { CLAUDIVERSE_NOTIFY: '1' })
  await start($)
  expect(log.registration.notify).toBe('1')
})

test('a seat without the opt-in registers no notify key at all', async ($, on) => {
  const log = seat(on, {})
  await start($)
  expect('notify' in log.registration).toBe(false)
})

test('any value other than "1" is not an opt-in', async ($, on) => {
  const log = seat(on, { CLAUDIVERSE_NOTIFY: 'true' })
  await start($)
  expect('notify' in log.registration).toBe(false)
})

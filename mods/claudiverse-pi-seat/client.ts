// Claudiverse server access for a pi seat. Six endpoints, Bearer token, all
// agent-agnostic — the server does not know it is speaking to pi.
//
//   GET  /api/seats/whoami?claude_session_id=<id>   seat lookup
//   POST /api/sessions                              register (idempotent by session id)
//   GET  /api/seats/<title>/inbox?wait=25&format=json
//            200 {"prompts":[{text,id?,interrupt?}]} · 205 interrupt · 409 replaced
//   POST /api/sessions/<id>/mirror                  {"messages":[<claude row>...]} ≤200 rows → 202
//
// Every call is fire-and-forget friendly: failures return null and never
// throw into the agent loop.

export interface Cfg {
  url: string
  token: string
  title: string
  host?: string
  fleet?: string
  origin?: string
  tmux?: string
  profileId?: string
  profileRevision?: string
}

export interface Resp {
  status: number
  body: any
}

export async function api(cfg: Cfg, path: string, init?: RequestInit, timeoutMs = 30_000): Promise<Resp | null> {
  try {
    const r = await fetch(cfg.url + path, {
      ...init,
      headers: {
        authorization: `Bearer ${cfg.token}`,
        ...(init?.body ? { 'content-type': 'application/json' } : {}),
        ...(init?.headers as Record<string, string> | undefined),
      },
      signal: AbortSignal.timeout(timeoutMs),
    })
    const text = await r.text()
    let body: any = null
    try {
      body = text ? JSON.parse(text) : null
    } catch {
      body = text
    }
    return { status: r.status, body }
  } catch {
    return null
  }
}

export const enc = encodeURIComponent

export async function whoami(cfg: Cfg, sessionId: string): Promise<{ title: string; origin?: string } | null> {
  const r = await api(cfg, `/api/seats/whoami?claude_session_id=${enc(sessionId)}`, undefined, 3_000)
  if (!r || r.status < 200 || r.status >= 300) return null
  const s = r.body
  return s && typeof s.title === 'string' && s.title ? { title: s.title, origin: s.origin ?? undefined } : null
}

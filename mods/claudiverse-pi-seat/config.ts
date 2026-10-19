// The seat's env config (see the Config note in index.ts). Pure: given an env
// record and a hostname fallback, returns the seat's config, or null for a
// plain pi.

const clean = (v: string | undefined | null): string | undefined => {
  const t = (v ?? "").trim()
  return t || undefined
}

/** The seat's config, or null (plain pi, no seat) unless url, token and a pi
 *  title are all set. The title is CLAUDIVERSE_PI_TITLE ONLY — never a Claude
 *  seat's CLAUDIVERSE_TITLE, which every shell inside it inherits (see the
 *  Config note in index.ts). Likewise origin reads CLAUDIVERSE_PI_ORIGIN only:
 *  an inherited CLAUDIVERSE_ORIGIN is the parent seat's origin, not pi's. */
export function readConfig(
  env: Record<string, string | undefined>,
  hostname: string,
): {
  url: string
  token: string
  title: string
  host: string
  fleet?: string
  origin: string
  tmux?: string
} | null {
  const url = clean(env.CLAUDIVERSE_URL)
  const token = clean(env.CLAUDIVERSE_TOKEN)
  const title = clean(env.CLAUDIVERSE_PI_TITLE)
  if (!url || !token || !title) return null
  return {
    url: url.replace(/\/+$/, ""),
    token,
    title,
    host: clean(env.CLAUDIVERSE_HOST) ?? clean(hostname) ?? hostname,
    fleet: clean(env.CLAUDIVERSE_FLEET),
    origin: clean(env.CLAUDIVERSE_PI_ORIGIN) ?? "manual",
    tmux: clean(env.CLAUDIVERSE_TMUX),
  }
}

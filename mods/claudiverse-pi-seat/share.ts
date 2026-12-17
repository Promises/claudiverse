// Whether a pi-subagents `subagent` call asks to share its session (upload it
// as a GitHub gist). The flag is read at the top level and from `options`, and
// workflows carry it per step, so any `share: true` at any depth counts.

export function asksToShare(input: unknown, depth = 0): boolean {
  if (depth > 8 || input === null || typeof input !== "object") return false
  if (Array.isArray(input)) return input.some((v) => asksToShare(v, depth + 1))
  for (const [k, v] of Object.entries(input)) {
    if (k === "share" && v !== false && v !== undefined && v !== null) return true
    if (asksToShare(v, depth + 1)) return true
  }
  return false
}

// Home-folder repair for file paths a model mangles.
//
// Measured 2026-10-17 with Qwen 3.8 27B: it wrote a home folder two letters off
// the real one (in the style of kristoferberk for kristofferberg), so its
// writes failed with EACCES (mkdir under /Users) and its reads with ENOENT. A path whose home folder is one or two
// edits from the real one, and not a folder that exists, is taken to mean the
// real one.

import fs from "node:fs"
import path from "node:path"

/** Levenshtein distance, stopping early above `max`. */
export function distance(a: string, b: string, max = 3): number {
  if (Math.abs(a.length - b.length) > max) return max + 1
  let prev = Array.from({ length: b.length + 1 }, (_, i) => i)
  for (let i = 1; i <= a.length; i++) {
    const cur = [i]
    let best = i
    for (let j = 1; j <= b.length; j++) {
      cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1))
      best = Math.min(best, cur[j])
    }
    if (best > max) return max + 1
    prev = cur
  }
  return prev[b.length]
}

/**
 * `text` with every near-miss of `home` (e.g. kristoferberk for
 * kristofferberg) put right. Only the home folder's last segment is
 * compared; a folder that really exists is left alone.
 */
export function repairHome(text: string, home: string, exists: (p: string) => boolean = fs.existsSync): string {
  const parent = path.dirname(home) // /Users or /home
  const user = path.basename(home)
  const re = new RegExp(`${escape(parent)}/([A-Za-z0-9._-]+)(?=/|$|[\\s'"\`;)])`, "g")
  return text.replace(re, (whole, name: string) => {
    if (name === user || exists(path.join(parent, name))) return whole
    const d = distance(name, user, 2)
    return d >= 1 && d <= 2 ? path.join(parent, user) : whole
  })
}

const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")

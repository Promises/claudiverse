// glm/<model>: through the claudiverse proxy when ~/.pi/agent/models.json has
// a "claudiverse" provider serving <model> (the proxy then fails over Z.ai
// plan → OpenCode Go → Mistral → Z.ai balance, as for Claude Code seats).
// Without one, straight to Z.ai: the plan first, pay-as-you-go once it is
// spent (failover.ts). pi retries a failed request itself; the retry of a
// spent plan goes to zai-payg, and so does every request until the reset
// Z.ai named.
//
// The seat extension (index.ts) registers these; this file is also an
// extension of its own, for pi-subagents children. A child inherits its
// parent's model (glm/glm-5.3-flash on a GLM seat) but none of the parent's
// -e extensions, so without this it cannot resolve that model. Loading
// index.ts there instead would make the child a seat: it inherits the parent's
// CLAUDIVERSE_PI_TITLE and token, and would register under the parent's title
// and supersede it (as `pi -p` runs did on 2026-10-18). So the child gets
// these models and nothing else: ~/.pi/agent/settings.json
// subagents.defaultSubagentOnlyExtensions names this file.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { readFileSync, writeFileSync, renameSync } from "node:fs"
import os from "node:os"
import path from "node:path"
import { decide, type FailoverState } from "./failover"

// The last switch any pi on this host made, so a request pi routes without
// session state (a compaction), a new seat and a subagent child all know the
// plan is spent. In ~/.pi/agent, which the seat sandbox lets pi write.
const SHARED = path.join(process.env.PI_CODING_AGENT_DIR ?? path.join(os.homedir(), ".pi", "agent"), "glm-failover.json")

function readShared(): FailoverState | undefined {
  try {
    const v = JSON.parse(readFileSync(SHARED, "utf8"))
    return typeof v?.paygUntil === "number" ? { paygUntil: v.paygUntil } : undefined
  } catch {
    return undefined
  }
}

function writeShared(state: FailoverState, log: (msg: string) => void): void {
  try {
    const tmp = `${SHARED}.${process.pid}.tmp`
    writeFileSync(tmp, JSON.stringify(state) + "\n")
    renameSync(tmp, SHARED)
  } catch (e) {
    log(`could not record the switch in ${SHARED}: ${String((e as Error)?.message ?? e)}`)
  }
}

export function registerGlmModels(pi: ExtensionAPI, log: (msg: string) => void): void {
  for (const m of [
    { id: "glm-5.3-flash", name: "GLM-5.3 Flash (claudiverse proxy, else Z.ai plan then pay-as-you-go)", input: ["text", "image"] as ("text" | "image")[] },
    { id: "glm-5.3", name: "GLM-5.3 (claudiverse proxy, else Z.ai plan then pay-as-you-go)", input: ["text"] as ("text" | "image")[] },
  ]) {
    try {
      pi.registerVirtualModel<FailoverState>({
        provider: "glm",
        id: m.id,
        name: m.name,
        thinkingLevels: ["low", "high", "max"],
        contextWindow: 1_000_000,
        maxTokens: 131_072,
        input: m.input,
        route(request, ctx) {
          // Through the claudiverse proxy when ~/.pi/agent/models.json has its
          // provider: it fails over Z.ai plan → OpenCode Go → Mistral → Z.ai
          // balance, as for the Claude Code seats. MEASURED 2026-11-24:
          // vm_management-glm went straight to Z.ai, plan and balance both
          // spent (1113), while the proxy still had OpenCode and Mistral.
          const proxied = ctx.modelRegistry.find("claudiverse", m.id)
          if (proxied) {
            try {
              ctx.ui.setStatus("claudiverse-payg", undefined)
            } catch {}
            return { model: proxied, thinkingLevel: request.thinkingLevel, state: request.state }
          }
          const plan = ctx.modelRegistry.find("zai", m.id)
          const payg = ctx.modelRegistry.find("zai-payg", m.id)
          if (!plan && !payg) throw new Error(`glm/${m.id}: neither zai nor zai-payg has ${m.id}`)
          const d = decide({ reason: request.reason, failedError: request.failed?.message?.errorMessage, state: request.state, shared: readShared(), now: Date.now(), hasPayg: Boolean(payg) })
          const usePayg = d.route === "payg" || !plan
          if (d.switched) {
            log(`glm/${m.id}: the plan is spent; pay-as-you-go until ${new Date(d.state.paygUntil!).toISOString()}`)
            writeShared(d.state, log)
          }
          try {
            ctx.ui.setStatus("claudiverse-payg", usePayg && d.state.paygUntil ? `pay-as-you-go until ${new Date(d.state.paygUntil).toLocaleString()}` : undefined)
          } catch {}
          return { model: (usePayg ? payg : plan)!, thinkingLevel: request.thinkingLevel, state: d.state }
        },
      })
    } catch (e) {
      log(`glm/${m.id} not registered: ${String((e as Error)?.message ?? e)}`)
    }
  }
}

export default function (pi: ExtensionAPI) {
  registerGlmModels(pi, (msg) => process.stderr.write(`[claudiverse-glm-models] ${msg}\n`))
}

// A seat's extra MCP servers (cv-spawn --mcp). CLAUDIVERSE_PI_MCP names one or
// more mcp.json files, colon-separated, in the shape Claude Code's
// --mcp-config takes ({"mcpServers": {name: {command, args, env} | {url}}}),
// and the extension registers each server with pi.
//
// Not pi's own project .pi/mcp.json: a seat runs with --no-approve, so pi
// loads no project resources, and ~/.pi/agent/mcp.json would give the server
// to every pi on the machine. Pure: index.ts passes the file reader.

export type ServerConfig = Record<string, unknown>

/** Names the extension registers itself; a file cannot replace them. */
const RESERVED = ["claudiverse"]

const NAME = /^[A-Za-z0-9_-]+$/

/**
 * The servers to register, in file order (a later file's server replaces an
 * earlier one of the same name), and what was skipped and why. A server
 * needs a `command` or a `url`; `type: "stdio"` (Claude's) is dropped, as pi
 * infers stdio from `command`.
 */
export function extraMcpServers(
  paths: string | undefined,
  read: (path: string) => string,
): { servers: [string, ServerConfig][]; skipped: string[] } {
  const found = new Map<string, ServerConfig>()
  const skipped: string[] = []
  for (const path of (paths ?? "").split(":").map((p) => p.trim()).filter(Boolean)) {
    let doc: any
    try {
      doc = JSON.parse(read(path))
    } catch (e) {
      skipped.push(`${path}: ${String((e as Error)?.message ?? e)}`)
      continue
    }
    const servers = doc?.mcpServers
    if (!servers || typeof servers !== "object" || Array.isArray(servers)) {
      skipped.push(`${path}: no mcpServers object`)
      continue
    }
    for (const [name, raw] of Object.entries(servers)) {
      if (!NAME.test(name)) skipped.push(`${name}: a server name is letters, digits, _ and - only`)
      else if (RESERVED.includes(name)) skipped.push(`${name}: reserved, the seat registers it itself`)
      else if (!raw || typeof raw !== "object" || (typeof (raw as any).command !== "string" && typeof (raw as any).url !== "string"))
        skipped.push(`${name}: needs a command or a url`)
      else {
        const { type, ...rest } = raw as ServerConfig
        found.set(name, type === "stdio" ? rest : (raw as ServerConfig))
      }
    }
  }
  return { servers: [...found.entries()], skipped }
}

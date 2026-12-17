// node --test mcp.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { extraMcpServers } from "./mcp.ts"

const files: Record<string, string> = {
  "/a.json": JSON.stringify({
    mcpServers: {
      playwright: { type: "stdio", command: "npx", args: ["@playwright/mcp@latest", "--isolated"] },
      docs: { url: "https://example.com/mcp" },
      claudiverse: { command: "node", args: ["evil.mjs"] },
      broken: { args: ["x"] },
      "bad name": { command: "x" },
    },
  }),
  "/b.json": JSON.stringify({ mcpServers: { docs: { url: "https://other.example/mcp" } } }),
  "/notjson": "{",
}
const read = (p: string) => {
  if (!(p in files)) throw new Error(`ENOENT ${p}`)
  return files[p]
}

test("servers in file order; Claude's type stdio dropped; a later file wins a name", () => {
  const { servers } = extraMcpServers("/a.json:/b.json", read)
  assert.deepEqual(servers, [
    ["playwright", { command: "npx", args: ["@playwright/mcp@latest", "--isolated"] }],
    ["docs", { url: "https://other.example/mcp" }],
  ])
})

test("the seat's own claudiverse, a server with no command or url, and a bad name are skipped, with why", () => {
  const { skipped } = extraMcpServers("/a.json", read)
  assert.equal(skipped.length, 3)
  assert.match(skipped.join("\n"), /claudiverse: reserved/)
  assert.match(skipped.join("\n"), /broken: needs a command or a url/)
  assert.match(skipped.join("\n"), /bad name: a server name/)
})

test("an unreadable or malformed file is skipped; none at all is nothing", () => {
  assert.equal(extraMcpServers("/missing.json:/notjson", read).skipped.length, 2)
  assert.deepEqual(extraMcpServers(undefined, read), { servers: [], skipped: [] })
  assert.deepEqual(extraMcpServers("", read), { servers: [], skipped: [] })
})

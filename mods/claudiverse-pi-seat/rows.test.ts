// node --test rows.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { assistantRow, errorKind, toolResultRow, userRow, imageBlock, batches, MAX_IMAGE_B64 } from "./rows.ts"

// The message pi logged when wc3-gamelist-glm hit Z.ai's 5-hour limit, 2026-10-25.
const ZAI_LIMIT = '429: {"code":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}'
const failedRequest = {
  role: "assistant",
  content: [],
  model: "glm-5.3-flash",
  stopReason: "error",
  errorMessage: ZAI_LIMIT,
  timestamp: 1792968745337,
} as any

test("a failed request is mirrored with its error, not as a blank row", () => {
  const row = assistantRow(failedRequest, "u1") as any
  assert.deepEqual(row.message.content, [{ type: "text", text: `API Error: ${ZAI_LIMIT}` }])
  assert.equal(row.isApiErrorMessage, true)
  assert.equal(row.error, "rate_limit")
})

test("an answer carries no error", () => {
  const row = assistantRow({ ...failedRequest, content: [{ type: "text", text: "done" }], stopReason: "stop", errorMessage: undefined }, "u2") as any
  assert.deepEqual(row.message.content, [{ type: "text", text: "done" }])
  assert.equal(row.isApiErrorMessage, undefined)
  assert.equal(row.error, undefined)
})

test("errorKind", () => {
  assert.equal(errorKind(ZAI_LIMIT), "rate_limit")
  assert.equal(errorKind("Rate limit exceeded"), "rate_limit")
  assert.equal(errorKind('401: {"error":"invalid key"}'), "authentication_failed")
  assert.equal(errorKind("503: overloaded"), "server_error")
  assert.equal(errorKind("socket hang up"), "unknown")
  assert.equal(errorKind(undefined), "unknown")
})

// A pi Read of a PNG (2026-10-27, wc3-hostbot-glm): text, then the picture.
const PNG = "iVBORw0KGgo="
const readResult = {
  role: "toolResult",
  toolCallId: "call_1",
  content: [{ type: "text", text: "Read image file [image/png]" }, { type: "image", data: PNG, mimeType: "image/png" }],
  timestamp: 1792968745337,
} as any

test("a tool result with a picture carries it as Claude's image block, not as text", () => {
  const block = (toolResultRow(readResult, "t1") as any).message.content[0]
  assert.deepEqual(block.content, [
    { type: "text", text: "Read image file [image/png]" },
    { type: "image", source: { type: "base64", media_type: "image/png", data: PNG } },
  ])
})

test("a tool result without pictures stays a plain string", () => {
  const block = (toolResultRow({ ...readResult, content: [{ type: "text", text: "ok" }] }, "t2") as any).message.content[0]
  assert.equal(block.content, "ok")
})

test("a picture in the user's own message is an image block too", () => {
  const row = userRow({ role: "user", content: [{ type: "text", text: "look" }, { type: "image", data: PNG, mimeType: "image/jpeg" }] } as any, "u1") as any
  assert.deepEqual(row.message.content[1], { type: "image", source: { type: "base64", media_type: "image/jpeg", data: PNG } })
})

test("an image too large to mirror is named, not sent", () => {
  const b = imageBlock({ type: "image", data: "A".repeat(MAX_IMAGE_B64 + 4), mimeType: "image/png" } as any) as any
  assert.equal(b.type, "text")
  assert.match(b.text, /too large to mirror/)
})

test("batches split by count and by size, in order; a lone big row goes alone", () => {
  const row = (n: number) => ({ type: "user", pad: "x".repeat(n) })
  assert.deepEqual(batches([row(10), row(10), row(10)], 2, 1_000).map((b) => b.length), [2, 1])
  assert.deepEqual(batches([row(400), row(400), row(400)], 200, 1_000).map((b) => b.length), [2, 1])
  assert.deepEqual(batches([row(5_000), row(10)], 200, 1_000).map((b) => b.length), [1, 1])
  assert.deepEqual(batches([], 200, 1_000), [])
})

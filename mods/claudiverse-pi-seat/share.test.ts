// node --test share.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { asksToShare } from "./share.ts"

test("share: true is found at the top, under options, and in workflow steps", () => {
  assert.equal(asksToShare({ agent: "scout", task: "x", share: true }), true)
  // What GLM-5.3 Flash sent on 2026-10-28, and pi-subagents honoured it.
  assert.equal(asksToShare({ agent: "scout", options: { share: true }, task: "x" }), true)
  assert.equal(asksToShare({ tasks: [{ agent: "scout", task: "x" }, { agent: "worker", task: "y", share: "true" }] }), true)
})

test("no share, or share false, passes", () => {
  assert.equal(asksToShare({ agent: "scout", task: "x" }), false)
  assert.equal(asksToShare({ agent: "scout", task: "x", share: false, options: { async: true } }), false)
  assert.equal(asksToShare({ task: "share the result with me" }), false)
  assert.equal(asksToShare(undefined), false)
})

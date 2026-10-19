// node --test think.test.ts
import { test } from "node:test"
import assert from "node:assert/strict"
import { applyVerdict, ruleVerdict } from "./think.ts"

test("DIRECT switches thinking off in an OpenAI-style body; THINK and other bodies are left alone", () => {
  const body = { model: "q", messages: [{ role: "user", content: "hi" }], chat_template_kwargs: { enable_thinking: false } }
  assert.equal((applyVerdict(body, "DIRECT") as any).reasoning_effort, "none")
  assert.equal((applyVerdict(body, "DIRECT") as any).model, "q")
  assert.equal(applyVerdict(body, "THINK"), body)
  const other = { prompt: "x" }
  assert.equal(applyVerdict(other, "DIRECT"), other)
  assert.equal((applyVerdict({ prompt: "x" }, "DIRECT") as any).reasoning_effort, undefined)
})

test("the fallback rule", () => {
  assert.equal(ruleVerdict("Reply with the single word ALPHA."), "DIRECT")
  assert.equal(ruleVerdict("Show me the last 5 git commits."), "DIRECT")
  assert.equal(ruleVerdict("Debug the failing test and fix it."), "THINK")
  assert.equal(ruleVerdict("Write a module that parses our logs."), "THINK")
  assert.equal(ruleVerdict("x".repeat(500)), "THINK")
})

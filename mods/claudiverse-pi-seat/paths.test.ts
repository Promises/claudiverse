// node --test paths.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { repairHome, distance } from "./paths.ts"

const HOME = "/u/kristofferberg"
const none = () => false

test("the measured Qwen mangling is put right, in paths and in shell commands", () => {
  assert.equal(repairHome("/u/kristoferberk/Documents/projects/claudiverse/mods/x.ts", HOME, none),
    "/u/kristofferberg/Documents/projects/claudiverse/mods/x.ts")
  assert.equal(repairHome("sed -n 1,9p /u/kristoferberk/.pi/agent/a.d.ts && cat '/u/kristofferber/x'", HOME, none),
    "sed -n 1,9p /u/kristofferberg/.pi/agent/a.d.ts && cat '/u/kristofferberg/x'")
})

test("the real home, other users, far-off names and existing folders are left alone", () => {
  assert.equal(repairHome("/u/kristofferberg/a", HOME, none), "/u/kristofferberg/a")
  assert.equal(repairHome("/u/shared/x /u/alice/y", HOME, none), "/u/shared/x /u/alice/y")
  assert.equal(repairHome("/u/kristofferbergm1/x", HOME, (p) => p === "/u/kristofferbergm1"), "/u/kristofferbergm1/x")
  assert.equal(repairHome("/opt/kristoferberk/x", HOME, none), "/opt/kristoferberk/x")
})

test("distance", () => {
  assert.equal(distance("kristoferberk", "kristofferberg"), 2)
  assert.equal(distance("abc", "abc"), 0)
})

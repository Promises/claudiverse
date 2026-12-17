// node --test queue.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { kindOf, sourceOf, remove, promote, takeSteers, next, reclaim, entered, wire, widgetLines, type Item } from "./queue.ts"

const item = (id: string, kind: Item["kind"], state: Item["state"] = "queued", text = `text ${id}`): Item =>
  ({ id, text, queued_at: "2026-10-26T18:00:00.000Z", kind, source: "app", state })

test("kindOf: a Send now or deliver steer is a steer; anything else follows up", () => {
  assert.equal(kindOf({ interrupt: true }), "steer")
  assert.equal(kindOf({ deliver: "steer" }), "steer")
  assert.equal(kindOf({ deliver: "followUp" }), "followUp")
  assert.equal(kindOf({}), "followUp")
  assert.equal(sourceOf("cv"), "cv")
  assert.equal(sourceOf("nonsense"), "app")
})

test("remove: a queued entry goes; a steering one has entered; an unknown id is unknown", () => {
  const q = [item("a", "followUp"), item("b", "steer", "steering"), item("c", "followUp")]
  assert.deepEqual(remove(q, "a").queue.map((x) => x.id), ["b", "c"])
  assert.equal(remove(q, "a").result, "removed")
  assert.equal(remove(q, "b").result, "entered")
  assert.equal(remove(q, "b").queue, q)
  assert.equal(remove(q, "zz").result, "unknown")
})

test("takeSteers marks only queued steers, oldest first", () => {
  const q = [item("a", "followUp"), item("b", "steer"), item("c", "steer"), item("d", "steer", "steering")]
  const { queue, steers } = takeSteers(q)
  assert.deepEqual(steers.map((x) => x.id), ["b", "c"])
  assert.deepEqual(queue.map((x) => x.state), ["queued", "steering", "steering", "steering"])
  assert.equal(takeSteers([item("a", "followUp")]).steers.length, 0)
})

test("next: a waiting steer first, then follow-ups in order; steering entries stay with pi", () => {
  const q = [item("a", "followUp"), item("b", "steer", "steering"), item("c", "steer"), item("d", "followUp")]
  const first = next(q)
  assert.equal(first.item?.id, "c")
  assert.equal(next(first.queue).item?.id, "a")
  assert.equal(next([item("b", "steer", "steering")]).item, null)
})

test("reclaim: after an abort the steering entries are queued again, ahead of the rest", () => {
  const q = [item("a", "followUp"), item("b", "steer", "steering")]
  const { queue, reclaimed } = reclaim(q)
  assert.deepEqual(reclaimed.map((x) => x.id), ["b"])
  assert.deepEqual(queue.map((x) => `${x.id}:${x.state}`), ["b:queued", "a:queued"])
})

test("entered removes the matching entry, steering before queued", () => {
  const q = [item("a", "followUp", "queued", "same"), item("b", "steer", "steering", "same")]
  assert.deepEqual(entered(q, "same").map((x) => x.id), ["a"])
  assert.deepEqual(entered(q, "other"), q)
})

test("promote turns a queued follow-up into a steer, nothing else", () => {
  const q = [item("a", "followUp"), item("b", "steer", "steering")]
  assert.equal(promote(q, "a").queue[0].kind, "steer")
  assert.equal(promote(q, "b").ok, false)
})

test("wire and the widget", () => {
  const q = [item("a", "steer"), item("b", "followUp", "queued", "x".repeat(300))]
  assert.deepEqual(Object.keys(wire(q)[0]).sort(), ["id", "kind", "queued_at", "source", "state", "text"])
  const lines = widgetLines(q, 60)!
  assert.equal(lines.length, 3)
  assert.match(lines[1], /^1\. \[steer · app\]/)
  assert.ok(lines[2].length <= 60)
  assert.equal(widgetLines([]), undefined)
})

import { describe, expect, test } from "vitest";
import { editable, heldMessages, promptQueue, queueLabel, secondsLeft, sendNotice } from "./outbox";

describe("the seat's queue", () => {
  test("keeps the items it can show, in order, and reads any other state as queued", () => {
    const raw = [
      { id: "a", text: "first", queued_at: "2026-10-15T08:00:00.000Z", state: "interrupting" },
      { id: "b", text: "second", state: "queued" },
      { id: "c", text: "third", state: "something new" },
      { id: 4, text: "bad id" },
      { id: "e" },
      null,
    ];
    expect(promptQueue(raw)).toEqual([
      { id: "a", text: "first", queued_at: "2026-10-15T08:00:00.000Z", state: "interrupting" },
      { id: "b", text: "second", queued_at: undefined, state: "queued" },
      { id: "c", text: "third", queued_at: undefined, state: "queued" },
    ]);
  });

  test("anything but a list is an empty queue (an older server sends none)", () => {
    expect(promptQueue(undefined)).toEqual([]);
    expect(promptQueue({ queue: [] })).toEqual([]);
  });
});

describe("what a send that did not arrive tells the operator", () => {
  test("nothing once delivered; the busy hint, the refusal, or that it may not have arrived otherwise", () => {
    expect(sendNotice({ status: "delivered", message_id: "x" })).toBeNull();
    expect(sendNotice({ status: "busy", hint: "running Bash" })).toBe("Not sent: the seat is busy (running Bash). Send it again when it is idle.");
    expect(sendNotice({ status: "error", error: "only the operator's app may force a send or interrupt a seat" })).toMatch(/only the operator's app/);
    expect(sendNotice({ status: "timeout" })).toMatch(/may or may not/);
  });
});

describe("held messages", () => {
  test("keeps the items it can show, in order; anything but a list is none", () => {
    const at = "2026-10-16T08:00:15.000Z";
    expect(heldMessages([{ id: "a", text: "x", held_at: "2026-10-16T08:00:00.000Z", deliver_at: at }, { id: "b", text: "no deadline" }, null]))
      .toEqual([{ id: "a", text: "x", held_at: "2026-10-16T08:00:00.000Z", deliver_at: at }]);
    expect(heldMessages(undefined)).toEqual([]);
  });

  test("counts down in whole seconds, never below 0", () => {
    const t = Date.parse("2026-10-16T08:00:00.000Z");
    expect(secondsLeft("2026-10-16T08:00:15.000Z", t)).toBe(15);
    expect(secondsLeft("2026-10-16T08:00:15.000Z", t + 14_100)).toBe(1);
    expect(secondsLeft("2026-10-16T08:00:15.000Z", t + 20_000)).toBe(0);
  });

  test("a held Send counts as sent", () => {
    expect(sendNotice({ status: "held", message_id: "x", deliver_at: "2026-10-16T08:00:15.000Z" })).toBeNull();
  });

  test("a Send queued on a pi seat counts as sent", () => {
    expect(sendNotice({ status: "queued", message_id: "x" })).toBeNull();
  });
});

describe("a pi seat's queue (claudiverse-pi-seat 0.6.0)", () => {
  test("keeps each entry's kind, source and steering state; a Claude seat's entries gain no kind", () => {
    const raw = [
      { id: "a", text: "fix it", state: "queued", kind: "followUp", source: "cv" },
      { id: "b", text: "stop that", state: "steering", kind: "steer", source: "app" },
      { id: "c", text: "claude's", state: "queued" },
      { id: "d", text: "odd kind", state: "queued", kind: "sideways" },
    ];
    expect(promptQueue(raw)).toEqual([
      { id: "a", text: "fix it", queued_at: undefined, state: "queued", kind: "followUp", source: "cv" },
      { id: "b", text: "stop that", queued_at: undefined, state: "steering", kind: "steer", source: "app" },
      { id: "c", text: "claude's", queued_at: undefined, state: "queued" },
      { id: "d", text: "odd kind", queued_at: undefined, state: "queued" },
    ]);
  });

  test("labels say where each stands; only a waiting pi entry is editable", () => {
    const [a, b, c] = promptQueue([
      { id: "a", text: "x", state: "queued", kind: "followUp" },
      { id: "b", text: "y", state: "steering", kind: "steer" },
      { id: "c", text: "z", state: "queued" },
    ]);
    expect([a, b, c].map(queueLabel)).toEqual(["after this run", "entering the run", "in Claude's queue"]);
    expect(queueLabel({ ...a, kind: "steer" })).toBe("steers at the next step");
    expect([a, b, c].map(editable)).toEqual([true, false, false]);
  });
});

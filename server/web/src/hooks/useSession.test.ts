import { afterEach, describe, expect, test, vi } from "vitest";
import { act, cleanup, renderHook } from "@testing-library/react";

// A fake Phoenix channel: the handlers the hook binds, and what it pushes.
type Reply = { status: string; payload: unknown };
const fake = vi.hoisted(() => ({
  handlers: {} as Record<string, (payload: unknown) => void>,
  pushes: [] as { event: string; payload: unknown }[],
  reply: { status: "ok", payload: { status: "delivered", message_id: "m1" } } as Reply,
}));
vi.mock("../lib/socket", () => {
  const receiver = (r: Reply) => {
    const push = { receive: (status: string, cb: (p: unknown) => void) => { if (status === r.status) cb(r.payload); return push; } };
    return push;
  };
  const channel = {
    topic: "session:7",
    join: () => ({ receive() { return this; } }),
    on: (event: string, cb: (payload: unknown) => void) => { fake.handlers[event] = cb; },
    push: (event: string, payload: unknown) => { fake.pushes.push({ event, payload }); return receiver(fake.reply); },
    leave: () => {},
  };
  return { getSocket: () => ({ channels: [], remove: () => {}, channel: () => channel }) };
});
const { useSession } = await import("./useSession");

afterEach(() => {
  cleanup();
  fake.handlers = {};
  fake.pushes = [];
  fake.reply = { status: "ok", payload: { status: "delivered", message_id: "m1" } };
});

const item = (id: string, state = "queued") => ({ id, text: `prompt ${id}`, queued_at: "2026-10-15T08:00:00.000Z", state });

describe("useSession", () => {
  test("the seat's queue comes from the replay, then each prompt_queue row replaces it and is not a message", () => {
    const { result } = renderHook(() => useSession({ sessionId: 7, token: "t" }));
    act(() => fake.handlers.replay({ messages: [{ type: "assistant" }], prompt_queue: [item("a"), item("b")] }));
    expect(result.current.queue.map((p) => p.id)).toEqual(["a", "b"]);

    act(() => fake.handlers.message({ type: "prompt_queue", queue: [item("b", "interrupting")] }));
    expect(result.current.queue).toEqual([{ ...item("b", "interrupting") }]);
    expect(result.current.messages).toEqual([{ type: "assistant" }]);
  });

  test("the held list comes from the replay, then each held_messages row replaces it and is not a message", () => {
    const h = (id: string) => ({ id, text: `t ${id}`, held_at: "2026-10-16T08:00:00.000Z", deliver_at: "2026-10-16T08:00:15.000Z" });
    const { result } = renderHook(() => useSession({ sessionId: 7, token: "t" }));
    act(() => fake.handlers.replay({ messages: [], held: [h("a"), h("b")] }));
    expect(result.current.held.map((x) => x.id)).toEqual(["a", "b"]);
    act(() => fake.handlers.message({ type: "held_messages", held: [h("b")] }));
    expect(result.current.held).toEqual([h("b")]);
    expect(result.current.messages).toEqual([]);
  });

  test("send carries force or interrupt only when asked, and answers with the server's result", async () => {
    const { result } = renderHook(() => useSession({ sessionId: 7, token: "t" }));
    await expect(result.current.sendMessage("a")).resolves.toEqual({ status: "delivered", message_id: "m1" });
    await result.current.sendMessage("b", "force");
    await result.current.sendMessage("c", "interrupt");
    expect(fake.pushes).toEqual([
      { event: "send_message", payload: { content: "a" } },
      { event: "send_message", payload: { content: "b", force: true } },
      { event: "send_message", payload: { content: "c", interrupt: true } },
    ]);

    fake.reply = { status: "error", payload: { reason: "only the operator's app may force a send or interrupt a seat" } };
    await expect(result.current.sendMessage("d", "force")).resolves.toEqual({ status: "error", error: "only the operator's app may force a send or interrupt a seat" });
  });
});

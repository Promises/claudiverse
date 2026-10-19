import { afterEach, describe, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router-dom";
import type { HeldMessage, QueuedPrompt, SendResult } from "../lib/outbox";

// The sign-in's scope: "app" unless a test makes it an older one.
const auth = vi.hoisted(() => ({ token: "t", scope: "app" as string | null }));
vi.mock("../contexts/AuthContext", () => ({ useAuth: () => auth }));
vi.mock("../api/sessions", () => ({
  getSession: vi.fn(async () => ({ session: { id: 7, title: "seat", model: null } })),
}));
vi.mock("../api/models", () => ({ getModels: vi.fn(async () => { throw new Error("offline"); }) }));
const notify = vi.hoisted(() => ({
  cancelHeld: vi.fn(async () => ({ status: "cancelled" })),
  sendHeldNow: vi.fn(async () => ({ status: "delivered", message_id: "h1" })),
}));
vi.mock("../api/notify", () => notify);
// The channel: what the page sends, and what the seat reports.
const seat = vi.hoisted(() => ({
  queue: [] as QueuedPrompt[],
  held: [] as HeldMessage[],
  result: { status: "delivered", message_id: "m1" } as SendResult,
  sendMessage: vi.fn(),
}));
vi.mock("../hooks/useSession", () => ({
  useSession: () => ({
    messages: [],
    permissionRequests: [],
    connected: true,
    queue: seat.queue,
    held: seat.held,
    sendMessage: seat.sendMessage.mockImplementation(async () => seat.result),
    respondToPermission: vi.fn(),
    interrupt: vi.fn(),
  }),
}));
const { default: SessionPage } = await import("./SessionPage");

Element.prototype.scrollIntoView = () => {};

const open = () =>
  render(
    <MemoryRouter initialEntries={["/sessions/7"]}>
      <Routes>
        <Route path="/sessions/:id" element={<SessionPage />} />
      </Routes>
    </MemoryRouter>
  );

const type = async (text: string) => {
  const box = await screen.findByPlaceholderText("Send a message to Claude...");
  fireEvent.change(box, { target: { value: text } });
  return box as HTMLInputElement;
};

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  auth.scope = "app";
  seat.queue = [];
  seat.held = [];
  seat.result = { status: "delivered", message_id: "m1" };
});

describe("the composer", () => {
  test("an app sign-in's Send goes into Claude's queue, and Send now interrupts", async () => {
    open();
    const box = await type("next thing");
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => expect(seat.sendMessage).toHaveBeenCalledWith("next thing", "force"));
    await waitFor(() => expect(box.value).toBe(""));

    await type("do this instead");
    fireEvent.click(screen.getByRole("button", { name: "Send now" }));
    await waitFor(() => expect(seat.sendMessage).toHaveBeenLastCalledWith("do this instead", "interrupt"));
  });

  test("any other sign-in has no Send now, and its Send reaches only an idle seat", async () => {
    auth.scope = "api";
    open();
    await type("hello");
    expect(screen.queryByRole("button", { name: "Send now" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => expect(seat.sendMessage).toHaveBeenCalledWith("hello", "send"));
  });

  test("a send the seat did not get keeps the text and says why", async () => {
    auth.scope = "api";
    seat.result = { status: "busy", hint: "running Bash" };
    open();
    const box = await type("hello");
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    expect(await screen.findByRole("status")).toHaveProperty("textContent", "Not sent: the seat is busy (running Bash). Send it again when it is idle.");
    expect(box.value).toBe("hello");
  });
});

describe("the Outbox", () => {
  test("shows the seat's queue, an interrupting prompt as such, and offers no cancel", async () => {
    seat.queue = [
      { id: "a", text: "stop and do this", state: "interrupting" },
      { id: "b", text: "then this", state: "queued" },
    ];
    open();
    const outbox = await screen.findByRole("region", { name: "Outbox" });
    expect([...outbox.querySelectorAll("li")].map((li) => li.textContent)).toEqual([
      "stop and do thisinterrupting…",
      "then thisin Claude's queue",
    ]);
    expect(outbox.querySelector("button")).toBeNull();
  });

  test("is not shown while the queue is empty", async () => {
    open();
    await screen.findByPlaceholderText("Send a message to Claude...");
    expect(screen.queryByRole("region", { name: "Outbox" })).toBeNull();
  });
});

describe("held Sends in the Outbox", () => {
  const soon = () => new Date(Date.now() + 12_000).toISOString();

  test("come first, with their countdown, Cancel and Send now; the queue after", async () => {
    seat.held = [{ id: "h1", text: "held one", deliver_at: soon() }];
    seat.queue = [{ id: "q1", text: "queued one", state: "queued" }];
    open();
    const outbox = await screen.findByRole("region", { name: "Outbox" });
    const items = [...outbox.querySelectorAll("li")];
    expect(items[0].textContent).toMatch(/^held onesending in 1[12] sSend nowCancel$/);
    expect(items[1].textContent).toBe("queued onein Claude's queue");

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(notify.cancelHeld).toHaveBeenCalledWith("h1"));
    fireEvent.click(screen.getAllByRole("button", { name: "Send now" }).find((b) => outbox.contains(b))!);
    await waitFor(() => expect(notify.sendHeldNow).toHaveBeenCalledWith("h1"));
  });

  test("a cancel that came too late says so", async () => {
    seat.held = [{ id: "h1", text: "held one", deliver_at: soon() }];
    notify.cancelHeld.mockResolvedValueOnce({ status: "too_late" });
    open();
    fireEvent.click(await screen.findByRole("button", { name: "Cancel" }));
    expect(await screen.findByRole("status")).toHaveProperty("textContent", "Too late: it has already gone to the seat.");
  });

  test("a held Send clears the box: it was sent", async () => {
    seat.result = { status: "held", message_id: "h2", deliver_at: soon() };
    open();
    const box = await type("wait for it");
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => expect(box.value).toBe(""));
    expect(screen.queryByRole("status")).toBeNull();
  });
});

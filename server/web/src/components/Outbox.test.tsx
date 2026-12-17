import { afterEach, describe, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import Outbox from "./Outbox";
import type { QueuedPrompt } from "../lib/outbox";

afterEach(cleanup);

const props = () => ({ held: [], onCancel: vi.fn(), onSendNow: vi.fn(), onDelete: vi.fn(), onSteer: vi.fn() });

describe("the Outbox's pi seat entries", () => {
  test("a waiting follow-up can be made to steer or deleted; a steer only deleted", () => {
    const p = props();
    const queue: QueuedPrompt[] = [
      { id: "f", text: "follow", state: "queued", kind: "followUp", source: "cv" },
      { id: "s", text: "steer", state: "queued", kind: "steer", source: "app" },
    ];
    render(<Outbox queue={queue} {...p} />);
    const steers = screen.getAllByRole("button", { name: "Steer" });
    const deletes = screen.getAllByRole("button", { name: "Delete" });
    expect(steers).toHaveLength(1);
    expect(deletes).toHaveLength(2);
    fireEvent.click(steers[0]);
    fireEvent.click(deletes[1]);
    expect(p.onSteer).toHaveBeenCalledWith("f");
    expect(p.onDelete).toHaveBeenCalledWith("s");
  });

  test("an entry entering the run, and a Claude seat's entry, have no buttons", () => {
    const queue: QueuedPrompt[] = [
      { id: "g", text: "going in", state: "steering", kind: "steer" },
      { id: "c", text: "claude's", state: "queued" },
    ];
    render(<Outbox queue={queue} {...props()} />);
    expect(screen.queryByRole("button")).toBeNull();
    expect(screen.getByText("entering the run")).toBeTruthy();
    expect(screen.getByText("in Claude's queue")).toBeTruthy();
  });
});

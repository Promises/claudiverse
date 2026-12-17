import { afterEach, describe, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import KeepOnlineSwitch from "./KeepOnlineSwitch";

const state = vi.hoisted(() => ({ keep_online: false as boolean | undefined }));
vi.mock("../api/seatSettings", () => ({
  getSeatSetting: vi.fn(async (title: string) => ({ title, accept_all: false, keep_online: state.keep_online })),
  setKeepOnline: vi.fn(async (title: string, on: boolean) => ({ title, accept_all: false, keep_online: on })),
}));
const api = await import("../api/seatSettings");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  state.keep_online = false;
});

describe("KeepOnlineSwitch", () => {
  test("a GLM seat offers it, and one click turns it on", async () => {
    render(<KeepOnlineSwitch title="flasher" model="glm-5.3[1m]" canChange />);
    fireEvent.click(await screen.findByRole("button", { name: "Keep online…" }));
    await screen.findByText("Keep online: ON");
    expect(api.setKeepOnline).toHaveBeenCalledWith("flasher", true);
  });

  test("not offered for a seat that is not GLM, nor to a sign-in that cannot change it", async () => {
    render(<KeepOnlineSwitch title="claude-seat" model="claude-opus-5-5" canChange />);
    render(<KeepOnlineSwitch title="flasher" model="glm-5.3" canChange={false} />);
    await waitFor(() => expect(api.getSeatSetting).toHaveBeenCalledTimes(2));
    expect(screen.queryByText(/Keep online/)).toBeNull();
  });

  test("on is shown to everyone, whatever the model it runs now (Sonnet while no GLM is left)", async () => {
    state.keep_online = true;
    render(<KeepOnlineSwitch title="flasher" model="claude-sonnet-5-5" canChange={false} />);
    await screen.findByText("Keep online: ON");
    expect(screen.queryByRole("button", { name: "Turn off" })).toBeNull();
  });

  test("an older server without the field reads as off", async () => {
    state.keep_online = undefined;
    render(<KeepOnlineSwitch title="flasher" model="glm-5.3" canChange />);
    await screen.findByRole("button", { name: "Keep online…" });
  });
});

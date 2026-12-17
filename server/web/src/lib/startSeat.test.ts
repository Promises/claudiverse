import { describe, expect, test } from "vitest";
import type { Host } from "../api/hosts";
import { defaultTitle, folderChoices, formProblem, modesFor, piChoices, spawnRequest, type StartSeatForm } from "./startSeat";
import { relativeTime } from "./relativeTime";

const host = (spawn: Host["spawn"], modes: string[] = []): Host => ({
  name: "box", online: true, seats: 0, roots: ["/home/me/projects"], version: "0.13.0", modes, spawn, last_seen_at: null,
});
const form: StartSeatForm = { path: "/home/me/projects/app", title: "app", mode: "auto", model: "haiku", pooled: true };

// The M5's agent since 0.19: GLM through pi.
const PI_SPAWN = {
  options: ["model", "pooled", "runtime", "write", "effort"], pool_only: false, pooled: true, runtimes: ["claude", "pi"],
  pi: { models: [{ id: "zai/glm-5.3-flash", label: "GLM-5.3 Flash" }, { id: "zai/glm-5.3", label: "GLM-5.3" }],
        default_model: "zai/glm-5.3-flash", efforts: ["off", "low", "medium", "high", "max"] },
};

describe("a pi seat", () => {
  test("asks for runtime pi, the model and the thinking level; no mode of its own, no pool", () => {
    expect(spawnRequest({ ...form, mode: "plan", runtime: "pi", piModel: "zai/glm-5.3", effort: "low" }, host(PI_SPAWN)))
      .toEqual({ path: "/home/me/projects/app", title: "app", mode: "auto", runtime: "pi", model: "zai/glm-5.3", effort: "low" });
  });

  test("defaults: the machine's model, thinking high", () => {
    expect(spawnRequest({ ...form, runtime: "pi" }, host(PI_SPAWN)))
      .toEqual({ path: "/home/me/projects/app", title: "app", mode: "auto", runtime: "pi", effort: "high" });
  });

  test("is not offered by a machine without pi, or by an agent that lists no pi models; a Claude seat is asked then", () => {
    expect(piChoices(host({ options: ["model", "pooled"], pool_only: false, pooled: false }))).toBeNull();
    expect(piChoices(host({ ...PI_SPAWN, pi: undefined }))).toBeNull();
    expect(spawnRequest({ ...form, runtime: "pi" }, host({ ...PI_SPAWN, pi: undefined }))).not.toHaveProperty("runtime");
  });

  test("a model the machine does not list is left to its default", () => {
    expect(spawnRequest({ ...form, runtime: "pi", piModel: "zai/glm-9" }, host(PI_SPAWN))).not.toHaveProperty("model");
  });
});

describe("spawnRequest", () => {
  test("asks for a model and pooling where the machine's agent offers them", () => {
    expect(spawnRequest(form, host({ options: ["model", "pooled"], pool_only: false, pooled: false })))
      .toEqual({ path: "/home/me/projects/app", title: "app", mode: "auto", model: "haiku", pooled: true });
  });

  test("asks neither of an older agent: the server would refuse them", () => {
    expect(spawnRequest(form, host(null))).toEqual({ path: "/home/me/projects/app", title: "app", mode: "auto" });
  });

  test("asks nothing about pooling of a pool-only machine; its seats always use the pool", () => {
    expect(spawnRequest(form, host({ options: ["model", "pooled"], pool_only: true, pooled: true }))).not.toHaveProperty("pooled");
  });

  test("leaves the model to the machine when none is chosen", () => {
    expect(spawnRequest({ ...form, model: "" }, host({ options: ["model", "pooled"], pool_only: false, pooled: false })))
      .not.toHaveProperty("model");
  });
});

describe("the form's other rules", () => {
  test("a default name is the folder's, made safe as the host agent makes it", () => {
    expect(defaultTitle("/home/me/projects/my app (2)")).toBe("my-app-2");
    expect(defaultTitle("/home/me/projects/")).toBe("projects");
    expect(defaultTitle("/")).toBe("seat");
  });

  test("folders are each root, then its subfolders", () => {
    expect(folderChoices(["/a", "/b/"], { "/a": ["x", "y"], "/b/": ["z"] })).toEqual(["/a", "/a/x", "/a/y", "/b/", "/b/z"]);
  });

  test("modes are the machine's, in the form's order; all four from an older agent", () => {
    expect(modesFor(host(null, ["plan", "auto"])).map((m) => m.id)).toEqual(["auto", "plan"]);
    expect(modesFor(host(null)).map((m) => m.id)).toEqual(["auto", "default", "acceptEdits", "plan"]);
  });

  test("a form without a folder or with a bad name says what to fix", () => {
    expect(formProblem(form)).toBeNull();
    expect(formProblem({ ...form, path: "" })).toBe("Choose a folder.");
    expect(formProblem({ ...form, title: "my seat" })).toMatch(/letters, digits/);
  });

  test("a time with or without its zone is read as the server's UTC", () => {
    const now = Date.parse("2026-10-12T12:00:00Z");
    expect(relativeTime("2026-10-12T09:00:00Z", now)).toBe("3h ago");
    expect(relativeTime("2026-10-12T09:00:00", now)).toBe("3h ago");
    expect(relativeTime("2026-10-12T11:59:50Z", now)).toBe("just now");
  });
});

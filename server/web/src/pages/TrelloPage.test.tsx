import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import TrelloPage from "./TrelloPage";
import type { TrelloGrant, TrelloSubscription, TrelloToken, TrelloWriteRequest } from "../api/trello";

// The sign-in's scope: "app" unless a test makes it an older one.
const auth = vi.hoisted(() => ({ scope: "app" as string | null, token: "panel-token", logout: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({ useAuth: () => auth }));

// The operator channel: the handler the page gave it, to push an event by hand.
const live = vi.hoisted(() => ({ onEvent: null as ((event: string, payload: Record<string, unknown>) => void) | null, topic: "" }));
vi.mock("../hooks/useOperatorEvents", () => ({
  useOperatorEvents: (_token: string | null, _events: readonly string[], onEvent: (e: string, p: Record<string, unknown>) => void, topic: string) => {
    live.onEvent = onEvent;
    live.topic = topic;
  },
}));

const request = (extra: Partial<TrelloWriteRequest> = {}): TrelloWriteRequest => ({
  id: 7, session_id: 11, seat_title: "seat-a", board: "abcd1234", board_name: "Roadmap", board_url: "https://trello.com/b/abcd1234",
  reason: "file the release checklist", status: "open", decided_at: null,
  inserted_at: "2026-11-10T09:00:00Z", updated_at: "2026-11-10T09:00:00Z", ...extra,
});

const grant = (id: number, seat_title: string, extra: Partial<TrelloGrant> = {}): TrelloGrant => ({
  id, seat_title, board: "abcd1234", board_name: "Roadmap", request_id: null, granted_at: "2026-11-01T10:00:00Z", ...extra,
});

const token = (extra: Partial<TrelloToken> = {}): TrelloToken => ({
  id: 1, label: "personal", member_id: "m1", username: "example-user", full_name: "Example User", can_write: true,
  permissions: "read, write", expires_at: null, boards_count: 12, serving: ["abcd1234"], status: "ok", last_error: null,
  checked_at: "2026-11-10T08:00:00Z", ...extra,
});

const subscription = (extra: Partial<TrelloSubscription> = {}): TrelloSubscription => ({
  title: "trello:abcd1234", seats: ["seat-a"], board: "abcd1234", board_name: "Roadmap",
  token: { id: 1, label: "personal", can_write: true }, reached: true, unreached: null, last_read_at: "2026-11-10T08:30:00Z", ...extra,
});

const session = (title: string, status: "running" | "stopped") => ({
  id: title.length, title, display_title: null, type: "sidecar", mode: "json", status, model: null, working_directory: null, inserted_at: "2026-11-01T00:00:00Z",
});

type Reply = [number, unknown?];

/** What the fake server answers, per "METHOD /path"; a test replaces any of them. */
let routes: Record<string, (body: unknown) => Reply>;
let calls: { method: string; path: string; body: unknown }[];

beforeEach(() => {
  calls = [];
  routes = {
    "GET /api/trello/write_requests": () => [200, { requests: [request(), request({ id: 5, seat_title: "seat-old", status: "denied", decided_at: "2026-11-02T10:00:00Z" })] }],
    "GET /api/trello/grants": () => [200, { grants: [grant(3, "seat-a")] }],
    "GET /api/trello/subscriptions": () => [200, { subscriptions: [subscription()] }],
    "GET /api/trello/tokens": () => [200, { tokens: [token()], vault_configured: true }],
    "GET /api/trello/boards": () => [200, {
      boards: [{ short_link: "abcd1234", name: "Roadmap", workspace: "Team", last_activity: null, url: "https://trello.com/b/abcd1234/roadmap", token: { id: 1, label: "personal", can_write: true }, writable: true }],
    }],
    "GET /api/sessions": () => [200, { sessions: [session("seat-a", "running"), session("seat-b", "stopped")] }],
  };
  vi.stubGlobal("fetch", vi.fn(async (url: string, init: RequestInit = {}) => {
    const method = init.method ?? "GET";
    const path = new URL(url).pathname;
    const body = init.body ? JSON.parse(String(init.body)) : undefined;
    calls.push({ method, path, body });
    const route = routes[`${method} ${path}`];
    const [status, reply] = route ? route(body) : [404, { error: "no route in the test" }];
    return status === 204 ? new Response(null, { status }) : new Response(JSON.stringify(reply ?? {}), { status });
  }));
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  auth.scope = "app";
  live.onEvent = null;
});

const page = () => render(<MemoryRouter><TrelloPage /></MemoryRouter>);
const writes = (method: string) => calls.filter((c) => c.method === method);
const section = (name: string) => screen.getByRole("region", { name });

test("each section with its rows: the open request, the grant, the board's watchers, the token", async () => {
  page();
  const ask = await screen.findByLabelText("seat-a asks to write to Roadmap");
  expect(within(ask).getByText("file the release checklist")).toBeTruthy();
  expect(within(ask).getByRole("link", { name: "Roadmap" }).getAttribute("href")).toBe("https://trello.com/b/abcd1234");
  // The decided one sits folded away below, not among the open.
  expect(within(section("Write requests")).getByText("Decided in the last 30 days (1)")).toBeTruthy();
  expect(within(section("Write requests")).getAllByRole("button", { name: "Approve" })).toHaveLength(1);

  expect(within(section("Write grants")).getByLabelText("seat-a may write to Roadmap")).toBeTruthy();

  const subs = section("Board subscriptions");
  expect(within(subs).getByText("trello:abcd1234")).toBeTruthy();
  expect(within(subs).getByText("whole board")).toBeTruthy();
  expect(within(subs).getByRole("button", { name: "Remove trello:abcd1234 from seat-a" })).toBeTruthy();

  const tok = within(section("Tokens")).getByLabelText("Token personal");
  expect(within(tok).getByText("Example User @example-user")).toBeTruthy();
  expect(within(tok).getByText("read, write")).toBeTruthy();
  expect(within(tok).getByText("12")).toBeTruthy();
  expect(live.topic).toBe("operator:human_requests");
});

test("approve: POSTs to the request's approve, the row turns approved, and its grant appears", async () => {
  routes["POST /api/trello/write_requests/7/approve"] = () => [200, { request: request({ status: "approved", decided_at: "2026-11-10T10:00:00Z" }), grant: grant(9, "seat-a", { board: "abcd1234", request_id: 7 }) }];
  routes["GET /api/trello/grants"] = () => [200, { grants: [] }];
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Approve" }));
  await waitFor(() => expect(writes("POST").map((c) => c.path)).toEqual(["/api/trello/write_requests/7/approve"]));
  expect(await screen.findByLabelText("seat-a on Roadmap: approved")).toBeTruthy();
  expect(screen.queryByRole("button", { name: "Approve" })).toBeNull();
  expect(within(section("Write grants")).getByLabelText("seat-a may write to Roadmap")).toBeTruthy();
});

test("deny: POSTs to the request's deny, the row turns denied, and no grant appears", async () => {
  routes["POST /api/trello/write_requests/7/deny"] = () => [200, { request: request({ status: "denied", decided_at: "2026-11-10T10:00:00Z" }) }];
  routes["GET /api/trello/grants"] = () => [200, { grants: [] }];
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Deny" }));
  await waitFor(() => expect(writes("POST").map((c) => c.path)).toEqual(["/api/trello/write_requests/7/deny"]));
  expect(await screen.findByLabelText("seat-a on Roadmap: denied")).toBeTruthy();
  expect(within(section("Write grants")).getByText("No seat may write to Trello.")).toBeTruthy();
});

test("a refusal is shown on its row with its status and the server's words", async () => {
  routes["POST /api/trello/write_requests/7/approve"] = () => [409, { error: "that request was already decided" }];
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Approve" }));
  expect(await screen.findByText("409: that request was already decided")).toBeTruthy();
});

test("revoke asks on the page first, then DELETEs the grant and drops its row", async () => {
  const confirm = vi.fn(() => true);
  vi.stubGlobal("confirm", confirm);
  routes["DELETE /api/trello/grants/3"] = () => [204];
  page();
  const row = await screen.findByLabelText("seat-a may write to Roadmap");
  fireEvent.click(within(row).getByRole("button", { name: "Revoke" }));
  expect(writes("DELETE")).toHaveLength(0);
  expect(within(row).getByText("Revoke seat-a's write access to Roadmap?")).toBeTruthy();
  fireEvent.click(within(row).getByRole("button", { name: "Revoke access" }));
  await waitFor(() => expect(screen.queryByLabelText("seat-a may write to Roadmap")).toBeNull());
  expect(writes("DELETE").map((c) => c.path)).toEqual(["/api/trello/grants/3"]);
  expect(confirm).not.toHaveBeenCalled();
});

test("stale grants are those whose seat is not running; the bulk revoke lists and revokes exactly those", async () => {
  routes["GET /api/trello/grants"] = () => [200, {
    grants: [grant(3, "seat-a"), grant(4, "seat-b", { board: "wxyz9876", board_name: "Ops" }), grant(6, "seat-gone")],
  }];
  routes["DELETE /api/trello/grants/4"] = () => [204];
  routes["DELETE /api/trello/grants/6"] = () => [204];
  page();
  const grants = within(await screen.findByRole("region", { name: "Write grants" }));
  await grants.findByLabelText("seat-b may write to Ops");
  // seat-a runs; seat-b is stopped; seat-gone is no seat at all.
  expect(within(grants.getByLabelText("seat-a may write to Roadmap")).queryByText("not running")).toBeNull();
  expect(within(grants.getByLabelText("seat-b may write to Ops")).getByText("not running")).toBeTruthy();
  expect(within(grants.getByLabelText("seat-gone may write to Roadmap")).getByText("not running")).toBeTruthy();

  fireEvent.click(grants.getByRole("button", { name: "Revoke stale grants" }));
  const ask = grants.getByRole("group", { name: "Confirm revoking stale grants" });
  expect(within(ask).getAllByRole("listitem").map((li) => li.textContent)).toEqual(["seat-b on Ops", "seat-gone on Roadmap"]);
  expect(writes("DELETE")).toHaveLength(0);

  fireEvent.click(within(ask).getByRole("button", { name: "Revoke 2" }));
  await waitFor(() => expect(grants.queryByLabelText("seat-gone may write to Roadmap")).toBeNull());
  expect(writes("DELETE").map((c) => c.path)).toEqual(["/api/trello/grants/4", "/api/trello/grants/6"]);
  expect(grants.getByLabelText("seat-a may write to Roadmap")).toBeTruthy();
});

test("seats that cannot be read mark no grant stale and offer no bulk revoke", async () => {
  routes["GET /api/sessions"] = () => [500, {}];
  routes["GET /api/trello/grants"] = () => [200, { grants: [grant(6, "seat-gone")] }];
  page();
  const grants = within(await screen.findByRole("region", { name: "Write grants" }));
  expect(grants.getByText(/could not be read, so no grant is marked stale/)).toBeTruthy();
  expect(grants.queryByText("not running")).toBeNull();
  expect(grants.queryByRole("button", { name: "Revoke stale grants" })).toBeNull();
});

test("no key or token secret is ever rendered, even if the server sent one", async () => {
  routes["GET /api/trello/tokens"] = () => [200, { tokens: [{ ...token(), key: "SECRET-KEY-0123456789abcdef", token: "SECRET-TOKEN-ATTAxyz" }], vault_configured: true }];
  const { container } = page();
  await screen.findByLabelText("Token personal");
  expect(container.innerHTML).not.toMatch(/SECRET-/);
  expect(container.querySelector("input[type=password]")).toBeNull();
  expect(screen.queryByLabelText(/^(key|token)$/i)).toBeNull();
});

test("a seat is given a board, and a title is taken from a seat, without touching its other titles", async () => {
  routes["POST /api/trello/assign"] = () => [200, { seat: "seat-a", watch: ["trello:abcd1234"], previous: [] }];
  routes["POST /api/trello/unassign"] = () => [200, { seat: "seat-a", watch: [], previous: ["trello:abcd1234"] }];
  page();
  const seat = (await screen.findByLabelText("Seat")) as HTMLSelectElement;
  // Only a running seat is offered.
  expect([...seat.options].map((o) => o.value)).toEqual(["", "seat-a"]);
  fireEvent.change(seat, { target: { value: "seat-a" } });
  fireEvent.change(screen.getByLabelText("Board"), { target: { value: "abcd1234" } });
  fireEvent.click(screen.getByRole("button", { name: "Add" }));
  await waitFor(() => expect(writes("POST")).toEqual([{ method: "POST", path: "/api/trello/assign", body: { seat: "seat-a", titles: ["trello:abcd1234"] } }]));
  // The watchers are read again after the change.
  await waitFor(() => expect(calls.filter((c) => c.path === "/api/trello/subscriptions")).toHaveLength(2));

  fireEvent.click(screen.getByRole("button", { name: "Remove trello:abcd1234 from seat-a" }));
  await waitFor(() => expect(writes("POST")[1]).toEqual({ method: "POST", path: "/api/trello/unassign", body: { seat: "seat-a", titles: ["trello:abcd1234"] } }));
});

test("an unread board says why, readably", async () => {
  routes["GET /api/trello/subscriptions"] = () => [200, {
    subscriptions: [subscription({ title: "trello:wxyz9876", board: "wxyz9876", board_name: null, token: null, reached: false, unreached: "no_token", last_read_at: null })],
  }];
  page();
  expect(await screen.findByText("No token reaches wxyz9876: it is not read.")).toBeTruthy();
  expect(screen.getByText("not yet")).toBeTruthy();
});

test("a token is checked, and deleted only after the page asks", async () => {
  routes["POST /api/trello/tokens/1/check"] = () => [200, { token: token() }];
  routes["DELETE /api/trello/tokens/1"] = () => [204];
  page();
  const card = await screen.findByLabelText("Token personal");
  fireEvent.click(within(card).getByRole("button", { name: "Check" }));
  await waitFor(() => expect(writes("POST").map((c) => c.path)).toEqual(["/api/trello/tokens/1/check"]));

  fireEvent.click(within(card).getByRole("button", { name: "Delete" }));
  expect(writes("DELETE")).toHaveLength(0);
  fireEvent.click(within(card).getByRole("button", { name: "Delete token" }));
  await waitFor(() => expect(writes("DELETE").map((c) => c.path)).toEqual(["/api/trello/tokens/1"]));
});

test("a request arriving on the operator channel is read in", async () => {
  page();
  await screen.findByLabelText("seat-a asks to write to Roadmap");
  routes["GET /api/trello/write_requests"] = () => [200, { requests: [request(), request({ id: 8, seat_title: "seat-b", board_name: "Ops" })] }];
  live.onEvent?.("trello_write_request", {});
  expect(await screen.findByLabelText("seat-b asks to write to Ops")).toBeTruthy();
});

test("nothing to show: each section says so", async () => {
  routes["GET /api/trello/write_requests"] = () => [200, { requests: [] }];
  routes["GET /api/trello/grants"] = () => [200, { grants: [] }];
  routes["GET /api/trello/subscriptions"] = () => [200, { subscriptions: [] }];
  routes["GET /api/trello/tokens"] = () => [200, { tokens: [], vault_configured: true }];
  page();
  expect(await screen.findByText(/No seat is asking to write/)).toBeTruthy();
  expect(screen.getByText("No seat may write to Trello.")).toBeTruthy();
  expect(screen.getByText(/No seat watches Trello/)).toBeTruthy();
  expect(screen.getByText(/No Trello token yet/)).toBeTruthy();
});

test("a load the server refuses shows its status and words in place of the sections", async () => {
  routes["GET /api/trello/tokens"] = () => [500, { error: "the vault could not be opened" }];
  page();
  expect(await screen.findByText("500: the vault could not be opened")).toBeTruthy();
  expect(screen.queryByRole("region", { name: "Write requests" })).toBeNull();
});

test("a sign-in that cannot decide is told to sign in again, and nothing is fetched", async () => {
  auth.scope = "api";
  page();
  expect(await screen.findByText(/needs a fresh sign-in/)).toBeTruthy();
  expect(calls).toHaveLength(0);
});

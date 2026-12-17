import { describe, expect, test } from "vitest";
import { byBoard, runningSeats, staleGrants, titleScope, unreachedText } from "./trello";
import type { TrelloGrant, TrelloSubscription } from "../api/trello";

const grant = (id: number, seat_title: string): TrelloGrant => ({ id, seat_title, board: "abcd1234", board_name: "Roadmap", request_id: null, granted_at: "2026-11-01T10:00:00Z" });

const sub = (title: string, board: string | null, board_name: string | null = null): TrelloSubscription => ({
  title, seats: ["seat-a"], board, board_name, token: null, reached: true, unreached: null, last_read_at: null,
});

test("runningSeats: only the seats running now, not the stopped or crashed ones", () => {
  const seats = runningSeats([
    { title: "seat-a", status: "running" },
    { title: "seat-b", status: "stopped" },
    { title: "seat-c", status: "crashed" },
  ]);
  expect([...seats]).toEqual(["seat-a"]);
});

test("staleGrants: the grants whose seat is not running, and only those", () => {
  const grants = [grant(1, "seat-a"), grant(2, "seat-b"), grant(3, "gone")];
  expect(staleGrants(grants, new Set(["seat-a"])).map((g) => g.id)).toEqual([2, 3]);
  expect(staleGrants(grants, new Set(["seat-a", "seat-b", "gone"]))).toEqual([]);
});

test("titleScope: a board, a list, a card, and the titles tied to no board", () => {
  expect(titleScope("trello:abcd1234")).toBe("whole board");
  expect(titleScope("trello:abcd1234:5f0c1a2b3c4d5e6f7a8b9c0d")).toBe("list 5f0c1a2b3c4d5e6f7a8b9c0d");
  expect(titleScope("trello:card/wxyz9876")).toBe("card wxyz9876");
  expect(titleScope("trello:@me")).toMatch(/member/);
  expect(titleScope("@trello")).toMatch(/refused/);
});

describe("unreachedText", () => {
  test("each reason in words; none when the board is read", () => {
    expect(unreachedText({ unreached: "no_token", board: "abcd1234", board_name: "Roadmap" })).toBe("No token reaches Roadmap: it is not read.");
    expect(unreachedText({ unreached: "no_token", board: "abcd1234", board_name: null })).toBe("No token reaches abcd1234: it is not read.");
    expect(unreachedText({ unreached: "boards_not_loaded", board: "abcd1234", board_name: null })).toMatch(/not loaded yet/);
    expect(unreachedText({ unreached: "card_not_resolved", board: null, board_name: null })).toMatch(/not looked up yet/);
    expect(unreachedText({ unreached: null, board: "abcd1234", board_name: null })).toBeNull();
  });
});

test("byBoard: one group per board, by name, and the titles tied to no board last", () => {
  const groups = byBoard([
    sub("trello:@me", null),
    sub("trello:zzzz1111", "zzzz1111", "Alpha"),
    sub("trello:abcd1234", "abcd1234", "Roadmap"),
    sub("trello:abcd1234:5f0c1a2b3c4d5e6f7a8b9c0d", "abcd1234", "Roadmap"),
  ]);
  expect(groups.map((g) => [g.board, g.name, g.subscriptions.length])).toEqual([
    ["zzzz1111", "Alpha", 1],
    ["abcd1234", "Roadmap", 2],
    [null, null, 1],
  ]);
});

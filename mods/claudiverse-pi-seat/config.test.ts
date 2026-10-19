// node --test config.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { readConfig } from "./config.ts"

test("a full env gives the config, with a trailing slash stripped", () => {
  const cfg = readConfig(
    {
      CLAUDIVERSE_URL: "http://claudiverse.local:4000/",
      CLAUDIVERSE_TOKEN: "tk",
      CLAUDIVERSE_PI_TITLE: "pi-seat",
      CLAUDIVERSE_HOST: "h1",
      CLAUDIVERSE_FLEET: "fleet1",
      CLAUDIVERSE_PI_ORIGIN: "auto",
      CLAUDIVERSE_TMUX: "tmx:1",
    },
    "host-arg",
  )
  assert.deepEqual(cfg, {
    url: "http://claudiverse.local:4000",
    token: "tk",
    title: "pi-seat",
    host: "h1",
    fleet: "fleet1",
    origin: "auto",
    tmux: "tmx:1",
  })
})

test("a Claude seat's inherited env gives null: no pi title, so no seat", () => {
  const cfg = readConfig(
    {
      CLAUDIVERSE_URL: "http://claudiverse.local:4000",
      CLAUDIVERSE_TOKEN: "tk",
      CLAUDIVERSE_TITLE: "the clobbered parent seat",
      CLAUDIVERSE_ORIGIN: "profile",
    },
    "host-arg",
  )
  assert.equal(cfg, null)
})

test("with both titles set, the pi title wins", () => {
  const cfg = readConfig(
    {
      CLAUDIVERSE_URL: "http://u",
      CLAUDIVERSE_TOKEN: "tk",
      CLAUDIVERSE_TITLE: "claude seat title",
      CLAUDIVERSE_PI_TITLE: "pi seat title",
    },
    "host-arg",
  )
  assert.ok(cfg)
  assert.equal(cfg.title, "pi seat title")
})

test("a whitespace-only pi title gives null", () => {
  const cfg = readConfig(
    {
      CLAUDIVERSE_URL: "http://u",
      CLAUDIVERSE_TOKEN: "tk",
      CLAUDIVERSE_PI_TITLE: "   ",
    },
    "host-arg",
  )
  assert.equal(cfg, null)
})

test("origin reads only CLAUDIVERSE_PI_ORIGIN, never CLAUDIVERSE_ORIGIN", () => {
  assert.equal(readConfig({ CLAUDIVERSE_URL: "http://u", CLAUDIVERSE_TOKEN: "tk", CLAUDIVERSE_PI_TITLE: "t", CLAUDIVERSE_ORIGIN: "profile" }, "h")?.origin, "manual")
  assert.equal(readConfig({ CLAUDIVERSE_URL: "http://u", CLAUDIVERSE_TOKEN: "tk", CLAUDIVERSE_PI_TITLE: "t", CLAUDIVERSE_PI_ORIGIN: "x" }, "h")?.origin, "x")
})

test("the host falls back to the hostname argument", () => {
  assert.equal(readConfig({ CLAUDIVERSE_URL: "http://u", CLAUDIVERSE_TOKEN: "tk", CLAUDIVERSE_PI_TITLE: "t" }, "h-arg")?.host, "h-arg")
  assert.equal(readConfig({ CLAUDIVERSE_URL: "http://u", CLAUDIVERSE_TOKEN: "tk", CLAUDIVERSE_PI_TITLE: "t", CLAUDIVERSE_HOST: " " }, "h-arg")?.host, "h-arg")
  assert.equal(readConfig({ CLAUDIVERSE_URL: "http://u", CLAUDIVERSE_TOKEN: "tk", CLAUDIVERSE_PI_TITLE: "t", CLAUDIVERSE_HOST: "h-env" }, "h-arg")?.host, "h-env")
})

// node --test test/decline.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { declineReason } from "../cv-decline.mjs";

test("a handoff opening with DECLINED: <why> declines, in plain text, emphasis or a heading", () => {
  assert.equal(declineReason("DECLINED: needs Docker, which this slot has none of\n\nmore"), "needs Docker, which this slot has none of");
  assert.equal(declineReason("\n\n**DECLINED:** out of my lane"), "out of my lane");
  assert.equal(declineReason("## DECLINED — the base moved"), "the base moved");
  assert.equal(declineReason("DECLINED:"), "(no reason given)");
  assert.equal(declineReason("DECLINED: not applicable to this lane: needs Docker"), "not applicable to this lane: needs Docker");
});

test("a form-style 'not applicable' / 'n/a' / 'none' / 'no' is no decline", () => {
  // norgips-v1-t40626, 2026-11-10, verbatim: it had done the validation.
  assert.equal(declineReason("DECLINED: not applicable. Validation of #40473 (H4) done; verdict below.\n\n# body"), null);
  for (const why of ["not applicable", "Not applicable.", "n/a", "N/A.", "na", "none", "None; work done below", "no", "No."])
    assert.equal(declineReason(`DECLINED: ${why}`), null, why);
});

test("anything else is no decline: a lowercase mention, another first line, nothing at all", () => {
  assert.equal(declineReason("Declined to re-run the gate: it is not mine\nDECLINED: x"), null);
  assert.equal(declineReason("# handoff\nDECLINED: later line"), null);
  assert.equal(declineReason(""), null);
  assert.equal(declineReason(undefined), null);
});

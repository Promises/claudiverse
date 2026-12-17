// cv-decline.mjs — whether a worker's handoff declines its task (cv-runner).
// Pure, so test/decline.test.mjs can check it.
//
// A decline is a handoff whose first non-blank line is "DECLINED: <why>":
// uppercase DECLINED plus a separator, optionally in markdown emphasis or a
// heading, so a handoff that merely begins "Declined to re-run X" is not one.
//
// A worker filling the handoff in like a form writes "DECLINED: not
// applicable" meaning there is no decline. MEASURED 2026-11-10:
// norgips-v1-t40626 validated H4 in full, opened its handoff with
// "DECLINED: not applicable. Validation of #40473 (H4) done; verdict below.",
// and its runner released the task and never claimed it again, leaving the
// lane's only Haiku slot idle. So "not applicable", "n/a", "none" or "no",
// as the whole reason or closed by a full stop or semicolon, is not a
// decline; "not applicable to this lane: needs Docker" still is.

const DECLINE_RE = /^[#>*_\s]*DECLINED[*_]*\s*[:—–-][*_]*\s*(.*)$/;
const NO_DECLINE_RE = /^(?:not applicable|n\/?a|none|no)\s*(?:[.;]\s|[.;!]?\s*$)/i;

/** The decline's reason, or null when `body` (a handoff) declines nothing. */
export function declineReason(body) {
  const first = String(body ?? "").split("\n").find((l) => l.trim()) ?? "";
  const m = first.match(DECLINE_RE);
  if (!m) return null;
  const why = m[1].replace(/[*_]+$/, "").trim();
  if (NO_DECLINE_RE.test(why)) return null;
  return why || "(no reason given)";
}

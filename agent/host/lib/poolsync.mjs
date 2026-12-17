// The relay's copy of the account pool (relay.mjs setPoolTokens): pulled from
// the server over this machine's host channel ("pool_tokens"), on join and
// every `everyMs`, so a seat keeps working when the server does not.
//
// 🔴 PULL ONLY, NEVER REFRESH. The server refreshes a token near expiry before
// it answers; refresh tokens rotate, so a refresh here would lock the server
// out of the account. `pull` is the channel push and nothing else: this
// module makes no HTTP call of its own.
// 🔴 MEMORY ONLY. The reply goes to the relay and nowhere else: never written
// to disk, never logged (labels and counts are).
export function createPoolSync({ pull, relay, everyMs, log = () => {} }) {
  let timer = null;
  let running = false;
  let lastLabels = null;
  let failing = false;

  async function syncOnce() {
    if (running) return;
    running = true;
    try {
      const reply = await pull();
      const n = relay.setPoolTokens(reply);
      const labels = (reply?.accounts || []).map((a) => a?.label).filter((l) => typeof l === "string").join(", ");
      // A line when something changed, not every few minutes.
      if (labels !== lastLabels || failing) log(`relay: pool synced: ${n} accounts (${labels || "none"}); order ${(reply?.order || []).join(", ") || "empty"}`);
      lastLabels = labels;
      failing = false;
    } catch (e) {
      const msg = String(e?.message || e);
      if (msg.startsWith("refused:")) {
        // The server ANSWERED and said no (e.g. this host is not on its
        // CV_POOL_TOKEN_HOSTS allowlist): a policy, so the copy goes now
        // rather than living on until its tokens expire.
        relay.setPoolTokens({ accounts: [], order: [] });
        if (lastLabels !== "" || !failing) log(`relay: pool sync ${msg}; copy dropped`);
        lastLabels = "";
      } else if (!failing) {
        // No answer (disconnect, timeout): the server is away, which is what
        // the copy is for. It stays; its tokens are good until they expire.
        log(`relay: pool sync failed (${msg}); keeping the last copy`);
      }
      failing = true;
    } finally {
      running = false;
    }
  }

  return {
    syncOnce,
    start() {
      clearInterval(timer);
      timer = setInterval(syncOnce, everyMs);
      timer.unref?.();
    },
    stop() {
      clearInterval(timer);
      timer = null;
    },
  };
}

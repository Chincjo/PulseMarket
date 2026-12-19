// Shared email check — one copy so sign-in and forgot-password
// can never drift apart (2026-12-13: a double-escaped copy in
// SignIn rejected every email containing the letter "s").
export const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

// Email footers (2026-12-16). Optional mail (expiry reminders
// mentioning boosts/plans) must carry an opt-out; transactional
// mail (receipts, order/dispute notices) says why it was sent
// instead. The team sends queued mail by hand, so /admin shows
// the body WITH this footer — copy the whole thing.
export const OPTIONAL_EMAIL_FOOTER =
  "\n\n—\nPulseMarket · Support: pulsemarketsupport@gmail.com\n" +
  "You got this optional reminder because you have a listing on PulseMarket. " +
  "To stop optional emails like this, reply “unsubscribe” or turn off Boost " +
  "notifications in PulseMarket > Settings > Notifications. Order, receipt " +
  "and dispute emails still come while you have an account.";
export const TRANSACTIONAL_EMAIL_FOOTER =
  "\n\n—\nPulseMarket · Support: pulsemarketsupport@gmail.com\n" +
  "This is an account/order email about your PulseMarket activity, so it " +
  "cannot be unsubscribed while your account is open. Optional reminders " +
  "can be stopped in PulseMarket > Settings > Notifications.";
export function withEmailFooter(body, kind = "optional") {
  const text = String(body || "");
  if (text.trimEnd().endsWith(OPTIONAL_EMAIL_FOOTER.trim()) || text.trimEnd().endsWith(TRANSACTIONAL_EMAIL_FOOTER.trim())) return text;
  return text + (kind === "transactional" ? TRANSACTIONAL_EMAIL_FOOTER : OPTIONAL_EMAIL_FOOTER);
}

// 15s ceiling for auth calls so a hung connection never leaves
// "Sending…" on for ever with no retry except a reload.
export function withTimeout(promise, ms = 15000) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(
      () => reject(new Error("Network timed out — check your connection and try again.")),
      ms
    );
  });
  return Promise.race([
    promise.finally(() => {
      if (timer) clearTimeout(timer);
    }),
    timeout,
  ]);
}

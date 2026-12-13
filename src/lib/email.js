// Shared email check — one copy so sign-in and forgot-password
// can never drift apart (2026-12-13: a double-escaped copy in
// SignIn rejected every email containing the letter "s").
export const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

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

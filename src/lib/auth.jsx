// Real accounts via Supabase Auth (email + password, Google).
// The session is persisted by Supabase, so a signed-in student stays signed
// in across visits. When Supabase is not configured yet (no env keys),
// `configured` is false, `user` stays null, and the UI explains that
// accounts are being switched on — nothing is faked.
import { createContext, useContext, useEffect, useRef, useState } from "react";
import { supabase, isSupabaseConfigured } from "./supabase";
import { saveVerification } from "./store";

// Night deep check 2026-12-06: auth calls with no timeout left the
// student on "Signing in…" / "Creating account…" for ever on a hung
// connection (the same hang the 15s session race below already guards
// for getSession). Race each call against 15s; on timeout throw a
// plain error the pages show as a connection message. The timer is
// cleared once the call settles, so a late real reply is harmless.
function withTimeout(promise, ms = 15000) {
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

const AuthContext = createContext(null);

export function useAuth() {
  return useContext(AuthContext);
}

export function AuthProvider({ children }) {
  const [user, setUser] = useState(null);
  const [loading, setLoading] = useState(true);
  const configured = isSupabaseConfigured();
  // Morning deep check 2026-12-02: whether the auth-state listener
  // below has already delivered a real session. The 15s timeout
  // race used to resolve {session: null} and unconditionally
  // setUser(null) — clobbering a real session the listener had
  // already delivered and dumping a signed-in student to Welcome
  // with no further auth event to bring them back.
  const sessionSeenRef = useRef(false);

  useEffect(() => {
    if (!configured || !supabase) {
      setLoading(false);
      return;
    }
    // Milestone 20 (APP-13): a failed session read must still clear
    // loading — without the catch a network error left the app on
    // its loading screen for ever.
    // Night deep check 2026-12-01 (MINOR-6): the catch only covers
    // a REJECTED read — a hung getSession() promise never settles,
    // so loading stays true for ever and App.jsx renders "Loading
    // PulseMarket…" with no retry. Race it against a 15s timeout
    // (the same ceiling as the verification check in App.jsx):
    // on timeout the app degrades to the signed-out state and the
    // sign-in screen instead of hanging. A late real session still
    // lands through the auth-state listener below.
    // Morning deep check 2026-12-02: tag the timeout resolution so
    // it is distinguishable from a genuine null session, and ignore
    // a timeout-null when the listener already delivered a session.
    // The timer is cleared once the race settles.
    let timeoutId = null;
    const sessionTimeout = new Promise((resolve) => {
      timeoutId = setTimeout(() => resolve({ timeout: true, data: { session: null } }), 15000);
    });
    Promise.race([supabase.auth.getSession(), sessionTimeout])
      .then((res) => {
        if (timeoutId) clearTimeout(timeoutId);
        // (2026-12-12 morning check) The listener is newer than
        // this read: a slow genuine-null (or a stale user) must
        // never clobber a session the listener already delivered.
        if (sessionSeenRef.current) {
          setLoading(false);
          return;
        }
        setUser(res?.data?.session?.user ?? null);
        setLoading(false);
      })
      .catch(() => {
        if (timeoutId) clearTimeout(timeoutId);
        if (!sessionSeenRef.current) setUser(null);
        setLoading(false);
      });
    const { data: listener } = supabase.auth.onAuthStateChange(
      (event, session) => {
        sessionSeenRef.current = true;
        // (2026-12-12 morning check) Remember a recovery session
        // for the SignIn page: this event can fire before that
        // page mounts, and the link hash may already be cleaned.
        if (event === "PASSWORD_RECOVERY") {
          try {
            sessionStorage.setItem("pm-recovery", JSON.stringify({ at: Date.now(), uid: session?.user?.id || null }));
          } catch {
            // Storage unavailable — the hash check still applies.
          }
        }
        // Night deep check 2026-12-12: TOKEN_REFRESHED delivered a
        // fresh user object, re-running every [user] effect and
        // resetting mounted pages mid-checkout/admin. Keep the
        // previous object when identity is unchanged.
        setUser((prev) => {
          const next = session?.user ?? null;
          // 2026-12-29: reuse the previous object only on
          // TOKEN_REFRESHED — USER_UPDATED carries real changes
          // (metadata/email) that must reach the pages.
          return event === "TOKEN_REFRESHED" && prev && next && prev.id === next.id && prev.email === next.email ? prev : next;
        });
        // The listener is authoritative about the current auth state
        // (INITIAL_SESSION fires on subscribe), so it also clears
        // loading — a hung getSession must not hold the loading
        // screen when the session is already known.
        setLoading(false);
      }
    );
    return () => listener.subscription.unsubscribe();
  }, [configured]);

  async function signUpEmail(email, password, captchaToken, metadata) {
    const options = { ...(captchaToken ? { captchaToken } : {}), ...(metadata ? { data: metadata } : {}) };
    const { data, error } = await withTimeout(supabase.auth.signUp({ email, password, options }));
    if (error) throw error;
    return data;
  }

  async function signInEmail(email, password, captchaToken) {
    const { data, error } = await withTimeout(
      supabase.auth.signInWithPassword({
        email,
        password,
        options: captchaToken ? { captchaToken } : undefined,
      })
    );
    if (error) throw error;
    try { sessionStorage.removeItem("pm-recovery"); } catch { /* ignore */ }
    return data;
  }

  async function signInGoogle(path = "/") {
    const { data, error } = await withTimeout(
      supabase.auth.signInWithOAuth({
        provider: "google",
        options: { redirectTo: `${window.location.origin}${path}` },
      })
    );
    if (error) throw error;
    return data;
  }

  // Morning deep check 2026-12-06: supabase.auth.signOut() returns
  // {error} instead of throwing — the old code ignored it and
  // setUser(null) anyway, so a failed sign-out (offline, 5xx) looked
  // signed-out while the session stayed in storage (auth-js only
  // clears it on a 401/403/404 or a missing session, or for a
  // 'local' scope sign-out) and came back on the next load. Only
  // clear local state when the sign-out actually succeeded; on
  // error throw so the caller shows it and the student stays
  // signed in (Profile's catch already renders the message).
  // 2026-12-24: default to THIS device only ("local") — the
  // clear-my-data copy promises this device, and a plain sign-out
  // should not revoke every other device. Callers may pass
  // "others"/"global" explicitly.
  async function signOut(scope = "local") {
    try {
    if (supabase) {
      // Night deep check 2026-12-09: sign-out had no timeout while
      // sign-in/sign-up do — a hung connection left the button
      // unsettled and the student signed in with no error or retry.
      const { error } = await withTimeout(supabase.auth.signOut({ scope }));
      if (error) throw error;
    }
    // Milestone 22: the device verification copy must not survive
    // sign-out — on a shared phone the next signer would otherwise
    // inherit the previous student's record (see App.jsx).
    setUser(null);
    } finally {
      // Night check 2026-12-14: cleanup runs even if sign-out times
      // out (the background sign-out may still land) — the device
      // copy must not survive for the next signer on a shared phone.
      saveVerification(null);
      try { sessionStorage.removeItem("pm-recovery"); sessionStorage.removeItem("pm-signup-profile"); localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30 invite code must not ride to the next signer
    }
  }

  return (
    <AuthContext.Provider
      value={{
        user,
        loading,
        configured,
        signUpEmail,
        signInEmail,
        signInGoogle,
        signOut,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

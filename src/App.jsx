import { Component, Suspense, lazy, useEffect, useRef, useState } from "react";
import { Link, NavLink, Route, Routes, useLocation, useNavigate } from "react-router-dom";
const Home = lazy(() => import("./pages/Home.jsx"));
const Search = lazy(() => import("./pages/Search.jsx"));
const Sell = lazy(() => import("./pages/Sell.jsx"));
const Swap = lazy(() => import("./pages/Swap.jsx"));
const Chat = lazy(() => import("./pages/Chat.jsx"));
const ChatThread = lazy(() => import("./pages/ChatThread.jsx"));
const Checkout = lazy(() => import("./pages/Checkout.jsx"));
const OrderDetail = lazy(() => import("./pages/OrderDetail.jsx"));
const Handoff = lazy(() => import("./pages/Handoff.jsx"));
const Tracking = lazy(() => import("./pages/Tracking.jsx"));
const EvidenceLocker = lazy(() => import("./pages/EvidenceLocker.jsx"));
const Notifications = lazy(() => import("./pages/Notifications.jsx"));
const Invite = lazy(() => import("./pages/Invite.jsx"));
const Dispute = lazy(() => import("./pages/Dispute.jsx"));
const Admin = lazy(() => import("./pages/Admin.jsx"));
const Dashboard = lazy(() => import("./pages/Dashboard.jsx"));
const Wallet = lazy(() => import("./pages/Wallet.jsx"));
const Profile = lazy(() => import("./pages/Profile.jsx"));
const Plans = lazy(() => import("./pages/Plans.jsx"));
const Settings = lazy(() => import("./pages/Settings.jsx"));
const Verify = lazy(() => import("./pages/Verify.jsx"));
const Welcome = lazy(() => import("./pages/Welcome.jsx"));
const SignIn = lazy(() => import("./pages/SignIn.jsx"));
const SignUp = lazy(() => import("./pages/SignUp.jsx"));
const ForgotPassword = lazy(() => import("./pages/ForgotPassword.jsx"));
const ListingDetail = lazy(() => import("./pages/ListingDetail.jsx"));
const Legal = lazy(() => import("./pages/Legal.jsx"));
import { CopySupportEmail, LegalLinks, Logo } from "./components/ui.jsx";
import { GraceBall } from "./components/GracePicker.jsx";
import { getSettings, getVerification, saveVerification } from "./lib/store";
import { fetchVerificationRowChecked, saveVerificationRow } from "./lib/listings";
import { fetchUnreadCount } from "./lib/notifications";
import { runAutoReleaseCheck, runReservationExpirySweep } from "./lib/autoRelease";
import {
  clearGraceCache,
  clearGraceOfferCache,
  getGraceCache,
  getGraceOfferCache,
  isGraceOfferLive,
  isGracePickerClosed,
  onGracePickerClosedChange,
  refreshGraceCache,
  refreshGraceOfferCache,
  setGracePickerClosed,
} from "./lib/grace";
import { AuthProvider, useAuth } from "./lib/auth";
import { isOwnerEmail } from "./lib/payments";

const TABS = [
  { to: "/", label: "Home", icon: "home" },
  { to: "/search", label: "Search", icon: "search" },
  { to: "/sell", label: "Sell", icon: "plus" },
  { to: "/chat", label: "Chat", icon: "chat" },
  { to: "/profile", label: "Profile", icon: "profile" },
];

const ICON_PATHS = {
  bell: <><path d="M18 16v-5a6 6 0 1 0-12 0v5l-1.7 2.6a.8.8 0 0 0 .7 1.2h14a.8.8 0 0 0 .7-1.2L18 16Z" /><path d="M10 20a2.2 2.2 0 0 0 4 0" /></>,
  settings: <><circle cx="12" cy="12" r="3.2" /><path d="M12 2.8v3M12 18.2v3M2.8 12h3M18.2 12h3M5.5 5.5l2.1 2.1M16.4 16.4l2.1 2.1M18.5 5.5l-2.1 2.1M7.6 16.4l-2.1 2.1" /></>,
  home: <><path d="m4 11 8-7 8 7" /><path d="M6.5 9.5V20h11V9.5" /><path d="M10 20v-5h4v5" /></>,
  search: <><circle cx="10.8" cy="10.8" r="6.3" /><path d="m15.5 15.5 4.7 4.7" /></>,
  plus: <path d="M12 5v14M5 12h14" />,
  chat: <path d="M21 11.5a8.5 8.5 0 0 1-8.5 8.5c-1.5 0-3-.4-4.2-1.1L3 20l1.2-5.1A8.5 8.5 0 1 1 21 11.5Z" />,
  up: <path d="m5 15 7-7 7 7" />,
  profile: <><circle cx="12" cy="8" r="4" /><path d="M4.5 20.5a7.5 7.5 0 0 1 15 0" /></>,
};

function Icon({ name, size = 28, strokeWidth = 2.2 }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={strokeWidth} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" focusable="false">
      {ICON_PATHS[name]}
    </svg>
  );
}

function applyAppearance(s) {
  const root = document.documentElement;
  const prefersDark = window.matchMedia("(prefers-color-scheme: dark)").matches;
  // Fix 10: Background Black used to force dark and override
  // Theme=Light, so Light appeared broken. Theme alone decides now.
  const dark = s.theme === "dark" || (s.theme !== "light" && prefersDark);
  root.classList.toggle("dark", dark);
  root.classList.toggle("low-data", s.lowData === true);
  root.style.colorScheme = dark ? "dark" : "light";
  // Night deep check 2026-12-09: theme-color was hard-coded dark
  // in index.html, so in light mode the browser chrome stayed
  // near-black while the page was white. Match it to the mode.
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute("content", dark ? "#0F172A" : "#F4F6F9");
}

// Night deep check 2026-11-29: an unknown URL used to silently
// render Home, so a mistyped order link landed the buyer on the
// home page with no explanation.
function NotFound() {
  return (
    <div className="py-10 text-center">
      <h1 className="text-2xl font-bold">Page not found</h1>
      <p className="mt-2 text-sm text-neutral-500">
        That link does not lead anywhere in PulseMarket — check the address and try again.
      </p>
      <Link to="/" className="mt-4 inline-block rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white">
        Back to home
      </Link>
    </div>
  );
}

function Shell() {
  const { user, loading, signOut } = useAuth();
  const navigate = useNavigate();
  const location = useLocation();
  const [verification, setVerification] = useState(() => getVerification());
  // Starts true: the full app must never render from the device
  // copy alone. A student under review (or rejected) can write
  // 'approved' into localStorage by hand, and the old code rendered
  // the whole app from that copy before the server check came back.
  // The loading screen holds until the first server check settles.
  const [verifying, setVerifying] = useState(true);
  const [unreadCount, setUnreadCount] = useState(0);
  const [unreadForUser, setUnreadForUser] = useState(null);
  // Milestone 20 (APP-16): the verification gate must never hang
  // for ever on a slow or dead connection — after ~15s the loading
  // screen gives way to a retry screen (below) instead of a blank
  // wait. Bumping verifyNonce re-runs the check.
  const [verifyTimedOut, setVerifyTimedOut] = useState(false);
  const [verifyNonce, setVerifyNonce] = useState(0);
  const [verifyCheckedFor, setVerifyCheckedFor] = useState(null);
  // Poll guards: the hourly auto-release must never run twice at once
  // (a slow check overlapping the next hour's tick), and neither poll
  // needs to run while the tab is hidden.
  const autoReleaseRunning = useRef(null); // uid currently sweeping (2026-12-30)
  const reservationSweepRunning = useRef(null);
  // Morning deep check 2026-12-02: first-check tracking for the
  // silent background re-checks — the loading screen must only show
  // for the FIRST server check of a sign-in. Background re-checks
  // (focus / visible / online / 30 min) run silently; the old code
  // set verifying=true on every run, so clicking back into the
  // window blanked the whole app to "Loading PulseMarket…" and
  // discarded in-progress page state (a half-typed Sell form, a
  // chat draft).
  const verifyUserRef = useRef(null);
  const verifyDoneRef = useRef(false);
  const verifyRunningRef = useRef(false); // 2026-12-30 first-check in flight

  // Web animations (Dec 2026): header shrink + back-to-top both
  // key off whether the page has scrolled past 24px.
  const [scrolled, setScrolled] = useState(false);
  // New page starts at the top (instant; back-to-top stays smooth).
  useEffect(() => { window.scrollTo(0, 0); }, [location.pathname]);
  useEffect(() => {
    const onScroll = () => setScrolled(window.scrollY > 24);
    onScroll();
    window.addEventListener("scroll", onScroll, { passive: true });
    return () => window.removeEventListener("scroll", onScroll);
  }, []);

  // (M56) L11: Google sign-in always lands on "/" — a signed-out
  // visitor who opened a shared listing/order link lost it. Remember
  // the deep link while signed out, and go back to it after sign-in.
  // sessionStorage, not localStorage: it dies with the tab, so a
  // stale link from an old session can never hijack a later one.
  // The redirect itself stays "/" (auth.jsx) — Supabase only allows
  // the configured redirect, so the return happens here, in-app.
  // (2026-12-12 morning check) The stored link expires after 30
  // minutes and signing out must not create one: signing out on
  // /order/<id> made the previous user's page the next sign-in's
  // destination on a shared phone.
  const wasSignedInRef = useRef(false);
  useEffect(() => {
    if (user) {
      wasSignedInRef.current = true;
      return;
    }
    if (loading) return;
    if (wasSignedInRef.current) {
      wasSignedInRef.current = false;
      try {
        sessionStorage.removeItem("pm-return-to");
      } catch {
        // Storage unavailable — nothing to clear.
      }
      return;
    }
    if (
      location.pathname === "/" ||
      location.pathname === "/signin" ||
      location.pathname === "/signup" ||
      location.pathname === "/forgot-password" ||
      location.pathname === "/privacy" ||
      location.pathname === "/terms" ||
      location.pathname === "/copyright" ||
      location.pathname === "/verify"
    ) {
      return;
    }
    try {
      sessionStorage.setItem(
        "pm-return-to",
        JSON.stringify({ path: location.pathname + location.search, at: Date.now() })
      );
    } catch {
      // Storage unavailable — the link is simply lost, as before.
    }
  }, [user, loading, location.pathname, location.search]);

  useEffect(() => {
    if (!user || loading) return;
    let dest = null;
    try {
      const raw = sessionStorage.getItem("pm-return-to");
      sessionStorage.removeItem("pm-return-to");
      const parsed = raw ? JSON.parse(raw) : null;
      if (parsed && Date.now() - parsed.at < 30 * 60 * 1000) dest = parsed.path;
    } catch {
      dest = null;
    }
    if (
      dest &&
      dest.startsWith("/") &&
      !dest.startsWith("//") &&
      !dest.startsWith("/\\") &&
      dest !== location.pathname + location.search
    ) {
      navigate(dest, { replace: true });
    }
    // Runs once per sign-in: the stored link is removed on first
    // use, so later navigations are no-ops.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user, loading]);

  // 2026-12-30: invite links carry ?invite=PM-XXXXXX — keep it on
  // this device so Verify can prefill it after signup.
  useEffect(() => {
    try {
      const code = new URLSearchParams(location.search).get("invite") || "";
      // Night 2026-12-31: stamp it — a code left on a shared phone
      // must not credit a stranger who signs up weeks later.
      if (/^PM-[A-Z0-9]{6}$/i.test(code)) {
        localStorage.setItem("pm-invite-code", code.toUpperCase());
        localStorage.setItem("pm-invite-code-at", String(Date.now()));
      } else {
        const at = Number(localStorage.getItem("pm-invite-code-at") || 0);
        if (at && Date.now() - at > 72 * 3600 * 1000) {
          localStorage.removeItem("pm-invite-code");
          localStorage.removeItem("pm-invite-code-at");
        }
      }
    } catch { /* storage unavailable */ }
  }, [location.search]);

  useEffect(() => {
    applyAppearance(getSettings());
    const mq = window.matchMedia("(prefers-color-scheme: dark)");
    const onChange = () => applyAppearance(getSettings());
    mq.addEventListener?.("change", onChange);
    return () => mq.removeEventListener?.("change", onChange);
  }, []);

  // Morning deep check 2026-12-01: the verification check runs on
  // sign-in and on retry, but never again when connectivity comes
  // back — a forged device copy (or a later rejection) could keep
  // the full app open for the session, since nothing re-runs the
  // server check until sign-out/in. Re-run it when the browser
  // comes back online; bumping verifyNonce re-runs the check above
  // (it early-returns while signed out, so this is harmless then).
  // Night deep check 2026-12-01 (MAJOR-3): the online event alone
  // misses a rejection issued mid-session while the tab stays
  // online. Re-check on window focus, when the tab becomes visible
  // again, and every 30 minutes while signed in. verifyNonce is
  // already a dep of the verification effect, and that effect never
  // bumps it itself, so these triggers cannot loop.
  useEffect(() => {
    // Night deep check 2026-12-09: browsers fire `focus` and
    // `visibilitychange` together when the tab comes back, so the
    // re-check ran twice in parallel (two server reads, possibly
    // two concurrent saveVerificationRow calls). Ignore a bump
    // within 5s of the previous one — both triggers stay, the
    // duplicate does not.
    const lastBumpRef = { at: 0 };
    const bump = () => {
      // 2026-12-30: focus/online during the FIRST check restarted
      // it (cancelling the in-flight read + its 15s timer) — weak
      // network + app-switching looped on Loading forever.
      if (verifyRunningRef.current && !verifyDoneRef.current) return;
      const now = Date.now();
      if (now - lastBumpRef.at < 5000) return;
      lastBumpRef.at = now;
      setVerifyNonce((n) => n + 1);
    };
    const onVisible = () => {
      if (!document.hidden) bump();
    };
    window.addEventListener("online", bump);
    window.addEventListener("focus", bump);
    document.addEventListener("visibilitychange", onVisible);
    const timer = setInterval(() => {
      if (!document.hidden) bump();
    }, 30 * 60 * 1000);
    return () => {
      window.removeEventListener("online", bump);
      window.removeEventListener("focus", bump);
      document.removeEventListener("visibilitychange", onVisible);
      clearInterval(timer);
    };
  }, []);

  // Milestone 3: when a student signs in, check the server for their
  // verification record. If it exists, it wins (and is saved on this device
  // too) — including its status: Milestone 17 gates the whole app on
  // status 'approved', so a server row that says 'pending review' or
  // 'rejected' must replace a stale device copy that says otherwise.
  // If the student verified on this device before the server tables
  // existed, push the local record up so it follows them to other phones.
  // The device copy is always the fallback, so the app never locks a
  // verified student out because of a server hiccup.
  // eslint-disable-next-line react-hooks/set-state-in-effect
  useEffect(() => {
    if (!user) {
      // Night 2026-12-28: re-arm the gate on sign-out — same person
      // signing back in skipped the server check on stale approval.
      verifyUserRef.current = null; verifyDoneRef.current = false;
      setVerifyCheckedFor(null); setVerification(null); setVerifying(false); setVerifyTimedOut(false);
      return;
    }
    let cancelled = false;
    // First server check for this signer shows the loading screen;
    // later re-checks are silent background guards (see the refs
    // above). A first check cancelled mid-flight leaves the refs
    // untouched, so the next run is still a "first" check and the
    // loading screen is not lost.
    const isFirstCheck = verifyUserRef.current !== user.id || !verifyDoneRef.current;
    verifyRunningRef.current = true;
    if (isFirstCheck) setVerifying(true);
    setVerifyTimedOut(false);
    // Milestone 20 (APP-16): ~15s ceiling on the FIRST server check
    // only. A background re-check that hangs must never pop the
    // retry screen over the open app — it just retries on the next
    // trigger (focus / visible / online / 30 min).
    let timer = null;
    if (isFirstCheck) {
      timer = setTimeout(() => {
        if (!cancelled) {
          setVerifyTimedOut(true);
          setVerifying(false);
        }
      }, 15000);
    }
    (async () => {
      try {
        // Morning deep check 2026-12-02: the plain read collapses
        // a FAILED read and "no row" into null, so a transient
        // failure used to enter the push-up path below — and a
        // failed push-up then wiped a legit device copy. A failed
        // first read keeps the device copy as the fallback and the
        // next re-check retries.
        const checked = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
        if (cancelled) return;
        if (checked.failed) {
          // Night deep check 2026-12-02: a failed first read keeps
          // the device copy as the fallback — but only when the
          // copy belongs to THIS signer. On a shared phone the
          // copy may be the previous student's (or from before
          // userId was stored, so unproven): keeping it would open
          // the full app on their university, student ID and invite
          // code. Drop a foreign or unproven copy from state and
          // storage, same as the push-up path below; the signer
          // re-submits through Verify.
          const local = getVerification();
          if (local && local.userId === user.id) setVerification(local); // night 2026-12-28
          if (!local || local.userId !== user.id) {
            // (2026-12-12 morning check) Also when there is NO
            // device copy: the in-memory record may be the
            // previous signer's (sign-out clears storage, not
            // state), and it opened the full app for the next
            // signer on a shared phone.
            saveVerification(null);
            setVerification(null);
          }
          setVerifyTimedOut(false);
          return;
        }
        const row = checked.row;
        if (row) {
          const rec = { ...row, email: user.email };
          setVerification(rec);
          saveVerification(rec);
          setVerifyTimedOut(false);
          return;
        }
        // No server row (or the read failed): push the device copy
        // up so it follows the student to other phones, then
        // RE-READ — the re-read is the truth. A fresh row is always
        // 'pending review', so a device copy that claimed 'approved'
        // must not survive this check: without the re-read a forged
        // local record would keep the full app open for the session
        // even though the server just created a pending row. When
        // the read itself failed (offline), the re-read also fails
        // and the device copy stays as the fallback, as before.
        // Milestone 22: only ever push up a device copy that belongs
        // to THIS signer. On a shared phone the record may be the
        // previous student's — their university, student ID, student
        // email, invite code and ID-photo paths must never be filed
        // as this signer's verification row (the team could then
        // approve this account on another student's ID). A record
        // with no userId is from before userId was stored and cannot
        // be proven to belong to this signer, so it is dropped too —
        // the student re-submits through Verify. The in-memory copy
        // is cleared as well: without that, the stale foreign record
        // would still open the full app below.
        const local = getVerification();
        // Milestone 25: a device copy is pushed up when it carries
        // a university (student) OR an ordinary account type.
        if (local?.university || local?.accountType === "ordinary") {
          if (local.userId === user.id) {
            // Morning deep check 2026-12-02: the save result used
            // to be discarded, so a FAILED push-up (transient
            // network / RLS error) followed by an empty re-read
            // wiped a legit approved device copy while "online".
            // Only clear the copy when the save SUCCEEDED and the
            // re-read is still empty; a failed save keeps the copy
            // as the fallback and the next re-check retries.
            await saveVerificationRow(user.id, local).catch(() => false);
            // Night deep check 2026-12-02: the re-read used to be
            // the unchecked fetch, which collapses a FAILED read
            // and "no row" into null — so a failed re-read after a
            // successful save wiped a legit device copy while
            // "online". Use the checked read: only clear the copy
            // when the read SUCCEEDED and still found no row; a
            // failed re-read keeps the copy as the fallback, as
            // the failed-first-read path above does.
            const fresh = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
            if (!cancelled && fresh.row) {
              const rec = { ...fresh.row, email: user.email };
              setVerification(rec);
              saveVerification(rec);
              setVerifyTimedOut(false);
            } else if (!cancelled && !fresh.row && !fresh.failed && navigator.onLine !== false) {
              // Morning deep check 2026-12-22: the device copy is
              // minimal (userId/status/accountType only, M70), so it
              // can never pass saveVerificationRow — `saved` was
              // always false and a forged {status:"approved",
              // accountType:"ordinary"} copy opened the full app
              // forever. A successful re-read with no row while
              // online is proof enough: clear it. (A legit copy's
              // server row is found above; offline keeps fallback.)
              // Night deep check 2026-12-01 (MAJOR-2): the push-up
              // did not leave a server row behind — the save
              // succeeded but the re-read found nothing — while the
              // browser is online, so the server has answered and
              // there is still no row: the device copy is stale or
              // forged and must not keep the app open. Clear it
              // (state and storage). Offline, the copy stays as the
              // fallback, as before — a dead connection must never
              // lock a verified student out.
              saveVerification(null);
              setVerification(null);
              setVerifyTimedOut(false);
            }
          } else {
            if (!cancelled) saveVerification(null);
            if (!cancelled) {
              setVerification(null);
              setVerifyTimedOut(false);
            }
          }
        } else if (!cancelled) {
          // Night deep check 2026-12-01 (MAJOR-1): no server row
          // and the device copy is not a shape the app ever writes
          // — student records carry a university, ordinary accounts
          // carry accountType "ordinary" — so a copy here is forged
          // (e.g. {"status":"approved"} written by hand into
          // localStorage). The old code only cleared the timeout
          // flag and left the copy in state, so the full app stayed
          // open. Clear it before clearing the timeout flag.
          // (2026-12-12 morning check) Clear state even with no
          // device copy — it may hold the previous signer's
          // record from before sign-out.
          saveVerification(null);
          setVerification(null);
          // No server row and no device copy: the check has answered
          // — this student is unverified. Clear the timeout flag so
          // a slow check does not leave them stuck on the retry
          // screen below.
          setVerifyTimedOut(false);
        }
      } finally {
        verifyRunningRef.current = false;
        if (!cancelled) {
          if (timer) clearTimeout(timer);
          verifyUserRef.current = user.id;
          verifyDoneRef.current = true;
          setVerifyTimedOut(false); // 2026-12-28: finished check must not leave retry screen
          setVerifyCheckedFor(user.id);
          if (isFirstCheck) setVerifying(false);
        }
      }
    })();
    return () => {
      cancelled = true;
      if (timer) clearTimeout(timer);
    };
  }, [user, verifyNonce]);

  // Milestone 42 (B2): keep the grace cache warm. The fee code
  // (fees.js) reads the grace window synchronously from a module
  // cache, so the cache must be loaded before the student reaches
  // checkout — and refreshed after the week-box qualifying order
  // is PAID FOR, because the server trigger starts the 7-day
  // window then and the cache would otherwise still say "not
  // started". Refresh on sign-in, on every navigation, and when
  // the tab regains focus. The cache is only ever a copy of the
  // grace_periods row; a failed refresh leaves the last good copy
  // (refreshGraceCache never clears on failure), and signing out
  // clears it outright so a second student on a shared phone never
  // inherits the first one's free days. The server trigger is the
  // authority either way: a stale cache can only ever refuse an
  // order, never charge the wrong fee.
  // Milestone 42b: the same loader keeps the OFFER row warm
  // (grace_offers — when the picker first appeared), because the
  // global ball counts the offer clock down from it. `graceUi`
  // mirrors both cached rows for the ball: `loaded` is false
  // until the first refresh completes, so the ball never flashes
  // on sign-in before the rows are known. `graceClosed` is the
  // minimised flag, read during render (a cheap localStorage
  // read); `graceClosedTick` only forces a re-render when the
  // flag changes (Home's close button, the ball). The loader
  // re-runs on the tick so the ball always reads fresh rows.
  const [graceUi, setGraceUi] = useState({ row: null, offer: null, loaded: false });
  // Reset the mirrored rows when the signer changes (sign-out, or
  // a different student on this phone): the old rows belong to
  // the previous user and must never flash for the new one
  // before the refresh below lands. Adjusting state during render
  // is the React pattern for this — it runs before the commit, so
  // no stale row is ever painted, and it is not a setState inside
  // an effect.
  const [graceUiUser, setGraceUiUser] = useState(user?.id ?? null);
  // Signed out, user?.id is undefined but the state holds null
  // (?? null above) — comparing the raw id against the state
  // therefore never converges, and the fresh object below
  // re-renders for ever (React error #301, whole app down for
  // signed-out visitors). Normalise both sides to null.
  const currentUserId = user?.id ?? null;
  if (currentUserId !== graceUiUser) {
    setGraceUiUser(currentUserId);
    setGraceUi({ row: null, offer: null, loaded: false });
  }
  if (currentUserId !== unreadForUser) { // 2026-12-13: no previous badge
    setUnreadForUser(currentUserId);
    setUnreadCount(0);
  }
  const [graceClosedTick, setGraceClosedTick] = useState(0);
  const graceClosed = user ? isGracePickerClosed(user.id) : false;
  useEffect(() => {
    if (!user) {
      clearGraceCache();
      clearGraceOfferCache();
      return;
    }
    let cancelled = false;
    const uid = user.id;
    const refresh = () => {
      Promise.all([refreshGraceCache(uid), refreshGraceOfferCache(uid)])
        .then(() => {
          if (!cancelled) setGraceUi({ row: getGraceCache(), offer: getGraceOfferCache(uid), loaded: true });
        })
        .catch(() => {});
    };
    refresh();
    const onFocus = () => {
      if (!document.hidden && !cancelled) refresh();
    };
    window.addEventListener("focus", onFocus);
    return () => {
      cancelled = true;
      window.removeEventListener("focus", onFocus);
    };
  }, [user, location.pathname, graceClosedTick]);

  // Milestone 42b: follow the minimised flag — Home sets it when
  // the user closes the picker, the ball clears it when tapped.
  // The flag is read during render (above); the subscription only
  // bumps a tick to re-render, and the loader above re-runs on
  // the tick so the ball always reads fresh rows.
  useEffect(() => {
    if (!user) return;
    const off = onGracePickerClosedChange((uid) => {
      if (uid === user.id) setGraceClosedTick((t) => t + 1);
    });
    return off;
  }, [user]);

  // Milestone 10: app-side 48h auto-release — once per sign-in, release
  // any of this student's delivered orders whose 48h window has passed.
  // Fire-and-forget; runAutoReleaseCheck never throws. It also re-runs
  // hourly while the student stays signed in: the old code only ran
  // once per sign-in, so money sat past its 48 hours for anyone who
  // never signed out and back in again. Milestone 20 (D-4): the
  // reservation-expiry sweep runs on the same sign-in + hourly
  // schedule — a 'reserved' order older than 48h is cancelled and
  // the listing freed, so a ghosted reservation cannot brick the
  // listing. It never throws either; each sweep has its own guard
  // so a slow one never overlaps the next tick.
  useEffect(() => {
    if (!user) return;
    const runOnce = () => {
      // Each sweep has its own guard and runs independently: the old
      // early-return meant a slow auto-release check skipped the
      // reservation sweep for that whole hour.
      if (autoReleaseRunning.current !== user.id) {
        autoReleaseRunning.current = user.id;
        runAutoReleaseCheck(user)
          .catch(() => {})
          .finally(() => {
            if (autoReleaseRunning.current === user.id) autoReleaseRunning.current = null;
          });
      }
      // Listing expiry warnings run server-side (pg_cron, M71);
      // M71 revoked client execute, so no client sweep call here.
      if (reservationSweepRunning.current !== user.id) {
        reservationSweepRunning.current = user.id;
        runReservationExpirySweep(user)
          .catch(() => {})
          .finally(() => {
            if (reservationSweepRunning.current === user.id) reservationSweepRunning.current = null;
          });
      }
    };
    runOnce();
    const timer = setInterval(() => {
      if (!document.hidden) runOnce();
    }, 60 * 60 * 1000);
    return () => clearInterval(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user?.id]); // 2026-12-30: token refresh must not re-run sweeps

  // Milestone 10: unread notification count for the header bell,
  // refreshed every minute while signed in.
  useEffect(() => {
    if (!user) return;
    let cancelled = false;
    const refresh = () => {
      if (document.hidden) return;
      fetchUnreadCount(user.id)
        .then((n) => {
          if (!cancelled) setUnreadCount(n);
        })
        .catch(() => {});
    };
    refresh();
    const timer = setInterval(refresh, 60000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [user]);

  // Legal pages (2026-12-16): public in every state — a visitor
  // must read Privacy/Terms/Copyright before joining, and a
  // suspended or unverified user must still reach them.
  const legalKind = { "/privacy": "privacy", "/terms": "terms", "/copyright": "copyright" }[location.pathname.toLowerCase().replace(/\/+$/, "") || "/"];
  if (legalKind) {
    return (
      <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
        <main className="mx-auto max-w-2xl px-4 pb-12 pt-6">
          <Suspense fallback={<p className="py-10 text-center text-sm text-neutral-500">Loading…</p>}>
            <Legal kind={legalKind} />
          </Suspense>
        </main>
      </div>
    );
  }

  // While the server check is in flight the loading screen holds,
  // even when a device copy exists — the device copy is not proof
  // of approval (see the verifying note above).
  if (loading || (user && verifying) || (user && verifyCheckedFor !== user.id && !verifyTimedOut)) {
    return (
      <div className="flex min-h-svh flex-col items-center justify-center gap-3 bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
        <Logo size={56} />
        <p className="text-sm text-neutral-500">Loading PulseMarket…</p>
      </div>
    );
  }

  // Milestone 20 (APP-16): the verification check took longer than
  // ~15s — usually a bad connection. Offer a retry instead of
  // leaving the student on the loading screen for ever.
  if (user && verifyTimedOut) {
    // Morning deep check 2026-12-02: a hung check used to leave
    // the retry screen as the only way out — a verified student
    // with a dead connection could not continue with their approved
    // device copy. Offer it; the next background re-check corrects
    // it if the server disagrees.
    const deviceCopy = getVerification();
    return (
      <div className="flex min-h-svh flex-col items-center justify-center gap-3 bg-white px-4 text-center text-neutral-900 dark:bg-[#0F172A] dark:text-neutral-100">
        <Logo size={56} />
        <p className="text-sm font-semibold">Could not check your verification</p>
        <p className="max-w-sm text-sm text-neutral-500">
          The server took too long to answer. Check your connection and try again.
        </p>
        <button
          onClick={() => setVerifyNonce((n) => n + 1)}
          className="rounded-full bg-brown px-4 py-2 text-sm font-semibold text-white"
        >
          Try again
        </button>
        {/* Night deep check 2026-12-02: only offer the device copy
            when it belongs to THIS signer. On a shared phone the
            copy may be the previous student's — offering it would
            open the full app on their university, student ID and
            invite code until a later re-check corrects it. A copy
            with no userId is unproven, so it is not offered either
            (same M22 rule as the push-up path). */}
        {deviceCopy?.status === "approved" && deviceCopy?.userId === user.id ? (
          <button
            onClick={() => {
              setVerification(deviceCopy);
              verifyUserRef.current = user.id;
              verifyDoneRef.current = true;
          setVerifyCheckedFor(user.id);
              setVerifyTimedOut(false);
              // Morning deep check 2026-12-10: this used to open the
              // full app on the device copy with no server re-check
              // until the next focus / 30-minute trigger — a forged
              // or since-rejected copy stayed open for up to 30
              // minutes. Bump the nonce so the check re-runs at
              // once, silently in the background (the first check
              // already ran, so no loading screen), and corrects
              // the state if the server disagrees.
              setVerifyNonce((n) => n + 1);
            }}
            className="rounded-full border border-neutral-300 px-4 py-2 text-sm font-semibold text-neutral-700 dark:border-neutral-700 dark:text-neutral-200"
          >
            Continue with this device's verification
          </button>
        ) : null}
      </div>
    );
  }

  // 1) No account yet: the welcome page only — no bottom nav, no home page,
  // no Sell button. Joining or signing in leads to the separate sign-up /
  // sign-in pages, still with no bottom nav.
  if (!user) {
    return (
      <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
        <main className="mx-auto max-w-2xl px-4 pb-12 pt-4">
          <Suspense fallback={<p className="py-10 text-center text-sm text-neutral-500">Loading… weak network, please wait.</p>}><Routes>
            <Route path="/signup" element={<SignUp />} />
            <Route path="/verify" element={<Verify onVerified={setVerification} />} />
            <Route path="/signin" element={<SignIn />} />
            <Route path="/forgot-password" element={<ForgotPassword />} />
            <Route path="*" element={<Welcome />} />
          </Routes></Suspense>
          <LegalLinks className="mt-6" />
        </main>
      </div>
    );
  }

  // 2) Account created but student verification not submitted yet — or
  // submitted and rejected, so the student is sent back to submit again:
  // the verification form only — still no bottom nav, no home page, no Sell.
  // Morning deep check 2026-11-30 (M2): the OWNER bypasses this gate.
  // If the owner's own verification row ever lapses, they could not
  // open /admin to fix anything — including approving verifications.
  // This only opens the app shell: Admin.jsx still refuses non-owners,
  // and every privileged action (listing, order, release) is still
  // refused server-side unless the verification row is approved.
  const isOwner = isOwnerEmail(user?.email);
  if (!isOwner && (!verification || verification.status === "rejected")) {
    return (
      <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
        <main className="mx-auto max-w-2xl px-4 pb-12 pt-4">
          <Suspense fallback={<p className="py-10 text-center text-sm text-neutral-500">Loading… weak network, please wait.</p>}><Routes key={user.id}>
            <Route path="/signup" element={<SignUp />} />
            <Route path="/signin" element={<SignIn />} />
            <Route path="/forgot-password" element={<ForgotPassword />} />
            <Route path="*" element={<Verify key={user.id} onVerified={setVerification} initialVerification={verification} />} />
          </Routes></Suspense>
        </main>
      </div>
    );
  }

  // 2b) Milestone 17: submitted, waiting for the team. Only a status of
  // 'approved' is verified — a student under review sees the Verify
  // page's own under-review screen (with its "Check again" and the
  // Milestone 19 "Replace photos" flow), not a separate plain screen
  // here: the old plain screen never mounted Verify, so the replace
  // flow was unreachable dead code. The server-checked verification
  // is seeded in so the page never flashes the submit form first.
  // (The owner bypass above applies here too — see branch 2.)
  // Night deep check 2026-12-09: this branch used to catch every
  // status that is not 'approved' — a suspended/blocked account
  // would be told to wait for review instead of being told it is
  // suspended. Only 'pending review' goes to the Verify screen;
  // any other status gets a plain message.
  if (!isOwner && verification.status !== "approved") {
    if (verification.status !== "pending review") {
      return (
        <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
          <main className="mx-auto max-w-2xl px-4 pb-12 pt-4">
            <h1 className="text-xl font-bold">Your account is suspended</h1>
            <p className="mt-2 text-sm text-neutral-500">
              This account cannot use PulseMarket right now. If you think this is a mistake, email the PulseMarket team.
            </p>
            <CopySupportEmail />
            {/* Night deep check 2026-12-12: no way out on a shared phone. */}
            <button onClick={() => signOut().catch(() => {})} className="mt-4 rounded-full border border-neutral-300 px-4 py-2 text-sm font-semibold dark:border-neutral-700">Sign out</button>
          </main>
        </div>
      );
    }
    return (
      <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
        <main className="mx-auto max-w-2xl px-4 pb-12 pt-4">
          <Suspense fallback={<p className="py-10 text-center text-sm text-neutral-500">Loading…</p>}>
          {location.pathname === "/signup" ? (
            <SignUp />
          ) : location.pathname === "/signin" ? (
            <SignIn />
          ) : location.pathname === "/forgot-password" ? (
            <ForgotPassword />
          ) : (
            <Verify key={user.id} onVerified={setVerification} initialVerification={verification} />
          )}
          </Suspense>
        </main>
      </div>
    );
  }

  // 3) Verified student: the full app.
  return (
    <div className="min-h-svh bg-[#F4F6F9] text-[#17233B] dark:bg-[#0F172A] dark:text-neutral-100">
      <header className={`app-header sticky top-0 z-20 border-b border-neutral-200 bg-[#F4F6F9]/95 backdrop-blur dark:border-neutral-800 dark:bg-[#0F172A]/95${scrolled ? " scrolled" : ""}`}>
        <div className="header-inner mx-auto flex max-w-2xl items-center gap-2 px-4 py-3">
          <Link to="/" className="flex items-center gap-2">
            <Logo size={32} />
            <span className="text-lg font-bold">PulseMarket</span>
          </Link>
          <div className="flex-1" />
          <Link to="/notifications" aria-label="Notifications" className={`relative flex h-12 w-12 items-center justify-center rounded-full transition active:scale-95 ${location.pathname === "/notifications" ? "bg-brown-soft text-brown dark:bg-[#13263F]" : "text-neutral-700 hover:bg-neutral-100 dark:text-neutral-200 dark:hover:bg-neutral-900"}`}>
            <Icon name="bell" size={28} />
            {unreadCount > 0 && (
              <span className="absolute right-0.5 top-0.5 flex h-5 min-w-5 items-center justify-center rounded-full bg-brown px-1 text-[11px] font-bold text-white">
                {unreadCount > 9 ? "9+" : unreadCount}
              </span>
            )}
          </Link>
          <button
            onClick={() => navigate("/profile")}
            className="flex h-12 w-12 items-center justify-center rounded-full bg-brown text-base font-bold text-white shadow-[0_6px_16px_rgb(255_107_74/0.35)] transition active:scale-95"
          >
            {(user.email?.[0] || "P").toUpperCase()}
          </button>
          <Link to="/settings" aria-label="Settings" className={`flex h-12 w-12 items-center justify-center rounded-full transition active:scale-95 ${location.pathname === "/settings" ? "bg-brown-soft text-brown dark:bg-[#13263F]" : "text-neutral-700 hover:bg-neutral-100 dark:text-neutral-200 dark:hover:bg-neutral-900"}`}>
            <Icon name="settings" size={28} />
          </Link>
        </div>
      </header>

      <main key={location.pathname} className="fx-page mx-auto max-w-2xl px-4 pb-36 pt-6 sm:pb-32">
        <Suspense fallback={<p className="py-10 text-center text-sm text-neutral-500">Loading… weak network, please wait.</p>}><Routes key={user.id}>
          <Route path="/" element={<Home user={user} verification={verification} />} />
          <Route path="/search" element={<Search verification={verification} />} />
          <Route path="/sell" element={<Sell verification={verification} />} />
          <Route path="/swap" element={<Swap verification={verification} />} />
          <Route path="/listing/:id" element={<ListingDetail key={location.pathname} />} />
          <Route path="/chat" element={<Chat verification={verification} />} />
          {/* key remounts the thread when the chat changes, so the
              old thread's draft, messages, offer and pickup state can
              never leak into the new chat — a draft typed in chat A
              could otherwise be sent to chat B. Without the key the
              component stayed mounted and only the effect re-ran. */}
          <Route path="/chat/:id" element={<ChatThread key={location.pathname} verification={verification} />} />
          <Route path="/checkout/:listingId" element={<Checkout key={location.pathname} />} />
          <Route path="/order/:id" element={<OrderDetail key={`${location.pathname}:${user?.id || ""}`} />} />
          <Route path="/handoff/:orderId" element={<Handoff key={`${location.pathname}:${user?.id || ""}`} />} />
          <Route path="/tracking/:orderId" element={<Tracking key={`${location.pathname}:${user?.id || ""}`} />} />
          <Route path="/evidence" element={<EvidenceLocker />} />
          <Route path="/notifications" element={<Notifications />} />
          <Route path="/invite" element={<Invite />} />
          <Route path="/dispute/:orderId" element={<Dispute key={`${location.pathname}:${user?.id || ""}`} />} />
          <Route path="/admin" element={<Admin />} />
          <Route path="/dashboard" element={<Dashboard key={user?.id || ""} />} />
          <Route path="/wallet" element={<Wallet key={user?.id || ""} />} />
          <Route path="/profile" element={<Profile user={user} verification={verification} />} />
          <Route path="/plans" element={<Plans />} />
          <Route path="/settings" element={<Settings applyAppearance={applyAppearance} verification={verification} />} />
          <Route path="/verify" element={<Verify onVerified={setVerification} />} />
          <Route path="/signup" element={<SignUp />} />
          {/* (2026-12-12 morning check) A password-reset link
              creates a recovery session, so the student is
              signed in when they land — /signin must exist in
              the full app or the new-password form is
              unreachable and the reset dead-ends. */}
          <Route path="/signin" element={<SignIn />} />
          <Route path="/forgot-password" element={<ForgotPassword />} />
          <Route path="*" element={<NotFound />} />
        </Routes></Suspense>
        <LegalLinks className="mt-10" />
      </main>

      {/* Milestone 42b: the minimised grace picker — a small ball
          with a live 24h countdown (the offer clock). It shows
          only while the offer is live, the user has not picked
          yet, and the picker is minimised. Tapping it clears the
          minimised flag (Home re-opens the picker) and goes Home.
          The ball removes itself when the countdown ends. */}
      {user &&
        graceUi.loaded &&
        graceUi.row === null &&
        graceUi.offer &&
        isGraceOfferLive(graceUi.offer) &&
        graceClosed &&
        // (M56) M6: hidden on /sell — the ball (fixed bottom-24
        // right-4) sat on top of the Sell Publish button (the Sell
        // action bar is fixed bottom-16, full width). The bar
        // itself never moves.
        location.pathname !== "/sell" && location.pathname !== "/swap" && (
          <GraceBall
            offerRow={graceUi.offer}
            onOpen={() => {
              setGracePickerClosed(user.id, false);
              navigate("/");
            }}
          />
        )}

      <button
        type="button"
        aria-label="Back to top"
        onClick={() =>
          window.scrollTo({
            top: 0,
            behavior: window.matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth",
          })
        }
        className={`to-top${scrolled && location.pathname !== "/sell" && location.pathname !== "/swap" ? " show" : ""}`}
        style={
          graceUi.loaded && graceUi.row === null && graceUi.offer && isGraceOfferLive(graceUi.offer) && graceClosed
            ? { bottom: "10.75rem" }
            : undefined
        }
      >
        <Icon name="up" size={28} strokeWidth={2.6} />
      </button>

      <nav className="fixed inset-x-0 bottom-0 z-20 border-t border-neutral-200 bg-[#F4F6F9]/95 backdrop-blur dark:border-neutral-800 dark:bg-[#0F172A]/95">
        <div className="mx-auto grid max-w-2xl grid-cols-5 px-2">
          {TABS.map((t) => (
            <NavLink
              key={t.to}
              to={t.to}
              end={t.to === "/"}
              className={({ isActive }) =>
                `flex min-h-[72px] flex-col items-center justify-center gap-0.5 py-2 text-[13px] font-semibold transition active:scale-95 ${isActive ? "text-brown" : "text-neutral-500 dark:text-neutral-400"}`
              }
            >
              {({ isActive }) => (
                <>
                  <span className={`flex items-center justify-center rounded-full ${t.label === "Sell" ? "fx-nav-sell -mt-7 h-14 w-14 bg-[#FF6B4A] text-[#23120D] shadow-[0_8px_20px_rgb(255_107_74/0.45)] ring-4 ring-[#F4F6F9] dark:ring-[#0F172A]" : `h-11 w-11 ${isActive ? "bg-brown-soft dark:bg-[#13263F]" : ""}`}`}>
                    <Icon name={t.icon} size={t.label === "Sell" ? 32 : 30} strokeWidth={t.label === "Sell" ? 2.6 : 2.2} />
                  </span>
                  {t.label}
                </>
              )}
            </NavLink>
          ))}
        </div>
      </nav>
    </div>
  );
}

export default function App() {
  // Night deep check 2026-12-09: ErrorBoundary used to sit INSIDE
  // AuthProvider, so an auth-layer throw whitescreened with no
  // recovery. It now wraps the provider instead.
  return (
    <ErrorBoundary>
      <AuthProvider>
        <Shell />
      </AuthProvider>
    </ErrorBoundary>
  );
}

// Morning deep check 2026-12-02: any render throw anywhere used to
// whitescreen the app with no recovery UI and no retry. Catch it
// and offer a reload — listings and orders are safe on the server.
class ErrorBoundary extends Component {
  constructor(props) {
    super(props);
    this.state = { hasError: false };
  }
  static getDerivedStateFromError() {
    return { hasError: true };
  }
  componentDidCatch(err) {
    console.error("[PulseMarket] render error:", err);
  }
  render() {
    if (this.state.hasError) {
      return (
        <div className="flex min-h-svh flex-col items-center justify-center gap-3 bg-white px-4 text-center text-neutral-900 dark:bg-[#0F172A] dark:text-neutral-100">
          <Logo size={56} />
          <p className="text-sm font-semibold">Something went wrong</p>
          <p className="max-w-sm text-sm text-neutral-500">
            PulseMarket hit an unexpected problem. Your listings and orders are safe on the server — reloading usually fixes it.
          </p>
          <button
            onClick={() => window.location.reload()}
            className="rounded-full bg-brown px-4 py-2 text-sm font-semibold text-white"
          >
            Reload PulseMarket
          </button>
        </div>
      );
    }
    return this.props.children;
  }
}

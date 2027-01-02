// Join & verify — two steps, both separate from the home page:
// 1) Create a real account (email + password, or Google) with Supabase.
//    Supabase sends a confirmation email; the student clicks it, then signs in.
// 2) Prove student status (university, student email, student ID, ID photos).
// Only after step 2 does the home page and the rest of the app unlock.
// Milestone 3: the submitted details are saved to the server
// (verifications table) as well as on the device, so they follow the
// student to any phone they sign in on. The university locks after submit.
// Milestone 17: the ID photos are uploaded FIRST, to the PRIVATE
// verification-ids bucket — never to a public bucket — and their storage
// paths go on the verification row with status 'pending review'. Only
// the team can approve (or reject) a row; a rejected student can submit
// again with new photos through the resubmit_verification RPC.
import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { COUNTRIES, UNIVERSITY_NAMES, currencyForCountry } from "../lib/data";
import { getVerification, saveVerification } from "../lib/store";
import {
  fetchVerificationRowChecked,
  removeVerificationIdPhotos,
  replaceFaceVerificationPhotos,
  replaceVerificationPhotos,
  resubmitFaceVerification,
  resubmitVerification,
  saveVerificationRow,
  uploadFaceVerificationPhotos,
  uploadVerificationIdPhotos,
} from "../lib/listings";
import { generateInviteCode } from "../lib/ratings";
import { GhostButton, PrimaryButton, inputCls } from "../components/ui";
import Turnstile from "../components/Turnstile";
import { TURNSTILE_SITE_KEY } from "../lib/turnstile";
import { useAuth } from "../lib/auth";
import { saveSignupProfile } from "../lib/signup";
import { checkSellerHandleAvailable, fetchSellerHandle, fetchSellerHandleRequest, normalizeSellerHandle, requestSellerHandle, validateSellerHandle } from "../lib/sellerHandle";
import { supabase } from "../lib/supabase";

function friendlyError(err) {
  const msg = err?.message || "";
  if (/user already registered/i.test(msg))
    return "An account with that email already exists — please sign in instead.";
  if (/password/i.test(msg) && /at least|short/i.test(msg))
    return "Password must be at least 6 characters.";
  if (/invalid login credentials/i.test(msg))
    return "That email or password does not match our records. Check them and try again.";
  if (/email not confirmed/i.test(msg))
    return "Please confirm your email first — check your inbox for the confirmation link.";
  if (/provider is not enabled/i.test(msg))
    return "Google sign-in is not switched on yet — please use your email and password for now.";
  if (/network|fetch failed/i.test(msg))
    return "Could not reach the server. Check your connection and try again.";
  // Morning deep check 2026-12-04: an unmapped failure used to
  // surface Supabase's raw message to the student (e.g. "Database
  // error saving new user"). SignIn already maps unknowns to the
  // plain message; Verify now does the same.
  return "Something went wrong. Please try again.";
}

// Night deep check 2026-12-04: the resubmit/replace catches used to
// show err.message first — right for the RPCs' own plain-English
// refusals ("Submit different ID photos…"), but a transport or
// database failure surfaced raw ("Failed to fetch", "Database
// error…"). Map only the infrastructure patterns; anything else
// passes through untouched, so a deliberate refusal still reads as
// the team wrote it. Returns null when nothing matches.
function infraErrorMessage(err) {
  const msg = err?.message || "";
  if (/network|fetch failed/i.test(msg))
    return "Could not reach the server. Check your connection and try again.";
  if (/database error/i.test(msg))
    return "Something went wrong. Please try again.";
  if (/jwt expired|invalid jwt|session expired|invalid session/i.test(msg))
    return "Your session expired — please sign in again and try again.";
  return null;
}

// Morning deep check 2026-12-06: a hung server read used to leave
// checkStatus / replacePhotos / replaceFacePhotos disabled for ever
// ("Checking…" with no way out) — the same 15s ceiling the page
// loads and Checkout's reads already use. The timeout error says
// "Network timed out" so infraErrorMessage above maps it to the
// plain connection message instead of showing "Timed out" raw.
function withTimeout(promise, ms = 15000) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Network timed out")), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

// Night deep check 2026-12-09: the timeout-recovery checks below
// used to test `err?.message === "Timed out"`, but withTimeout
// rejects with "Network timed out" — so a timed-out submit never
// matched, and the code deleted photos the server row may now
// reference. One helper, both wordings.
function isTimeoutError(err) {
  const m = String(err?.message || "");
  return m === "Timed out" || m.startsWith("Network timed out");
}

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const MAX_FILE_MB = 10;

// Some Android browsers report no MIME type at all for a picked
// photo (f.type is ""), so a type-only check would let any file
// through. Fall back to the file extension when the type is empty.
// Night deep check 2026-11-28: an SVG passes a "starts with
// image/" check but is not a photo of an ID — it is XML that can
// carry scripts, and the team cannot review it as a photo. Refuse
// SVGs outright (they never reach the bucket).
const IMAGE_EXTENSIONS = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp"];
function isImageFile(f) {
  if (!f) return false;
  const name = (f.name || "").toLowerCase();
  if (name.endsWith(".svg")) return false;
  if (f.type) return f.type.startsWith("image/") && f.type !== "image/svg+xml";
  return IMAGE_EXTENSIONS.some((ext) => name.endsWith(ext));
}

// Milestone 19 (Decision 3): what the team said, in plain words,
// for each fixed rejection reason — shown to the rejected student
// so they know exactly what to fix before submitting again. A
// student rejected before reasons existed has no reason stored and
// gets the plain fallback below.
const REJECTION_MESSAGES = {
  blurry: "The team said: blurry photo — please upload a clearer photo of your ID.",
  "wrong document":
    "The team said: wrong document — please upload a photo of your student ID, not another document.",
  "name mismatch":
    "The team said: name mismatch — the name on your ID does not match your account details. Please check your details and upload the correct student ID.",
  expired:
    "The team said: expired ID — your student ID has expired. Please upload a current, valid student ID.",
  other:
    "The team said: please check your details and upload clear photos of both sides of your student ID.",
  // Milestone 25 — face-verification reasons (ordinary users).
  "blurry selfie":
    "The team said: blurry selfie — please take a clearer selfie, in good light, facing the camera.",
  "face not clear":
    "The team said: your face is not clear in the selfie — take it again in good light, with nothing covering your face.",
  "face does not match ID":
    "The team said: the face in the selfie does not match the government ID — check the name and photos, then submit again.",
};

function rejectionMessage(reason, accountType) {
  const fallback =
    accountType === "ordinary"
      ? "Your verification was not approved. Check your details and take a clear selfie, then submit again."
      : "Your verification was not approved. Check your details and take clear photos of both sides of your student ID, then submit again.";
  return REJECTION_MESSAGES[reason] || fallback;
}

export default function Verify({ onVerified, initialVerification }) {
  const { user, configured, signUpEmail, signInGoogle, signOut } = useAuth();
  const navigate = useNavigate();
  // Seeded from the app's server-checked verification when App.jsx
  // mounts this page for a student under review — the page then
  // shows the under-review screen (with photo replace) at once
  // instead of flashing the submit form while its own server check
  // runs. Falls back to the device copy as before.
  const [saved, setSaved] = useState(initialVerification || getVerification());
  // The device copy may belong to ANOTHER student (shared phone,
  // account switched): its university, student ID and invite code
  // must never be shown or reused for this account. savedForUser
  // is null in that case, and the server check below replaces it
  // with this account's own row. Records saved before userId was
  // stored have no userId and are treated as foreign too — a missing
  // userId proves nothing about the owner, so the safe side is to
  // drop the copy, matching App.jsx's M22 rule (which drops any
  // device copy whose userId is not this account's id).
  // Morning deep check 2026-12-06: the same applies when NOBODY is
  // signed in — with no account to match against, the copy used to
  // render as if it belonged to the visitor, and a signed-out
  // visitor on /verify saw the previous student's university
  // ("Your verification for … is saved on this device"). Treat a
  // signed-out view as foreign too: null. The server check below
  // fills the form from this account's own row once they sign in,
  // so a returning student loses nothing.
  const savedForUser =
    !user?.id ? null : saved && saved.userId !== user.id ? null : saved;

  // Step 1 — account creation.
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [confirm, setConfirm] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [captchaToken, setCaptchaToken] = useState("");
  const [captchaReset, setCaptchaReset] = useState(0);
  // Night deep check 2026-12-06: the four "Not …? Sign out" buttons
  // below used to fire signOut() and ignore the result — signOut()
  // throws on failure since the Dec 6 morning fix, so a failed
  // sign-out left the student signed in with no message and the
  // button looking dead. Await it and say so plainly when it fails.
  // The shared `error` state only renders in the create-account
  // branch, so sign-out has its own.
  const [signOutError, setSignOutError] = useState("");
  // Night deep check 2026-12-07: no double-tap guard — two taps
  // fired signOut() twice. Profile's signOutRef pattern: a
  // synchronous ref, so the second tap in the same tick is refused.
  const signOutRef = useRef(false);
  async function handleSignOut() {
    if (signOutRef.current) return;
    signOutRef.current = true;
    setSignOutError("");
    try {
      await signOut();
    } catch {
      setSignOutError("Could not sign you out — check your connection and try again.");
    } finally {
      signOutRef.current = false;
    }
  }
  // Morning deep check 2026-12-02: synchronous in-flight guard for
  // the submit / account handlers below — see the comment at the
  // first use. One ref covers all of them: no two may run at once.
  const inFlightRef = useRef(false);
  const pickTokenRef = useRef(new Map()); // night check 2026-12-26: stale preview race
  const [awaitingConfirmation, setAwaitingConfirmation] = useState(false);
  // 16+ attestation (2026-12-16): students 16+, no DOB collected.
  const [adult, setAdult] = useState(false);

  // Step 2 — student verification.
  // A rejected student submits again, so the form starts filled with
  // their saved details (university, student email, student ID and
  // invite code are kept — they are never changed on a re-submit).
  const [university, setUniversity] = useState(savedForUser?.university || "");
  const [studentEmail, setStudentEmail] = useState(savedForUser?.studentEmail || "");
  const [studentId, setStudentId] = useState(savedForUser?.studentId || "");
  // Milestone 25 — account type, picked at step 2 before the form.
  // A rejected user keeps the type they first submitted with.
  const [accountType, setAccountType] = useState(savedForUser?.accountType || null);
  // Ordinary (non-student) verification fields.
  const [fullName, setFullName] = useState(savedForUser?.fullName || "");
  const [country, setCountry] = useState(savedForUser?.country || "");
  const [countrySearch, setCountrySearch] = useState("");
  const [selfie, setSelfie] = useState(null);
  const [govId, setGovId] = useState(null);
  const [selfieFile, setSelfieFile] = useState(null);
  const [govIdFile, setGovIdFile] = useState(null);
  const [referralCode, setReferralCode] = useState(() => savedForUser?.referredBy || (() => {
    try {
      const c = localStorage.getItem("pm-invite-code") || "";
      const at = Number(localStorage.getItem("pm-invite-code-at") || 0);
      // 2027-01-02: a code with no stamp (or older than 72h) is
      // expired — App.jsx only swept stamped codes, so an unstamped
      // leftover on a shared phone credited a stranger weeks later.
      if (!at || Date.now() - at > 72 * 3600 * 1000) {
        localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at");
        localStorage.removeItem("pm-invite-code-at");
        return "";
      }
      return /^PM-[A-Z0-9]{6}$/.test(c) ? c : "";
    } catch { return ""; }
  })()); // 2026-12-30 prefill from invite link
  const [idFront, setIdFront] = useState(null);
  const [idBack, setIdBack] = useState(null);
  // The picked files themselves (the previews above are data URLs for
  // the <img> tags only — the files are what gets uploaded).
  const [idFrontFile, setIdFrontFile] = useState(null);
  const [idBackFile, setIdBackFile] = useState(null);
  const [formError, setFormError] = useState("");
  // Seller ID is compulsory. Signup chooses it; Google/bypass
  // accounts choose it here before verification can submit.
  const [sellerId, setSellerId] = useState(normalizeSellerHandle(user?.user_metadata?.seller_handle || user?.user_metadata?.signup_profile?.sellerHandle || ""));
  const [sellerIdLocked, setSellerIdLocked] = useState(false);
  const sellerIdDirtyRef = useRef(false); // 2027-01-02: late fetch must not overwrite typing
  const [sellerIdNote, setSellerIdNote] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [checking, setChecking] = useState(false);
  // "Check again" used to go silent when the team had not approved
  // yet — the spinner just stopped and nothing said why.
  const [checkNote, setCheckNote] = useState("");

  // Milestone 19 (Decision 2): replacing ID photos while still
  // under review. Separate files from the submit form above — the
  // pending screen below is a different view, and a half-picked
  // replacement must never leak into a re-submit.
  const [replaceFront, setReplaceFront] = useState(null);
  const [replaceBack, setReplaceBack] = useState(null);
  const [replaceFrontFile, setReplaceFrontFile] = useState(null);
  const [replaceBackFile, setReplaceBackFile] = useState(null);
  const [replaceError, setReplaceError] = useState("");
  const [replaceDone, setReplaceDone] = useState("");
  const [replacing, setReplacing] = useState(false);

  // Milestone 25 follow-up: replacing a selfie (+ optional gov ID)
  // while an ordinary verification is under review. Separate files
  // from the submit form above, same as the student replace flow.
  const [replaceSelfie, setReplaceSelfie] = useState(null);
  const [replaceGovId, setReplaceGovId] = useState(null);
  const [replaceSelfieFile, setReplaceSelfieFile] = useState(null);
  const [replaceGovIdFile, setReplaceGovIdFile] = useState(null);
  const [replaceFaceError, setReplaceFaceError] = useState("");
  const [replaceFaceDone, setReplaceFaceDone] = useState("");
  const [replacingFace, setReplacingFace] = useState(false);

  // Milestone 17: the device copy can be stale — the team may have
  // approved or rejected this student since it was saved. When the
  // student is signed in, the server row wins, so a rejected student
  // is offered the form again instead of a stale "under review"
  // screen, and an approved student is not asked to submit again.
  // A failed check changes nothing: the device copy stays.
  useEffect(() => {
    if (!user?.id) { navigate("/signup", { replace: true }); return; }
    // Sign-up answers (2026-12-16): prefill + store server-side
    // (safe-fail before M75). Verification itself is unchanged.
    let sp = user.user_metadata?.signup_profile;
    if (!sp?.fullName) {
      try {
        const held = JSON.parse(sessionStorage.getItem("pm-signup-profile") || "null");
        if (held?.email && held.email === (user.email || "").toLowerCase()) sp = held.profile;
      } catch { /* ignore */ }
    }
    if (sp?.sellerHandle) setSellerId((v) => v || normalizeSellerHandle(sp.sellerHandle));
    Promise.all([fetchSellerHandle(user.id), fetchSellerHandleRequest(user.id)]).then(([active, pending]) => {
      const held = active || pending;
      // Morning 2026-12-31: only an ACTIVE ID locks. A pending
      // reservation with a typo was locked through verification,
      // then the 7-day cooldown blocked fixing it for a week.
      if (held && !sellerIdDirtyRef.current) { setSellerId(held); setSellerIdLocked(Boolean(active)); setSellerIdNote(active ? `Your Seller ID is @${held}.` : `@${held} is reserved. It becomes active after verification approval. You can still change it before approval.`); }
    }).catch(() => {});
    if (sp?.fullName) {
      saveSignupProfile(sp)
        .then((saved) => { if (saved) { try { sessionStorage.removeItem("pm-signup-profile"); } catch { /* ignore */ } } })
        .catch((e) => { setError(e?.message || ""); setFormError(e?.message || ""); });
      setUniversity((v) => v || sp.university || "");
      setFullName((v) => v || sp.fullName || "");
      setStudentId((v) => v || sp.universityId || "");
      setAccountType((v) => v || "student");
    }
    // Another student's device copy on this phone: drop it now —
    // fields, state and storage — before it can pre-fill this
    // student's form or lend them the other student's invite code.
    // The server fetch below then loads this account's own row.
    if (saved && !savedForUser) {
      saveVerification(null);
      setSaved(null);
      // Morning deep check 2026-12-02: the reset used to pre-select
      // the first university and "Nigeria" — the same pre-select the
      // form defaults no longer make (a careless submit filed them
      // without a choice). Reset to empty like a fresh form.
      setUniversity(sp?.university || "");
      setStudentEmail("");
      setStudentId(sp?.universityId || "");
      setReferralCode("");
      // Night deep check 2026-12-01 (MINOR-5): the reset above
      // cleared the student fields but left fullName, country and
      // accountType — on a shared phone the previous student's
      // ordinary-account details could briefly render in (and, if
      // submitted fast, be filed under) this student's form.
      setFullName(sp?.fullName || "");
      setCountry("");
      setAccountType(sp?.fullName ? "student" : null);
    }
    let cancelled = false;
    // Night deep check 2026-12-06: the initial read was untimed —
    // a hung connection left this page on the old device copy for
    // ever with no way to know the server row had changed. The
    // existing .catch below swallows the timeout, so the page keeps
    // working from the device copy like any other failed read.
    withTimeout(fetchVerificationRowChecked(user.id))
      .then(({ row, failed }) => {
        if (cancelled) return;
        // Deep check 2026-12-21: a confirmed "no server row" must
        // clear the device copy — a revoked/deleted verification
        // kept showing the approved screen from localStorage.
        if (!row && !failed) { saveVerification(null); setSaved(null); return; }
        if (!row) return;
        const rec = {
          userId: row.userId,
          email: user.email,
          accountType: row.accountType || "student",
          university: row.university,
          studentEmail: row.studentEmail,
          studentId: row.studentId,
          country: row.country || null,
          currency: row.currency || "NGN",
          fullName: row.fullName || null,
          facePhotoUrl: row.facePhotoUrl || null,
          govIdFrontUrl: row.govIdFrontUrl || null,
          status: row.status,
          inviteCode: row.inviteCode,
          submittedAt: row.submittedAt,
          idFrontUrl: row.idFrontUrl || null,
          idBackUrl: row.idBackUrl || null,
          // Milestone 19: why the team rejected this student, if they
          // did, and their note — carried on the device copy so the
          // form below can show it without another server round trip.
          rejectionReason: row.rejectionReason || null,
          rejectionNote: row.rejectionNote || null,
          // The server row carries no referrer — keep the device copy's,
          // but only when that copy is this student's own.
          referredBy: savedForUser?.referredBy ?? null,
        };
        saveVerification(rec);
        setSaved(rec);
        if (row.accountType) setAccountType(row.accountType);
        if (row.status === "rejected") {
          // Pre-fill the form for the re-submit — only where the
          // student has not already typed something.
          setUniversity((prev) => (prev === "" ? row.university : prev));
          setStudentEmail((prev) => prev || row.studentEmail || "");
          setStudentId((prev) => prev || row.studentId || "");
          setFullName((prev) => prev || row.fullName || "");
          setCountry((prev) => (prev === "" && row.country ? row.country : prev));
        }
      })
      // Milestone 20 (APP-13): a failed server check changes
      // nothing — the device copy stays — but the rejection must
      // be caught, or the failed check is an unhandled rejection.
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [user?.id]); // eslint-disable-line react-hooks/exhaustive-deps

  function filePreview(e, setPreview, setFile) {
    const f = e.target.files?.[0];
    if (!f) return;
    if (!isImageFile(f)) {
      setFormError("That file is not a photo — take a photo of your student ID.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    if (f.size > MAX_FILE_MB * 1024 * 1024) {
      setFormError(`That photo is too big — keep ID photos under ${MAX_FILE_MB}MB.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    setFormError("");
    setFile(f);
    const token = (pickTokenRef.current.get(setPreview) || 0) + 1;
    pickTokenRef.current.set(setPreview, token);
    const r = new FileReader();
    r.onload = () => { if (pickTokenRef.current.get(setPreview) === token) setPreview(r.result); };
    // Morning deep check 2026-12-02: a failed read used to show no
    // error and no preview, yet the file was attached — so the submit
    // button enabled with no visible photo. A failed read clears the
    // file and says so.
    r.onerror = () => {
      if (pickTokenRef.current.get(setPreview) !== token) return;
      setFormError("Could not read that photo — try picking it again.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
    };
    r.readAsDataURL(f);
  }

  // Milestone 25: photo picker for the ordinary form (selfie /
  // government ID). Same checks as filePreview above, with wording
  // for a face photo instead of a student ID.
  function pickOrdinaryPhoto(e, setPreview, setFile, label) {
    const f = e.target.files?.[0];
    if (!f) return;
    if (!isImageFile(f)) {
      setFormError(`That file is not a photo — take a photo of ${label}.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    if (f.size > MAX_FILE_MB * 1024 * 1024) {
      setFormError(`That photo is too big — keep photos under ${MAX_FILE_MB}MB.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    setFormError("");
    setFile(f);
    const token = (pickTokenRef.current.get(setPreview) || 0) + 1;
    pickTokenRef.current.set(setPreview, token);
    const r = new FileReader();
    r.onload = () => { if (pickTokenRef.current.get(setPreview) === token) setPreview(r.result); };
    r.onerror = () => {
      if (pickTokenRef.current.get(setPreview) !== token) return;
      setFormError("Could not read that photo — try picking it again.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
    };
    r.readAsDataURL(f);
  }

  async function createAccount(e) {
    e.preventDefault();
    // Entry guard: a double-tap fired signUpEmail twice and the
    // second call failed misleadingly with "user already registered".
    if (busy) return;
    setError("");
    if (!configured) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    if (!EMAIL_RE.test(email.trim())) {
      setError("Enter a valid email address.");
      return;
    }
    if (password.length < 6) {
      setError("Password must be at least 6 characters.");
      return;
    }
    if (!adult) {
      setError("PulseMarket is for students 16 or older — confirm your age first.");
      return;
    }
    if (password !== confirm) {
      setError("The two passwords do not match.");
      return;
    }
    if (TURNSTILE_SITE_KEY && !captchaToken) {
      setError("Please confirm you are human first.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      const data = await signUpEmail(email.trim(), password, captchaToken);
      if (!data?.session) setAwaitingConfirmation(true);
      // With a session (confirmation off), the auth listener signs the
      // student in and this page re-renders into step 2 automatically.
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      setCaptchaToken(""); setCaptchaReset((n) => n + 1);
      inFlightRef.current = false;
      setBusy(false);
    }
  }

  async function google() {
    // Entry guard, same as createAccount above: a double-tap
    // started Google sign-in twice.
    if (busy) return;
    if (!adult) {
      setError("PulseMarket is for students 16 or older — confirm your age first.");
      return;
    }
    setError("");
    if (!configured) {
      setError("Student accounts are being switched on — please check back shortly.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setBusy(true);
    try {
      await signInGoogle();
    } catch (err) {
      setError(friendlyError(err));
    } finally {
      inFlightRef.current = false;
      setBusy(false);
    }
  }


  // Milestone 25 — ordinary (non-student) verification. Mirrors the
  // student submit above: fresh server check first, approved /
  // pending short-circuit, re-submit after a rejection through the
  // RPC, photos uploaded FIRST to the private verification-ids
  // bucket, server save before the device copy, orphan cleanup on
  // failure. The selfie is required; the government ID is optional.
  async function ensureSellerId() {
    const bad = validateSellerHandle(sellerId);
    if (bad) { setFormError(bad === "Use 3 to 24 letters, numbers or _ only. Example: @richardshop" && !sellerId.trim() ? "Choose your Seller ID, like @richardshop." : bad); return false; }
    if (sellerIdLocked) return true;
    try {
      const r = await checkSellerHandleAvailable(sellerId, user?.id);
      if (r.taken) { setSellerIdNote(r.message); setFormError(r.message); return false; }
      const req = await requestSellerHandle(user?.id, sellerId);
      if (req.status === "taken" || req.status === "invalid") { setFormError(req.message); return false; }
      // Before SQL87, persist the compulsory choice on the account.
      if (req.status === "not-on" && supabase) {
        const { error } = await withTimeout(supabase.auth.updateUser({ data: { seller_handle: normalizeSellerHandle(sellerId) } })); // 2027-01-02: hung save spun submit for ever
        if (error) { setFormError("Could not save your Seller ID — check your connection and try again."); return false; }
      }
      setSellerIdLocked(req.status === "active"); // 2027-01-02: pending/not-on stay editable (typo fix before approval)
      // 2026-12-31: not-on means saved as a choice only, NOT reserved.
      setSellerIdNote(req.status === "not-on"
        ? `@${normalizeSellerHandle(sellerId)} is saved as your choice, not reserved yet. It becomes active after verification approval if it is still free.`
        : `@${normalizeSellerHandle(sellerId)} is reserved. It becomes active after verification approval.`);
      return true;
    } catch { setFormError("Could not check that Seller ID — check your connection and try again."); return false; }
  }

  async function submitOrdinaryVerification() {
    if (submitting) return;
    setFormError("");
    // Night deep check 2026-12-20: the ordinary/face path never
    // checked the 16+ box (student path did) — same gate here.
    if (!adult) { setFormError("PulseMarket is for people 16 or older — confirm your age first."); return; }
    const cleanName = fullName.trim();
    if (cleanName.length < 2 || cleanName.length > 100) {
      setFormError("Enter your full name (2–100 characters).");
      return;
    }
    if (!country) {
      setFormError("Choose your country.");
      return;
    }
    // Night deep check 2026-11-28 (M5): the country field is free
    // text and the blur handler only warns — a typo reached the
    // submit and locked in as the country (with the currency
    // silently falling back to USD). Only a country from the list
    // may be submitted, and the currency comes from that country.
    const matchedCountry = COUNTRIES.find(
      (c) => c.name.toLowerCase() === country.trim().toLowerCase()
    );
    if (!matchedCountry) {
      setFormError("Choose your country from the list.");
      return;
    }
    if (!selfieFile) {
      setFormError("Add a selfie photo — the team checks it before approving you.");
      return;
    }
    if (!user?.id) {
      setFormError("Sign in first, then submit your verification.");
      return;
    }
    // Night 2026-12-30: guard BEFORE the ensureSellerId await — a
    // double-tap during that check ran two submits. Released on
    // every error path (here, and the finally below).
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setSubmitting(true);
    if (!(await ensureSellerId())) { inFlightRef.current = false; setSubmitting(false); return; }
    try {
      let serverRow = null;
      try {
        const checked = await withTimeout(fetchVerificationRowChecked(user.id));
        if (checked.failed) {
          setFormError("Could not check your verification — check your connection and try again.");
          return;
        }
        serverRow = checked.row;
      } catch {
        setFormError("Could not check your verification — check your connection and try again.");
        return;
      }
      const serverStatus = serverRow?.status || null;
      const currency = currencyForCountry(matchedCountry.code);
      // 2026-12-24: when a server row exists (approved / pending /
      // resubmit) identity comes from that row, not typed values —
      // typed values only describe a first submit with no row yet.
      const baseRec = (status) => ({
        userId: user.id,
        email: user.email,
        accountType: serverRow?.accountType || "ordinary",
        university: serverRow?.university ?? null,
        studentEmail: serverRow?.studentEmail ?? null,
        studentId: serverRow?.studentId ?? null,
        country: serverRow?.country || matchedCountry.name,
        currency: serverRow?.currency || currency,
        fullName: serverRow?.fullName || cleanName,
        status,
        inviteCode: serverRow?.inviteCode || savedForUser?.inviteCode || null,
        referredBy: savedForUser?.referredBy ?? null,
        submittedAt: serverRow?.submittedAt || new Date().toISOString(),
        idFrontUrl: null,
        idBackUrl: null,
        facePhotoUrl: serverRow?.facePhotoUrl || null,
        govIdFrontUrl: serverRow?.govIdFrontUrl || null,
        rejectionReason: null,
        rejectionNote: null,
      });
      if (serverStatus === "approved") {
        const rec = baseRec("approved");
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
        navigate("/");
        return;
      }
      if (serverStatus === "pending review") {
        const rec = baseRec("pending review");
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        return;
      }
      // Morning deep check 2026-12-08: a rejected DEVICE copy with
      // no server row is NOT a re-submit — the resubmit RPC has no
      // row to update and fails every time, looping the user on
      // the same error with no path to a fresh submit. Only a
      // rejected SERVER row re-submits; without one this is a
      // first submit (saveVerificationRow below).
      const isResubmit = serverStatus === "rejected";
      const keptCode = serverRow?.inviteCode || savedForUser?.inviteCode || null;
      const inviteCode =
        isResubmit && keptCode ? keptCode : generateInviteCode();
      const cleanReferral = referralCode.trim().toUpperCase();
      // Night 2026-12-31: a mistyped referral (I/O/0/1 are never in
      // real codes) used to be dropped silently — say so plainly.
      if (cleanReferral && !/^PM-[A-HJ-NP-Z2-9]{6}$/.test(cleanReferral)) {
        setFormError("That invite code does not look right — check it and try again, or clear it to continue without one.");
        return;
      }
      if (cleanReferral && cleanReferral === inviteCode) {
        setFormError("That is your own invite code — ask the person who invited you for theirs.");
        return;
      }
      const referredBy = isResubmit
        ? savedForUser?.referredBy || null
        : // Morning deep check 2026-12-08: the rescued case above
          // (rejected device copy, no server row) is a first submit
          // by the RPC's lights, but the student already submitted
          // once — keep whoever invited them, as a re-submit does.
          (!serverRow && savedForUser?.status === "rejected" && savedForUser?.referredBy) ||
          (/^PM-[A-HJ-NP-Z2-9]{6}$/.test(cleanReferral) ? cleanReferral : null);
      let photoPaths;
      try {
        // Morning deep check 2026-12-08: the upload used to await
        // with no ceiling — a hung connection left the user on
        // "Submitting…" until reload. Photos need longer than the
        // 15s default on a slow connection.
        photoPaths = await withTimeout(
          uploadFaceVerificationPhotos(user.id, selfieFile, govIdFile),
          60000
        );
      } catch {
        setFormError("Your photos could not be uploaded. Please check your connection and try again.");
        return;
      }
      const rec = {
        ...baseRec("pending review"),
        // Morning 2026-12-28: a rejected user may correct name /
        // country; the corrected values are what gets submitted.
        fullName: cleanName,
        country: matchedCountry.name,
        currency,
        inviteCode,
        referredBy,
        submittedAt: new Date().toISOString(),
        facePhotoUrl: photoPaths.facePath,
        govIdFrontUrl: photoPaths.govIdPath,
      };
      if (isResubmit) {
        try {
          // Milestone 25 follow-up: ordinary re-submits go through
          // the NEW resubmit_face_verification RPC — the student
          // resubmit_verification RPC cannot be redefined and only
          // knows ID front/back photos.
          // Morning deep check 2026-12-08: the re-submit used to
          // await with no ceiling — a hung connection left the
          // user on "Submitting…" until reload.
          await withTimeout(resubmitFaceVerification(photoPaths.facePath, photoPaths.govIdPath, {
            fullName: cleanName,
            country: matchedCountry.name,
            currency,
            changed: cleanName !== (serverRow?.fullName || "")
              || matchedCountry.name !== (serverRow?.country || "")
              || currency !== (serverRow?.currency || ""),
          }));
        } catch (err) {
          // Morning deep check 2026-12-08: on a timeout the
          // re-submit may have landed — check the server row
          // before removing the photos it may now reference.
          if (isTimeoutError(err)) {
            const check = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
            if (!check.failed && check.row?.status === "pending review") {
              saveVerification(rec);
              setSaved(rec);
              onVerified?.(rec);
              try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
              navigate("/");
              return;
            }
            // Night deep check 2026-12-12: if the check itself
            // failed, the save may still have landed — deleting
            // the photos would leave a pending row pointing at
            // nothing. Keep them and say to check again.
            if (check.failed) {
              setFormError("Your connection timed out and we could not check whether your verification saved. Please check again in a moment — do not submit again yet.");
              return;
            }
          }
          await removeVerificationIdPhotos(
            [photoPaths.facePath, photoPaths.govIdPath].filter(Boolean)
          );
          setFormError(
            infraErrorMessage(err) ||
              err?.message ||
              "Could not submit your verification again. Please check your connection and try again."
          );
          return;
        }
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
        navigate("/");
        return;
      }
      let savedToServer = false;
      let saveTimedOut = false;
      try {
        // Morning deep check 2026-12-08: the save used to await
        // with no ceiling — a hung connection left the student on
        // "Submitting…" until reload.
        savedToServer = await withTimeout(saveVerificationRow(user.id, rec));
      } catch (err) {
        savedToServer = false;
        saveTimedOut = isTimeoutError(err);
      }
      let saveCheckFailed = false;
      if (!savedToServer && saveTimedOut) {
        // The save may have landed — check the server row before
        // removing the photos it may now reference.
        const check = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
        if (!check.failed && check.row?.status === "pending review") savedToServer = true;
        // Night deep check 2026-12-12: a failed check proves
        // nothing — keep the photos (the row may reference them).
        saveCheckFailed = check.failed;
      }
      if (!savedToServer && saveCheckFailed) {
        setFormError("Your connection timed out and we could not check whether your verification saved. Please check again in a moment — do not submit again yet.");
        return;
      }
      if (!savedToServer) {
        await removeVerificationIdPhotos(
          [photoPaths.facePath, photoPaths.govIdPath].filter(Boolean)
        );
        setFormError("Could not save your verification. Please check your connection and try again.");
        return;
      }
      if (savedToServer === "referral-refused") {
        // Verification saved; only the invite code was refused.
        const clean = { ...rec, referredBy: null };
        saveVerification(clean); setSaved(clean); onVerified?.(clean);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30 used code must not ride to the next signer
        setCheckNote("Your verification saved, but that invite code was refused — it will not count. Everything else is fine.");
        return;
      }
      saveVerification(rec);
      setSaved(rec);
      onVerified?.(rec);
      try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
      navigate("/");
    } finally {
      inFlightRef.current = false;
      setSubmitting(false);
    }
  }

  async function submitVerification() {
    // Night check 2026-12-16: 16+ attestation at verification submit
    // itself — Google sign-in from /signin creates accounts with no
    // attestation, so this is the gate every path passes through.
    if (!adult) { setFormError("PulseMarket is for people 16 or older — confirm your age first."); return; }
    // Milestone 25: ordinary users submit through their own flow.
    if (accountType === "ordinary") return submitOrdinaryVerification();
    // No busy guard before: a double-tap generated TWO different
    // invite codes and saved the verification twice — the local record
    // could end up holding a different invite code from the server row.
    if (submitting) return;
    setFormError("");
    // Before this fix a student ID of only spaces passed (the button
    // only checked the raw string was non-empty) and a mistyped
    // student email was saved without complaint — and step 2 had no
    // error display at all, so a failed save failed silently.
    const cleanStudentId = studentId.trim();
    if (cleanStudentId.length < 2 || cleanStudentId.length > 50) {
      setFormError("Enter your student ID / matric number (2–50 characters).");
      return;
    }
    // Morning deep check 2026-12-02: the university used to
    // pre-select the first name on the list, so a careless submit
    // filed the wrong university — and it locks after submit. The
    // form now starts empty (see the "Choose…" option above) and a
    // pick is required before any photos upload.
    if (!UNIVERSITY_NAMES.includes(university)) {
      setFormError("Choose your university from the list.");
      return;
    }
    const cleanStudentEmail = studentEmail.trim();
    if (cleanStudentEmail && !EMAIL_RE.test(cleanStudentEmail)) {
      setFormError("That student email does not look right — check it and try again.");
      return;
    }
    if (cleanStudentEmail.length > 120) {
      setFormError("That student email is too long.");
      return;
    }
    // Milestone 17: both sides of the student ID are needed — the
    // team cannot approve a student they cannot check. Refuse here,
    // plainly, instead of saving a photo-less row that would sit in
    // "pending review" forever with nothing to review.
    if (!idFrontFile || !idBackFile) {
      setFormError("Add a photo of the front and back of your student ID — the team checks them before approving you.");
      return;
    }
    if (!user?.id) {
      setFormError("Sign in first, then submit your verification.");
      return;
    }
    // Night 2026-12-30: guard BEFORE the ensureSellerId await — a
    // double-tap during that check ran two submits. Released on
    // every error path (here, and the finally below).
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setSubmitting(true);
    if (!(await ensureSellerId())) { inFlightRef.current = false; setSubmitting(false); return; }
    try {
      // Fresh server check first: the device copy can be stale, and
      // the right path depends on the server status — a first submit,
      // a re-submit after a rejection, or nothing at all because the
      // student is already approved or already under review.
      // Milestone 22: a FAILED check must never look like "no row".
      // It used to fall through as a first-time submitter, so an
      // already-approved student could upload new photos and end up
      // "pending review" on the device while the team still saw the
      // old row. Refuse plainly instead — the student tries again
      // once the check works.
      let serverRow = null;
      try {
        const checked = await withTimeout(fetchVerificationRowChecked(user.id));
        if (checked.failed) {
          setFormError("Could not check your verification — check your connection and try again.");
          return;
        }
        serverRow = checked.row;
      } catch {
        setFormError("Could not check your verification — check your connection and try again.");
        return;
      }
      const serverStatus = serverRow?.status || null;
      if (serverStatus === "approved") {
        // Already approved — nothing to submit. Sync the device copy
        // and go to the app instead of saving a second row.
        const rec = {
          userId: user.id,
          email: user.email,
          accountType: "student",
          university: serverRow.university,
          studentEmail: serverRow.studentEmail,
          studentId: serverRow.studentId,
          status: "approved",
          inviteCode: serverRow.inviteCode,
          referredBy: savedForUser?.referredBy ?? null,
          submittedAt: serverRow.submittedAt,
          idFrontUrl: serverRow.idFrontUrl || null,
          idBackUrl: serverRow.idBackUrl || null,
          rejectionReason: null,
          rejectionNote: null,
        };
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
        navigate("/");
        return;
      }
      if (serverStatus === "pending review") {
        // Already waiting — do not upload again and do not save a
        // second row. Sync the device copy and say so plainly.
        const rec = {
          userId: user.id,
          email: user.email,
          accountType: "student",
          university: serverRow.university,
          studentEmail: serverRow.studentEmail,
          studentId: serverRow.studentId,
          status: "pending review",
          inviteCode: serverRow.inviteCode,
          referredBy: savedForUser?.referredBy ?? null,
          submittedAt: serverRow.submittedAt,
          idFrontUrl: serverRow.idFrontUrl || null,
          idBackUrl: serverRow.idBackUrl || null,
          rejectionReason: null,
          rejectionNote: null,
        };
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        // No form error here: onVerified moves the app to its
        // "under review" screen, which carries the message.
        return;
      }
      // Rejected on the server, or rejected on the device copy when
      // the server could not be reached: submit again with new
      // photos. The invite code and referrer are kept from the first
      // submit — a re-submit never changes who the student is or who
      // invited them.
      // Morning deep check 2026-12-08: a rejected DEVICE copy with
      // no server row is NOT a re-submit — the resubmit RPC has no
      // row to update and fails every time, looping the student on
      // the same error with no path to a fresh submit. Only a
      // rejected SERVER row re-submits; without one this is a
      // first submit (saveVerificationRow below).
      const isResubmit = serverStatus === "rejected";
      const keptCode = serverRow?.inviteCode || savedForUser?.inviteCode || null;
      const inviteCode =
        isResubmit && keptCode ? keptCode : generateInviteCode();
      // Milestone 11: a referral code is accepted only in the real
      // PM-XXXXXX shape. 2027-01-01: a mistyped code gets the same
      // plain error as the ordinary path instead of a silent drop.
      // Your own invite code can never count as your referrer — the code
      // is generated first so it can be compared here, and
      // saveVerificationRow drops a self-referral too.
      const cleanReferral = referralCode.trim().toUpperCase();
      if (cleanReferral && !/^PM-[A-HJ-NP-Z2-9]{6}$/.test(cleanReferral)) {
        setFormError("That invite code does not look right — check it and try again, or clear it to continue without one.");
        return;
      }
      if (cleanReferral && cleanReferral === inviteCode) {
        setFormError("That is your own invite code — ask the student who invited you for theirs.");
        return;
      }
      const referredBy = isResubmit
        ? savedForUser?.referredBy || null
        : // Morning deep check 2026-12-08: the rescued case above
          // (rejected device copy, no server row) is a first submit
          // by the RPC's lights, but the student already submitted
          // once — keep whoever invited them, as a re-submit does.
          (!serverRow && savedForUser?.status === "rejected" && savedForUser?.referredBy) ||
          (/^PM-[A-HJ-NP-Z2-9]{6}$/.test(cleanReferral) ? cleanReferral : null);
      // Milestone 17: the ID photos go up FIRST, to the private
      // verification-ids bucket. If either upload fails, nothing is
      // saved — no row is ever written claiming photos exist when
      // they do not.
      // Morning deep check 2026-12-08: the upload used to await
      // with no ceiling — a hung connection left the student on
      // "Submitting…" until reload. Photos need longer than the
      // 15s default on a slow connection.
      let photoPaths;
      try {
        photoPaths = await withTimeout(
          uploadVerificationIdPhotos(user.id, idFrontFile, idBackFile),
          60000
        );
      } catch {
        setFormError("Your ID photos could not be uploaded. Please check your connection and try again.");
        return;
      }
      const rec = {
        userId: user.id,
        email: user.email,
        accountType: "student",
        // On a re-submit the university, student email and student
        // ID are locked server-side (the resubmit RPC only moves
        // status + photos), so the local record must carry the
        // server's values, not whatever was typed in the form —
        // otherwise the device copy claims a university the server
        // never recorded.
        // Morning 2026-12-28: corrected details on a rejected
        // resubmit are submitted, not silently replaced by the old
        // server values.
        university,
        studentEmail: cleanStudentEmail,
        studentId: cleanStudentId,
        status: "pending review",
        inviteCode,
        referredBy,
        submittedAt: new Date().toISOString(),
        idFrontUrl: photoPaths.frontPath,
        idBackUrl: photoPaths.backPath,
        // Back under review — any earlier rejection reason is spent.
        rejectionReason: null,
        rejectionNote: null,
      };
      if (isResubmit) {
        // Back to 'pending review' through the RPC — the app never
        // writes a status itself. If it fails, remove the new photos
        // again so they do not sit orphaned in the bucket.
        try {
          await withTimeout(resubmitVerification(photoPaths.frontPath, photoPaths.backPath, {
            university,
            studentId: cleanStudentId,
            studentEmail: cleanStudentEmail,
            changed: university !== (serverRow?.university || "")
              || cleanStudentId !== (serverRow?.studentId || "")
              || cleanStudentEmail !== (serverRow?.studentEmail || ""),
          }));
        } catch (err) {
          // Morning deep check 2026-12-08: on a timeout the
          // re-submit may have landed — check the server row
          // before removing the photos it may now reference.
          if (isTimeoutError(err)) {
            const check = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
            if (!check.failed && check.row?.status === "pending review") {
              saveVerification(rec);
              setSaved(rec);
              onVerified?.(rec);
              try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
              navigate("/");
              return;
            }
            // Night deep check 2026-12-12: if the check itself
            // failed, the save may still have landed — deleting
            // the photos would leave a pending row pointing at
            // nothing. Keep them and say to check again.
            if (check.failed) {
              setFormError("Your connection timed out and we could not check whether your verification saved. Please check again in a moment — do not submit again yet.");
              return;
            }
          }
          await removeVerificationIdPhotos([photoPaths.frontPath, photoPaths.backPath]);
          setFormError(
            infraErrorMessage(err) ||
              err?.message ||
              "Could not submit your verification again. Please check your connection and try again."
          );
          return;
        }
        saveVerification(rec);
        setSaved(rec);
        onVerified?.(rec);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
        navigate("/");
        return;
      }
      // First submit: save to the server FIRST. The device copy
      // must never claim a verification the server does not have,
      // and a failed save used to leave the photos orphaned in the
      // bucket with a local record saying "pending review". If the
      // save fails, remove the photos just uploaded and say so
      // plainly — the student can try again. (The old code set the
      // local record and navigated on before saving, and swallowed
      // the server error.)
      let savedToServer = false;
      let saveTimedOut = false;
      try {
        // Morning deep check 2026-12-08: the save used to await
        // with no ceiling — a hung connection left the student on
        // "Submitting…" until reload.
        savedToServer = await withTimeout(saveVerificationRow(user.id, rec));
      } catch (err) {
        savedToServer = false;
        saveTimedOut = isTimeoutError(err);
      }
      let saveCheckFailed = false;
      if (!savedToServer && saveTimedOut) {
        // The save may have landed — check the server row before
        // removing the photos it may now reference.
        const check = await fetchVerificationRowChecked(user.id).catch(() => ({ row: null, failed: true }));
        if (!check.failed && check.row?.status === "pending review") savedToServer = true;
        // Night deep check 2026-12-12: a failed check proves
        // nothing — keep the photos (the row may reference them).
        saveCheckFailed = check.failed;
      }
      if (!savedToServer && saveCheckFailed) {
        setFormError("Your connection timed out and we could not check whether your verification saved. Please check again in a moment — do not submit again yet.");
        return;
      }
      if (!savedToServer) {
        await removeVerificationIdPhotos([photoPaths.frontPath, photoPaths.backPath]);
        setFormError("Could not save your verification. Please check your connection and try again.");
        return;
      }
      if (savedToServer === "referral-refused") {
        // Verification saved; only the invite code was refused.
        const clean = { ...rec, referredBy: null };
        saveVerification(clean); setSaved(clean); onVerified?.(clean);
        try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30 used code must not ride to the next signer
        setCheckNote("Your verification saved, but that invite code was refused — it will not count. Everything else is fine.");
        return;
      }
      saveVerification(rec);
      setSaved(rec);
      onVerified?.(rec);
      try { localStorage.removeItem("pm-invite-code"); localStorage.removeItem("pm-invite-code-at"); } catch { /* ignore */ } // 2026-12-30
      navigate("/");
    } finally {
      inFlightRef.current = false;
      setSubmitting(false);
    }
  }

  // A student under review asks the server again instead of signing
  // out and back in — the team may have approved them since this
  // page loaded. A fresh 'approved' row opens the app at once.
  async function checkStatus() {
    if (!user?.id || checking) return;
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setChecking(true);
    setCheckNote("");
    try {
      // Night deep check 2026-12-01 (MINOR-2): the plain read
      // returns null both when the read failed AND when no row
      // exists, and the old code always blamed the connection —
      // a student who had never submitted was told to check their
      // connection. The checked read tells the two apart.
      const checked = await withTimeout(fetchVerificationRowChecked(user.id));
      if (checked.failed) {
        setCheckNote("Could not check your verification — check your connection and try again later.");
        return;
      }
      const row = checked.row;
      if (!row) {
        setCheckNote("No verification on file yet — submit the form below.");
        return;
      }
      const rec = {
        userId: row.userId,
        email: user.email,
        accountType: row.accountType || "student",
        university: row.university,
        studentEmail: row.studentEmail,
        studentId: row.studentId,
        country: row.country || null,
        currency: row.currency || "NGN",
        fullName: row.fullName || null,
        facePhotoUrl: row.facePhotoUrl || null,
        govIdFrontUrl: row.govIdFrontUrl || null,
        status: row.status,
        inviteCode: row.inviteCode,
        referredBy: savedForUser?.referredBy ?? null,
        submittedAt: row.submittedAt,
        idFrontUrl: row.idFrontUrl || null,
        idBackUrl: row.idBackUrl || null,
        rejectionReason: row.rejectionReason || null,
        rejectionNote: row.rejectionNote || null,
      };
      saveVerification(rec);
      setSaved(rec);
      onVerified?.(rec);
      if (row.status === "approved") navigate("/");
      else setCheckNote(row.status === "rejected"
        ? "Your verification was not approved — check the reason on this page and submit again."
        : "Still under review — the team has not approved it yet. Try again later.");
    } catch {
      // Night deep check 2026-11-28: this had try/finally but no
      // catch, so an unexpected failure showed nothing at all.
      setCheckNote("Could not check your verification — check your connection and try again later.");
    } finally {
      inFlightRef.current = false;
      setChecking(false);
    }
  }

  // Milestone 19 (Decision 2): pick one replacement photo while
  // under review. Same checks as the submit form: a photo, under
  // the size limit. A bad pick clears that side only.
  function pickReplacePhoto(e, setPreview, setFile) {
    const f = e.target.files?.[0];
    if (!f) return;
    if (!isImageFile(f)) {
      setReplaceError("That file is not a photo — take a photo of your student ID.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    if (f.size > MAX_FILE_MB * 1024 * 1024) {
      setReplaceError(`That photo is too big — keep ID photos under ${MAX_FILE_MB}MB.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    setReplaceError("");
    setReplaceDone("");
    setFile(f);
    const token = (pickTokenRef.current.get(setPreview) || 0) + 1; // 2026-12-31 preview race
    pickTokenRef.current.set(setPreview, token);
    const r = new FileReader();
    r.onload = () => { if (pickTokenRef.current.get(setPreview) === token) setPreview(r.result); };
    r.onerror = () => {
      if (pickTokenRef.current.get(setPreview) !== token) return;
      setReplaceError("Could not read that photo — try picking it again.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
    };
    r.readAsDataURL(f);
  }

  // Milestone 19 (Decision 2): replace both ID photos while still
  // under review. The helper uploads first and only then calls the
  // server — if anything fails, the row is untouched and the old
  // photos stay the ones under review. Status stays 'pending
  // review'; the team reviews the new photos.
  async function replacePhotos() {
    if (replacing) return;
    setReplaceError("");
    setReplaceDone("");
    if (!replaceFrontFile || !replaceBackFile) {
      setReplaceError("Add a photo of the front and back of your student ID.");
      return;
    }
    if (!user?.id) {
      setReplaceError("Sign in first, then replace your photos.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setReplacing(true);
    try {
      // Morning deep check 2026-12-01 (m27): check the server row
      // first, like the face-photo flow below — only a row still
      // 'pending review' may replace. A failed check refuses
      // plainly instead of looking like a first-timer, and an
      // approved or rejected row is refused instead of swapping
      // photos on a row the team has already decided.
      const checked = await withTimeout(fetchVerificationRowChecked(user.id));
      if (checked.failed || !checked.row) {
        setReplaceError("Could not check your verification — check your connection and try again.");
        return;
      }
      if (checked.row.status !== "pending review") {
        setReplaceError(
          checked.row.status === "approved"
            ? "Your verification is already approved — nothing to replace."
            : "Your verification is no longer under review — submit again from the form instead."
        );
        return;
      }
      const photoPaths = await withTimeout(
        replaceVerificationPhotos(
          user.id,
          replaceFrontFile,
          replaceBackFile
        ),
        60000
      );
      const rec = {
        ...saved,
        status: "pending review",
        idFrontUrl: photoPaths.frontPath,
        idBackUrl: photoPaths.backPath,
      };
      saveVerification(rec);
      setSaved(rec);
      setReplaceFront(null);
      setReplaceBack(null);
      setReplaceFrontFile(null);
      setReplaceBackFile(null);
      setReplaceDone("Photos replaced — the team will review your new photos. You are still in the queue.");
    } catch (err) {
      setReplaceError(
        infraErrorMessage(err) || err?.message || "Could not replace your ID photos. Please check your connection and try again."
      );
    } finally {
      inFlightRef.current = false;
      setReplacing(false);
    }
  }

  // Milestone 25 follow-up: pick one replacement selfie / gov ID
  // photo while under review. Same checks as the ordinary submit
  // form: a photo, under the size limit. A bad pick clears that side
  // only. The gov ID is optional, so its picker never errors when
  // nothing is picked.
  function pickReplaceFacePhoto(e, setPreview, setFile, label) {
    const f = e.target.files?.[0];
    if (!f) return;
    if (!isImageFile(f)) {
      setReplaceFaceError(`That file is not a photo — take a photo of ${label}.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    if (f.size > MAX_FILE_MB * 1024 * 1024) {
      setReplaceFaceError(`That photo is too big — keep photos under ${MAX_FILE_MB}MB.`);
      e.target.value = "";
      setPreview(null);
      setFile(null);
      return;
    }
    setReplaceFaceError("");
    setReplaceFaceDone("");
    setFile(f);
    const token = (pickTokenRef.current.get(setPreview) || 0) + 1; // 2026-12-31 preview race
    pickTokenRef.current.set(setPreview, token);
    const r = new FileReader();
    r.onload = () => { if (pickTokenRef.current.get(setPreview) === token) setPreview(r.result); };
    r.onerror = () => {
      if (pickTokenRef.current.get(setPreview) !== token) return;
      setReplaceFaceError("Could not read that photo — try picking it again.");
      e.target.value = "";
      setPreview(null);
      setFile(null);
    };
    r.readAsDataURL(f);
  }

  // Milestone 25 follow-up: replace the selfie (+ optional gov ID)
  // while still under review. Same guards as the student flow:
  // double-tap guard, server-check-first (only a row still
  // 'pending review' may replace — a failed check refuses plainly
  // instead of looking like a first-timer), and orphan cleanup on
  // failure (inside replaceFaceVerificationPhotos: upload first,
  // RPC second, new photos removed again if the RPC fails).
  async function replaceFacePhotos() {
    if (replacingFace) return;
    setReplaceFaceError("");
    setReplaceFaceDone("");
    if (!replaceSelfieFile) {
      setReplaceFaceError("Add a selfie photo.");
      return;
    }
    if (!user?.id) {
      setReplaceFaceError("Sign in first, then replace your photos.");
      return;
    }
    // Morning deep check 2026-12-02: the state flag above only
    // flips AFTER a re-render, so a same-tick double-tap passed the
    // guard twice (submitVerification once generated TWO invite
    // codes). The synchronous ref flips in the same tick.
    if (inFlightRef.current) return;
    inFlightRef.current = true;
    setReplacingFace(true);
    try {
      const checked = await withTimeout(fetchVerificationRowChecked(user.id));
      if (checked.failed || !checked.row) {
        setReplaceFaceError("Could not check your verification — check your connection and try again.");
        return;
      }
      if (checked.row.status !== "pending review") {
        setReplaceFaceError(
          checked.row.status === "approved"
            ? "Your verification is already approved — nothing to replace."
            : "Your verification is no longer under review — submit again from the form instead."
        );
        return;
      }
      const photoPaths = await withTimeout(
        replaceFaceVerificationPhotos(
          user.id,
          replaceSelfieFile,
          replaceGovIdFile
        ),
        60000
      );
      const rec = {
        ...saved,
        status: "pending review",
        facePhotoUrl: photoPaths.facePath,
        govIdFrontUrl: photoPaths.govIdPath ?? saved?.govIdFrontUrl ?? null,
      };
      saveVerification(rec);
      setSaved(rec);
      setReplaceSelfie(null);
      setReplaceGovId(null);
      setReplaceSelfieFile(null);
      setReplaceGovIdFile(null);
      setReplaceFaceDone("Photos replaced — the team will review your new photos. You are still in the queue.");
    } catch (err) {
      setReplaceFaceError(
        infraErrorMessage(err) || err?.message || "Could not replace your photos. Please check your connection and try again."
      );
    } finally {
      inFlightRef.current = false;
      setReplacingFace(false);
    }
  }

  // Verification already submitted on this device, for this
  // student — a copy belonging to another student never renders
  // here (see savedForUser above).
  if (savedForUser) {
    const saved = savedForUser;
    // Night deep check 2026-12-06: the signed-out branch that used
    // to sit here ("Welcome back — sign in to continue") is gone:
    // savedForUser is null whenever nobody is signed in (see above),
    // so it could never render. A signed-out visitor now falls
    // through to the create-account form below, as before.
    // Approved: nothing to do again — straight into the app.
    if (saved.status === "approved") {
      return (
        <div className="space-y-4 pt-4">
          <h1 className="text-2xl font-bold">Verification approved</h1>
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            {saved.accountType === "ordinary" ? (
              <>
                <p><b>Name:</b> {saved.fullName}</p>
                <p className="mt-1"><b>Country:</b> {saved.country}</p>
                <p className="mt-1"><b>Currency:</b> {saved.currency || "NGN"}</p>
                <p className="mt-1"><b>Invite code:</b> {saved.inviteCode}</p>
                <p className="mt-2 text-neutral-500">
                  Your country and currency are now locked to {saved.country}. Your details
                  are saved on PulseMarket&apos;s server, so they follow you to any
                  phone you sign in on.
                </p>
              </>
            ) : (
              <>
                <p><b>University:</b> {saved.university}</p>
                <p className="mt-1"><b>Student ID:</b> {saved.studentId || "—"}</p>
                <p className="mt-1"><b>Invite code:</b> {saved.inviteCode}</p>
                <p className="mt-2 text-neutral-500">
                  Your university is now locked to {saved.university}. Your details
                  are saved on PulseMarket&apos;s server, so they follow you to any
                  phone you sign in on.
                </p>
              </>
            )}
          </div>
          <PrimaryButton className="w-full" onClick={() => navigate("/")}>
            Continue to the app
          </PrimaryButton>
          <button className="w-full text-center text-sm text-neutral-500 underline" disabled={checking} onClick={checkStatus}>
            {checking ? "Checking…" : "Check again"}
          </button>
          {checkNote ? <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-800 dark:text-neutral-200">{checkNote}</p> : null}
          <button className="w-full text-center text-sm text-neutral-500 underline" onClick={handleSignOut}>Not {user.email}? Sign out</button>
        </div>
      );
    }
    // Under review: plain waiting state, no way into the app from
    // here, and no second submit — the team already has this one.
    // "Check again" asks the server in case they have approved it
    // since.
    // Morning deep check 2026-12-01 (m26): this used to render for
    // ANY status that was not approved or rejected — an unknown
    // status (a stale device copy, a new server value) showed as
    // "under review". Only the statuses the code actually uses
    // ('pending review', set on submit and on replace) get the
    // waiting screen; anything else gets a plain error below.
    // Milestone 19 (Decision 2): a student still waiting CAN
    // replace their ID photos — e.g. they realised the first ones
    // were blurry. The new photos go up first and the server swaps
    // them in; status stays 'pending review'. Milestone 25
    // follow-up: an ordinary user still waiting can replace their
    // selfie (+ optional gov ID) the same way, through the new
    // replace_face_verification_photos RPC.
    // A rejected student does NOT land here: they fall through to
    // the form below and submit again with new photos.
    // Morning deep check 2026-12-01 (m26): an unknown status is not
    // "under review" — say so plainly and offer a re-check instead
    // of showing the waiting screen for a state nobody recognises.
    if (
      saved.status !== "approved" &&
      saved.status !== "rejected" &&
      saved.status !== "pending review"
    ) {
      return (
        <div className="space-y-4 pt-4">
          <h1 className="text-2xl font-bold">We could not tell the state of your verification</h1>
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            <p>
              Your verification is in a state we do not recognise — it is not approved, rejected
              or under review. Your details are safe; the team has not lost them.
            </p>
            <p className="mt-2 text-neutral-500">
              Check again, or email the PulseMarket team at pulsemarketsupport@gmail.com and tell
              them your account email.
            </p>
          </div>
          <PrimaryButton className="w-full" disabled={checking} onClick={checkStatus}>
            {checking ? "Checking…" : "Check again"}
          </PrimaryButton>
          {checkNote ? (
            <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-800 dark:text-neutral-200">
              {checkNote}
            </p>
          ) : null}
        </div>
      );
    }
    if (saved.status === "pending review") {
      return (
        <div className="space-y-4 pt-4">
          <h1 className="text-2xl font-bold">Your verification is under review</h1>
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            {saved.accountType === "ordinary" ? (
              <>
                <p><b>Name:</b> {saved.fullName}</p>
                <p className="mt-1"><b>Country:</b> {saved.country}</p>
                <p className="mt-2 text-neutral-500">
                  Thanks — we have your details and selfie. The
                  PulseMarket team is checking them. You will be able to post
                  items and chat with sellers once you are approved.
                </p>
              </>
            ) : (
              <>
                <p><b>University:</b> {saved.university}</p>
                <p className="mt-1"><b>Student ID:</b> {saved.studentId || "—"}</p>
                <p className="mt-2 text-neutral-500">
                  Thanks — we have your student details and ID photos. The
                  PulseMarket team is checking them. You will be able to post
                  items and chat with sellers once you are approved.
                </p>
              </>
            )}
          </div>
          <PrimaryButton className="w-full" disabled={checking} onClick={checkStatus}>
            {checking ? "Checking…" : "Check again — I may be approved now"}
          </PrimaryButton>
          {checkNote ? (
            <p className="rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-800 dark:text-neutral-200">
              {checkNote}
            </p>
          ) : null}
{saved.accountType === "ordinary" ? (
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            <p className="font-semibold">Selfie not clear?</p>
            <p className="mt-1 text-neutral-500">
              You can replace your selfie while you wait — the team
              will review the new one. A government ID photo is optional.
            </p>
            <div className="mt-3 grid grid-cols-2 gap-2">
              <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
                Selfie
                <input type="file" accept="image/*" capture="user" onChange={(e) => pickReplaceFacePhoto(e, setReplaceSelfie, setReplaceSelfieFile, "your face")} className="mt-2 block w-full text-xs" />
                {replaceSelfie ? <img src={replaceSelfie} alt="New selfie" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
              </label>
              <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
                Government ID (optional)
                <input type="file" accept="image/*" onChange={(e) => pickReplaceFacePhoto(e, setReplaceGovId, setReplaceGovIdFile, "your government ID")} className="mt-2 block w-full text-xs" />
                {replaceGovId ? <img src={replaceGovId} alt="New government ID" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
              </label>
            </div>
            {replaceFaceError ? (
              <p className="mt-3 rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
                {replaceFaceError}
              </p>
            ) : null}
            {replaceFaceDone ? (
              <p className="mt-3 rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-800 dark:text-neutral-200">
                {replaceFaceDone}
              </p>
            ) : null}
            <button
              className="mt-3 w-full rounded-xl border border-neutral-300 px-4 py-2 text-sm font-semibold dark:border-neutral-700"
              disabled={!replaceSelfieFile || replacingFace}
              onClick={replaceFacePhotos}
            >
              {replacingFace ? "Replacing…" : "Replace photos"}
            </button>
          </div>
        ) : (
          <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
            <p className="font-semibold">Photos not clear?</p>
            <p className="mt-1 text-neutral-500">
              You can replace your ID photos while you wait — the team
              will review the new ones.
            </p>
            <div className="mt-3 grid grid-cols-2 gap-2">
              <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
                ID front
                <input type="file" accept="image/*" onChange={(e) => pickReplacePhoto(e, setReplaceFront, setReplaceFrontFile)} className="mt-2 block w-full text-xs" />
                {replaceFront ? <img src={replaceFront} alt="New ID front" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
              </label>
              <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
                ID back
                <input type="file" accept="image/*" onChange={(e) => pickReplacePhoto(e, setReplaceBack, setReplaceBackFile)} className="mt-2 block w-full text-xs" />
                {replaceBack ? <img src={replaceBack} alt="New ID back" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
              </label>
            </div>
            {replaceError ? (
              <p className="mt-3 rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
                {replaceError}
              </p>
            ) : null}
            {replaceDone ? (
              <p className="mt-3 rounded-xl bg-neutral-100 p-3 text-sm text-neutral-700 dark:bg-neutral-800 dark:text-neutral-200">
                {replaceDone}
              </p>
            ) : null}
            <button
              className="mt-3 w-full rounded-xl border border-neutral-300 px-4 py-2 text-sm font-semibold dark:border-neutral-700"
              disabled={!replaceFrontFile || !replaceBackFile || replacing}
              onClick={replacePhotos}
            >
              {replacing ? "Replacing…" : "Replace photos"}
            </button>
          </div>
          )}
          <button
            className="w-full text-center text-sm text-neutral-500 underline"
            onClick={handleSignOut}
          >
            Not {user.email}? Sign out
          </button>
          {signOutError ? (
            <p className="text-center text-sm text-red-600">{signOutError}</p>
          ) : null}
        </div>
      );
    }
  }

  // Step 2 — signed in, not verified yet (or rejected and submitting
  // again): the verification form.
  if (user) {
    const isResubmitForm = savedForUser?.status === "rejected";
    // Morning deep check 2026-12-10: the locked fields below are
    // still validated on submit — a saved value that no longer
    // passes (a university renamed off the 20-name list, a country
    // renamed, an old record with a short student ID or a mistyped
    // email from before the format check) dead-ended the re-submit
    // with a disabled field the student could not change. Only lock
    // a field when its saved value still passes validation.
    // Morning 2026-12-28: rejected users can correct these details
    // and the corrections save on resubmit (draft milestone-93), so
    // the fields stay editable. Invite code stays locked below.
    const uniLocked = false;
    const studentIdLocked = false;
    const studentEmailLocked = false;
    const nameLocked = false;
    const countryLocked = false;
    // Milestone 25: pick the account type first (unless this is a
    // re-submit, which keeps the type from the first submit).
    if (!isResubmitForm && !accountType) {
      return (
        <div className="space-y-5">
          <h1 className="text-2xl font-bold">Verify who you are</h1>
          <p className="text-neutral-500">
            Signed in as {user.email}. PulseMarket is open to everyone —
            students and anyone else. Pick the one that fits you.
          </p>
          <div className="space-y-3">
            <button
              type="button"
              onClick={() => setAccountType("student")}
              className="w-full rounded-2xl border border-neutral-300 p-4 text-left dark:border-neutral-700"
            >
              <p className="font-bold">I am a student</p>
              <p className="mt-1 text-sm text-neutral-500">
                Verify with your university, student email and student ID.
              </p>
            </button>
            <button
              type="button"
              onClick={() => setAccountType("ordinary")}
              className="w-full rounded-2xl border border-neutral-300 p-4 text-left dark:border-neutral-700"
            >
              <p className="font-bold">I am not a student</p>
              <p className="mt-1 text-sm text-neutral-500">
                Verify with your full name, country and a selfie photo.
                A government ID photo is optional.
              </p>
            </button>
          </div>
          <button
            className="w-full text-center text-sm text-neutral-500 underline"
            onClick={handleSignOut}
          >
            Not {user.email}? Sign out
          </button>
          {signOutError ? (
            <p className="text-center text-sm text-red-600">{signOutError}</p>
          ) : null}
        </div>
      );
    }
    // Milestone 25: the ordinary (non-student) form.
    if (accountType === "ordinary") {
      const countryOptions = COUNTRIES.filter((c) =>
        !countrySearch ||
        c.name.toLowerCase().includes(countrySearch.toLowerCase())
      );
      const ordinaryCurrency = currencyForCountry(
        COUNTRIES.find((c) => c.name === country)?.code
      );
      return (
        <div className="space-y-5">
          <h1 className="text-2xl font-bold">
            {isResubmitForm ? "Submit your verification again" : "Verify who you are"}
          </h1>
          {isResubmitForm ? (
            <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
              {rejectionMessage(saved?.rejectionReason, "ordinary")}
              {saved?.rejectionNote ? (
                <>
                  <br />
                  Note from the team: &ldquo;{saved.rejectionNote}&rdquo;
                </>
              ) : null}
              <br />
              Check your details and take a clear selfie, then submit again.
              Correct your name or country if they were wrong. Your invite code stays the same.
            </p>
          ) : (
            <p className="text-neutral-500">
              Signed in as {user.email}. Your country and currency lock
              after verification.
            </p>
          )}
          <label className="block text-sm font-semibold">
            Full name
            <input
              value={fullName}
              onChange={(e) => setFullName(e.target.value)}
              maxLength={100}
              placeholder="e.g. Adaeze Okafor"
              disabled={nameLocked}
              className={`${inputCls} mt-1`}
            />
          </label>
          <label className="block text-sm font-semibold">
            Seller ID
            <span className="mt-1 flex items-center rounded-2xl border border-neutral-300 bg-white px-3 dark:border-neutral-700 dark:bg-transparent">
              <span className="font-bold text-neutral-500">@</span>
              <input value={sellerId} disabled={sellerIdLocked} maxLength={24} autoCapitalize="none" autoCorrect="off" placeholder="richardshop" aria-label="Seller ID"
                onChange={(e) => { sellerIdDirtyRef.current = true; setSellerId(normalizeSellerHandle(e.target.value)); setSellerIdNote(""); }}
                className="min-h-12 w-full bg-transparent px-1 text-base outline-none disabled:opacity-60" />
            </span>
            <span className="mt-1 block text-xs font-semibold text-neutral-500">Your public shop ID, like @richardshop. Same ID in PulseHub. It becomes active after verification approval.</span>
            {sellerIdNote ? <span role="status" className="mt-1 block text-xs font-bold text-[#072A4D]">{sellerIdNote}</span> : null}
          </label>
          <label className="block text-sm font-semibold">
            Country
            <input
              value={countrySearch || country}
              onChange={(e) => {
                setCountrySearch(e.target.value);
                setCountry(e.target.value);
              }}
              onBlur={() => {
                // Keep only a real country from the list — a free
                // typo must not become the locked country.
                const match = COUNTRIES.find(
                  (c) => c.name.toLowerCase() === country.trim().toLowerCase()
                );
                if (match) {
                  setCountry(match.name);
                  setCountrySearch("");
                } else {
                  setFormError("Choose your country from the list.");
                }
              }}
              list="country-list"
              placeholder="Start typing your country…"
              disabled={countryLocked}
              className={`${inputCls} mt-1`}
            />
            <datalist id="country-list">
              {countryOptions.map((c) => (
                <option key={c.code} value={c.name} />
              ))}
            </datalist>
          </label>
          <p className="text-sm text-neutral-500">
            Currency: {ordinaryCurrency} — prices you list are in {ordinaryCurrency}.
            Buyers see an approximate conversion into their own currency, labelled as an estimate.
          </p>
          <label className="block text-sm font-semibold">
            Invite code (optional) — if a friend invited you
            <input
              value={referralCode}
              onChange={(e) => setReferralCode(e.target.value)}
              maxLength={9}
              placeholder="e.g. PM-AB12CD"
              disabled={isResubmitForm}
              className={`${inputCls} mt-1`}
            />
          </label>
          <div className="grid grid-cols-2 gap-2">
            <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
              Selfie photo (required)
              <input
                type="file"
                accept="image/*"
                capture="user"
                onChange={(e) => pickOrdinaryPhoto(e, setSelfie, setSelfieFile, "your face")}
                className="mt-2 block w-full text-xs"
              />
              {selfie ? <img src={selfie} alt="Selfie" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
            </label>
            <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
              Government ID (optional)
              <input
                type="file"
                accept="image/*"
                onChange={(e) => pickOrdinaryPhoto(e, setGovId, setGovIdFile, "your government ID")}
                className="mt-2 block w-full text-xs"
              />
              {govId ? <img src={govId} alt="Government ID" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
            </label>
          </div>
          {!selfieFile ? (
            <p className="text-sm text-neutral-500">
              A selfie is needed — the team checks it before approving you.
              Your photos stay private; only the PulseMarket team sees them.
            </p>
          ) : null}
          {formError ? (
            <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
              {formError}
            </p>
          ) : null}
                    <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" checked={adult} onChange={(e) => setAdult(e.target.checked)} className="mt-0.5 h-5 w-5 shrink-0 accent-[#0B3C6D]" />
            <span>I am 16 or older and I agree to the Terms and Privacy Policy.</span>
          </label>
<PrimaryButton
            className="w-full"
            disabled={!fullName.trim() || !country || !selfieFile || !sellerId.trim() || submitting}
            onClick={submitVerification}
          >
            {submitting ? "Submitting…" : isResubmitForm ? "Submit again" : "Review & submit"}
          </PrimaryButton>
          {!isResubmitForm ? (
            <button
              className="w-full text-center text-sm text-neutral-500 underline"
              onClick={() => setAccountType(null)}
            >
              I picked the wrong one — go back
            </button>
          ) : null}
          <button
            className="w-full text-center text-sm text-neutral-500 underline"
            onClick={handleSignOut}
          >
            Not {user.email}? Sign out
          </button>
          {signOutError ? (
            <p className="text-center text-sm text-red-600">{signOutError}</p>
          ) : null}
          <p className="text-center text-xs text-neutral-400">
            People 16+ only. By joining you agree to the{" "}
            <Link to="/terms" className="underline">Terms</Link> and{" "}
            <Link to="/privacy" className="underline">Privacy Policy</Link> — meet in
            safe places and never pay outside the app for shipped items.
          </p>
        </div>
      );
    }
    return (
      <div className="space-y-5">
        <h1 className="text-2xl font-bold">
          {isResubmitForm ? "Submit your verification again" : "Verify you are a student"}
        </h1>
        {isResubmitForm ? (
          <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
            {rejectionMessage(saved?.rejectionReason, saved?.accountType)}
            {saved?.rejectionNote ? (
              <>
                <br />
                Note from the team: &ldquo;{saved.rejectionNote}&rdquo;
              </>
            ) : null}
            <br />
            Check your details and take clear photos of both sides of
            your student ID, then submit again. Correct your
            university, student ID or student email if they were
            wrong. Your invite code stays the same.
          </p>
        ) : (
          <p className="text-neutral-500">
            Signed in as {user.email}. Prove you are a real student — your
            university and currency lock after verification.
          </p>
        )}

        <label className="block text-sm font-semibold">
          Seller ID
          <span className="mt-1 flex items-center rounded-2xl border border-neutral-300 bg-white px-3 dark:border-neutral-700 dark:bg-transparent">
          <span className="font-bold text-neutral-500">@</span>
          <input value={sellerId} disabled={sellerIdLocked} maxLength={24} autoCapitalize="none" autoCorrect="off" placeholder="richardshop" aria-label="Seller ID"
              onChange={(e) => { sellerIdDirtyRef.current = true; setSellerId(normalizeSellerHandle(e.target.value)); setSellerIdNote(""); }}
              className="min-h-12 w-full bg-transparent px-1 text-base outline-none disabled:opacity-60" />
          </span>
          <span className="mt-1 block text-xs font-semibold text-neutral-500">Your public shop ID, like @richardshop. Same ID in PulseHub. It becomes active after verification approval.</span>
          {sellerIdNote ? <span role="status" className="mt-1 block text-xs font-bold text-[#072A4D]">{sellerIdNote}</span> : null}
        </label>
        <label className="block text-sm font-semibold">
          University
          <select value={university} onChange={(e) => setUniversity(e.target.value)} disabled={uniLocked} className={`${inputCls} mt-1`}>
            <option value="">Choose your university…</option>
            {UNIVERSITY_NAMES.map((u) => <option key={u}>{u}</option>)}
          </select>
        </label>
        <label className="block text-sm font-semibold">
          Student email (optional)
          <input value={studentEmail} onChange={(e) => setStudentEmail(e.target.value)} type="email" placeholder="you@university.edu.ng" disabled={studentEmailLocked} className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">
          Student ID / matric number
          <input value={studentId} onChange={(e) => setStudentId(e.target.value)} maxLength={50} placeholder="e.g. U2026/04115" disabled={studentIdLocked} className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">
          Invite code (optional) — if a friend invited you
          <input value={referralCode} onChange={(e) => setReferralCode(e.target.value)} maxLength={9} placeholder="e.g. PM-AB12CD" disabled={isResubmitForm} className={`${inputCls} mt-1`} />
        </label>
        <div className="grid grid-cols-2 gap-2">
          <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
            ID front
            <input type="file" accept="image/*" onChange={(e) => filePreview(e, setIdFront, setIdFrontFile)} className="mt-2 block w-full text-xs" />
            {idFront ? <img src={idFront} alt="ID front" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
          </label>
          <label className="block rounded-2xl border border-dashed border-neutral-300 p-4 text-center text-sm dark:border-neutral-700">
            ID back
            <input type="file" accept="image/*" onChange={(e) => filePreview(e, setIdBack, setIdBackFile)} className="mt-2 block w-full text-xs" />
            {idBack ? <img src={idBack} alt="ID back" className="mt-2 h-20 w-full rounded-lg object-cover" /> : null}
          </label>
        </div>
        {!idFrontFile || !idBackFile ? (
          <p className="text-sm text-neutral-500">
            Photos of the front and back of your student ID are needed — the
            team checks them before approving you.
          </p>
        ) : null}

        {formError ? (
          <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
            {formError}
          </p>
        ) : null}

                <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" checked={adult} onChange={(e) => setAdult(e.target.checked)} className="mt-0.5 h-5 w-5 shrink-0 accent-[#0B3C6D]" />
          <span>I am 16 or older and I agree to the Terms and Privacy Policy.</span>
        </label>
<PrimaryButton
          className="w-full"
          disabled={!studentId.trim() || !idFrontFile || !idBackFile || !sellerId.trim() || submitting}
          onClick={submitVerification}
        >
          {submitting ? "Submitting…" : isResubmitForm ? "Submit again" : "Review & submit"}
        </PrimaryButton>
        <button
          className="w-full text-center text-sm text-neutral-500 underline"
          onClick={handleSignOut}
        >
          Not {user.email}? Sign out
        </button>
        {signOutError ? (
          <p className="text-center text-sm text-red-600">{signOutError}</p>
        ) : null}
        <p className="text-center text-xs text-neutral-400">
          People 16+ only. By joining you agree to the{" "}
          <Link to="/terms" className="underline">Terms</Link> and{" "}
          <Link to="/privacy" className="underline">Privacy Policy</Link> — meet in
          safe places and never pay outside the app for shipped items.
        </p>
      </div>
    );
  }

  // Waiting for the confirmation email to be clicked.
  if (awaitingConfirmation) {
    return (
      <div className="space-y-4 pt-10 text-center">
        <h1 className="text-2xl font-bold">Check your email</h1>
        <p className="text-neutral-500">
          We sent a confirmation link to {email}. Click it, then sign in — your
          verification form is next.
        </p>
        <Link to="/signin" className="inline-block">
          <PrimaryButton>I confirmed — sign in</PrimaryButton>
        </Link>
      </div>
    );
  }

  // Step 1 — no account yet: create one first.
  return (
    <div className="space-y-5">
      <h1 className="text-2xl font-bold">Join & verify</h1>
      <p className="text-neutral-500">
        Create your account, then verify who you are. Your university
        (students) or country (everyone else) and currency lock after
        verification.
      </p>

      <form onSubmit={createAccount} className="space-y-3">
        <label className="block text-sm font-semibold">
          Email address — for your welcome email and receipts
          <input value={email} onChange={(e) => setEmail(e.target.value)} type="email" placeholder="you@example.com" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">
          Password
          <input value={password} onChange={(e) => setPassword(e.target.value)} type="password" placeholder="At least 6 characters" className={`${inputCls} mt-1`} />
        </label>
        <label className="block text-sm font-semibold">
          Confirm password
          <input value={confirm} onChange={(e) => setConfirm(e.target.value)} type="password" placeholder="Repeat your password" className={`${inputCls} mt-1`} />
        </label>
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" checked={adult} onChange={(e) => setAdult(e.target.checked)}
            className="mt-0.5 h-5 w-5 shrink-0 accent-[#0B3C6D]" />
          <span>I am 16 or older and I agree to the{" "}
            <Link to="/terms" className="font-semibold text-brown underline">Terms of Use</Link>{" "}
            and <Link to="/privacy" className="font-semibold text-brown underline">Privacy Policy</Link>.
            Under-16s cannot join.</span>
        </label>
        <Turnstile onToken={setCaptchaToken} resetKey={captchaReset} />
        {error ? (
          <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">
            {error}
          </p>
        ) : null}
        <PrimaryButton
          type="submit"
          className="w-full"
          disabled={busy || !adult || !email || !password || !confirm || (TURNSTILE_SITE_KEY && !captchaToken)}
        >
          {busy ? "Creating account…" : "Create account"}
        </PrimaryButton>
      </form>

      <GhostButton className="w-full" onClick={google}>
        Continue with Google
      </GhostButton>

      <p className="text-center text-sm text-neutral-500">
        Already have an account?{" "}
        <Link to="/signin" className="font-semibold text-brown underline">
          Sign in
        </Link>
      </p>
      <p className="text-center text-xs text-neutral-400">
        By joining you agree to meet in safe places and never pay outside the
        app for shipped items.
      </p>
    </div>
  );
}

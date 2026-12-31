import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { getSettings, getVerification, saveSettings } from "../lib/store";
import { LegalLinks } from "../components/ui";
import { useAuth } from "../lib/auth";
import { fetchBlockedIds } from "../lib/chat";
import { universityState } from "../lib/data";
import { withTimeout } from "../lib/email";
import {
  KIND_LABELS,
  NOTIFICATION_KINDS,
  getNotificationPrefsChecked,
  setNotificationPrefs,
} from "../lib/notifications";


// Server pref kind -> device settings key, for the three kinds the
// device settings ever knew (checkpoints / disputes / ratings).
// The device copy is a display fallback only; the server-side pref
// is the real gate (Milestone 19).
const DEVICE_PREF_KEYS = {
  checkpoint: "checkpoints",
  dispute: "disputes",
  rating: "ratings",
};

// Settings renovation (Richard, 2026-12-13, Fix 11+12): brown
// profile card on top, clean icon-circle rows below; each row
// expands in place to the same controls as before — no logic loss.
const ICONS = {
  theme: "M12 17a5 5 0 1 0 0-10 5 5 0 0 0 0 10ZM12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4",
  bell: "M18 9a6 6 0 1 0-12 0c0 6-2.5 7-2.5 7h17S18 15 18 9ZM10 20a2.2 2.2 0 0 0 4 0",
  signal: "M4 20v-6M9 20v-10M14 20V7M19 20V4",
  lock: "M6 11V8a6 6 0 0 1 12 0v3M5 11h14v10H5zM12 15v3",
  help: "M21 12a8 8 0 0 1-8 8H4l2.3-2.9A8 8 0 1 1 21 12Z",
  info: "M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18ZM12 11v6M12 7.5h.01",
};
function Row({ icon, title, desc, open, onToggle, last, children }) {
  return (
    <div className={last ? "" : "border-b border-neutral-200 dark:border-neutral-800"}>
      <button
        type="button"
        onClick={onToggle}
        aria-expanded={open}
        className="flex min-h-14 w-full items-center gap-4 px-1 py-4 text-left"
      >
        <span className="flex h-[46px] w-[46px] shrink-0 items-center justify-center rounded-full bg-brown-soft text-brown dark:bg-[#13263F] dark:text-[#FFB59F]">
          <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor"
            strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
            <path d={ICONS[icon]} />
          </svg>
        </span>
        <span className="min-w-0 flex-1">
          <span className="block text-[15px] font-bold">{title}</span>
          <span className="block truncate text-[13px] text-neutral-500">{desc}</span>
        </span>
        <span aria-hidden="true"
          className={`text-lg text-neutral-400 transition-transform ${open ? "rotate-90" : ""}`}>›</span>
      </button>
      {open ? <div className="space-y-3 pb-5 pl-[62px] pr-1">{children}</div> : null}
    </div>
  );
}

export default function Settings({ applyAppearance, verification: serverVerification }) {
  const { user, signOut } = useAuth();
  const [settings, setSettings] = useState(getSettings());
  const [copied, setCopied] = useState(false);
  const [copyFailed, setCopyFailed] = useState(false);
  const [blockedCount, setBlockedCount] = useState(null);
  const [open, setOpen] = useState("");
  const [signingOut, setSigningOut] = useState(false);
  const signOutRef = useRef(false);
  const [signOutError, setSignOutError] = useState("");
  // Server-side notification prefs (Milestone 19): one toggle per
  // notification kind, stored on the account and enforced inside
  // insert_notification(). Null until loaded — the device toggles
  // are the display fallback until then.
  const [serverPrefs, setServerPrefs] = useState(null);
  const [prefsNote, setPrefsNote] = useState("");

  // The old line here always said "Blocked users: none", even after
  // the student blocked someone in a chat. Read the real list.
  useEffect(() => {
    if (!user) return;
    let alive = true;
    fetchBlockedIds(user.id)
      .then((ids) => {
        if (alive) setBlockedCount((ids || []).length);
      })
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, [user]);

  // Load the server-side notification prefs. When they arrive,
  // keep the device copy in sync for the three kinds it knows, so
  // the Notifications page hint still reads correctly. When the
  // Milestone 19 SQL has not been run yet the call returns null
  // and the device toggles simply stay as they are.
  // Night deep check 2026-12-01 (MINOR-1): the plain
  // getNotificationPrefs() returned null both on a failed read and
  // when no row exists yet, so the .catch below never ran and the
  // load-failure note was dead code. The checked variant tells the
  // two apart: a real failure sets the note, first-run no-row
  // still shows device defaults silently.
  useEffect(() => {
    if (!user) return;
    let alive = true;
    getNotificationPrefsChecked()
      .then(({ prefs, failed }) => {
        if (!alive) return;
        if (failed) {
          setPrefsNote(
            "Could not load your notification settings from the server — the toggles below show this device's values for now."
          );
          return;
        }
        if (!prefs) return;
        setServerPrefs(prefs);
        const current = getSettings();
        const next = {
          ...current,
          notifications: {
            ...current.notifications,
            checkpoints: prefs.checkpoint !== false,
            disputes: prefs.dispute !== false,
            ratings: prefs.rating !== false,
          },
        };
        saveSettings(next);
        setSettings(next);
      })
      .catch(() => {
        // Morning deep check 2026-12-01 (m30): a load failure was
        // silent, so the toggles showed device values with no hint
        // that the server copy never arrived. Say so, as
        // toggleServerPref already does on save failure.
        if (alive) {
          setPrefsNote(
            "Could not load your notification settings from the server — the toggles below show this device's values for now."
          );
        }
      });
    return () => {
      alive = false;
    };
  }, [user]);

  async function copySupportEmail() {
    setCopyFailed(false);
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText("pulsemarketsupport@gmail.com");
        setCopied(true);
      } else {
        setCopyFailed(true);
      }
    } catch {
      setCopyFailed(true);
    }
  }

  function update(patch) {
    const next = { ...settings, ...patch };
    setSettings(next);
    saveSettings(next);
    applyAppearance(next);
  }

  function toggleNotif(key) {
    update({ notifications: { ...settings.notifications, [key]: !settings.notifications[key] } });
  }

  // The value a server-pref checkbox shows: the server value when
  // loaded, otherwise the device value for the three kinds it
  // knows, otherwise on.
  function serverPrefValue(kind) {
    if (serverPrefs && typeof serverPrefs[kind] === "boolean") return serverPrefs[kind];
    const deviceKey = DEVICE_PREF_KEYS[kind];
    if (deviceKey) return settings.notifications?.[deviceKey] !== false;
    return true;
  }

  // Keep the device copy in step for the three kinds it knows.
  function syncDevicePref(kind, value) {
    const deviceKey = DEVICE_PREF_KEYS[kind];
    if (!deviceKey) return;
    update({ notifications: { ...settings.notifications, [deviceKey]: value } });
  }

  // Flip one server-side toggle. The checkbox updates at once and
  // the device copy follows; the server save runs behind it. If
  // the save fails (Milestone 19 SQL not run yet, or offline), the
  // toggle rolls back and a note says so — the device value stays
  // as the fallback, and the server remains the real gate once it
  // is live. Milestone 20 (D-2): 'dispute' and 'system' can never
  // be turned off — the team must always reach a student about a
  // frozen order or a system notice — so this refuses them here
  // as well as disabling their checkboxes below.
  // Morning deep check 2026-12-10: two fast toggles fired
  // overlapping saves, each capturing its own prevPrefs — if the
  // earlier save failed after the later one succeeded, its rollback
  // restored the older serverPrefs and wiped the later toggle from
  // the screen while the server kept the new value. One save at a
  // time; the checkbox is disabled while it runs.
  const prefsBusyRef = useRef(false);
  const [prefsBusy, setPrefsBusy] = useState(false);

  async function toggleServerPref(kind) {
    if (kind === "dispute" || kind === "system") return;
    if (prefsBusyRef.current) return;
    prefsBusyRef.current = true;
    setPrefsBusy(true);
    const current = serverPrefValue(kind);
    const next = !current;
    const prevPrefs = serverPrefs;
    setServerPrefs({ ...(serverPrefs || {}), [kind]: next });
    syncDevicePref(kind, next);
    setPrefsNote("");
    try {
      const saved = await withTimeout(setNotificationPrefs({ [kind]: next }));
      if (!saved) {
        setServerPrefs(prevPrefs);
        syncDevicePref(kind, current);
        setPrefsNote(
          "That setting could not be saved on the server yet — it is saved on this device for now. It will sync once the next PulseMarket update is live."
        );
      } else {
        setServerPrefs(saved);
      }
    } catch {
      setServerPrefs(prevPrefs);
      syncDevicePref(kind, current);
      setPrefsNote("That setting could not be saved — check your connection and try again.");
    } finally {
      prefsBusyRef.current = false;
      setPrefsBusy(false);
    }
  }

  async function handleSignOut() {
    if (signOutRef.current) return;
    signOutRef.current = true;
    setSigningOut(true);
    setSignOutError("");
    try {
      await signOut();
    } catch {
      setSignOutError("Could not sign out — check your connection and try again.");
    } finally {
      signOutRef.current = false;
      setSigningOut(false);
    }
  }

  const toggle = (id) => () => setOpen(open === id ? "" : id);
  const stored = getVerification();
  // 2026-12-20: device copy is minimal (no university/country) —
  // prefer the server row App passes, else the place line is blank.
  const verification = (serverVerification && user && (serverVerification.userId === user.id || serverVerification.user_id === user.id) ? serverVerification : null)
    || (stored && user && stored.userId === user.id ? stored : null);
  const approved = verification?.status === "approved";
  const name = user?.email?.split("@")[0] || "Guest";
  const place =
    (verification?.university && universityState(verification.university)) ||
    verification?.country ||
    "";
  const statusLine = [
    approved
      ? `Verified ✓${verification?.accountType === "ordinary" ? "" : " student"}`
      : verification
        ? `Verification ${verification.status}`
        : "Not verified yet",
    place,
  ].filter(Boolean).join(" · ");

  return (
    <div className="space-y-6 pb-24">
      <h1 className="text-2xl font-bold">Settings</h1>

      <Link
        to="/profile"
        className="flex items-center gap-4 rounded-[22px] bg-gradient-to-br from-brown to-brown-dark p-5 text-white shadow-[0_4px_16px_rgb(11_60_109/0.3)]"
      >
        <span className="flex h-[58px] w-[58px] shrink-0 items-center justify-center rounded-full bg-white text-[22px] font-extrabold text-brown">
          {(name[0] || "P").toUpperCase()}
        </span>
        <span className="min-w-0 flex-1">
          <span className="block truncate text-lg font-bold">{name}</span>
          <span className="mt-0.5 block truncate text-sm text-[#FFD2C4]">{statusLine}</span>
        </span>
        <span aria-hidden="true" className="text-[22px]">›</span>
      </Link>

      <div>
        <Row icon="theme" title="Theme" desc="Light · Dark · System"
          open={open === "theme"} onToggle={toggle("theme")}>
          <div className="flex gap-2" role="group" aria-label="Theme">
            {[["light", "☀ Light"], ["dark", "☾ Dark"], ["system", "◐ System"]].map(([id, label]) => (
              <button
                key={id}
                onClick={() => update({ theme: id })}
                aria-pressed={settings.theme === id}
                className={`min-h-11 flex-1 rounded-xl border px-3 py-2.5 text-sm font-semibold ${settings.theme === id ? "border-brown bg-brown text-white" : "border-neutral-300 bg-white dark:border-neutral-700 dark:bg-[#0F172A]"}`}
              >
                {label}
              </button>
            ))}
          </div>
          <p className="text-sm text-neutral-500">Light is white, Dark is black, System follows your phone.</p>
        </Row>

        <Row icon="signal" title="Low-Data Mode" desc="Weak network · photos on tap"
          open={open === "lowdata"} onToggle={toggle("lowdata")}>
          <label className="flex items-center justify-between text-sm">
            <span>Save data: listing photos load only when tapped, heavy effects off.</span>
            <input type="checkbox" checked={settings.lowData === true}
              onChange={() => update({ lowData: settings.lowData !== true })}
              className="h-5 w-5 accent-[#0B3C6D]" />
          </label>
        </Row>

        <Row icon="bell" title="Notifications" desc="Messages · Orders · Offers"
          open={open === "notifications"} onToggle={toggle("notifications")}>
          <p className="text-sm text-neutral-500">
            Choose which notifications you get. These are saved to your account, so they follow you to any phone.
          </p>
          {NOTIFICATION_KINDS.map((kind) => (
            <label key={kind} className="flex items-center justify-between text-sm">
              <span>
                {KIND_LABELS[kind]}
                {/* Milestone 20 (D-2): dispute and system notices
                    always come through — the server sends them
                    regardless of prefs — so these toggles are off
                    limits, not a choice. */}
                {(kind === "dispute" || kind === "system") && (
                  <span className="text-neutral-400"> — always on</span>
                )}
              </span>
              <input
                type="checkbox"
                checked={kind === "dispute" || kind === "system" ? true : serverPrefValue(kind)}
                onChange={() => toggleServerPref(kind)}
                disabled={kind === "dispute" || kind === "system" || prefsBusy}
                className="h-5 w-5 accent-[#0B3C6D] disabled:opacity-40"
              />
            </label>
          ))}
          <p className="text-sm text-neutral-500">
            Return / dispute and PulseMarket notices always come through, even if you turn the
            others off — the team needs to reach you about a frozen order.
          </p>
          <p className="text-sm text-neutral-500">
            Email: turning <b>Boost</b> off also stops optional listing-expiry
            reminder emails. Receipt, order and dispute emails are account
            emails and still come while your account is open. You can also
            reply “unsubscribe” to any optional email.
          </p>
          <label className="flex items-center justify-between text-sm">
            <span>
              Price drops on saved items
              <span className="text-neutral-400"> — coming soon</span>
            </span>
            <input
              type="checkbox"
              // Morning deep check 2026-12-04: this used to render ON
              // (`!== false`) for a feature that does not exist yet —
              // "coming soon" must not look switched on.
              checked={settings.notifications?.priceDrops === true}
              onChange={() => toggleNotif("priceDrops")}
              disabled
              className="h-5 w-5 accent-[#0B3C6D] disabled:opacity-40"
            />
          </label>
          {prefsNote ? <p className="text-sm text-neutral-500">{prefsNote}</p> : null}
        </Row>

        <Row icon="lock" title="Privacy & data" desc="Blocked users · Clear my data"
          open={open === "privacy"} onToggle={toggle("privacy")}>
          {/* Milestone 29: the "Only verified people can message me"
              toggle is gone — it was dead. The chat gate already
              requires BOTH sides approved + unflagged for any chat
              activity (verificationGateRefusal), so the toggle
              promised nothing extra and its value was never read.
              The verifications.chat_verified_only column stays in the
              database (locked on resubmit by SQL) — UI removal only. */}
          <LegalLinks className="justify-start" />
          <p className="text-sm text-neutral-500">
            Blocked users:{" "}
            {blockedCount === null
              ? "—"
              : blockedCount === 0
                ? "none. Blocking stops messages from that student."
                : `${blockedCount} — unblock them from the chat with that student.`}
          </p>
          <button
            onClick={async () => {
              if (window.confirm("Clear all PulseMarket data on this device (drafts, settings, verification)?")) {
                Object.keys(localStorage).filter((k) => k.startsWith("pm-")).forEach((k) => localStorage.removeItem(k));
                try { Object.keys(sessionStorage).filter((k) => k.startsWith("pm-")).forEach((k) => sessionStorage.removeItem(k)); } catch { /* ignore */ }
                // Night deep check 2026-12-06: the grace picker's
                // "don't show again" flag lives under
                // `gracePickerClosed:<userId>`, not under `pm-`, so
                // "Clear my data" left it behind — a cleared device
                // still never showed the picker again. Remove those
                // keys too.
                Object.keys(localStorage).filter((k) => k.startsWith("gracePickerClosed:")).forEach((k) => localStorage.removeItem(k));
                // Night 2026-12-31: PulseHub keeps its own keys
                // (shop name/Seller ID/story) — clear those too, or
                // the next person on a shared phone sees the shop.
                Object.keys(localStorage).filter((k) => k.startsWith("pulsehub_")).forEach((k) => localStorage.removeItem(k));
                // Morning deep check 2026-12-04: the "Your data was
                // cleared" line used to be set here and never painted —
                // signOut + reload happen immediately after. The reload
                // itself is the confirmation; no message is rendered.
                // Milestone 20 (APP-16): clearing must actually sign
                // the student out and reload — the old code only wiped
                // the device copy, so the session stayed live and the
                // app kept reading the server copy as if nothing had
                // been cleared.
                try {
                  await signOut();
                } catch { /* offline: local wipe below still signs this phone out */ }
                Object.keys(localStorage)
                  .filter((k) => k.startsWith("sb-"))
                  .forEach((k) => localStorage.removeItem(k));
                window.location.reload();
              }
            }}
            className="rounded-full border border-red-300 px-4 py-2 text-sm font-semibold text-red-600 dark:border-red-900 dark:text-red-400"
          >
            Clear my data
          </button>
        </Row>

        <Row icon="help" title="Support" desc="Help · Contact team"
          open={open === "support"} onToggle={toggle("support")}>
          <p className="text-sm text-neutral-500">
            Questions, disputes and complaints go to our support email. We reply from there — never from a personal address.
          </p>
          <button
            onClick={copySupportEmail}
            className="rounded-full border border-neutral-300 px-4 py-2 text-sm font-semibold dark:border-neutral-700"
          >
            {copied ? "Email copied" : "Copy pulsemarketsupport@gmail.com"}
          </button>
          {copyFailed ? (
            <p className="text-sm text-neutral-500">
              Copy did not work — the email is pulsemarketsupport@gmail.com.
            </p>
          ) : null}
        </Row>

        <Row icon="info" title="About" desc="PulseMarket · Version 0.1"
          open={open === "about"} onToggle={toggle("about")} last>
          <div className="space-y-2 text-sm text-neutral-500">
            <p>
              PulseMarket is a marketplace for verified people to buy and sell
              safely, in their own country and around the world. Listing is free.
              For money held in the app the buyer pays a 6% service fee and the
              seller keeps the full price; cash face-to-face has no fee. Money
              is held until the buyer confirms the item is correct with photo and
              video.
            </p>
            <p>
              Terms: be honest about condition, meet in safe public places, never
              pay outside the app for shipped items. If an item is wrong, the
              seller pays the return. Disputes are reviewed by the PulseMarket team.
            </p>
            <p>Version 0.1 — foundation build. Support: pulsemarketsupport@gmail.com</p>
            <LegalLinks className="justify-start" />
          </div>
        </Row>
      </div>

      {user ? (
        <div>
          <button
            type="button"
            onClick={handleSignOut}
            disabled={signingOut}
            className="min-h-14 w-full rounded-full border border-neutral-200 bg-neutral-50 text-[15px] font-bold text-red-600 disabled:opacity-50 dark:border-neutral-800 dark:bg-[#13263F] dark:text-red-400"
          >
            {signingOut ? "Signing out…" : "Sign out"}
          </button>
          {signOutError ? (
            <p className="mt-2 rounded-xl bg-red-50 px-3 py-2 text-sm text-red-700 dark:bg-red-950 dark:text-red-300">
              {signOutError}
            </p>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

import { useEffect, useRef, useState } from "react";
import { getSettings, saveSettings } from "../lib/store";
import { inputCls } from "../components/ui";
import { useAuth } from "../lib/auth";
import { fetchBlockedIds } from "../lib/chat";
import {
  KIND_LABELS,
  NOTIFICATION_KINDS,
  getNotificationPrefsChecked,
  setNotificationPrefs,
} from "../lib/notifications";

const BACKGROUNDS = [
  { id: "system", label: "System" },
  { id: "white", label: "White" },
  { id: "black", label: "Black" },
  { id: "brown", label: "Brown" },
];

// Server pref kind -> device settings key, for the three kinds the
// device settings ever knew (checkpoints / disputes / ratings).
// The device copy is a display fallback only; the server-side pref
// is the real gate (Milestone 19).
const DEVICE_PREF_KEYS = {
  checkpoint: "checkpoints",
  dispute: "disputes",
  rating: "ratings",
};

export default function Settings({ applyAppearance }) {
  const { user, signOut } = useAuth();
  const [settings, setSettings] = useState(getSettings());
  const [copied, setCopied] = useState(false);
  const [copyFailed, setCopyFailed] = useState(false);
  const [blockedCount, setBlockedCount] = useState(null);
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
      const saved = await setNotificationPrefs({ [kind]: next });
      if (!saved) {
        setServerPrefs(prevPrefs);
        syncDevicePref(kind, current);
        setPrefsNote(
          "That setting could not be saved on the server yet — it is saved on this device for now. It will sync once the next PulseMarket update is live."
        );
      } else {
        setServerPrefs(saved);
      }
    } finally {
      prefsBusyRef.current = false;
      setPrefsBusy(false);
    }
  }

  return (
    <div className="space-y-6">
      <h1 className="text-2xl font-bold">Settings</h1>

      <section className="space-y-3">
        <h2 className="font-bold">Appearance</h2>
        <label className="block text-sm font-semibold">Theme
          <select value={settings.theme} onChange={(e) => update({ theme: e.target.value })} className={`${inputCls} mt-1`}>
            <option value="system">System</option>
            <option value="light">Light</option>
            <option value="dark">Dark</option>
          </select>
        </label>
        <p className="text-sm font-semibold">Background</p>
        <div className="flex gap-2">
          {BACKGROUNDS.map((b) => (
            <button
              key={b.id}
              onClick={() => update({ background: b.id })}
              className={`flex-1 rounded-xl border px-3 py-2.5 text-sm font-semibold ${settings.background === b.id ? "border-brown bg-brown-soft" : "border-neutral-300 dark:border-neutral-700"}`}
            >
              {b.label}
            </button>
          ))}
        </div>
      </section>

      <section className="space-y-3">
        <h2 className="font-bold">Notifications</h2>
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
              className="h-5 w-5 accent-[#7d5027] disabled:opacity-40"
            />
          </label>
        ))}
        <p className="text-sm text-neutral-500">
          Return / dispute and PulseMarket notices always come through, even if you turn the
          others off — the team needs to reach you about a frozen order.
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
            className="h-5 w-5 accent-[#7d5027] disabled:opacity-40"
          />
        </label>
        {prefsNote ? <p className="text-sm text-neutral-500">{prefsNote}</p> : null}
      </section>

      <section className="space-y-3">
        <h2 className="font-bold">Privacy & safety</h2>
        {/* Milestone 29: the "Only verified people can message me"
            toggle is gone — it was dead. The chat gate already
            requires BOTH sides approved + unflagged for any chat
            activity (verificationGateRefusal), so the toggle
            promised nothing extra and its value was never read.
            The verifications.chat_verified_only column stays in the
            database (locked on resubmit by SQL) — UI removal only. */}
        <p className="text-sm text-neutral-500">
          Blocked users:{" "}
          {blockedCount === null
            ? "—"
            : blockedCount === 0
              ? "none. Blocking stops messages from that student."
              : `${blockedCount} — unblock them from the chat with that student.`}
        </p>
      </section>

      <section className="space-y-3">
        <h2 className="font-bold">Support</h2>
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
      </section>

      <section className="space-y-3">
        <h2 className="font-bold">Data</h2>
        <button
          onClick={async () => {
            if (window.confirm("Clear all PulseMarket data on this device (drafts, settings, verification)?")) {
              Object.keys(localStorage).filter((k) => k.startsWith("pm-")).forEach((k) => localStorage.removeItem(k));
              // Night deep check 2026-12-06: the grace picker's
              // "don't show again" flag lives under
              // `gracePickerClosed:<userId>`, not under `pm-`, so
              // "Clear my data" left it behind — a cleared device
              // still never showed the picker again. Remove those
              // keys too.
              Object.keys(localStorage).filter((k) => k.startsWith("gracePickerClosed:")).forEach((k) => localStorage.removeItem(k));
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
              } finally {
                window.location.reload();
              }
            }
          }}
          className="rounded-full border border-red-300 px-4 py-2 text-sm font-semibold text-red-600"
        >
          Clear my data
        </button>
      </section>

      <section className="space-y-2 text-sm text-neutral-500">
        <h2 className="font-bold text-neutral-900 dark:text-white">About PulseMarket</h2>
        <p>
          PulseMarket is a marketplace for verified people to buy and sell
          safely, in their own country and around the world. Listing is free.
          The buyer pays a small fee, the seller keeps the full price. Money
          is held until the buyer confirms the item is correct with photo and
          video. No scam.
        </p>
        <p>
          Terms: be honest about condition, meet in safe public places, never
          pay outside the app for shipped items. If an item is wrong, the
          seller pays the return. Disputes are reviewed by the PulseMarket team.
        </p>
        <p>Version 0.1 — foundation build. Support: pulsemarketsupport@gmail.com</p>
      </section>
    </div>
  );
}

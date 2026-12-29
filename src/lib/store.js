export function load(key, fallback) {
  try {
    const raw = localStorage.getItem(key);
    return raw ? JSON.parse(raw) : fallback;
  } catch {
    return fallback;
  }
}

export function save(key, value) {
  try {
    localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // storage full or unavailable — keep in-memory only
  }
}

// Legacy device drafts — Milestone 4 moved publishing to the server
// (Supabase `listings` table). These helpers are no longer used by any page
// and are kept only so old installs do not break on upgrade.
export function getDrafts() {
  return load("pm-drafts", []);
}
export function saveDrafts(drafts) {
  save("pm-drafts", drafts);
}
export function addDraft(draft) {
  const drafts = getDrafts();
  drafts.unshift({ ...draft, id: `DRAFT-${Date.now().toString(36)}`, createdAt: new Date().toISOString() });
  saveDrafts(drafts);
  return drafts[0];
}
export function deleteDraft(id) {
  saveDrafts(getDrafts().filter((d) => d.id !== id));
}

// App settings: appearance + notification toggles.
export function getSettings() {
  const defaults = {
    theme: "system", // system | light | dark
    background: "system", // system | white | black | brown
    notifications: { priceDrops: false, checkpoints: true, disputes: true, ratings: true },
    verifiedOnlyChat: false,
    lowData: false,
  };
  const raw = load("pm-settings", {});
  const saved = raw && typeof raw === "object" && !Array.isArray(raw) ? raw : {};
  const notif = saved.notifications && typeof saved.notifications === "object" ? saved.notifications : {};
  return { ...defaults, ...saved, notifications: { ...defaults.notifications, ...notif } };
}
export function saveSettings(s) {
  save("pm-settings", s);
}

// Verification device copy (M70): MINIMAL only — userId, status,
// accountType. Names, student ID, invite code and photo paths are
// PII and no longer persist in localStorage (shared phone / XSS);
// the server row refills the full record on sign-in. Legacy full
// copies are stripped on first read.
const minimalVerification = (v) =>
  v ? { userId: v.userId || null, status: v.status || null, accountType: v.accountType || null } : null;
export function getVerification() {
  const v = load("pm-verification", null);
  if (!v) return null;
  const m = minimalVerification(v);
  if (Object.keys(v).length > 3) save("pm-verification", m);
  return m;
}
export function saveVerification(v) {
  save("pm-verification", minimalVerification(v));
}

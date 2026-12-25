import { useRef, useState } from "react";
import { createPortal } from "react-dom";
import { shareListing, shareStatusCard, whatsappShareUrl, listingUrl } from "../lib/ideas";

// One Share button (Richard, 2026-12-13): opens the phone's native
// share sheet so the user sees the list of apps. Status card file
// rides along when supported. No native sheet -> small fallback
// menu: WhatsApp / Status card / Copy link.
export default function ShareButton({ listing, tier = null, variant = "full", label = "Share" }) {
  const [busy, setBusy] = useState(false);
  const [menu, setMenu] = useState(null); // {x,y} for icon variant
  const [note, setNote] = useState("");
  const busyRef = useRef(false);
  const btnRef = useRef(null);

  async function run(fn) {
    if (busyRef.current) return;
    busyRef.current = true; setBusy(true); setNote("");
    try { await fn(); }
    catch (e) { if (e?.name !== "AbortError") setNote("Try again."); }
    finally { busyRef.current = false; setBusy(false); }
  }
  const openShare = () => run(async () => {
    const mode = await shareListing(listing, tier);
    if (mode === "menu") {
      if (variant === "icon") {
        const r = btnRef.current?.getBoundingClientRect();
        setMenu(r ? { x: Math.max(8, Math.min(r.right - 176, innerWidth - 184)), y: Math.max(8, Math.min(r.bottom + 8, innerHeight - 260)) } : { x: 16, y: 80 });
      } else setMenu({});
    }
  });
  const statusCard = () => run(async () => {
    setMenu(null);
    const mode = await shareStatusCard(listing, tier);
    setNote(mode === "shared" ? "Status card ready." : "Card saved. Link copied.");
  });
  const copyLink = () => run(async () => {
    setMenu(null);
    try { await navigator.clipboard.writeText(listingUrl(listing)); setNote("Link copied."); }
    catch { setNote(listingUrl(listing)); }
  });

  const items = (
    <div className="w-44 overflow-hidden rounded-2xl border border-neutral-200 bg-white shadow-xl dark:border-neutral-700 dark:bg-neutral-900">
      <a href={whatsappShareUrl(listing)} target="_blank" rel="noreferrer" onClick={() => setMenu(null)}
        className="block px-4 py-3 text-sm font-semibold">WhatsApp</a>
      <button type="button" onClick={statusCard} disabled={busy}
        className="block w-full px-4 py-3 text-left text-sm font-semibold disabled:opacity-60">Status card</button>
      <button type="button" onClick={copyLink} disabled={busy}
        className="block w-full px-4 py-3 text-left text-sm font-semibold disabled:opacity-60">Copy link</button>
    </div>
  );

  if (variant === "icon") return (
    <>
      <button ref={btnRef} type="button" onClick={openShare} disabled={busy} aria-label="Share"
        className="pressable absolute top-[56px] right-2.5 z-[2] flex h-[38px] w-[38px] items-center justify-center rounded-full bg-black/55 text-white disabled:opacity-60">
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="#fff" strokeWidth="2" strokeLinecap="round"><circle cx="6" cy="12" r="2.5"/><circle cx="18" cy="5" r="2.5"/><circle cx="18" cy="19" r="2.5"/><path d="m8.2 10.8 7.6-4.6M8.2 13.2l7.6 4.6"/></svg>
      </button>
      {menu ? createPortal(
        <div className="fixed inset-0 z-50" onClick={() => setMenu(null)}>
          <div className="absolute" style={{ left: menu.x, top: menu.y }} onClick={(e) => e.stopPropagation()}>{items}</div>
        </div>, document.body) : null}
      {note ? <span className="absolute top-[96px] right-2.5 z-[2] max-w-[180px] rounded-lg bg-black/70 px-2 py-1 text-[11px] font-semibold break-all text-white">{note}</span> : null}
    </>
  );

  return (
    <div>
      <button type="button" onClick={openShare} disabled={busy}
        className="pressable flex min-h-11 w-full items-center justify-center gap-2 rounded-full bg-brown px-4 py-2.5 text-sm font-bold text-white disabled:opacity-60">
        <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="#fff" strokeWidth="2" strokeLinecap="round"><circle cx="6" cy="12" r="2.5"/><circle cx="18" cy="5" r="2.5"/><circle cx="18" cy="19" r="2.5"/><path d="m8.2 10.8 7.6-4.6M8.2 13.2l7.6 4.6"/></svg>
        {busy ? "Please wait…" : label}
      </button>
      {menu ? <div className="mt-2 flex justify-center">{items}</div> : null}
      {note ? <p className="mt-2 text-center text-xs text-neutral-500">{note}</p> : null}
    </div>
  );
}

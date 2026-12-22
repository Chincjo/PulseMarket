import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";

// Scroll reveal (web animations, Dec 2026): wraps a section, fades
// it in once when it enters view. Reduced-motion users see it
// at once — no waiting on an animation they asked off.
export function Reveal({ children, className = "" }) {
  const ref = useRef(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      el.classList.add("reveal-in");
      return;
    }
    const io = new IntersectionObserver(
      ([e]) => {
        if (e.isIntersecting) {
          el.classList.add("reveal-in");
          io.disconnect();
        }
      },
      { threshold: 0.12 }
    );
    io.observe(el);
    return () => io.disconnect();
  }, []);
  return (
    <div ref={ref} className={`reveal ${className}`}>
      {children}
    </div>
  );
}

// Tap-to-copy support email (Dec 2026): the footer shows the support
// email as plain text, so tapping it copies it and says "Copied".
// No clipboard (old browser) → opens a mail to support instead.
export function CopySupportEmail() {
  const [copied, setCopied] = useState(false);
  async function copy() {
    try {
      if (!navigator.clipboard?.writeText) throw new Error("no clipboard");
      await navigator.clipboard.writeText("pulsemarketsupport@gmail.com");
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    } catch {
      window.location.href = "mailto:pulsemarketsupport@gmail.com";
    }
  }
  return (
    <button type="button" onClick={copy} className="pressable underline">
      {copied ? "Support email copied" : "Support: pulsemarketsupport@gmail.com"}
    </button>
  );
}

// Legal footer links (2026-12-16) — reachable signed in or out.
export function LegalLinks({ className = "" }) {
  return (
    <nav aria-label="Legal" className={`flex flex-wrap items-center justify-center gap-x-4 gap-y-1 text-xs text-neutral-500 ${className}`}>
      <Link to="/privacy" className="underline">Privacy Policy</Link>
      <Link to="/terms" className="underline">Terms of Use</Link>
      <Link to="/copyright" className="underline">Copyright &amp; Takedown</Link>
      <span>PulseMarket is for people 16+</span>
    </nav>
  );
}

export function Logo({ size = 36 }) {
  return (
    <svg width={size} height={size} viewBox="0 0 64 64" aria-label="PulseMarket logo">
      <rect width="64" height="64" rx="14" fill="#0B3C6D" />
      <path
        d="M10 34h10l5-12 8 22 6-14 3 4h12"
        fill="none"
        stroke="#ffffff"
        strokeWidth="4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <circle cx="52" cy="18" r="4" fill="#FF6B4A" />
    </svg>
  );
}

export function EmptyState({ title, body, action }) {
  return (
    <div className="rounded-2xl border border-neutral-200 bg-neutral-50 px-5 py-8 text-center dark:border-neutral-800 dark:bg-neutral-950">
      <p className="text-base font-semibold">{title}</p>
      <p className="mt-1 text-sm text-neutral-500">{body}</p>
      {action ? <div className="mt-4">{action}</div> : null}
    </div>
  );
}

// Anti-double-tap (Richard, 2026-12-13): busy locks the button and
// shows spinner + "Please wait…"; ripple gives instant tap feedback.
function ripple(e) {
  const b = e.currentTarget, r = b.getBoundingClientRect(), d = Math.max(r.width, r.height);
  const s = document.createElement("span");
  s.className = "fx-rip";
  s.style.cssText = `width:${d}px;height:${d}px;left:${e.clientX - r.left - d / 2}px;top:${e.clientY - r.top - d / 2}px`;
  b.appendChild(s);
  setTimeout(() => s.remove(), 600);
}
export function Spinner() { return <span className="fx-spinner" aria-hidden="true" />; }

export function PrimaryButton({ children, className = "", busy, busyLabel = "Please wait…", disabled, onPointerDown, ...props }) {
  return (
    <button
      type="button"
      disabled={disabled || busy}
      aria-busy={!!busy}
      onPointerDown={(e) => { if (!disabled && !busy) ripple(e); onPointerDown?.(e); }}
      className={`pressable fx-ripple inline-flex min-h-11 items-center justify-center gap-2 whitespace-nowrap rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white shadow-[0_2px_10px_rgb(11_60_109/0.25)] disabled:cursor-not-allowed disabled:opacity-50 ${className}`}
      {...props}
    >
      {busy ? <><Spinner />{busyLabel}</> : children}
    </button>
  );
}

export function GhostButton({ children, className = "", busy, busyLabel = "Please wait…", disabled, onPointerDown, ...props }) {
  return (
    <button
      type="button"
      disabled={disabled || busy}
      aria-busy={!!busy}
      onPointerDown={(e) => { if (!disabled && !busy) ripple(e); onPointerDown?.(e); }}
      className={`pressable fx-ripple inline-flex min-h-11 items-center justify-center gap-2 whitespace-nowrap rounded-full border border-neutral-300 px-4 py-2 text-sm font-semibold disabled:cursor-not-allowed disabled:opacity-50 dark:border-neutral-700 ${className}`}
      {...props}
    >
      {busy ? <><Spinner />{busyLabel}</> : children}
    </button>
  );
}

export const inputCls =
  "w-full min-h-11 rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-base focus:border-brown focus:shadow-[0_0_0_3px_rgb(255_107_74/0.18)] dark:border-neutral-700 dark:bg-[#0F172A] sm:text-sm";

// Sell | Swap tabs at the top of both pages (Richard, 2026-12-13).
export function SellSwapTabs({ active }) {
  const cls = (on) =>
    `flex min-h-11 flex-1 items-center justify-center rounded-full px-4 py-2 text-center text-sm font-bold ${on ? "bg-brown text-white shadow-[0_2px_10px_rgb(11_60_109/0.3)]" : "bg-neutral-100 text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300"}`;
  return (
    <div className="flex gap-2">
      <Link to="/sell" className={cls(active === "sell")}>Sell</Link>
      <Link to="/swap" className={cls(active === "swap")}>Swap</Link>
    </div>
  );
}

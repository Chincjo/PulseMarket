import { useEffect, useRef, useState } from "react";

import { TURNSTILE_SITE_KEY } from "../lib/turnstile";

let scriptPromise = null;
function loadTurnstile() {
  if (window.turnstile) return Promise.resolve(window.turnstile);
  if (!scriptPromise) {
    scriptPromise = new Promise((resolve, reject) => {
      const s = document.createElement("script");
      s.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
      s.async = true;
      const timer = setTimeout(() => { scriptPromise = null; s.remove(); reject(new Error("turnstile load timed out")); }, 15000);
      s.onload = () => { clearTimeout(timer); if (window.turnstile) resolve(window.turnstile); else { scriptPromise = null; reject(new Error("turnstile missing")); } };
      s.onerror = () => { clearTimeout(timer); scriptPromise = null; s.remove(); reject(new Error("turnstile load failed")); };
      document.head.appendChild(s);
    });
  }
  return scriptPromise;
}

export default function Turnstile({ onToken, resetKey = 0 }) {
  const boxRef = useRef(null);
  const [failed, setFailed] = useState(false);
  const [retry, setRetry] = useState(0);
  const tokenRef = useRef(onToken);
  useEffect(() => { tokenRef.current = onToken; }, [onToken]);

  useEffect(() => {
    if (!TURNSTILE_SITE_KEY || !boxRef.current) return;
    let widgetId;
    let alive = true;
    setFailed(false);
    loadTurnstile()
      .then((turnstile) => {
        if (!alive || !boxRef.current) return;
        if (!turnstile) { setFailed(true); return; }
        try {
        widgetId = turnstile.render(boxRef.current, {
          sitekey: TURNSTILE_SITE_KEY,
          theme: "auto",
          callback: (token) => tokenRef.current(token),
          "expired-callback": () => tokenRef.current(""),
          "error-callback": () => { tokenRef.current(""); if (alive) setFailed(true); },
        });
        } catch { tokenRef.current(""); if (alive) setFailed(true); }
      })
      .catch(() => { tokenRef.current(""); if (alive) setFailed(true); });
    return () => {
      alive = false;
      tokenRef.current(""); // 2026-12-29: never leave a stale token with the parent on unmount/reset
      if (widgetId !== undefined && widgetId !== null && window.turnstile) window.turnstile.remove(widgetId);
    };
  }, [resetKey, retry]);

  if (!TURNSTILE_SITE_KEY) return null;
  return (
    <div className="space-y-1">
      <div ref={boxRef} />
      {failed ? (
        <button type="button" onClick={() => setRetry((n) => n + 1)}
          className="min-h-11 text-xs font-semibold text-brown underline">
          Human check could not load — tap to retry
        </button>
      ) : <p className="text-xs text-neutral-400">Confirm you are human to continue.</p>}
    </div>
  );
}

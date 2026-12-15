import { useEffect, useRef } from "react";

import { TURNSTILE_SITE_KEY } from "../lib/turnstile";

let scriptPromise = null;
function loadTurnstile() {
  if (window.turnstile) return Promise.resolve(window.turnstile);
  if (!scriptPromise) {
    scriptPromise = new Promise((resolve, reject) => {
      const s = document.createElement("script");
      s.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
      s.async = true;
      s.onload = () => resolve(window.turnstile);
      s.onerror = reject;
      document.head.appendChild(s);
    });
  }
  return scriptPromise;
}

export default function Turnstile({ onToken, resetKey = 0 }) {
  const boxRef = useRef(null);
  const tokenRef = useRef(onToken);
  useEffect(() => { tokenRef.current = onToken; }, [onToken]);

  useEffect(() => {
    if (!TURNSTILE_SITE_KEY || !boxRef.current) return;
    let widgetId;
    let alive = true;
    loadTurnstile()
      .then((turnstile) => {
        if (!alive || !boxRef.current || !turnstile) return;
        widgetId = turnstile.render(boxRef.current, {
          sitekey: TURNSTILE_SITE_KEY,
          theme: "auto",
          callback: (token) => tokenRef.current(token),
          "expired-callback": () => tokenRef.current(""),
          "error-callback": () => tokenRef.current(""),
        });
      })
      .catch(() => tokenRef.current(""));
    return () => {
      alive = false;
      if (widgetId && window.turnstile) window.turnstile.remove(widgetId);
    };
  }, [resetKey]);

  if (!TURNSTILE_SITE_KEY) return null;
  return (
    <div className="space-y-1">
      <div ref={boxRef} />
      <p className="text-xs text-neutral-400">Confirm you are human to continue.</p>
    </div>
  );
}

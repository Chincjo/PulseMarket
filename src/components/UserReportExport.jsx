// Milestone 61 — /admin Export user report section. Owner gate is
// the /admin page itself plus pm_is_owner() in the RPCs.
import { useRef, useState } from "react";
import { exportUserReport, reportToText, searchUsersForReport } from "../lib/userReport";
import { GhostButton, PrimaryButton, inputCls } from "./ui";

export default function UserReportExport() {
  const [query, setQuery] = useState("");
  const [matches, setMatches] = useState(null);
  const [report, setReport] = useState(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState("");
  const [copied, setCopied] = useState(false);

  const busyRef = useRef(false); // 2026-12-30 Enter-key double-run guard
  async function run(label, fn) {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy(label); setError(""); setCopied(false);
    try { await fn(); } catch (e) { setError(e?.message || "Export failed."); }
    busyRef.current = false;
    setBusy("");
  }
  const search = () => run("search", async () => {
    setReport(null); setMatches(await searchUsersForReport(query.trim()));
  });
  const pick = (u) => run(u.id, async () => setReport(await exportUserReport(u.id)));

  function download(name, text, type) {
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([text], { type }));
    a.download = name; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 4000); // 2026-12-30 Safari cancel fix
  }
  function printReport() {
    const w = window.open("", "_blank");
    if (!w) { setError("Allow pop-ups to print / save as PDF."); return; }
    try { w.opener = null; } catch { /* print window must not reach back */ }
    const esc = reportToText(report).replace(/&/g, "&amp;").replace(/</g, "&lt;");
    w.document.write(`<title>PulseMarket user report</title><pre style="font:13px/1.5 system-ui;white-space:pre-wrap;padding:24px">${esc}</pre>`);
    w.document.close(); w.focus(); w.print();
  }

  const p = report?.profile || {};
  return (
    <section className="mt-6">
      <h2 className="font-semibold">Export user report</h2>
      <p className="mt-1 text-xs text-neutral-500">
        Full record for one user: profile, listings, orders, swap offers,
        disputes, chats, boosts and plans. Share only for a police/court
        case or this user's own dispute — never to random people asking.
      </p>
      <div className="mt-2 flex flex-wrap gap-2">
        <input className={inputCls} value={query} maxLength={120} placeholder="Search name, email, student ID or user ID"
          onChange={(e) => setQuery(e.target.value.slice(0, 120))}
          onKeyDown={(e) => e.key === "Enter" && search()} />
        <PrimaryButton type="button" disabled={busy !== ""} onClick={search}>
          {busy === "search" ? "Searching…" : "Search user"}
        </PrimaryButton>
      </div>
      {error ? <p className="mt-2 text-sm text-red-600">{error}</p> : null}
      {matches && !report ? (
        matches.length === 0
          ? <p className="mt-2 text-sm text-neutral-500">No user matched.</p>
          : <ul className="mt-2 space-y-2">{matches.map((u) => (
              <li key={u.id} className="rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950">
                <p className="text-sm font-bold">{u.full_name || u.email}</p>
                <p className="text-xs text-neutral-500">
                  {u.email} · {u.verification_status || "not verified"} · joined {new Date(u.joined_at).toLocaleDateString("en-NG")}
                </p>
                <GhostButton type="button" disabled={busy !== ""} onClick={() => pick(u)}>
                  {busy === u.id ? "Exporting…" : "Export report"}
                </GhostButton>
              </li>))}</ul>
      ) : null}
      {report ? (
        <div className="mt-3 rounded-xl border border-neutral-200 bg-white p-3 dark:border-neutral-800 dark:bg-neutral-950">
          <p className="text-sm font-bold">{p.verification?.full_name || p.email}</p>
          <p className="text-xs text-neutral-500">
            {p.email} · listings {report.listings?.length || 0} · orders {(report.orders_as_buyer?.length || 0) + (report.orders_as_seller?.length || 0)} ·
            disputes {report.disputes?.length || 0} · messages {report.messages?.length || 0}
          </p>
          <div className="mt-2 flex flex-wrap gap-2">
            <PrimaryButton type="button" onClick={printReport}>Print / Save PDF</PrimaryButton>
            <GhostButton type="button" onClick={() => download("pulsemarket-user-report.txt", reportToText(report), "text/plain")}>Download text</GhostButton>
            <GhostButton type="button" onClick={() => download("pulsemarket-user-report.json", JSON.stringify(report, null, 2), "application/json")}>Download JSON</GhostButton>
            <GhostButton type="button" onClick={async () => {
              try { await navigator.clipboard.writeText(reportToText(report)); setCopied(true); }
              catch { setCopied(false); }
            }}>{copied ? "Copied" : "Copy text"}</GhostButton>
          </div>
          <pre className="mt-3 max-h-96 overflow-auto whitespace-pre-wrap text-xs">{reportToText(report)}</pre>
        </div>
      ) : null}
    </section>
  );
}

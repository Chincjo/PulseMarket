import { useState } from "react";
import { aiLabel, suggestListing, photoChecklist, scamGuard,
  priceGuidance, summarizeAdmin, supportDraft } from "../lib/shadowAi";

// Compact shadow-AI entry points. Suggestions only — human approves,
// nothing auto-applies, no money/dispute action exists here.
export function ListingAiPanel({ title, description, condition, photos, onApply }) {
  const [outState, setOutState] = useState(null);
  // 2026-12-30: stale suggestion must not overwrite newer edits.
  const outKey = `${title}|${description}|${condition}`;
  const out = outState?.key === outKey ? outState.value : null;
  const run = () => setOutState({ key: outKey, value: {
    s: suggestListing({ title, description, condition }),
    p: photoChecklist({ photoCount: photos?.length || 0 }),
    g: scamGuard(`${title} ${description}`),
    price: priceGuidance({}),
  } });
  return <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
    <p className="font-bold">Helper</p>
    <p className="text-neutral-500">{aiLabel}. Provider off — local suggestions only.</p>
    <button type="button" onClick={run}
      className="mt-2 rounded-full bg-neutral-900 px-4 py-2 font-bold text-white dark:bg-white dark:text-black">
      Get AI suggestions</button>
    {out && <div className="mt-3 space-y-2">
      <p><b>Title:</b> {out.s.title}<br/><b>Category:</b> {out.s.category}<br/>
        <b>Tags:</b> {out.s.tags.join(", ") || "—"}<br/>{out.s.conditionWords}</p>
      <p><b>Photos:</b> {out.p.items.map((i) => `${i.ok ? "✓" : "○"} ${i.text}`).join(" · ")}</p>
      <p><b>Price:</b> {out.price.note}</p>
      <p className={out.g.safe ? "" : "font-semibold text-red-600"}>
        <b>Safety:</b> {out.g.flags.join(" ") || out.g.note}</p>
      {onApply && <button type="button"
        onClick={() => onApply({ title: out.s.title, category: out.s.category })}
        className="rounded-full bg-brown px-4 py-2 font-bold text-white">
        Use title + category (I checked it)</button>}
    </div>}
  </div>;
}

export function AdminAiPanel({ order, dispute, evidenceCount }) {
  const [summaryState, setSummaryState] = useState(null);
  const [question, setQuestion] = useState("");
  const [draftState, setDraftState] = useState(null);
  // 2026-12-30: dispute A summary/draft must not sit under B.
  const panelKey = `${order?.id || ""}|${dispute?.id || ""}`;
  const summary = summaryState?.key === panelKey ? summaryState.value : "";
  const draft = draftState?.key === panelKey ? draftState.value : null;
  return <div className="rounded-2xl border border-neutral-200 p-4 text-sm dark:border-neutral-800">
    <p className="font-bold">Helper — summary + support draft</p>
    <p className="text-neutral-500">{aiLabel}. AI never touches money or settles disputes.</p>
    <button type="button"
      onClick={() => setSummaryState({ key: panelKey, value: summarizeAdmin({ order, dispute, evidenceCount }).summary })}
      className="mt-2 rounded-full bg-neutral-900 px-4 py-2 font-bold text-white dark:bg-white dark:text-black">
      Summarize what happened</button>
    {summary && <p className="mt-2">{summary}</p>}
    <label className="mt-3 block font-semibold">Support question
      <input value={question} onChange={(e) => setQuestion(e.target.value)}
        placeholder="e.g. What fees do I pay?" className="mt-1 w-full rounded-xl border px-3 py-2 dark:bg-neutral-900" /></label>
    <button type="button" onClick={() => setDraftState({ key: panelKey, value: supportDraft(question) })}
      className="mt-2 rounded-full bg-neutral-100 px-4 py-2 font-bold dark:bg-neutral-900">
      Draft answer for Rio check</button>
    {draft && <p className="mt-2"><b>Draft (not sent):</b> {draft.draft}<br/>
      <span className="text-neutral-500">Status: pending Rio check. Never auto-sent.</span></p>}
  </div>;
}

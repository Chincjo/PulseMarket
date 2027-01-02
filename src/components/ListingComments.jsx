import { useEffect, useRef, useState } from "react";
import { Link } from "react-router-dom";
import { PrimaryButton, inputCls } from "./ui";
import {
  COMMENT_KINDS,
  commentProblem,
  fetchListingComments,
  postListingComment,
  reportListingComment,
} from "../lib/comments";

const KIND_LABEL = Object.fromEntries(COMMENT_KINDS.map((k) => [k.id, k.label]));

export default function ListingComments({ listing, user }) {
  const isOwnListing = !!(user && listing?.seller_id && listing.seller_id === user.id); // 2027-01-02
  const [rows, setRows] = useState([]);
  const [failed, setFailed] = useState(false);
  const [notOn, setNotOn] = useState(false);
  const [loadedFor, setLoadedFor] = useState(null);
  const loading = loadedFor !== listing.id;
  const [kind, setKind] = useState("opinion");
  const [body, setBody] = useState("");
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [busy, setBusy] = useState(false);
  const busyRef = useRef(false);

  useEffect(() => {
    let alive = true;
    fetchListingComments(listing.id).then((res) => {
      if (!alive) return;
      setRows(res.rows);
      setFailed(res.failed);
      setNotOn(!!res.notOn);
      setLoadedFor(listing.id);
    }).catch(() => { if (alive) { setFailed(true); setLoadedFor(listing.id); } });
    return () => { alive = false; };
  }, [listing.id]);

  async function submit(e) {
    e.preventDefault();
    if (busyRef.current || isOwnListing) return;
    setError(""); setNotice("");
    const problem = commentProblem(body);
    if (problem) { setError(problem); return; }
    busyRef.current = true;
    setBusy(true);
    try {
      // 2027-01-02: ceiling here too, so busy always clears even
      // if the insert hangs past the lib timeout.
      const row = await Promise.race([
        postListingComment({ listingId: listing.id, userId: user.id, kind, body }),
        new Promise((_, reject) => setTimeout(() => reject(new Error("Posting timed out — check the comments before posting again.")), 15000)),
      ]);
      if (row.status === "approved") setRows((r) => [row, ...r]);
      setBody("");
      setNotice(row.status === "approved" ? "Comment posted." : "Comment sent for team review.");
    } catch (err) {
      setError(err.message || "Could not post your comment.");
    } finally { busyRef.current = false; setBusy(false); }
  }

  const [reported, setReported] = useState({});
  async function report(id) {
    if (reported[id]) return;
    setReported((r) => ({ ...r, [id]: true }));
    setError(""); setNotice("");
    try {
      await reportListingComment(id, user.id);
      setNotice("Reported. The team will review it.");
    } catch (err) { setReported((r) => ({ ...r, [id]: false })); setError(err.message); }
  }

  return (
    <section className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
      <h2 className="text-lg font-bold">Buyer comments</h2>
      <p className="mt-1 text-sm text-neutral-500">
        Want to buy, or just your opinion — share respectfully.
        No harsh or hateful words, no links, no phone numbers.
      </p>

      {notOn ? (
        <p className="mt-4 text-sm text-neutral-500">Comments are being switched on — please check back shortly.</p>
      ) : isOwnListing ? (
        <p className="mt-4 text-sm text-neutral-500">This is your listing — buyers comment here, you reply in chat.</p>
      ) : user ? (
        <form onSubmit={submit} className="mt-4 space-y-3">
          <div className="flex flex-wrap gap-2">
            {COMMENT_KINDS.map((k) => (
              <button
                key={k.id}
                type="button"
                onClick={() => setKind(k.id)}
                className={`min-h-11 rounded-full border px-3 py-2 text-sm font-semibold ${kind === k.id ? "border-brown bg-brown-soft text-brown-dark" : "border-neutral-300 dark:border-neutral-700"}`}
              >
                {k.label}
              </button>
            ))}
          </div>
          <textarea
            value={body}
            onChange={(e) => setBody(e.target.value)}
            maxLength={500}
            rows={3}
            placeholder="Share your opinion about this item…"
            className={inputCls}
          />
          {error ? <p className="rounded-xl bg-red-50 p-3 text-sm text-red-700 dark:bg-red-950 dark:text-red-200">{error}</p> : null}
          {notice ? <p className="rounded-xl bg-neutral-100 p-3 text-sm dark:bg-neutral-900">{notice}</p> : null}
          <PrimaryButton type="submit" className="w-full" disabled={busy || !body.trim()}>
            {busy ? "Posting…" : "Post comment"}
          </PrimaryButton>
        </form>
      ) : (
        <p className="mt-4 text-sm text-neutral-500">
          <Link to="/signin" className="font-semibold text-brown underline">Sign in</Link> to comment.
        </p>
      )}

      <div className="mt-5 space-y-3">
        {loading ? (
          <p className="text-sm text-neutral-500">Loading comments…</p>
        ) : failed ? (
          <p className="text-sm text-neutral-500">{notOn ? "Comments are being switched on — please check back shortly." : "Could not load comments — check your connection and try again."}</p>
        ) : rows.length === 0 ? (
          <p className="text-sm text-neutral-500">No comments yet. Be the first to share your opinion.</p>
        ) : rows.map((c) => (
          <article key={c.id} className="rounded-xl bg-neutral-50 p-3 dark:bg-neutral-900">
            <p className="text-xs font-bold text-brown">{KIND_LABEL[c.kind] || "Opinion"}</p>
            <p className="mt-1 whitespace-pre-wrap text-sm">{c.body}</p>
            <div className="mt-2 flex items-center justify-between text-xs text-neutral-400">
              <span>{new Date(c.created_at).toLocaleDateString("en-NG")}</span>
              {user && c.user_id !== user.id ? (
                <button onClick={() => report(c.id)} disabled={!!reported[c.id]} className="min-h-11 font-semibold underline disabled:opacity-50">{reported[c.id] ? "Reported" : "Report"}</button>
              ) : null}
            </div>
          </article>
        ))}
      </div>
    </section>
  );
}

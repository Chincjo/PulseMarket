// Search real listings (Milestone 4) — query, category, condition,
// university, state, price range and sort. Boosted listings rank first.
// Only listings the student can actually buy appear: same-state listings
// from their own state, plus nationwide-shipping listings from anywhere.
import { useEffect, useMemo, useState } from "react";
import { useSearchParams, Link } from "react-router-dom";
import { CATEGORIES, CONDITIONS, COUNTRIES, NIGERIAN_STATES, UNIVERSITY_NAMES, ngnRateFor, universityState } from "../lib/data";
import { EmptyState, PrimaryButton, inputCls } from "../components/ui";
import { ListingCard } from "../components/ListingCard";
import { fetchActiveListingsChecked, fetchBoostedListingsChecked, sortListings, visibleTo } from "../lib/listings";
import { findSellerIdByHandle, normalizeSellerHandle } from "../lib/sellerHandle";
import { matchesSearch } from "../lib/shadowAi";

// A search must never cost more than an offer can — the same
// ₦50,000,000 ceiling as MAX_OFFER_NAIRA in src/lib/chat.js.
const MAX_PRICE_NAIRA = 50000000;

export default function Search({ verification }) {
  const [params] = useSearchParams();
  const [q, setQ] = useState((params.get("q") || "").slice(0, 200));
  const [category, setCategory] = useState((params.get("category") || "").slice(0, 60));
  const [condition, setCondition] = useState("");
  const [university, setUniversity] = useState("");
  const [state, setState] = useState("");
  const [min, setMin] = useState("");
  const [max, setMax] = useState("");
  // Milestone 25: country filter.
  const [country, setCountry] = useState("");
  const [sort, setSort] = useState("newest");
  const [all, setAll] = useState([]);
  // Morning deep check 2026-12-03: the "first 200 listings" note
  // below is keyed on the MAIN fetch's row count, not on `all` —
  // `all` also holds merged boosted rows, so the note vanished
  // exactly when the cap bit.
  const [mainCount, setMainCount] = useState(0);
  const [loading, setLoading] = useState(true);
  // Morning deep check 2026-12-01 (M5): a failed fetch is not "no
  // listings match" — a network blip used to show the empty state.
  const [loadFailed, setLoadFailed] = useState(false);
  // Re-run the load effect (retry button below).
  const [retryTick, setRetryTick] = useState(0);
  const [handleLookup, setHandleLookup] = useState(null);
  useEffect(() => {
    const h = normalizeSellerHandle(q);
    if (!q.trim().startsWith("@") || !/^[a-z0-9_]{3,24}$/.test(h)) return;
    let alive = true;
    const t = setTimeout(() => {
      findSellerIdByHandle(h).then((id) => { if (alive) setHandleLookup({ handle: h, id: id || "none" }); }).catch(() => {});
    }, 300);
    return () => { alive = false; clearTimeout(t); };
  }, [q]);

  // The buyer's state comes from the server-checked verification
  // App.jsx passes in — never from the device copy in localStorage,
  // which a student could have edited by hand to see listings
  // from another state.
  const myState = universityState(verification?.university || "");
  const myCountry = verification?.country || (verification?.university ? "Nigeria" : "");

  useEffect(() => {
    let cancelled = false;
    // Night deep check 2026-12-03: ~15s ceiling (Checkout's
    // pattern) — a hung fetch used to sit on "Loading…" for ever
    // with no retry. The timer reports a load failure; a late fetch
    // still heals the page when it lands.
    const loadTimer = setTimeout(() => {
      if (!cancelled) {
        setLoadFailed(true);
        setAll([]);
        setMainCount(0);
        setLoading(false);
      }
    }, 15000);
    // Milestone 20 (APP-16): capped at 200 rows — the page never
    // needs more than a screenful of candidates to filter and sort.
    // Morning deep check 2026-12-01 (M5): the checked fetch tells
    // a failed read apart from "no listings" — the old .catch set
    // the list to [], so a network blip rendered "No listings
    // match yet".
    // Morning deep check 2026-12-03: the boosted fetch used to run
    // nested inside the main fetch's .then, so first paint waited
    // on two sequential round-trips. Both fetches now start in
    // parallel and merge the same way as before. Failure semantics
    // are unchanged: a failed MAIN fetch is a load failure, a
    // failed boosted fetch just shows the main rows (best-effort,
    // never blanks the page), and loading clears only after both
    // have settled.
    Promise.all([
      fetchActiveListingsChecked(200),
      fetchBoostedListingsChecked(200).catch(() => ({ rows: [], failed: true })),
    ])
      .then(([main, boosted]) => {
        clearTimeout(loadTimer);
        if (cancelled) return;
        if (main.failed) {
          setLoadFailed(true);
          setAll([]);
          setMainCount(0);
          setLoading(false);
          return;
        }
        setMainCount(main.rows.length);
        // Night deep check 2026-12-02: merge in live boosts older
        // than the 200-row window — without this a boosted listing
        // past the window never appeared anywhere for its whole
        // boost. Best-effort: a failed boosted fetch is logged by
        // the fetcher (dbError) and the page just shows the main
        // rows — it never blanks the page or reports a load failure
        // for the boosts alone.
        const rows = main.rows;
        const seen = new Set(rows.map((r) => r.id));
        const merged = [...rows];
        for (const b of boosted.rows || []) {
          if (!seen.has(b.id)) {
            seen.add(b.id);
            merged.push(b);
          }
        }
        setLoadFailed(false);
        setAll(merged);
        setLoading(false);
      })
      .catch(() => {
        clearTimeout(loadTimer);
        if (!cancelled) {
          setLoadFailed(true);
          setAll([]);
          setMainCount(0);
          setLoading(false);
        }
      });
    return () => {
      clearTimeout(loadTimer);
      cancelled = true;
    };
  }, [retryTick]);

  // Keep the URL in sync when a category pill is tapped from Home.
  useEffect(() => {
    setCategory((params.get("category") || "").slice(0, 60));
    setQ((params.get("q") || "").slice(0, 200));
  }, [params]);

  // Price bounds are sanitised: empty, negative or non-numeric input
  // is ignored instead of silently filtering everything out. Both
  // ends are capped at ₦50,000,000 — the same ceiling as an offer —
  // so a mistyped extra zero cannot hide every listing.
  const bound = (s) => { const n = Math.floor(Number(s)); return s === "" || !Number.isFinite(n) || n < 0 ? null : Math.min(MAX_PRICE_NAIRA, n); };
  const minNum = bound(min); const maxNum = bound(max);
  const priceRangeBad = minNum !== null && maxNum !== null && minNum > maxNum;
  // A ?category= from a link that names no real category matches
  // nothing — say so plainly instead of showing an empty page.
  const unknownCategory = category !== "" && !CATEGORIES.includes(category);

  const results = useMemo(() => {
    let list = all.filter((d) => visibleTo(d, myState, myCountry || null));
    if (q.trim().startsWith("@")) {
      const h = normalizeSellerHandle(q);
      list = list.filter((d) => d.seller_handle === h || (handleLookup?.handle === h && handleLookup.id !== "none" && d.seller_id === handleLookup.id));
    } else if (q) list = list.filter((d) => matchesSearch(d, q)
      || (d.seller_handle && `@${d.seller_handle}`.includes(q.toLowerCase())));
    if (category) list = list.filter((d) => d.category === category);
    if (condition) list = list.filter((d) => d.condition === condition);
    if (university) list = list.filter((d) => d.university === university);
    if (country) list = list.filter((d) => (d.country || "Nigeria") === country);
    if (state) list = list.filter((d) => d.state === state);
    // Night deep check 2026-11-29: the bounds are ₦, but a listing's
    // price is in its own currency — a $100 listing (≈ ₦145,000)
    // used to vanish under "Min ₦5,000" because 100 < 5000. Compare
    // in ₦ (static reference rate, labelled approximate on the
    // inputs) and sort by the same converted price.
    const priceInNgn = (d) => (d.price || 0) * ngnRateFor(d.currency || "NGN");
    if (minNum !== null) list = list.filter((d) => priceInNgn(d) >= minNum);
    if (maxNum !== null) list = list.filter((d) => priceInNgn(d) <= maxNum);
    if (sort === "price-low") return [...list].sort((a, b) => priceInNgn(a) - priceInNgn(b));
    if (sort === "price-high") return [...list].sort((a, b) => priceInNgn(b) - priceInNgn(a));
    return sortListings(list);
  }, [all, q, handleLookup, category, condition, university, country, state, minNum, maxNum, sort, myState, myCountry]);

  return (
    <div className="space-y-8">
      <h1 className="text-2xl font-bold">Search</h1>
      <input
        value={q}
        onChange={(e) => setQ(e.target.value.slice(0, 200))}
        placeholder="Search items or @sellerid"
        maxLength={200}
        className="min-h-11 w-full rounded-full border border-neutral-300 bg-white px-4 py-2.5 text-base focus:border-brown focus:shadow-[0_0_0_3px_rgb(255_107_74/0.18)] dark:border-neutral-700 dark:bg-[#0F172A] sm:text-sm"
      />
      <div className="flex flex-wrap gap-2">
        <button
          onClick={() => setCategory("")}
          className={`rounded-full px-3 py-1.5 text-sm ${!category ? "bg-brown text-white" : "border border-neutral-300 dark:border-neutral-700"}`}
        >
          All
        </button>
        {CATEGORIES.map((c) => (
          <button
            key={c}
            onClick={() => setCategory(c === category ? "" : c)}
            className={`rounded-full px-3 py-1.5 text-sm ${c === category ? "bg-brown text-white" : "border border-neutral-300 dark:border-neutral-700"}`}
          >
            {c}
          </button>
        ))}
      </div>
      <div className="grid grid-cols-2 gap-2 sm:grid-cols-3">
        <select value={condition} onChange={(e) => setCondition(e.target.value)} className={inputCls}>
          <option value="">Any condition</option>
          {CONDITIONS.map((c) => (
            <option key={c}>{c}</option>
          ))}
        </select>
        <select value={university} onChange={(e) => setUniversity(e.target.value)} className={inputCls}>
          <option value="">Any university</option>
          {UNIVERSITY_NAMES.map((u) => (
            <option key={u}>{u}</option>
          ))}
        </select>
        <select value={state} onChange={(e) => setState(e.target.value)} className={inputCls}>
          <option value="">Any state</option>
          {NIGERIAN_STATES.map((s) => (
            <option key={s}>{s}</option>
          ))}
        </select>
        <select value={country} onChange={(e) => setCountry(e.target.value)} className={inputCls}>
          <option value="">All countries</option>
          {COUNTRIES.map((c) => (
            <option key={c.code} value={c.name}>{c.name}</option>
          ))}
        </select>
        <input value={min} onChange={(e) => setMin(e.target.value.slice(0, 12))} placeholder="Min ₦ (approx. for foreign listings)" type="number" min="0" max={MAX_PRICE_NAIRA} className={inputCls} />
        <input value={max} onChange={(e) => setMax(e.target.value.slice(0, 12))} placeholder="Max ₦ (approx. for foreign listings)" type="number" min="0" max={MAX_PRICE_NAIRA} className={inputCls} />
        <select value={sort} onChange={(e) => setSort(e.target.value)} className={inputCls}>
          <option value="newest">Newest first</option>
          <option value="price-low">Price: low to high</option>
          <option value="price-high">Price: high to low</option>
        </select>
      </div>
      <div className="flex items-center justify-between">
        {/* Night deep check 2026-12-01: hide the count on a failed
            load — it used to read "0 results" above the load-failure
            empty state below. */}
        {!loadFailed ? (
          <p className="text-sm text-neutral-500">
            {loading
              ? "Loading listings…"
              : `${results.length} result${results.length === 1 ? "" : "s"}`}
            {/* Morning deep check 2026-12-01 (m18): the count comes
                from a fetch capped at 200 rows — say so when the cap
                is hit, or the count reads as the whole marketplace. */}
            {!loading && mainCount === 200 ? " — from the first 200 listings" : ""}
          </p>
        ) : null}
        {priceRangeBad ? (
          <p className="text-sm font-semibold text-red-700">
            Min price is above max price — no item can match both.
          </p>
        ) : null}
      </div>
      {unknownCategory && !loading && results.length === 0 ? (
        <p className="text-sm font-semibold text-red-700">
          There is no category called “{category}” — pick one from the list above.
        </p>
      ) : null}
      {/* A state filter on another state hides that state's
          same-state-only listings (they cannot reach a buyer in a
          different state) — say so, or the search looks broken. */}
      {state && myState && state !== myState ? (
        <p className="text-sm text-neutral-500">
          Listings that only sell in {state} are hidden — you are in {myState}, so only listings from {state} that ship nationwide can reach you.
        </p>
      ) : null}
      {/* Morning deep check 2026-12-01 (M5): a failed load gets a
          retry — it is not "no listings match". */}
      {loadFailed && !loading ? (
        <EmptyState
          title="Could not load listings"
          body="Check your connection and try again — the listings are still there."
          action={
            <PrimaryButton
              onClick={() => {
                // Morning deep check 2026-12-03: the retry only
                // bumped retryTick, so the failure card stayed on
                // screen with no feedback while the retry ran —
                // same pattern as Home.jsx / Chat.jsx.
                setLoading(true);
                setLoadFailed(false);
                setRetryTick((t) => t + 1);
              }}
            >
              Try again
            </PrimaryButton>
          }
        />
      ) : !loading && results.length === 0 ? (
        <EmptyState
          title="No listings match yet"
          body={`Listings from verified sellers will appear here. Try a different search or post the item yourself.${mainCount === 200 ? " Search covers the newest 200 listings." : ""}`}
          action={
            <Link to="/sell">
              <PrimaryButton>Sell an item</PrimaryButton>
            </Link>
          }
        />
      ) : (
        <div className="grid grid-cols-2 gap-3">
          {results.map((d) => (
            <ListingCard key={d.id} listing={d} />
          ))}
        </div>
      )}
    </div>
  );
}

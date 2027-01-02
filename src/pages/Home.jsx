import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { universityState } from "../lib/data";
import { EmptyState, PrimaryButton, Reveal } from "../components/ui";
import { ListingCard } from "../components/ListingCard";
import GracePicker from "../components/GracePicker";
import {
  ensureGraceOffer,
  fetchGraceOfferRowChecked,
  fetchGraceRowChecked,
  isGraceOfferLive,
  isGracePickerClosed,
  onGracePickerClosedChange,
  setGracePickerClosed,
} from "../lib/grace";
import { displaySellerLabel, fetchActiveListingsChecked, fetchBoostedListingsChecked, fetchWatchlistIds, isBoosted, setWatchlisted, sortListings, visibleTo } from "../lib/listings";

export default function Home({ user, verification }) {
  const navigate = useNavigate();
  const [listings, setListings] = useState([]);
  const [loadingListings, setLoadingListings] = useState(true);
  // Night deep check 2026-12-01: a failed listings fetch is not
  // "nothing listed" — the plain fetch returned [] on error, so the
  // page showed the empty states with no error at all.
  const [loadFailed, setLoadFailed] = useState(false);
  // Re-run the load effect (retry button below).
  const [retryTick, setRetryTick] = useState(0);
  // Fix 9: feed tabs + saved (watchlist) ids for the bookmark button.
  const [tab, setTab] = useState("foryou");
  // 2027-01-02: saved ids are keyed to the account that loaded
  // them — a switch on a shared phone must not show (or toggle
  // against) the previous account's watchlist.
  const [savedBox, setSavedBox] = useState(() => ({ uid: null, ids: new Set() }));
  const savedIds = savedBox.uid === (user?.id || null) ? savedBox.ids : new Set();
  const setSavedIds = (fn) => setSavedBox((prev) => {
    const base = prev.uid === (user?.id || null) ? prev.ids : new Set();
    return { uid: user?.id || null, ids: typeof fn === "function" ? fn(base) : fn };
  });
  const saveDirtyRef = useRef(new Map()); // 2026-12-30 toggles before first fetch lands; keyed uid:id
  useEffect(() => {
    if (!user) return;
    let cancelled = false;
    const uid = user.id;
    fetchWatchlistIds(uid).then((ids) => {
      if (cancelled) return;
      setSavedBox(() => {
        const s = new Set(ids);
        for (const [key, val] of saveDirtyRef.current) {
          if (!key.startsWith(`${uid}:`)) continue;
          const id = key.slice(uid.length + 1);
          if (val) s.add(id); else s.delete(id);
        }
        return { uid, ids: s };
      });
    });
    return () => { cancelled = true; };
  }, [user]);
  const saveBusyRef = useRef(new Set());
  const toggleSave = async (listing) => {
    if (!user) { navigate("/signin"); return; }
    const uid = user.id;
    const busyKey = `${uid}:${listing.id}`;
    if (saveBusyRef.current.has(busyKey)) return;
    saveBusyRef.current.add(busyKey);
    const next = !savedIds.has(listing.id);
    saveDirtyRef.current.set(busyKey, next);
    setSavedIds((prev) => { const s = new Set(prev); if (next) s.add(listing.id); else s.delete(listing.id); return s; });
    try {
      const ok = await setWatchlisted(uid, listing.id, next);
      if (!ok) setSavedBox((prev) => { // roll back only this account's box
        if (prev.uid !== uid) return prev;
        const s = new Set(prev.ids); if (next) s.delete(listing.id); else s.add(listing.id);
        return { uid, ids: s };
      });
    } finally { saveBusyRef.current.delete(busyKey); }
  };
  // Milestone 42 (B2): the new-user grace picker. `graceRow`
  // starts undefined (not loaded yet); null means "loaded, no
  // row" — only then does the picker show. A failed read leaves
  // it undefined, so a network blip (or the grace table not
  // existing yet, before M42 SQL runs) never pops the picker over
  // normal browsing; it retries on the next Home visit. Once the
  // user picks, the picker is dismissed for this visit; the row
  // itself means it never shows again.
  // Milestone 42b (Richard, 2026-12-06): the OFFER clock — 24h
  // from when the picker first appears. `offerRow` is the
  // grace_offers row (undefined = not loaded yet, null = none
  // recorded). On first appearance (no pick, no offer row) the
  // app records the offer (server clock) — that starts the 24h.
  // After 24h the offer is gone: no picker, no ball. Closing the
  // picker (×) sets `pickerClosed` (localStorage, per user) and
  // the global ball takes over; tapping the ball clears the flag
  // (broadcast, so this page re-opens the picker wherever the
  // user is) and navigates here.
  const [graceRow, setGraceRow] = useState(undefined);
  const [offerRow, setOfferRow] = useState(undefined);
  const [graceDismissed, setGraceDismissed] = useState(false);
  // The minimised flag is read during render (a cheap localStorage
  // read, no side effect); `pickerClosedTick` only forces a
  // re-render when the flag changes elsewhere (the global ball
  // clearing it). Reading it here, instead of syncing it into
  // state inside an effect, keeps the linter quiet and the value
  // always fresh.
  const [, setPickerClosedTick] = useState(0);
  const pickerClosed = user ? isGracePickerClosed(user.id) : false;

  // 2026-12-24: do not start the 24h offer clock before approval —
  // an unapproved user cannot place/pay yet, so it burned the offer.
  const graceEligible = verification?.status === "approved" && !verification?.flagged;
  useEffect(() => {
    if (!user || !graceEligible) return;
    let cancelled = false;
    (async () => {
      const [g, o] = await Promise.all([
        fetchGraceRowChecked(user.id),
        fetchGraceOfferRowChecked(user.id),
      ]);
      if (cancelled) return;
      if (!g.failed) setGraceRow(g.row);
      // A failed offer read is treated as "no offer recorded" —
      // the picker still shows (first appearance) and the ensure
      // below retries recording it; a failed GRACE read leaves
      // the picker hidden, as before.
      setOfferRow(o.failed ? null : o.row);
      // Morning deep check 2026-12-09: the ensure used to require
      // !o.failed, so when the offer read kept failing the picker
      // showed on every Home visit and no offer row was ever
      // recorded — the 24h clock never started. ensureGraceOffer
      // fails soft (returns { error }), so run it whenever no
      // offer row is known, failed read or not.
      if (!g.failed && g.row === null && o.row === null) {
        const ensured = await ensureGraceOffer(user.id);
        if (!cancelled && ensured.row) setOfferRow(ensured.row);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [user, graceEligible]);

  // Keep the minimised flag in sync: it is set here (close
  // button) and cleared by the global ball (App.jsx), which
  // broadcasts the change. The flag itself is read during render
  // (above); the subscription only bumps a tick to re-render.
  useEffect(() => {
    if (!user) return;
    const off = onGracePickerClosedChange((uid) => {
      if (uid === user.id) setPickerClosedTick((t) => t + 1);
    });
    return off;
  }, [user]);

  // Milestone 25: students keep the university state; ordinary
  // users have a country instead (no state). The country is passed
  // to visibleTo so cross-country same-state listings stay hidden.
  const myState = verification?.university
    ? universityState(verification.university)
    : "";
  const myCountry = verification?.country || (verification?.university ? "Nigeria" : "");

  useEffect(() => {
    let cancelled = false;
    // Night deep check 2026-12-03: ~15s ceiling (Checkout's
    // pattern) — a hung fetch used to sit on "Loading listings…"
    // for ever with no retry. The timer reports a load failure;
    // a late fetch still heals the page when it lands.
    const loadTimer = setTimeout(() => {
      if (!cancelled) {
        setLoadFailed(true);
        setListings([]);
        setLoadingListings(false);
      }
    }, 15000);
    // Home only ever shows 6 + 6 cards, so fetch 60 rows, not 200 —
    // the full 200-row payload (with photo URL arrays) is what made
    // "Near you" sit on "Loading listings…" on slow connections.
    // Night deep check 2026-12-01: the checked fetch tells a failed
    // read apart from "no listings" — the old .catch set the list to
    // [], so a network blip rendered the empty states.
    // Morning deep check 2026-12-03: the boosted fetch used to run
    // nested inside the main fetch's .then, so first paint waited
    // on two sequential round-trips. Both fetches now start in
    // parallel and merge the same way as before. Failure semantics
    // are unchanged: a failed MAIN fetch is a load failure, a
    // failed boosted fetch just shows the main rows (best-effort,
    // never blanks the page), and loading clears only after both
    // have settled.
    Promise.all([
      fetchActiveListingsChecked(60),
      fetchBoostedListingsChecked(200).catch(() => ({ rows: [], failed: true })), // 2026-12-31 paid boost must not fall past cap; night check: catch was inside the comment
    ])
      .then(([main, boosted]) => {
        clearTimeout(loadTimer);
        if (cancelled) return;
        if (main.failed) {
          setLoadFailed(true);
          setListings([]);
          setLoadingListings(false);
          return;
        }
        // Night deep check 2026-12-02: merge in live boosts older
        // than the 60-row window — without this a boosted listing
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
        setListings(merged);
        setLoadingListings(false);
      })
      .catch(() => {
        clearTimeout(loadTimer);
        // A rejected fetch (offline, cold Supabase) must never leave
        // the page stuck on "Loading listings…" for ever.
        if (!cancelled) {
          setLoadFailed(true);
          setListings([]);
          setLoadingListings(false);
        }
      });
    return () => {
      clearTimeout(loadTimer);
      cancelled = true;
    };
  }, [retryTick]);

  // A listing is visible to this student when it is in their state, or the
  // seller ships anywhere in Nigeria. Same-state-only listings from other
  // states never appear here.
  const visible = listings.filter((l) => visibleTo(l, myState, myCountry || null));
  // Morning deep check 2026-12-04: ordinary users have no university
  // state, so `l.state === ""` never matched and "Near you" was
  // empty for ever while the page promised listings would appear.
  // Match them by country instead — the best "near" available when
  // there is no campus state. Listings from before Milestone 25
  // carry country null; they are Nigerian, so a missing country
  // counts as Nigeria (night deep check 2026-12-04).
  const nearYou = sortListings(
    visible.filter((l) =>
      myState ? l.state === myState : myCountry ? (l.country || "Nigeria") === myCountry : false
    )
  );
  const forYou = sortListings(visible);
  const boostedFeed = sortListings(visible.filter((l) => isBoosted(l)));
  const verified = verification?.status === "approved";
  // Pulse Window (Gemini idea, Richard approved 2026-12-21): fresh
  // listings from the last 24 hours only. Hidden when none are
  // truly fresh, so "Fresh today" is never a false label.
  const [nowMs] = useState(() => Date.now());
  const pulseWindow = visible
    .filter((l) => {
      const t = new Date(l.created_at).getTime();
      return Number.isFinite(t) && nowMs - t >= 0 && nowMs - t < 24 * 60 * 60 * 1000;
    })
    .sort((a, b) => new Date(b.created_at) - new Date(a.created_at))
    .slice(0, 10);

  return (
    <div className="space-y-8">
      {user && verification?.status === "approved" && !verification?.flagged &&
        graceRow === null &&
        offerRow !== undefined &&
        (offerRow === null || isGraceOfferLive(offerRow)) &&
        !graceDismissed &&
        !pickerClosed && (
          <GracePicker
            user={user}
            verification={verification}
            onDone={() => setGraceDismissed(true)}
            onClose={() => {
              setGracePickerClosed(user.id, true);
            }}
          />
        )}
      <Reveal>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          const q = (new FormData(e.target).get("q") || "").toString().trim().slice(0, 200);
          navigate(`/search?q=${encodeURIComponent(q)}`);
        }}
      >
        <input
          name="q"
          maxLength={200}
          placeholder="Search PulseMarket"
          aria-label="Search PulseMarket"
          className="min-h-12 w-full rounded-full border border-neutral-200 bg-neutral-50 px-5 py-3 text-base focus:border-brown focus:shadow-[0_0_0_3px_rgb(255_107_74/0.18)] dark:border-neutral-800 dark:bg-neutral-950 sm:text-sm"
        />
      </form>
      </Reveal>

      <Reveal>
      <nav aria-label="Categories" className="grid grid-cols-4 gap-3.5 text-center text-xs">
        {[
          ["Phones", "/categories/phones.svg", "/search?category=Phones%20%26%20gadgets"],
          ["Fashion", "/categories/fashion.svg", "/search?category=Fashion"],
          ["Books", "/categories/books.svg", "/search?category=Books%20%26%20study"],
          ["Swap", "/categories/swap.svg", "/swap"],
        ].map(([label, img, to]) => (
          <Link key={label} to={to} className="pressable fx-tile block">
            <span className="block overflow-hidden rounded-[18px] border border-neutral-200 shadow-[0_2px_10px_rgb(0_0_0/0.04)] dark:border-neutral-800">
              <img src={img} alt="" aria-hidden="true" className="h-20 w-full object-cover" loading="lazy" />
            </span>
            <span className="mt-2 block">{label}</span>
          </Link>
        ))}
      </nav>
      </Reveal>

      {(() => { const sellers=[...new Map(visible.filter(l=>l.seller_handle).map(l=>[(l.seller_id||l.seller_handle||l.seller_label),l])).values()].slice(0,10); return sellers.length ? (
        <section aria-label="Sellers"><h2 className="text-lg font-extrabold">Sellers</h2>
        <div className="mix-sellers mt-2">{sellers.map(l=>{const name=l.seller_handle?`@${l.seller_handle}`:displaySellerLabel(l.seller_label); return (
          <button key={l.seller_id||name} type="button" className="mix-seller pressable" onClick={()=>navigate(`/search?q=${encodeURIComponent(name)}`)}>
            <i aria-hidden="true">{name.replace('@','')[0]?.toUpperCase()}</i><span>{name}</span></button>);})}</div></section>) : null; })()}

      {!loadingListings && !loadFailed && pulseWindow.length > 0 ? (
        <section aria-label="Pulse Window, fresh today">
          <div className="flex items-baseline justify-between gap-3">
            <h2 className="text-lg font-extrabold">Pulse Window</h2>
            <span className="text-xs font-semibold text-brown-dark dark:text-brown-soft">Fresh today · updates daily</span>
          </div>
          <div className="mt-3 flex gap-4 overflow-x-auto pb-2">
            {pulseWindow.map((l, i) => {
              const ageMs = nowMs - new Date(l.created_at).getTime();
              const hoursLeft = Math.max(1, Math.ceil(24 - ageMs / 3600000));
              const pct = Math.max(4, Math.min(100, ((24 * 3600000 - ageMs) / (24 * 3600000)) * 100));
              return (
                <div key={`pulse-${l.id}`} className="w-44 shrink-0">
                  <ListingCard index={i} listing={l} saved={savedIds.has(l.id)} onToggleSave={toggleSave} />
                  <div className="mt-2 h-1.5 overflow-hidden rounded-full bg-neutral-200 dark:bg-neutral-800" aria-hidden="true">
                    <div className="h-full rounded-full bg-brown" style={{ width: `${pct}%` }} />
                  </div>
                  <p className="mt-1 text-xs text-neutral-500">{hoursLeft}h left in today's window</p>
                </div>
              );
            })}
          </div>
        </section>
      ) : null}

      <div>
        <div className="flex gap-5 overflow-x-auto font-bold" role="tablist" aria-label="Home feed">
          {[["foryou", "For you"], ["near", "Near you"], ["swap", "Swap"], ["boosted", "Boosted"]].map(([id, label]) => (
            <button
              key={id}
              role="tab"
              aria-selected={tab === id}
              onClick={() => (id === "swap" ? navigate("/swap") : setTab(id))}
              className={`pressable min-h-11 shrink-0 border-b-[3px] pb-2 ${tab === id ? "border-brown text-brown-dark dark:text-brown-soft" : "border-transparent text-neutral-500"}`}
            >
              {label}
            </button>
          ))}
        </div>
        <div className="mt-5">
          {loadingListings ? (
            <div className="grid grid-cols-2 gap-[18px]" aria-label="Loading listings">{[0,1,2,3].map((i)=>(<div key={i}><div className="fx-skeleton h-32" /><div className="fx-skeleton mt-3 h-4 w-3/4" /><div className="fx-skeleton mt-2 h-4 w-1/2" /></div>))}</div>
          ) : loadFailed ? (
            <div className="space-y-2">
              <p className="text-sm text-neutral-500">Could not load listings — check your connection and try again.</p>
              <PrimaryButton onClick={() => { setLoadFailed(false); setLoadingListings(true); setRetryTick((t) => t + 1); }}>Try again</PrimaryButton>
            </div>
          ) : tab === "near" && !verified ? (
            <div className="rounded-[18px] border border-brown bg-brown-soft p-5 dark:bg-[#13263F]">
              <p className="font-bold">Get verified to see listings near you</p>
              <p className="mt-1.5 text-sm text-neutral-600 dark:text-neutral-300">Verification shows your area, then nearby items appear here.</p>
              <Link to="/verify" className="mt-4 inline-block"><PrimaryButton>Get verified</PrimaryButton></Link>
            </div>
          ) : (() => {
            const feed = tab === "near" ? nearYou : tab === "boosted" ? boostedFeed : forYou;
            if (feed.length === 0) {
              return tab === "boosted" ? (
                <EmptyState title="No boosted items yet" body="Boosted items will show here. Boost yours from ₦500." action={<Link to="/plans"><PrimaryButton>Plans &amp; Boost</PrimaryButton></Link>} />
              ) : tab === "near" ? (
                <EmptyState title="Nothing listed near you yet" body="No listings near you among the newest items yet. Be the first seller in your area." action={<Link to="/sell"><PrimaryButton>Post your first item</PrimaryButton></Link>} />
              ) : (
                <EmptyState title="No items yet — be the first to sell" body="Post your first item and buyers will see it here." action={<Link to="/sell"><PrimaryButton>Sell an item</PrimaryButton></Link>} />
              );
            }
            return (
              <>
                <div className="grid grid-cols-2 gap-[18px]">
                  {feed.slice(0, tab === "boosted" ? 200 : 60).map((l, i) => (
                    <ListingCard key={l.id} index={i} listing={l} saved={savedIds.has(l.id)} onToggleSave={toggleSave} />
                  ))}
                </div>
                {listings.length >= 60 ? (
                  <p className="mt-4 text-sm text-neutral-500">Showing the newest 60 listings — search to see more.</p>
                ) : null}
              </>
            );
          })()}
        </div>
      </div>
    </div>
  );
}


import { useEffect, useState } from "react";
import { Link, useNavigate } from "react-router-dom";
import { CATEGORIES, UNIVERSITY_NAMES, universityState } from "../lib/data";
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
import { fetchActiveListingsChecked, fetchBoostedListingsChecked, sortListings, visibleTo } from "../lib/listings";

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

  useEffect(() => {
    if (!user) return;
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
  }, [user]);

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
      fetchBoostedListingsChecked(60).catch(() => ({ rows: [], failed: true })),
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
  // Milestone 20 (APP-16): "Just dropped" must not repeat the
  // near-you items above it — the same listing used to show twice
  // on one screen.
  const nearYouIds = new Set(nearYou.map((l) => l.id));
  const justDropped = sortListings(visible.filter((l) => !nearYouIds.has(l.id)));

  return (
    <div className="space-y-8">
      {user &&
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
      <section className="pt-2">
        <h1 className="text-3xl font-bold leading-tight sm:text-4xl">
          Buy and sell safely with verified sellers.
        </h1>
        <p className="mt-2 text-neutral-500">
          Across Nigeria and around the world. Your money stays on hold until you
          meet, inspect and approve.
        </p>
        <form
          className="mt-4 flex gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            const q = (new FormData(e.target).get("q") || "").toString().trim().slice(0, 200);
            navigate(`/search?q=${encodeURIComponent(q)}`);
          }}
        >
          <input
            name="q"
            maxLength={200}
            placeholder="Search items, e.g. calculator"
            className="min-h-11 w-full rounded-full border border-neutral-300 bg-white px-4 py-2.5 text-base focus:border-brown focus:shadow-[0_0_0_3px_rgb(125_80_39/0.18)] dark:border-neutral-700 dark:bg-black sm:text-sm"
          />
          <button className="pressable rounded-full bg-brown px-5 py-2.5 text-sm font-semibold text-white">
            Search
          </button>
        </form>
      </section>
      </Reveal>

      <Reveal>
      <section>
        <h2 className="text-lg font-bold">How PulseMarket keeps you safe</h2>
        <div className="mt-3 grid grid-cols-1 gap-3 sm:grid-cols-3">
          <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
            <p className="text-sm font-bold">1. Money on hold</p>
            <p className="mt-1 text-sm text-neutral-500">
              The buyer pays into hold. The seller never touches it until the
              buyer confirms.
            </p>
          </div>
          <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
            <p className="text-sm font-bold">2. Meet + inspect</p>
            <p className="mt-1 text-sm text-neutral-500">
              Meet at a safe spot, scan the seller code, check the item with
              photo and video.
            </p>
          </div>
          <div className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
            <p className="text-sm font-bold">3. Released</p>
            <p className="mt-1 text-sm text-neutral-500">
              Money releases to the seller after the buyer confirms delivery — or automatically
              48 hours after delivery.
            </p>
          </div>
        </div>
      </section>
      </Reveal>

      <Reveal>
      <section>
        <h2 className="text-lg font-bold">Trending</h2>
        <div className="mt-3 flex flex-wrap gap-2">
          {CATEGORIES.map((c) => (
            <Link
              key={c}
              to={`/search?category=${encodeURIComponent(c)}`}
              className="rounded-full border border-neutral-300 px-3 py-1.5 text-sm dark:border-neutral-700"
            >
              {c}
            </Link>
          ))}
        </div>
      </section>
      </Reveal>

      <Reveal>
      <section>
        <h2 className="text-lg font-bold">Near you{myState ? ` — ${myState}` : ""}</h2>
        <div className="mt-3">
          {loadingListings ? (
            <p className="text-sm text-neutral-500">Loading listings…</p>
          ) : loadFailed ? (
            <div className="space-y-2">
              <p className="text-sm text-neutral-500">
                Could not load listings — check your connection and try again.
              </p>
              <PrimaryButton
                onClick={() => {
                  setLoadFailed(false);
                  setLoadingListings(true);
                  setRetryTick((t) => t + 1);
                }}
              >
                Try again
              </PrimaryButton>
            </div>
          ) : nearYou.length === 0 ? (
            // No state is known yet (verification has no university)
            // — "nothing near you" would be a lie, because the page
            // has no idea where "near you" is.
            myState ? (
              <EmptyState
                title="Nothing listed near you yet"
                // Morning deep check 2026-12-01 (m39): only the 60
                // newest listings are fetched, so "nothing near you"
                // only means nothing near you among those — say so
                // instead of claiming the campus is empty.
                body="No listings near you among the newest items yet. Be the first seller on your campus — post your first item and students nearby will see it here."
                action={
                  <Link to="/sell">
                    <PrimaryButton>Post your first item</PrimaryButton>
                  </Link>
                }
              />
            ) : (
              // Night deep check 2026-11-28: ordinary (Milestone 25)
              // users have no university and never will — telling
              // them to wait for one is wrong. They get the area line.
              // Morning deep check 2026-12-01 (m40): while the
              // verification prop has not arrived yet (null), do not
              // claim the university "is not set" — that line only
              // shows once verification has loaded and has no
              // university.
              <p className="text-sm text-neutral-500">
                {verification?.accountType === "ordinary"
                  ? "Listings near you will appear here once items are listed in your area."
                  : verification
                    ? "Listings near you will appear here once your university is set."
                    : // Night deep check 2026-12-01: App.jsx already
                      // passes the signed-in user — a signed-in
                      // student whose verification has not loaded
                      // yet must not be told to "Sign in".
                      user
                      ? "Get verified to see listings near you."
                      : "Sign in and get verified to see listings near you."}
              </p>
            )
          ) : (
            <div className="grid grid-cols-2 gap-3">
              {nearYou.slice(0, 6).map((l) => (
                <ListingCard key={l.id} listing={l} />
              ))}
            </div>
          )}
        </div>
      </section>
      </Reveal>

      <Reveal>
      <section>
        <h2 className="text-lg font-bold">Just dropped</h2>
        <div className="mt-3">
          {loadingListings ? (
            <p className="text-sm text-neutral-500">Loading listings…</p>
          ) : loadFailed ? (
            <div className="space-y-2">
              <p className="text-sm text-neutral-500">
                Could not load listings — check your connection and try again.
              </p>
              <PrimaryButton
                onClick={() => {
                  setLoadFailed(false);
                  setLoadingListings(true);
                  setRetryTick((t) => t + 1);
                }}
              >
                Try again
              </PrimaryButton>
            </div>
          ) : justDropped.length === 0 ? (
            // The "Get verified" line used to show to everyone,
            // including students already approved — only offer it
            // to someone who is not approved yet.
            <EmptyState
              title="Fresh listings land here"
              body={
                verification?.status === "approved"
                  ? "No listings among the newest items yet. Post the item yourself and students across Nigeria will see it here."
                  : "No listings among the newest items yet. Get verified so you can buy and sell the moment items appear."
              }
              action={
                verification?.status === "approved" ? (
                  <Link to="/sell">
                    <PrimaryButton>Sell an item</PrimaryButton>
                  </Link>
                ) : (
                  <Link to="/verify">
                    <PrimaryButton>Get verified</PrimaryButton>
                  </Link>
                )
              }
            />
          ) : (
            <div className="grid grid-cols-2 gap-3">
              {justDropped.slice(0, 6).map((l) => (
                <ListingCard key={l.id} listing={l} />
              ))}
            </div>
          )}
          {/* Night deep check 2026-12-06: the feed only ever loads
              60 rows — older listings past that line were invisible
              with no sign they existed. Say so, so a student looking
              for an older item knows to search instead of assuming
              it is gone. */}
          {listings.length >= 60 ? (
            <p className="mt-3 text-sm text-neutral-500">
              Showing the newest 60 listings — search to see more.
            </p>
          ) : null}
        </div>
      </section>
      </Reveal>

      <Reveal>
      <section>
        <h2 className="text-lg font-bold">Universities on PulseMarket</h2>
        <div className="mt-3 flex flex-wrap gap-2">
          {UNIVERSITY_NAMES.slice(0, 12).map((u) => (
            <span
              key={u}
              className="rounded-full bg-neutral-100 px-3 py-1.5 text-sm dark:bg-neutral-900"
            >
              {u}
            </span>
          ))}
          <span className="rounded-full bg-brown-soft px-3 py-1.5 text-sm font-semibold text-brown-dark">
            + more across Nigeria
          </span>
        </div>
      </section>
      </Reveal>
    </div>
  );
}


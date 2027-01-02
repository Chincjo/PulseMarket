import { useRef, useState } from "react";
import { Link } from "react-router-dom";
import { formatMoney } from "../lib/fees";
import { displaySellerLabel, isBoosted } from "../lib/listings";
import { trustTier } from "../lib/ideas";
import ShareButton from "./ShareButton";
import { getSettings } from "../lib/store";

export function BoostedBadge() {
  return (
    <span className="inline-block rounded-full bg-brown px-2.5 py-1 text-xs font-bold text-white">
      Boosted
    </span>
  );
}

// Fix 9 (Richard, 2026-12-13): normal-size card, photo on top,
// Boosted badge on the photo, save = bookmark button on the photo
// top-right (dark circle outline / brown filled when saved), title,
// seller/state/condition description, brown price. Save wiring is
// optional: pages that pass saved + onToggleSave get the button
// (Home, wired to the watchlist); other pages render as before.
export function ListingCard({ listing, saved, onToggleSave, index = 0 }) {
  const ref = useRef(null);
  const [pop, setPop] = useState(0);
  const lowData = getSettings().lowData === true;
  const [showPhoto, setShowPhoto] = useState(!lowData);
  // 3D tilt follows finger/mouse (Richard, 2026-12-13). Device
  // orientation skipped: iOS needs a permission prompt for it.
  const tilt = (e) => {
    const el = ref.current; if (!el) return;
    if (lowData || window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    const r = el.getBoundingClientRect();
    const x = (e.clientX - r.left) / r.width - 0.5, y = (e.clientY - r.top) / r.height - 0.5;
    el.style.transform = `perspective(650px) rotateY(${x * 16}deg) rotateX(${-y * 16}deg) scale(1.03)`;
  };
  const untilt = () => { if (ref.current) ref.current.style.transform = ""; };
  const country = listing.country || "Nigeria";
  const currency = listing.currency || "NGN";
  const desc = [
    listing.seller_handle ? `@${listing.seller_handle}${listing.seller_verified === true ? " ✓" : ""}`
      : listing.seller_label ? `${displaySellerLabel(listing.seller_label)}${listing.seller_verified === true ? " ✓" : ""}` : null,
    listing.state || country,
    listing.condition,
  ]
    .filter(Boolean)
    .join(" · ");
  return (
    <div ref={ref} onPointerMove={tilt} onPointerDown={tilt} onPointerLeave={untilt} onPointerUp={untilt}
      style={{ animationDelay: `${Math.min(index, 8) * 70}ms` }}
      className="fx-card relative overflow-hidden rounded-[20px] border border-neutral-200 bg-white shadow-[0_10px_28px_rgb(0_0_0/0.10)] dark:border-neutral-800 dark:bg-neutral-950">
      <Link to={`/listing/${listing.id}`} className="pressable block">
        {listing.photos?.[0] && showPhoto ? (
          <img
            src={listing.photos[0]}
            alt={listing.title}
            className="fx-photo h-32 w-full object-cover"
            loading="lazy"
            decoding="async"
          />
        ) : listing.photos?.[0] ? (
          <span onClick={(e) => { e.preventDefault(); setShowPhoto(true); }}
            className="flex h-32 w-full items-center justify-center bg-neutral-100 text-sm font-semibold text-brown dark:bg-neutral-900">
            Low-Data: tap to load photo
          </span>
        ) : (
          <div className="flex h-32 items-center justify-center bg-neutral-100 text-sm text-neutral-400 dark:bg-neutral-900">
            No photo yet
          </div>
        )}
        <div className="p-3.5">
          <p className="truncate text-sm font-semibold">{listing.title}</p>
          <p className="mt-1 truncate text-[13px] text-neutral-500">{desc}</p>
          {[listing.category, listing.condition].filter(Boolean).length ? <p className="mix-spec mt-0.5">{[listing.category, listing.condition, listing.state || country].filter(Boolean).join(" · ")}</p> : null}
          <p key={pop} className={`mt-2.5 font-extrabold text-brown-dark dark:text-brown-soft ${pop ? "fx-pop" : ""}`}>
            {formatMoney(listing.price, currency)}
          </p>
          <p className="mt-1 text-xs leading-snug text-neutral-500">
            {/* 2027-01-02: meetup cash has no fee and no held money —
                the old line claimed 6% + held on every card. */}
            {(listing.delivery_methods || []).includes("meetup") && (listing.delivery_methods || []).includes("shipping") ? (
              <>Cash face to face, <span className="font-bold text-brown-dark dark:text-brown-soft">no fee</span> · shipping: buyer fee 6%, held till confirm</>
            ) : (listing.delivery_methods || []).includes("meetup") ? (
              <>Cash face to face, <span className="font-bold text-brown-dark dark:text-brown-soft">no fee</span></>
            ) : (
              <><span className="font-bold text-brown-dark dark:text-brown-soft">Buyer fee 6%</span>, held till confirm</>
            )}
          </p>
          {listing.seller_verified === true && trustTier(listing.seller_sales || 0) ? (
            <span className="mt-1.5 mr-1.5 inline-block rounded-full bg-brown-soft px-2 py-0.5 text-xs font-bold text-brown-dark">
              {trustTier(listing.seller_sales).icon} {trustTier(listing.seller_sales).label}
            </span>
          ) : null}
          <span className="mt-1.5 inline-block rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold text-neutral-600 dark:bg-neutral-900 dark:text-neutral-300">
            {!(listing.delivery_methods || []).includes("shipping")
              ? "Meet in person"
              : listing.ships_to === "nationwide"
              ? country !== "Nigeria"
                ? "Ships worldwide"
                : "Ships nationwide"
              : country !== "Nigeria"
                ? "Same region only"
                : "Same state only"}
          </span>
        </div>
      </Link>
      {isBoosted(listing) ? (
        <span className="absolute left-2.5 top-2.5">
          <BoostedBadge />
        </span>
      ) : null}
      <ShareButton listing={listing} tier={listing.seller_verified === true ? trustTier(listing.seller_sales || 0) : null} variant="icon" />
      {onToggleSave ? (
        <button key={pop}
          type="button"
          aria-label={saved ? "Remove from saved items" : "Save item"}
          aria-pressed={!!saved}
          onClick={() => { setPop((n) => n + 1); onToggleSave(listing); }}
          className={`pressable absolute right-2.5 top-2.5 z-[2] ${pop ? "fx-pop" : ""}  flex h-[38px] w-[38px] items-center justify-center rounded-full ${
            saved ? "bg-brown" : "bg-black/55"
          }`}
        >
          <svg
            width="18"
            height="18"
            viewBox="0 0 24 24"
            fill={saved ? "#fff" : "none"}
            stroke="#fff"
            strokeWidth="2"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="M6 3h12v18l-6-4-6 4z" />
          </svg>
        </button>
      ) : null}
    </div>
  );
}

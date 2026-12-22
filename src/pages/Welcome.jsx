// Welcome page — the FIRST thing anyone sees. It stands completely on its
// own: no bottom navigation, no home page, no Sell button. Joining or
// signing in takes the student to the separate sign-up / sign-in pages, and
// only after the account is created AND student verification is submitted
// does the home page and the rest of the app unlock.
//
// Layout refresh (2026-12-20, Dola's layout ideas, Richard's colours):
// hero badge + navy-coral gradient wash, bold gradient headline, the 3
// escrow steps as one connected flow, a trust strip, cleaner CTA
// hierarchy. Presentational only — every word, link and the
// "accounts switching on" notice below are unchanged. Theme stays
// black/white/grey + warm brown #0B3C6D. No green, no campus framing.
import { Link } from "react-router-dom";
import { CopySupportEmail, GhostButton, Logo, PrimaryButton } from "../components/ui";
import { useAuth } from "../lib/auth";

const SAFETY = [
  { title: "Money on hold", body: "The buyer pays into hold. It releases after the buyer confirms, or automatically 48 hours after delivery." },
  { title: "Meet + inspect", body: "Meet at a safe spot, scan the seller code, check the item with photo and video." },
  { title: "Released", body: "Money releases to the seller after approval — or automatically after 48 hours." },
];

const TRUST = ["Verified people", "16+ only", "Worldwide"];

export default function Welcome() {
  const { configured } = useAuth();
  return (
    <div className="relative flex min-h-svh flex-col items-center overflow-hidden px-6 py-10 text-center">
      {/* Navy-coral gradient wash behind the hero (light + dark). */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-x-0 top-0 h-80 bg-[linear-gradient(180deg,#E8EFF7_0%,#F4F6F9_55%,transparent_100%)] dark:bg-[linear-gradient(180deg,#13263F_0%,#0F172A_55%,transparent_100%)]"
      />

      <div className="relative flex w-full max-w-sm flex-col items-center">
        <Logo size={72} />

        {/* Hero badge */}
        <p className="mt-5 inline-flex items-center gap-2 rounded-full border border-[#D9E0E8] bg-white/80 px-3.5 py-1.5 text-xs font-semibold text-brown-dark shadow-[0_2px_10px_rgb(11_60_109/0.08)] dark:border-neutral-800 dark:bg-neutral-900/80 dark:text-[#FFD2C4]">
          <span aria-hidden="true" className="h-2 w-2 rounded-full bg-brown" />
          Money held until you confirm
        </p>

        <h1 className="mt-4 text-4xl font-extrabold tracking-tight">
          Pulse
          <span className="bg-[linear-gradient(120deg,#FF6B4A,#0B3C6D_55%,#072A4D)] bg-clip-text text-transparent dark:bg-[linear-gradient(120deg,#FFD2C4,#FF6B4A_55%,#FF6B4A)]">
            Market
          </span>
        </h1>
        <p className="mt-3 max-w-sm text-neutral-500">
          Buy and sell safely with verified people around the world.
          People 16+ only — students and ordinary users.
        </p>

        {/* The 3 escrow steps as one connected flow. */}
        <ol className="relative mt-9 w-full space-y-3 text-left">
          <span
            aria-hidden="true"
            className="absolute bottom-6 left-[27px] top-6 w-px bg-[linear-gradient(180deg,#FFD2C4,#0B3C6D,#FFD2C4)] dark:bg-[linear-gradient(180deg,#13263F,#FF6B4A,#13263F)]"
          />
          {SAFETY.map((s, i) => (
            <li
              key={s.title}
              className="relative flex gap-4 rounded-2xl border border-neutral-200 bg-white p-4 shadow-[0_2px_10px_rgb(11_60_109/0.05)] dark:border-neutral-800 dark:bg-neutral-950"
            >
              <span
                aria-hidden="true"
                className="z-10 flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-brown text-xs font-bold text-white shadow-[0_2px_8px_rgb(11_60_109/0.35)]"
              >
                {i + 1}
              </span>
              <span>
                <span className="block font-bold">{s.title}</span>
                <span className="mt-1 block text-sm text-neutral-500">{s.body}</span>
              </span>
            </li>
          ))}
        </ol>

        {/* Trust strip */}
        <p className="mt-6 flex flex-wrap items-center justify-center gap-x-3 gap-y-1 text-xs font-semibold text-neutral-500">
          {TRUST.map((t, i) => (
            <span key={t} className="inline-flex items-center gap-3">
              {i > 0 ? (
                <span aria-hidden="true" className="h-1 w-1 rounded-full bg-brown-mid" />
              ) : null}
              {t}
            </span>
          ))}
        </p>

        {/* CTA hierarchy: one strong primary, quiet secondary. */}
        <div className="mt-7 w-full space-y-2.5">
          <Link to="/signup" className="block">
            <PrimaryButton className="min-h-12 w-full text-base">
              Create student account
            </PrimaryButton>
          </Link>
          <Link to="/signin" className="block">
            <GhostButton className="w-full">
              I already have an account — sign in
            </GhostButton>
          </Link>
        </div>

        {!configured ? (
          <p className="mt-6 w-full rounded-2xl bg-brown-soft p-3 text-sm text-brown-dark">
            Student accounts are being switched on right now — please check back
            shortly.
          </p>
        ) : null}

        <p className="mt-8 text-xs text-neutral-400">
          <CopySupportEmail />
        </p>
      </div>
    </div>
  );
}

// Legal pages (2026-12-16): Privacy, Terms, Copyright — plain
// English, accurate to how the app actually works today. No
// invented company, address or registered agent: contact is the
// existing support email only.
import { Link } from "react-router-dom";
import { CopySupportEmail, LegalLinks } from "../components/ui";

const SUPPORT = "pulsemarketsupport@gmail.com";
const UPDATED = "16 December 2026";

const PAGES = {
  privacy: {
    title: "Privacy Policy",
    intro: "What PulseMarket collects, why, and who can see it. Short version: we collect what the marketplace needs to work, we do not sell your data, and we run no ads, no analytics trackers and no session recording.",
    sections: [
      ["Who can use PulseMarket", "PulseMarket is for people aged 16 or older — students and ordinary (non-student) users. Under-16s cannot create an account, and we do not knowingly collect data from anyone under 16. If you believe an under-16 has an account, email us and we will remove it."],
      ["What we collect", "Account: your email and password (passwords are stored hashed by our auth provider, never in plain text). Sign-up (students): full name, university, age, level, university ID/reg number and department — age and reg number are private and never shown publicly. Verification: your name, university and student ID (students) or country (everyone else), a selfie, and student ID photos or an optional government ID photo. Bank details you save in the app or email us for a withdrawal are used only to pay you and are never shown to other users. Marketplace: listings, photos and videos you post, swap offers, comments, ratings, saved items. Orders: items, prices, fees, delivery details you enter, handoff and delivery codes, evidence photos/videos, dispute reports. Chat: messages and offers between buyer and seller. Device: settings you pick (theme, notification choices, low-data mode) stored on your phone and, for notification choices, on your account."],
      ["Chat is not end-to-end encrypted", "Messages are stored on our servers so the PulseMarket team can read the chat when there is a dispute, a scam report or a safety problem. Do not send passwords, bank PINs, OTP codes or ID numbers in chat — we will never ask for them."],
      ["Why we use it", "To verify you are a real person, run listings and orders, hold and release money correctly, deliver items, settle disputes, stop fraud and abuse, and send you the notices described under Email below. Verification photos are used only to check who you are."],
      ["Who processes it for us", "Supabase (accounts, database and file storage), Vercel (hosting the app), and Cloudflare Turnstile (the “verify you are human” check on sign-in and sign-up — Cloudflare sees your IP address and browser signals for that check only). Like any website, our hosting and database providers also see your IP address when your phone connects. If you choose “Continue with Google”, Google handles that sign-in. We use no Google Fonts, no advertising trackers, no analytics scripts and no session-replay/keystroke recording. Fonts are your phone's own system fonts."],
      ["What other users see", "Your public listings, photos, ratings and the name/university or country shown on your profile. Your email, ID photos, selfie, delivery details and chat are not public. A buyer/seller sees the delivery details needed for their own order."],
      ["Email", "Transactional email (account confirmation, password reset, receipts, order and dispute notices) is part of running your account and cannot be switched off while you have one. Optional email (for example listing-expiry reminders that mention boosts or plans) always says how to stop it: reply “unsubscribe”, or turn off Boost notifications in Settings > Notifications. We do not send marketing newsletters."],
      ["Keeping and deleting data", "We keep account, order and dispute records while your account is open and for as long as needed to settle money, disputes and legal claims. Settings > Privacy & data > Clear my data wipes PulseMarket data from your phone. To delete your account and server data, email support from your account email; some records (for example completed-order and dispute history) may be kept where the law or an open dispute requires it."],
      ["Your choices", "You can ask us what data we hold about you, ask for a correction, or ask for deletion, by emailing support. Notification choices live in Settings. Location is never taken from your IP address; the app only uses location you type or pick yourself."],
      ["Children and safety reports", "Accounts found to belong to someone under 16, or used for scams or abuse, can be suspended and their data kept as evidence for the team and, where needed, the authorities."],
    ],
  },
  terms: {
    title: "Terms of Use",
    intro: "The rules for buying, selling and swapping on PulseMarket. By creating an account you agree to these terms and the Privacy Policy.",
    sections: [
      ["People 16+", "You must be 16 or older, whether you join as a student or as an ordinary user, and legally able to buy and sell where you live. Under-16s cannot join. One person, one account. Verification must be your own real details and photos — fake ID, another person's selfie or a second account to dodge a ban ends the account."],
      ["What PulseMarket is", "PulseMarket connects verified buyers and sellers and holds payment until the buyer confirms. PulseMarket is not the seller of listed items. The seller is responsible for the item being real, theirs to sell, and as described."],
      ["Fees, shown openly", "Listing is free. Cash paid face-to-face has no PulseMarket fee. When money is held through the app, the buyer pays a 6% service fee on the item price (for example ₦300 on a ₦5,000 item); the seller keeps the full item price. Shipping is shown as one amount at checkout (includes handling) before you pay — no hidden charges."],
      ["How held money works", "Pay only into the PulseMarket account shown in the app, never directly to a seller for a shipped item. Payment is confirmed by the team by hand (manual hold) until automated payments launch. Money stays held until the buyer inspects and confirms, or 48 hours after delivery, then it releases to the seller. For GIG shipped orders PulseMarket pays GIG directly and the seller receives the item price on release; on other couriers the seller can receive half the carrier cost after shipping proof is approved, and the rest with the release after delivery. Your exact buyer address and phone are not shown to the seller on GIG orders. Cash meetups: inspect first, then pay the seller in person using the handoff code."],
      ["Disputes and returns", "If the item is wrong, damaged or never arrives, open a dispute in the app before confirming. Money freezes while the team reviews chat, evidence and delivery records, and the team decides: release, partial release, or refund with return. If the seller is at fault, the seller pays return shipping. Disputes are decided by the team, never automatically."],
      ["Plans and boosts — no auto-renew", "Boosts (₦500 for 7 days) and plans (2 months ₦1,500 up to 1 year ₦6,000) are one-off prepaid purchases, paid by hand and switched on by the team after payment is confirmed. Nothing auto-renews and no card is charged: when a boost or plan ends, it simply ends unless you choose and pay again. A new plan bought while one is active starts after the current one ends. If we fail to switch on a paid boost or plan, tell support and we will switch it on or refund that payment. Boosts/plans already used are not refunded because an item did not sell. New verified students may get a welcome bonus (grace no-service-fee days and/or one free 7-day boost): one per verified student, no cash value, removed for fake or duplicate accounts."],
      ["Listing rules", "List only items you own and may legally sell. Photos and videos must show the real item and its real condition, including damage. No stolen goods, weapons, drugs, fake documents, exam answers for sale, or anything illegal. No phone numbers or outside links in listings — chat inside the app so there is a record if something goes wrong. Listings expire after 30 days (longer on a plan) and can be renewed free."],
      ["Chat and conduct", "Be honest, meet in safe public places, and never pay outside the app for shipped items. No harassment, threats, scams, or asking for OTPs, PINs or passwords. Chat is not end-to-end encrypted; the team can read it to settle disputes and stop abuse."],
      ["Copyright", "Only post photos, videos and text you own or have permission to use. See the Copyright page for how to report copied content and how repeat infringers are handled."],
      ["Suspension and ending", "We can hide listings, freeze orders and suspend accounts that break these terms, fail verification, or put other users' money at risk. You can stop using PulseMarket at any time; open orders and disputes must finish first so nobody's money is stranded."],
      ["Limits", "PulseMarket works hard to keep money and people safe, but we cannot guarantee every seller, buyer or carrier. Our responsibility for a held order is limited to the money held for that order and the fees paid on it. Nothing here removes rights you have under the law where you live."],
      ["Changes", "If these terms change in a way that affects your money or data, we will say so in the app before the change applies to new orders."],
    ],
  },
  copyright: {
    title: "Copyright & Takedown",
    intro: "PulseMarket respects other people's photos, videos, designs and text. Sellers must only post content they own or have permission to use.",
    sections: [
      ["Report copied content", `Email ${SUPPORT} with the subject “Copyright takedown” and include: (1) your name and contact email, (2) what work of yours was copied, with a link or copy of the original, (3) the PulseMarket listing link or screenshot showing the copy, (4) a statement that you believe in good faith the use is not authorised by you, your agent or the law, and (5) a statement that the information is accurate and you are the owner or authorised to act for the owner. A typed name at the end counts as your signature.`],
      ["What happens next", "We review every report, remove or hide content that appears to infringe, and tell the seller why. Urgent or clear cases (for example your own product photos reused by another seller) are acted on first. We may ask for more proof before removing a listing."],
      ["If your listing was removed by mistake", `Email ${SUPPORT} with the subject “Copyright counter-notice”: identify the removed listing, explain why you own the content or have permission, and give your contact details. We will review and restore the listing if the claim does not hold up, unless the reporter takes the matter to court.`],
      ["Repeat infringers", "Accounts that repeatedly post other people's content are suspended or closed. Verification does not protect an account that keeps infringing."],
      ["Your content", "You keep ownership of what you post. By posting, you give PulseMarket permission to show, resize and share your listing photos and videos inside the app and in PulseMarket's own promotion of that listing, until you delete the listing."],
    ],
  },
};

export default function Legal({ kind }) {
  const page = PAGES[kind] || PAGES.terms;
  return (
    <div className="space-y-5 pb-10">
      <div>
        <Link to="/" className="text-sm font-semibold text-brown underline">← PulseMarket</Link>
        <h1 className="mt-2 text-2xl font-bold">{page.title}</h1>
        <p className="mt-1 text-xs text-neutral-500">Last updated {UPDATED}</p>
        <p className="mt-3 text-sm text-neutral-600 dark:text-neutral-300">{page.intro}</p>
      </div>
      {page.sections.map(([h, body]) => (
        <section key={h} className="rounded-2xl border border-neutral-200 p-4 dark:border-neutral-800">
          <h2 className="font-bold">{h}</h2>
          <p className="mt-1 text-sm leading-6 text-neutral-600 dark:text-neutral-300">{body}</p>
        </section>
      ))}
      <div className="rounded-2xl bg-brown-soft p-4 text-sm text-brown-dark">
        <p className="font-bold">Questions?</p>
        <p className="mt-1">Contact the PulseMarket team — we reply from this address only.</p>
        <p className="mt-2"><CopySupportEmail /></p>
      </div>
      <LegalLinks />
    </div>
  );
}

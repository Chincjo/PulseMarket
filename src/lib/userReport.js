// Milestone 61 — /admin Export user report (owner only, server-gated
// by pm_is_owner() in milestone-61.sql). For police/court cases or
// the user's own dispute only.
import { supabase } from "./supabase";

const NOT_ON = "Export user report is not switched on yet — milestone-61 has not run.";

async function rpc(name, args) {
  if (!supabase) throw new Error("Supabase is not configured.");
  const { data, error } = await Promise.race([supabase.rpc(name, args),
    new Promise((_, rej) => setTimeout(() => rej(new Error("Network is slow — please try again.")), 15000))]); // 2026-12-29: hung RPC spun forever
  if (error) {
    if (/function|does not exist|schema cache/i.test(error.message || "")) throw new Error(NOT_ON);
    throw new Error(error.message || "Export failed.");
  }
  return data;
}

export const searchUsersForReport = (query) =>
  rpc("admin_search_users", { p_query: query || "" });

export const exportUserReport = (userId) =>
  rpc("export_user_report", { p_user_id: userId });

const line = (label, value) => `${label}: ${value ?? "—"}`;
const when = (iso) => (iso ? new Date(iso).toLocaleString("en-NG") : "—");

export function reportToText(r) {
  const p = r.profile || {};
  const v = p.verification || {};
  const out = [
    "PulseMarket — User report",
    line("Generated", when(r.generated_at)),
    "Share only for a police/court case or this user's own dispute.",
    "",
    "PROFILE",
    line("Name", v.full_name), line("Email", p.email), line("Phone", p.phone),
    line("User ID", p.id), line("Joined", when(p.joined_at)),
    line("Last sign-in", when(p.last_sign_in_at)),
    line("Verification", v.status), line("Account type", v.account_type),
    line("University", v.university), line("Student ID", v.student_id),
    line("Student email", v.student_email), line("Country", v.country),
    "",
  ];
  const section = (title, rows, fmt) => {
    out.push(`${title} (${rows?.length || 0})`);
    (rows || []).forEach((row) => out.push(`- ${fmt(row)}`));
    out.push("");
  };
  section("LISTINGS", r.listings, (l) =>
    `${l.title} · ${l.price} ${l.currency || "NGN"} · ${l.status} · ${when(l.created_at)} · ${l.id}`);
  const order = (o) =>
    `${o.code} · ${o.status} · total ${o.total} · ${o.payment_method}/${o.delivery_method} · ${when(o.created_at)} · buyer ${o.buyer_id} seller ${o.seller_id}`;
  section("ORDERS AS BUYER", r.orders_as_buyer, order);
  section("ORDERS AS SELLER", r.orders_as_seller, order);
  section("SWAP OFFERS", r.swap_offers, (s) =>
    `${s.offer_type} ${s.offer_title || s.money_amount || ""} · ${s.status} · top-up ${s.top_up_amount ?? 0} · ${when(s.created_at)}`);
  section("DISPUTES", r.disputes, (d) =>
    `${d.ticket_id} · ${d.category} · ${d.status} · ${d.explanation} · ${when(d.created_at)}`);
  section("CONVERSATIONS", r.conversations, (c) =>
    `${c.listing_title} · buyer ${c.buyer_id} seller ${c.seller_id} · ${when(c.created_at)} · ${c.id}`);
  section("MESSAGES (first 500 — report is capped, not complete)", r.messages, (m) =>
    `[${when(m.created_at)}] ${m.sender_id}: ${m.body || m.kind}`);
  out.push(line("Notifications count", r.notifications_count), "");
  section("BOOST PURCHASES", r.boost_purchases, (b) =>
    `${b.tier} · ${b.status} · listing ${b.listing_id} · ${when(b.created_at)}`);
  section("SELLER PLANS", r.seller_plans, (s) =>
    `${s.plan_months} months · ${s.amount} · ${s.status} · ${when(s.created_at)}`);
  section("WALLET LEDGER", r.wallet_ledger, (w) =>
    `${w.kind}/${w.bucket} ${w.amount} · ${w.note || ""} · ${when(w.created_at)}`);
  return out.join("\n");
}

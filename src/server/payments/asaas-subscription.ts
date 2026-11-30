import "server-only";
import type { SupabaseClient } from "@supabase/supabase-js";
import { z } from "zod";
import { AsaasClient, AsaasError, isAsaasHostedUrl } from "./asaas-client";
import { asaasEnvironment } from "./asaas-security";

/**
 * Monthly plan (mensalidade) of a restaurant, billed by the Menzu Asaas account (no subaccount, no split).
 * The plan changes only when Asaas confirms a payment; the database applies the existing grace and
 * suspension rules afterwards.
 */
export type SubscriptionPaymentStatus = "pending" | "approved" | "rejected" | "refunded" | "cancelled";

/** Asaas charge status → subscription payment status. Unknown never counts as paid. */
export function subscriptionPaymentStatus(status: string): SubscriptionPaymentStatus {
  switch (status) {
    case "RECEIVED":
    case "CONFIRMED":
    case "RECEIVED_IN_CASH":
      return "approved";
    case "OVERDUE":
      return "rejected";
    // Refund or chargeback in any phase ends the plan at once (the database revokes the access).
    case "REFUNDED":
    case "REFUND_IN_PROGRESS":
    case "CHARGEBACK_REQUESTED":
    case "CHARGEBACK_DISPUTE":
    case "AWAITING_CHARGEBACK_REVERSAL":
      return "refunded";
    case "DELETED":
      return "cancelled";
    default:
      return "pending";
  }
}

/** The Menzu account, which bills the plans. Null when not configured. */
export function menzuAsaasClient(): AsaasClient | null {
  const key = process.env.ASAAS_API_KEY?.trim();
  return key ? new AsaasClient(key, asaasEnvironment()) : null;
}

/** Applies a subscription charge read from Asaas. Returns what the database did. */
export async function applySubscriptionCharge(
  db: SupabaseClient,
  charge: { id: string; status: string; value: number; subscription: string },
  eventId: string,
): Promise<string> {
  const { data, error } = await db.rpc("apply_asaas_subscription_payment", {
    p_provider_subscription_id: charge.subscription,
    p_provider_payment_id: charge.id,
    p_status: subscriptionPaymentStatus(charge.status),
    p_amount_cents: Math.round(charge.value * 100),
    p_event_id: eventId,
    p_raw: { id: charge.id, status: charge.status, value: charge.value },
  });
  if (error) throw new Error("SUBSCRIPTION_APPLY_FAILED");
  return String(data);
}

/** True when Asaas no longer bills this subscription (deleted, inactivated or expired). */
export function subscriptionEnded(remote: { status: string; deleted?: boolean | null }): boolean {
  return Boolean(remote.deleted) || remote.status !== "ACTIVE";
}

/** Records that the subscription ended at Asaas. The plan stays until the paid period ends. */
export async function applySubscriptionEnded(db: SupabaseClient, subscription: string): Promise<string> {
  const { data, error } = await db.rpc("apply_asaas_subscription_ended", { p_provider_subscription_id: subscription, p_reason: "asaas_inactive" });
  if (error) throw new Error("SUBSCRIPTION_APPLY_FAILED");
  return String(data);
}

/** Gives up retrying a cancellation after this many failures (it stays recorded for support). */
const MAX_CANCEL_ATTEMPTS = 20;

/**
 * Sends the queued cancellations to Asaas (owner cancelled, plan replaced). Deleting stops future charges;
 * a subscription Asaas no longer knows (404) is already gone. Failures are retried on the next run.
 */
export async function processSubscriptionCancellations(db: SupabaseClient, client: AsaasClient | null): Promise<{ done: number; failed: number }> {
  const summary = { done: 0, failed: 0 };
  if (!client) return summary;
  const { data, error } = await db.from("asaas_subscription_cancellations").select("provider_subscription_id,attempts,refund_payment_id,refunded_at")
    .is("done_at", null).lt("attempts", MAX_CANCEL_ATTEMPTS).order("requested_at", { ascending: true }).limit(20);
  if (error) throw new Error("SUBSCRIPTION_STORAGE_UNAVAILABLE");
  for (const row of data ?? []) {
    let patch: Record<string, unknown> = {};
    try {
      // Refund first (7-day cancellation): the subscription is only removed once the money is on its way back.
      if (row.refund_payment_id && !row.refunded_at) {
        await client.refundPayment(row.refund_payment_id);
        patch.refunded_at = new Date().toISOString();
      }
      try {
        await client.deleteSubscription(row.provider_subscription_id);
      } catch (e) {
        if (!(e instanceof AsaasError && e.status === 404)) throw e;
      }
      patch = { ...patch, done_at: new Date().toISOString(), last_error: null };
    } catch (e) {
      patch = { ...patch, attempts: row.attempts + 1, last_error: e instanceof AsaasError ? `${e.code}:${e.status ?? ""}` : "UNKNOWN" };
    }
    const { error: e } = await db.from("asaas_subscription_cancellations").update(patch).eq("provider_subscription_id", row.provider_subscription_id);
    if (e) throw new Error("SUBSCRIPTION_STORAGE_UNAVAILABLE");
    if (patch.done_at) summary.done++; else summary.failed++;
  }
  return summary;
}

/**
 * Safety net for plans: asks Asaas about the charges of every Asaas subscription (also the ones still
 * waiting for their first payment) and applies new states. Repeated runs change nothing.
 */
export async function sweepAsaasSubscriptions(db: SupabaseClient, client: AsaasClient | null): Promise<{ applied: number; failed: number }> {
  const summary = { applied: 0, failed: 0 };
  if (!client) return summary;
  const { data, error } = await db.from("restaurant_subscriptions")
    .select("provider_subscription_id,pending_provider_subscription_id,provider")
    .or("provider.eq.asaas,pending_provider_subscription_id.not.is.null").limit(200);
  if (error) throw new Error("SUBSCRIPTION_STORAGE_UNAVAILABLE");
  const env = asaasEnvironment();
  for (const row of data ?? []) {
    const ids = [row.pending_provider_subscription_id, row.provider === "asaas" ? row.provider_subscription_id : null]
      .filter((id): id is string => typeof id === "string" && id.length > 0);
    for (const subscription of new Set(ids)) {
      try {
        const { data: charges } = await client.listSubscriptionPayments(subscription);
        for (const charge of charges) {
          const result = await applySubscriptionCharge(db, { ...charge, subscription }, `${env}:subsweep:${charge.id}:${charge.status}`);
          if (result !== "duplicate" && result !== "unknown_subscription") summary.applied++;
        }
        // The plan in use: if Asaas stopped billing it and the webhook was lost, end it here too.
        if (row.provider === "asaas" && subscription === row.provider_subscription_id && client.getSubscription) {
          const remote = await client.getSubscription(subscription);
          if (subscriptionEnded(remote) && (await applySubscriptionEnded(db, subscription)) === "cancelled") summary.applied++;
        }
      } catch {
        summary.failed++;
      }
    }
  }
  return summary;
}

/** Latest open invoice of a subscription, to send the owner to Asaas' payment page. */
export async function openInvoiceUrl(client: AsaasClient, subscription: string): Promise<string | null> {
  const { data } = await client.listSubscriptionPayments(z.string().min(1).parse(subscription));
  const open = data.find((charge) => charge.status === "PENDING" || charge.status === "OVERDUE");
  return open?.invoiceUrl && isAsaasHostedUrl(open.invoiceUrl) ? open.invoiceUrl : null;
}

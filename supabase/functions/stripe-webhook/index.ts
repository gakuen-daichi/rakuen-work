// stripe-webhook
// Stripe イベントを受けて payment_records / profiles を更新する。
//
// 冪等性 (本番化パック §3-3):
// - 署名検証必須。検証できないリクエストは 400。
// - イベント ID を stripe_events (006) に主キーで記録し、再送は重複として
//   即 200 を返して終了する (二重処理しない)。
// - 状態遷移は前方のみ (canTransitionPayment + 006 の DB ガードで二重担保)。
// - 金額の正は契約スナップショット (= payment_records の保存金額)。
//   webhook の金額と食い違う場合は自動で進めず、stripe_events を failed にし、
//   管理者がいれば admin_logs にアラートを残す。
//
// 対応イベント:
//   checkout.session.completed / checkout.session.async_payment_succeeded
//   payment_intent.succeeded / payment_intent.payment_failed
//   checkout.session.expired
//   charge.refunded (全額=refunded / 一部=partially_refunded)
//   account.updated (Connect 口座の状態を profiles へ同期)
//   payout.paid / payout.failed (プラットフォーム口座の入金。記録のみ)
//
// 注意: この関数は JWT 検証を無効化してデプロイすること
// (supabase functions deploy stripe-webhook --no-verify-jwt)。
// 認証は Stripe 署名検証が担う。

import Stripe from "npm:stripe@17.7.0";
import type { SupabaseClient } from "npm:@supabase/supabase-js@2";
import {
  canTransitionPayment,
  paymentMode,
  stripeWebhookSecret,
  supabaseAdmin,
} from "../_shared/payment.ts";

/** 署名検証。PAYMENT_MODE のシークレットを優先し、ダメならもう一方も試す。 */
function constructEvent(rawBody: string, signature: string): Stripe.Event {
  const mode = paymentMode();
  const modes = mode === "test" ? ["test", "live"] : ["live", "test"];
  let lastError: unknown = null;
  for (const m of modes) {
    try {
      const secret = stripeWebhookSecret(m as "test" | "live");
      return Stripe.webhooks.constructEvent(rawBody, signature, secret);
    } catch (err) {
      lastError = err;
    }
  }
  throw lastError instanceof Error ? lastError : new Error("signature verification failed");
}

async function markEvent(
  admin: SupabaseClient,
  eventId: string,
  status: "processed" | "ignored" | "failed",
  patch: Record<string, unknown> = {},
): Promise<void> {
  await admin
    .from("stripe_events")
    .update({ status, processed_at: new Date().toISOString(), ...patch })
    .eq("id", eventId);
}

async function alertAdmin(
  admin: SupabaseClient,
  action: string,
  targetId: string,
  detail: Record<string, unknown>,
): Promise<void> {
  const { data } = await admin
    .from("profiles")
    .select("id")
    .eq("role", "admin")
    .limit(1)
    .maybeSingle();
  if (!data) return; // 管理者がいなければ stripe_events 側の記録のみ
  await admin.from("admin_logs").insert({
    admin_id: data.id,
    action,
    target_type: "payment_records",
    target_id: targetId,
    detail,
  });
}

/** payment_records を前方遷移のみで更新する。遷移できなければ false。 */
async function advancePayment(
  admin: SupabaseClient,
  payment: Record<string, unknown>,
  to: string,
  patch: Record<string, unknown>,
  eventId: string,
): Promise<boolean> {
  const from = String(payment["status"] ?? "");
  if (!canTransitionPayment(from, to)) return false;
  const { error } = await admin
    .from("payment_records")
    .update({ ...patch, status: to, provider_event_id: eventId })
    .eq("id", payment["id"] as string)
    .eq("status", from); // 同時更新対策: 読んだ時点の状態のときだけ進める
  if (error) throw new Error(`payment_records update failed: ${error.message}`);
  return true;
}

async function findPayment(
  admin: SupabaseClient,
  column: string,
  value: string,
): Promise<Record<string, unknown> | null> {
  const { data, error } = await admin
    .from("payment_records")
    .select("*")
    .eq(column, value)
    .maybeSingle();
  if (error) throw new Error(`payment_records lookup failed: ${error.message}`);
  return (data as Record<string, unknown> | null) ?? null;
}

/** 決済完了系イベントの共通処理 (金額検証つき) */
async function handlePaid(
  admin: SupabaseClient,
  event: Stripe.Event,
  payment: Record<string, unknown>,
  paidAmount: number | null,
  paymentIntentId: string | null,
  chargeId: string | null,
): Promise<"processed" | "ignored" | "failed"> {
  const expected = Number(payment["total_amount"] ?? NaN);
  if (paidAmount !== null && paidAmount !== expected) {
    await markEvent(admin, event.id, "failed", {
      error: `amount mismatch: expected ${expected}, got ${paidAmount}`,
      related_payment_id: payment["id"],
      related_contract_id: payment["contract_id"],
    });
    await alertAdmin(admin, "stripe_amount_mismatch", String(payment["id"]), {
      event_id: event.id,
      expected,
      got: paidAmount,
    });
    return "failed";
  }
  const patch: Record<string, unknown> = { paid_at: new Date().toISOString() };
  if (paymentIntentId) {
    patch["stripe_payment_intent_id"] = paymentIntentId;
    patch["provider_payment_id"] = paymentIntentId;
  }
  if (chargeId) patch["stripe_charge_id"] = chargeId;
  const moved = await advancePayment(admin, payment, "captured", patch, event.id);
  if (!moved) {
    // 既に captured 以降なら ID 列だけ補完して processed 扱い
    const fill: Record<string, unknown> = {};
    if (paymentIntentId && !payment["stripe_payment_intent_id"]) {
      fill["stripe_payment_intent_id"] = paymentIntentId;
      fill["provider_payment_id"] = paymentIntentId;
    }
    if (chargeId && !payment["stripe_charge_id"]) fill["stripe_charge_id"] = chargeId;
    if (Object.keys(fill).length > 0) {
      await admin.from("payment_records").update(fill).eq("id", payment["id"] as string);
    }
    return "processed";
  }
  return "processed";
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
  const signature = req.headers.get("stripe-signature");
  if (!signature) return new Response("missing stripe-signature", { status: 400 });

  const rawBody = await req.text();
  let event: Stripe.Event;
  try {
    event = constructEvent(rawBody, signature);
  } catch (err) {
    console.error("webhook signature verification failed", err);
    return new Response("signature verification failed", { status: 400 });
  }

  const admin = supabaseAdmin();

  // 冪等性: イベント ID を先に記録する。主キー競合 = 再送 → 200 で終了。
  const obj = event.data.object as unknown as Record<string, unknown>;
  const { error: insErr } = await admin.from("stripe_events").insert({
    id: event.id,
    type: event.type,
    livemode: event.livemode,
    status: "received",
  });
  if (insErr) {
    if ((insErr as { code?: string }).code === "23505") {
      return new Response(JSON.stringify({ received: true, duplicate: true }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    console.error("stripe_events insert failed", insErr);
    return new Response("event log failed", { status: 500 });
  }

  try {
    let result: "processed" | "ignored" | "failed" = "ignored";

    switch (event.type) {
      case "checkout.session.completed":
      case "checkout.session.async_payment_succeeded": {
        const session = event.data.object as Stripe.Checkout.Session;
        const payment = await findPayment(admin, "stripe_checkout_session_id", session.id);
        if (!payment) {
          result = "ignored";
          break;
        }
        const piId = typeof session.payment_intent === "string"
          ? session.payment_intent
          : session.payment_intent?.id ?? null;
        result = await handlePaid(
          admin,
          event,
          payment,
          session.amount_total ?? null,
          piId,
          null,
        );
        break;
      }

      case "payment_intent.succeeded": {
        const pi = event.data.object as Stripe.PaymentIntent;
        const payment =
          (await findPayment(admin, "stripe_payment_intent_id", pi.id)) ??
          (pi.metadata?.["payment_record_id"]
            ? await findPayment(admin, "id", pi.metadata["payment_record_id"])
            : null);
        if (!payment) {
          result = "ignored";
          break;
        }
        const chargeId = typeof pi.latest_charge === "string"
          ? pi.latest_charge
          : pi.latest_charge?.id ?? null;
        result = await handlePaid(admin, event, payment, pi.amount_received ?? pi.amount, pi.id, chargeId);
        break;
      }

      case "payment_intent.payment_failed": {
        const pi = event.data.object as Stripe.PaymentIntent;
        const payment =
          (await findPayment(admin, "stripe_payment_intent_id", pi.id)) ??
          (pi.metadata?.["payment_record_id"]
            ? await findPayment(admin, "id", pi.metadata["payment_record_id"])
            : null);
        if (!payment) {
          result = "ignored";
          break;
        }
        const moved = await advancePayment(admin, payment, "failed", {}, event.id);
        result = moved ? "processed" : "ignored";
        break;
      }

      case "checkout.session.expired": {
        const session = event.data.object as Stripe.Checkout.Session;
        const payment = await findPayment(admin, "stripe_checkout_session_id", session.id);
        if (!payment) {
          result = "ignored";
          break;
        }
        const moved = await advancePayment(admin, payment, "failed", {}, event.id);
        result = moved ? "processed" : "ignored";
        break;
      }

      case "charge.refunded": {
        const charge = event.data.object as Stripe.Charge;
        const payment = await findPayment(admin, "stripe_charge_id", charge.id) ??
          (charge.payment_intent
            ? await findPayment(
              admin,
              "stripe_payment_intent_id",
              typeof charge.payment_intent === "string"
                ? charge.payment_intent
                : charge.payment_intent.id,
            )
            : null);
        if (!payment) {
          result = "ignored";
          break;
        }
        const isFull = charge.amount_refunded >= charge.amount;
        const to = isFull ? "refunded" : "partially_refunded";
        const patch: Record<string, unknown> = {};
        if (isFull) patch["refunded_at"] = new Date().toISOString();
        const moved = await advancePayment(admin, payment, to, patch, event.id);
        result = moved ? "processed" : "ignored";
        break;
      }

      case "account.updated": {
        const account = event.data.object as Stripe.Account;
        const { data: profile } = await admin
          .from("profiles")
          .select("id")
          .eq("stripe_account_id", account.id)
          .maybeSingle();
        if (!profile) {
          result = "ignored";
          break;
        }
        const { error } = await admin
          .from("profiles")
          .update({
            stripe_details_submitted: account.details_submitted ?? false,
            stripe_charges_enabled: account.charges_enabled ?? false,
            stripe_payouts_enabled: account.payouts_enabled ?? false,
            stripe_requirements: {
              currently_due: account.requirements?.currently_due ?? [],
              past_due: account.requirements?.past_due ?? [],
              eventually_due: account.requirements?.eventually_due ?? [],
              disabled_reason: account.requirements?.disabled_reason ?? null,
            },
            stripe_status_synced_at: new Date().toISOString(),
          })
          .eq("id", profile.id);
        if (error) throw new Error(`profiles update failed: ${error.message}`);
        result = "processed";
        break;
      }

      case "payout.paid":
      case "payout.failed": {
        // プラットフォーム口座への入金イベント。現状は記録のみ
        // (作業者への送金は destination charge で決済時に行われる)。
        result = "processed";
        break;
      }

      default:
        result = "ignored";
    }

    if (result !== "failed") {
      await markEvent(admin, event.id, result, {
        related_payment_id: (obj["payment_record_id"] as string) ?? undefined,
      });
    }
    return new Response(JSON.stringify({ received: true, result }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  } catch (err) {
    console.error("webhook handling failed", err);
    await markEvent(admin, event.id, "failed", {
      error: err instanceof Error ? err.message : String(err),
    });
    // 処理系の一時エラーは Stripe に再送させるため 500 を返す
    return new Response("handler error", { status: 500 });
  }
});

// create-refund
// 依頼主本人または管理者による Stripe 返金。
//
// 仕様 (既存モック決済のルールと整合):
// - 返金できるのは「報酬確定前」のみ。作業完了の確定 (依頼主確認 or
//   自動確認の期限経過) が済んだ契約は返金不可。
// - 未解決の異議申立てがある契約は返金不可 (まず異議を解決する)。
// - 対象レコードは provider='stripe' かつ status が authorized / captured。
// - destination charge の返金のため reverse_transfer=true とし、
//   refund_application_fee=true で手数料分も含めて巻き戻す。
// - 冪等キー: "stripe-refund-{payment_record_id}" (再送で二重返金しない)。
// - payment_records の状態はここでは変更しない。charge.refunded webhook で
//   refunded / partially_refunded に確定する (webhook が状態の正)。
//
// リクエスト: POST { payment_record_id: string }
// レスポンス: { refund_id, status, payment_record_id, is_test }

import {
  authedUserId,
  corsHeaders,
  errorResponse,
  hasOpenDispute,
  HttpError,
  isRewardConfirmed,
  jsonResponse,
  paymentMode,
  stripeClient,
  supabaseAdmin,
} from "../_shared/payment.ts";

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return jsonResponse({ error: "method not allowed" }, 405);

  try {
    const mode = paymentMode();
    const userId = await authedUserId(req);
    const body = await req.json().catch(() => ({}));
    const paymentRecordId = typeof body.payment_record_id === "string"
      ? body.payment_record_id
      : "";
    if (!paymentRecordId) throw new HttpError(400, "payment_record_id is required");

    const admin = supabaseAdmin();

    const { data: caller, error: callerErr } = await admin
      .from("profiles")
      .select("id, role")
      .eq("id", userId)
      .maybeSingle();
    if (callerErr) throw new Error(`caller load failed: ${callerErr.message}`);
    if (!caller) throw new HttpError(404, "caller profile not found");
    const isAdmin = caller.role === "admin";

    const { data: payment, error: payErr } = await admin
      .from("payment_records")
      .select("*")
      .eq("id", paymentRecordId)
      .maybeSingle();
    if (payErr) throw new Error(`payment load failed: ${payErr.message}`);
    if (!payment) throw new HttpError(404, "payment record not found");
    if (payment.provider !== "stripe") {
      throw new HttpError(409, "payment is not a Stripe payment (mock payments use the app-side flow)");
    }
    if (!isAdmin && payment.payer_id !== userId) {
      throw new HttpError(403, "only the payer or an admin can refund");
    }
    if (!["authorized", "captured"].includes(payment.status as string)) {
      throw new HttpError(409, `payment cannot be refunded (status: ${payment.status})`);
    }
    if (await isRewardConfirmed(admin, payment.contract_id as string)) {
      throw new HttpError(409, "reward is already confirmed; refund is not allowed");
    }
    if (await hasOpenDispute(admin, payment.contract_id as string)) {
      throw new HttpError(409, "contract has an open dispute; resolve it before refunding");
    }
    if (payment.stripe_refund_id) {
      return jsonResponse({
        refund_id: payment.stripe_refund_id,
        status: "already_requested",
        payment_record_id: payment.id,
        is_test: payment.is_test,
      });
    }

    const paymentIntentId = (payment.stripe_payment_intent_id as string | null) ??
      (typeof payment.provider_payment_id === "string" &&
          (payment.provider_payment_id as string).startsWith("pi_")
        ? (payment.provider_payment_id as string)
        : null);
    if (!paymentIntentId) {
      throw new HttpError(422, "payment has no PaymentIntent yet (checkout not completed)");
    }

    const stripe = stripeClient(mode);
    const refund = await stripe.refunds.create(
      {
        payment_intent: paymentIntentId,
        reverse_transfer: true,
        refund_application_fee: true,
        metadata: {
          contract_id: payment.contract_id as string,
          payment_record_id: payment.id as string,
        },
      },
      { idempotencyKey: `stripe-refund-${payment.id}` },
    );

    const { error: updErr } = await admin
      .from("payment_records")
      .update({
        stripe_refund_id: refund.id,
        stripe_metadata: {
          ...(payment.stripe_metadata as Record<string, unknown> ?? {}),
          refund_status: refund.status,
        },
      })
      .eq("id", payment.id);
    if (updErr) throw new Error(`payment_records update failed: ${updErr.message}`);

    if (isAdmin) {
      await admin.from("admin_logs").insert({
        admin_id: userId,
        action: "stripe_refund_created",
        target_type: "payment_records",
        target_id: payment.id as string,
        detail: { refund_id: refund.id, amount: payment.total_amount },
      });
    }

    return jsonResponse({
      refund_id: refund.id,
      status: refund.status,
      payment_record_id: payment.id,
      is_test: payment.is_test,
      note: "payment_records status is finalized by the charge.refunded webhook",
    });
  } catch (err) {
    return errorResponse(err);
  }
});

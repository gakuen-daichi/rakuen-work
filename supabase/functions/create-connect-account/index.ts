// create-connect-account
// 作業者向け Stripe Connect Express オンボーディング。
//
// 動作:
// - 対象作業者の profiles.stripe_account_id が無ければ Express アカウントを
//   作成し、ID だけを DB に保存する (口座情報は Stripe 側で保持し、自社 DB
//   には保存しない)。作成の冪等キー: "connect-acct-{profile_id}"。
// - アカウントがある場合は状態 (details_submitted / charges_enabled /
//   payouts_enabled / requirements) を取得して profiles へ同期する。
// - オンボーディング用 Account Link (本人確認・口座登録画面) を発行して返す。
//   リンクは短命なので、画面側は必要になるたびに本関数を呼ぶ。
//
// 権限: 作業者本人 (role='worker') は自分のみ。管理者は worker_id 指定で
// 任意の作業者分を発行できる。
//
// リクエスト: POST { worker_id?: string, sync_only?: boolean }
// レスポンス: { account_id, onboarding_url (sync_only 時は null),
//               details_submitted, charges_enabled, payouts_enabled, is_test }

import {
  appBaseUrl,
  authedUserId,
  corsHeaders,
  errorResponse,
  HttpError,
  jsonResponse,
  paymentMode,
  stripeClient,
  supabaseAdmin,
} from "../_shared/payment.ts";
import type Stripe from "npm:stripe@17.7.0";

function accountFlags(account: Stripe.Account) {
  return {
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
  };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return jsonResponse({ error: "method not allowed" }, 405);

  try {
    const mode = paymentMode();
    const userId = await authedUserId(req);
    const body = await req.json().catch(() => ({}));
    const requestedWorkerId = typeof body.worker_id === "string" ? body.worker_id : null;
    const syncOnly = body.sync_only === true;

    const admin = supabaseAdmin();
    const { data: caller, error: callerErr } = await admin
      .from("profiles")
      .select("id, role")
      .eq("id", userId)
      .maybeSingle();
    if (callerErr) throw new Error(`caller load failed: ${callerErr.message}`);
    if (!caller) throw new HttpError(404, "caller profile not found");

    const workerId = requestedWorkerId ?? userId;
    if (workerId !== userId && caller.role !== "admin") {
      throw new HttpError(403, "cannot create a Connect account for another user");
    }

    const { data: worker, error: workerErr } = await admin
      .from("profiles")
      .select("id, email, role, stripe_account_id")
      .eq("id", workerId)
      .maybeSingle();
    if (workerErr) throw new Error(`worker load failed: ${workerErr.message}`);
    if (!worker) throw new HttpError(404, "worker profile not found");
    if (worker.role !== "worker") {
      throw new HttpError(422, "Connect accounts are for workers only");
    }

    const stripe = stripeClient(mode);
    let accountId = worker.stripe_account_id as string | null;

    if (!accountId) {
      const account = await stripe.accounts.create(
        {
          type: "express",
          country: "JP",
          email: worker.email as string,
          business_type: "individual",
          capabilities: {
            card_payments: { requested: true },
            transfers: { requested: true },
          },
          metadata: { profile_id: workerId },
        },
        { idempotencyKey: `connect-acct-${workerId}` },
      );
      accountId = account.id;
      const { error: updErr } = await admin
        .from("profiles")
        .update({ stripe_account_id: accountId, ...accountFlags(account) })
        .eq("id", workerId);
      if (updErr) throw new Error(`profiles update failed: ${updErr.message}`);
    }

    // 最新状態を取得して同期する
    const account = await stripe.accounts.retrieve(accountId);
    const flags = accountFlags(account);
    const { error: syncErr } = await admin
      .from("profiles")
      .update(flags)
      .eq("id", workerId);
    if (syncErr) throw new Error(`profiles sync failed: ${syncErr.message}`);

    let onboardingUrl: string | null = null;
    if (!syncOnly) {
      const base = appBaseUrl();
      const link = await stripe.accountLinks.create({
        account: accountId,
        type: "account_onboarding",
        refresh_url: `${base}?connect=refresh`,
        return_url: `${base}?connect=return`,
      });
      onboardingUrl = link.url;
    }

    return jsonResponse({
      account_id: accountId,
      onboarding_url: onboardingUrl,
      details_submitted: flags.stripe_details_submitted,
      charges_enabled: flags.stripe_charges_enabled,
      payouts_enabled: flags.stripe_payouts_enabled,
      is_test: mode === "test",
    });
  } catch (err) {
    return errorResponse(err);
  }
});

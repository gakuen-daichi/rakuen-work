// create-prepayment
// 依頼主の前払い用 Stripe Checkout セッションを作成する。
//
// 設計 (本番化パック §3-1 / §3-2):
// - 呼び出し元は契約の依頼主本人であることを JWT + contracts.client_id で検証。
// - 金額は contracts.terms_snapshot (報酬 + 段階手数料スナップショット) のみから決める。
//   リクエストボディの金額は受け取らない・信用しない。
// - 作業者の Connect 口座への destination charge:
//     合計金額を作業者口座宛にし、application_fee_amount = サービス手数料 とする。
//     → プラットフォーム残高に手数料だけが残り、自社銀行口座で資金を預からない。
// - 冪等性: payment_records.idempotency_key = "stripe-prepay-{contract_id}"
//   (返金後の再前払いは mock と同じく -2, -3… のサフィックス)。
//   Stripe API 呼び出しにも同じキーを Idempotency-Key として渡す。
// - 既に authorized / captured のレコードがあれば新規作成せず既存を返す (二重決済防止)。
// - 状態の確定 (captured 化) は webhook 側で行う。ここでは session 作成まで。
//
// リクエスト: POST { contract_id: string }
// レスポンス: { payment_record_id, checkout_url, session_id, amount_total, is_test, reused }

import {
  appBaseUrl,
  authedUserId,
  corsHeaders,
  errorResponse,
  hasOpenDispute,
  HttpError,
  jsonResponse,
  loadContract,
  paymentMode,
  snapshotAmounts,
  stripeClient,
  supabaseAdmin,
} from "../_shared/payment.ts";

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return jsonResponse({ error: "method not allowed" }, 405);

  try {
    const mode = paymentMode();
    const isTest = mode === "test";
    const userId = await authedUserId(req);
    const body = await req.json().catch(() => ({}));
    const contractId = typeof body.contract_id === "string" ? body.contract_id : "";
    if (!contractId) throw new HttpError(400, "contract_id is required");

    const admin = supabaseAdmin();
    const contract = await loadContract(admin, contractId);

    if (contract.client_id !== userId) {
      throw new HttpError(403, "only the contract client can prepay");
    }
    if (contract.status !== "agreed") {
      throw new HttpError(409, `contract is not agreed (status: ${contract.status})`);
    }
    if (await hasOpenDispute(admin, contractId)) {
      throw new HttpError(409, "contract has an open dispute; prepayment is on hold");
    }

    const amounts = snapshotAmounts(contract);

    // 作業者の Connect 口座 (destination) が必要
    const { data: worker, error: workerErr } = await admin
      .from("profiles")
      .select("id, stripe_account_id, stripe_payouts_enabled")
      .eq("id", contract.worker_id)
      .maybeSingle();
    if (workerErr) throw new Error(`worker load failed: ${workerErr.message}`);
    if (!worker?.stripe_account_id) {
      throw new HttpError(
        422,
        "worker has no Stripe Connect account yet (onboarding required)",
      );
    }

    // 既存レコード確認 (二重決済防止)
    const { data: existingRows, error: existErr } = await admin
      .from("payment_records")
      .select("*")
      .eq("contract_id", contractId)
      .eq("provider", "stripe")
      .order("created_at", { ascending: true });
    if (existErr) throw new Error(`payment_records load failed: ${existErr.message}`);
    const rows = existingRows ?? [];
    const active = rows.find((r) => ["authorized", "captured"].includes(r.status as string));
    if (active) {
      return jsonResponse({
        payment_record_id: active.id,
        checkout_url: null,
        session_id: active.stripe_checkout_session_id ?? null,
        amount_total: active.total_amount,
        is_test: active.is_test,
        reused: true,
        note: "an active payment already exists for this contract",
      });
    }

    // 冪等キー (mock の mockIdempotencyKey と同じサフィックス規則)
    const suffix = rows.length === 0 ? "" : `-${rows.length + 1}`;
    const idempotencyKey = `stripe-prepay-${contractId}${suffix}`;

    // 先に payment_records を作る (unique 競合時は既存を返す)
    const { data: record, error: insErr } = await admin
      .from("payment_records")
      .insert({
        contract_id: contractId,
        payer_id: contract.client_id,
        reward_amount: amounts.reward,
        service_fee: amounts.fee,
        total_amount: amounts.total,
        status: "unpaid",
        provider: "stripe",
        idempotency_key: idempotencyKey,
        is_test: isTest,
        application_fee_amount: amounts.fee,
        destination_account_id: worker.stripe_account_id,
        stripe_metadata: { worker_id: contract.worker_id, mode },
      })
      .select("*")
      .single();
    if (insErr) {
      if ((insErr as { code?: string }).code === "23505") {
        const { data: again } = await admin
          .from("payment_records")
          .select("*")
          .eq("idempotency_key", idempotencyKey)
          .maybeSingle();
        if (again) {
          return jsonResponse({
            payment_record_id: again.id,
            checkout_url: null,
            session_id: again.stripe_checkout_session_id ?? null,
            amount_total: again.total_amount,
            is_test: again.is_test,
            reused: true,
          });
        }
      }
      throw new Error(`payment_records insert failed: ${insErr.message}`);
    }

    // Stripe Checkout セッション作成 (destination charge)
    const stripe = stripeClient(mode);
    const base = appBaseUrl();
    const session = await stripe.checkout.sessions.create(
      {
        mode: "payment",
        currency: "jpy",
        line_items: [
          {
            quantity: 1,
            price_data: {
              currency: "jpy",
              unit_amount: amounts.total,
              product_data: {
                name: "楽縁WORK 案件前払い（報酬＋サービス手数料）",
                description: `報酬 ${amounts.reward}円 + サービス手数料 ${amounts.fee}円`,
              },
            },
          },
        ],
        payment_intent_data: {
          application_fee_amount: amounts.fee,
          transfer_data: { destination: worker.stripe_account_id as string },
          metadata: { contract_id: contractId, payment_record_id: record.id },
        },
        metadata: { contract_id: contractId, payment_record_id: record.id },
        success_url: `${base}?payment=success&contract=${contractId}`,
        cancel_url: `${base}?payment=cancelled&contract=${contractId}`,
      },
      { idempotencyKey },
    );

    const { error: updErr } = await admin
      .from("payment_records")
      .update({
        stripe_checkout_session_id: session.id,
        provider_payment_id: session.id,
        status: "authorized",
      })
      .eq("id", record.id);
    if (updErr) throw new Error(`payment_records update failed: ${updErr.message}`);

    return jsonResponse({
      payment_record_id: record.id,
      checkout_url: session.url,
      session_id: session.id,
      amount_total: amounts.total,
      is_test: isTest,
      reused: false,
    });
  } catch (err) {
    return errorResponse(err);
  }
});

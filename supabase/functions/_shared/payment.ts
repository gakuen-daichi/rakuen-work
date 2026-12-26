// 楽縁WORK Edge Functions 共通モジュール (Stripe 本番決済)
// - 秘密情報はすべて環境変数 (Supabase Secrets) から読む。コードに直書きしない。
// - PAYMENT_MODE=test|live でテスト/ライブを切り替える (本番化パック §3-4)。
//   専用キーがあれば STRIPE_SECRET_KEY_TEST / _LIVE を優先し、
//   無ければ共通の STRIPE_SECRET_KEY を使う。キーの接頭辞 (sk_test_/sk_live_)
//   と PAYMENT_MODE が食い違う場合は安全のためエラーにする。
// - 金額の正は contracts.terms_snapshot (契約時のスナップショット)。
//   クライアントから送られた金額は一切信用しない。

import Stripe from "npm:stripe@17.7.0";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

export type PaymentMode = "test" | "live";

export function paymentMode(): PaymentMode {
  const mode = (Deno.env.get("PAYMENT_MODE") ?? "test").toLowerCase();
  if (mode !== "test" && mode !== "live") {
    throw new Error(`PAYMENT_MODE must be 'test' or 'live' (got: ${mode})`);
  }
  return mode as PaymentMode;
}

function pickSecret(mode: PaymentMode, base: string): string {
  const specific = Deno.env.get(`${base}_${mode.toUpperCase()}`);
  const common = Deno.env.get(base);
  const value = specific ?? common;
  if (!value) {
    throw new Error(`missing secret: ${base}_${mode.toUpperCase()} (or ${base})`);
  }
  return value;
}

export function stripeSecretKey(mode: PaymentMode): string {
  const key = pickSecret(mode, "STRIPE_SECRET_KEY");
  const expectedPrefix = mode === "test" ? "sk_test_" : "sk_live_";
  if (!key.startsWith(expectedPrefix)) {
    throw new Error(
      `STRIPE_SECRET_KEY does not match PAYMENT_MODE=${mode} (expected prefix ${expectedPrefix})`,
    );
  }
  return key;
}

export function stripeWebhookSecret(mode: PaymentMode): string {
  return pickSecret(mode, "STRIPE_WEBHOOK_SECRET");
}

export function stripeClient(mode: PaymentMode = paymentMode()): Stripe {
  return new Stripe(stripeSecretKey(mode), {
    apiVersion: "2025-02-24.acacia",
    httpClient: Stripe.createFetchHttpClient(),
    appInfo: { name: "rakuen-work", version: "1.0.0" },
  });
}

/** service_role クライアント (RLS バイパス)。Edge Functions 内でのみ使う。 */
export function supabaseAdmin(): SupabaseClient {
  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) throw new Error("SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY not set");
  return createClient(url, serviceKey, { auth: { persistSession: false } });
}

/** Authorization ヘッダの Supabase Auth JWT を検証し、ユーザー id を返す。 */
export async function authedUserId(req: Request): Promise<string> {
  const auth = req.headers.get("Authorization") ?? "";
  const token = auth.replace(/^Bearer\s+/i, "");
  if (!token) throw new HttpError(401, "missing Authorization header");
  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !anonKey) throw new Error("SUPABASE_URL / SUPABASE_ANON_KEY not set");
  const client = createClient(url, anonKey, {
    global: { headers: { Authorization: `Bearer ${token}` } },
    auth: { persistSession: false },
  });
  const { data, error } = await client.auth.getUser(token);
  if (error || !data.user) throw new HttpError(401, "invalid access token");
  return data.user.id;
}

export class HttpError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

export const corsHeaders: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

export function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

export function errorResponse(err: unknown): Response {
  if (err instanceof HttpError) return jsonResponse({ error: err.message }, err.status);
  console.error(err);
  return jsonResponse({ error: err instanceof Error ? err.message : "internal error" }, 500);
}

/** サイトのベース URL (Checkout の戻り先・Connect の return/refresh に使う) */
export function appBaseUrl(): string {
  return Deno.env.get("APP_BASE_URL") ?? "https://gakuen-daichi.github.io/rakuen-work/";
}

// ---------- 契約スナップショット (金額の正) ----------

export interface SnapshotAmounts {
  reward: number;
  fee: number;
  total: number;
}

export interface ContractRow {
  id: string;
  application_id: string;
  job_id: string;
  client_id: string;
  worker_id: string;
  status: string;
  terms_snapshot: Record<string, unknown> | null;
}

/**
 * 金額は contracts.terms_snapshot のスナップショットだけから決める。
 * reward_amount / fee_amount / client_total_amount が揃い、合計が一致する
 * ことを検証する。不正・欠落があれば例外 (自動で進めない)。
 */
export function snapshotAmounts(contract: ContractRow): SnapshotAmounts {
  const snap = contract.terms_snapshot ?? {};
  const reward = Number(snap["reward_amount"]);
  const fee = Number(snap["fee_amount"]);
  const total = Number(snap["client_total_amount"]);
  if (!Number.isFinite(reward) || !Number.isFinite(fee) || !Number.isFinite(total)) {
    throw new HttpError(422, "contract snapshot is missing amount fields");
  }
  if (reward < 0 || fee < 0 || total !== reward + fee) {
    throw new HttpError(422, "contract snapshot amounts are inconsistent");
  }
  return { reward, fee, total };
}

export async function loadContract(
  admin: SupabaseClient,
  contractId: string,
): Promise<ContractRow> {
  const { data, error } = await admin
    .from("contracts")
    .select("id, application_id, job_id, client_id, worker_id, status, terms_snapshot")
    .eq("id", contractId)
    .maybeSingle();
  if (error) throw new Error(`contracts load failed: ${error.message}`);
  if (!data) throw new HttpError(404, "contract not found");
  return data as ContractRow;
}

// ---------- 決済状態の前方遷移 (006 の DB ガードと同じルール) ----------

const PAYMENT_TRANSITIONS: Record<string, string[]> = {
  unpaid: ["authorized", "captured", "failed"],
  authorized: ["captured", "failed", "refunded"],
  captured: ["refunded", "partially_refunded"],
  partially_refunded: ["refunded"],
  failed: [],
  refunded: [],
};

export function canTransitionPayment(from: string, to: string): boolean {
  if (from === to) return true;
  return (PAYMENT_TRANSITIONS[from] ?? []).includes(to);
}

/** 報酬が確定済みか (work_reports)。自動確認の期限経過も確定として扱う。 */
export async function isRewardConfirmed(
  admin: SupabaseClient,
  contractId: string,
): Promise<boolean> {
  const { data, error } = await admin
    .from("work_reports")
    .select("status, auto_confirm_at")
    .eq("contract_id", contractId)
    .maybeSingle();
  if (error) throw new Error(`work_reports load failed: ${error.message}`);
  if (!data) return false;
  if (data.status === "confirmed" || data.status === "auto_confirmed") return true;
  if (
    data.status === "completed_reported" &&
    data.auto_confirm_at &&
    new Date(data.auto_confirm_at as string).getTime() <= Date.now()
  ) {
    return true;
  }
  return false;
}

/** 未解決の異議申立てがあるか */
export async function hasOpenDispute(
  admin: SupabaseClient,
  contractId: string,
): Promise<boolean> {
  const { data, error } = await admin
    .from("disputes")
    .select("id")
    .eq("contract_id", contractId)
    .in("status", ["open", "under_review"])
    .limit(1);
  if (error) throw new Error(`disputes load failed: ${error.message}`);
  return (data?.length ?? 0) > 0;
}

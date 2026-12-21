import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-api-key, content-type, x-request-id",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const STATUS: Record<string, number> = {
  unauthorized: 401, rate_limited: 429, not_found: 404, conflict: 409, invalid_request: 400,
};

async function sha256Hex(s: string): Promise<string> {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(buf)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

// Records a payment made elsewhere (Razorpay, UPI, ...) and applies the paid period to the business's licence.
// Called by other apps with an API key (x-api-key header, or Authorization: Bearer <key>), not by signed-in people.
// All rules (validation, duplicates, licence maths, audit) live in the database (app_record_payment).
Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const ip = req.headers.get("cf-connecting-ip") ?? req.headers.get("x-forwarded-for")?.split(",")[0].trim() ?? "unknown";
  const request_id = req.headers.get("x-request-id") ?? crypto.randomUUID();
  const ua = req.headers.get("user-agent");

  try {
    const key = (req.headers.get("x-api-key") ?? (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "")).trim().slice(0, 200);
    const { data: auth, error: authErr } = await admin.rpc("app_authenticate_client", {
      p_key_hash: await sha256Hex(key), p_ip: ip, p_request_id: request_id, p_user_agent: ua,
    });
    if (authErr) throw authErr;
    if (!auth.ok) return json({ error: auth.message, code: auth.code }, STATUS[auth.code] ?? 401);

    let body: any;
    try { body = await req.json(); } catch { return json({ error: "Invalid JSON", code: "invalid_request" }, 400); }

    const num = (v: unknown) => (v === undefined || v === null || v === "" ? null : Number(v));
    const { data, error } = await admin.rpc("app_record_payment", {
      p_client: auth.client_id,
      p_business_id: body.business_id ? String(body.business_id) : null,
      p_business_no: num(body.business_no),
      p_provider: String(body.provider ?? ""),
      p_external_id: String(body.payment_id ?? ""),
      p_amount: num(body.amount),
      p_currency: body.currency ? String(body.currency) : null,
      p_paid_on: body.paid_on ? String(body.paid_on) : null,
      p_period_months: num(body.period_months),
      p_method: body.method ? String(body.method) : null,
      p_note: body.note ? String(body.note) : null,
      p_user_email: body.user_email ? String(body.user_email) : null,
      p_ip: ip, p_request_id: request_id, p_user_agent: ua,
    });
    if (error) {
      // bad types (e.g. a non-numeric amount or a malformed date) surface as database errors; report them as bad input
      if (/invalid input syntax|out of range|value too long/i.test(error.message)) {
        return json({ error: "Invalid value in request", code: "invalid_request" }, 400);
      }
      throw error;
    }
    if (!data.ok) return json({ error: data.message, code: data.code }, STATUS[data.code] ?? 400);
    return json(data, data.duplicate ? 200 : 201);
  } catch (e) {
    await admin.rpc("app_log_event", {
      p_event: "payment.record", p_outcome: "failed", p_reason: "internal_error", p_ip: ip,
      p_user_agent: ua, p_request_id: request_id, p_detail: { message: String((e as any)?.message ?? e) },
    });
    return json({ error: "Something went wrong. Please try again.", code: "internal_error" }, 500);
  }
});

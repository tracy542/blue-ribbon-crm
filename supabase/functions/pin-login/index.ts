// pin-login: signs a person in with their 7-digit agent code and 6-digit PIN.
// In:  { code, pin }   Out: { ok:true, access_token, refresh_token }  or  { ok:false, error:"wrong" | "locked" | "try again", minutes? }
// The database does the checking and the locking (pin_check). This only turns a "yes" into a normal sign-in. No email is sent.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SITE = "https://blue-ribbon-crm.vercel.app";                       // the only website allowed to call this
const headers = { "Access-Control-Allow-Origin": SITE, "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
                  "Access-Control-Allow-Methods": "POST, OPTIONS", "Content-Type": "application/json", "Cache-Control": "no-store" };
const say = (body: unknown) => new Response(JSON.stringify(body), { headers });
const opts = { auth: { persistSession: false, autoRefreshToken: false } };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return new Response("POST only", { status: 405, headers });
  try {
    const { code, pin } = await req.json().catch(() => ({}));
    if (!/^\d{7}$/.test(String(code ?? "")) || !/^\d{6}$/.test(String(pin ?? ""))) return say({ ok: false, error: "wrong" });
    const url = Deno.env.get("SUPABASE_URL")!;
    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, opts);
    const { data: chk, error: e1 } = await admin.rpc("pin_check", { p_code: String(code), p_pin: String(pin) });
    if (e1) throw e1;
    if (!chk.ok) return say({ ok: false, error: chk.error, minutes: chk.minutes });
    // Make a one-time sign-in for that person and use it right here
    const { data: link, error: e2 } = await admin.auth.admin.generateLink({ type: "magiclink", email: chk.email });
    if (e2) throw e2;
    const { data: got, error: e3 } = await createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, opts).auth
      .verifyOtp({ token_hash: link.properties.hashed_token, type: "magiclink" });
    if (e3 || !got.session) throw e3 ?? new Error("no session");
    return say({ ok: true, access_token: got.session.access_token, refresh_token: got.session.refresh_token });
  } catch (e) {
    console.error("pin-login failed:", (e as Error).message);            // shows in the function's logs; never logs the PIN
    return say({ ok: false, error: "try again" });
  }
});

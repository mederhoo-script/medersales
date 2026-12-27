import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function passwordError(value: string) {
  if (value.length < 12) return "Use at least 12 characters.";
  if (!/[a-z]/.test(value)) return "Include a lowercase letter.";
  if (!/[A-Z]/.test(value)) return "Include an uppercase letter.";
  if (!/[0-9]/.test(value)) return "Include a number.";
  if (!/[!@#$%^&*()_+\-=\[\]{};':"\\|<>?,./`~]/.test(value)) return "Include a symbol.";
  return "";
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const url = Deno.env.get("SUPABASE_URL") || "";
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY") || "";
    if (!url || !serviceKey || !anonKey) return json({ error: "Password change service is not configured." }, 503);

    const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in first." }, 401);

    const admin = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    });
    const { data: callerData, error: callerError } = await admin.auth.getUser(token);
    const caller = callerData.user;
    if (callerError || !caller) return json({ error: "Your session has expired. Sign in again." }, 401);
    if (caller.app_metadata?.must_change_password !== true) {
      return json({ error: "This account does not require a temporary password change." }, 409);
    }
    if (!caller.email) return json({ error: "This worker account has no email address. Contact the owner." }, 400);

    const body = await request.json().catch(() => ({}));
    const currentPassword = String(body.currentPassword || "");
    const newPassword = String(body.newPassword || "");
    if (!currentPassword) return json({ error: "Enter the temporary password you used to sign in." }, 400);
    const validation = passwordError(newPassword);
    if (validation) return json({ error: validation }, 400);
    if (currentPassword === newPassword) return json({ error: "Your new password must be different from the temporary password." }, 400);

    const verifier = createClient(url, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    });
    const { data: verified, error: verifyError } = await verifier.auth.signInWithPassword({
      email: caller.email,
      password: currentPassword,
    });
    if (verifyError || verified.user?.id !== caller.id) {
      return json({ error: "The temporary password is incorrect. Enter the password you received from the owner." }, 400);
    }

    const { error: updateError } = await admin.auth.admin.updateUserById(caller.id, {
      password: newPassword,
      app_metadata: {
        ...caller.app_metadata,
        must_change_password: false,
        first_password_changed_at: new Date().toISOString(),
      },
    });
    if (updateError) return json({ error: "Could not update your password. Please try again." }, 500);

    return json({ ok: true, refreshSession: true });
  } catch {
    return json({ error: "Could not complete the first-login password change." }, 500);
  }
});

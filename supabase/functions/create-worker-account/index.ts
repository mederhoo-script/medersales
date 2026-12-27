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

function randomPassword() {
  const groups = [
    "ABCDEFGHJKLMNPQRSTUVWXYZ",
    "abcdefghijkmnopqrstuvwxyz",
    "23456789",
    "!@#$%_-+=",
  ];
  const pick = (chars: string) => {
    const value = new Uint32Array(1);
    crypto.getRandomValues(value);
    return chars[value[0] % chars.length];
  };
  const all = groups.join("");
  const chars = groups.map(pick);
  while (chars.length < 20) chars.push(pick(all));
  for (let i = chars.length - 1; i > 0; i--) {
    const value = new Uint32Array(1);
    crypto.getRandomValues(value);
    const j = value[0] % (i + 1);
    [chars[i], chars[j]] = [chars[j], chars[i]];
  }
  return chars.join("");
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const url = Deno.env.get("SUPABASE_URL") || "";
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
    if (!url || !serviceKey) return json({ error: "Worker account service is not configured." }, 503);

    const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in as the business owner first." }, 401);

    const admin = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    });
    const { data: callerData, error: callerError } = await admin.auth.getUser(token);
    const caller = callerData.user;
    if (callerError || !caller) return json({ error: "Your session has expired. Sign in again." }, 401);
    if (caller.app_metadata?.must_change_password === true) return json({ error: "Change your temporary password before managing worker accounts." }, 403);

    const body = await request.json().catch(() => ({}));
    const businessId = String(body.businessId || "");
    const name = String(body.name || "").trim().replace(/\s+/g, " ");
    const email = String(body.email || "").trim().toLowerCase();
    const role = String(body.role || "");
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(businessId)) {
      return json({ error: "Select a valid business." }, 400);
    }
    if (name.length < 2 || name.length > 80) return json({ error: "Enter the worker's full name." }, 400);
    if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json({ error: "Enter a valid worker email address." }, 400);

    const allowedRoles = ["admin", "manager", "sales_manager", "salesperson", "inventory_manager", "cashier", "viewer"];
    if (!allowedRoles.includes(role)) return json({ error: "Choose a valid worker role." }, 400);

    const { data: business, error: businessError } = await admin
      .from("businesses")
      .select("id,owner_user_id")
      .eq("id", businessId)
      .maybeSingle();
    if (businessError || !business) return json({ error: "Business not found." }, 404);

    const { data: callerMembership } = await admin
      .from("business_memberships")
      .select("role,status")
      .eq("business_id", businessId)
      .eq("user_id", caller.id)
      .maybeSingle();

    const isOwner = business.owner_user_id === caller.id;
    const isAdmin = callerMembership?.status === "active" && callerMembership.role === "admin";
    if (!isOwner && !isAdmin) return json({ error: "Only the business owner or an active admin can create worker accounts." }, 403);
    if (role === "admin" && !isOwner) return json({ error: "Only the business owner can create another admin." }, 403);

    const temporaryPassword = randomPassword();
    const { data: created, error: createError } = await admin.auth.admin.createUser({
      email,
      password: temporaryPassword,
      email_confirm: true,
      user_metadata: { full_name: name, display_name: name },
      app_metadata: {
        must_change_password: true,
        created_by: caller.id,
        created_for_business: businessId,
      },
    });
    if (createError || !created.user) {
      const duplicate = /already|registered|exists/i.test(createError?.message || "");
      return json({ error: duplicate ? "An account already exists for this email. Use the invitation workflow for an existing account." : "Could not create this worker account." }, duplicate ? 409 : 400);
    }

    const { error: membershipError } = await admin.from("business_memberships").insert({
      business_id: businessId,
      user_id: created.user.id,
      role,
      status: "active",
      member_email: email,
    });

    if (membershipError) {
      await admin.auth.admin.deleteUser(created.user.id);
      return json({ error: "The account was created but could not be linked to this store. No worker account was kept; please try again." }, 500);
    }

    return json({
      ok: true,
      worker: { id: created.user.id, name, email, role },
      temporaryPassword,
      mustChangePasswordOnFirstLogin: true,
    });
  } catch {
    return json({ error: "Could not create the worker account. Please try again." }, 500);
  }
});

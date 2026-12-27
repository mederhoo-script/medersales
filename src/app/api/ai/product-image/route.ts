import { createClient } from "@supabase/supabase-js";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const MODEL = process.env.GEMINI_MODEL || "gemini-3.8-flash";
const ALLOWED_IMAGE_TYPES = new Set(["image/jpeg", "image/png", "image/webp", "image/avif"]);
const ALLOWED_UNITS = new Set(["piece", "kg", "g", "litre", "ml", "pack", "carton", "bottle", "bag", "box", "set"]);

function json(data: unknown, status = 200) {
  return Response.json(data, { status, headers: { "Cache-Control": "no-store" } });
}

async function finishUsage(db: any, requestId: string | null, status: "succeeded" | "failed", errorCode?: string) {
  if (!db || !requestId) return;
  try {
    await db.rpc("finish_ai_image_request", { p_request_id: requestId, p_status: status, p_error_code: errorCode || null });
  } catch {
    // Usage completion must never hide the original AI result or error.
  }
}

function cleanText(value: unknown, max = 180): string | null {
  if (typeof value !== "string") return null;
  const cleaned = value.trim().replace(/\s+/g, " ");
  return cleaned ? cleaned.slice(0, max) : null;
}

export async function POST(request: Request) {
  let db: any = null;
  let usageRequestId: string | null = null;
  try {
    const authorization = request.headers.get("authorization");
    const accessToken = authorization?.match(/^Bearer\s+(.+)$/i)?.[1];
    if (!accessToken) return json({ error: "Sign in before using image recognition." }, 401);

    const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
    const publishableKey = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
    if (!supabaseUrl || !publishableKey) {
      return json({ error: "MederSales connection is not configured." }, 503);
    }

    const form = await request.formData();
    const image = form.get("image");
    const businessId = String(form.get("businessId") || "");
    const mode = String(form.get("mode") || "");
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(businessId)) {
      return json({ error: "Select a valid store." }, 400);
    }
    if (mode !== "stock" && mode !== "sale") {
      return json({ error: "Choose product stocking or product matching." }, 400);
    }
    if (!image || typeof image === "string" || !("arrayBuffer" in image)) {
      return json({ error: "Choose a product photo first." }, 400);
    }
    if (!ALLOWED_IMAGE_TYPES.has(image.type)) {
      return json({ error: "Use a JPG, PNG, WebP or AVIF image." }, 400);
    }
    if (image.size < 1 || image.size > 4 * 1024 * 1024) {
      return json({ error: "Product photos must be 4 MB or smaller." }, 400);
    }

    db = createClient(supabaseUrl, publishableKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      global: { headers: { Authorization: `Bearer ${accessToken}` } },
    });
    const { data: userResult, error: authError } = await db.auth.getUser(accessToken);
    if (authError || !userResult.user) return json({ error: "Your session has expired. Sign in again." }, 401);
    if (userResult.user.app_metadata?.must_change_password === true) return json({ error: "Change your temporary password before using MederSales AI." }, 403);

    const { data: membership, error: membershipError } = await db
      .from("business_memberships")
      .select("role")
      .eq("business_id", businessId)
      .eq("user_id", userResult.user.id)
      .eq("status", "active")
      .maybeSingle();
    if (membershipError || !membership) return json({ error: "You do not have access to this store." }, 403);

    const inventoryRoles = ["owner", "admin", "manager", "inventory_manager"];
    const salesRoles = ["owner", "admin", "manager", "sales_manager", "salesperson", "cashier"];
    if (mode === "stock" && !inventoryRoles.includes(membership.role)) {
      return json({ error: "You do not have permission to add inventory." }, 403);
    }
    if (mode === "sale" && !salesRoles.includes(membership.role)) {
      return json({ error: "You do not have permission to record sales." }, 403);
    }

    const geminiApiKey = process.env.GEMINI_API_KEY;
    if (!geminiApiKey) {
      return json({ error: "Free-first AI is not connected yet. Add a Gemini API key from Google AI Studio to enable product-photo recognition." }, 503);
    }

    const { data: usage, error: usageError } = await db.rpc("reserve_ai_image_request", {
      p_business_id: businessId,
      p_mode: mode,
      p_image_size_bytes: image.size,
      p_model_id: MODEL,
    });
    if (usageError || !usage?.request_id) {
      const message = usageError?.message || "AI image request could not be reserved.";
      const status = /limit/i.test(message) ? 429 : /permission|access|password|sign in/i.test(message) ? 403 : 400;
      return json({ error: message }, status);
    }
    usageRequestId = String(usage.request_id);

    const imageBase64 = Buffer.from(await image.arrayBuffer()).toString("base64");
    let prompt: string;
    let products: Array<{
      id: string;
      name: string;
      barcode: string | null;
      sku: string | null;
      selling_price: number;
      stock_quantity: number;
      unit: string;
      category: string | null;
      brand: string | null;
    }> = [];

    if (mode === "stock") {
      prompt = `You are MederSales product catalog assistant. Examine the supplied retail product photo and return JSON only. Identify only details that are visible or strongly supported by the packaging. Do not invent a barcode, brand, size, variant, category or product name. If uncertain, use null and list that field in uncertain_fields. Never estimate purchase price, selling price or stock quantity. The owner will enter all prices and quantities manually. Use one of these units when clear: piece, kg, g, litre, ml, pack, carton, bottle, bag, box, set; otherwise use piece. Return this exact shape: {"product_name":string|null,"brand":string|null,"category":string|null,"variant":string|null,"unit":string,"barcode":string|null,"confidence":number,"visual_description":string,"uncertain_fields":string[]}. Confidence must be between 0 and 1.`;
    } else {
      const { data, error: productsError } = await db
        .from("products_catalog")
        .select("id,name,barcode,sku,selling_price,stock_quantity,unit,category,brand")
        .eq("business_id", businessId)
        .eq("is_active", true)
        .order("name")
        .limit(500);
      if (productsError) return json({ error: "Could not read this store's inventory." }, 400);
      products = (data || []).map((p: any) => ({
        id: String(p.id),
        name: String(p.name),
        barcode: p.barcode || null,
        sku: p.sku || null,
        selling_price: Number(p.selling_price || 0),
        stock_quantity: Number(p.stock_quantity || 0),
        unit: String(p.unit || "piece"),
        category: p.category || null,
        brand: p.brand || null,
      }));
      if (!products.length) return json({ matches: [], identifiedProduct: null, message: "There are no active products in this store yet." });
      const compactCatalog = products.map((p) => ({
        id: p.id, name: p.name, brand: p.brand, category: p.category,
        variant: p.unit, barcode: p.barcode, sku: p.sku,
      }));
      prompt = `You are MederSales visual checkout assistant. Identify the retail product in the image and match it ONLY against the supplied active inventory catalog for this store. Do not create products or invent IDs. Prefer exact brand, packaging, variant and size matches. If there is not a reliable match, return an empty candidates array. Return JSON only in this shape: {"identified_product":string|null,"candidates":[{"product_id":string,"confidence":number,"reason":string}]}. Return at most 5 candidates, confidence from 0 to 1. Never invent a product_id. Never decide a quantity, price, payment or sale. The cashier must confirm a suggested item before it is added to checkout. STORE INVENTORY CATALOG: ${JSON.stringify(compactCatalog)}`;
    }

    const aiResponse = await fetch(
      `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(MODEL)}:generateContent`,
      {
        method: "POST",
        headers: { "Content-Type": "application/json", "x-goog-api-key": geminiApiKey },
        cache: "no-store",
        body: JSON.stringify({
          contents: [{
            role: "user",
            parts: [
              { text: prompt },
              { inline_data: { mime_type: image.type, data: imageBase64 } },
            ],
          }],
          generationConfig: {
            responseMimeType: "application/json",
            temperature: 0.1,
            maxOutputTokens: 900,
          },
        }),
      }
    );
    if (!aiResponse.ok) {
      const providerError = await aiResponse.json().catch(() => ({}));
      const providerCode = aiResponse.status === 429 ? "provider_429" : aiResponse.status === 403 ? "provider_403" : "provider_error";
      await finishUsage(db, usageRequestId, "failed", providerCode);
      if (aiResponse.status === 429) {
        return json({ error: "Google Gemini's free-tier quota is temporarily exhausted. Try again after its quota resets, or continue with manual product entry. MederSales will not switch to a paid AI provider." }, 429);
      }
      if (aiResponse.status === 403) {
        return json({ error: "Google has not enabled Gemini API access for this project, or its free tier is unavailable. Check the project in Google AI Studio. MederSales will not switch to a paid AI provider." }, 503);
      }
      const providerMessage = String(providerError?.error?.message || "");
      return json({ error: providerMessage.toLowerCase().includes("api key")
        ? "The Gemini API key is invalid or not authorized for this model. Check the server-side GEMINI_API_KEY setting."
        : "Image recognition is temporarily unavailable. Please try again or enter the product manually." }, 502);
    }

    const completion = await aiResponse.json();
    const text = Array.isArray(completion?.candidates?.[0]?.content?.parts)
      ? completion.candidates[0].content.parts.map((part: any) => part?.text || "").join("")
      : "";
    if (!text) throw new Error("Gemini returned an empty response.");
    const parsed = JSON.parse(text);

    if (mode === "stock") {
      const unit = cleanText(parsed.unit, 20)?.toLowerCase() || "piece";
      await finishUsage(db, usageRequestId, "succeeded");
      return json({
        suggestion: {
          product_name: cleanText(parsed.product_name),
          brand: cleanText(parsed.brand, 80),
          category: cleanText(parsed.category, 80),
          variant: cleanText(parsed.variant, 80),
          unit: ALLOWED_UNITS.has(unit) ? unit : "piece",
          barcode: cleanText(parsed.barcode, 80),
          confidence: Math.max(0, Math.min(1, Number(parsed.confidence) || 0)),
          visual_description: cleanText(parsed.visual_description, 300),
          uncertain_fields: Array.isArray(parsed.uncertain_fields)
            ? parsed.uncertain_fields.filter((v: unknown) => typeof v === "string").slice(0, 10)
            : [],
        },
      });
    }

    const productMap = new Map(products.map((product) => [product.id, product]));
    const matches = (Array.isArray(parsed.candidates) ? parsed.candidates : [])
      .slice(0, 5)
      .flatMap((candidate: any) => {
        const product = productMap.get(String(candidate.product_id || ""));
        if (!product) return [];
        return [{
          product: { ...product, purchase_price: null, image_url: null },
          confidence: Math.max(0, Math.min(1, Number(candidate.confidence) || 0)),
          reason: cleanText(candidate.reason, 160),
        }];
      });
    await finishUsage(db, usageRequestId, "succeeded");
    return json({ identifiedProduct: cleanText(parsed.identified_product, 180), matches });
  } catch {
    await finishUsage(db, usageRequestId, "failed", "processing_error");
    return json({ error: "Could not process this product photo. Please try another clear image." }, 500);
  }
}

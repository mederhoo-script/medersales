import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawn } from "node:child_process";
import { setTimeout as delay } from "node:timers/promises";
import { chromium, webkit } from "playwright";

const port = Number(process.env.QA_PORT || 3100);
const baseUrl = `http://127.0.0.1:${port}`;
const env = {
  ...process.env,
  NEXT_PUBLIC_SUPABASE_URL: process.env.NEXT_PUBLIC_SUPABASE_URL || "https://qa-project.supabase.co",
  NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY || "sb_publishable_qa_placeholder",
};
const server = spawn(process.execPath, ["node_modules/next/dist/bin/next", "start", "--port", String(port)], {
  cwd: process.cwd(),
  env,
  stdio: "ignore",
});
let browser;

function verifyStaticAssets() {
  const icons = [
    ["public/icons/icon-192.png", 192, 192],
    ["public/icons/icon-512.png", 512, 512],
    ["public/icons/apple-touch-icon.png", 180, 180],
  ];
  for (const [path, width, height] of icons) {
    const png = readFileSync(path);
    assert.equal(png.subarray(0, 8).toString("hex"), "89504e470d0a1a0a", `${path} must be a valid PNG.`);
    assert.equal(png.readUInt32BE(16), width, `${path} must be ${width}px wide.`);
    assert.equal(png.readUInt32BE(20), height, `${path} must be ${height}px high.`);
  }
  const svg = readFileSync("public/icon.svg", "utf8");
  assert.match(svg, /<svg[^>]*viewBox="0 0 512 512"/, "The vector app icon must have a 512px viewBox.");
  assert.match(svg, /<rect/, "The vector app icon must contain visible artwork.");
}

async function verifySecurityHeaders() {
  const response = await fetch(baseUrl);
  assert.equal(response.status, 200);
  const expected = {
    "x-content-type-options": "nosniff",
    "x-frame-options": "DENY",
    "referrer-policy": "strict-origin-when-cross-origin",
  };
  for (const [name, value] of Object.entries(expected)) {
    assert.equal(response.headers.get(name), value, `Missing or incorrect ${name} security header.`);
  }
  assert.match(response.headers.get("strict-transport-security") || "", /max-age=63072000/);
  assert.match(response.headers.get("permissions-policy") || "", /camera=\(self\)/);
}

async function waitForServer() {
  for (let i = 0; i < 60; i += 1) {
    try {
      const response = await fetch(baseUrl);
      if (response.ok) return;
    } catch {}
    await delay(500);
  }
  throw new Error("Next.js server did not become ready.");
}

async function openSale(page) {
  await page.getByRole("button", { name: "Record a sale" }).first().click();
  await page.getByRole("button", { name: "+" }).first().click();
  await page.locator(".profit-total").getByText("Estimated gross profit").waitFor();
  assert.match(await page.locator(".profit-total").innerText(), /500/);
  await page.getByLabel("Amount paid (₦)").fill("500");
  await page.getByRole("button", { name: "Complete sale" }).click();
}

async function openMobileTab(page, tab) {
  const menu = page.locator(".mobile-menu");
  const visible = await menu.isVisible().catch(() => false);
  if (!visible) {
    const diagnostic = await page.evaluate(() => {
      const element = document.querySelector(".mobile-menu");
      return {
        width: window.innerWidth,
        html: element?.outerHTML || null,
        display: element ? getComputedStyle(element).display : null,
        rect: element ? element.getBoundingClientRect().toJSON() : null,
        drawer: Boolean(document.querySelector(".mobile-drawer")),
        appShell: Boolean(document.querySelector(".app-shell")),
        authShell: Boolean(document.querySelector(".auth-shell")),
        topbar: document.querySelector(".topbar")?.outerHTML || null,
        navButtons: [...document.querySelectorAll(".nav-item")].map((item) => item.textContent?.trim()),
        heading: document.querySelector(".page-heading")?.innerText || null,
      };
    });
    throw new Error("Mobile navigation menu is not visible: " + JSON.stringify(diagnostic));
  }
  await menu.click();
  await page.locator(".mobile-drawer").getByRole("button", { name: tab, exact: true }).click();
}

try {
  await waitForServer();
  verifyStaticAssets();
  await verifySecurityHeaders();
  const browserName = process.env.QA_BROWSER || "chromium";
  if (!["chromium", "webkit"].includes(browserName)) throw new Error(`Unsupported QA_BROWSER: ${browserName}`);
  const browserType = browserName === "webkit" ? webkit : chromium;
  browser = await browserType.launch(browserName === "chromium" ? { headless: true, args: ["--no-sandbox"] } : { headless: true });
  const context = await browser.newContext({
    viewport: { width: 390, height: 844 },
    ...(browserName === "chromium" ? { isMobile: true, deviceScaleFactor: 2 } : {}),
    serviceWorkers: browserName === "webkit" ? "block" : "allow",
  });
  if (browserName === "webkit") {
    // Test WebKit's service worker independently. Playwright cannot reliably
    // route mocked cross-origin Supabase fetches through an active WebKit SW.
    const pwaContext = await browser.newContext({
      viewport: { width: 390, height: 844 },
      serviceWorkers: "allow",
    });
    const pwaPage = await pwaContext.newPage();
    await pwaPage.goto(baseUrl, { waitUntil: "load" });
    await pwaPage.waitForFunction(() => Boolean(navigator.serviceWorker?.controller));
    assert.match(await pwaPage.evaluate(() => navigator.serviceWorker.controller.scriptURL), /\/sw\.js$/);
    await pwaContext.setOffline(true);
    const offlinePage = await pwaContext.newPage();
    const offlineResponse = await offlinePage.goto(baseUrl, { waitUntil: "load" });
    assert.equal(offlineResponse?.ok(), true, "The service worker should serve the cached app shell for offline navigation.");
    await offlinePage.getByRole("heading", { name: "Welcome back." }).waitFor({ timeout: 15000 });
    await pwaContext.setOffline(false);
    await pwaContext.close();
  }

  const page = await context.newPage();
  await page.setViewportSize({ width: 390, height: 844 });
  page.setDefaultTimeout(15_000);
  let barcodeLookupUrl = null;
  await context.route("**/api/v2/product/**", async (route) => {
    barcodeLookupUrl = route.request().url();
    await route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({
      status: 1,
      product: { product_name: "QA Tomato Sauce", brands: "QA Brand", quantity: "500 g" },
    }) });
  });

  if (process.env.QA_BROWSER !== "webkit") {
  // Password recovery sends a non-enumerating reset request from the signed-out screen.
  const authContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true });
  const authPage = await authContext.newPage();
  let passwordResetRequest = null;
  let passwordResetUrl = null;
  let signupRequest = null;
  let signupUrl = null;
  await authPage.route(`${env.NEXT_PUBLIC_SUPABASE_URL}/auth/v1/**`, async (route) => {
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type",
      "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
    };
    if (route.request().method() === "OPTIONS") {
      return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    }
    if (route.request().url().includes("/recover")) {
      passwordResetRequest = route.request().postDataJSON();
      passwordResetUrl = route.request().url();
    }
    if (route.request().url().includes("/signup")) {
      signupRequest = route.request().postDataJSON();
      signupUrl = route.request().url();
      return route.fulfill({ status: 200, headers: { ...corsHeaders, "content-type": "application/json" }, body: JSON.stringify({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", aud: "authenticated", role: "authenticated", email: signupRequest.email, app_metadata: { provider: "email", providers: ["email"] }, user_metadata: {}, created_at: new Date().toISOString() }) });
    }
    await route.fulfill({ status: 200, headers: { ...corsHeaders, "content-type": "application/json" }, body: "{}" });
  });
  await authPage.goto(baseUrl, { waitUntil: "load" });
  await authPage.getByRole("heading", { name: "Welcome back." }).waitFor();
  await authPage.locator(".switch-auth").getByRole("button", { name: "Create an account", exact: true }).click();
  await authPage.getByRole("heading", { name: "Start managing smarter." }).waitFor();
  await authPage.getByLabel("Email address").fill("signup-qa@medersales.test");
  await authPage.getByLabel("Password").fill("weak123");
  await authPage.getByRole("button", { name: "Create account" }).click();
  const weakPasswordValidity = await authPage.getByLabel("Password").evaluate((input) => ({ valid: input.validity.valid, tooShort: input.validity.tooShort, minLength: input.minLength }));
  assert.deepEqual(weakPasswordValidity, { valid: false, tooShort: true, minLength: 12 }, "Weak passwords must be rejected by the browser before signup.");
  assert.equal(signupRequest, null, "Weak passwords must be rejected before signup.");
  await authPage.getByLabel("Password").fill("TestPassword123!");
  await authPage.getByRole("button", { name: "Create account" }).click();
  await authPage.getByText(/Check your email to confirm your account/).waitFor();
  assert.equal(signupRequest?.email, "signup-qa@medersales.test");
  assert.equal(new URL(signupUrl).searchParams.get("redirect_to"), baseUrl);
  await authPage.locator(".switch-auth").getByRole("button", { name: "Sign in", exact: true }).click();
  await authPage.getByRole("button", { name: "Forgot password?" }).click();
  await authPage.getByRole("heading", { name: "Reset your password." }).waitFor();
  await authPage.getByLabel("Email address").fill("recovery-qa@medersales.test");
  await authPage.getByRole("button", { name: "Send reset link" }).click();
  await authPage.getByText(/If an account exists for that email/).waitFor();
  assert.equal(passwordResetRequest?.email, "recovery-qa@medersales.test");
  assert.equal(passwordResetRequest?.email, "recovery-qa@medersales.test");
  assert.equal(new URL(passwordResetUrl).searchParams.get("redirect_to"), baseUrl);
  await authContext.close();

  // Exercise the password-recovery callback, password update, and session close.
  const recoveryContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true });
  const recoveryPage = await recoveryContext.newPage();
  const recoveryUserId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  let passwordUpdatePayload = null;
  let passwordUpdateRequests = 0;
  let recoveryLogoutRequests = 0;
  await recoveryPage.route(`${env.NEXT_PUBLIC_SUPABASE_URL}/auth/v1/**`, async (route) => {
    const request = route.request();
    if (request.url().includes("/user")) {
      if (request.method() === "PUT") {
        passwordUpdateRequests += 1;
        passwordUpdatePayload = request.postDataJSON();
      }
      return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({
        id: recoveryUserId,
        aud: "authenticated",
        role: "authenticated",
        email: "recovery-qa@medersales.test",
        app_metadata: { provider: "email", providers: ["email"] },
        user_metadata: {},
        created_at: new Date().toISOString(),
      }) });
    }
    if (request.url().includes("/logout")) {
      recoveryLogoutRequests += 1;
      return route.fulfill({ status: 204, body: "" });
    }
    return route.fulfill({ status: 200, contentType: "application/json", body: "{}" });
  });
  const base64url = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const issuedAt = Math.floor(Date.now() / 1000);
  const recoveryToken = [
    base64url({ alg: "HS256", typ: "JWT" }),
    base64url({
      aud: "authenticated",
      exp: issuedAt + 3600,
      iat: issuedAt,
      sub: recoveryUserId,
      role: "authenticated",
      email: "recovery-qa@medersales.test",
      app_metadata: { provider: "email", providers: ["email"] },
      user_metadata: {},
    }),
    "qa-signature",
  ].join(".");
  await recoveryPage.goto(`${baseUrl}/#access_token=${encodeURIComponent(recoveryToken)}&refresh_token=qa-recovery-refresh&expires_in=3600&token_type=bearer&type=recovery`, { waitUntil: "load" });
  await recoveryPage.getByRole("heading", { name: "Choose a new password." }).waitFor();
  await recoveryPage.getByRole("textbox", { name: "New password", exact: true }).fill("ExamplePass123!");
  await recoveryPage.getByRole("textbox", { name: "Confirm new password", exact: true }).fill("ExamplePass123!");
  await recoveryPage.getByRole("button", { name: "Update password" }).click();
  await recoveryPage.getByText("Your password has been updated. Sign in with your new password.").waitFor();
  assert.equal(passwordUpdateRequests, 1, "The recovery flow should submit exactly one password update.");
  assert.equal(passwordUpdatePayload?.password, "ExamplePass123!");
  assert.equal(recoveryLogoutRequests, 1, "The recovery flow should close the session after updating the password.");
  await recoveryContext.close();

  // Expired recovery links must return the user to the reset form with guidance.
  const expiredLinkContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true });
  const expiredLinkPage = await expiredLinkContext.newPage();
  await expiredLinkPage.goto(`${baseUrl}/#error=access_denied&error_code=otp_expired&error_description=Email+link+is+invalid+or+has+expired&type=recovery`, { waitUntil: "load" });
  await expiredLinkPage.getByRole("heading", { name: "Reset your password." }).waitFor();
  await expiredLinkPage.getByText("Email link is invalid or has expired").waitFor();
  // Supabase PKCE verification errors are returned as query parameters, not only fragments.
  await expiredLinkPage.goto(`${baseUrl}/?error=access_denied&error_code=otp_expired&error_description=Email+link+is+invalid+or+has+expired&type=recovery`, { waitUntil: "load" });
  await expiredLinkPage.getByRole("heading", { name: "Reset your password." }).waitFor();
  await expiredLinkPage.getByText("Email link is invalid or has expired").waitFor();
  const cleanedRecoveryUrl = new URL(expiredLinkPage.url());
  assert.equal(cleanedRecoveryUrl.searchParams.has("error_description"), false, "Expired recovery errors should be removed from the URL.");
  assert.equal(cleanedRecoveryUrl.searchParams.has("type"), false, "Recovery callback metadata should be removed from the URL.");
  await expiredLinkContext.close();
  }

  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const businessId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const productId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const session = {
    access_token: "qa-access-token",
    refresh_token: "qa-refresh-token",
    token_type: "bearer",
    expires_in: 3600,
    expires_at: Math.floor(Date.now() / 1000) + 3600,
    user: {
      id: userId,
      aud: "authenticated",
      role: "authenticated",
      email: "offline-qa@medersales.test",
      app_metadata: { provider: "email", providers: ["email"] },
      user_metadata: {},
      created_at: new Date().toISOString(),
    },
  };

  let product = {
    id: productId,
    name: "QA Rice 5kg",
    barcode: "123123",
    sku: "RICE5",
    purchase_price: 1000,
    selling_price: 1500,
    stock_quantity: 10,
    low_stock_threshold: 2,
    unit: "piece",
  };
  const sales = [];
  const saleItems = [];
  const expenses = [];
  const payments = [];
  const refunds = [];
  const stockHistory = [];
  const seenOperations = new Map();
  const expenseOperations = new Map();
  let invitationRequest = null;
  let workerAccountRequest = null;
  const aiImageRequests = [];
  let roleChangeRequest = null;
  let suspendMemberRequest = null;
  let productCreateRequest = null;
  let productMetadataRequest = null;
  let storageUploadPath = null;
  let rpcCalls = 0;
  let adjustmentCalls = 0;
  let expenseCalls = 0;
  const reportRequests = [];
  const adjustmentOperations = new Set();
  let failNext = false;
  let conflictMode = false;

  const projectRef = new URL(env.NEXT_PUBLIC_SUPABASE_URL).hostname.split(".")[0];
  await context.addInitScript(({ storageKey, value }) => {
    try {
      localStorage.setItem(storageKey, JSON.stringify(value));
    } catch (error) {
      window.__qaStorageError = String(error);
    }
  }, { storageKey: `sb-${projectRef}-auth-token`, value: session });

  await context.route("**/storage/v1/object/**", async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.pathname.includes("/object/public/")) {
      return route.fulfill({ status: 200, contentType: "image/png", body: Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp8sAAAAASUVORK5CYII=", "base64") });
    }
    if (request.method() === "POST") {
      storageUploadPath = url.pathname;
      return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ Key: url.pathname.split("/object/")[1] }) });
    }
    return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({}) });
  });

  await page.route("**/functions/v1/create-worker-account", async (route) => {
    const request = route.request();
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type",
      "access-control-allow-methods": "POST, OPTIONS",
    };
    if (request.method() === "OPTIONS") return route.fulfill({status:204,headers:corsHeaders,body:""});
    workerAccountRequest = request.postDataJSON();
    return route.fulfill({status:200,headers:{...corsHeaders,"content-type":"application/json"},body:JSON.stringify({ok:true,worker:{id:"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",name:"Worker QA",email:"worker-qa@medersales.test",role:"manager"},temporaryPassword:"QaTemporary@12345",mustChangePasswordOnFirstLogin:true})});
  });

  await page.route("**/api/ai/product-image", async (route) => {
    const body = route.request().postDataBuffer()?.toString("utf8") || "";
    const mode = body.includes("stock") ? "stock" : "sale";
    aiImageRequests.push(mode);
    const result = mode === "stock"
      ? {suggestion:{product_name:"QA AI Identified Drink",brand:"AI Brand",category:"Beverages",variant:"500ml",unit:"bottle",barcode:"1234567890123",confidence:0.96,visual_description:"A bottled drink",uncertain_fields:[]}}
      : {identifiedProduct:product.name,matches:[{product:{...product,purchase_price:null,image_url:null},confidence:0.97,reason:"Brand and package match the store catalogue."}]};
    return route.fulfill({status:200,contentType:"application/json",body:JSON.stringify(result)});
  });

  await page.route("**/rest/v1/**", async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const method = request.method();
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type, accept, prefer, range",
      "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
      "access-control-expose-headers": "content-range, content-location, x-total-count",
      "vary": "Origin",
    };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    const send = (data, status = 200) => route.fulfill({
      status,
      headers: { ...corsHeaders, "content-type": "application/json" },
      body: JSON.stringify(data),
    });

    if (path.endsWith("/business_memberships")) {
      const baseMembership = {
        business_id: businessId,
        role: "owner",
        user_id: userId,
        member_email: "offline-qa@medersales.test",
        status: "active",
        created_at: new Date().toISOString(),
        businesses: {
          id: businessId,
          name: "QA Store",
          currency_code: "NGN",
          timezone: "Africa/Lagos",
        },
      };
      const params = new URL(request.url()).searchParams;
      if (params.has("business_id")) {
        return send([baseMembership, {
          ...baseMembership,
          user_id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
          member_email: "cashier-qa@medersales.test",
          role: "cashier",
        }]);
      }
      return send([baseMembership]);
    }
    if (path.endsWith("/business_invitations")) return send([]);
    if (path.endsWith("/products_catalog") && method === "GET") return send([product]);
    if (path.endsWith("/sales") && method === "GET") return send(sales);
    if (path.endsWith("/sale_items_catalog") && method === "GET") return send(saleItems);
    if (path.endsWith("/stock_movements_catalog") && method === "GET") return send(stockHistory);
    if (path.endsWith("/expenses") && method === "GET") return send(expenses);
    if (path.endsWith("/customers") || path.endsWith("/suppliers")) return send([]);

    if (path.endsWith("/rpc/create_business_invitation") && method === "POST") {
      invitationRequest = request.postDataJSON();
      return send([{ invitation_id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", expires_at: new Date(Date.now() + 7 * 86400000).toISOString() }]);
    }
    if (path.endsWith("/rpc/change_business_member_role") && method === "POST") {
      roleChangeRequest = request.postDataJSON();
      return send(null);
    }
    if (path.endsWith("/rpc/suspend_business_member") && method === "POST") {
      suspendMemberRequest = request.postDataJSON();
      return send(null);
    }
    if (path.endsWith("/rpc/add_product") && method === "POST") {
      productCreateRequest = request.postDataJSON();
      product = { ...product, id: "12121212-1212-4121-8121-121212121212", name: productCreateRequest.p_name, barcode: productCreateRequest.p_barcode, sku: productCreateRequest.p_sku, purchase_price: productCreateRequest.p_purchase_price, selling_price: productCreateRequest.p_selling_price, stock_quantity: productCreateRequest.p_quantity, low_stock_threshold: productCreateRequest.p_low_stock_threshold, unit: productCreateRequest.p_unit, category: null, brand: null, image_url: null };
      return send(product);
    }
    if (path.endsWith("/rpc/set_product_metadata") && method === "POST") {
      productMetadataRequest = request.postDataJSON();
      product = { ...product, category: productMetadataRequest.p_category, brand: productMetadataRequest.p_brand, image_url: productMetadataRequest.p_image_path, unit: productMetadataRequest.p_unit };
      return send(null);
    }
    if (path.endsWith("/rpc/get_business_report") && method === "POST") {
      const body = request.postDataJSON();
      reportRequests.push(body);
      const completed = sales.filter((sale) => sale.status === "completed");
      const completedIds = new Set(completed.map((sale) => sale.id));
      const salesTotal = completed.reduce((sum, sale) => sum + Number(sale.total), 0);
      const amountCollected = completed.reduce((sum, sale) => sum + Number(sale.amount_paid || 0), 0);
      const outstanding = completed.reduce((sum, sale) => sum + Math.max(0, Number(sale.total) - Number(sale.amount_paid || 0)), 0);
      const cost = saleItems.filter((item) => completedIds.has(item.sale_id)).reduce((sum, item) => sum + Number(item.unit_cost || 0) * Number(item.quantity), 0);
      const expensesTotal = expenses.reduce((sum, expense) => sum + Number(expense.amount), 0);
      const productItems = saleItems.filter((item) => completedIds.has(item.sale_id));
      const productQuantity = productItems.reduce((sum, item) => sum + Number(item.quantity), 0);
      const productRevenue = productItems.reduce((sum, item) => sum + Number(item.line_total), 0);
      const daily = completed.length ? [{ date: new Date(completed[0].sold_at).toISOString().slice(0, 10), sales: salesTotal, transactions: completed.length }] : [];
      return send({ from_date: body.p_from_date, to_date: body.p_to_date, timezone: "Africa/Lagos", sales_total: salesTotal, sales_count: completed.length, amount_collected: amountCollected, outstanding_balance: outstanding, expenses_total: expensesTotal, expense_count: expenses.length, refunds_total: 0, refund_count: 0, cost_of_goods_sold: cost, gross_profit: salesTotal - cost, net_profit: salesTotal - cost - expensesTotal, daily_sales: daily, top_products: productQuantity ? [{ product_id: product.id, product_name: product.name, quantity_sold: productQuantity, revenue: productRevenue }] : [] });
    }

    if (path.endsWith("/rpc/record_sale_payment") && method === "POST") {
      const body = request.postDataJSON();
      const sale = sales.find((item) => item.id === body.p_sale_id);
      if (!sale || sale.status !== "completed") return send({ message: "Sale not found" }, 404);
      const amount = Number(body.p_amount);
      const balance = Math.max(0, Number(sale.total) - Number(sale.amount_paid || 0));
      if (amount <= 0 || amount > balance) return send({ message: "Payment exceeds the outstanding balance" }, 400);
      sale.amount_paid = Number(sale.amount_paid || 0) + amount;
      sale.payment_status = sale.amount_paid >= Number(sale.total) ? "paid" : "partial";
      payments.push({ sale_id: sale.id, amount, payment_method: body.p_payment_method });
      return send({ sale_id: sale.id, amount_paid: sale.amount_paid, balance: Number(sale.total) - sale.amount_paid, payment_status: sale.payment_status, replayed: false });
    }
    if (path.endsWith("/rpc/void_sale") && method === "POST") {
      const body = request.postDataJSON();
      if (refunds.some((refund) => refund.client_operation_id === body.p_client_operation_id)) {
        const existing = refunds.find((refund) => refund.client_operation_id === body.p_client_operation_id);
        return send({ sale_id: existing.sale_id, refund_id: existing.id, refund_amount: existing.refund_amount, items_restored: 1, status: "voided", replayed: true });
      }
      const sale = sales.find((item) => item.id === body.p_sale_id);
      if (!sale || sale.status !== "completed") return send({ message: "Sale cannot be voided" }, 400);
      sale.status = "voided";
      sale.payment_status = Number(sale.amount_paid || 0) > 0 ? "refunded" : "unpaid";
      const saleLine = saleItems.find((item) => item.sale_id === sale.id);
      if (saleLine) {
        product.stock_quantity += Number(saleLine.quantity);
        stockHistory.unshift({ id: "qa-return-" + refunds.length, business_id: businessId, product_id: product.id, product_name: product.name, product_unit: product.unit, quantity_delta: Number(saleLine.quantity), movement_type: "return", unit_cost: product.purchase_price, reference_type: "sale_void", reference_id: sale.id, note: body.p_reason, created_by: userId, created_at: new Date().toISOString() });
      }
      const refund = { id: "qa-refund-" + (refunds.length + 1), sale_id: sale.id, refund_amount: Number(sale.amount_paid || 0), refund_method: body.p_refund_method, client_operation_id: body.p_client_operation_id };
      refunds.push(refund);
      return send({ sale_id: sale.id, refund_id: refund.id, refund_amount: refund.refund_amount, items_restored: saleLine ? 1 : 0, status: "voided", replayed: false });
    }

    if (path.endsWith("/rpc/record_expense") && method === "POST") {
      expenseCalls += 1;
      const body = request.postDataJSON();
      if (expenseOperations.has(body.p_client_operation_id)) return send(expenseOperations.get(body.p_client_operation_id));
      const expense = {
        id: "qa-expense-" + (expenses.length + 1),
        title: body.p_title,
        category: body.p_category,
        amount: Number(body.p_amount),
        spent_at: new Date().toISOString(),
        payment_method: body.p_payment_method || "cash",
      };
      expenses.unshift(expense);
      expenseOperations.set(body.p_client_operation_id, expense);
      return send(expense);
    }

    if (path.endsWith("/rpc/adjust_stock") && method === "POST") {
      adjustmentCalls += 1;
      const body = request.postDataJSON();
      if (!adjustmentOperations.has(body.p_client_operation_id)) {
        product.stock_quantity += Number(body.p_quantity_delta);
        adjustmentOperations.add(body.p_client_operation_id);
        stockHistory.unshift({
          id: "qa-movement-" + (stockHistory.length + 1),
          business_id: businessId,
          product_id: product.id,
          product_name: product.name,
          product_unit: product.unit,
          quantity_delta: Number(body.p_quantity_delta),
          movement_type: "adjustment",
          unit_cost: product.purchase_price,
          reference_type: "manual_adjustment",
          reference_id: null,
          note: body.p_note || "Stock adjustment",
          created_by: userId,
          created_at: new Date().toISOString(),
          client_operation_id: body.p_client_operation_id,
        });
      }
      return send(product);
    }

    if (path.endsWith("/rpc/record_sale_for_customer") && method === "POST") {
      rpcCalls += 1;
      const body = request.postDataJSON();
      if (failNext) {
        failNext = false;
        return send({ message: "Upstream temporarily unavailable" }, 503);
      }
      if (conflictMode) {
        return send({ message: "Insufficient stock for QA Rice 5kg" }, 400);
      }

      const operationId = body.p_client_operation_id;
      if (seenOperations.has(operationId)) return send(seenOperations.get(operationId));
      const items = body.p_items || [];
      const total = items.reduce((sum, item) => sum + item.quantity * item.unit_price, 0) - Number(body.p_discount || 0);
      for (const item of items) product.stock_quantity -= item.quantity;
      const sale = {
        id: `qa-sale-${sales.length + 1}`,
        receipt_number: `MS-QA-${sales.length + 1}`,
        total,
        amount_paid: Number(body.p_amount_paid || 0),
        payment_status: Number(body.p_amount_paid || 0) >= total ? "paid" : Number(body.p_amount_paid || 0) > 0 ? "partial" : "unpaid",
        status: "completed",
        sold_at: new Date().toISOString(),
        customer_id: body.p_customer_id || null,
      };
      for (const item of items) saleItems.unshift({ id: `qa-item-${saleItems.length + 1}`, sale_id: sale.id, product_id: product.id, product_name_snapshot: product.name, quantity: item.quantity, unit_price: item.unit_price, unit_cost: Number(item.unit_cost ?? product.purchase_price), line_total: item.quantity * item.unit_price, product_unit: product.unit });
      sales.unshift(sale);
      const result = {
        sale_id: sale.id,
        receipt_number: sale.receipt_number,
        total: sale.total,
        replayed: false,
      };
      seenOperations.set(operationId, result);
      return send(result);
    }

    return send([]);
  });

  await page.goto(baseUrl, { waitUntil: "load" });
  const viewportWidth = await page.evaluate(() => window.innerWidth);
  assert.ok(viewportWidth <= 600, `Expected a mobile viewport after document load, got ${viewportWidth}px`);
  try {
    await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  } catch (error) {
    const diagnostic = await page.evaluate(() => ({
      body: document.body.innerText.slice(0, 1800),
      storageKeys: Object.keys(localStorage),
      authTokenPresent: Object.keys(localStorage).some((key) => key.endsWith("-auth-token")),
      storageError: window.__qaStorageError || null,
      authShell: Boolean(document.querySelector(".auth-shell")),
      appShell: Boolean(document.querySelector(".app-shell")),
    })).catch(() => null);
    throw new Error(`Workspace did not load in ${process.env.QA_BROWSER || "chromium"}: ${JSON.stringify(diagnostic)}; ${error}`);
  }
  const webkitDiagnostics = [];
  page.on("pageerror", (error) => webkitDiagnostics.push("pageerror: " + error.message));
  page.on("requestfailed", (request) => webkitDiagnostics.push("requestfailed: " + request.url() + " · " + (request.failure()?.errorText || "unknown")));
  if (browserName !== "webkit") {
    await page.waitForFunction(() => Boolean(navigator.serviceWorker.controller));
    await page.getByText("Updating workspace…").waitFor({ state: "hidden" });
    // Chromium verifies the complete authenticated workspace across controllerchange.
    await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  }

  // Owner team management: create a secure invitation, change a role, and suspend a member.
  await openMobileTab(page, "Settings");
  await page.getByRole("heading", { name: "Team & access" }).waitFor();
  const roleOptions = await page.locator(".team-invite-form select option").evaluateAll((options) => options.map((option) => option.value));
  for (const role of ["admin", "manager", "sales_manager", "salesperson", "inventory_manager", "cashier", "viewer"]) assert.ok(roleOptions.includes(role), `Missing team role: ${role}`);
  await page.getByLabel("Team member email").fill("manager-qa@medersales.test");
  await page.locator(".team-invite-form select").first().selectOption("manager");
  await page.getByRole("button", { name: "Create invitation link" }).click();
  await page.getByLabel("Share this secure invitation link").waitFor();
  const invitationLink = await page.getByLabel("Share this secure invitation link").inputValue();
  assert.match(invitationLink, /[?&]invite=[a-f0-9]{64}/);
  assert.equal(invitationRequest?.p_role, "manager");
  assert.equal(invitationRequest?.p_email, "manager-qa@medersales.test");
  await page.getByLabel("Worker full name").fill("Worker QA");
  await page.getByLabel("Worker email").fill("worker-qa@medersales.test");
  await page.getByLabel("Worker role").selectOption("manager");
  await page.getByRole("button", { name: "Create worker account" }).click();
  await page.getByText("Temporary login password").waitFor();
  assert.equal(workerAccountRequest?.name, "Worker QA");
  assert.equal(workerAccountRequest?.email, "worker-qa@medersales.test");
  assert.equal(workerAccountRequest?.role, "manager");
  assert.equal(await page.locator(".temporary-password-box input").inputValue(), "QaTemporary@12345");
  await page.getByLabel("Role for cashier-qa@medersales.test").selectOption("manager");
  await page.getByText("Team member role updated.").waitFor();
  assert.equal(roleChangeRequest?.p_role, "manager");
  await page.getByRole("button", { name: "Suspend" }).click();
  await page.getByText("Team member access has been suspended.").waitFor();
  assert.equal(suspendMemberRequest?.p_user_id, "dddddddd-dddd-4ddd-8ddd-dddddddddddd");
  await openMobileTab(page, "Overview");

  await openMobileTab(page, "Inventory");
  await page.getByRole("button", { name: "Add product", exact: true }).first().click();
  await page.getByLabel("Barcode").fill("4006381333931");
  await page.getByRole("button", { name: "Find", exact: true }).click();
  await page.waitForFunction(() => document.querySelector('input[placeholder="e.g. 50kg Rice"]')?.value === "QA Tomato Sauce");
  assert.equal(await page.getByLabel("Brand").inputValue(), "QA Brand");
  assert.ok(barcodeLookupUrl?.includes("4006381333931"), "The barcode should be checked against the public product catalogue.");
  await page.getByLabel("Product name").fill("QA Photo Product");
  await page.getByLabel("Category").fill("Drinks");
  await page.getByLabel("Brand").fill("QA Brand");
  await page.getByLabel("Unit").selectOption("kg");
  await page.getByLabel("Purchase price (₦)").fill("1000");
  await page.getByLabel("Selling price (₦)").fill("1500");
  await page.getByLabel("Opening quantity").fill("10");
  await page.getByLabel("Low-stock alert at").fill("3");
  await page.getByLabel("Product photo (optional)").setInputFiles({
    name: "qa-product.png",
    mimeType: "image/png",
    buffer: Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp8sAAAAASUVORK5CYII=", "base64"),
  });
  await page.getByRole("button", { name: "Fill product details with AI" }).click();
  await page.waitForFunction(() => document.querySelector('input[placeholder="e.g. 50kg Rice"]')?.value === "QA AI Identified Drink 500ml");
  assert.equal(await page.getByLabel("Brand").inputValue(), "AI Brand");
  assert.equal(await page.getByLabel("Category").inputValue(), "Beverages");
  assert.equal(await page.getByLabel("Barcode").inputValue(), "1234567890123");
  assert.equal(await page.getByLabel("Unit").inputValue(), "bottle");
  await page.getByLabel("Product name").fill("QA Photo Product");
  await page.getByLabel("Category").fill("Drinks");
  await page.getByLabel("Brand").fill("QA Brand");
  await page.getByLabel("Unit").selectOption("kg");
  await page.getByLabel("Purchase price (₦)").fill("1000");
  await page.getByLabel("Selling price (₦)").fill("1500");
  await page.getByLabel("Opening quantity").fill("10");
  await page.getByLabel("Low-stock alert at").fill("3");
  await page.getByRole("button", { name: "Save product" }).click();
  await page.getByText("QA Photo Product").waitFor();
  assert.equal(productCreateRequest?.p_name, "QA Photo Product");
  assert.equal(productMetadataRequest?.p_category, "Drinks");
  assert.equal(productMetadataRequest?.p_brand, "QA Brand");
  assert.equal(productCreateRequest?.p_unit, "kg");
  assert.equal(productMetadataRequest?.p_unit, "kg");
  assert.match(productMetadataRequest?.p_image_path || "", new RegExp("^" + businessId + "/"));
  assert.ok(storageUploadPath?.includes("/product-images/" + businessId + "/"));
  await openMobileTab(page, "Overview");

  // AI photo matching must select an existing product before the offline checkout is committed.
  await page.getByRole("button", { name: "Record a sale" }).first().click();
  await page.getByLabel("Find product with a photo").setInputFiles({
    name: "qa-sale-product.png",
    mimeType: "image/png",
    buffer: Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp8sAAAAASUVORK5CYII=", "base64"),
  });
  await page.getByText("AI suggested matches").waitFor();
  await page.getByRole("button", { name: "Add to sale" }).click();
  await page.locator(".profit-total").getByText("Estimated gross profit").waitFor();
  await page.getByLabel("Amount paid (₦)").fill("500");
  assert.deepEqual(aiImageRequests, ["stock", "sale"]);
  // Offline sale must survive a hard reload and update the local stock view.
  await context.setOffline(true);
  await page.getByRole("button", { name: "Complete sale" }).click();
  await page.getByText(/Sale safely saved on this device/).waitFor();
  assert.match(await page.locator(".sync-indicator").innerText(), /1 pending/);
  const storedOperations = await page.evaluate(() => new Promise((resolve, reject) => {
    const request = indexedDB.open("medersales-local-v2");
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const transaction = db.transaction("operations", "readonly");
      const read = transaction.objectStore("operations").getAll();
      read.onsuccess = () => resolve(read.result);
      read.onerror = () => reject(read.error);
      transaction.oncomplete = () => db.close();
    };
  }));
  assert.ok(storedOperations.length > 0, "The offline sale should be persisted in IndexedDB.");
  assert.ok(storedOperations.every((operation) => operation.userId === userId), "Every queued operation must be scoped to the signed-in user.");
  if (browserName !== "webkit") await page.reload({ waitUntil: "domcontentloaded" });
  await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  await openMobileTab(page, "Sales");
  assert.match(await page.locator("body").innerText(), /PENDING-/);
  await page.getByRole("button", { name: /View receipt PENDING-/ }).first().click();
  await page.locator(".receipt-print").getByText("QA Photo Product").waitFor();
  assert.match(await page.locator(".receipt-print").innerText(), /1 kg/);
  await page.getByRole("button", { name: "Print receipt" }).waitFor();
  await page.getByRole("button", { name: "Share receipt" }).waitFor();
  await page.getByRole("button", { name: "Close receipt" }).click();
  await openMobileTab(page, "Inventory");
  assert.match(await page.locator("body").innerText(), /9 kg/);

  // Reconnect syncs exactly once.
  await context.setOffline(false);
  await page.waitForFunction(() => document.querySelector(".sync-indicator")?.textContent?.includes("All changes synced"));
  assert.equal(rpcCalls, 1, "The offline sale should be submitted once.");
  assert.equal(sales.length, 1);
  assert.equal(product.stock_quantity, 9);

  // Offline inventory adjustments also survive reload and sync idempotently.
  await context.setOffline(true);
  await page.getByRole("button", { name: "Adjust stock" }).first().click();
  await page.getByLabel("Quantity change").fill("5");
  await page.getByLabel("Reason").fill("New delivery");
  await page.getByRole("button", { name: "Save adjustment" }).click();
  await page.getByText(/Stock adjustment saved on this device/).waitFor();
  if (browserName !== "webkit") await page.reload({ waitUntil: "domcontentloaded" });
  await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  await openMobileTab(page, "Inventory");
  assert.match(await page.locator("body").innerText(), /14 kg/);
  await context.setOffline(false);
  await page.waitForFunction(() => document.querySelector(".sync-indicator")?.textContent?.includes("All changes synced"));
  assert.equal(adjustmentCalls, 1, "The offline stock adjustment should be submitted once.");
  assert.equal(product.stock_quantity, 14);
  if (browserName !== "webkit") await page.reload({ waitUntil: "domcontentloaded" });
  await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  await openMobileTab(page, "Inventory");
  const movementBody = await page.locator("body").innerText();
  assert.match(movementBody, /New delivery/);
  assert.match(movementBody, /\+5 kg/);

  // Offline expenses persist locally and are posted exactly once on reconnect.
  await context.setOffline(true);
  await openMobileTab(page, "Expenses");
  await page.getByRole("button", { name: "Record expense" }).click();
  await page.getByLabel("Expense description").fill("Shop electricity");
  await page.getByLabel("Amount (₦)").fill("2500");
  await page.getByRole("button", { name: "Save expense" }).click();
  await page.getByText(/Expense saved on this device/).waitFor();
  if (browserName !== "webkit") await page.reload({ waitUntil: "domcontentloaded" });
  await page.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  await openMobileTab(page, "Expenses");
  const expenseBody = await page.locator("body").innerText();
  assert.match(expenseBody, /Shop electricity/);
  assert.match(expenseBody, /2,500/);
  await context.setOffline(false);
  await page.waitForFunction(() => document.querySelector(".sync-indicator")?.textContent?.includes("All changes synced"));
  assert.equal(expenseCalls, 1, "The offline expense should be submitted once.");
  assert.equal(expenses.length, 1);

  // A temporary server failure keeps the sale queued and retries on app resume.
  await openMobileTab(page, "Overview");
  failNext = true;
  await openSale(page);
  await page.getByText(/connection was interrupted/i).waitFor();
  assert.match(await page.locator(".sync-indicator").innerText(), /1 pending/);
  await page.evaluate(() => window.dispatchEvent(new Event("focus")));
  await page.waitForFunction(() => document.querySelector(".sync-indicator")?.textContent?.includes("All changes synced"));
  assert.equal(rpcCalls, 3, "A temporary failure should be retried once.");
  assert.equal(sales.length, 2);
  assert.equal(product.stock_quantity, 13);
  await openMobileTab(page, "Reports");
  await page.getByRole("heading", { name: "Business performance" }).waitFor();
  await page.getByText("Gross profit", { exact: true }).waitFor();
  const reportText = await page.locator("body").innerText();
  assert.match(reportText, /Gross profit[\s\S]*₦1,000/);
  assert.match(reportText, /Net profit[\s\S]*-₦1,500/);
  assert.match(reportText, /Net cash received[\s\S]*₦1,000/);
  assert.match(reportText, /Outstanding[\s\S]*₦2,000/);
  assert.match(reportText, /Top products/);
  assert.equal(reportRequests.length, 1, "The date-filtered report should be requested once on entry.");
  await page.getByLabel("From").fill("2026-12-01");
  await page.getByLabel("To").fill("2026-12-26");
  await delay(500);
  assert.equal(reportRequests[reportRequests.length - 1].p_from_date, "2026-12-01");
  assert.equal(reportRequests[reportRequests.length - 1].p_to_date, "2026-12-26");
  const reportDownload = page.waitForEvent("download");
  await page.getByRole("button", { name: "Export CSV" }).click();
  const reportFile = await reportDownload;
  assert.match(reportFile.suggestedFilename(), /medersales-report-2026-12-01-to-2026-12-26\.csv/);
  await openMobileTab(page, "Sales");
  await page.getByRole("button", { name: "Receive payment", exact: true }).first().click();
  await page.getByRole("heading", { name: "Receive payment" }).waitFor();
  await page.getByLabel("Amount received (₦)").fill("1000");
  await page.getByLabel("Payment method").selectOption("transfer");
  await page.getByRole("button", { name: "Record payment" }).click();
  await page.getByText(/Customer payment recorded/).waitFor();
  assert.equal(payments.length, 1, "A customer balance payment should be added to the ledger.");
  assert.equal(sales[0].amount_paid, 1500);

  await page.getByRole("button", { name: "Void / refund", exact: true }).nth(1).click();
  await page.getByLabel("Reason for voiding").fill("QA customer return");
  await page.getByLabel("Refund method").selectOption("cash");
  await page.getByRole("button", { name: "Confirm void and refund" }).click();
  await page.getByText(/Sale voided\./).waitFor();
  assert.equal(refunds.length, 1, "Voiding a sale should create exactly one refund record.");
  assert.equal(sales[1].status, "voided");
  assert.equal(sales[1].payment_status, "refunded");
  assert.equal(product.stock_quantity, 14, "Voiding the sale should restore the sold stock.");

  await openMobileTab(page, "Overview");

  // A genuine business conflict is retained for explicit manual review.
  await context.setOffline(true);
  await openSale(page);
  await page.getByText(/Sale safely saved on this device/).waitFor();
  conflictMode = true;
  await context.setOffline(false);
  await page.getByText("Sync needs your attention").waitFor();
  const callsAtConflict = rpcCalls;
  await page.evaluate(() => window.dispatchEvent(new Event("focus")));
  await delay(500);
  assert.equal(rpcCalls, callsAtConflict, "Conflicts must not retry automatically.");
  const retryButton = page.getByRole("button", { name: "Retry sync" });
  await retryButton.waitFor({ state: "visible" });
  await retryButton.click();
  await delay(1000);
  await page.waitForFunction(() => document.querySelector(".sync-conflicts")?.textContent?.includes("Insufficient stock"));
  assert.equal(rpcCalls, callsAtConflict + 1, "Manual retry should make one new attempt.");
  assert.match(await page.locator(".sync-indicator").innerText(), /1 pending/);

  // Cashier role: sales and customers remain available; finance and inventory controls stay hidden.
  const cashierContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true, serviceWorkers: browserName === "webkit" ? "block" : "allow" });
  const cashierPage = await cashierContext.newPage();
  const cashierId = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  const cashierSession = {
    ...session,
    user: { ...session.user, id: cashierId, email: "cashier-qa@medersales.test" },
  };
  await cashierPage.addInitScript(({ storageKey, value }) => {
    localStorage.setItem(storageKey, JSON.stringify(value));
  }, { storageKey: `sb-${projectRef}-auth-token`, value: cashierSession });
  await cashierContext.route("**/rest/v1/**", async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type, accept, prefer, range",
      "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
      "access-control-expose-headers": "content-range, content-location, x-total-count",
      "vary": "Origin",
    };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    const send = (data, status = 200) => route.fulfill({
      status,
      headers: { ...corsHeaders, "content-type": "application/json" },
      body: JSON.stringify(data),
    });
    if (path.endsWith("/business_memberships")) {
      return send([{
        business_id: businessId,
        user_id: cashierId,
        member_email: "cashier-qa@medersales.test",
        role: "cashier",
        status: "active",
        created_at: new Date().toISOString(),
        businesses: { id: businessId, name: "QA Store", currency_code: "NGN", timezone: "Africa/Lagos" },
      }]);
    }
    if (path.endsWith("/products_catalog") && request.method() === "GET") return send([{ ...product, purchase_price: null }]);
    if (path.endsWith("/sales") || path.endsWith("/sale_items") || path.endsWith("/expenses") || path.endsWith("/customers") || path.endsWith("/suppliers") || path.endsWith("/stock_movements")) return send([]);
    return send([]);
  });
  await cashierPage.goto(baseUrl, { waitUntil: "load" });
  await cashierPage.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  if (browserName !== "webkit") {
    await cashierPage.waitForFunction(() => Boolean(navigator.serviceWorker.controller));
    await cashierPage.getByText("QA STORE · LIVE WORKSPACE").waitFor();
  }
  await openMobileTab(cashierPage, "Inventory");
  assert.equal(await cashierPage.getByRole("button", { name: "Add product", exact: true }).count(), 0);
  assert.equal(await cashierPage.getByRole("button", { name: "Adjust stock", exact: true }).count(), 0);
  assert.doesNotMatch(await cashierPage.locator("body").innerText(), /BUYING PRICE/);
  await openMobileTab(cashierPage, "Overview");
  assert.doesNotMatch(await cashierPage.locator("body").innerText(), /Inventory value/);
  await openMobileTab(cashierPage, "Sales");
  assert.doesNotMatch(await cashierPage.locator("body").innerText(), /GROSS PROFIT/);
  assert.equal(await cashierPage.getByRole("button", { name: "Expenses", exact: true }).count(), 0);
  await openMobileTab(cashierPage, "Settings");
  await cashierPage.getByText("You have cashier access to this business.").waitFor();
  await cashierContext.close();

  // Invite acceptance preserves the token through sign-in and activates the invited business.
  const inviteContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true, serviceWorkers: browserName === "webkit" ? "block" : "allow" });
  const invitePage = await inviteContext.newPage();
  const inviteUserId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const inviteBusinessId = "11111111-1111-4111-8111-111111111111";
  const inviteToken = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";
  let invitationAccepted = false;
  let acceptedToken = null;
  const inviteeSession = {
    ...session,
    user: { ...session.user, id: inviteUserId, email: "invitee-qa@medersales.test" },
  };
  await invitePage.addInitScript(({ storageKey, value }) => {
    localStorage.setItem(storageKey, JSON.stringify(value));
  }, { storageKey: `sb-${projectRef}-auth-token`, value: inviteeSession });
  await inviteContext.route("**/rest/v1/**", async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type, accept, prefer, range",
      "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
      "access-control-expose-headers": "content-range, content-location, x-total-count",
      "vary": "Origin",
    };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    const send = (data, status = 200) => route.fulfill({
      status,
      headers: { ...corsHeaders, "content-type": "application/json" },
      body: JSON.stringify(data),
    });
    if (path.endsWith("/rpc/accept_business_invitation") && request.method() === "POST") {
      acceptedToken = request.postDataJSON().p_token;
      invitationAccepted = true;
      return send({ business_id: inviteBusinessId, business_name: "Invited Store", role: "cashier", email: "invitee-qa@medersales.test" });
    }
    if (path.endsWith("/business_memberships")) {
      return send(invitationAccepted ? [{
        business_id: inviteBusinessId,
        user_id: inviteUserId,
        member_email: "invitee-qa@medersales.test",
        role: "cashier",
        status: "active",
        created_at: new Date().toISOString(),
        businesses: { id: inviteBusinessId, name: "Invited Store", currency_code: "NGN", timezone: "Africa/Lagos" },
      }] : []);
    }
    if (path.endsWith("/products_catalog") || path.endsWith("/sales") || path.endsWith("/sale_items_catalog") || path.endsWith("/expenses") || path.endsWith("/customers") || path.endsWith("/suppliers") || path.endsWith("/stock_movements")) return send([]);
    return send([]);
  });
  await invitePage.goto(`${baseUrl}/?invite=${inviteToken}`, { waitUntil: "load" });
  await invitePage.getByText("INVITED STORE · LIVE WORKSPACE").waitFor();
  if (browserName !== "webkit") {
    await invitePage.waitForFunction(() => Boolean(navigator.serviceWorker.controller));
    await invitePage.getByText("INVITED STORE · LIVE WORKSPACE").waitFor();
  }
  assert.equal(acceptedToken, inviteToken);
  assert.equal(new URL(invitePage.url()).searchParams.has("invite"), false);
  await inviteContext.close();

  // Multi-business accounts can switch workspaces without mixing cached records.
  const multiContext = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true, serviceWorkers: browserName === "webkit" ? "block" : "allow" });
  const multiPage = await multiContext.newPage();
  const secondBusinessId = "22222222-2222-4222-8222-222222222222";
  const multiSession = {
    ...session,
    user: { ...session.user, id: "99999999-9999-4999-8999-999999999999", email: "multi-qa@medersales.test" },
  };
  await multiPage.addInitScript(({ storageKey, value }) => {
    localStorage.setItem(storageKey, JSON.stringify(value));
  }, { storageKey: `sb-${projectRef}-auth-token`, value: multiSession });
  const firstProduct = { id: "33333333-3333-4333-8333-333333333333", name: "First Store QA Product", barcode: null, sku: "FIRST-QA", purchase_price: 100, selling_price: 150, stock_quantity: 10, low_stock_threshold: 2, unit: "piece", category: null, brand: null, image_url: null };
  const accountBSession = { ...multiSession, access_token: "qa-account-b-access-token", refresh_token: "qa-account-b-refresh-token", user: { ...multiSession.user, id: "88888888-8888-4888-8888-888888888888", email: "second-account-qa@medersales.test" } };
  const offlineAdjustmentRequests = [];
  const readStoredOperations = async () => multiPage.evaluate(() => new Promise((resolve, reject) => {
    const request = indexedDB.open("medersales-local-v2");
    request.onerror = () => reject(request.error);
    request.onsuccess = () => { const db = request.result; const tx = db.transaction("operations", "readonly"); const read = tx.objectStore("operations").getAll(); read.onsuccess = () => resolve(read.result); read.onerror = () => reject(read.error); tx.oncomplete = () => db.close(); };
  }));
  await multiContext.route("**/auth/v1/**", async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const corsHeaders = { "access-control-allow-origin": baseUrl, "access-control-allow-credentials": "true", "access-control-allow-headers": "authorization, x-client-info, apikey, content-type", "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS" };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    if (path.endsWith("/logout")) return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    if (path.endsWith("/token") && request.method() === "POST") {
      const email = request.postDataJSON().email;
      const selected = email === accountBSession.user.email ? accountBSession : multiSession;
      return route.fulfill({ status: 200, headers: { ...corsHeaders, "content-type": "application/json" }, body: JSON.stringify({ access_token: selected.access_token, refresh_token: selected.refresh_token, expires_in: 3600, token_type: "bearer", user: selected.user }) });
    }
    return route.fulfill({ status: 200, headers: { ...corsHeaders, "content-type": "application/json" }, body: "{}" });
  });
  await multiContext.route("**/rest/v1/**", async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const params = new URL(request.url()).searchParams;
    const corsHeaders = {
      "access-control-allow-origin": baseUrl,
      "access-control-allow-credentials": "true",
      "access-control-allow-headers": "authorization, x-client-info, apikey, content-type, accept, prefer, range",
      "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
      "access-control-expose-headers": "content-range, content-location, x-total-count",
      "vary": "Origin",
    };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers: corsHeaders, body: "" });
    const send = (data, status = 200) => route.fulfill({
      status,
      headers: { ...corsHeaders, "content-type": "application/json" },
      body: JSON.stringify(data),
    });
    if (path.endsWith("/business_memberships")) {
      const isAccountB = (request.headers().authorization || "").includes(accountBSession.access_token);
      const account = isAccountB ? accountBSession : multiSession;
      const first = { business_id: businessId, user_id: account.user.id, role: "owner", member_email: account.user.email, status: "active", created_at: "2026-01-01T00:00:00.000Z", businesses: { id: businessId, name: "First Store", currency_code: "NGN", timezone: "Africa/Lagos" } };
      const second = { business_id: secondBusinessId, user_id: account.user.id, role: "manager", member_email: account.user.email, status: "active", created_at: "2026-01-02T00:00:00.000Z", businesses: { id: secondBusinessId, name: "Second Store", currency_code: "NGN", timezone: "Africa/Lagos" } };
      if (params.has("business_id")) return send([first]);
      return send([first, second]);
    }
    if (path.endsWith("/business_invitations")) return send([]);
    if (path.endsWith("/products_catalog")) return send((params.get("business_id") || "").includes(businessId) ? [firstProduct] : []);
    if (path.endsWith("/rpc/adjust_stock") && request.method() === "POST") {
      const payload = request.postDataJSON(); offlineAdjustmentRequests.push({ ...payload, authorization: request.headers().authorization || "" });
      firstProduct.stock_quantity += Number(payload.p_quantity_delta || 0);
      return send(firstProduct);
    }
    if (path.endsWith("/sales") || path.endsWith("/sale_items_catalog") || path.endsWith("/expenses") || path.endsWith("/customers") || path.endsWith("/suppliers") || path.endsWith("/stock_movements")) return send([]);
    return send([]);
  });
  await multiPage.goto(baseUrl, { waitUntil: "load" });
  await multiPage.getByText("FIRST STORE · LIVE WORKSPACE").waitFor();
  if (browserName !== "webkit") { await multiPage.waitForFunction(() => Boolean(navigator.serviceWorker.controller)); await multiPage.getByText("FIRST STORE · LIVE WORKSPACE").waitFor(); }
  // Cache both workspaces before testing offline switching.
  await multiPage.getByRole("button", { name: "Open navigation menu" }).click();
  await multiPage.locator(".mobile-business-list").getByRole("button", { name: /Second Store/ }).click();
  await multiPage.getByText("SECOND STORE · LIVE WORKSPACE").waitFor();
  await openMobileTab(multiPage, "Settings");
  await multiPage.getByText("You have manager access to this business.").waitFor();
  await multiPage.getByRole("button", { name: "Open navigation menu" }).click();
  await multiPage.locator(".mobile-business-list").getByRole("button", { name: /First Store/ }).click();
  await multiPage.getByText("FIRST STORE · LIVE WORKSPACE").waitFor();
  // Queue a first-store stock adjustment while offline.
  await multiContext.setOffline(true);
  await openMobileTab(multiPage, "Inventory");
  await multiPage.getByRole("button", { name: "Adjust stock" }).first().click();
  await multiPage.getByLabel(/Quantity change/).fill("5");
  await multiPage.getByLabel("Reason").fill("Offline first-store delivery");
  await multiPage.getByRole("button", { name: "Save adjustment" }).click();
  await multiPage.getByText(/Stock adjustment saved on this device/).waitFor();
  assert.match(await multiPage.locator(".sync-indicator").innerText(), /1 pending/);
  let queued = await readStoredOperations();
  assert.equal(queued.length, 1); assert.equal(queued[0].userId, multiSession.user.id); assert.equal(queued[0].businessId, businessId);
  // Switch businesses offline. The second store must not see or sync first-store work.
  await multiPage.getByRole("button", { name: "Open navigation menu" }).click();
  await multiPage.locator(".mobile-business-list").getByRole("button", { name: /Second Store/ }).click();
  await multiPage.getByText("SECOND STORE · LIVE WORKSPACE").waitFor();
  await multiPage.waitForFunction(() => !/1 pending/.test(document.querySelector(".sync-indicator")?.textContent || ""), { timeout: 15000 });
  assert.doesNotMatch(await multiPage.locator(".sync-indicator").innerText(), /1 pending/);
  await multiContext.setOffline(false); await delay(500);
  assert.equal(offlineAdjustmentRequests.length, 0, "First-store work must not sync while the second store is active.");
  // Use the real sign-out/sign-in flow to switch accounts in the same browser profile.
  const signInAs = async (email) => {
    await multiPage.locator(".profile-row").evaluate((element) => element.click());
    await multiPage.getByRole("heading", { name: "Welcome back." }).waitFor();
    await multiPage.getByLabel("Email address").fill(email);
    await multiPage.getByLabel("Password").fill("TestPassword123!");
    await multiPage.getByRole("button", { name: "Sign in", exact: true }).click();
    await multiPage.locator(".profile-row").waitFor({ state: "attached" });
    const profileText = await multiPage.locator(".profile-row").textContent();
    assert.ok(profileText?.includes(email), "The app must finish switching to the requested account before testing queue isolation.");
  };
  await signInAs(accountBSession.user.email);
  await multiPage.getByRole("button", { name: "Open navigation menu" }).click();
  await multiPage.locator(".mobile-business-list").getByRole("button", { name: /First Store/ }).click();
  await multiPage.getByText("FIRST STORE · LIVE WORKSPACE").waitFor(); await delay(500);
  assert.equal(offlineAdjustmentRequests.length, 0, "Another signed-in account must not sync the first account’s queued work.");
  queued = await readStoredOperations(); assert.equal(queued.length, 1); assert.equal(queued[0].userId, multiSession.user.id); assert.equal(queued[0].status, "pending");
  // Restore the original account and verify one sync to the original business.
  await signInAs(multiSession.user.email);
  for (let attempt = 0; attempt < 40 && offlineAdjustmentRequests.length === 0; attempt += 1) await delay(250);
  assert.equal(offlineAdjustmentRequests.length, 1); assert.equal(offlineAdjustmentRequests[0].p_business_id, businessId);
  assert.equal(offlineAdjustmentRequests[0].p_product_id, firstProduct.id); assert.equal(offlineAdjustmentRequests[0].p_quantity_delta, 5); assert.ok(offlineAdjustmentRequests[0].authorization.includes(multiSession.access_token)); assert.ok(!offlineAdjustmentRequests[0].authorization.includes(accountBSession.access_token));
  await multiPage.waitForFunction(() => document.querySelector(".sync-indicator")?.textContent?.includes("All changes synced"));
  assert.equal((await readStoredOperations()).length, 0);
  await openMobileTab(multiPage, "Settings"); await multiPage.getByRole("heading", { name: "Team & access" }).waitFor();
  await openMobileTab(multiPage, "Inventory");
  assert.equal(await multiPage.getByRole("button", { name: "Add product", exact: true }).count(), 2, "A populated inventory has the toolbar and quick-action add buttons.");
  await multiContext.close();

  // A worker with a temporary-password claim must see only the first-login gate.
  const firstLoginContext = await browser.newContext({
    viewport: { width: 390, height: 844 },
    ...(browserName === "chromium" ? { isMobile: true, deviceScaleFactor: 2 } : {}),
    serviceWorkers: "block",
  });
  const firstLoginPage = await firstLoginContext.newPage();
  firstLoginPage.setDefaultTimeout(15_000);
  let completePasswordRequest = null;
  const firstLoginCors = {
    "access-control-allow-origin": baseUrl,
    "access-control-allow-credentials": "true",
    "access-control-allow-headers": "authorization, x-client-info, apikey, content-type",
    "access-control-allow-methods": "POST, OPTIONS",
  };
  const firstLoginSession = {...session,user:{...session.user,app_metadata:{...session.user.app_metadata,must_change_password:true}}};
  await firstLoginContext.addInitScript(({storageKey,value})=>localStorage.setItem(storageKey,JSON.stringify(value)),{
    storageKey:`sb-${projectRef}-auth-token`,
    value:firstLoginSession,
  });
  await firstLoginContext.route("**/rest/v1/**",async route=>route.fulfill({status:200,contentType:"application/json",body:"[]"}));
  await firstLoginContext.route("**/functions/v1/complete-first-login-password",async route=>{
    if(route.request().method()==="OPTIONS")return route.fulfill({status:204,headers:firstLoginCors,body:""});
    completePasswordRequest=route.request().postDataJSON();
    return route.fulfill({status:200,headers:{...firstLoginCors,"content-type":"application/json"},body:JSON.stringify({ok:true,refreshSession:true})});
  });
  await firstLoginContext.route(`${env.NEXT_PUBLIC_SUPABASE_URL}/auth/v1/token*`,async route=>{
    if(route.request().method()==="OPTIONS")return route.fulfill({status:204,headers:firstLoginCors,body:""});
    const expiresAt=Math.floor(Date.now()/1000)+3600;
    const header=Buffer.from(JSON.stringify({alg:"HS256",typ:"JWT"})).toString("base64url");
    const payload=Buffer.from(JSON.stringify({sub:userId,role:"authenticated",exp:expiresAt,app_metadata:{provider:"email",providers:["email"],must_change_password:false}})).toString("base64url");
    const refreshedUser={...session.user,app_metadata:{...session.user.app_metadata,must_change_password:false}};
    return route.fulfill({status:200,headers:{...firstLoginCors,"content-type":"application/json"},body:JSON.stringify({access_token:`${header}.${payload}.qa-signature`,token_type:"bearer",expires_in:3600,expires_at:expiresAt,refresh_token:"qa-refresh-token-after-password",user:refreshedUser})});
  });
  await firstLoginPage.goto(baseUrl,{waitUntil:"load"});
  await firstLoginPage.getByRole("heading",{name:"Secure your worker account."}).waitFor();
  assert.equal(await firstLoginPage.locator(".app-shell").count(),0,"Workers must not see the workspace before changing their temporary password.");
  await firstLoginPage.getByLabel("Temporary password").fill("QaTemporary@12345");
  await firstLoginPage.getByLabel("New password",{exact:true}).fill("NewStrongPassword!2026");
  await firstLoginPage.getByLabel("Confirm new password",{exact:true}).fill("NewStrongPassword!2026");
  await firstLoginPage.getByRole("button",{name:"Change password and continue"}).click();
  await firstLoginPage.getByRole("heading",{name:"Secure your worker account."}).waitFor({state:"detached"});
  const refreshedPasswordFlag=await firstLoginPage.evaluate(storageKey=>JSON.parse(localStorage.getItem(storageKey)||"null")?.user?.app_metadata?.must_change_password,`sb-${projectRef}-auth-token`);
  assert.equal(refreshedPasswordFlag,false,"A successful first-login change must refresh the signed-in user claim.");
  assert.equal(completePasswordRequest?.currentPassword,"QaTemporary@12345");
  assert.equal(completePasswordRequest?.newPassword,"NewStrongPassword!2026");
  await firstLoginContext.close();

  console.log("FIRST_LOGIN_DIAGNOSTIC", JSON.stringify(firstLoginDiagnostic));
  await page.getByRole("heading",{name:"Secure your worker account."}).waitFor();
  assert.equal(await page.locator(".app-shell").count(),0,"Workers must not see the workspace before changing their temporary password.");
  await page.getByLabel("Temporary password").fill("QaTemporary@12345");
  await page.getByLabel("New password").fill("NewStrongPassword!2026");
  await page.getByLabel("Confirm new password").fill("NewStrongPassword!2026");
  await page.getByRole("button",{name:"Change password and continue"}).click();
  await page.locator(".app-shell").waitFor();
  assert.equal(completePasswordRequest?.currentPassword,"QaTemporary@12345");
  assert.equal(completePasswordRequest?.newPassword,"NewStrongPassword!2026");

  console.log("MederSales offline, auth, inventory, AI image workflows, worker account creation and first-login password gate, sales, customer payments, refunds, reports, team access, offline business/account isolation, and role-based UI QA passed.");
} finally {
  if (browser) await browser.close();
  server.kill("SIGTERM");
}

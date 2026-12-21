// Browser-level check of the Hermes Webapp through our gate and proxy (TEST ONLY).
// Run by scripts/smoke.sh and scripts/hosted-test.sh in a throwaway container
// made from scripts/ui-runner/Dockerfile (the bot image plus playwright-core,
// driving Hermes's own pinned Chromium), pointed at the proxy like a browser:
//   docker run --rm -i -e UI_BASE -e ACCESS_PASSWORD -e UI_MESSAGE ... --entrypoint node <ui-runner image> --input-type=module - < scripts/ui-check.mjs
// Each check prints "PASS  D18 <item>: ..." or "FAIL  D18 <item>: ...", where
// <item> names the release test it belongs to (DESIGN D18):
//   D18 webapp-origin       same-origin requests pass, another Origin gets 403 at the proxy
//   D18 webapp-no-login     the Webapp opens behind the gate with no Hermes login page
//   D18 webapp-no-onboarding  no first-run wizard covers the chat
//   D18 webapp-chat         a message sent from the page gets an assistant reply
//   D18 webapp-stale-cookie   the same with stale Hermes session cookies in the browser
//   D18 desktop             /desktop/ shows the bot's screen with no password prompt
//   webapp-sidebar          the sidebar shows, without "Hermes Market" and "Connections"
//                           (bot/webapp-hide-entries.py)
// With UI_SSO=1 (the gate runs with GATE_SSO=on) the same checks run the way a
// hosted bot is used: signed in by a one-time token, inside a frame on the page
// of another origin of the same site, over HTTPS (scripts/sso-edge.Caddyfile is
// the stand-in for the site and for what ends TLS). Added "hosted:" checks: what
// the frame does without a session, the cookie, who may frame the bot, what a
// sibling host can do with the user's cookie, sign-out.
// Selectors are Hermes's own (H:apps/desktop/e2e/core/harness.ts:600-860):
// the composer, the thread viewport and the assistant message roots.
// UI_DESKTOP_WAIT (seconds, default 45): how long /desktop/ may take.
// Exits 1 if any check failed.
import { createHmac, createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";

const require = createRequire("/opt/ui-runner/");
const { chromium } = require("playwright-core");
const CHROMIUM = readFileSync("/etc/hermes/chromium-executable-path", "utf8").trim();

const BASE = (process.env.UI_BASE || "").replace(/\/+$/, "");
const PASSWORD = process.env.ACCESS_PASSWORD || "";
const MESSAGE = process.env.UI_MESSAGE || "Hello! Please reply with one short sentence.";
const EXPECT = process.env.UI_EXPECT || ""; // text the reply must contain ("" = any reply)
const DESKTOP_WAIT = Math.max(1, Number(process.env.UI_DESKTOP_WAIT) || 45) * 1000;
// ---- hosted sign-in (UI_SSO=1) ---------------------------------------------------
const SSO = process.env.UI_SSO === "1";
const SITE = (process.env.UI_SSO_SITE || "").replace(/\/+$/, "");     // the page around the bot
const BOT = (process.env.UI_SSO_BOT || "").replace(/\/+$/, "");       // the bot, as the browser reaches it
const SIBLING = (process.env.UI_SSO_SIBLING || "").replace(/\/+$/, ""); // another host of the same site
const STRANGER = (process.env.UI_SSO_STRANGER || "").replace(/\/+$/, ""); // another site
const BOT_ID = process.env.GATE_BOT_ID || "";
const COOKIE = "__Host-pb_session";
// ---- Hermes Webapp ----------------------------------------------------------------
const COMPOSER = '[data-slot="composer-root"] [contenteditable="true"]';
const VIEWPORT = '[data-slot="aui_thread-viewport"]';
const ASSISTANT = '[data-slot="aui_assistant-message-root"]';
const SPLASH = '[data-slot="discovery-splash-layer"]';
// Hermes's own session cookies (H:hermes_cli/dashboard_auth/cookies.py:36-40). Behind our
// gate the proxy strips Cookie on the Hermes routes, so stale ones must change nothing.
const STALE = ["hermes_session_at", "hermes_session_rt", "hermes_session_provider"];
let failed = 0;
const pass = (m) => console.log(`PASS  ${m}`);
const fail = (m) => { console.log(`FAIL  ${m}`); failed++; };

// A token as the site's controller makes it; ACCESS_PASSWORD is a throwaway here.
function mintToken(ttl = 60) {
  const signed = `v1.${BOT_ID}.${Math.floor(Date.now() / 1000) + ttl}.${randomBytes(16).toString("hex")}`;
  const key = createHash("sha256").update("fugal-bot-gate-sso-v1\0").update(PASSWORD).digest();
  return `${signed}.${createHmac("sha256", key).update(signed).digest("base64url")}`;
}

async function login() {
  const path = SSO ? "/_gate/sso" : "/_gate/login";
  const body = SSO ? { token: mintToken(), next: "/" } : { password: PASSWORD, next: "/" };
  const r = await fetch(`${BASE}${path}`, {
    method: "POST", redirect: "manual",
    headers: { "content-type": "application/x-www-form-urlencoded", ...(SSO ? { origin: SITE } : {}) },
    body: new URLSearchParams(body),
  });
  const c = (r.headers.get("set-cookie") || "").split(";")[0];
  if (r.status !== 303 || !c) throw new Error(`gate sign-in failed: ${r.status}`);
  return c;
}

// Node's fetch lets a test set Origin; a browser would not. -> HTTP status.
async function originProbe(cookie, origin, path = "/api/auth/me") {
  try {
    const r = await fetch(`${BASE}${path}`, { headers: { cookie, ...(origin ? { origin } : {}) }, redirect: "manual" });
    return r.status;
  } catch (e) {
    return `error ${e.message}`;
  }
}

// What the Webapp shows in `view` (the page, or the frame in hosted mode).
const look = (view) => view.evaluate(({ COMPOSER, SPLASH }) => {
  const splash = document.querySelector(SPLASH);
  const box = document.querySelector(COMPOSER);
  const r = box ? box.getBoundingClientRect() : null;
  const hit = r && r.width > 0 ? document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2) : null;
  return {
    path: location.pathname,
    routed: location.hash.startsWith("#/"),
    title: document.title,
    password: !!document.querySelector('input[type="password"]'),
    splash: !!(splash && splash.getBoundingClientRect().width > 0),
    composer: !!box,
    composerFree: !!(hit && box.closest('[data-slot="composer-root"]').contains(hit)),
    text: (document.body.innerText || "").slice(0, 400),
  };
}, { COMPOSER, SPLASH }).catch((e) => ({ path: "", error: e.message }));

// Wait for the chat to be usable; report login and onboarding on the way.
async function webappChecks(page, view, label) {
  let v = await look(view);
  // Also wait for the Webapp's router (its "#/" route): the composer can show a moment before, and
  // an Enter pressed then sends nothing (flake room).
  for (const t0 = Date.now(); !(v.composer && v.composerFree && v.routed) && Date.now() - t0 < 90000;) {
    if (v.path && v.path.startsWith("/login")) break;
    await page.waitForTimeout(1500);
    v = await look(view);
  }
  console.log(`      ${label}: ${JSON.stringify({ ...v, text: (v.text || "").slice(0, 160) })}`);
  if (!(v.path || "").startsWith("/login") && !v.password && v.composer) {
    pass(`D18 webapp-no-login${label === "first open" ? "" : "-" + label}: the Webapp opened behind the gate with no Hermes login (${v.path})`);
  } else fail(`D18 webapp-no-login: ${label}: a Hermes login page or no chat (${v.path}${v.password ? ", password field" : ""})`);
  if (!v.splash && v.composerFree) pass(`D18 webapp-no-onboarding: ${label}: no first-run wizard; the composer takes input`);
  else fail(`D18 webapp-no-onboarding: ${label}: something covers the chat (splash ${v.splash}, composer free ${v.composerFree})`);
  return v.composer && v.composerFree;
}

// The sidebar without the two entries the image hides (bot/webapp-hide-entries.py, same selectors).
async function sidebarCheck(view) {
  const s = await view.evaluate(() => {
    const shown = (el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
    const rows = [...document.querySelectorAll('nav[data-slot="global-nav"] button.portal-nav-row')];
    return {
      rows: rows.filter(shown).map((b) => b.getAttribute("aria-label")),
      market: rows.some((b) => b.getAttribute("aria-label") === "Hermes Market" && shown(b)),
      connections: rows.some((b) => b.getAttribute("data-nav-spot") === "capabilities" && shown(b)),
      style: !!document.querySelector('style[data-fugal-bot="hide-entries"]'),
    };
  }).catch((e) => ({ error: e.message }));
  console.log(`      sidebar: ${JSON.stringify(s)}`);
  if (s.rows && s.rows.length > 0 && s.style && !s.market && !s.connections) {
    pass("webapp-sidebar: the sidebar shows, without Hermes Market and Connections");
  } else fail(`webapp-sidebar: ${s.error || (s.rows && s.rows.length ? `Hermes Market shown ${s.market}, Connections shown ${s.connections}, style block ${s.style}` : "no sidebar rows found")}`);
}

// Send a message from the page; wait for a new assistant message that stops changing.
// The Webapp may reopen the last conversation at "/" and then send from it into a new one
// (final run: the stale-cookie step opened "chat #6", the reply landed in "chat #7", one
// assistant message there against two counted before). So when the thread shown changes
// (the document title moves on), the count starts again from zero.
async function chatRoundTrip(page, view, text) {
  const count = () => view.locator(`${VIEWPORT} ${ASSISTANT}`).count().catch(() => 0);
  const lastText = () => view.locator(`${VIEWPORT} ${ASSISTANT}`).last().innerText().catch(() => "");
  const title = () => view.evaluate(() => document.title).catch(() => "");
  let before = await count();
  const title0 = await title();
  const box = view.locator(COMPOSER).first();
  await box.click();
  await page.keyboard.type(text);
  await page.keyboard.press("Enter");
  let got = "", stable = 0;
  for (const t0 = Date.now(); Date.now() - t0 < 240000;) {
    await page.waitForTimeout(2000);
    if (before > 0 && (await title()) !== title0) before = 0;
    if ((await count()) <= before) continue;
    const now = (await lastText()).trim();
    stable = now && now === got ? stable + 1 : 0;
    got = now;
    if (stable >= 2 && (!EXPECT || got.includes(EXPECT))) return got;
  }
  if (!got) {
    // Nothing came back: say what the page shows, so a lost send can be told from a slow reply.
    const d = await view.evaluate(([vp, composer]) => ({
      users: document.querySelectorAll(`${vp} [data-slot="aui_user-message-root"]`).length,
      lastUser: ([...document.querySelectorAll(`${vp} [data-slot="aui_user-message-root"]`)].pop()?.innerText || "").slice(0, 80),
      composer: (document.querySelector(composer)?.innerText || "").slice(0, 80),
      title: document.title,
    }), [VIEWPORT, COMPOSER]).catch((e) => ({ error: e.message }));
    console.log(`      no reply: ${JSON.stringify(d)} (assistant messages before ${before})`);
  }
  return got ? `(unfinished) ${got}` : "";
}

// ---- hosted: the bot inside a frame on the site's page ---------------------------------
// What the site's page does with the reply of its controller: put the one-time
// token in a hidden form and post it into the frame.
const postToken = (page, next) => page.evaluate(({ action, token, next }) => {
  const f = document.getElementById("botOpen");
  f.action = action; f.target = "fugalbot";
  f.elements.namedItem("token").value = token; f.elements.namedItem("next").value = next;
  f.submit();
}, { action: `${BOT}/_gate/sso`, token: mintToken(), next });

// Post a fresh token into a frame that already shows the bot, and wait until the frame holds the
// new page. Until the navigation commits, the old page still shows a usable composer: a check that
// looks at once finds it, types into the page being replaced, and the keys land in the new Webapp
// while it is still starting, so Enter sends nothing (flake room: the composer was found 23 ms after
// the post, on the old page; the message stayed unsent in the new page's composer).
async function repostToken(page, view, next) {
  await view.evaluate(() => { window.__fugalOldPage = true; }).catch(() => {});
  await postToken(page, next);
  await view.waitForFunction(() => !window.__fugalOldPage && document.readyState !== "loading", null, { timeout: 30000, polling: 100 });
}

async function openFramed(context, page) {
  await page.addInitScript(() => {
    if (window.top !== window) return;
    window.gateMessages = [];
    window.addEventListener("message", (e) => window.gateMessages.push({ origin: e.origin, type: e.data && e.data.type }));
  });
  await page.goto(`${SITE}/bot`, { waitUntil: "domcontentloaded" });
  const frame = page.frame({ name: "fugalbot" });

  // No session yet: the frame must stay on the bot and tell the page around it.
  await page.evaluate((u) => { document.getElementById("botFrame").src = u; }, `${BOT}/`);
  let told = [];
  try {
    await page.waitForFunction(() => window.gateMessages.some((m) => m.type === "fugal-bot:auth-required"), null, { timeout: 20000 });
    told = await page.evaluate(() => window.gateMessages);
  } catch { /* reported below */ }
  const shown = await frame.locator("body").innerText().catch(() => "");
  console.log(`      messages to the page: ${JSON.stringify(told)}; frame at ${frame.url()}`);
  if (told.length === 1 && told[0].origin === BOT && told[0].type === "fugal-bot:auth-required" && frame.url() === `${BOT}/` && /Signing you in/.test(shown)) {
    pass("hosted: a frame without a session stays on the bot, shows \"Signing you in\" and tells the page around it (one message, from the bot's origin)");
  } else fail("hosted: a frame without a session did not report auth-required to the page around it");

  const seen = [];
  page.on("console", (m) => seen.push(`${m.type()}: ${m.text()}`.slice(0, 300)));
  page.on("pageerror", (e) => seen.push(`pageerror: ${String(e).slice(0, 300)}`));
  page.on("requestfailed", (r) => seen.push(`requestfailed: ${r.url().slice(0, 160)} ${r.failure() ? r.failure().errorText : ""}`));
  page.on("response", (r) => { if (r.status() >= 400) seen.push(`http ${r.status()}: ${r.url().slice(0, 160)}`); });
  await postToken(page, "/");
  try {
    await frame.locator(COMPOSER).first().waitFor({ state: "visible", timeout: 60000 });
  } catch (e) {
    // Say what the frame shows instead, so the failure explains itself (Step 4 room).
    const f = page.frame({ name: "fugalbot" }) || frame;
    const text = await f.locator("body").innerText().catch((x) => `(no body: ${x.message})`);
    console.log(`      framed chat did not open; frame at ${f.url()}; it shows: ${JSON.stringify(text.slice(0, 600))}`);
    for (const line of seen.slice(-25)) console.log(`      ${line}`);
    throw e;
  }
  pass("hosted: the token posted into the frame signs it in and the chat opens there");

  const mine = (await context.cookies(BOT)).filter((c) => c.name === COOKIE);
  const c = mine[0] || {};
  console.log(`      cookie: ${JSON.stringify({ ...c, value: c.value ? "(set)" : "" })}`);
  if (mine.length === 1 && c.secure && c.httpOnly && c.sameSite === "Strict" && c.path === "/" && c.domain === new URL(BOT).hostname) {
    pass(`hosted: the browser kept ${COOKIE} (Secure, HttpOnly, SameSite=Strict, Path=/, this host only)`);
  } else fail(`hosted: ${COOKIE} is missing or has the wrong attributes`);
  const elsewhere = [...await context.cookies(SITE), ...await context.cookies(SIBLING), ...await context.cookies(STRANGER)].filter((x) => x.name === COOKIE);
  if (elsewhere.length === 0) pass("hosted: the cookie is not sent to the site, to a sibling host or to another site");
  else fail("hosted: the cookie would be sent to another host");
  return frame;
}

// Run after the chat and desktop checks, with the session cookie still in the browser.
async function hostedBoundaries(browser, context, page) {
  // Who may frame the bot: only the configured page (shown above, the chat ran in it).
  for (const [who, origin] of [["a sibling host of the same site", SIBLING], ["another site", STRANGER]]) {
    const p = await context.newPage();
    const logs = [];
    p.on("console", (m) => logs.push(m.text()));
    await p.goto(`${origin}/`, { waitUntil: "domcontentloaded" });
    await p.evaluate((u) => { document.getElementById("botFrame").src = u; }, `${BOT}/`);
    await p.waitForTimeout(5000);
    const f = p.frame({ name: "fugalbot" });
    const boxes = await f.locator(COMPOSER).count().catch(() => 0);
    const text = await f.locator("body").innerText().catch(() => "");
    const refused = logs.some((l) => /frame-ancestors/.test(l)) || f.url().startsWith("chrome-error:");
    console.log(`      framed by ${origin}: frame at ${f.url()}; ${logs.filter((l) => /frame-ancestors/.test(l)).join(" | ").slice(0, 260)}`);
    if (refused && boxes === 0 && !/Signing you in/.test(text)) pass(`hosted: ${who} cannot frame the bot (frame-ancestors)`);
    else fail(`hosted: ${who} could frame the bot`);

    if (origin === SIBLING) {
      // Any host under the domain may set a cookie for the whole domain. The
      // __Host- name is what keeps a sibling from replacing the session cookie.
      const mine = (await context.cookies(BOT)).find((c) => c.name === COOKIE);
      await p.evaluate((d) => {
        document.cookie = `__Host-pb_session=planted; Domain=${d}; Path=/; Secure`;
        document.cookie = `pb_session=planted; Domain=${d}; Path=/; Secure`;
      }, new URL(SITE).hostname);
      const now = await context.cookies(BOT);
      const kept = now.filter((c) => c.name === COOKIE);
      console.log(`      cookies planted from the sibling host for the whole domain, as the bot's host sees them: ${JSON.stringify(now.filter((c) => c.value === "planted").map((c) => c.name))}`);
      if (mine && kept.length === 1 && kept[0].value === mine.value) pass(`hosted: a sibling host cannot plant or replace ${COOKIE} (a cookie without the prefix it can)`);
      else fail(`hosted: a sibling host changed ${COOKIE}`);

      // Same site, so the browser DOES send the user's cookie from here. The
      // gate must refuse everything but a plain navigation.
      const seen = [];
      p.on("response", (r) => { if (r.url().startsWith(`${BOT}/v1/`)) seen.push(r.status()); });
      await p.evaluate((u) => fetch(`${u}/v1/chat/completions`, {
        method: "POST", mode: "no-cors", credentials: "include", headers: { "content-type": "text/plain" },
        body: JSON.stringify({ model: "hermes-agent", messages: [{ role: "user", content: "from a sibling host" }] }),
      }).then(() => "sent", (e) => `error ${e.message}`), BOT);
      await p.waitForTimeout(1000);
      console.log(`      POST to the bot's API from the sibling host, with the user's cookie -> ${JSON.stringify(seen)}`);
      if (seen.length === 1 && seen[0] === 403) pass("hosted: a sibling host cannot call the bot's API with the user's cookie (403 at the gate)");
      else fail("hosted: a request from a sibling host was not refused by the gate");
      const ws = await p.evaluate((u) => new Promise((resolve) => {
        const w = new WebSocket(`${u.replace(/^http/, "ws")}/desktop/websockify`, ["binary"]);
        w.onopen = () => { w.close(); resolve("opened"); };
        w.onerror = () => resolve("refused");
        setTimeout(() => resolve("timeout"), 8000);
      }), BOT);
      console.log(`      desktop websocket from the sibling host, with the user's cookie -> ${ws}`);
      if (ws === "refused") pass("hosted: a sibling host cannot open the desktop websocket with the user's cookie");
      else fail("hosted: a sibling host opened the desktop websocket");
    }
    await p.close();
  }

  // Sign-out, as the site's page does it when the wallet signs out.
  await page.evaluate((u) => fetch(`${u}/_gate/logout`, { method: "POST", mode: "no-cors", credentials: "include" }).then(() => "ok", (e) => `error ${e.message}`), BOT);
  const left = (await context.cookies(BOT)).filter((c) => c.name === COOKIE);
  if (left.length === 0) pass("hosted: POST /_gate/logout from the site's page removes the cookie");
  else fail("hosted: the cookie is still there after sign-out");

  // Opened directly (not in a frame) without a session: on to the site's page.
  const fresh = await browser.newContext({ ignoreHTTPSErrors: true });
  try {
    const p = await fresh.newPage();
    await p.goto(`${BOT}/`, { waitUntil: "domcontentloaded" });
    await p.waitForURL(`${SITE}/bot`, { timeout: 15000 }).catch(() => {});
    console.log(`      top-level without a session: ended at ${p.url()}`);
    if (p.url() === `${SITE}/bot`) pass("hosted: opened directly without a session, the browser goes to the site's page (GATE_LOGIN_URL)");
    else fail("hosted: opened directly without a session, the browser was not sent to GATE_LOGIN_URL");
  } finally {
    await fresh.close();
  }
}

async function main() {
  const cookie = await login();
  const u = new URL(BASE);

  // The proxy's Origin rule (DESIGN §5.4 step 3), before anything reaches Hermes.
  // The probe calls BASE (the proxy itself, not the TLS edge in front of it in hosted mode), so
  // "same origin" is BASE's own origin; the bot's public origin there is a cross-origin request
  // to this address, which the proxy rightly refuses (Step 4 room).
  const same = await originProbe(cookie, u.origin);
  const none = await originProbe(cookie, "");
  const other = await originProbe(cookie, "https://evil.example");
  console.log(`      /api/auth/me with the gate cookie: same origin -> ${same}, no Origin -> ${none}, https://evil.example -> ${other}`);
  if (same === 200 && none === 200) pass("D18 webapp-origin: same-origin (and Origin-less) requests reach the Webapp's API, signed in");
  else fail(`D18 webapp-origin: same-origin request got ${same}, no Origin got ${none} (want 200)`);
  if (other === 403) pass("D18 webapp-origin: a request with another Origin is refused at the proxy (403)");
  else fail(`D18 webapp-origin: another Origin got ${other} (want 403)`);

  const browser = await chromium.launch({ executablePath: CHROMIUM, headless: true,
    args: ["--no-sandbox", "--disable-dev-shm-usage", ...(SSO ? ["--ignore-certificate-errors"] : [])] });
  try {
    const context = await browser.newContext({ ignoreHTTPSErrors: SSO });
    const page = await context.newPage();
    const logs = [];
    page.on("console", (m) => logs.push(m.text()));
    // `view` is where the bot's pages are: the page itself, or (hosted) the frame on the site's page.
    let view = page.mainFrame();
    if (SSO) {
      view = await openFramed(context, page);
    } else {
      await page.goto(`${BASE}/`, { waitUntil: "domcontentloaded" });
      await page.fill('input[name="password"]', PASSWORD);
      await Promise.all([page.waitForNavigation({ waitUntil: "domcontentloaded" }), page.click('button[type="submit"]')]);
    }
    const usable = await webappChecks(page, view, "first open");
    if (usable) await sidebarCheck(view);
    if (usable) {
      const reply = await chatRoundTrip(page, view, MESSAGE);
      console.log(`      reply in the page: ${JSON.stringify(reply.slice(0, 200))}`);
      if (reply && !reply.startsWith("(unfinished)")) pass(`D18 webapp-chat: a message sent from the page got an assistant reply${EXPECT ? ` containing "${EXPECT}"` : ""}`);
      else fail("D18 webapp-chat: no finished reply in the page within 240 s");
    } else fail("D18 webapp-chat: not tried, the chat was not usable");

    // Stale Hermes cookies on the bot's host (an old session, another deployment): the
    // proxy drops Cookie on the Hermes routes, so the injected token still applies.
    const host = SSO ? BOT : BASE;
    await context.addCookies(STALE.map((name) => ({ name, value: "stale-from-an-old-session", url: host })));
    if (SSO) await repostToken(page, view, "/");
    else await page.goto(`${BASE}/`, { waitUntil: "domcontentloaded" });
    if (await webappChecks(page, view, "stale-cookie")) {
      const reply = await chatRoundTrip(page, view, MESSAGE);
      console.log(`      stale-cookie reply: ${JSON.stringify(reply.slice(0, 200))} (title ${JSON.stringify(await view.evaluate(() => document.title).catch(() => ""))})`);
      if (reply && !reply.startsWith("(unfinished)")) pass("D18 webapp-stale-cookie: with stale Hermes cookies the chat still works, no second login");
      else fail("D18 webapp-stale-cookie: no finished reply with stale Hermes cookies");
    } else fail("D18 webapp-stale-cookie: the chat was not usable with stale Hermes cookies");
    if (logs.length) console.log(`      console (last 6): ${logs.slice(-6).join(" | ").slice(0, 600)}`);
    if (logs.some((l) => /origin not allowed|forbidden origin|401/i.test(l))) {
      console.log(`      console: ${logs.filter((l) => /origin|401|403/i.test(l)).slice(0, 5).join(" | ").slice(0, 400)}`);
    }

    // The desktop page: noVNC connects on its own (the VNC password is in the URL fragment).
    if (SSO) await repostToken(page, view, "/desktop/");   // a fresh token with next=/desktop/, as the site does
    else await page.goto(`${BASE}/desktop/`, { waitUntil: "domcontentloaded" });
    const vncLook = () => view.evaluate(() => ({
      url: location.pathname,
      askedForPassword: !!document.querySelector("#noVNC_credentials_dlg.noVNC_open"),
      canvas: [...document.querySelectorAll("#noVNC_container canvas, canvas")].some((c) => c.width > 100),
      status: (document.querySelector("#noVNC_status")?.textContent || "").trim().slice(0, 80),
    })).catch(() => ({ url: "", askedForPassword: false, canvas: false, status: "(page still loading)" }));
    const connected = (v) => v.url.startsWith("/desktop/") && v.canvas && !v.askedForPassword;
    let vnc = await vncLook();
    for (const t1 = Date.now(); !connected(vnc) && Date.now() - t1 < DESKTOP_WAIT;) {
      await page.waitForTimeout(1000);
      vnc = await vncLook();
    }
    console.log(`      desktop page: ${JSON.stringify(vnc)}`);
    if (connected(vnc)) pass("D18 desktop: /desktop/ connected to the bot's screen without a password prompt");
    else fail("D18 desktop: /desktop/ did not connect");

    if (SSO) await hostedBoundaries(browser, context, page);
  } finally {
    await browser.close();
  }
}

main().then(() => process.exit(failed ? 1 : 0), (e) => { console.log(`FAIL  D18 webapp: ui-check crashed: ${e.message}`); process.exit(1); });

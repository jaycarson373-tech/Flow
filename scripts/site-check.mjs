// Serves public/, then with Playwright: screenshots at 1440/768/390, fails on console errors or horizontal
// scroll. With E2E_RPC/E2E_FLOW/E2E_ROUTER/E2E_POOL_ID set (a local anvil fork with Flow deployed), it also
// drives a real swap through the UI using an injected test wallet that forwards to anvil's unlocked account.
//
//   node scripts/site-check.mjs [outDir]
import { createServer } from "node:http";
import { readFile, mkdir } from "node:fs/promises";
import { extname, join, normalize } from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_PATH || "playwright");

const root = fileURLToPath(new URL("../public/", import.meta.url));
const out = process.argv[2] || fileURLToPath(new URL("../brand/screens/", import.meta.url));
const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".json": "application/json", ".svg": "image/svg+xml", ".jpg": "image/jpeg", ".png": "image/png" };

const server = createServer(async (req, res) => {
  const path = normalize(decodeURIComponent(new URL(req.url, "http://x").pathname)).replace(/^\/+/, "");
  try {
    const file = join(root, path === "" ? "index.html" : path);
    if (!file.startsWith(root)) throw new Error("outside root");
    res.writeHead(200, { "content-type": types[extname(file)] || "application/octet-stream" });
    res.end(await readFile(file));
  } catch {
    res.writeHead(404).end("not found");
  }
}).listen(0);
const base = `http://127.0.0.1:${server.address().port}`;
await mkdir(out, { recursive: true });

const browser = await chromium.launch();
let failed = false;

for (const width of process.env.SKIP_WIDTHS ? [] : [1440, 768, 390]) {
  const page = await browser.newPage({ viewport: { width, height: width === 390 ? 844 : 900 }, deviceScaleFactor: width === 390 ? 2 : 1 });
  const errors = [];
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  page.on("pageerror", (e) => errors.push(String(e)));
  page.on("requestfailed", (r) => errors.push(`request failed: ${r.url()} ${r.failure()?.errorText}`));
  await page.goto(base + "/", { waitUntil: "load" });
  await page.evaluate(() => document.fonts.ready);
  // scroll through so reveals fire and live data lands, then return to the top
  const h = await page.evaluate(() => document.body.scrollHeight);
  for (let y = 0; y < h; y += 500) {
    await page.evaluate((v) => scrollTo(0, v), y);
    await page.waitForTimeout(90);
  }
  await page.waitForTimeout(2500);
  await page.evaluate(() => scrollTo(0, 0));
  await page.waitForTimeout(400);
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  await page.screenshot({ path: join(out, `site-${width}-fold.png`) });
  await page.screenshot({ path: join(out, `site-${width}-full.jpg`), fullPage: true, type: "jpeg", quality: 78 });
  const live = await page.evaluate(() => ({ mid: document.getElementById("s-mid").textContent, twap: document.getElementById("s-twap").textContent, line: document.getElementById("live-line").textContent }));
  console.log(JSON.stringify({ width, overflow, errors, ...live }));
  if (overflow > 0 || errors.length) failed = true;
  await page.close();
}

if (process.env.E2E_RPC) {
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(String(e)));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  const cfg = JSON.parse(await readFile(join(root, "elysium.json"), "utf8"));
  Object.assign(cfg, { rpc: process.env.E2E_RPC, flow: process.env.E2E_FLOW, router: process.env.E2E_ROUTER, poolId: process.env.E2E_POOL_ID });
  await page.route("**/elysium.json", (r) => r.fulfill({ contentType: "application/json", body: JSON.stringify(cfg) }));
  await page.addInitScript(({ rpc, account }) => {
    let id = 0;
    const listeners = {};
    window.ethereum = {
      isTestWallet: true,
      on: (e, f) => ((listeners[e] ||= []).push(f)),
      async request({ method, params = [] }) {
        if (method === "eth_requestAccounts" || method === "eth_accounts") return [account];
        const res = await fetch(rpc, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }) });
        const data = await res.json();
        if (data.error) throw Object.assign(new Error(data.error.message), { data: data.error.data });
        return data.result;
      },
    };
  }, { rpc: process.env.E2E_RPC, account: process.env.E2E_ACCOUNT });
  await page.goto(base + "/#swap", { waitUntil: "load" });
  await page.click("#connect");
  await page.fill("#amount", "0.5");
  await page.waitForFunction(() => document.getElementById("out").textContent !== "—", null, { timeout: 15000 });
  const quoted = await page.textContent("#out");
  await page.click("#action");
  await page.waitForFunction(() => /Swapped/.test(document.getElementById("swap-status").textContent), null, { timeout: 60000 })
    .catch(async (e) => { throw new Error("sell swap: " + (await page.textContent("#swap-status")) + " / button: " + (await page.textContent("#action"))); });
  const statusText = await page.textContent("#swap-status");
  await page.locator("#swap").screenshot({ path: join(out, "swap-e2e.png") });
  // and the other direction, which needs a USDC approval first
  await page.click("#tab-buy");
  await page.fill("#amount", "10");
  await page.waitForFunction(() => document.getElementById("action").textContent === "Approve USDC", null, { timeout: 15000 });
  await page.click("#action");
  await page.waitForFunction(() => document.getElementById("action").textContent === "Swap", null, { timeout: 60000 });
  await page.click("#action");
  await page.waitForFunction(() => /Swapped/.test(document.getElementById("swap-status").textContent), null, { timeout: 60000 });
  const statusBuy = await page.textContent("#swap-status");
  const stats = await page.evaluate(() => ["s-quote", "s-gap", "s-spread", "s-vol", "s-lp"].map((i) => document.getElementById(i).textContent));
  await page.locator("#pool").screenshot({ path: join(out, "pool-e2e.png") });
  console.log(JSON.stringify({ e2e: true, quoted, statusText, statusBuy, stats, errors }));
  if (errors.length) failed = true;
}

await browser.close();
server.close();
process.exit(failed ? 1 : 0);

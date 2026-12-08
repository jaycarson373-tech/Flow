// Shared, dependency-free helpers: config, JSON-RPC, and hand-rolled ABI words.
export const config = await fetch("/elysium.json").then((r) => r.json());
export const ZERO = "0x0000000000000000000000000000000000000000";
export const deployed = Boolean(config.flow && config.router && config.poolId);

export const word = (hex) => hex.replace(/^0x/, "").padStart(64, "0");
export const uint = (n) => BigInt(n).toString(16).padStart(64, "0");
export const addr = (a) => word(a.toLowerCase());
export const bool = (b) => uint(b ? 1 : 0);
export const words = (hex) => (hex.replace(/^0x/, "").match(/.{64}/g) || []).map((w) => BigInt("0x" + w));
export const keyWords = () => addr(ZERO) + addr(config.usdc) + uint(config.pool.fee) + uint(config.pool.tickSpacing) + addr(config.flow);

let id = 0;
export async function rpc(method, params = [], timeout = 6000) {
  const res = await fetch(config.rpc, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }),
    signal: AbortSignal.timeout(timeout),
  });
  if (!res.ok) throw new Error("Elysium RPC " + res.status);
  const data = await res.json();
  if (data.error) {
    const e = new Error(data.error.message || "RPC error");
    e.data = data.error.data;
    throw e;
  }
  return data.result;
}

export const call = (to, data, from, value) =>
  rpc("eth_call", [{ to, data, ...(from ? { from } : {}), ...(value ? { value } : {}) }, "latest"]);

export async function hyperliquidMid() {
  const res = await fetch(config.hyperliquid, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ type: "allMids" }),
    signal: AbortSignal.timeout(6000),
  });
  if (!res.ok) throw new Error("Hyperliquid " + res.status);
  const mid = (await res.json())[config.hlCoin];
  if (!mid) throw new Error("No HYPE mid");
  return Number(mid);
}

/** Ramses V3 USDC/WHYPE 10-minute TWAP, as USD per HYPE. */
export async function oracleUsd() {
  const w = config.oracle.window;
  const data = "0x883bdbfd" + uint(32) + uint(2) + uint(w) + uint(0);
  const out = words(await call(config.oracle.address, data));
  // [offset0, offset1, len, tc0, tc1, len, spl0, spl1]
  const signed = (x) => (x >= 2n ** 255n ? x - 2n ** 256n : x);
  const tc0 = signed(out[3]);
  const tc1 = signed(out[4]);
  const tick = Number(tc1 - tc0) / w;
  const raw = Math.pow(1.0001, tick); // token1 raw per token0 raw (WHYPE per USDC)
  return config.oracle.invert ? 1e12 / raw : raw / 1e12;
}

/** Flow price (USDC raw per HYPE raw, x1e18) to USD per HYPE. */
export const priceUsd = (p) => Number(p) / 1e6;

export const fmtUsd = (x, d = 2) =>
  "$" + Number(x).toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
export const fmtNum = (x, d = 2) => Number(x).toLocaleString("en-US", { maximumFractionDigits: d });
export const fmtUnits = (v, dec, d = 4) => fmtNum(Number(v) / 10 ** dec, d);

export function parseUnits(text, dec) {
  const s = String(text).trim();
  if (!/^\d*(\.\d*)?$/.test(s) || s === "" || s === ".") return null;
  const [w = "0", f = ""] = s.split(".");
  if (f.length > dec) return null;
  return BigInt(w || "0") * 10n ** BigInt(dec) + BigInt((f || "").padEnd(dec, "0") || "0");
}

export function shortAddr(a) {
  return a.slice(0, 6) + "…" + a.slice(-4);
}

export const ERRORS = {
  "0xb915daf5": "The quote is too old, so the pool is halted until the market maker posts again.",
  "0xc3186163": "The market maker hasn’t posted a quote yet.",
  "0x19d5b294": "The pool is paused by the market maker.",
  "0x4326c980": "That’s above the quote’s size limit. Try a smaller amount.",
  "0x9e87fac8": "Swaps are paused by the owner.",
  "0xd64e375e": "The pool isn’t configured yet.",
  "0x8b2024a5": "The market maker doesn’t hold enough inventory for that size.",
  "0x4e86d23a": "The quote moved past your slippage limit, so the swap was cancelled.",
  "0x203d82d8": "The swap deadline passed.",
  "0x0bba69fb": "The HYPE sent doesn’t match the amount.",
};

export function explain(e) {
  const blob = JSON.stringify(e?.data ?? e?.error?.data ?? "") + " " + (e?.message ?? "");
  for (const [sel, text] of Object.entries(ERRORS)) if (blob.includes(sel.slice(2))) return text;
  if (e?.code === 4001) return "Request cancelled in your wallet.";
  return String(e?.shortMessage || e?.message || e).slice(0, 200);
}

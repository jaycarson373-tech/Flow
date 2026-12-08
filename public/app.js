// Live pool stats, addresses, rails text, scroll reveals.
import { config, deployed, call, rpc, words, hyperliquidMid, oracleUsd, priceUsd, fmtUsd, fmtNum, uint, word } from "/lib.js";

const $ = (id) => document.getElementById(id);
const set = (id, text) => { const el = $(id); if (el && el.textContent !== text) el.textContent = text; };

// --- reveals ---------------------------------------------------------------
const io = "IntersectionObserver" in window
  ? new IntersectionObserver((entries) => {
      for (const e of entries) if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); }
    }, { rootMargin: "0px 0px -8% 0px", threshold: 0.08 })
  : null;
document.querySelectorAll(".reveal").forEach((el, i) => {
  el.style.transitionDelay = (i % 4) * 70 + "ms";
  if (io) io.observe(el); else el.classList.add("in");
});

// --- wordmark drift --------------------------------------------------------
const wm = $("wordmark");
if (wm && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
  let ticking = false;
  addEventListener("scroll", () => {
    if (ticking) return;
    ticking = true;
    requestAnimationFrame(() => {
      const r = wm.getBoundingClientRect();
      const p = Math.min(1, Math.max(0, 1 - (r.top + r.height) / (innerHeight + r.height)));
      wm.style.setProperty("--wy", (20 + p * 60).toFixed(1) + "%");
      ticking = false;
    });
  }, { passive: true });
}

// --- rails from config -----------------------------------------------------
const r = config.rails;
const blockSec = 0.114;
const pct = (bps) => fmtNum(bps / 100, 2) + "%";
const railText = {
  age: `Up to ${r.maxQuoteAge} blocks after the quote (about ${fmtNum(r.maxQuoteAge * blockSec, 1)} s)`,
  stale: `Blocks ${r.maxQuoteAge + 1}–${r.staleCutoff} fill at a ${pct(r.fallbackSpreadBps)} minimum spread, then swaps halt`,
  move: `${pct(r.maxMoveBpsPerBlock)} per block since the previous quote`,
  band: `Within ${pct(r.oracleBandBps)} of the ${config.oracle.name.split(" USDC")[0]} ${r.twapWindow / 60}-minute TWAP`,
  share: `${pct(r.protocolShareBps)} of the spread (fixed cap ${pct(r.maxProtocolShareBps)})`,
};
document.querySelectorAll("[data-rail]").forEach((el) => { el.textContent = railText[el.dataset.rail]; });
set("f-share", pct(r.protocolShareBps).replace(".00", ""));

// --- addresses -------------------------------------------------------------
const list = $("addr-list");
const rows = [
  ["Flow hook", config.flow],
  ["FlowRouter", config.router],
  ["Pool id", config.poolId, true],
  ["BurnEngine", config.burnEngine],
  ["$FLOW", config.flowToken],
  ["v4 PoolManager", config.poolManager],
  ["USDC (6 dp)", config.usdc],
  ["WHYPE", config.whype],
  ["Oracle · " + config.oracle.name, config.oracle.address],
];
for (const [label, value, raw] of rows) {
  const div = document.createElement("div");
  const dt = document.createElement("dt");
  dt.textContent = label;
  const dd = document.createElement("dd");
  if (!value) {
    dd.innerHTML = '<span class="pending">At launch</span>';
  } else if (raw) {
    dd.textContent = value;
  } else {
    const a = document.createElement("a");
    a.href = `${config.explorer}/address/${value}`;
    a.rel = "noopener";
    a.target = "_blank";
    a.textContent = value;
    dd.append(a);
  }
  div.append(dt, dd);
  list.append(div);
}

// --- live stats ------------------------------------------------------------
let mid = null;
let twap = null;
let block = null;
let midAt = 0;

async function pollMid() {
  try {
    mid = await hyperliquidMid();
    midAt = Date.now();
    set("s-mid", fmtUsd(mid, 3));
  } catch {
    set("s-mid-n", "Hyperliquid unavailable, retrying");
  }
}

async function pollChain() {
  try {
    const [b, t] = await Promise.all([rpc("eth_blockNumber"), oracleUsd()]);
    block = BigInt(b);
    twap = t;
    set("s-twap", fmtUsd(twap, 3));
    if (mid) set("s-twap-n", `Ramses V3, 10 minutes · ${signedBps((twap - mid) / mid)} vs mid`);
    if (deployed) await pollPool();
    $("live-dot").className = "dot on";
    set("live-line", `Elysium block ${fmtNum(Number(block), 0)} · ${deployed ? "pool live" : "pool not deployed yet"}`);
  } catch {
    $("live-dot").className = "dot warn";
    set("live-line", "Elysium RPC unavailable, retrying");
  }
}

function signedBps(x) {
  const v = Math.round(x * 10_000 * 10) / 10;
  return (v > 0 ? "+" : v < 0 ? "−" : "") + fmtNum(Math.abs(v), 1) + " bps";
}

async function pollPool() {
  const id = word(config.poolId);
  const [q, s, fees] = await Promise.all([
    call(config.flow, "0xb193500b" + id).then(words), // latestQuoteOf
    call(config.flow, "0xb266094f" + id).then(words), // statsOf
    call(config.flow, "0xdcf844a7" + uint(0)).then(words), // protocolFees(native)
  ]);
  const [price, qBlock, spread] = q;
  if (price > 0n) {
    const usd = priceUsd(price);
    const age = Number(block - qBlock);
    set("s-quote", fmtUsd(usd, 3));
    set("s-quote-n", age === 0 ? `Posted in block ${fmtNum(Number(qBlock), 0)}, fills from the next` : `Posted in block ${fmtNum(Number(qBlock), 0)}, ${age} block${age === 1 ? "" : "s"} ago`);
    if (mid) set("s-gap", signedBps((usd - mid) / mid));
    set("s-gap-n", "Flow quote minus Hyperliquid mid");
    set("s-spread", fmtNum(Number(spread), 0));
    set("s-spread-n", age > r.maxQuoteAge ? `Stale: at least ${r.fallbackSpreadBps} bps applies` : "Basis points, each side");
  } else {
    set("s-quote-n", "No quote posted yet");
  }
  const [vol0, vol1, mk0, mk1] = s;
  const px = mid ?? (price > 0n ? priceUsd(price) : 0);
  const volUsd = (Number(vol0) / 1e18) * px + Number(vol1) / 1e6;
  const mkUsd = (Number(mk0) / 1e18) * px + Number(mk1) / 1e6;
  set("s-vol", fmtUsd(volUsd, 0));
  set("s-vol-n", `${fmtNum(Number(s[5]), 0)} fill${s[5] === 1n ? "" : "s"} · ${fmtNum(Number(vol0) / 1e18, 2)} HYPE + ${fmtNum(Number(vol1) / 1e6, 0)} USDC in`);
  set("s-lp", fmtUsd(mkUsd, 2));
  set("s-lp-n", "Spread kept by the market maker’s inventory");
  set("f-fees", fmtNum(Number(fees[0]) / 1e18, 4));

  if (config.burnEngine) {
    const [burned] = await call(config.burnEngine, "0xd89135cd").then(words);
    const [spent] = await call(config.burnEngine, "0x9930115b").then(words);
    const b = Number(burned) / 1e18;
    set("s-burn", fmtNum(b, b < 1000 ? 2 : 0));
    set("s-burn-n", `${fmtNum(Number(spent) / 1e18, 4)} HYPE spent buying $FLOW`);
    set("f-burned", fmtNum(b, 0));
  }
}

if (!deployed) {
  set("s-quote-n", "Hook not deployed yet");
  set("s-gap-n", "Shown once the pool is live");
  set("s-spread-n", "Shown once the pool is live");
  set("s-vol-n", "Shown once the pool is live");
  set("s-lp-n", "Shown once the pool is live");
  set("s-burn-n", "$FLOW not launched yet");
}

function midNote() {
  if (!midAt) return;
  const s = Math.round((Date.now() - midAt) / 1000);
  set("s-mid-n", `HYPE perp on Hyperliquid · ${s < 2 ? "just now" : s + " s ago"}`);
}

await Promise.all([pollMid(), pollChain()]);
setInterval(pollMid, 3000);
setInterval(pollChain, 4000);
setInterval(midNote, 1000);

// Swap card: injected wallet (EIP-6963 or window.ethereum), Elysium 99901, FlowRouter exact-input swaps.
import { config, deployed, call, rpc, words, uint, addr, bool, keyWords, parseUnits, fmtUnits, fmtNum, shortAddr, explain, priceUsd, ZERO } from "/lib.js";

const $ = (id) => document.getElementById(id);
const form = $("swap-form");
const amountEl = $("amount");
const outEl = $("out");
const action = $("action");
const status = $("swap-status");
const connectBtn = $("connect");

const HYPE = { symbol: "HYPE", dec: 18, address: ZERO };
const USDC = { symbol: "USDC", dec: 6, address: config.usdc };

const state = {
  dir: "sell", // sell HYPE (zeroForOne) or buy HYPE
  provider: null,
  account: null,
  chainOk: false,
  slipBps: 50,
  amountIn: null,
  out: null,
  balIn: null,
  allowance: 0n,
  busy: false,
  error: "",
};

const tokIn = () => (state.dir === "sell" ? HYPE : USDC);
const tokOut = () => (state.dir === "sell" ? USDC : HYPE);

// --- wallet discovery --------------------------------------------------------
const announced = [];
addEventListener("eip6963:announceProvider", (e) => announced.push(e.detail));
dispatchEvent(new Event("eip6963:requestProvider"));
const getProvider = () => announced[0]?.provider ?? window.ethereum ?? null;

async function request(method, params = []) {
  return state.provider.request({ method, params });
}

async function connect() {
  state.provider = getProvider();
  if (!state.provider) {
    say("No browser wallet found. Install one that supports custom networks, then reload.");
    return;
  }
  try {
    const [account] = await request("eth_requestAccounts");
    state.account = account;
    await checkChain();
    wire();
    await refresh();
  } catch (e) {
    say(explain(e));
  }
}

let wired = false;
function wire() {
  if (wired || !state.provider.on) return;
  wired = true;
  state.provider.on("accountsChanged", (a) => { state.account = a[0] ?? null; refresh(); });
  state.provider.on("chainChanged", () => { checkChain().then(refresh); });
}

async function checkChain() {
  const id = await request("eth_chainId");
  state.chainOk = BigInt(id) === BigInt(config.chainId);
}

async function switchChain() {
  try {
    await request("wallet_switchEthereumChain", [{ chainId: config.chainHex }]);
  } catch (e) {
    if (e.code !== 4902 && e?.data?.originalError?.code !== 4902) throw e;
    await request("wallet_addEthereumChain", [{
      chainId: config.chainHex,
      chainName: config.chainName,
      nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
      rpcUrls: [config.rpc],
      blockExplorerUrls: [config.explorer],
    }]);
  }
  await checkChain();
}

// --- reads (public RPC, so they work before a wallet connects) ----------------
async function balanceOf(token, who) {
  if (token.address === ZERO) return BigInt(await rpc("eth_getBalance", [who, "latest"]));
  return words(await call(token.address, "0x70a08231" + addr(who)))[0];
}

async function preview(amountIn) {
  const data = "0x602b4bee" + keyWords() + bool(state.dir === "sell") + uint(amountIn);
  return words(await call(config.flow, data))[0];
}

async function quoteInfo() {
  const [price, qBlock, spread] = words(await call(config.flow, "0x7195270a" + config.poolId.slice(2)));
  const block = BigInt(await rpc("eth_blockNumber"));
  return { price, age: Number(block - qBlock), spread: Number(spread) };
}

// --- render -------------------------------------------------------------------
function say(text, link) {
  status.textContent = text;
  if (link) {
    const a = document.createElement("a");
    a.href = link;
    a.target = "_blank";
    a.rel = "noopener";
    a.textContent = " View transaction ↗";
    status.append(a);
  }
}

function minOut() {
  return state.out == null ? null : (state.out * BigInt(10_000 - state.slipBps)) / 10_000n;
}

function render() {
  $("tok-in").textContent = tokIn().symbol;
  $("tok-out").textContent = tokOut().symbol;
  $("tab-sell").setAttribute("aria-selected", String(state.dir === "sell"));
  $("tab-buy").setAttribute("aria-selected", String(state.dir === "buy"));
  $("bal-in").textContent = state.balIn == null ? "Balance —" : "Balance " + fmtUnits(state.balIn, tokIn().dec, 4);
  outEl.textContent = state.out == null ? "—" : fmtUnits(state.out, tokOut().dec, tokOut().dec === 6 ? 2 : 5);
  const m = minOut();
  $("d-min").textContent = m == null ? "—" : `${fmtUnits(m, tokOut().dec, 5)} ${tokOut().symbol}`;
  connectBtn.textContent = state.account ? shortAddr(state.account) : "Connect";

  let label = "Swap";
  let disabled = false;
  if (!state.account) label = "Connect wallet";
  else if (!state.chainOk) label = "Switch to Elysium";
  else if (!deployed) { label = "Opens at launch"; disabled = true; }
  else if (!state.amountIn) { label = "Enter an amount"; disabled = true; }
  else if (state.balIn != null && state.amountIn > state.balIn) { label = `Not enough ${tokIn().symbol}`; disabled = true; }
  else if (state.error) { label = "Unavailable"; disabled = true; }
  else if (tokIn() === USDC && state.allowance < state.amountIn) label = "Approve USDC";
  if (state.busy) { disabled = true; }
  action.textContent = label;
  action.disabled = disabled;
}

let seq = 0;
async function refresh() {
  const mine = ++seq;
  state.amountIn = parseUnits(amountEl.value, tokIn().dec);
  if (state.amountIn === 0n) state.amountIn = null;
  try {
    if (state.account) {
      const [bal, balOut] = await Promise.all([balanceOf(tokIn(), state.account), balanceOf(tokOut(), state.account)]);
      if (mine !== seq) return;
      state.balIn = bal;
      $("bal-out").textContent = "Balance " + fmtUnits(balOut, tokOut().dec, 4);
      if (deployed && tokIn() === USDC) {
        state.allowance = words(await call(config.usdc, "0xdd62ed3e" + addr(state.account) + addr(config.router)))[0];
      }
    }
    if (!deployed) {
      $("d-rate").textContent = "Quote opens at launch";
      state.out = null;
    } else {
      const q = await quoteInfo();
      $("d-spread").textContent = q.price > 0n ? `${q.spread} bps` : "—";
      $("d-age").textContent = q.price > 0n ? `${q.age} block${q.age === 1 ? "" : "s"}` : "—";
      $("d-rate").textContent = q.price > 0n ? `1 HYPE = ${fmtNum(priceUsd(q.price), 4)} USDC` : "No quote yet";
      state.error = "";
      state.out = state.amountIn ? await preview(state.amountIn) : null;
      if (mine !== seq) return;
      if (status.dataset.kind === "preview") say("");
    }
  } catch (e) {
    if (mine !== seq) return;
    state.out = null;
    state.error = explain(e);
    status.dataset.kind = "preview";
    say(state.error);
  }
  render();
}

// --- actions ------------------------------------------------------------------
async function waitFor(hash) {
  for (let i = 0; i < 120; i++) {
    const r = await rpc("eth_getTransactionReceipt", [hash]).catch(() => null);
    if (r) return r;
    await new Promise((res) => setTimeout(res, 1000));
  }
  throw new Error("No receipt after two minutes. Check the explorer.");
}

async function send(tx, pending) {
  const hash = await request("eth_sendTransaction", [{ from: state.account, ...tx }]);
  status.dataset.kind = "tx";
  say(pending, `${config.explorer}/tx/${hash}`);
  const receipt = await waitFor(hash);
  if (receipt.status !== "0x1") throw new Error("The transaction reverted.");
  return hash;
}

async function onAction(e) {
  e.preventDefault();
  if (state.busy) return;
  state.busy = true;
  render();
  try {
    if (!state.account) return await connect();
    if (!state.chainOk) { await switchChain(); return await refresh(); }
    if (tokIn() === USDC && state.allowance < state.amountIn) {
      await send({ to: config.usdc, data: "0x095ea7b3" + addr(config.router) + uint(state.amountIn) }, "Approving USDC…");
      say("USDC approved. Now swap.");
      return await refresh();
    }
    await refresh();
    const m = minOut();
    if (!m) throw new Error(state.error || "No quote available.");
    const deadline = BigInt(Math.floor(Date.now() / 1000) + 300);
    const data = "0x8409da66" + keyWords() + bool(state.dir === "sell") + uint(state.amountIn) + uint(m) + addr(state.account) + uint(deadline);
    const value = tokIn() === HYPE ? "0x" + state.amountIn.toString(16) : "0x0";
    await call(config.router, data, state.account, value); // simulate first: surfaces reverts before signing
    const hash = await send({ to: config.router, data, value }, "Swapping…");
    say(`Swapped. At least ${fmtUnits(m, tokOut().dec, 5)} ${tokOut().symbol} received.`, `${config.explorer}/tx/${hash}`);
    amountEl.value = "";
    await refresh();
  } catch (err) {
    status.dataset.kind = "tx";
    say(explain(err));
  } finally {
    state.busy = false;
    render();
  }
}

// --- wiring -------------------------------------------------------------------
let debounce;
amountEl.addEventListener("input", () => {
  amountEl.value = amountEl.value.replace(/,/g, ".").replace(/[^\d.]/g, "");
  clearTimeout(debounce);
  debounce = setTimeout(refresh, 250);
});
for (const tab of form.querySelectorAll("[data-dir]")) {
  tab.addEventListener("click", () => {
    state.dir = tab.dataset.dir;
    state.balIn = null;
    state.out = null;
    amountEl.value = "";
    say("");
    refresh();
  });
}
for (const b of form.querySelectorAll("[data-slip]")) {
  b.addEventListener("click", () => {
    state.slipBps = Number(b.dataset.slip);
    form.querySelectorAll("[data-slip]").forEach((x) => x.setAttribute("aria-pressed", String(x === b)));
    render();
  });
}
$("bal-in").addEventListener("click", () => {
  if (state.balIn == null) return;
  // keep 0.01 HYPE for gas when selling native HYPE
  const reserve = tokIn() === HYPE ? 10n ** 16n : 0n;
  const v = state.balIn > reserve ? state.balIn - reserve : 0n;
  amountEl.value = (Number(v) / 10 ** tokIn().dec).toFixed(tokIn().dec === 6 ? 2 : 6).replace(/\.?0+$/, "");
  refresh();
});
form.addEventListener("submit", onAction);
connectBtn.addEventListener("click", () => (state.account ? null : connect()));

// reconnect silently if the wallet already authorized this site
const p = getProvider();
if (p) {
  state.provider = p;
  p.request({ method: "eth_accounts" }).then(async (a) => {
    if (a?.[0]) { state.account = a[0]; await checkChain(); wire(); }
    refresh();
  }).catch(() => refresh());
} else {
  refresh();
}
setInterval(() => { if (deployed && !state.busy && document.visibilityState === "visible") refresh(); }, 4000);

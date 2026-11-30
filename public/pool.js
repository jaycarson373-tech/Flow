const rpc = "https://rpc.moderato.tempo.xyz";
const explorer = "https://explore.testnet.tempo.xyz";
const chain = "0xa5bf";
const config = await fetch("/moderato.json").then(r => r.json());
const el = id => document.getElementById(id);
const status = el("pool-status");
const side = el("pool-side");
const storage = "flow.moderato.pending.v1";
const unit = (10n ** 18n).toString(16).padStart(64, "0");

function busy(on) {
  for (const id of ["pool-side","pool-swap","pool-approve","pool-mint"]) el(id).disabled = on;
}
function receiptLink(hash) {
  const a = document.createElement("a");
  a.href = explorer + "/tx/" + hash;
  a.textContent = "View transaction ↗";
  status.append(" ", a);
}
async function readReceipt(hash) {
  const r = await fetch(rpc, {method:"POST",headers:{"Content-Type":"application/json"},
    body: JSON.stringify({jsonrpc:"2.0",id:1,method:"eth_getTransactionReceipt",params:[hash]}),
    signal:AbortSignal.timeout(8000)});
  if (!r.ok) throw Error("Receipt service unavailable");
  const data = await r.json();
  if (data.error) throw Error("Receipt service unavailable");
  return data.result;
}
async function follow(hash) {
  busy(true);
  status.textContent = "Waiting for the testnet receipt.";
  receiptLink(hash);
  for (;;) {
    try {
      const receipt = await readReceipt(hash);
      if (receipt) {
        status.textContent = receipt.status === "0x1" ? "Confirmed on Tempo Moderato." : "The transaction reverted.";
        receiptLink(hash);
        localStorage.removeItem(storage);
        busy(false);
        return;
      }
    } catch { status.textContent = "Waiting for a receipt from the testnet."; receiptLink(hash); }
    await new Promise(r => setTimeout(r, 3500));
  }
}
async function send(action) {
  busy(true);
  try {
    const wallet = window.ethereum;
    if (!wallet) throw Error("Open this page in a browser with an EVM wallet.");
    const request = (method, params = []) => wallet.request({method,params});
    const [account] = await request("eth_requestAccounts");
    if (await request("eth_chainId") !== chain) {
      try { await request("wallet_switchEthereumChain", [{chainId:chain}]); }
      catch (e) {
        if (e.code !== 4902) throw e;
        await request("wallet_addEthereumChain", [{chainId:chain,chainName:"Tempo Moderato",nativeCurrency:{name:"USD",symbol:"USD",decimals:6},rpcUrls:[rpc],blockExplorerUrls:[explorer]}]);
      }
    }
    if (await request("eth_chainId") !== chain) throw Error("Switch to Tempo Moderato and try again.");
    const reverse = side.value === "1";
    let to = config.desk, data = "0x9c991875";
    if (action === "approve") { to = config.tokens[Number(reverse)]; data = "0x095ea7b3"+config.desk.slice(2).padStart(64,"0")+unit; }
    if (action === "swap") data = "0xc506a88a"+(reverse?"0":"1").padStart(64,"0");
    const tx = {from:account,to,data,value:"0x0",chainId:chain};
    await request("eth_call",[tx,"latest"]);
    status.textContent = "Confirm in your testnet wallet.";
    const hash = await request("eth_sendTransaction",[tx]);
    localStorage.setItem(storage,hash);
    await follow(hash);
  } catch (e) {
    status.textContent = e.code === 4001 ? "Request cancelled." : String(e.shortMessage || e.message).slice(0,220);
    busy(false);
  }
}
side.onchange = () => {
  const symbol = side.value === "1" ? "B":"A";
  el("pool-approve").textContent = "Approve 1 " + symbol;
  el("pool-swap").textContent = "Swap 1 " + symbol;
};
for (const action of ["mint","approve","swap"]) el("pool-"+action).onclick = () => send(action);
const pending = localStorage.getItem(storage);
if (/^0x[0-9a-f]{64}$/i.test(pending || "")) void follow(pending);

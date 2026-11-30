const unit = 10n ** 18n;
const byId = (id) => document.getElementById(id);
let age = 0;

function parseUnits(value) {
  if (!/^\d+(\.\d{1,18})?$/.test(value)) return null;
  const [whole, fraction = ""] = value.split(".");
  return BigInt(whole) * unit + BigInt(fraction.padEnd(18, "0"));
}

function display(value) {
  const fraction = (value % unit).toString().padStart(18, "0").replace(/0+$/, "");
  return String(value / unit) + (fraction ? "." + fraction : "");
}

function render() {
  const price = parseUnits(byId("price").value);
  const amount = parseUnits(byId("amount").value);
  const spread = byId("spread").value;
  const valid = price > 0n && amount > 0n && /^\d{1,4}$/.test(spread);
  const expired = age > 2;
  byId("status").textContent = expired ? "Expired" : "Age " + age + (age === 1 ? " block" : " blocks");
  document.querySelectorAll(".blocks i").forEach((bar, i) => bar.classList.toggle("active", i <= age));
  byId("output").textContent = "—";
  if (!valid) {
    byId("detail").textContent = "Enter a positive amount and price (up to 18 decimals), and a whole spread from 0 to 9,999.";
  } else if (expired) {
    byId("detail").textContent = "This quote is too old to fill. Refresh it to start a new block window.";
  } else {
    const forward = byId("side").value === "forward";
    const gross = forward ? amount * price / unit : amount * unit / price;
    const net = gross * (10000n - BigInt(spread)) / 10000n;
    byId("output").textContent = display(net) + (forward ? " B" : " A");
    byId("detail").textContent = "After the maker’s spread, assuming sufficient inventory.";
  }
}
byId("quote").addEventListener("submit", e => e.preventDefault());
byId("quote").addEventListener("input", render);
byId("advance").addEventListener("click", () => { age++; render(); });
byId("refresh").addEventListener("click", () => { age = 0; render(); });
render();

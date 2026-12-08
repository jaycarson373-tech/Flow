#!/usr/bin/env bash
# End-to-end check on a local fork of Elysium, with no private keys anywhere: anvil's unlocked dev accounts
# deploy Flow, fund it with real forked USDC (impersonating a holder), post quotes, and the site's swap card
# trades through FlowRouter in Chromium in both directions.
#   bash scripts/e2e-anvil.sh [screenshot dir]
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=${PORT:-18900}
R=http://127.0.0.1:$PORT
OUT=${1:-brand/screens}
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266   # anvil dev account 0
MM=0x70997970C51812dc3A010C7d01b50e0d17dc79C8         # anvil dev account 1
TAKER=0x90F79bf6EB2c4f870365E785982E1f101E93b906      # anvil dev account 3
USDC=0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65
WHALE=${USDC_WHALE:-0xf70da97812cb96acdf810712aa562db8dfa3dbef}
NATIVE=0x0000000000000000000000000000000000000000

anvil --fork-url "${ELYSIUM_RPC:-https://rpc.elysium.kinetiq.xyz}" --block-time 1 --port "$PORT" --silent &
ANVIL=$!
QUOTER=""
trap 'kill $ANVIL $QUOTER 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do cast chain-id --rpc-url $R >/dev/null 2>&1 && break; sleep 1; done

LOG=$(MARKET_MAKER=$MM forge script script/DeployFlow.s.sol --rpc-url $R --unlocked --sender $DEPLOYER --broadcast 2>&1)
HOOK=$(grep -oE "Flow hook 0x[0-9a-fA-F]{40}" <<<"$LOG" | awk '{print $3}')
ROUTER=$(grep -oE "FlowRouter 0x[0-9a-fA-F]{40}" <<<"$LOG" | tail -1 | awk '{print $2}')
POOL_ID=$(grep -A1 "pool id" <<<"$LOG" | grep -oE "0x[0-9a-f]{64}")
echo "hook $HOOK router $ROUTER pool $POOL_ID"

cast rpc anvil_impersonateAccount $WHALE --rpc-url $R >/dev/null
cast rpc anvil_setBalance $WHALE 0x56BC75E2D63100000 --rpc-url $R >/dev/null
cast send $USDC "transfer(address,uint256)" $MM 20000000000 --from $WHALE --unlocked --rpc-url $R >/dev/null
cast send $USDC "transfer(address,uint256)" $TAKER 500000000 --from $WHALE --unlocked --rpc-url $R >/dev/null
cast send $USDC "approve(address,uint256)" $HOOK 100000000000 --from $MM --unlocked --rpc-url $R >/dev/null
cast send $HOOK "deposit(address,uint256)" $NATIVE 100000000000000000000 --value 100ether --from $MM --unlocked --rpc-url $R >/dev/null
cast send $HOOK "deposit(address,uint256)" $USDC 5800000000 --from $MM --unlocked --rpc-url $R >/dev/null

KEY="($NATIVE,$USDC,0,1,$HOOK)"
( while true; do
    P=$(cast call $HOOK "oraclePrice(bytes32)(uint256)" $POOL_ID --rpc-url $R | awk '{print $1}')
    cast send $HOOK "setQuote((address,address,uint24,int24,address),uint256,uint32,uint128,uint128)" "$KEY" "$P" 25 0 0 \
      --from $MM --unlocked --rpc-url $R >/dev/null 2>&1 || true
    sleep 1
  done ) &
QUOTER=$!
sleep 3

SKIP_WIDTHS=1 E2E_RPC=$R E2E_FLOW=$HOOK E2E_ROUTER=$ROUTER E2E_POOL_ID=$POOL_ID E2E_ACCOUNT=$TAKER \
  node scripts/site-check.mjs "$OUT"

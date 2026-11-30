"""Deploy & exercise Flow with faucet funds on Tempo Moderato. Requires cast, built artifacts and an encrypted test signer."""
import argparse
import fcntl
import json
from pathlib import Path
import re
import subprocess

RPC = "https://rpc.moderato.tempo.xyz"
CHAIN = 42431
FACTORY = "0x4e59b44847b379578588920cA78FbF26c0B4956C"
UNIT = 10**18
KEY_TYPE = "(address,address,uint24,int24,address)"

def cast(*args):
    result = subprocess.run(["cast", *map(str, args)], stdout=subprocess.PIPE, text=True)
    if result.returncode:
        raise RuntimeError("cast " + str(args[0]) + " failed. Check the journal before retrying.")
    return result.stdout.strip()

def main():
    cli = argparse.ArgumentParser(description=__doc__)
    for arg in ("artifacts", "keystore", "password-file", "journal"):
        cli.add_argument("--" + arg, type=Path, required=True)
    opt = cli.parse_args()
    filename = opt.journal
    lock = filename.with_suffix(".lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if int(cast("chain-id", "--rpc-url", RPC)) != CHAIN:
        raise RuntimeError("Unexpected chain")
    signer = ["--keystore", opt.keystore, "--password-file", opt.password_file]
    wallet = cast("wallet", "address", *signer)
    state = json.loads(filename.read_text()) if filename.exists() else {
        "chainId": CHAIN, "operator": wallet, "transactions": {}}
    if state["chainId"] != CHAIN or state["operator"] != wallet:
        raise RuntimeError("Wrong journal or signer")
    def save():
        tmp = filename.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, indent=2) + "\n")
        tmp.replace(filename)
    def call(to, signature, *values):
        return cast("call", to, signature, *values, "--rpc-url", RPC).split()[0]
    def send(name, *args):
        txs = state["transactions"]
        if name not in txs:
            nonce = int(cast("nonce", wallet, "--block", "pending", "--rpc-url", RPC))
            # Sign first so a timeout during submission always has a known transaction hash.
            raw = cast("mktx", "--chain", CHAIN, "--rpc-url", RPC, "--nonce", nonce, *signer, *args)
            txhash = cast("keccak", raw)
            txs[name] = {"hash": txhash, "nonce": nonce}
            save()
            cast("publish", raw, "--async", "--rpc-url", RPC)
        tx = txs[name]
        receipt = json.loads(cast("receipt",tx["hash"],"--rpc-url", RPC,"--confirmations",1,"--json"))
        if int(receipt["status"],16) != 1: raise RuntimeError(name + " reverted: " + tx["hash"])
        tx["block"] = int(receipt["blockNumber"],16)
        if receipt.get("contractAddress"): tx["contract"] = receipt["contractAddress"]
        save()
        print(name, tx["hash"], flush=True)
        return tx
    def init(name, signature, *args):
        bytecode = json.loads((opt.artifacts/(name+".sol")/(name+".json")).read_text())["bytecode"]["object"]
        return bytecode + cast("abi-encode",signature,*args)[2:]
    def deploy(label, contract, signature, *args):
        return send(label, "--create", init(contract,signature,*args))["contract"]
    manager = deploy("manager","PoolManager","args(address)",wallet)
    router = deploy("testRouter","PoolSwapTest","args(address)",manager)
    tokens = sorted([deploy(k,"TestERC20","args(uint256)",10000*UNIT) for k in ("testA","testB")],key=str.lower)
    if cast("code",FACTORY,"--rpc-url",RPC) == "0x": raise RuntimeError("CREATE2 factory missing")
    if "hook" not in state:
        creation = init("Flow","args(address,address,address,uint64)",manager,wallet,wallet,64)
        match = cast("create2","--ends-with","0888","--init-code",creation)
        state["hook"] = re.search(r"Address: (0x[0-9a-fA-F]{40})",match)[1]
        state["salt"] = re.search(r"Salt: (0x[0-9a-fA-F]{64})",match)[1]
        save()
    hook = state["hook"]
    creation = init("Flow","args(address,address,address,uint64)",manager,wallet,wallet,64)
    send("hook",FACTORY,state["salt"] + creation[2:])
    if call(hook,"poolManager()(address)").lower() != manager.lower(): raise RuntimeError("Wrong manager")
    key = "(" + ",".join([*tokens,"3000","60",hook]) + ")"
    state["poolId"] = cast("keccak",cast("abi-encode","f("+KEY_TYPE+")",key))
    state["tokens"] = tokens
    send("initialize",manager,"initialize("+KEY_TYPE+",uint160)",key,2**96)
    for i,token in enumerate(tokens):
        send("approveInventory"+str(i),token,"approve(address,uint256)",hook,500*UNIT)
        send("deposit"+str(i),hook,"deposit(address,uint256)",token,500*UNIT)
        send("approveTestRouter"+str(i),token,"approve(address,uint256)",router,(i+1)*UNIT)
    def balance(token): return int(call(token,"balanceOf(address)(uint256)",wallet))
    def inventory(token): return int(call(hook,"inventoryOf(address)(uint256)",token))
    for i,side,limit,expected in [(0,"true",4295128740,199*UNIT//100),(1,"false",1461446703485210103287273052203988822378723970341,995*UNIT//1000)]:
        label = "swap"+str(i)
        if label in state.get("checks",{}): continue
        token_in,token_out = tokens[i],tokens[1-i]
        amount = (i+1)*UNIT
        if label+"Before" not in state:
            state[label+"Before"] = [balance(token_in), balance(token_out),inventory(token_in),inventory(token_out)]
            save()
        send("quote"+str(i),hook,"setQuote("+KEY_TYPE+",uint256,uint32,uint128,uint128)",key,2*UNIT,50,5*UNIT,5*UNIT)
        tx = send(label,router,"swap("+KEY_TYPE+",(bool,int256,uint160),(bool,bool),bytes)",key,
                  f"({side},{-amount},{limit})","(false,false)","0x")
        after = [balance(token_in),balance(token_out),inventory(token_in),inventory(token_out)]
        delta = [y-x for x,y in zip(state[label+"Before"],after)]
        if delta != [-amount,expected,amount,-expected]: raise RuntimeError("Unexpected wallet/inventory deltas: "+str(delta))
        state.setdefault("checks",{})[label]={"hash":tx["hash"],"amountIn":str(amount),"amountOut":str(expected),"walletAndInventoryMatched":True}
        save()

    desk = deploy("desk","ModeratoDesk","args(address,address,address,address)",hook,router,*tokens)
    send("enableDesk",hook,"setMarketMaker(address)",desk)
    send("mintPair",desk,"mintPair()")
    send("approveDesk",tokens[0],"approve(address,uint256)",desk,UNIT)
    if "deskSwap" not in state["checks"]:
        if "deskBefore" not in state:
            state["deskBefore"] = [balance(tokens[0]), balance(tokens[1])]
            save()
        tx = send("deskSwap",desk,"swapOne(bool)","true")
        before = state["deskBefore"]
        if balance(tokens[0]) != before[0]-UNIT or balance(tokens[1]) != before[1]+199*UNIT//100:
            raise RuntimeError("Desk swap balance mismatch")
        state["checks"]["deskSwap"] = {"hash":tx["hash"],"walletMatched":True}
        save()

if __name__ == "__main__":
    main()

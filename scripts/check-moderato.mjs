// Verify the four recorded swaps and the testnet deployment without a signer.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
const deployment = JSON.parse(await readFile(new URL('../public/moderato.json',import.meta.url)));
async function rpc(method,params) {
  const response=await fetch('https://rpc.moderato.tempo.xyz',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({jsonrpc:'2.0',id:1,method,params}),signal:AbortSignal.timeout(15000)});
  if(!response.ok)throw Error('Moderato RPC returned '+response.status);
  const reply=await response.json();
  if(reply.error)throw Error(reply.error.message);
  return reply.result;
}
assert.equal(Number(await rpc('eth_chainId',[])),deployment.chainId);
for(const key of ['hook','manager','router','desk']){
  assert.notEqual(await rpc('eth_getCode',[deployment[key],'latest']),'0x',key+' has no code');
}
for(const [name,swap] of Object.entries(deployment.checks)){
  const receipt=await rpc('eth_getTransactionReceipt',[swap.hash]);
  assert.equal(receipt?.status,'0x1',name+' missing or reverted');
  assert(receipt.logs.some(log=>log.address.toLowerCase()===deployment.hook.toLowerCase()),name+' has no event from this hook');
  console.log(name,'confirmed at block',Number(receipt.blockNumber));
}

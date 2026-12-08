// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HookMiner} from "../test/utils/HookMiner.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {Flow} from "../src/Flow.sol";
import {FlowRouter} from "../src/FlowRouter.sol";
import {BurnEngine} from "../src/BurnEngine.sol";
import {IFlow} from "../src/interfaces/IFlow.sol";
import {ElysiumConfig} from "./ElysiumConfig.sol";

/// @notice Deploys Flow on Elysium: mines a CREATE2 salt so the hook address carries its permission flags,
///         deploys the hook and the router, initializes the native HYPE / USDC pool, sets its safety rails,
///         and (if FLOW_TOKEN is set) deploys the BurnEngine and points protocol fees at it.
///
///         Dry run against a fork (no key, nothing broadcast):
///           forge script script/DeployFlow.s.sol --fork-url $ELYSIUM_RPC --sender <deployer>
///         Real deploy (keystore, never a raw key in env):
///           forge script script/DeployFlow.s.sol --rpc-url $ELYSIUM_RPC --account <keystore> --broadcast
///
///         Env: MARKET_MAKER (required), OWNER (default: the broadcaster), FLOW_TOKEN, ENGINE_OWNER,
///              ENGINE_OPERATOR, PROTOCOL_SHARE_BPS (default 2000).
contract DeployFlow is Script, ElysiumConfig {
    using PoolIdLibrary for PoolKey;

    function run() external returns (Flow flow, FlowRouter router, PoolKey memory key) {
        require(block.chainid == CHAIN_ID, "DeployFlow: not Elysium (99901)");
        address deployer = msg.sender;
        address marketMaker = vm.envAddress("MARKET_MAKER");
        address finalOwner = vm.envOr("OWNER", deployer);
        address flowToken = vm.envOr("FLOW_TOKEN", address(0));

        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        // the broadcaster owns the hook during setup, then hands it to OWNER
        bytes memory args = abi.encode(IPoolManager(POOL_MANAGER), deployer, marketMaker);
        (address hookAddr, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, type(Flow).creationCode, args);
        console2.log("mined salt", uint256(salt));
        console2.log("hook address", hookAddr);

        key = hypeUsdcKey(hookAddr);
        IFlow.PoolConfig memory cfg = defaultConfig();
        cfg.protocolShareBps = uint32(vm.envOr("PROTOCOL_SHARE_BPS", uint256(cfg.protocolShareBps)));

        vm.startBroadcast();
        flow = new Flow{salt: salt}(IPoolManager(POOL_MANAGER), deployer, marketMaker);
        require(address(flow) == hookAddr, "DeployFlow: address mismatch");
        router = new FlowRouter(IPoolManager(POOL_MANAGER));

        flow.setPoolConfig(key, cfg);
        uint256 price = flow.oraclePrice(key.toId()); // USDC raw per HYPE raw, 1e18
        // the pool's own curve is never used (the hook fills every swap); start it near the market anyway
        uint160 sqrtPriceX96 = uint160(FixedPointMathLib.sqrt((price << 192) / 1e18));
        IPoolManager(POOL_MANAGER).initialize(key, sqrtPriceX96);

        if (flowToken != address(0)) {
            BurnEngine engine = new BurnEngine(
                POOL_MANAGER,
                flowToken,
                vm.envOr("ENGINE_OWNER", finalOwner),
                vm.envOr("ENGINE_OPERATOR", finalOwner),
                vm.envOr("MAX_PER_RUN", uint256(25 ether)),
                vm.envOr("COOLDOWN", uint256(1 hours)),
                vm.envOr("STALE_AFTER", uint256(1 days))
            );
            flow.setFeeSink(address(engine));
            console2.log("BurnEngine", address(engine));
        }
        if (finalOwner != deployer) flow.transferOwnership(finalOwner);
        vm.stopBroadcast();

        console2.log("Flow hook", address(flow));
        console2.log("FlowRouter", address(router));
        console2.log("pool id");
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("oracle TWAP price (USDC raw per HYPE raw, 1e18)", price);
        console2.log("deploy block", block.number);
    }
}

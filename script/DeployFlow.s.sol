// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Flow} from "../src/Flow.sol";

/// @notice Mines a salt so Flow deploys at an address whose flags match its permissions, then
///         deploys it via CREATE2. Set POOL_MANAGER, OWNER, MARKET_MAKER, MAX_QUOTE_AGE in env.
contract DeployFlow is Script {
    // Canonical CREATE2 deployer (same address on most chains).
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function run() external returns (Flow flow) {
        address manager = vm.envAddress("POOL_MANAGER");
        address owner = vm.envOr("OWNER", msg.sender);
        address marketMaker = vm.envAddress("MARKET_MAKER");
        uint64 maxQuoteAge = uint64(vm.envOr("MAX_QUOTE_AGE", uint256(2)));

        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(IPoolManager(manager), owner, marketMaker, maxQuoteAge);
        (address hookAddr, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(Flow).creationCode, args);

        vm.startBroadcast();
        flow = new Flow{salt: salt}(IPoolManager(manager), owner, marketMaker, maxQuoteAge);
        vm.stopBroadcast();

        require(address(flow) == hookAddr, "DeployFlow: address mismatch");
        console2.log("Flow deployed at", address(flow));
    }
}

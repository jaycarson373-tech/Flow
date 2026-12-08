// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IFlow} from "../src/interfaces/IFlow.sol";

/// @notice Elysium (Kinetiq, chainId 99901) addresses and Flow's launch parameters, shared by the deploy
///         script and the fork tests.
abstract contract ElysiumConfig {
    uint256 internal constant CHAIN_ID = 99901;
    address internal constant POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65; // 6 decimals
    /// @dev Ramses V3 USDC/WHYPE CL pool (factory 0x29cd8852FF040CfE74fb20277A121eD1293AFb41). token0 is USDC,
    ///      so its price is WHYPE per USDC and Flow reads it inverted.
    address internal constant RAMSES_USDC_WHYPE = 0xD329b88BA62483918c3F6c9421178345cF9EEBc2;
    address internal constant MONTRA_FACTORY = 0x38D3ef3A06D18fA3286Fb5dEAfe611be725fcD15;

    uint24 internal constant POOL_FEE = 0; // the hook prices every swap; the pool's own fee is unused
    int24 internal constant TICK_SPACING = 1;

    function hypeUsdcKey(address hook) internal pure returns (PoolKey memory) {
        // native HYPE (address 0) always sorts first
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), POOL_FEE, TICK_SPACING, IHooks(hook));
    }

    /// @notice Launch rails. Elysium blocks are ~0.114 s (1000 blocks took 114 s on 2026-12-08).
    function defaultConfig() internal pure returns (IFlow.PoolConfig memory c) {
        c.maxQuoteAge = 30; // ~3.4 s of normal fills per quote
        c.staleCutoff = 300; // ~34 s at the fallback spread, then the pool halts
        c.fallbackSpreadBps = 100; // 1% while the quote is stale
        c.maxMoveBpsPerBlock = 30; // 0.3% per block, ~2.6% per second
        c.protocolShareBps = 2000; // 20% of the spread buys and burns $FLOW
        c.oracle = RAMSES_USDC_WHYPE;
        c.twapWindow = 600; // 10-minute TWAP
        c.oracleBandBps = 300; // quotes must sit within 3% of it
        c.invertOracle = true;
        c.enabled = true;
    }
}

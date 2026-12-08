// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @notice The `observe` function shared by Uniswap v3 and Ramses V3 concentrated-liquidity pools.
interface IObservablePool {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @title TwapOracle
/// @notice Reads a time-weighted average price from a Uniswap v3-style pool and returns it in Flow's price
///         units: raw token1-per-token0 scaled by 1e18. Both pools must pair tokens with the same decimals
///         (native HYPE and WHYPE are both 18), so raw ratios carry over directly.
library TwapOracle {
    uint256 internal constant WAD = 1e18;

    function price(address pool, uint32 window, bool invert) internal view returns (uint256) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        (int56[] memory cumulatives,) = IObservablePool(pool).observe(secondsAgos);
        int56 delta = cumulatives[1] - cumulatives[0];
        int56 w = int56(uint56(window));
        int24 tick = int24(delta / w);
        if (delta < 0 && delta % w != 0) tick--; // round toward negative infinity
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(tick);
        uint256 priceX128 = FullMath.mulDiv(sqrtP, sqrtP, 1 << 64); // oracle token1 per token0, X128
        return invert ? FullMath.mulDiv(1 << 128, WAD, priceX128) : FullMath.mulDiv(priceX128, WAD, 1 << 128);
    }
}

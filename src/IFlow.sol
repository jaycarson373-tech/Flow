// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

/// @title IFlow — a per-block market-maker-quoted AMM hook for Uniswap v4.
interface IFlow {
    /// @notice A market maker's quote for one pool.
    /// @param price      token1 per token0, in raw units scaled by 1e18 (amountOut1 = amountIn0 * price / 1e18).
    /// @param blockNumber the block the quote was posted in; swaps require it to be fresh.
    /// @param spreadBps  the taker spread, in basis points, taken off every fill.
    /// @param maxSize0   max token0 that may be the INPUT of a single swap (0 = unlimited).
    /// @param maxSize1   max token1 that may be the INPUT of a single swap (0 = unlimited).
    /// @param enabled    whether the pool accepts swaps.
    struct Quote {
        uint256 price;
        uint64 blockNumber;
        uint32 spreadBps;
        uint128 maxSize0;
        uint128 maxSize1;
        bool enabled;
    }

    event MarketMakerSet(address indexed marketMaker);
    event MaxQuoteAgeSet(uint64 blocks);
    event PausedSet(bool paused);
    event Quoted(PoolId indexed id, uint256 price, uint32 spreadBps, uint64 blockNumber);
    event PoolEnabled(PoolId indexed id, bool enabled);
    event Deposited(Currency indexed currency, uint256 amount);
    event Withdrawn(Currency indexed currency, address indexed to, uint256 amount);
    event Filled(PoolId indexed id, bool zeroForOne, uint256 amountIn, uint256 amountOut);

    function setQuote(PoolKey calldata key, uint256 price, uint32 spreadBps, uint128 maxSize0, uint128 maxSize1)
        external;
    function setEnabled(PoolKey calldata key, bool enabled) external;
    function quoteOf(PoolId id) external view returns (Quote memory);
    function previewSwap(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        returns (uint256 amountOut);
}

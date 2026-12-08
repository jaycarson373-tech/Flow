// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

/// @title IFlow: a per-block market-maker-quoted AMM hook for Uniswap v4.
interface IFlow {
    /// @notice A market maker's quote for one pool.
    /// @param price       token1 per token0, in raw units scaled by 1e18 (amountOut1 = amountIn0 * price / 1e18).
    /// @param blockNumber the block the quote was posted in. It becomes effective in the NEXT block.
    /// @param spreadBps   the taker spread, in basis points, taken off every fill.
    /// @param maxSize0    max token0 that may be the INPUT of a single swap (0 = unlimited).
    /// @param maxSize1    max token1 that may be the INPUT of a single swap (0 = unlimited).
    struct Quote {
        uint256 price;
        uint64 blockNumber;
        uint32 spreadBps;
        uint128 maxSize0;
        uint128 maxSize1;
    }

    /// @notice Per-pool safety rails, set by the owner within hard bounds.
    /// @param maxQuoteAge        a quote fills normally while `block.number - quote.blockNumber <= maxQuoteAge`.
    /// @param staleCutoff        between maxQuoteAge and staleCutoff the pool fills at `fallbackSpreadBps`;
    ///                           past staleCutoff (or if fallbackSpreadBps == 0) swaps halt.
    /// @param fallbackSpreadBps  the wide spread charged on a stale-but-not-dead quote (0 = halt instead).
    /// @param maxMoveBpsPerBlock a new quote may move at most this far from the previous one, per block elapsed.
    /// @param protocolShareBps   share of the spread that goes to the protocol. It accrues in currency0, which
    ///                           must be native HYPE when this is non-zero.
    /// @param oracle             a Uniswap v3 / Ramses V3 pool for the same pair (address(0) = no oracle band).
    /// @param twapWindow         seconds of TWAP read from `oracle`.
    /// @param oracleBandBps      a new quote must sit within this distance of the TWAP.
    /// @param invertOracle       true when the oracle pool's token0 is this pool's currency1.
    /// @param enabled            whether the pool accepts swaps.
    struct PoolConfig {
        uint32 maxQuoteAge;
        uint32 staleCutoff;
        uint32 fallbackSpreadBps;
        uint32 maxMoveBpsPerBlock;
        uint32 protocolShareBps;
        address oracle;
        uint32 twapWindow;
        uint32 oracleBandBps;
        bool invertOracle;
        bool enabled;
    }

    /// @notice Cumulative per-pool counters, for dashboards.
    struct PoolStats {
        uint128 volume0; // token0 that entered the pool as swap input
        uint128 volume1; // token1 that entered the pool as swap input
        uint128 makerSpread0; // spread kept by the market maker, in token0
        uint128 makerSpread1; // spread kept by the market maker, in token1
        uint128 protocolFees0; // spread owed to the protocol (always token0)
        uint64 fills;
        uint64 staleFills; // fills that used the fallback spread
    }

    event MarketMakerSet(address indexed marketMaker);
    event PausedSet(bool paused);
    event FeeSinkSet(address indexed sink);
    event OwnershipTransferred(address indexed newOwner);
    event PoolConfigured(PoolId indexed id, PoolConfig config);
    event Quoted(PoolId indexed id, uint256 price, uint32 spreadBps, uint64 blockNumber);
    event PoolEnabled(PoolId indexed id, bool enabled);
    event Deposited(Currency indexed currency, uint256 amount);
    event Withdrawn(Currency indexed currency, address indexed to, uint256 amount);
    event Filled(
        PoolId indexed id, bool zeroForOne, uint256 amountIn, uint256 amountOut, uint256 protocolFee, bool stale
    );
    event ProtocolFeesCollected(Currency indexed currency, address indexed sink, uint256 amount);

    function setQuote(PoolKey calldata key, uint256 price, uint32 spreadBps, uint128 maxSize0, uint128 maxSize1)
        external;
    function setEnabled(PoolKey calldata key, bool enabled) external;
    function quoteOf(PoolId id) external view returns (Quote memory);
    function previewSwap(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        returns (uint256 amountOut);
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "./BaseHook.sol";
import {IFlow} from "./interfaces/IFlow.sol";
import {CurrencySettler} from "./libraries/CurrencySettler.sol";
import {TwapOracle} from "./libraries/TwapOracle.sol";

import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title Flow
/// @notice A "prop AMM" Uniswap v4 hook: a market maker posts a quote every block and every swap fills
///         against it instead of a passive constant-product curve. Any v4 router can swap the pool like a
///         normal pool; public liquidity provision is disabled.
///
///         Safety rails on the market maker (all enforced on-chain):
///         1. Next-block commit. A quote posted in block N is first usable in block N+1, so the market
///            maker cannot react to a swap in the same block it lands.
///         2. Move bound. A new quote may move at most `maxMoveBpsPerBlock` per block elapsed since the
///            previous quote.
///         3. Staleness. Past `maxQuoteAge` blocks the pool fills only at a wide fallback spread, and
///            past `staleCutoff` blocks it halts.
///         4. Oracle band. When a Uniswap v3 / Ramses V3 pool exists for the pair, every new quote must sit
///            within `oracleBandBps` of its TWAP.
///         5. Spread cap. The market maker's spread is capped at MAX_SPREAD_BPS.
///
///         Fee flywheel: `protocolShareBps` of every fill's spread (capped at MAX_PROTOCOL_SHARE_BPS)
///         accrues to the protocol in currency0 (native HYPE) and can be pushed by anyone to `feeSink`,
///         a BurnEngine that buys and burns $FLOW.
/// @dev    Exact-input swaps only. Inventory is held as ERC-6909 claims inside the PoolManager. Prices are
///         raw token1-per-token0 scaled 1e18.
contract Flow is BaseHook, IFlow, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using CurrencySettler for Currency;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;

    /// @notice Hard caps the owner cannot exceed.
    uint256 public constant MAX_SPREAD_BPS = 1_000; // 10%
    uint256 public constant MAX_FALLBACK_SPREAD_BPS = 1_000; // 10%
    uint256 public constant MAX_PROTOCOL_SHARE_BPS = 5_000; // half of the spread
    uint256 public constant MAX_MOVE_BPS_PER_BLOCK = 1_000; // 10% per block
    uint256 public constant MAX_QUOTE_AGE = 1_000; // blocks
    uint256 public constant MAX_STALE_CUTOFF = 100_000; // blocks
    uint256 public constant MIN_TWAP_WINDOW = 60; // seconds
    uint256 public constant MAX_TWAP_WINDOW = 1 days;
    uint256 public constant MIN_ORACLE_BAND_BPS = 10;
    uint256 public constant MAX_ORACLE_BAND_BPS = 2_000;

    address public owner;
    address public marketMaker;
    bool public paused;
    /// @notice Where protocol fees go (the $FLOW BurnEngine). Settable exactly once.
    address public feeSink;
    /// @notice Protocol fees accrued (as claims inside the PoolManager) and not yet collected.
    mapping(Currency => uint256) public protocolFees;

    mapping(PoolId => Quote) internal _current;
    mapping(PoolId => Quote) internal _next;
    mapping(PoolId => PoolConfig) internal _configs;
    mapping(PoolId => PoolStats) internal _stats;

    error NotOwner();
    error NotMarketMaker();
    error ZeroAddress();
    error Paused();
    error ExactOutputNotSupported();
    error PoolDisabled();
    error PoolNotConfigured();
    error StaleQuote();
    error NoQuote();
    error ZeroPrice();
    error SwapTooLarge();
    error InsufficientInventory();
    error SpreadTooHigh();
    error QuoteMovedTooFast(uint256 previous, uint256 proposed);
    error OutsideOracleBand(uint256 twap, uint256 proposed);
    error BadConfig();
    error BadValue();
    error FeeSinkAlreadySet();
    error NoFeeSink();
    error ReentrantCall();

    uint256 private _locked = 1;

    struct Fill {
        uint256 amountOut;
        uint256 protocolFee; // in currency0
        uint256 makerSpread; // in the output currency
        bool stale;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyMarketMaker() {
        if (msg.sender != marketMaker) revert NotMarketMaker();
        _;
    }

    modifier nonReentrant() {
        if (_locked != 1) revert ReentrantCall();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(IPoolManager _poolManager, address _owner, address _marketMaker) BaseHook(_poolManager) {
        if (_owner == address(0) || _marketMaker == address(0)) revert ZeroAddress();
        owner = _owner;
        marketMaker = _marketMaker;
        emit OwnershipTransferred(_owner);
        emit MarketMakerSet(_marketMaker);
    }

    // --- hook wiring ---------------------------------------------------------
    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeSwap = true; // price every swap against the live quote
        p.beforeSwapReturnDelta = true; // take over the swap delta (custom curve)
        p.beforeAddLiquidity = true; // and reject any public liquidity
    }

    /// @notice Price the swap against the effective quote and fill it from inventory.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (paused) revert Paused();
        if (params.amountSpecified >= 0) revert ExactOutputNotSupported();

        PoolId id = key.toId();
        uint256 amountIn = uint256(-params.amountSpecified);
        if (amountIn > uint256(uint128(type(int128).max))) revert SwapTooLarge();
        Fill memory f = _fill(id, params.zeroForOne, amountIn);

        (Currency input, Currency output) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);

        // The output (plus a protocol fee paid in the output currency) must come from the maker's inventory,
        // never from fees already owed to the protocol.
        uint256 owedOut = f.amountOut + (params.zeroForOne ? 0 : f.protocolFee);
        if (_available(output) < owedOut) revert InsufficientInventory();

        // Flow is the counterparty: take the input as claims, pay the output by burning claims.
        input.take(poolManager, address(this), amountIn, true);
        output.settle(poolManager, address(this), f.amountOut, true);
        if (f.protocolFee != 0) protocolFees[key.currency0] += f.protocolFee;

        _record(id, params.zeroForOne, amountIn, f);
        emit Filled(id, params.zeroForOne, amountIn, f.amountOut, f.protocolFee, f.stale);

        // +amountIn specified (hook consumed the whole input), -amountOut unspecified (hook owes it).
        BeforeSwapDelta delta = toBeforeSwapDelta(int128(uint128(amountIn)), -int128(uint128(f.amountOut)));
        return (IHooks.beforeSwap.selector, delta, 0);
    }

    /// @notice No public liquidity: all depth comes from the market maker's inventory.
    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        override
        onlyPoolManager
        returns (bytes4)
    {
        revert("Flow: no public liquidity");
    }

    // --- pricing -------------------------------------------------------------
    /// @dev The quote that fills right now: the pending one once its block has passed, else the current one.
    function _effective(PoolId id) internal view returns (Quote memory) {
        Quote storage n = _next[id];
        if (n.price != 0 && n.blockNumber < block.number) return n;
        return _current[id];
    }

    function _fill(PoolId id, bool zeroForOne, uint256 amountIn) internal view returns (Fill memory f) {
        PoolConfig memory c = _configs[id];
        if (c.maxQuoteAge == 0) revert PoolNotConfigured();
        if (!c.enabled) revert PoolDisabled();
        Quote memory q = _effective(id);
        if (q.price == 0) revert NoQuote();

        uint256 spread = q.spreadBps;
        uint256 age = block.number - q.blockNumber;
        if (age > c.maxQuoteAge) {
            if (c.fallbackSpreadBps == 0 || age > c.staleCutoff) revert StaleQuote();
            if (spread < c.fallbackSpreadBps) spread = c.fallbackSpreadBps;
            f.stale = true;
        }

        uint256 maxIn = zeroForOne ? q.maxSize0 : q.maxSize1;
        if (maxIn != 0 && amountIn > maxIn) revert SwapTooLarge();

        uint256 gross =
            zeroForOne ? FullMath.mulDiv(amountIn, q.price, WAD) : FullMath.mulDiv(amountIn, WAD, q.price);
        f.amountOut = (gross * (BPS - spread)) / BPS; // taker pays the spread
        uint256 spreadOut = gross - f.amountOut;

        uint256 share = c.protocolShareBps;
        if (share == 0) {
            f.makerSpread = spreadOut;
        } else if (zeroForOne) {
            // currency0 is the input: the protocol's share of the spread is carved out of the input.
            f.protocolFee = (amountIn * spread * share) / (BPS * BPS);
            f.makerSpread = spreadOut - (spreadOut * share) / BPS;
        } else {
            // currency0 is the output: the protocol's share is paid from the spread on the output.
            f.protocolFee = (spreadOut * share) / BPS;
            f.makerSpread = spreadOut - f.protocolFee;
        }
    }

    function _record(PoolId id, bool zeroForOne, uint256 amountIn, Fill memory f) internal {
        PoolStats storage s = _stats[id];
        if (zeroForOne) {
            s.volume0 += uint128(amountIn);
            s.makerSpread1 += uint128(f.makerSpread);
        } else {
            s.volume1 += uint128(amountIn);
            s.makerSpread0 += uint128(f.makerSpread);
        }
        s.protocolFees0 += uint128(f.protocolFee);
        s.fills += 1;
        if (f.stale) s.staleFills += 1;
    }

    /// @notice What a swap of `amountIn` would receive right now. Reverts exactly when the swap would
    ///         (no quote, stale, disabled, too large), except for the inventory check.
    function previewSwap(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        override
        returns (uint256)
    {
        return _fill(key.toId(), zeroForOne, amountIn).amountOut;
    }

    /// @notice Full preview: output, protocol fee (currency0) and whether the fallback spread applies.
    function previewFill(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        returns (uint256 amountOut, uint256 protocolFee, bool stale)
    {
        Fill memory f = _fill(key.toId(), zeroForOne, amountIn);
        return (f.amountOut, f.protocolFee, f.stale);
    }

    // --- market-maker controls ----------------------------------------------
    /// @notice Post a quote. It becomes effective in the next block.
    function setQuote(PoolKey calldata key, uint256 price, uint32 spreadBps, uint128 maxSize0, uint128 maxSize1)
        external
        override
        onlyMarketMaker
    {
        if (price == 0) revert ZeroPrice();
        if (spreadBps > MAX_SPREAD_BPS) revert SpreadTooHigh();
        PoolId id = key.toId();
        PoolConfig memory c = _configs[id];
        if (c.maxQuoteAge == 0) revert PoolNotConfigured();

        // Promote the pending quote once its block has passed. After this, `_current` is always the
        // latest quote posted in an earlier block, which is what the move bound measures from.
        Quote storage n = _next[id];
        Quote storage cur = _current[id];
        if (n.price != 0 && n.blockNumber < block.number) {
            cur.price = n.price;
            cur.blockNumber = n.blockNumber;
            cur.spreadBps = n.spreadBps;
            cur.maxSize0 = n.maxSize0;
            cur.maxSize1 = n.maxSize1;
        }

        uint256 prev = cur.price;
        if (prev != 0) {
            uint256 allowed = c.maxMoveBpsPerBlock * (block.number - cur.blockNumber);
            if (allowed < BPS && _distanceBps(prev, price) > allowed) revert QuoteMovedTooFast(prev, price);
        }
        if (c.oracle != address(0)) {
            uint256 twap = TwapOracle.price(c.oracle, c.twapWindow, c.invertOracle);
            if (_distanceBps(twap, price) > c.oracleBandBps) revert OutsideOracleBand(twap, price);
        }

        n.price = price;
        n.blockNumber = uint64(block.number);
        n.spreadBps = spreadBps;
        n.maxSize0 = maxSize0;
        n.maxSize1 = maxSize1;
        emit Quoted(id, price, spreadBps, uint64(block.number));
    }

    /// @notice Halt or resume a pool. The market maker and the owner can both do this.
    function setEnabled(PoolKey calldata key, bool enabled) external override {
        if (msg.sender != marketMaker && msg.sender != owner) revert NotMarketMaker();
        PoolId id = key.toId();
        if (_configs[id].maxQuoteAge == 0) revert PoolNotConfigured();
        _configs[id].enabled = enabled;
        emit PoolEnabled(id, enabled);
    }

    /// @notice Market maker funds inventory, held as ERC-6909 claims. For ERC-20s approve this contract
    ///         first; for native HYPE send exactly `amount` as msg.value.
    function deposit(Currency currency, uint256 amount) external payable onlyMarketMaker nonReentrant {
        if (currency.isAddressZero() ? msg.value != amount : msg.value != 0) revert BadValue();
        poolManager.unlock(abi.encode(Op.Deposit, currency, amount, msg.sender));
        emit Deposited(currency, amount);
    }

    /// @notice Withdraw inventory to `to` as real tokens (native HYPE for the zero currency). Fees owed to
    ///         the protocol cannot be withdrawn.
    function withdraw(Currency currency, uint256 amount, address to) external onlyMarketMaker nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount > _available(currency)) revert InsufficientInventory();
        poolManager.unlock(abi.encode(Op.Withdraw, currency, amount, to));
        emit Withdrawn(currency, to, amount);
    }

    /// @notice Push accrued protocol fees to the fee sink. Anyone can call.
    function collectProtocolFees(Currency currency) external nonReentrant returns (uint256 amount) {
        address sink = feeSink;
        if (sink == address(0)) revert NoFeeSink();
        amount = protocolFees[currency];
        if (amount == 0) return 0;
        protocolFees[currency] = 0;
        poolManager.unlock(abi.encode(Op.Withdraw, currency, amount, sink));
        emit ProtocolFeesCollected(currency, sink, amount);
    }

    enum Op {
        Deposit,
        Withdraw
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (Op op, Currency currency, uint256 amount, address who) = abi.decode(data, (Op, Currency, uint256, address));
        if (op == Op.Deposit) {
            currency.settle(poolManager, who, amount, false); // pay real tokens (or msg.value) into the PM
            currency.take(poolManager, address(this), amount, true); // mint claims to the hook
        } else {
            currency.settle(poolManager, address(this), amount, true); // burn the hook's claims
            currency.take(poolManager, who, amount, false); // PM sends real tokens to `who`
        }
        return "";
    }

    // --- views ---------------------------------------------------------------
    /// @notice The quote that fills right now.
    function quoteOf(PoolId id) external view override returns (Quote memory) {
        return _effective(id);
    }

    /// @notice The latest posted quote (effective from the block after `blockNumber`).
    function latestQuoteOf(PoolId id) external view returns (Quote memory) {
        Quote memory n = _next[id];
        return n.price != 0 ? n : _current[id];
    }

    function configOf(PoolId id) external view returns (PoolConfig memory) {
        return _configs[id];
    }

    function statsOf(PoolId id) external view returns (PoolStats memory) {
        return _stats[id];
    }

    /// @notice The oracle TWAP for a pool, in this pool's price units (0 if no oracle is configured).
    function oraclePrice(PoolId id) external view returns (uint256) {
        PoolConfig memory c = _configs[id];
        if (c.oracle == address(0)) return 0;
        return TwapOracle.price(c.oracle, c.twapWindow, c.invertOracle);
    }

    /// @notice Total claims the hook holds for a currency (maker inventory + uncollected protocol fees).
    function inventoryOf(Currency currency) external view returns (uint256) {
        return poolManager.balanceOf(address(this), currency.toId());
    }

    /// @notice Inventory the market maker can trade or withdraw.
    function availableOf(Currency currency) external view returns (uint256) {
        return _available(currency);
    }

    function _available(Currency currency) internal view returns (uint256) {
        uint256 bal = poolManager.balanceOf(address(this), currency.toId());
        uint256 owed = protocolFees[currency];
        return bal > owed ? bal - owed : 0;
    }

    function _distanceBps(uint256 ref, uint256 x) internal pure returns (uint256) {
        uint256 diff = x > ref ? x - ref : ref - x;
        return FullMath.mulDivRoundingUp(diff, BPS, ref);
    }

    // --- owner controls ------------------------------------------------------
    function setPoolConfig(PoolKey calldata key, PoolConfig calldata c) external onlyOwner {
        if (address(key.hooks) != address(this)) revert BadConfig();
        if (c.maxQuoteAge == 0 || c.maxQuoteAge > MAX_QUOTE_AGE) revert BadConfig();
        if (c.staleCutoff < c.maxQuoteAge || c.staleCutoff > MAX_STALE_CUTOFF) revert BadConfig();
        if (c.fallbackSpreadBps > MAX_FALLBACK_SPREAD_BPS) revert BadConfig();
        if (c.maxMoveBpsPerBlock == 0 || c.maxMoveBpsPerBlock > MAX_MOVE_BPS_PER_BLOCK) revert BadConfig();
        if (c.protocolShareBps > MAX_PROTOCOL_SHARE_BPS) revert BadConfig();
        // the protocol's share accrues in currency0 and the BurnEngine only spends native HYPE
        if (c.protocolShareBps != 0 && !key.currency0.isAddressZero()) revert BadConfig();
        if (c.oracle != address(0)) {
            if (c.twapWindow < MIN_TWAP_WINDOW || c.twapWindow > MAX_TWAP_WINDOW) revert BadConfig();
            if (c.oracleBandBps < MIN_ORACLE_BAND_BPS || c.oracleBandBps > MAX_ORACLE_BAND_BPS) revert BadConfig();
            TwapOracle.price(c.oracle, c.twapWindow, c.invertOracle); // must be readable now
        }
        PoolId id = key.toId();
        _configs[id] = c;
        emit PoolConfigured(id, c);
    }

    /// @notice Point protocol fees at the BurnEngine. Can be set once and never changed.
    function setFeeSink(address sink) external onlyOwner {
        if (sink == address(0)) revert ZeroAddress();
        if (feeSink != address(0)) revert FeeSinkAlreadySet();
        feeSink = sink;
        emit FeeSinkSet(sink);
    }

    function setMarketMaker(address mm) external onlyOwner {
        if (mm == address(0)) revert ZeroAddress();
        marketMaker = mm;
        emit MarketMakerSet(mm);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnershipTransferred(newOwner);
    }
}

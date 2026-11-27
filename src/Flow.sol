// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "./BaseHook.sol";
import {IFlow} from "./interfaces/IFlow.sol";
import {CurrencySettler, IERC20Minimal} from "./libraries/CurrencySettler.sol";

import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";

/// @title Flow
/// @notice A "PropAMM" Uniswap v4 hook: a market maker posts a fresh quote every block and every
///         swap fills against that quote instead of a passive constant-product curve. This removes
///         the stale-price arbitrage that classic AMMs leak to. Any Uniswap v4 router can swap the
///         pool like a normal pool; public liquidity provision is disabled.
/// @dev    Exact-input swaps only. The hook is the counterparty: it `take`s the input currency from
///         the PoolManager and `settle`s the output currency from its own inventory, returning a
///         BeforeSwapDelta that zeroes out the pool's native curve. Pricing, freshness, size and
///         inventory are all enforced in `beforeSwap`. Prices are raw token1-per-token0 scaled 1e18.
contract Flow is BaseHook, IFlow {
    using PoolIdLibrary for PoolKey;
    using CurrencySettler for Currency;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;

    address public owner;
    address public marketMaker;
    uint64 public maxQuoteAge;   // a quote is valid for this many blocks after it was posted
    bool public paused;

    mapping(PoolId => Quote) internal _quotes;

    error NotOwner();
    error NotMarketMaker();
    error ZeroAddress();
    error Paused();
    error ExactOutputNotSupported();
    error PoolDisabled();
    error StaleQuote();
    error NoQuote();
    error SwapTooLarge();
    error InsufficientInventory();
    error SpreadTooHigh();
    error ReentrantCall();

    uint256 private _locked = 1;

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

    constructor(IPoolManager _poolManager, address _owner, address _marketMaker, uint64 _maxQuoteAge)
        BaseHook(_poolManager)
    {
        if (_owner == address(0) || _marketMaker == address(0)) revert ZeroAddress();
        owner = _owner;
        marketMaker = _marketMaker;
        maxQuoteAge = _maxQuoteAge;
    }

    // --- hook wiring ---------------------------------------------------------
    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeSwap = true;              // price every swap against the live quote
        p.beforeSwapReturnDelta = true;   // take over the swap delta (custom curve)
        p.beforeAddLiquidity = true;      // and reject any public liquidity
    }

    /// @notice Price the swap against the current block's quote and fill it from inventory.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (paused) revert Paused();
        if (params.amountSpecified > 0) revert ExactOutputNotSupported();

        PoolId id = key.toId();
        Quote memory q = _quotes[id];
        if (q.price == 0) revert NoQuote();
        if (!q.enabled) revert PoolDisabled();
        if (block.number > uint256(q.blockNumber) + maxQuoteAge) revert StaleQuote();

        uint256 amountIn = uint256(-params.amountSpecified);
        (Currency input, Currency output) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);

        uint256 maxIn = params.zeroForOne ? q.maxSize0 : q.maxSize1;
        if (maxIn != 0 && amountIn > maxIn) revert SwapTooLarge();

        uint256 amountOut = _amountOut(q, params.zeroForOne, amountIn);
        if (_balanceOf(output) < amountOut) revert InsufficientInventory();

        // Flow is the counterparty: take the input, pay the output from inventory.
        poolManager.take(input, address(this), amountIn);
        output.settle(poolManager, address(this), amountOut, false);

        emit Filled(id, params.zeroForOne, amountIn, amountOut);

        // +amountIn specified (hook consumed the whole input), -amountOut unspecified (hook owes it).
        BeforeSwapDelta delta = toBeforeSwapDelta(int128(uint128(amountIn)), -int128(uint128(amountOut)));
        return (IHooks.beforeSwap.selector, delta, 0);
    }

    /// @notice No public liquidity — all depth comes from the market maker's inventory.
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
    function _amountOut(Quote memory q, bool zeroForOne, uint256 amountIn) internal pure returns (uint256 out) {
        // price = token1 per token0, 1e18.
        if (zeroForOne) {
            out = (amountIn * q.price) / WAD;          // token0 in -> token1 out
        } else {
            out = (amountIn * WAD) / q.price;          // token1 in -> token0 out
        }
        out = (out * (BPS - q.spreadBps)) / BPS;       // taker pays the spread
    }

    function previewSwap(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        override
        returns (uint256)
    {
        Quote memory q = _quotes[key.toId()];
        if (q.price == 0) return 0;
        return _amountOut(q, zeroForOne, amountIn);
    }

    // --- market-maker controls ----------------------------------------------
    function setQuote(PoolKey calldata key, uint256 price, uint32 spreadBps, uint128 maxSize0, uint128 maxSize1)
        external
        override
        onlyMarketMaker
    {
        if (spreadBps >= BPS) revert SpreadTooHigh();
        PoolId id = key.toId();
        Quote storage q = _quotes[id];
        q.price = price;
        q.spreadBps = spreadBps;
        q.maxSize0 = maxSize0;
        q.maxSize1 = maxSize1;
        q.blockNumber = uint64(block.number);
        if (price != 0 && !q.enabled) q.enabled = true;
        emit Quoted(id, price, spreadBps, uint64(block.number));
    }

    function setEnabled(PoolKey calldata key, bool enabled) external override onlyMarketMaker {
        PoolId id = key.toId();
        _quotes[id].enabled = enabled;
        emit PoolEnabled(id, enabled);
    }

    function quoteOf(PoolId id) external view override returns (Quote memory) {
        return _quotes[id];
    }

    /// @notice Market maker funds the hook's inventory (approve this contract first).
    function deposit(Currency currency, uint256 amount) external onlyMarketMaker nonReentrant {
        address token = _tokenOf(currency);
        require(token != address(0), "Flow: native deposit via receive");
        IERC20Minimal(token).transferFrom(msg.sender, address(this), amount);
        emit Deposited(currency, amount);
    }

    function withdraw(Currency currency, uint256 amount, address to) external onlyMarketMaker nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        address token = _tokenOf(currency);
        require(token != address(0), "Flow: use withdrawNative");
        IERC20Minimal(token).transfer(to, amount);
        emit Withdrawn(currency, to, amount);
    }

    // --- owner controls ------------------------------------------------------
    function setMarketMaker(address mm) external onlyOwner {
        if (mm == address(0)) revert ZeroAddress();
        marketMaker = mm;
        emit MarketMakerSet(mm);
    }

    function setMaxQuoteAge(uint64 blocks) external onlyOwner {
        maxQuoteAge = blocks;
        emit MaxQuoteAgeSet(blocks);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
    }

    // --- helpers -------------------------------------------------------------
    function _tokenOf(Currency c) internal pure returns (address) {
        return Currency.unwrap(c);
    }

    function _balanceOf(Currency c) internal view returns (uint256) {
        address token = Currency.unwrap(c);
        if (token == address(0)) return address(this).balance;
        (bool ok, bytes memory data) =
            token.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    receive() external payable {}
}

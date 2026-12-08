// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IERC20Minimal} from "v4-core/src/interfaces/external/IERC20Minimal.sol";
import {HookMiner} from "./utils/HookMiner.sol";
import {MockObservablePool} from "./utils/MockObservablePool.sol";

import {Flow} from "../src/Flow.sol";
import {FlowRouter} from "../src/FlowRouter.sol";
import {IFlow} from "../src/interfaces/IFlow.sol";

abstract contract FlowBase is Test, Deployers {
    Flow flow;
    FlowRouter router;
    PoolId id;
    address owner = address(0xA11CE);
    address mm = address(0xBEEF);
    address taker = address(0x7A4E);
    uint256 constant WAD = 1e18;

    function _deployFlow() internal {
        deployFreshManagerAndRouters();
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(IPoolManager(address(manager)), owner, mm);
        (address hookAddr, bytes32 salt) = HookMiner.find(address(this), flags, type(Flow).creationCode, args);
        flow = new Flow{salt: salt}(IPoolManager(address(manager)), owner, mm);
        assertEq(address(flow), hookAddr, "hook address flags");
        router = new FlowRouter(IPoolManager(address(manager)));
    }

    function _cfg() internal pure returns (IFlow.PoolConfig memory c) {
        c.maxQuoteAge = 2;
        c.staleCutoff = 10;
        c.fallbackSpreadBps = 200;
        c.maxMoveBpsPerBlock = 100;
        c.enabled = true;
    }

    function _configure(IFlow.PoolConfig memory c) internal {
        vm.prank(owner);
        flow.setPoolConfig(key, c);
    }

    function _quote(uint256 price, uint32 spread) internal {
        vm.prank(mm);
        flow.setQuote(key, price, spread, 0, 0);
    }

    function _nextBlock() internal {
        vm.roll(block.number + 1);
    }
}

contract FlowTest is FlowBase {
    function setUp() public {
        _deployFlow();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        (key,) = initPool(currency0, currency1, IHooks(address(flow)), 3000, TickMath.MIN_SQRT_PRICE + 1);
        id = key.toId();
        _configure(_cfg());

        // fund the hook's inventory from the market maker
        deal(Currency.unwrap(currency0), mm, 1_000_000 ether);
        deal(Currency.unwrap(currency1), mm, 1_000_000 ether);
        vm.startPrank(mm);
        IERC20Minimal(Currency.unwrap(currency0)).approve(address(flow), type(uint256).max);
        IERC20Minimal(Currency.unwrap(currency1)).approve(address(flow), type(uint256).max);
        flow.deposit(currency0, 500_000 ether);
        flow.deposit(currency1, 500_000 ether);
        // quote: 1 token0 = 2 token1, 50 bps spread; effective from the next block
        flow.setQuote(key, 2 * WAD, 50, 0, 0);
        vm.stopPrank();
        _nextBlock();
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal returns (uint256 outAmt) {
        address out = Currency.unwrap(zeroForOne ? currency1 : currency0);
        uint256 before = IERC20Minimal(out).balanceOf(address(this));
        swap(key, zeroForOne, amountSpecified, "");
        outAmt = IERC20Minimal(out).balanceOf(address(this)) - before;
    }

    // --- pricing (carried over) ---------------------------------------------
    function test_quote_fills_at_price_minus_spread() public {
        uint256 out = _swap(true, -1 ether); // sell 1 token0
        assertEq(out, 2 ether * 9950 / 10000);
    }

    function test_preview_matches_fill() public {
        uint256 preview = flow.previewSwap(key, true, 1 ether);
        uint256 out = _swap(true, -1 ether);
        assertEq(out, preview);
    }

    function test_other_direction() public {
        uint256 out = _swap(false, -2 ether); // sell 2 token1 -> 1 token0 - spread
        assertEq(out, 1 ether * 9950 / 10000);
    }

    function testFuzz_roundTripConservesClaimInventory(uint96 rawAmount, uint16 rawSpread) public {
        uint256 input = bound(uint256(rawAmount), 1 ether, 10_000 ether);
        uint32 spread = uint32(bound(uint256(rawSpread), 0, 1000));
        _quote(2 * WAD, spread);
        _nextBlock();

        uint256 inventory0 = flow.inventoryOf(currency0);
        uint256 inventory1 = flow.inventoryOf(currency1);
        uint256 expected1 = input * 2 * (10000 - spread) / 10000;
        uint256 received1 = _swap(true, -int256(input));
        assertEq(received1, expected1);
        assertEq(flow.inventoryOf(currency0), inventory0 + input);
        assertEq(flow.inventoryOf(currency1), inventory1 - received1);

        uint256 received0 = _swap(false, -int256(received1));
        assertEq(received0, (received1 / 2) * (10000 - spread) / 10000);
        assertLe(received0, input);
        assertEq(flow.inventoryOf(currency0), inventory0 + input - received0);
        assertEq(flow.inventoryOf(currency1), inventory1);
    }

    // --- 1. next-block commit -------------------------------------------------
    function test_firstQuote_notEffectiveInSameBlock() public {
        // a brand-new pool: the quote posted now cannot fill until the next block
        (PoolKey memory k2,) =
            initPool(currency0, currency1, IHooks(address(flow)), 500, TickMath.MIN_SQRT_PRICE + 1);
        vm.prank(owner);
        flow.setPoolConfig(k2, _cfg());
        vm.prank(mm);
        flow.setQuote(k2, 2 * WAD, 50, 0, 0);
        vm.expectRevert();
        swap(k2, true, -1 ether, "");
        assertEq(flow.quoteOf(k2.toId()).price, 0, "nothing effective yet");

        _nextBlock();
        swap(k2, true, -1 ether, "");
        assertEq(flow.quoteOf(k2.toId()).price, 2 * WAD);
    }

    function test_requoteInSameBlockCannotTouchSwap() public {
        // the market maker sees a swap coming and moves the price down by 1% in the same block
        _quote(2 * WAD * 99 / 100, 50);
        uint256 out = _swap(true, -1 ether);
        assertEq(out, 2 ether * 9950 / 10000, "swap filled at the previous block's quote");
        assertEq(flow.latestQuoteOf(id).price, 2 * WAD * 99 / 100, "new quote is pending");

        _nextBlock();
        assertEq(_swap(true, -1 ether), (2 ether * 99 / 100) * 9950 / 10000, "pending quote applies next block");
    }

    function test_lastQuoteInBlockWins() public {
        _quote(2 * WAD + 1e15, 50);
        _quote(2 * WAD + 2e15, 40);
        _nextBlock();
        IFlow.Quote memory q = flow.quoteOf(id);
        assertEq(q.price, 2 * WAD + 2e15);
        assertEq(q.spreadBps, 40);
    }

    // --- 2. move bound ----------------------------------------------------------
    function test_moveBound_rejectsFastMove() public {
        // 100 bps per block allowed, one block since the last quote: 2% is too far
        vm.prank(mm);
        vm.expectRevert(abi.encodeWithSelector(Flow.QuoteMovedTooFast.selector, 2 * WAD, 2.04 ether));
        flow.setQuote(key, 2.04 ether, 50, 0, 0);
        _quote(2.02 ether, 50); // exactly 1% is fine
    }

    function test_moveBound_scalesWithBlocksElapsed() public {
        vm.roll(block.number + 2); // three blocks since the setUp quote
        _quote(2.06 ether, 50); // 3%
        _nextBlock();
        vm.prank(mm);
        vm.expectRevert();
        flow.setQuote(key, 2.0807 ether, 50, 0, 0); // just over 1% in one block
    }

    function test_moveBound_sameBlockRequoteMeasuredFromEffective() public {
        // two re-quotes in one block can't stack: both are measured from the last earlier-block quote
        _quote(2.02 ether, 50);
        vm.prank(mm);
        vm.expectRevert();
        flow.setQuote(key, 2.0402 ether, 50, 0, 0);
    }

    function testFuzz_moveBound(uint256 rawPrice, uint8 rawBlocks) public {
        uint256 blocks = bound(uint256(rawBlocks), 1, 50);
        uint256 price = bound(rawPrice, 1 ether, 4 ether);
        vm.roll(block.number + blocks - 1);
        uint256 diff = price > 2 * WAD ? price - 2 * WAD : 2 * WAD - price;
        bool ok = diff * 10_000 <= 2 * WAD * 100 * blocks;
        vm.prank(mm);
        if (!ok) vm.expectRevert();
        flow.setQuote(key, price, 50, 0, 0);
    }

    // --- 3. staleness -----------------------------------------------------------
    function test_freshWithinMaxAge() public {
        vm.roll(block.number + 1); // age 2 == maxQuoteAge
        (, , bool stale) = flow.previewFill(key, true, 1 ether);
        assertFalse(stale);
        assertEq(_swap(true, -1 ether), 2 ether * 9950 / 10000);
    }

    function test_staleQuoteFallsBackToWideSpread() public {
        vm.roll(block.number + 2); // age 3 > maxQuoteAge 2
        (, , bool stale) = flow.previewFill(key, true, 1 ether);
        assertTrue(stale);
        assertEq(_swap(true, -1 ether), 2 ether * 9800 / 10000, "200 bps fallback spread");
        assertEq(flow.statsOf(id).staleFills, 1);
    }

    function test_staleQuoteKeepsWiderMakerSpread() public {
        _quote(2 * WAD, 500); // the maker's own spread is already wider than the fallback
        vm.roll(block.number + 5);
        assertEq(_swap(true, -1 ether), 2 ether * 9500 / 10000);
    }

    function test_haltsPastStaleCutoff() public {
        vm.roll(block.number + 10); // age 11 > staleCutoff 10
        vm.expectRevert();
        swap(key, true, -1 ether, "");
        vm.expectRevert(Flow.StaleQuote.selector);
        flow.previewSwap(key, true, 1 ether);
    }

    function test_haltsWhenNoFallbackConfigured() public {
        IFlow.PoolConfig memory c = _cfg();
        c.fallbackSpreadBps = 0;
        _configure(c);
        vm.roll(block.number + 2);
        vm.expectRevert(Flow.StaleQuote.selector);
        flow.previewSwap(key, true, 1 ether);
    }

    function test_freshQuoteAfterStalenessRestoresSpread() public {
        vm.roll(block.number + 20);
        _quote(2 * WAD, 50);
        _nextBlock();
        assertEq(_swap(true, -1 ether), 2 ether * 9950 / 10000);
    }

    // --- 4. oracle band ---------------------------------------------------------
    function _withOracle(int24 tick, bool invert) internal returns (MockObservablePool o) {
        o = new MockObservablePool();
        o.setTick(tick);
        IFlow.PoolConfig memory c = _cfg();
        c.oracle = address(o);
        c.twapWindow = 600;
        c.oracleBandBps = 100;
        c.invertOracle = invert;
        _configure(c);
    }

    function test_oracle_priceMatchesTick() public {
        _withOracle(6931, false); // 1.0001^6931 = 1.99983...
        uint256 p = flow.oraclePrice(id);
        assertApproxEqRel(p, 2 * WAD, 1e14 * 2); // within 2 bps
        _withOracle(-6932, true); // inverted
        assertApproxEqRel(flow.oraclePrice(id), 2 * WAD, 1e14 * 2);
    }

    function test_oracle_acceptsQuoteInsideBand() public {
        _withOracle(6931, false);
        _quote(2.01 ether, 50); // ~0.5% from the TWAP, band is 1%
    }

    function test_oracle_rejectsQuoteOutsideBand() public {
        _withOracle(6931, false);
        vm.roll(block.number + 20); // the move bound would allow it
        vm.prank(mm);
        vm.expectRevert();
        flow.setQuote(key, 2.05 ether, 50, 0, 0);
        vm.prank(mm);
        vm.expectRevert();
        flow.setQuote(key, 1.95 ether, 50, 0, 0);
    }

    function test_oracle_failsClosed() public {
        MockObservablePool o = _withOracle(6931, false);
        o.setBroken(true);
        vm.prank(mm);
        vm.expectRevert(bytes("OLD"));
        flow.setQuote(key, 2 * WAD, 50, 0, 0);
    }

    function test_oracle_configMustBeReadableAndBounded() public {
        MockObservablePool o = new MockObservablePool();
        o.setBroken(true);
        IFlow.PoolConfig memory c = _cfg();
        c.oracle = address(o);
        c.twapWindow = 600;
        c.oracleBandBps = 100;
        vm.prank(owner);
        vm.expectRevert(bytes("OLD"));
        flow.setPoolConfig(key, c);

        o.setBroken(false);
        c.oracleBandBps = 5_000; // over MAX_ORACLE_BAND_BPS
        vm.prank(owner);
        vm.expectRevert(Flow.BadConfig.selector);
        flow.setPoolConfig(key, c);
    }

    // --- guards -----------------------------------------------------------------
    function test_spreadCap() public {
        vm.prank(mm);
        vm.expectRevert(Flow.SpreadTooHigh.selector);
        flow.setQuote(key, 2 * WAD, 1001, 0, 0);
    }

    function test_zeroPriceRejected() public {
        vm.prank(mm);
        vm.expectRevert(Flow.ZeroPrice.selector);
        flow.setQuote(key, 0, 50, 0, 0);
    }

    function test_configBounds() public {
        IFlow.PoolConfig memory c = _cfg();
        c.maxMoveBpsPerBlock = 0;
        vm.prank(owner);
        vm.expectRevert(Flow.BadConfig.selector);
        flow.setPoolConfig(key, c);

        c = _cfg();
        c.staleCutoff = 1; // below maxQuoteAge
        vm.prank(owner);
        vm.expectRevert(Flow.BadConfig.selector);
        flow.setPoolConfig(key, c);

        c = _cfg();
        c.protocolShareBps = 1000; // ERC-20 currency0: the engine could never spend it
        vm.prank(owner);
        vm.expectRevert(Flow.BadConfig.selector);
        flow.setPoolConfig(key, c);

        vm.expectRevert(Flow.NotOwner.selector);
        flow.setPoolConfig(key, _cfg());
    }

    function test_reverts_on_exact_output() public {
        vm.expectRevert();
        swap(key, true, 1 ether, ""); // positive = exact output
    }

    function test_reverts_when_disabled() public {
        vm.prank(mm);
        flow.setEnabled(key, false);
        vm.expectRevert();
        swap(key, true, -1 ether, "");
        vm.prank(owner);
        flow.setEnabled(key, true);
        swap(key, true, -1 ether, "");
    }

    function test_reverts_when_paused() public {
        vm.prank(owner);
        flow.setPaused(true);
        vm.expectRevert();
        swap(key, true, -1 ether, "");
    }

    function test_reverts_over_max_size() public {
        vm.prank(mm);
        flow.setQuote(key, 2 * WAD, 50, uint128(0.5 ether), 0); // cap token0 input at 0.5
        _nextBlock();
        vm.expectRevert();
        swap(key, true, -1 ether, "");
    }

    function test_reverts_on_insufficient_inventory() public {
        vm.expectRevert();
        swap(key, true, -300_000 ether, ""); // would pay out ~600k token1, the hook holds 500k
    }

    function test_public_liquidity_rejected() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-60, 60, 1 ether, 0), "");
    }

    function test_only_mm_can_quote() public {
        vm.expectRevert(Flow.NotMarketMaker.selector);
        flow.setQuote(key, 2 * WAD, 10, 0, 0);
    }

    function test_only_owner_can_pause() public {
        vm.expectRevert(Flow.NotOwner.selector);
        flow.setPaused(true);
    }

    function test_mm_withdraw() public {
        uint256 before = IERC20Minimal(Currency.unwrap(currency0)).balanceOf(mm);
        vm.prank(mm);
        flow.withdraw(currency0, 1 ether, mm);
        assertEq(IERC20Minimal(Currency.unwrap(currency0)).balanceOf(mm), before + 1 ether);
    }

    function test_erc20DepositRejectsValue() public {
        vm.deal(mm, 1 ether);
        vm.prank(mm);
        vm.expectRevert(Flow.BadValue.selector);
        flow.deposit{value: 1 ether}(currency0, 1 ether);
    }

    function test_stats() public {
        _swap(true, -1 ether);
        _swap(false, -2 ether);
        IFlow.PoolStats memory s = flow.statsOf(id);
        assertEq(s.volume0, 1 ether);
        assertEq(s.volume1, 2 ether);
        assertEq(s.makerSpread1, 2 ether * 50 / 10000);
        assertEq(s.makerSpread0, 1 ether * 50 / 10000);
        assertEq(s.fills, 2);
    }

    // --- router -----------------------------------------------------------------
    function test_router_erc20_minOutAndDeadline() public {
        deal(Currency.unwrap(currency0), taker, 10 ether);
        vm.startPrank(taker);
        IERC20Minimal(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        uint256 expected = flow.previewSwap(key, true, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(FlowRouter.TooLittleReceived.selector, expected, expected + 1));
        router.swapExactIn(key, true, 1 ether, uint128(expected + 1), taker, block.timestamp);
        vm.expectRevert(FlowRouter.Expired.selector);
        router.swapExactIn(key, true, 1 ether, 0, taker, block.timestamp - 1);
        uint256 out = router.swapExactIn(key, true, 1 ether, uint128(expected), taker, block.timestamp);
        vm.stopPrank();
        assertEq(out, expected);
        assertEq(IERC20Minimal(Currency.unwrap(currency1)).balanceOf(taker), expected);
        assertEq(IERC20Minimal(Currency.unwrap(currency0)).balanceOf(address(router)), 0);
    }
}

/// @notice A native-HYPE pool (currency0 = address(0)) with an ERC-20 "USDC" (6 decimals) as currency1.
contract FlowNativeTest is FlowBase {
    address sink = address(0x5111C);
    uint256 constant PRICE = 58e6; // 58 USDC per HYPE: raw 58e6 per 1e18, scaled 1e18

    function setUp() public {
        _deployFlow();
        Currency usdc = deployMintAndApproveCurrency();
        currency0 = Currency.wrap(address(0));
        currency1 = usdc;
        (key,) = initPool(currency0, currency1, IHooks(address(flow)), 500, TickMath.MIN_SQRT_PRICE + 1);
        id = key.toId();
        IFlow.PoolConfig memory c = _cfg();
        c.protocolShareBps = 2000; // 20% of the spread
        _configure(c);

        vm.deal(mm, 1_000 ether);
        deal(Currency.unwrap(currency1), mm, 1_000_000e6);
        vm.startPrank(mm);
        IERC20Minimal(Currency.unwrap(currency1)).approve(address(flow), type(uint256).max);
        flow.deposit{value: 100 ether}(currency0, 100 ether);
        flow.deposit(currency1, 10_000e6);
        flow.setQuote(key, PRICE, 30, 0, 0);
        vm.stopPrank();
        _nextBlock();

        vm.deal(taker, 10 ether);
        deal(Currency.unwrap(currency1), taker, 1_000e6);
        vm.prank(taker);
        IERC20Minimal(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
    }

    function test_nativeDeposit_holdsClaims() public view {
        assertEq(flow.inventoryOf(currency0), 100 ether);
        assertEq(mm.balance, 900 ether);
    }

    function test_nativeDeposit_valueMustMatch() public {
        vm.startPrank(mm);
        vm.expectRevert(Flow.BadValue.selector);
        flow.deposit{value: 1 ether}(currency0, 2 ether);
        vm.expectRevert(Flow.BadValue.selector);
        flow.deposit(currency0, 1 ether);
        vm.stopPrank();
    }

    function test_nativeWithdraw_toAnyAddress() public {
        address cold = address(0xC01D);
        vm.prank(mm);
        flow.withdraw(currency0, 40 ether, cold);
        assertEq(cold.balance, 40 ether);
        assertEq(flow.inventoryOf(currency0), 60 ether);
    }

    function test_nativeWithdraw_onlyMarketMaker() public {
        vm.prank(taker);
        vm.expectRevert(Flow.NotMarketMaker.selector);
        flow.withdraw(currency0, 1 ether, taker);
    }

    function test_sellHype_feeInHype() public {
        vm.prank(taker);
        uint256 out = router.swapExactIn{value: 1 ether}(key, true, 1 ether, 0, taker, block.timestamp);
        assertEq(out, 58e6 * 9970 / 10000, "58 USDC less 30 bps");
        // protocol share: 20% of a 30 bps spread on 1 HYPE input = 0.0006 HYPE
        assertEq(flow.protocolFees(currency0), 1 ether * 30 * 2000 / 1e8);
        assertEq(flow.availableOf(currency0), 101 ether - flow.protocolFees(currency0));
        assertEq(taker.balance, 9 ether);
    }

    function test_buyHype_feeInHype() public {
        vm.prank(taker);
        uint256 out = router.swapExactIn(key, false, 58e6, 0, taker, block.timestamp);
        assertEq(out, 1 ether * 9970 / 10000);
        uint256 spreadHype = 1 ether - out;
        assertEq(flow.protocolFees(currency0), spreadHype * 2000 / 10000);
        assertEq(flow.inventoryOf(currency0), 100 ether - out, "claims only drop by the payout");
        assertEq(flow.availableOf(currency0), 100 ether - out - flow.protocolFees(currency0));
        assertEq(taker.balance, 10 ether + out);
    }

    function test_nativeRouter_valueMustMatch() public {
        vm.prank(taker);
        vm.expectRevert(FlowRouter.BadValue.selector);
        router.swapExactIn{value: 0.5 ether}(key, true, 1 ether, 0, taker, block.timestamp);
    }

    function test_protocolFees_notWithdrawableByMaker() public {
        vm.prank(taker);
        router.swapExactIn{value: 1 ether}(key, true, 1 ether, 0, taker, block.timestamp);
        uint256 all = flow.inventoryOf(currency0);
        vm.prank(mm);
        vm.expectRevert(Flow.InsufficientInventory.selector);
        flow.withdraw(currency0, all, mm);
        uint256 available = flow.availableOf(currency0);
        vm.prank(mm);
        flow.withdraw(currency0, available, mm);
        assertEq(flow.inventoryOf(currency0), flow.protocolFees(currency0));
    }

    function test_collect_requiresSink_setOnce_andAnyoneCanPush() public {
        vm.prank(taker);
        router.swapExactIn{value: 2 ether}(key, true, 2 ether, 0, taker, block.timestamp);
        uint256 fees = flow.protocolFees(currency0);
        assertGt(fees, 0);

        vm.expectRevert(Flow.NoFeeSink.selector);
        flow.collectProtocolFees(currency0);

        vm.prank(owner);
        flow.setFeeSink(sink);
        vm.prank(owner);
        vm.expectRevert(Flow.FeeSinkAlreadySet.selector);
        flow.setFeeSink(address(0xBAD));

        vm.prank(taker); // anyone
        assertEq(flow.collectProtocolFees(currency0), fees);
        assertEq(sink.balance, fees);
        assertEq(flow.protocolFees(currency0), 0);
        assertEq(flow.collectProtocolFees(currency0), 0);
    }

    function test_protocolShareCap() public {
        IFlow.PoolConfig memory c = _cfg();
        c.protocolShareBps = 5001;
        vm.prank(owner);
        vm.expectRevert(Flow.BadConfig.selector);
        flow.setPoolConfig(key, c);
    }

    function testFuzz_protocolFeeNeverExceedsSpread(uint64 rawIn, uint16 rawSpread, bool zeroForOne) public {
        uint32 spread = uint32(bound(rawSpread, 0, 1000));
        _quote(PRICE, spread);
        _nextBlock();
        uint256 amountIn = zeroForOne ? bound(rawIn, 1e12, 5 ether) : bound(rawIn, 1, 200e6);
        (uint256 out, uint256 fee,) = flow.previewFill(key, zeroForOne, amountIn);
        if (zeroForOne) {
            // fee is in HYPE (the input); its value never exceeds the spread
            assertLe(fee, amountIn * spread / 10000);
            assertLe(out, amountIn * PRICE / WAD);
        } else {
            uint256 gross = amountIn * WAD / PRICE;
            assertLe(fee + out, gross);
        }
    }
}

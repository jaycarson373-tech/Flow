// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {HookMiner} from "./utils/HookMiner.sol";
import {IERC20Minimal} from "v4-core/src/interfaces/external/IERC20Minimal.sol";

import {Flow} from "../src/Flow.sol";
import {IFlow} from "../src/interfaces/IFlow.sol";

contract FlowTest is Test, Deployers {
    Flow flow;
    PoolId id;
    address owner = address(0xA11CE);
    address mm = address(0xBEEF);
    uint256 constant WAD = 1e18;

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(IPoolManager(address(manager)), owner, mm, uint64(2));
        (address hookAddr, bytes32 salt) = HookMiner.find(address(this), flags, type(Flow).creationCode, args);
        flow = new Flow{salt: salt}(IPoolManager(address(manager)), owner, mm, uint64(2));
        assertEq(address(flow), hookAddr, "hook address flags");

        (key,) = initPool(currency0, currency1, IHooks(address(flow)), 3000, TickMath.MIN_SQRT_PRICE + 1);
        id = key.toId();

        // fund the hook's inventory from the market maker
        deal(Currency.unwrap(currency0), mm, 1_000_000 ether);
        deal(Currency.unwrap(currency1), mm, 1_000_000 ether);
        vm.startPrank(mm);
        IERC20Minimal(Currency.unwrap(currency0)).approve(address(flow), type(uint256).max);
        IERC20Minimal(Currency.unwrap(currency1)).approve(address(flow), type(uint256).max);
        flow.deposit(currency0, 500_000 ether);
        flow.deposit(currency1, 500_000 ether);
        // quote: 1 token0 = 2 token1, 50 bps spread
        flow.setQuote(key, 2 * WAD, 50, 0, 0);
        vm.stopPrank();
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal returns (uint256 outAmt) {
        uint256 before1 = IERC20Minimal(Currency.unwrap(zeroForOne ? currency1 : currency0)).balanceOf(address(this));
        swap(key, zeroForOne, amountSpecified, "");
        uint256 after1 = IERC20Minimal(Currency.unwrap(zeroForOne ? currency1 : currency0)).balanceOf(address(this));
        outAmt = after1 - before1;
    }

    function test_quote_fills_at_price_minus_spread() public {
        uint256 out = _swap(true, -1 ether);            // sell 1 token0
        // expected 2 token1 minus 50bps = 1.99
        assertApproxEqAbs(out, 2 ether * 9950 / 10000, 1e9);
    }

    function test_preview_matches_fill() public {
        uint256 preview = flow.previewSwap(key, true, 1 ether);
        uint256 out = _swap(true, -1 ether);
        assertEq(out, preview);
    }

    function testFuzz_roundTripConservesClaimInventory(uint96 rawAmount, uint16 rawSpread) public {
        uint256 input = bound(uint256(rawAmount), 1 ether, 10_000 ether);
        uint32 spread = uint32(bound(uint256(rawSpread), 0, 9999));
        vm.prank(mm);
        flow.setQuote(key, 2 * WAD, spread, 0, 0);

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

    function test_other_direction() public {
        uint256 out = _swap(false, -2 ether);           // sell 2 token1 -> ~1 token0 - spread
        assertApproxEqAbs(out, 1 ether * 9950 / 10000, 1e9);
    }

    function test_reverts_on_stale_quote() public {
        vm.roll(block.number + 3);                       // maxQuoteAge = 2
        vm.expectRevert();
        swap(key, true, -1 ether, "");
    }

    function test_reverts_on_exact_output() public {
        vm.expectRevert();
        swap(key, true, 1 ether, "");                    // positive = exact output
    }

    function test_reverts_when_disabled() public {
        vm.prank(mm);
        flow.setEnabled(key, false);
        vm.expectRevert();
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
        flow.setQuote(key, 2 * WAD, 50, uint128(0.5 ether), 0);  // cap token0 input at 0.5
        vm.expectRevert();
        swap(key, true, -1 ether, "");
    }

    function test_public_liquidity_rejected() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-60, 60, 1 ether, 0), ""
        );
    }

    function test_only_mm_can_quote() public {
        vm.expectRevert();
        flow.setQuote(key, 3 * WAD, 10, 0, 0);
    }

    function test_only_owner_can_pause() public {
        vm.expectRevert();
        flow.setPaused(true);
    }

    function test_mm_withdraw() public {
        vm.prank(mm);
        flow.withdraw(currency0, 1 ether, mm);
    }
}

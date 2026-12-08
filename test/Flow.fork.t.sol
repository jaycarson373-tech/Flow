// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {HookMiner} from "./utils/HookMiner.sol";

import {Flow} from "../src/Flow.sol";
import {FlowRouter} from "../src/FlowRouter.sol";
import {BurnEngine} from "../src/BurnEngine.sol";
import {IFlow} from "../src/interfaces/IFlow.sol";
import {ElysiumConfig} from "../script/ElysiumConfig.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function symbol() external view returns (string memory);
}

/// @notice Montra's launch struct, reconstructed from live launch transactions on Elysium (selector 0x579ba2d5).
struct MontraSocials {
    string telegram;
    string x;
    string website;
    string discord;
    string other;
}

struct MontraMeta {
    string image;
    string description;
    MontraSocials socials;
}

struct MontraLaunch {
    string name;
    string symbol;
    string uri;
    MontraMeta meta;
    uint256 config;
    uint256 supply;
    bytes32 salt;
    address[] feeRecipients;
    uint256[] feeShares;
    uint256 initialBuy;
    uint256 r0;
    uint256 r1;
    uint256 r2;
    uint256 r3;
    uint256 r4;
}

/// @notice Runs against live Elysium state: the real v4 PoolManager, real USDC, the real Ramses V3 USDC/WHYPE
///         TWAP, the real Montra launch factory, and (optionally, via ffi) the live Hyperliquid HYPE mid.
///         Skipped unless ELYSIUM_RPC is set:  ELYSIUM_RPC=https://rpc.elysium.kinetiq.xyz forge test --mc Fork
contract FlowForkTest is Test, ElysiumConfig {
    using PoolIdLibrary for PoolKey;

    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    Flow flow;
    FlowRouter router;
    PoolKey key;
    PoolId id;
    uint256 twap;
    address owner = makeAddr("owner");
    address mm = makeAddr("marketMaker");
    address taker = makeAddr("taker");
    address operator = makeAddr("burnOperator");

    function setUp() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, CHAIN_ID);

        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(IPoolManager(POOL_MANAGER), owner, mm);
        (address hookAddr, bytes32 salt) = HookMiner.find(address(this), flags, type(Flow).creationCode, args);
        flow = new Flow{salt: salt}(IPoolManager(POOL_MANAGER), owner, mm);
        assertEq(address(flow), hookAddr);
        router = new FlowRouter(IPoolManager(POOL_MANAGER));

        key = hypeUsdcKey(address(flow));
        id = key.toId();
        vm.prank(owner);
        flow.setPoolConfig(key, defaultConfig());
        twap = flow.oraclePrice(id);
        IPoolManager(POOL_MANAGER).initialize(key, uint160(FixedPointMathLib.sqrt((twap << 192) / 1e18)));

        // fund the market maker with native HYPE and real USDC, and deposit both
        vm.deal(mm, 1_000 ether);
        deal(USDC, mm, 100_000e6);
        vm.startPrank(mm);
        IERC20F(USDC).approve(address(flow), type(uint256).max);
        flow.deposit{value: 500 ether}(Currency.wrap(address(0)), 500 ether);
        flow.deposit(Currency.wrap(USDC), 50_000e6);
        flow.setQuote(key, twap, 25, 0, 0);
        vm.stopPrank();
        vm.roll(block.number + 1);

        vm.deal(taker, 100 ether);
        deal(USDC, taker, 10_000e6);
        vm.prank(taker);
        IERC20F(USDC).approve(address(router), type(uint256).max);
    }

    function _sellHype(uint128 amount) internal returns (uint256) {
        vm.prank(taker);
        return router.swapExactIn{value: amount}(key, true, amount, 0, taker, block.timestamp);
    }

    function _buyHype(uint128 usdc) internal returns (uint256) {
        vm.prank(taker);
        return router.swapExactIn(key, false, usdc, 0, taker, block.timestamp);
    }

    function test_fork_oracleIsTheRamsesTwap() public view {
        // HYPE has traded between $5 and $500; the TWAP must land in that range in USDC raw per HYPE raw (x1e18)
        assertGt(twap, 5e6);
        assertLt(twap, 500e6);
        assertEq(IERC20F(USDC).symbol(), "USDC");
    }

    function test_fork_swapsBothWaysAgainstQuote() public {
        uint256 usdcBefore = IERC20F(USDC).balanceOf(taker);
        uint256 expectedUsdc = flow.previewSwap(key, true, 1 ether);
        assertEq(_sellHype(1 ether), expectedUsdc);
        assertEq(expectedUsdc, (twap * 9975) / 10000 / 1, "1 HYPE at the quote less 25 bps");
        assertEq(IERC20F(USDC).balanceOf(taker) - usdcBefore, expectedUsdc);

        uint256 hypeBefore = taker.balance;
        uint256 expectedHype = flow.previewSwap(key, false, 100e6);
        assertEq(_buyHype(100e6), expectedHype);
        assertEq(taker.balance - hypeBefore, expectedHype);
        assertEq(expectedHype, (100e6 * 1e18 / twap) * 9975 / 10000);

        IFlow.PoolStats memory s = flow.statsOf(id);
        assertEq(s.fills, 2);
        assertEq(s.volume0, 1 ether);
        assertEq(s.volume1, 100e6);
        assertGt(flow.protocolFees(Currency.wrap(address(0))), 0, "protocol share accrued in HYPE");
    }

    function test_fork_requoteInSameBlockIsNotEffective() public {
        uint256 expected = flow.previewSwap(key, true, 1 ether);
        vm.prank(mm);
        flow.setQuote(key, twap * 9980 / 10000, 25, 0, 0); // 20 bps lower, same block as the swap
        assertEq(_sellHype(1 ether), expected, "filled at the previous block's quote");
    }

    function test_fork_staleQuote_fallbackThenHalt() public {
        IFlow.PoolConfig memory c = defaultConfig();
        vm.roll(block.number + c.maxQuoteAge); // age 31 > 30
        (uint256 out,, bool stale) = flow.previewFill(key, true, 1 ether);
        assertTrue(stale);
        assertEq(out, twap * (10000 - c.fallbackSpreadBps) / 10000);
        assertEq(_sellHype(1 ether), out);

        vm.roll(block.number + c.staleCutoff);
        vm.prank(taker);
        vm.expectRevert();
        router.swapExactIn{value: 1 ether}(key, true, 1 ether, 0, taker, block.timestamp);
    }

    function test_fork_moveAndOracleBounds() public {
        vm.prank(mm);
        vm.expectRevert(); // +1% in one block > 30 bps per block
        flow.setQuote(key, twap * 10100 / 10000, 25, 0, 0);

        vm.roll(block.number + 100); // the move bound now allows 30%, but the Ramses band is 3%
        vm.prank(mm);
        vm.expectRevert();
        flow.setQuote(key, twap * 10500 / 10000, 25, 0, 0);
        vm.prank(mm);
        flow.setQuote(key, twap * 10200 / 10000, 25, 0, 0);
    }

    function test_fork_nativeWithdraw() public {
        address cold = makeAddr("cold");
        vm.prank(mm);
        flow.withdraw(Currency.wrap(address(0)), 123 ether, cold);
        assertEq(cold.balance, 123 ether);
        vm.prank(mm);
        flow.withdraw(Currency.wrap(USDC), 1_000e6, cold);
        assertEq(IERC20F(USDC).balanceOf(cold), 1_000e6);
    }

    /// @notice Quote at the live Hyperliquid HYPE mid (needs network via ffi + curl).
    function test_fork_quoteAtHyperliquidMid() public {
        string[] memory cmd = new string[](3);
        cmd[0] = "bash";
        cmd[1] = "-c";
        cmd[2] = "curl -s -m 10 -X POST https://api.hyperliquid.xyz/info -H 'content-type: application/json' "
            "-d '{\"type\":\"allMids\"}' | python3 -c 'import json,sys;print(json.load(sys.stdin)[\"HYPE\"],end=\"\")'";
        bytes memory raw = vm.ffi(cmd);
        if (raw.length == 0) {
            vm.skip(true);
            return;
        }
        uint256 mid = _parseUsd6(string(raw)); // USDC raw per HYPE raw, x1e18 == USD * 1e6
        emit log_named_uint("hyperliquid HYPE mid (usd x1e6)", mid);
        emit log_named_uint("ramses 10m TWAP  (usd x1e6)", twap);

        vm.roll(block.number + 20);
        vm.prank(mm);
        flow.setQuote(key, mid, 20, 0, 0); // the band rejects this only if HL and Ramses disagree by >3%
        vm.roll(block.number + 1);
        assertEq(_sellHype(2 ether), (2 * mid) * 9980 / 10000);
    }

    /// @notice The flywheel end to end: launch a token through the real Montra factory, route Flow's protocol
    ///         fees to a BurnEngine, and burn.
    function test_fork_protocolFeesBuyAndBurnFlow() public {
        address flowToken = _launchOnMontra("Flow", "FLOW");
        BurnEngine engine = new BurnEngine(POOL_MANAGER, flowToken, owner, operator, 25 ether, 1 hours, 1 days);
        vm.prank(owner);
        flow.setFeeSink(address(engine));

        // taker flow in both directions; the protocol's share always accrues in HYPE
        for (uint256 i; i < 5; i++) {
            _sellHype(10 ether);
            _buyHype(500e6);
        }
        uint256 fees = flow.protocolFees(Currency.wrap(address(0)));
        assertGt(fees, 0);
        assertEq(flow.collectProtocolFees(Currency.wrap(address(0))), fees);
        assertEq(address(engine).balance, fees);

        vm.warp(block.timestamp + 1 hours);
        uint256 deadBefore = IERC20F(flowToken).balanceOf(DEAD);
        vm.prank(operator);
        uint256 burned = engine.burn(1);
        assertGt(burned, 0);
        assertEq(IERC20F(flowToken).balanceOf(DEAD) - deadBefore, burned);
        assertEq(engine.totalHypeSpent(), fees);
        assertEq(address(engine).balance, 0);
        emit log_named_uint("HYPE fees collected (wei)", fees);
        emit log_named_uint("FLOW burned (wei)", burned);
    }

    function _launchOnMontra(string memory name, string memory symbol) internal returns (address token) {
        address creator = makeAddr("flowCreator");
        vm.deal(creator, 1 ether);
        address[] memory recipients = new address[](1);
        recipients[0] = creator;
        uint256[] memory shares = new uint256[](1);
        shares[0] = 10_000;
        MontraLaunch memory p = MontraLaunch({
            name: name,
            symbol: symbol,
            uri: "",
            meta: MontraMeta("", "Flow: a market maker posts a quote every block.", MontraSocials("", "", "", "", "")),
            config: 27,
            supply: 1e27,
            salt: keccak256("flow"),
            feeRecipients: recipients,
            feeShares: shares,
            initialBuy: 1e14,
            r0: 0,
            r1: 0,
            r2: 0,
            r3: 0,
            r4: 0
        });
        vm.prank(creator);
        (bool ok, bytes memory ret) = MONTRA_FACTORY.call{value: 1e14}(abi.encodeWithSelector(0x579ba2d5, p));
        require(ok, "montra launch failed");
        token = abi.decode(ret, (address));
        assertEq(IERC20F(token).symbol(), symbol);
    }

    function _parseUsd6(string memory s) internal pure returns (uint256 v) {
        bytes memory b = bytes(s);
        uint256 decimals;
        bool dot;
        for (uint256 i; i < b.length; i++) {
            if (b[i] == ".") {
                dot = true;
                continue;
            }
            require(b[i] >= "0" && b[i] <= "9", "bad number");
            if (dot) {
                if (decimals == 6) continue;
                decimals++;
            }
            v = v * 10 + (uint8(b[i]) - 48);
        }
        v *= 10 ** (6 - decimals);
    }
}

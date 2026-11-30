// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Flow} from "../src/Flow.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {TestERC20} from "v4-core/src/test/TestERC20.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

/// Public faucet-token fixture for chain 42431. The quote and size are fixed.
contract ModeratoDesk {
    Flow public immutable flow;
    PoolSwapTest public immutable router;
    TestERC20 public immutable tokenA;
    TestERC20 public immutable tokenB;
    constructor(Flow f, PoolSwapTest r, TestERC20 a, TestERC20 b) {
        require(block.chainid == 42431 && address(a) < address(b));
        flow=f; router=r; tokenA=a; tokenB=b;
    }
    function mintPair() external {
        tokenA.mint(msg.sender, 5 ether);
        tokenB.mint(msg.sender, 5 ether);
    }
    function swapOne(bool sellA) external {
        TestERC20 input = sellA ? tokenA : tokenB;
        TestERC20 output = sellA ? tokenB : tokenA;
        PoolKey memory key = PoolKey(Currency.wrap(address(tokenA)), Currency.wrap(address(tokenB)), 3000, 60, IHooks(address(flow)));
        Currency outCurrency = Currency.wrap(address(output));
        if (flow.inventoryOf(outCurrency) < 2 ether) {
            output.mint(address(this), 100 ether);
            output.approve(address(flow), 100 ether);
            flow.deposit(outCurrency, 100 ether);
        }
        flow.setQuote(key, 2 ether, 50, 5 ether, 5 ether);
        require(input.transferFrom(msg.sender, address(this), 1 ether));
        require(input.approve(address(router), 1 ether));
        uint256 beforeOut = output.balanceOf(address(this));
        router.swap(key, SwapParams(sellA, -1 ether, sellA ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false,false), "");
        uint256 received = output.balanceOf(address(this)) - beforeOut;
        require(received == (sellA ? 1.99 ether : 0.4975 ether));
        require(output.transfer(msg.sender, received));
    }
}

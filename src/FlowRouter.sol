// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

interface IERC20Like {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title FlowRouter
/// @notice The smallest useful exact-input router for a Uniswap v4 pool: pay `amountIn` (native HYPE as
///         msg.value, or an approved ERC-20), receive at least `minOut` before `deadline`, or revert.
///         It holds no funds between calls and has no owner.
contract FlowRouter is IUnlockCallback {
    IPoolManager public immutable manager;

    error NotManager();
    error Expired();
    error BadValue();
    error TooLittleReceived(uint256 out, uint256 minOut);
    error TransferFailed();

    event Swapped(
        address indexed sender, address indexed recipient, bool zeroForOne, uint256 amountIn, uint256 amountOut
    );

    struct Call {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        address payer;
        address recipient;
    }

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function swapExactIn(
        PoolKey calldata key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 minOut,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert BadValue();
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        if (input.isAddressZero() ? msg.value != amountIn : msg.value != 0) revert BadValue();
        amountOut = abi.decode(
            manager.unlock(abi.encode(Call(key, zeroForOne, amountIn, msg.sender, recipient))), (uint256)
        );
        if (amountOut < minOut) revert TooLittleReceived(amountOut, minOut);
        emit Swapped(msg.sender, recipient, zeroForOne, amountIn, amountOut);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert NotManager();
        Call memory c = abi.decode(data, (Call));
        BalanceDelta delta = manager.swap(
            c.key,
            SwapParams({
                zeroForOne: c.zeroForOne,
                amountSpecified: -int256(c.amountIn),
                sqrtPriceLimitX96: c.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        (Currency input, Currency output) = c.zeroForOne ? (c.key.currency0, c.key.currency1) : (c.key.currency1, c.key.currency0);
        int128 inDelta = c.zeroForOne ? delta.amount0() : delta.amount1();
        int128 outDelta = c.zeroForOne ? delta.amount1() : delta.amount0();

        uint256 owed = uint256(uint128(-inDelta));
        if (input.isAddressZero()) {
            manager.settle{value: owed}();
            // an exact-input fill consumes all of msg.value; anything a partial fill left is refunded
            if (c.amountIn > owed) {
                (bool ok,) = c.payer.call{value: c.amountIn - owed}("");
                if (!ok) revert TransferFailed();
            }
        } else {
            manager.sync(input);
            if (!IERC20Like(Currency.unwrap(input)).transferFrom(c.payer, address(manager), owed)) {
                revert TransferFailed();
            }
            manager.settle();
        }
        uint256 out = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        if (out != 0) manager.take(output, c.recipient, out);
        return abi.encode(out);
    }
}

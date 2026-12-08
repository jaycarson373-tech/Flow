// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice A Uniswap v3-style pool whose TWAP tick is set directly, for oracle-band tests.
contract MockObservablePool {
    int24 public tick;
    bool public broken;

    function setTick(int24 t) external {
        tick = t;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidity)
    {
        require(!broken, "OLD");
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidity = new uint160[](secondsAgos.length);
        int56 now_ = 1_000_000_000;
        for (uint256 i; i < secondsAgos.length; i++) {
            tickCumulatives[i] = now_ - int56(tick) * int56(uint56(secondsAgos[i]));
        }
    }
}

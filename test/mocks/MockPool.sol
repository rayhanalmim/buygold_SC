// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPancakeV3Pool} from "../../src/interfaces/IPancakeV3Pool.sol";

interface ISwapCallback {
    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

contract MockPool is IPancakeV3Pool {
    address public token0;
    address public token1;
    uint256 public price;
    uint256 public fillBps = 10_000;
    uint256 public keepBps;

    constructor(address token0_, address token1_, uint256 price_) {
        token0 = token0_;
        token1 = token1_;
        price = price_;
    }

    function setPrice(uint256 price_) external {
        price = price_;
    }

    function setFillBps(uint256 fillBps_) external {
        fillBps = fillBps_;
    }

    function setKeepBps(uint256 keepBps_) external {
        keepBps = keepBps_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        public
        virtual
        returns (int256 amount0, int256 amount1)
    {
        uint256 goldAmount = uint256(amountSpecified < 0 ? -amountSpecified : amountSpecified) * fillBps / 10_000;
        uint256 usdtAmount = goldAmount * price / 1e6;
        if (zeroForOne) {
            (amount0, amount1) = (int256(goldAmount), -int256(usdtAmount));
            IERC20(token1).transfer(recipient, usdtAmount * (10_000 - keepBps) / 10_000);
        } else {
            (amount0, amount1) = (-int256(goldAmount), int256(usdtAmount));
            IERC20(token0).transfer(recipient, goldAmount * (10_000 - keepBps) / 10_000);
        }
        ISwapCallback(msg.sender).pancakeV3SwapCallback(amount0, amount1, data);
    }
}

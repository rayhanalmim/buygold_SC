// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BscAddresses} from "../script/BscAddresses.sol";
import {DeployGoldTrader} from "../script/DeployGoldTrader.s.sol";
import {GoldTrader} from "../src/GoldTrader.sol";

contract GoldTraderForkTest is Test {
    IERC20 internal constant XAUT = IERC20(BscAddresses.XAUT);
    IERC20 internal constant USDT = IERC20(BscAddresses.USDT);

    address internal ceo = makeAddr("ceo");
    address internal operator = makeAddr("operator");
    GoldTrader internal trader;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        trader = new DeployGoldTrader().deploy(ceo, operator, makeAddr("guardian"), 10_000e18, 50_000e18);
        deal(address(USDT), ceo, 20_000e18);

        vm.startPrank(ceo);
        USDT.approve(address(trader), type(uint256).max);
        XAUT.approve(address(trader), type(uint256).max);
        vm.stopPrank();
    }

    function testFork_BuyAndSellOnTheRealPool() public {
        uint256[4] memory amounts = [uint256(2770), 13_850, 277_000, 2_700_000];
        for (uint256 i; i < amounts.length; i++) {
            vm.startPrank(operator);
            uint256 gasBefore = gasleft();
            uint256 spent = trader.buy(bytes32(i * 2 + 1), amounts[i], type(uint256).max, block.timestamp);
            uint256 buyGas = gasBefore - gasleft();
            assertEq(XAUT.balanceOf(ceo), amounts[i]);

            gasBefore = gasleft();
            uint256 received = trader.sell(bytes32(i * 2 + 2), amounts[i], 0, block.timestamp);
            vm.stopPrank();

            assertEq(XAUT.balanceOf(ceo), 0);
            assertLt(received, spent);
            assertEq(XAUT.balanceOf(address(trader)) + USDT.balanceOf(address(trader)), 0);
            console2.log("spent / received (cents)", spent / 1e16, received / 1e16);
            console2.log("gas buy / sell", buyGas, gasBefore - gasleft());
        }
    }

    function testFork_OnlyThePoolCanUseTheApproval() public {
        vm.prank(operator);
        vm.expectRevert(GoldTrader.OnlyPool.selector);
        trader.pancakeV3SwapCallback(0, 1000e18, "");
        assertEq(USDT.balanceOf(ceo), 20_000e18);
    }
}

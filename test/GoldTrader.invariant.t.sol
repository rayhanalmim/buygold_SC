// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {GoldTrader} from "../src/GoldTrader.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockPool} from "./mocks/MockPool.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";

contract StolenOperator is Test {
    uint256 private constant PRICE = 3600e18;

    GoldTrader private immutable trader;
    MockPool private immutable pool;
    MockPriceFeed private immutable feed;
    address private immutable operator;

    uint256 public fills;

    constructor(GoldTrader trader_, MockPool pool_, MockPriceFeed feed_, address operator_) {
        trader = trader_;
        pool = pool_;
        feed = feed_;
        operator = operator_;
    }

    function buy(bytes32 id, uint256 amount, uint256 price) external {
        _move(price);
        vm.prank(operator);
        trader.buy(id, bound(amount, 1, 3e6), type(uint256).max, block.timestamp);
        fills++;
    }

    function sell(bytes32 id, uint256 amount, uint256 price) external {
        _move(price);
        vm.prank(operator);
        trader.sell(id, bound(amount, 1, 3e6), 0, block.timestamp);
        fills++;
    }

    function callback(int256 a, int256 b) external {
        vm.prank(operator);
        trader.pancakeV3SwapCallback(a, b, "");
    }

    function _move(uint256 price) private {
        pool.setPrice(bound(price, PRICE / 2, PRICE * 2));
        feed.set(3600e8, block.timestamp);
    }
}

contract GoldTraderInvariantTest is BaseTest {
    StolenOperator internal handler;
    uint256 internal startValue;

    function setUp() public override {
        super.setUp();
        gold.mint(ceo, 20 * OZ);
        startValue = _walletValue();
        handler = new StolenOperator(trader, pool, feed, operator);
        targetContract(address(handler));
    }

    function invariant_ContractNeverHoldsFunds() public view {
        assertEq(gold.balanceOf(address(trader)), 0);
        assertEq(usdt.balanceOf(address(trader)), 0);
    }

    function invariant_AttackerNeverReceivesFunds() public view {
        assertEq(gold.balanceOf(operator) + gold.balanceOf(address(handler)), 0);
        assertEq(usdt.balanceOf(operator) + usdt.balanceOf(address(handler)), 0);
    }

    function invariant_LossIsCappedByDailyLimitAndPriceGuard() public view {
        uint256 worstLoss = uint256(50_000 * USD) * 153 / 10_000;
        assertGe(_walletValue() + worstLoss, startValue);
    }

    function invariant_DailyVolumeStaysInsideLimit() public view {
        assertLe(trader.dailyVolume(block.timestamp / 1 days), 50_000 * USD);
    }

    function _walletValue() private view returns (uint256) {
        return usdt.balanceOf(ceo) + gold.balanceOf(ceo) * PRICE / OZ;
    }
}

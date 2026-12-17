// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {GoldTrader} from "../src/GoldTrader.sol";
import {MockPool} from "./mocks/MockPool.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockToken} from "./mocks/MockToken.sol";

abstract contract BaseTest is Test {
    uint256 internal constant OZ = 1e6;
    uint256 internal constant USD = 1e18;
    uint256 internal constant PRICE = 3600 * USD;

    address internal ceo = makeAddr("ceo");
    address internal operator = makeAddr("operator");
    address internal guardian = makeAddr("guardian");
    address internal attacker = makeAddr("attacker");

    MockToken internal gold;
    MockToken internal usdt;
    MockPool internal pool;
    MockPriceFeed internal feed;
    GoldTrader internal trader;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        gold = new MockToken("XAUt", 6);
        usdt = new MockToken("USDT", 18);
        pool = new MockPool(address(gold), address(usdt), PRICE);
        feed = new MockPriceFeed(3600e8);
        trader = _deploy(ceo, operator, guardian, _limits(10_000, 50_000), _guard(50, 150, 1 hours));

        gold.mint(address(pool), 10_000 * OZ);
        usdt.mint(address(pool), 50_000_000 * USD);
        usdt.mint(ceo, 100_000 * USD);

        vm.startPrank(ceo);
        usdt.approve(address(trader), type(uint256).max);
        gold.approve(address(trader), type(uint256).max);
        vm.stopPrank();
    }

    function _deploy(
        address ceo_,
        address operator_,
        address guardian_,
        GoldTrader.Limits memory limits_,
        GoldTrader.PriceGuard memory guard_
    ) internal returns (GoldTrader) {
        return new GoldTrader(ceo_, operator_, guardian_, pool, gold, usdt, feed, limits_, guard_);
    }

    function _limits(uint256 order, uint256 daily) internal pure returns (GoldTrader.Limits memory) {
        return GoldTrader.Limits({maxOrderUsdt: uint128(order * USD), maxDailyUsdt: uint128(daily * USD)});
    }

    function _guard(uint16 buyBps, uint16 sellBps, uint32 age) internal pure returns (GoldTrader.PriceGuard memory) {
        return GoldTrader.PriceGuard({maxBuyPremiumBps: buyBps, maxSellDiscountBps: sellBps, maxFeedAge: age});
    }

    function _buy(bytes32 id, uint256 goldOut) internal returns (uint256) {
        vm.prank(operator);
        return trader.buy(id, goldOut, type(uint256).max, block.timestamp);
    }

    function _sell(bytes32 id, uint256 goldIn) internal returns (uint256) {
        vm.prank(operator);
        return trader.sell(id, goldIn, 0, block.timestamp);
    }
}

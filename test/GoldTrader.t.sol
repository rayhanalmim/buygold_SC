// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {GoldTrader} from "../src/GoldTrader.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockToken} from "./mocks/MockToken.sol";

contract GoldTraderTest is BaseTest {
    function test_BuyMovesUsdtOutAndGoldIntoCeoWallet() public {
        uint256 usdtIn = _buy("1", OZ);

        assertEq(usdtIn, PRICE);
        assertEq(gold.balanceOf(ceo), OZ);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD - PRICE);
        _assertTraderEmpty();

        GoldTrader.Fill memory fill = trader.fillOf("1");
        assertEq(uint8(fill.side), uint8(GoldTrader.Side.Buy));
        assertEq(fill.gold, OZ);
        assertEq(fill.usdt, PRICE);
        assertEq(fill.filledAt, block.timestamp);
    }

    function test_SellMovesGoldOutAndUsdtIntoCeoWallet() public {
        _buy("1", OZ);
        uint256 usdtOut = _sell("2", OZ / 2);

        assertEq(usdtOut, PRICE / 2);
        assertEq(gold.balanceOf(ceo), OZ / 2);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD - PRICE / 2);
        _assertTraderEmpty();
        assertEq(uint8(trader.fillOf("2").side), uint8(GoldTrader.Side.Sell));
    }

    function test_OrderRunsOnlyOnce() public {
        _buy("1", OZ);
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.OrderAlreadyFilled.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
        vm.expectRevert(GoldTrader.OrderAlreadyFilled.selector);
        trader.sell("1", OZ, 0, block.timestamp);
    }

    function test_FailedOrderCanBeRetried() public {
        pool.setPrice(PRICE * 2);
        vm.prank(operator);
        vm.expectRevert();
        trader.buy("1", OZ, type(uint256).max, block.timestamp);

        pool.setPrice(PRICE);
        _buy("1", OZ);
        assertEq(gold.balanceOf(ceo), OZ);
    }

    function test_OnlyOperatorCanTrade() public {
        address[3] memory callers = [ceo, guardian, attacker];
        for (uint256 i; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert(GoldTrader.OnlyOperator.selector);
            trader.buy("1", OZ, type(uint256).max, block.timestamp);
            vm.expectRevert(GoldTrader.OnlyOperator.selector);
            trader.sell("1", OZ, 0, block.timestamp);
            vm.stopPrank();
        }
    }

    function test_CallbackCannotBeCalledDirectly() public {
        address[4] memory callers = [attacker, operator, ceo, address(pool)];
        for (uint256 i; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(GoldTrader.OnlyPool.selector);
            trader.pancakeV3SwapCallback(0, int256(1000 * USD), "");
        }
    }

    function test_AttackerCannotUseThePoolToReachTheWallet() public {
        FakePool fake = new FakePool();
        vm.expectRevert(GoldTrader.OnlyPool.selector);
        fake.attack(trader, 1000 * USD);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD);
    }

    function test_RevertsAfterDeadline() public {
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.OrderExpired.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp - 1);
        vm.expectRevert(GoldTrader.OrderExpired.selector);
        trader.sell("1", OZ, 0, block.timestamp - 1);
    }

    function test_RevertsOnEmptyOrder() public {
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.InvalidOrder.selector);
        trader.buy("1", 0, type(uint256).max, block.timestamp);
        vm.expectRevert(GoldTrader.InvalidOrder.selector);
        trader.buy(0, OZ, type(uint256).max, block.timestamp);
    }

    function test_SlippageLimits() public {
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(GoldTrader.SlippageExceeded.selector, PRICE, PRICE - 1));
        trader.buy("1", OZ, PRICE - 1, block.timestamp);

        trader.buy("1", OZ, PRICE, block.timestamp);

        vm.expectRevert(abi.encodeWithSelector(GoldTrader.SlippageExceeded.selector, PRICE, PRICE + 1));
        trader.sell("2", OZ, PRICE + 1, block.timestamp);
    }

    function test_PriceGuardBlocksExpensiveBuys() public {
        pool.setPrice(PRICE * 10_050 / 10_000);
        _buy("1", OZ);

        pool.setPrice(PRICE * 10_051 / 10_000);
        vm.prank(operator);
        vm.expectPartialRevert(GoldTrader.PriceOutOfRange.selector);
        trader.buy("2", OZ, type(uint256).max, block.timestamp);
    }

    function test_PriceGuardBlocksCheapSells() public {
        _buy("1", 2 * OZ);
        pool.setPrice(PRICE * 9850 / 10_000);
        _sell("2", OZ);

        pool.setPrice(PRICE * 9849 / 10_000);
        vm.prank(operator);
        vm.expectPartialRevert(GoldTrader.PriceOutOfRange.selector);
        trader.sell("3", OZ, 0, block.timestamp);
    }

    function test_StaleOrBrokenFeedStopsTrading() public {
        vm.startPrank(operator);
        feed.set(3600e8, block.timestamp - 1 hours - 1);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);

        feed.set(0, block.timestamp);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);

        feed.set(3600e8, block.timestamp + 1);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
    }

    function test_OrderLimit() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(GoldTrader.OrderLimitExceeded.selector, 3 * PRICE, 10_000 * USD));
        trader.buy("1", 3 * OZ, type(uint256).max, block.timestamp);
    }

    function test_DailyLimitCountsBuysAndSellsAndResets() public {
        vm.prank(ceo);
        trader.setLimits(_limits(10_000, 10_000));

        _buy("1", OZ);
        _sell("2", OZ);
        assertEq(trader.remainingToday(), 2800 * USD);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(GoldTrader.DailyLimitExceeded.selector, PRICE, 2800 * USD));
        trader.buy("3", OZ, type(uint256).max, block.timestamp);

        vm.warp(block.timestamp + 1 days);
        feed.set(3600e8, block.timestamp);
        _buy("3", OZ);
    }

    function test_RemainingTodayIsZeroWhenLimitIsLowered() public {
        _buy("1", 2 * OZ);
        vm.prank(ceo);
        trader.setLimits(_limits(100, 100));
        assertEq(trader.remainingToday(), 0);
    }

    function test_PartialFillReverts() public {
        _buy("1", OZ);
        pool.setFillBps(9999);
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.IncompleteFill.selector);
        trader.buy("2", OZ, type(uint256).max, block.timestamp);
        vm.expectRevert(GoldTrader.IncompleteFill.selector);
        trader.sell("3", OZ, 0, block.timestamp);
    }

    function test_ShortDeliveryReverts() public {
        _buy("1", OZ);
        pool.setKeepBps(1);
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.IncompleteFill.selector);
        trader.buy("2", OZ, type(uint256).max, block.timestamp);
        vm.expectRevert(GoldTrader.IncompleteFill.selector);
        trader.sell("3", OZ, 0, block.timestamp);
    }

    function test_CeoCanStopTradingByRemovingApproval() public {
        vm.prank(ceo);
        usdt.approve(address(trader), 0);
        vm.prank(operator);
        vm.expectRevert();
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
    }

    function test_PauseAndUnpause() public {
        vm.prank(attacker);
        vm.expectRevert(GoldTrader.OnlyGuardian.selector);
        trader.pause();

        vm.prank(guardian);
        trader.pause();
        vm.prank(operator);
        vm.expectRevert(GoldTrader.TradingPaused.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);

        vm.prank(guardian);
        vm.expectRevert(GoldTrader.OnlyCeo.selector);
        trader.unpause();

        vm.prank(ceo);
        trader.unpause();
        _buy("1", OZ);

        vm.prank(ceo);
        trader.pause();
        assertTrue(trader.paused());
    }

    function test_OnlyCeoCanChangeSettings() public {
        address[3] memory callers = [operator, guardian, attacker];
        for (uint256 i; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.setOperator(attacker);
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.setGuardian(attacker);
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.unpause();
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.setLimits(_limits(1, 1));
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.setPriceGuard(_guard(1, 1, 1));
            vm.expectRevert(GoldTrader.OnlyCeo.selector);
            trader.rescue(usdt);
            vm.stopPrank();
        }
    }

    function test_CeoReplacesOperator() public {
        address next = makeAddr("next");
        vm.prank(ceo);
        trader.setOperator(next);

        vm.prank(operator);
        vm.expectRevert(GoldTrader.OnlyOperator.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);

        vm.prank(next);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
    }

    function test_RescueSendsOnlyToCeo() public {
        MockToken other = new MockToken("OTHER", 18);
        other.mint(address(trader), 5);
        usdt.mint(address(trader), 7);
        uint256 before = usdt.balanceOf(ceo);

        vm.startPrank(ceo);
        trader.rescue(other);
        trader.rescue(usdt);

        assertEq(other.balanceOf(ceo), 5);
        assertEq(usdt.balanceOf(ceo), before + 7);
        _assertTraderEmpty();
    }

    function test_InvalidSettingsRevert() public {
        vm.startPrank(ceo);
        vm.expectRevert(GoldTrader.ZeroAddress.selector);
        trader.setOperator(address(0));
        vm.expectRevert(GoldTrader.ZeroAddress.selector);
        trader.setGuardian(address(0));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setLimits(_limits(0, 1));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setLimits(_limits(2, 1));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setPriceGuard(_guard(501, 1, 1));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setPriceGuard(_guard(1, 501, 1));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setPriceGuard(_guard(1, 1, 0));
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        trader.setPriceGuard(_guard(1, 1, 1 days + 1));
    }

    function test_InvalidConstructorReverts() public {
        GoldTrader.Limits memory limits = _limits(1, 1);
        GoldTrader.PriceGuard memory guard = _guard(1, 1, 1);

        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        _deploy(address(0), operator, guardian, limits, guard);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        _deploy(ceo, ceo, guardian, limits, guard);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        new GoldTrader(ceo, operator, guardian, pool, usdt, gold, feed, limits, guard);
        feed.setDecimals(18);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        _deploy(ceo, operator, guardian, limits, guard);
    }

    function testFuzz_BuyThenSellKeepsEverythingInCeoWallet(uint256 amount, uint256 price) public {
        amount = bound(amount, 1, 2 * OZ);
        price = bound(price, PRICE * 9900 / 10_000, PRICE * 10_050 / 10_000);
        pool.setPrice(price);

        uint256 spent = _buy("1", amount);
        assertEq(gold.balanceOf(ceo), amount);
        uint256 received = _sell("2", amount);

        assertEq(gold.balanceOf(ceo), 0);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD - spent + received);
        _assertTraderEmpty();
    }

    function _assertTraderEmpty() private view {
        assertEq(gold.balanceOf(address(trader)), 0);
        assertEq(usdt.balanceOf(address(trader)), 0);
    }
}

contract FakePool {
    function attack(GoldTrader trader, uint256 amount) external {
        trader.pancakeV3SwapCallback(0, int256(amount), "");
    }
}

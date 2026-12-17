// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {GoldTrader} from "../src/GoldTrader.sol";
import {IPancakeV3Pool} from "../src/interfaces/IPancakeV3Pool.sol";
import {BaseTest} from "./BaseTest.sol";
import {MockPool} from "./mocks/MockPool.sol";

contract ReenteringPool is MockPool {
    address private _target;
    bytes private _attack;
    bool public reentered;
    bytes4 public attackError;

    constructor(address gold, address usdt, uint256 price) MockPool(gold, usdt, price) {}

    function arm(address target, bytes calldata attack) external {
        _target = target;
        _attack = attack;
    }

    function swap(address recipient, bool zeroForOne, int256 amount, uint160 limit, bytes calldata data)
        public
        override
        returns (int256, int256)
    {
        bytes memory attack = _attack;
        if (attack.length != 0) {
            delete _attack;
            bytes memory reason;
            (reentered, reason) = _target.call(attack);
            attackError = bytes4(reason);
        }
        return super.swap(recipient, zeroForOne, amount, limit, data);
    }
}

contract Outsider {
    function forward(address target, bytes calldata data) external {
        (bool success, bytes memory reason) = target.call(data);
        if (!success) {
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
    }
}

contract GoldTraderAttackTest is BaseTest {
    function test_OutsiderCannotUseTheApprovalDuringASwap() public {
        ReenteringPool hostile = new ReenteringPool(address(gold), address(usdt), PRICE);
        GoldTrader target = new GoldTrader(
            ceo, operator, guardian, hostile, gold, usdt, feed, _limits(10_000, 50_000), _guard(50, 150, 1 hours)
        );
        gold.mint(address(hostile), 100 * OZ);
        vm.prank(ceo);
        usdt.approve(address(target), type(uint256).max);

        Outsider outsider = new Outsider();
        bytes memory steal = abi.encodeCall(GoldTrader.pancakeV3SwapCallback, (int256(0), int256(1_000 * USD), ""));
        hostile.arm(address(outsider), abi.encodeCall(Outsider.forward, (address(target), steal)));
        vm.prank(operator);
        target.buy("1", OZ, type(uint256).max, block.timestamp);

        assertFalse(hostile.reentered());
        assertEq(hostile.attackError(), GoldTrader.OnlyPool.selector);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD - PRICE);
    }

    function test_TooMuchGoldIsRefusedToo() public {
        pool.setFillBps(10_001);
        vm.prank(operator);
        vm.expectRevert(GoldTrader.IncompleteFill.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
    }

    function test_RepeatingAnOrderFromInsideItsOwnSwapFails() public {
        ReenteringPool hostile = new ReenteringPool(address(gold), address(usdt), PRICE);
        GoldTrader target = new GoldTrader(
            ceo,
            address(hostile),
            guardian,
            hostile,
            gold,
            usdt,
            feed,
            _limits(10_000, 50_000),
            _guard(50, 150, 1 hours)
        );
        gold.mint(address(hostile), 100 * OZ);
        vm.prank(ceo);
        usdt.approve(address(target), type(uint256).max);

        bytes memory order = abi.encodeCall(GoldTrader.buy, ("1", OZ, type(uint256).max, block.timestamp));
        hostile.arm(address(target), order);
        vm.prank(address(hostile));
        (bool success, bytes memory reason) = address(target).call(order);

        assertFalse(success);
        assertEq(bytes4(reason), GoldTrader.OnlyPool.selector);
        assertEq(usdt.balanceOf(ceo), 100_000 * USD);
        assertEq(gold.balanceOf(ceo), 0);
        assertEq(uint8(target.fillOf("1").side), 0);
    }

    function test_PoolCannotTakeFundsAfterTheSwap() public {
        _buy("1", OZ);
        uint256 left = usdt.balanceOf(ceo);
        vm.prank(address(pool));
        vm.expectRevert(GoldTrader.OnlyPool.selector);
        trader.pancakeV3SwapCallback(int256(OZ), int256(PRICE), "");

        _sell("2", OZ / 2);
        left = usdt.balanceOf(ceo);
        vm.prank(address(pool));
        vm.expectRevert(GoldTrader.OnlyPool.selector);
        trader.pancakeV3SwapCallback(int256(OZ), int256(PRICE), "");
        assertEq(usdt.balanceOf(ceo), left);
        assertEq(gold.balanceOf(ceo), OZ / 2);
    }

    function test_SellChecksPauseOrderAndFeed() public {
        _buy("1", 2 * OZ);
        vm.startPrank(operator);
        vm.expectRevert(GoldTrader.InvalidOrder.selector);
        trader.sell("2", 0, 0, block.timestamp);
        vm.expectRevert(GoldTrader.InvalidOrder.selector);
        trader.sell(0, OZ, 0, block.timestamp);

        feed.set(-1, block.timestamp);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.sell("2", OZ, 0, block.timestamp);
        feed.set(3600e8, block.timestamp - 1 hours - 1);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.sell("2", OZ, 0, block.timestamp);
        vm.stopPrank();

        feed.set(3600e8, block.timestamp);
        vm.prank(guardian);
        trader.pause();
        vm.prank(operator);
        vm.expectRevert(GoldTrader.TradingPaused.selector);
        trader.sell("2", OZ, 0, block.timestamp);
    }

    function test_ExactBoundariesAreAccepted() public {
        feed.set(3600e8, block.timestamp - 1 hours);
        vm.prank(ceo);
        trader.setLimits(_limits(3600, 7200));

        _buy("1", OZ);
        vm.prank(operator);
        assertEq(trader.sell("2", OZ, PRICE, block.timestamp), PRICE);
        assertEq(trader.remainingToday(), 0);

        vm.startPrank(ceo);
        trader.setLimits(_limits(1, 1));
        trader.setPriceGuard(_guard(500, 500, 1 days));
        vm.stopPrank();
    }

    function test_DailyLimitResetsExactlyAtMidnightUtc() public {
        uint256 midnight = (block.timestamp / 1 days + 1) * 1 days;
        vm.prank(ceo);
        trader.setLimits(_limits(3600, 3600));

        vm.warp(midnight - 1);
        feed.set(3600e8, block.timestamp);
        _buy("1", OZ);
        assertEq(trader.remainingToday(), 0);

        vm.warp(midnight);
        assertEq(trader.remainingToday(), PRICE);
        _buy("2", OZ);
    }

    function test_FilledOrderNeverRunsAgain() public {
        _buy("1", OZ);
        vm.warp(block.timestamp + 3650 days);
        feed.set(3600e8, block.timestamp);
        vm.prank(operator);
        vm.expectRevert(GoldTrader.OrderAlreadyFilled.selector);
        trader.buy("1", OZ, type(uint256).max, block.timestamp);
    }

    function test_SellWithoutEnoughGoldFails() public {
        _buy("1", OZ);
        vm.prank(operator);
        vm.expectRevert();
        trader.sell("2", OZ + 1, 0, block.timestamp);
        assertEq(gold.balanceOf(ceo), OZ);
    }

    function test_ConstructorChecksEachTokenAndTheGuards() public {
        GoldTrader.Limits memory limits = _limits(1, 1);
        GoldTrader.PriceGuard memory guard = _guard(1, 1, 1);

        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        new GoldTrader(ceo, operator, guardian, pool, gold, gold, feed, limits, guard);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        new GoldTrader(ceo, operator, guardian, pool, usdt, usdt, feed, limits, guard);
        vm.expectRevert(GoldTrader.ZeroAddress.selector);
        _deploy(ceo, address(0), guardian, limits, guard);
        vm.expectRevert(GoldTrader.ZeroAddress.selector);
        _deploy(ceo, operator, address(0), limits, guard);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        _deploy(ceo, operator, guardian, _limits(0, 0), guard);
        vm.expectRevert(GoldTrader.InvalidConfig.selector);
        _deploy(ceo, operator, guardian, limits, _guard(501, 1, 1));
    }

    function test_EveryChangeIsAnnounced() public {
        vm.expectEmit(address(trader));
        emit GoldTrader.OrderFilled("1", GoldTrader.Side.Buy, OZ, PRICE);
        _buy("1", OZ);
        vm.expectEmit(address(trader));
        emit GoldTrader.OrderFilled("2", GoldTrader.Side.Sell, OZ, PRICE);
        _sell("2", OZ);

        vm.prank(guardian);
        vm.expectEmit(address(trader));
        emit GoldTrader.Paused(guardian);
        trader.pause();

        vm.startPrank(ceo);
        vm.expectEmit(address(trader));
        emit GoldTrader.Unpaused();
        trader.unpause();
        vm.expectEmit(address(trader));
        emit GoldTrader.OperatorChanged(attacker);
        trader.setOperator(attacker);
        vm.expectEmit(address(trader));
        emit GoldTrader.GuardianChanged(attacker);
        trader.setGuardian(attacker);
        vm.expectEmit(address(trader));
        emit GoldTrader.LimitsChanged(5 * USD, 6 * USD);
        trader.setLimits(_limits(5, 6));
        vm.expectEmit(address(trader));
        emit GoldTrader.PriceGuardChanged(7, 8, 9);
        trader.setPriceGuard(_guard(7, 8, 9));
        usdt.mint(address(trader), 3);
        vm.expectEmit(address(trader));
        emit GoldTrader.Rescued(address(usdt), 3);
        trader.rescue(usdt);
        vm.stopPrank();

        assertEq(trader.operator(), attacker);
        assertEq(trader.guardian(), attacker);
        (uint256 order, uint256 daily) = trader.limits();
        (uint256 premium, uint256 discount, uint256 age) = trader.priceGuard();
        assertEq(abi.encode(order, daily, premium, discount, age), abi.encode(5 * USD, 6 * USD, 7, 8, 9));
    }

    function testFuzz_NobodyElseCanDoAnything(address caller, bytes32 id, uint256 amount) public {
        vm.assume(caller != ceo && caller != operator && caller != guardian);
        bytes[] memory calls = new bytes[](10);
        calls[0] = abi.encodeCall(GoldTrader.buy, (id, amount, type(uint256).max, type(uint256).max));
        calls[1] = abi.encodeCall(GoldTrader.sell, (id, amount, 0, type(uint256).max));
        calls[2] = abi.encodeCall(GoldTrader.pancakeV3SwapCallback, (int256(amount), int256(amount), ""));
        calls[3] = abi.encodeCall(GoldTrader.pause, ());
        calls[4] = abi.encodeCall(GoldTrader.unpause, ());
        calls[5] = abi.encodeCall(GoldTrader.setOperator, (caller));
        calls[6] = abi.encodeCall(GoldTrader.setGuardian, (caller));
        calls[7] = abi.encodeCall(GoldTrader.setLimits, (_limits(1, 1)));
        calls[8] = abi.encodeCall(GoldTrader.setPriceGuard, (_guard(1, 1, 1)));
        calls[9] = abi.encodeCall(GoldTrader.rescue, (usdt));

        for (uint256 i; i < calls.length; i++) {
            vm.prank(caller);
            (bool success,) = address(trader).call(calls[i]);
            assertFalse(success);
        }
        vm.deal(caller, 1);
        vm.prank(caller);
        (bool paid,) = address(trader).call{value: 1}("");
        assertFalse(paid);
    }

    function testFuzz_PriceIsAlwaysInsideTheGuard(
        uint256 amount,
        uint256 price,
        uint256 feedPrice,
        uint16 up,
        uint16 down
    ) public {
        feedPrice = bound(feedPrice, 100e8, 100_000e8);
        uint256 fair = feedPrice * 1e10;
        price = bound(price, fair / 2, fair * 2);
        amount = bound(amount, 1, 10_000 * USD * OZ / price);
        up = uint16(bound(up, 0, 500));
        down = uint16(bound(down, 0, 500));

        vm.prank(ceo);
        trader.setPriceGuard(_guard(up, down, 1 hours));
        pool.setPrice(price);
        feed.set(int256(feedPrice), block.timestamp);
        gold.mint(ceo, amount);

        vm.startPrank(operator);
        try trader.buy("1", amount, type(uint256).max, block.timestamp) returns (uint256 paid) {
            assertLe(paid * 10_000, amount * feedPrice * 1e4 * (10_000 + up));
        } catch {
            assertGt(amount * price / OZ, amount * feedPrice * 1e4 * (10_000 + up) / 10_000);
        }
        try trader.sell("2", amount, 0, block.timestamp) returns (uint256 received) {
            assertGe(received, amount * feedPrice * 1e4 * (10_000 - down) / 10_000);
        } catch {
            assertLt(amount * price / OZ, amount * feedPrice * 1e4 * (10_000 - down) / 10_000);
        }
    }

    function testFuzz_HugeAmountsFailSafely(uint256 amount) public {
        amount = bound(amount, 1e20, type(uint256).max);
        vm.startPrank(operator);
        vm.expectRevert();
        trader.buy("1", amount, type(uint256).max, block.timestamp);
        vm.expectRevert();
        trader.sell("1", amount, 0, block.timestamp);
    }
}

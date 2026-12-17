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
    address private immutable ceo;

    uint256 public fills;
    uint256 public bought;
    uint256 public sold;
    uint256 public spent;
    uint256 public received;
    uint256 public allowedLoss;
    bool public ruleBroken;
    mapping(bytes32 id => uint256 count) public timesFilled;
    mapping(uint256 day => uint256 usdt) public volume;
    mapping(uint256 day => uint256 usdt) public highestLimit;

    constructor(GoldTrader trader_, MockPool pool_, MockPriceFeed feed_, address operator_, address ceo_) {
        trader = trader_;
        pool = pool_;
        feed = feed_;
        operator = operator_;
        ceo = ceo_;
    }

    function buy(uint256 id, uint256 amount, uint256 price) external {
        _trade(true, id, amount, price);
    }

    function sell(uint256 id, uint256 amount, uint256 price) external {
        _trade(false, id, amount, price);
    }

    function callback(int256 a, int256 b, bool asPool) external {
        vm.prank(asPool ? address(pool) : operator);
        try trader.pancakeV3SwapCallback(a, b, "") {
            ruleBroken = true;
        } catch {}
    }

    function takeControl(uint256 choice) external {
        bytes[5] memory calls = [
            abi.encodeCall(GoldTrader.setOperator, (address(this))),
            abi.encodeCall(GoldTrader.setGuardian, (address(this))),
            abi.encodeCall(GoldTrader.unpause, ()),
            abi.encodeCall(GoldTrader.setLimits, (GoldTrader.Limits(1e30, 1e30))),
            abi.encodeCall(GoldTrader.setPriceGuard, (GoldTrader.PriceGuard(500, 500, 1 days)))
        ];
        vm.prank(operator);
        (bool success,) = address(trader).call(calls[choice % 5]);
        if (success) ruleBroken = true;
    }

    function wait_(uint256 time) external {
        vm.warp(block.timestamp + bound(time, 1 minutes, 12 hours));
    }

    function changeLimits(uint256 order, uint256 daily) external {
        daily = bound(daily, 1_000e18, 50_000e18);
        order = bound(order, 500e18, daily);
        vm.prank(ceo);
        trader.setLimits(GoldTrader.Limits(uint128(order), uint128(daily)));
    }

    function togglePause() external {
        vm.startPrank(ceo);
        if (trader.paused()) trader.unpause();
        else trader.pause();
        vm.stopPrank();
    }

    function _trade(bool isBuy, uint256 id, uint256 amount, uint256 price) private {
        bytes32 orderId = bytes32(bound(id, 0, 200));
        amount = bound(amount, 1, 3e6);
        pool.setPrice(bound(price, PRICE * 97 / 100, PRICE * 102 / 100));
        feed.set(3600e8, block.timestamp);

        (uint256 maxOrder, uint256 maxDaily) = trader.limits();
        bool mustFail = trader.paused() || orderId == 0 || timesFilled[orderId] != 0;
        vm.prank(operator);
        (bool success, bytes memory result) = address(trader).call(
            isBuy
                ? abi.encodeCall(GoldTrader.buy, (orderId, amount, type(uint256).max, block.timestamp))
                : abi.encodeCall(GoldTrader.sell, (orderId, amount, 0, block.timestamp))
        );
        if (!success) return;

        uint256 usdt = abi.decode(result, (uint256));
        uint256 day = block.timestamp / 1 days;
        uint256 fair = amount * PRICE / 1e6;
        fills++;
        timesFilled[orderId]++;
        volume[day] += usdt;
        if (maxDaily > highestLimit[day]) highestLimit[day] = maxDaily;
        if (mustFail || usdt > maxOrder || volume[day] > maxDaily) ruleBroken = true;

        GoldTrader.Fill memory fill = trader.fillOf(orderId);
        if (uint8(fill.side) != (isBuy ? 1 : 2) || fill.gold != amount || fill.usdt != usdt) ruleBroken = true;
        if (isBuy) {
            bought += amount;
            spent += usdt;
            allowedLoss += fair * 50 / 10_000;
        } else {
            sold += amount;
            received += usdt;
            allowedLoss += fair * 150 / 10_000 + 1;
        }
    }
}

contract GoldTraderInvariantTest is BaseTest {
    StolenOperator internal handler;
    uint256 internal startValue;

    function setUp() public override {
        super.setUp();
        gold.mint(ceo, 20 * OZ);
        usdt.mint(ceo, 900_000 * USD);
        startValue = _walletValue();
        handler = new StolenOperator(trader, pool, feed, operator, ceo);
        targetContract(address(handler));
    }

    function invariant_NoRuleIsEverBroken() public view {
        assertFalse(handler.ruleBroken());
    }

    function invariant_ContractNeverHoldsFunds() public view {
        assertEq(gold.balanceOf(address(trader)), 0);
        assertEq(usdt.balanceOf(address(trader)), 0);
    }

    function invariant_AttackerNeverReceivesFunds() public view {
        assertEq(gold.balanceOf(operator) + gold.balanceOf(address(handler)), 0);
        assertEq(usdt.balanceOf(operator) + usdt.balanceOf(address(handler)), 0);
    }

    function invariant_CeoWalletMatchesTheRecordedFills() public view {
        assertEq(gold.balanceOf(ceo), 20 * OZ + handler.bought() - handler.sold());
        assertEq(usdt.balanceOf(ceo), 1_000_000 * USD - handler.spent() + handler.received());
    }

    function invariant_LossIsCappedByThePriceGuard() public view {
        assertGe(_walletValue() + handler.allowedLoss(), startValue);
    }

    function invariant_DailyVolumeStaysInsideLimit() public view {
        uint256 day = block.timestamp / 1 days;
        assertEq(trader.dailyVolume(day), handler.volume(day));
        assertLe(trader.dailyVolume(day), handler.highestLimit(day));
    }

    function _walletValue() private view returns (uint256) {
        return usdt.balanceOf(ceo) + gold.balanceOf(ceo) * PRICE / OZ;
    }
}

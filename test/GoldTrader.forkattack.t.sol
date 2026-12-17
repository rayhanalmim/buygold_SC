// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BscAddresses} from "../script/BscAddresses.sol";
import {DeployGoldTrader} from "../script/DeployGoldTrader.s.sol";
import {GoldTrader} from "../src/GoldTrader.sol";

interface IRealPool {
    function factory() external view returns (address);
    function fee() external view returns (uint24);
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint32, bool);
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
    function flash(address, uint256, uint256, bytes calldata) external;
}

interface IFactory {
    function getPool(address, address, uint24) external view returns (address);
}

interface IFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

contract Attacker {
    IRealPool private constant POOL = IRealPool(BscAddresses.XAUT_USDT_POOL);
    GoldTrader private immutable trader;
    bytes private inner;
    bytes public innerError;
    bool public innerSuccess;

    constructor(GoldTrader trader_) {
        trader = trader_;
    }

    function swap(bool sellGold, int256 amount, uint160 limit, bytes memory inner_) public {
        inner = inner_;
        POOL.swap(address(this), sellGold, amount, limit, "");
    }

    function flash(bytes memory inner_) external {
        inner = inner_;
        POOL.flash(address(this), 1e6, 1e18, "");
    }

    function pancakeV3SwapCallback(int256 goldDelta, int256 usdtDelta, bytes calldata) external {
        _runInner();
        if (goldDelta > 0) IERC20(BscAddresses.XAUT).transfer(address(POOL), uint256(goldDelta));
        if (usdtDelta > 0) IERC20(BscAddresses.USDT).transfer(address(POOL), uint256(usdtDelta));
    }

    function pancakeV3FlashCallback(uint256 goldFee, uint256 usdtFee, bytes calldata) external {
        _runInner();
        IERC20(BscAddresses.XAUT).transfer(address(POOL), 1e6 + goldFee);
        IERC20(BscAddresses.USDT).transfer(address(POOL), 1e18 + usdtFee);
    }

    function _runInner() private {
        if (inner.length != 0) (innerSuccess, innerError) = address(trader).call(inner);
    }
}

contract GoldTraderForkAttackTest is Test {
    IERC20 internal constant XAUT = IERC20(BscAddresses.XAUT);
    IERC20 internal constant USDT = IERC20(BscAddresses.USDT);
    IRealPool internal constant POOL = IRealPool(BscAddresses.XAUT_USDT_POOL);
    uint160 internal constant LOWEST = 4295128740;
    uint160 internal constant HIGHEST = 1461446703485210103287273052203988822378723970341;

    address internal ceo = makeAddr("ceo");
    Attacker internal attacker;
    GoldTrader internal trader;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        trader = new DeployGoldTrader().deploy(ceo, makeAddr("temporary"), makeAddr("guardian"), 1_000e18, 10_000e18);
        attacker = new Attacker(trader);
        deal(address(USDT), ceo, 100_000e18);
        deal(address(XAUT), ceo, 20e6);
        deal(address(USDT), address(attacker), 1_000_000_000e18);
        deal(address(XAUT), address(attacker), 100_000e6);

        vm.startPrank(ceo);
        trader.setOperator(address(attacker));
        USDT.approve(address(trader), type(uint256).max);
        XAUT.approve(address(trader), type(uint256).max);
        vm.stopPrank();
    }

    function testFork_ThePoolIsTheOfficialPancakeSwapPool() public view {
        address factory = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
        assertEq(POOL.factory(), factory);
        assertEq(IFactory(factory).getPool(address(XAUT), address(USDT), POOL.fee()), address(POOL));
    }

    function testFork_StolenOperatorCannotTradeFromInsideItsOwnSwapOrFlashLoan() public {
        bytes memory order = abi.encodeCall(GoldTrader.buy, ("1", 1e5, type(uint256).max, block.timestamp));
        attacker.swap(false, 10e18, HIGHEST, order);
        assertFalse(attacker.innerSuccess());
        attacker.flash(order);
        assertFalse(attacker.innerSuccess());

        bytes memory steal = abi.encodeCall(GoldTrader.pancakeV3SwapCallback, (int256(1e6), int256(1_000e18), ""));
        attacker.swap(false, 10e18, HIGHEST, steal);
        assertFalse(attacker.innerSuccess());
        assertEq(bytes4(attacker.innerError()), GoldTrader.OnlyPool.selector);
        attacker.flash(steal);
        assertFalse(attacker.innerSuccess());
        _assertWalletUntouched();
    }

    function testFork_MovingThePriceFarStopsTrading() public {
        uint160 start = _price();
        attacker.swap(false, 1_000_000_000e18, start * 102 / 100, "");
        vm.prank(address(attacker));
        vm.expectPartialRevert(GoldTrader.PriceOutOfRange.selector);
        trader.buy("1", 1e5, type(uint256).max, block.timestamp);

        attacker.swap(true, 100_000e6, start * 98 / 100, "");
        vm.prank(address(attacker));
        vm.expectPartialRevert(GoldTrader.PriceOutOfRange.selector);
        trader.sell("1", 1e5, 0, block.timestamp);
        _assertWalletUntouched();
    }

    function testFork_AnEmptyPoolCannotGiveAPartialFill() public {
        vm.prank(ceo);
        trader.setLimits(GoldTrader.Limits(type(uint128).max, type(uint128).max));
        deal(address(USDT), ceo, 1e36);
        deal(address(XAUT), ceo, 1e14);

        vm.startPrank(address(attacker));
        vm.expectRevert();
        trader.buy("1", 1e11, type(uint256).max, block.timestamp);
        vm.expectRevert();
        trader.sell("1", 1e13, 0, block.timestamp);
        vm.stopPrank();
        assertEq(USDT.balanceOf(ceo), 1e36);
        assertEq(XAUT.balanceOf(ceo), 1e14);
    }

    function testFork_EverySizeMovesExactlyWhatIsRecorded() public {
        vm.startPrank(address(attacker));
        for (uint256 i; i < 40; i++) {
            uint256 amount = i < 5 ? i + 100 : uint256(keccak256(abi.encode(i))) % 60_000 + 100;
            uint256 gold = XAUT.balanceOf(ceo);
            uint256 usdt = USDT.balanceOf(ceo);
            uint256 paid = trader.buy(bytes32(i * 2 + 1), amount, type(uint256).max, block.timestamp);
            assertEq(XAUT.balanceOf(ceo), gold + amount);
            assertEq(USDT.balanceOf(ceo), usdt - paid);

            uint256 got = trader.sell(bytes32(i * 2 + 2), amount, 0, block.timestamp);
            assertEq(XAUT.balanceOf(ceo), gold);
            assertEq(USDT.balanceOf(ceo), usdt - paid + got);
            assertLe(got, paid);
        }
        assertEq(XAUT.balanceOf(address(trader)) + USDT.balanceOf(address(trader)), 0);
    }

    function testFork_WorstDayWithAStolenOperatorKey() public {
        (, int256 feedPrice,,,) = IFeed(BscAddresses.XAU_USD_FEED).latestRoundData();
        uint256 fair = uint256(feedPrice) * 1e10;
        uint256 startValue = _walletValue(fair);

        uint256 sold = _tradeAll(false, 0, _sqrt(fair * 9857 / 10_000));
        uint256 sellLoss = startValue - _walletValue(fair);

        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        _refreshFeed(feedPrice);
        uint256 bought = _tradeAll(true, 100, _sqrt(fair * 10_043 / 10_000));
        uint256 totalLoss = startValue - _walletValue(fair);

        console2.log("orders sold / bought", sold, bought);
        console2.log("loss in dollars, all sells / both days", sellLoss / 1e18, totalLoss / 1e18);
        assertGt(sold, 0);
        assertGt(bought, 0);
        assertLe(sellLoss, 10_000e18 * uint256(153) / 10_000);
        assertLe(totalLoss, 10_000e18 * uint256(204) / 10_000);
    }

    function testFork_DustSellThatWouldPayNothingIsRefused() public {
        vm.prank(address(attacker));
        vm.expectPartialRevert(GoldTrader.PriceOutOfRange.selector);
        trader.sell("1", 1, 0, block.timestamp);
        _assertWalletUntouched();
    }

    function testFork_RealFeedStopsTradingAfterOneHour() public {
        (,,, uint256 updatedAt,) = IFeed(BscAddresses.XAU_USD_FEED).latestRoundData();
        vm.startPrank(address(attacker));
        vm.warp(updatedAt + 1 hours);
        trader.buy("1", 1e5, type(uint256).max, block.timestamp);
        vm.warp(updatedAt + 1 hours + 1);
        vm.expectRevert(GoldTrader.StalePriceFeed.selector);
        trader.buy("2", 1e5, type(uint256).max, block.timestamp);
    }

    function _tradeAll(bool isBuy, uint256 firstId, uint160 target) private returns (uint256 done) {
        uint256 amount = 2e5;
        vm.startPrank(address(attacker));
        while (amount > 100) {
            if (_price() != target) {
                attacker.swap(_price() > target, _price() > target ? int256(1e11) : int256(1e27), target, "");
            }
            bytes memory order = isBuy
                ? abi.encodeCall(GoldTrader.buy, (bytes32(firstId + done + 1), amount, type(uint256).max, block.timestamp))
                : abi.encodeCall(GoldTrader.sell, (bytes32(firstId + done + 1), amount, 0, block.timestamp));
            (bool success,) = address(trader).call(order);
            if (success) done++;
            else amount /= 2;
        }
        vm.stopPrank();
    }

    function _refreshFeed(int256 price) private {
        vm.mockCall(
            BscAddresses.XAU_USD_FEED,
            abi.encodeCall(IFeed.latestRoundData, ()),
            abi.encode(uint80(1), price, block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _walletValue(uint256 fair) private view returns (uint256) {
        return USDT.balanceOf(ceo) + XAUT.balanceOf(ceo) * fair / 1e6;
    }

    function _price() private view returns (uint160 price) {
        (price,,,,,,) = POOL.slot0();
    }

    function _sqrt(uint256 usdtPerOunce) private pure returns (uint160) {
        return uint160(Math.sqrt(usdtPerOunce / 1e6 * 2 ** 64) * 2 ** 64);
    }

    function _assertWalletUntouched() private view {
        assertEq(USDT.balanceOf(ceo), 100_000e18);
        assertEq(XAUT.balanceOf(ceo), 20e6);
    }
}

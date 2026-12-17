// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPancakeV3Pool} from "./interfaces/IPancakeV3Pool.sol";
import {IPriceFeed} from "./interfaces/IPriceFeed.sol";

contract GoldTrader {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;

    enum Side {
        None,
        Buy,
        Sell
    }

    struct Fill {
        Side side;
        uint64 gold;
        uint128 usdt;
        uint40 filledAt;
    }

    struct Limits {
        uint128 maxOrderUsdt;
        uint128 maxDailyUsdt;
    }

    struct PriceGuard {
        uint16 maxBuyPremiumBps;
        uint16 maxSellDiscountBps;
        uint32 maxFeedAge;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_GUARD_BPS = 500;
    uint256 public constant MAX_FEED_AGE = 1 days;

    uint256 private constant USDT_PER_GOLD_UNIT_SCALE = 1e4;
    uint160 private constant MIN_SQRT_PRICE_LIMIT = 4295128740;
    uint160 private constant MAX_SQRT_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341;

    address public immutable ceoWallet;
    IERC20 public immutable gold;
    IERC20 public immutable usdt;
    IPancakeV3Pool public immutable pool;
    IPriceFeed public immutable priceFeed;

    address public operator;
    address public guardian;
    bool public paused;
    Limits public limits;
    PriceGuard public priceGuard;

    mapping(bytes32 orderId => Fill) private _fills;
    mapping(uint256 day => uint256 usdtTraded) public dailyVolume;

    bool private transient _swapping;

    event OrderFilled(bytes32 indexed orderId, Side indexed side, uint256 gold, uint256 usdt);
    event OperatorChanged(address indexed operator);
    event GuardianChanged(address indexed guardian);
    event LimitsChanged(uint256 maxOrderUsdt, uint256 maxDailyUsdt);
    event PriceGuardChanged(uint256 maxBuyPremiumBps, uint256 maxSellDiscountBps, uint256 maxFeedAge);
    event Paused(address indexed by);
    event Unpaused();
    event Rescued(address indexed token, uint256 amount);

    error ZeroAddress();
    error InvalidConfig();
    error OnlyCeo();
    error OnlyOperator();
    error OnlyGuardian();
    error OnlyPool();
    error TradingPaused();
    error OrderExpired();
    error OrderAlreadyFilled();
    error InvalidOrder();
    error OrderLimitExceeded(uint256 usdtAmount, uint256 maxAmount);
    error DailyLimitExceeded(uint256 usdtAmount, uint256 remaining);
    error StalePriceFeed();
    error PriceOutOfRange(uint256 usdtAmount, uint256 allowed);
    error SlippageExceeded(uint256 usdtAmount, uint256 allowed);
    error IncompleteFill();

    modifier onlyCeo() {
        if (msg.sender != ceoWallet) revert OnlyCeo();
        _;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert OnlyOperator();
        _;
    }

    constructor(
        address ceoWallet_,
        address operator_,
        address guardian_,
        IPancakeV3Pool pool_,
        IERC20 gold_,
        IERC20 usdt_,
        IPriceFeed priceFeed_,
        Limits memory limits_,
        PriceGuard memory priceGuard_
    ) {
        if (ceoWallet_ == address(0) || ceoWallet_ == operator_) revert InvalidConfig();
        if (pool_.token0() != address(gold_) || pool_.token1() != address(usdt_)) revert InvalidConfig();
        if (priceFeed_.decimals() != 8) revert InvalidConfig();

        ceoWallet = ceoWallet_;
        pool = pool_;
        gold = gold_;
        usdt = usdt_;
        priceFeed = priceFeed_;

        _setOperator(operator_);
        _setGuardian(guardian_);
        _setLimits(limits_);
        _setPriceGuard(priceGuard_);
    }

    function buy(bytes32 orderId, uint256 goldOut, uint256 maxUsdtIn, uint256 deadline)
        external
        onlyOperator
        returns (uint256 usdtIn)
    {
        _checkOrder(orderId, goldOut, deadline);

        uint256 fairValue = _fairValue(goldOut);
        uint256 goldBefore = gold.balanceOf(ceoWallet);

        _swapping = true;
        (int256 goldDelta, int256 usdtDelta) =
            pool.swap(ceoWallet, false, -goldOut.toInt256(), MAX_SQRT_PRICE_LIMIT, "");
        _swapping = false;

        if (-goldDelta != goldOut.toInt256() || gold.balanceOf(ceoWallet) < goldBefore + goldOut) {
            revert IncompleteFill();
        }

        usdtIn = usdtDelta.toUint256();
        if (usdtIn > maxUsdtIn) revert SlippageExceeded(usdtIn, maxUsdtIn);

        uint256 highest = fairValue * (BPS + priceGuard.maxBuyPremiumBps) / BPS;
        if (usdtIn > highest) revert PriceOutOfRange(usdtIn, highest);

        _record(orderId, Side.Buy, goldOut, usdtIn);
    }

    function sell(bytes32 orderId, uint256 goldIn, uint256 minUsdtOut, uint256 deadline)
        external
        onlyOperator
        returns (uint256 usdtOut)
    {
        _checkOrder(orderId, goldIn, deadline);

        uint256 fairValue = _fairValue(goldIn);
        uint256 usdtBefore = usdt.balanceOf(ceoWallet);

        _swapping = true;
        (int256 goldDelta, int256 usdtDelta) = pool.swap(ceoWallet, true, goldIn.toInt256(), MIN_SQRT_PRICE_LIMIT, "");
        _swapping = false;

        usdtOut = (-usdtDelta).toUint256();
        if (goldDelta != goldIn.toInt256() || usdt.balanceOf(ceoWallet) < usdtBefore + usdtOut) {
            revert IncompleteFill();
        }
        if (usdtOut < minUsdtOut) revert SlippageExceeded(usdtOut, minUsdtOut);

        uint256 lowest = fairValue * (BPS - priceGuard.maxSellDiscountBps) / BPS;
        if (usdtOut < lowest) revert PriceOutOfRange(usdtOut, lowest);

        _record(orderId, Side.Sell, goldIn, usdtOut);
    }

    function pancakeV3SwapCallback(int256 goldDelta, int256 usdtDelta, bytes calldata) external {
        if (msg.sender != address(pool) || !_swapping) revert OnlyPool();
        if (goldDelta > 0) gold.safeTransferFrom(ceoWallet, address(pool), uint256(goldDelta));
        if (usdtDelta > 0) usdt.safeTransferFrom(ceoWallet, address(pool), uint256(usdtDelta));
    }

    function fillOf(bytes32 orderId) external view returns (Fill memory) {
        return _fills[orderId];
    }

    function remainingToday() public view returns (uint256) {
        uint256 used = dailyVolume[block.timestamp / 1 days];
        uint256 cap = limits.maxDailyUsdt;
        return used >= cap ? 0 : cap - used;
    }

    function pause() external {
        if (msg.sender != guardian && msg.sender != ceoWallet) revert OnlyGuardian();
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external onlyCeo {
        paused = false;
        emit Unpaused();
    }

    function setOperator(address operator_) external onlyCeo {
        _setOperator(operator_);
    }

    function setGuardian(address guardian_) external onlyCeo {
        _setGuardian(guardian_);
    }

    function setLimits(Limits calldata limits_) external onlyCeo {
        _setLimits(limits_);
    }

    function setPriceGuard(PriceGuard calldata priceGuard_) external onlyCeo {
        _setPriceGuard(priceGuard_);
    }

    function rescue(IERC20 token) external onlyCeo {
        uint256 amount = token.balanceOf(address(this));
        token.safeTransfer(ceoWallet, amount);
        emit Rescued(address(token), amount);
    }

    function _checkOrder(bytes32 orderId, uint256 goldAmount, uint256 deadline) private view {
        if (paused) revert TradingPaused();
        if (orderId == bytes32(0) || goldAmount == 0) revert InvalidOrder();
        if (block.timestamp > deadline) revert OrderExpired();
        if (_fills[orderId].side != Side.None) revert OrderAlreadyFilled();
    }

    function _fairValue(uint256 goldAmount) private view returns (uint256) {
        (, int256 price,, uint256 updatedAt,) = priceFeed.latestRoundData();
        if (price <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > priceGuard.maxFeedAge) {
            revert StalePriceFeed();
        }
        return goldAmount * uint256(price) * USDT_PER_GOLD_UNIT_SCALE;
    }

    function _record(bytes32 orderId, Side side, uint256 goldAmount, uint256 usdtAmount) private {
        uint256 maxOrder = limits.maxOrderUsdt;
        if (usdtAmount > maxOrder) revert OrderLimitExceeded(usdtAmount, maxOrder);

        uint256 remaining = remainingToday();
        if (usdtAmount > remaining) revert DailyLimitExceeded(usdtAmount, remaining);
        dailyVolume[block.timestamp / 1 days] += usdtAmount;

        _fills[orderId] = Fill({
            side: side,
            gold: goldAmount.toUint64(),
            usdt: usdtAmount.toUint128(),
            filledAt: uint40(block.timestamp)
        });
        emit OrderFilled(orderId, side, goldAmount, usdtAmount);
    }

    function _setOperator(address operator_) private {
        if (operator_ == address(0)) revert ZeroAddress();
        operator = operator_;
        emit OperatorChanged(operator_);
    }

    function _setGuardian(address guardian_) private {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianChanged(guardian_);
    }

    function _setLimits(Limits memory limits_) private {
        if (limits_.maxOrderUsdt == 0 || limits_.maxOrderUsdt > limits_.maxDailyUsdt) revert InvalidConfig();
        limits = limits_;
        emit LimitsChanged(limits_.maxOrderUsdt, limits_.maxDailyUsdt);
    }

    function _setPriceGuard(PriceGuard memory guard) private {
        if (
            guard.maxBuyPremiumBps > MAX_GUARD_BPS || guard.maxSellDiscountBps > MAX_GUARD_BPS || guard.maxFeedAge == 0
                || guard.maxFeedAge > MAX_FEED_AGE
        ) revert InvalidConfig();
        priceGuard = guard;
        emit PriceGuardChanged(guard.maxBuyPremiumBps, guard.maxSellDiscountBps, guard.maxFeedAge);
    }
}

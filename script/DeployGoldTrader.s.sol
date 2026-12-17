// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GoldTrader} from "../src/GoldTrader.sol";
import {IPancakeV3Pool} from "../src/interfaces/IPancakeV3Pool.sol";
import {IPriceFeed} from "../src/interfaces/IPriceFeed.sol";
import {BscAddresses} from "./BscAddresses.sol";

contract DeployGoldTrader is Script {
    function run() external returns (GoldTrader trader) {
        require(block.chainid == BscAddresses.CHAIN_ID, "BNB Chain only");

        address ceoWallet = vm.envAddress("CEO_WALLET");
        address operator = vm.envAddress("OPERATOR");
        address guardian = vm.envAddress("GUARDIAN");
        require(operator != guardian && guardian != ceoWallet, "Use a different wallet for each role");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        require(deployer != ceoWallet && deployer != operator, "Deployer must not be the CEO or operator wallet");
        trader = deploy(
            ceoWallet, operator, guardian, vm.envUint("MAX_ORDER_USDT") * 1e18, vm.envUint("MAX_DAILY_USDT") * 1e18
        );
        vm.stopBroadcast();

        console2.log("GoldTrader ", address(trader));
        console2.log("CEO wallet ", ceoWallet);
        console2.log("Operator   ", operator);
        console2.log("Guardian   ", guardian);
    }

    function deploy(address ceoWallet, address operator, address guardian, uint256 maxOrder, uint256 maxDaily)
        public
        returns (GoldTrader)
    {
        require(maxOrder <= type(uint128).max && maxDaily <= type(uint128).max, "Limit too large");
        return new GoldTrader(
            ceoWallet,
            operator,
            guardian,
            IPancakeV3Pool(BscAddresses.XAUT_USDT_POOL),
            IERC20(BscAddresses.XAUT),
            IERC20(BscAddresses.USDT),
            IPriceFeed(BscAddresses.XAU_USD_FEED),
            GoldTrader.Limits({maxOrderUsdt: uint128(maxOrder), maxDailyUsdt: uint128(maxDaily)}),
            GoldTrader.PriceGuard({maxBuyPremiumBps: 50, maxSellDiscountBps: 150, maxFeedAge: 1 hours})
        );
    }
}

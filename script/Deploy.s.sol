// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console} from "forge-std/Script.sol";
import {StablecoinEscrow} from "../src/StablecoinEscrow.sol";

/// forge script script/Deploy.s.sol --rpc-url $RPC_URL --account deployer --broadcast
/// Environment: OWNER (use a multisig), FEE_RECIPIENT, FEE_BPS, TOKEN (e.g. the chain's USDC).
contract Deploy is Script {
    function run() external returns (StablecoinEscrow escrow) {
        address owner = vm.envAddress("OWNER");
        address token = vm.envAddress("TOKEN");
        uint256 fee = vm.envUint("FEE_BPS");
        require(fee <= 500, "FEE_BPS above the 5% cap");

        vm.startBroadcast();
        // The deployer adds the first token, then hands ownership over (the new owner must accept it).
        escrow = new StablecoinEscrow(msg.sender, vm.envAddress("FEE_RECIPIENT"), uint16(fee));
        escrow.setToken(token, true);
        if (owner != msg.sender) escrow.transferOwnership(owner);
        vm.stopBroadcast();
        console.log("StablecoinEscrow:", address(escrow));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {GolazoPositions} from "../src/GolazoPositions.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {TimelockController} from "openzeppelin-contracts/contracts/governance/TimelockController.sol";

/// @notice Deterministic (CREATE2) deployment of the Golazo protocol:
///         GolazoPool + GolazoPositions, optionally governed by a
///         TimelockController in front of the owner multisig.
///
/// Canonical USDC addresses:
///   Arbitrum One:     0xaf88d065e77c8cC2239327C5EDb3A432268e5831
///   Arbitrum Sepolia: 0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d
///
/// Usage:
///   export USDC=0xaf88d065e77c8cC2239327C5EDb3A432268e5831
///   export OWNER=<multisig>            # Gnosis Safe recommended
///   export ORACLE=<adapter or multisig>
///   export TREASURY=<fee recipient>
///   export SALT=golazo-v1              # CREATE2 salt -> deterministic addresses
///   export TIMELOCK_DELAY=86400        # optional: 24h timelock owns the pool
///   forge script script/Deploy.s.sol --rpc-url $ARB_RPC \
///     --account deployer --broadcast --verify
contract Deploy is Script {
    function run() external returns (GolazoPool pool, GolazoPositions positions, address poolOwner) {
        IERC20 usdc = IERC20(vm.envAddress("USDC"));
        address ownerMultisig = vm.envAddress("OWNER");
        address oracle = vm.envAddress("ORACLE");
        address treasury = vm.envAddress("TREASURY");

        uint16 feeBps = uint16(vm.envOr("FEE_BPS", uint256(200))); // 2% on losing stakes
        uint32 challengePeriod = uint32(vm.envOr("CHALLENGE_PERIOD", uint256(6 hours)));
        uint256 disputeBond = vm.envOr("DISPUTE_BOND", uint256(500e6)); // 500 USDC
        uint256 minBet = vm.envOr("MIN_BET", uint256(1e6)); // 1 USDC
        bytes32 salt = keccak256(bytes(vm.envOr("SALT", string("golazo-v1"))));
        uint256 timelockDelay = vm.envOr("TIMELOCK_DELAY", uint256(0));

        vm.startBroadcast();

        // Governance hardening: with TIMELOCK_DELAY set, every owner action
        // (rulings, params, voids, pausing) must wait out the delay in
        // public — bettors can see admin actions coming.
        poolOwner = ownerMultisig;
        if (timelockDelay > 0) {
            address[] memory proposers = new address[](1);
            proposers[0] = ownerMultisig;
            TimelockController timelock =
                new TimelockController{salt: salt}(timelockDelay, proposers, proposers, address(0));
            poolOwner = address(timelock);
        }

        pool =
            new GolazoPool{salt: salt}(usdc, poolOwner, oracle, treasury, feeBps, challengePeriod, disputeBond, minBet);
        positions = new GolazoPositions{salt: salt}(pool);

        vm.stopBroadcast();

        console.log("GolazoPool:      ", address(pool));
        console.log("GolazoPositions: ", address(positions));
        console.log("Pool owner:      ", poolOwner);
        if (timelockDelay > 0) console.log("  (TimelockController, delay seconds:", timelockDelay, ")");
        console.log("Collateral:      ", address(usdc));
        console.log("Oracle:          ", oracle);
        console.log("Treasury:        ", treasury);
    }
}

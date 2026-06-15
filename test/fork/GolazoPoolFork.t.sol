// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../../src/GolazoPool.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @notice Integration test on a fork of Arbitrum One against the REAL
///         canonical USDC (Circle's FiatTokenProxy) — no test tokens.
///         Run with:  forge test --match-contract GolazoPoolFork
///         Override the RPC with:  export ARBITRUM_RPC_URL=<your endpoint>
contract GolazoPoolForkTest is Test {
    /// Canonical native USDC on Arbitrum One.
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;

    GolazoPool pool;
    IERC20 usdc = IERC20(USDC);

    address owner = makeAddr("owner");
    address oracle = makeAddr("oracle");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint8 constant A = 0;
    uint8 constant X = 1;
    uint8 constant B = 2;

    function setUp() public {
        string memory rpc = vm.envOr("ARBITRUM_RPC_URL", string("https://arb1.arbitrum.io/rpc"));
        vm.createSelectFork(rpc);

        pool = new GolazoPool(usdc, owner, oracle, treasury, 200, 2 hours, 500e6, 1e6);

        // Fund test accounts with real USDC by rewriting the token's
        // balance storage on the fork (you cannot mint Circle's USDC).
        deal(USDC, alice, 100_000e6);
        deal(USDC, bob, 100_000e6);
        vm.prank(alice);
        usdc.approve(address(pool), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(pool), type(uint256).max);
    }

    function test_FullLifecycleOnRealUSDC() public {
        uint256[] memory seeds = new uint256[](3);
        seeds[0] = 100e6;
        seeds[1] = 100e6;
        seeds[2] = 100e6;

        uint64 closeTime = uint64(block.timestamp + 1 days);
        vm.prank(owner);
        uint256 id = pool.createMarket(
            "WC2026: ARG vs BRA - 1X2 (90'+stoppage)", keccak256("rules"), 3, closeTime, closeTime + 2 hours, seeds
        );

        vm.prank(alice);
        pool.bet(id, A, 8_000e6, 0, type(uint256).max);
        vm.prank(bob);
        pool.bet(id, B, 2_000e6, 0, type(uint256).max);
        assertEq(usdc.balanceOf(address(pool)), 10_000e6);

        vm.warp(closeTime + 2 hours);
        vm.prank(oracle);
        pool.proposeResult(id, B);
        vm.warp(block.timestamp + 2 hours);
        pool.finalize(id);

        uint256 expected = pool.previewPayout(id, bob);
        uint256 before = usdc.balanceOf(bob);
        vm.prank(bob);
        pool.claim(id);

        // Stake back + (8000 losing * 0.98) profit, bob holds all winning shares.
        assertEq(usdc.balanceOf(bob) - before, expected);
        assertEq(expected, 2_000e6 + 7_840e6);

        pool.withdrawFees();
        assertEq(usdc.balanceOf(treasury), 160e6);
        // Contract fully settled: nothing left but zero.
        assertEq(usdc.balanceOf(address(pool)), 0);
    }
}

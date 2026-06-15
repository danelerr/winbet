// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {GolazoUMAAdapter, IOptimisticOracleV3} from "../src/oracle/GolazoUMAAdapter.sol";
import {TestUSDC} from "./tokens/TestUSDC.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @dev Mimics UMA OOv3's external behaviour: takes the bond, hands out
///      assertion ids, and lets the test trigger the resolved/disputed
///      callbacks the way the real oracle would after liveness or a DVM vote.
contract MockOOV3 is IOptimisticOracleV3 {
    IERC20 public immutable token;
    uint256 public minBond = 100e6;
    uint256 internal nonce;

    bytes public lastClaim;
    address public lastAsserter;
    uint64 public lastLiveness;

    constructor(IERC20 token_) {
        token = token_;
    }

    function defaultIdentifier() external pure returns (bytes32) {
        return "ASSERT_TRUTH";
    }

    function getMinimumBond(address) external view returns (uint256) {
        return minBond;
    }

    function assertTruth(
        bytes memory claim,
        address asserter,
        address,
        address,
        uint64 liveness,
        IERC20 currency,
        uint256 bond,
        bytes32,
        bytes32
    ) external returns (bytes32 assertionId) {
        currency.transferFrom(msg.sender, address(this), bond);
        lastClaim = claim;
        lastAsserter = asserter;
        lastLiveness = liveness;
        assertionId = keccak256(abi.encode(claim, ++nonce));
    }

    function settle(GolazoUMAAdapter adapter, bytes32 assertionId, bool truthful, address asserter) external {
        if (truthful) token.transfer(asserter, minBond); // UMA returns the bond
        adapter.assertionResolvedCallback(assertionId, truthful);
    }

    function dispute(GolazoUMAAdapter adapter, bytes32 assertionId) external {
        adapter.assertionDisputedCallback(assertionId);
    }
}

contract GolazoUMAAdapterTest is Test {
    GolazoPool pool;
    GolazoUMAAdapter adapter;
    MockOOV3 oo;
    TestUSDC usdc;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address asserter = makeAddr("asserter");

    uint32 constant CHALLENGE = 2 hours;
    uint64 constant LIVENESS = 2 hours;

    uint64 closeTime;
    uint64 resolveTime;
    uint256 marketId;

    function setUp() public {
        usdc = new TestUSDC();
        pool =
            new GolazoPool(IERC20(address(usdc)), owner, makeAddr("tempOracle"), treasury, 200, CHALLENGE, 500e6, 1e6);
        oo = new MockOOV3(IERC20(address(usdc)));
        adapter = new GolazoUMAAdapter(IOptimisticOracleV3(address(oo)), pool, owner, LIVENESS);

        vm.prank(owner);
        pool.setOracle(address(adapter));

        closeTime = uint64(block.timestamp + 1 days);
        resolveTime = closeTime + 2 hours;
        uint256[] memory seeds = new uint256[](3);
        seeds[0] = 100e6;
        seeds[1] = 100e6;
        seeds[2] = 100e6;
        vm.prank(owner);
        marketId = pool.createMarket("WC2026 final", keccak256("rules"), 3, closeTime, resolveTime, seeds);

        address[3] memory users = [alice, bob, asserter];
        for (uint256 i = 0; i < users.length; i++) {
            usdc.mint(users[i], 100_000e6);
            vm.prank(users[i]);
            usdc.approve(address(pool), type(uint256).max);
        }
        vm.prank(asserter);
        usdc.approve(address(adapter), type(uint256).max);

        vm.prank(alice);
        pool.bet(marketId, 0, 8_000e6, 0, type(uint256).max);
        vm.prank(bob);
        pool.bet(marketId, 2, 2_000e6, 0, type(uint256).max);
    }

    function _assert(uint8 outcome) internal returns (bytes32 id) {
        vm.prank(asserter);
        id = adapter.assertResult(marketId, outcome);
    }

    function test_HappyPath_AssertSettleProposeFinalizeClaim() public {
        vm.warp(resolveTime);
        uint256 before = usdc.balanceOf(asserter);
        bytes32 id = _assert(2);
        assertEq(before - usdc.balanceOf(asserter), 100e6); // bond posted

        // Claim text binds market id + rulesHash + outcome for UMA voters.
        assertEq(
            string(oo.lastClaim()),
            string(
                abi.encodePacked(
                    "Golazo market 1 (rules keccak256: 0x",
                    "fa70112326d064ae33b85740e425776f50469599a1d0df740179b5695eccee7b",
                    ") resolved to outcome index 2."
                )
            )
        );

        oo.settle(adapter, id, true, asserter);
        assertEq(usdc.balanceOf(asserter), before); // bond back

        GolazoPool.Market memory m = pool.getMarket(marketId);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.ResultProposed));
        assertEq(m.proposedOutcome, 2);

        // Golazo's own challenge period still runs on top of UMA's liveness.
        vm.warp(block.timestamp + CHALLENGE);
        pool.finalize(marketId);
        vm.prank(bob);
        pool.claim(marketId);
        assertEq(usdc.balanceOf(bob), 100_000e6 - 2_000e6 + 9_840e6);
    }

    function test_FalseAssertion_AllowsReassertion() public {
        vm.warp(resolveTime);
        bytes32 id = _assert(0); // wrong result
        oo.dispute(adapter, id);
        oo.settle(adapter, id, false, asserter); // DVM rules it false; bond lost

        GolazoPool.Market memory m = pool.getMarket(marketId);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.Open)); // untouched

        bytes32 id2 = _assert(2); // slot is free again
        oo.settle(adapter, id2, true, asserter);
        assertEq(pool.getMarket(marketId).proposedOutcome, 2);
    }

    function test_OnlyOneActiveAssertionPerMarket() public {
        vm.warp(resolveTime);
        _assert(2);
        vm.prank(asserter);
        vm.expectRevert(GolazoUMAAdapter.AssertionPending.selector);
        adapter.assertResult(marketId, 0);
    }

    function test_CannotAssertBeforeMatchEnds() public {
        vm.warp(resolveTime - 1);
        vm.prank(asserter);
        vm.expectRevert(GolazoUMAAdapter.MarketNotReady.selector);
        adapter.assertResult(marketId, 2);
    }

    function test_CannotAssertInvalidOutcome() public {
        vm.warp(resolveTime);
        vm.prank(asserter);
        vm.expectRevert(GolazoUMAAdapter.InvalidOutcome.selector);
        adapter.assertResult(marketId, 3);
    }

    function test_CallbacksOnlyFromOO() public {
        vm.warp(resolveTime);
        bytes32 id = _assert(2);
        vm.prank(alice);
        vm.expectRevert(GolazoUMAAdapter.NotOO.selector);
        adapter.assertionResolvedCallback(id, true);
        vm.prank(alice);
        vm.expectRevert(GolazoUMAAdapter.NotOO.selector);
        adapter.assertionDisputedCallback(id);
    }

    function test_UnknownAssertionRejected() public {
        vm.prank(address(oo));
        vm.expectRevert(GolazoUMAAdapter.UnknownAssertion.selector);
        adapter.assertionResolvedCallback(keccak256("nope"), true);
    }

    /// If the owner voids the market while UMA liveness is running, the
    /// truthful callback must NOT revert (it would block UMA settlement and
    /// the asserter's bond). The proposal is simply skipped.
    function test_VoidedMarketDoesNotBlockUMASettlement() public {
        vm.warp(resolveTime);
        bytes32 id = _assert(2);
        vm.prank(owner);
        pool.voidMarket(marketId, "match abandoned");

        uint256 before = usdc.balanceOf(asserter);
        oo.settle(adapter, id, true, asserter); // must not revert
        assertEq(usdc.balanceOf(asserter), before + 100e6); // bond recovered

        assertEq(uint8(pool.getMarket(marketId).state), uint8(GolazoPool.MarketState.Voided));
    }

    function test_GolazoDisputeStillWorksOnTopOfUMA() public {
        vm.warp(resolveTime);
        bytes32 id = _assert(0); // UMA liveness missed a wrong result
        oo.settle(adapter, id, true, asserter);

        vm.prank(bob); // Golazo's second optimistic layer catches it
        pool.disputeResult(marketId);
        vm.prank(owner);
        pool.ruleDispute(marketId, false, 2);
        assertEq(pool.getMarket(marketId).finalOutcome, 2);
    }

    function test_LivenessBounds() public {
        vm.startPrank(owner);
        vm.expectRevert(GolazoUMAAdapter.InvalidParams.selector);
        adapter.setLiveness(9 minutes);
        vm.expectRevert(GolazoUMAAdapter.InvalidParams.selector);
        adapter.setLiveness(8 days);
        adapter.setLiveness(1 hours);
        vm.stopPrank();
        assertEq(adapter.liveness(), 1 hours);
    }
}

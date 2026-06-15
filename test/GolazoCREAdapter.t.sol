// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {GolazoCREAdapter, IReceiver} from "../src/oracle/GolazoCREAdapter.sol";
import {TestUSDC} from "./tokens/TestUSDC.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "openzeppelin-contracts/contracts/utils/introspection/IERC165.sol";

contract GolazoCREAdapterTest is Test {
    GolazoPool pool;
    GolazoCREAdapter adapter;
    TestUSDC usdc;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address forwarder = makeAddr("creForwarder");
    address workflowAuthor = makeAddr("workflowAuthor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    bytes32 constant WORKFLOW_ID = keccak256("golazo-wc2026-results-v1");
    uint32 constant CHALLENGE = 2 hours;

    uint64 closeTime;
    uint64 resolveTime;
    uint256 marketId;

    function setUp() public {
        usdc = new TestUSDC();
        pool =
            new GolazoPool(IERC20(address(usdc)), owner, makeAddr("tempOracle"), treasury, 200, CHALLENGE, 500e6, 1e6);
        adapter = new GolazoCREAdapter(forwarder, pool, owner, workflowAuthor);

        // The adapter becomes the pool's oracle.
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

        address[2] memory users = [alice, bob];
        for (uint256 i = 0; i < users.length; i++) {
            usdc.mint(users[i], 100_000e6);
            vm.prank(users[i]);
            usdc.approve(address(pool), type(uint256).max);
        }
        vm.prank(alice);
        pool.bet(marketId, 0, 8_000e6, 0, type(uint256).max);
        vm.prank(bob);
        pool.bet(marketId, 2, 2_000e6, 0, type(uint256).max);
    }

    function _metadata(bytes32 workflowId, address author) internal pure returns (bytes memory) {
        // workflowId (32) | workflowName (10) | workflowOwner (20) | reportId (2)
        return abi.encodePacked(workflowId, bytes10("wc2026"), author, uint16(1));
    }

    function _deliver(bytes32 workflowId, address author, uint256 id, uint8 outcome) internal {
        vm.prank(forwarder);
        adapter.onReport(_metadata(workflowId, author), abi.encode(id, outcome));
    }

    function test_CREReportProposesResult_FullLifecycle() public {
        vm.warp(resolveTime);
        _deliver(WORKFLOW_ID, workflowAuthor, marketId, 2);

        GolazoPool.Market memory m = pool.getMarket(marketId);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.ResultProposed));
        assertEq(m.proposedOutcome, 2);

        // Challenge period still applies, then bob (winner) claims.
        vm.warp(block.timestamp + CHALLENGE);
        pool.finalize(marketId);
        uint256 expected = pool.previewPayout(marketId, bob);
        vm.prank(bob);
        pool.claim(marketId);
        assertEq(expected, 2_000e6 + 7_840e6); // stake back + 98% of losing 8000
    }

    function test_DisputeStillWorksAfterCREProposal() public {
        vm.warp(resolveTime);
        _deliver(WORKFLOW_ID, workflowAuthor, marketId, 0); // wrong result from feed

        vm.prank(bob);
        pool.disputeResult(marketId); // defense in depth intact
        vm.prank(owner);
        pool.ruleDispute(marketId, false, 2);
        assertEq(pool.getMarket(marketId).finalOutcome, 2);
    }

    function test_OnlyForwarderCanDeliver() public {
        vm.warp(resolveTime);
        vm.prank(alice);
        vm.expectRevert(GolazoCREAdapter.NotForwarder.selector);
        adapter.onReport(_metadata(WORKFLOW_ID, workflowAuthor), abi.encode(marketId, uint8(2)));
    }

    function test_WrongAuthorRejected() public {
        vm.warp(resolveTime);
        vm.prank(forwarder);
        vm.expectRevert(GolazoCREAdapter.UnauthorizedWorkflow.selector);
        adapter.onReport(_metadata(WORKFLOW_ID, makeAddr("mallory")), abi.encode(marketId, uint8(2)));
    }

    function test_WorkflowIdPinning() public {
        vm.prank(owner);
        adapter.setExpectedWorkflowId(WORKFLOW_ID);

        vm.warp(resolveTime);
        vm.prank(forwarder);
        vm.expectRevert(GolazoCREAdapter.UnauthorizedWorkflow.selector);
        adapter.onReport(_metadata(keccak256("other-workflow"), workflowAuthor), abi.encode(marketId, uint8(2)));

        _deliver(WORKFLOW_ID, workflowAuthor, marketId, 2); // pinned id passes
    }

    function test_MalformedMetadataRejected() public {
        vm.warp(resolveTime);
        vm.prank(forwarder);
        vm.expectRevert(GolazoCREAdapter.BadMetadata.selector);
        adapter.onReport(hex"deadbeef", abi.encode(marketId, uint8(2)));
    }

    function test_ReplayedReportIsHarmless() public {
        vm.warp(resolveTime);
        _deliver(WORKFLOW_ID, workflowAuthor, marketId, 2);

        // Same report again: market is no longer Open, pool reverts.
        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(GolazoPool.InvalidState.selector, GolazoPool.MarketState.ResultProposed));
        adapter.onReport(_metadata(WORKFLOW_ID, workflowAuthor), abi.encode(marketId, uint8(2)));
    }

    function test_CannotProposeBeforeMatchEnds() public {
        vm.warp(resolveTime - 1);
        vm.prank(forwarder);
        vm.expectRevert(GolazoPool.TooEarly.selector);
        adapter.onReport(_metadata(WORKFLOW_ID, workflowAuthor), abi.encode(marketId, uint8(2)));
    }

    function test_SupportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IReceiver).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(adapter.supportsInterface(0xdeadbeef));
    }
}

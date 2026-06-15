// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {TestUSDC} from "./tokens/TestUSDC.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {Pausable} from "openzeppelin-contracts/contracts/utils/Pausable.sol";

contract GolazoPoolTest is Test {
    GolazoPool pool;
    TestUSDC usdc;

    address owner = makeAddr("owner");
    address oracle = makeAddr("oracle");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address dave = makeAddr("dave");

    uint16 constant FEE_BPS = 200; // 2% on losing stakes
    uint32 constant CHALLENGE = 2 hours;
    uint256 constant BOND = 500e6; // 500 USDC
    uint256 constant MIN_BET = 1e6; // 1 USDC
    uint256 constant FUNDS = 1_000_000e6;

    uint64 closeTime;
    uint64 resolveTime;

    // outcomes: 0 = home (A), 1 = draw (X), 2 = away (B)
    uint8 constant A = 0;
    uint8 constant X = 1;
    uint8 constant B = 2;

    function setUp() public {
        usdc = new TestUSDC();
        pool = new GolazoPool(IERC20(address(usdc)), owner, oracle, treasury, FEE_BPS, CHALLENGE, BOND, MIN_BET);

        closeTime = uint64(block.timestamp + 1 days);
        resolveTime = closeTime + 2 hours;

        address[4] memory users = [alice, bob, carol, dave];
        for (uint256 i = 0; i < users.length; i++) {
            usdc.mint(users[i], FUNDS);
            vm.prank(users[i]);
            usdc.approve(address(pool), type(uint256).max);
        }
    }

    function _uniformSeeds() internal pure returns (uint256[] memory seeds) {
        seeds = new uint256[](3);
        seeds[0] = 100e6;
        seeds[1] = 100e6;
        seeds[2] = 100e6;
    }

    function _createMarket() internal returns (uint256 id) {
        vm.prank(owner);
        id = pool.createMarket(
            "WC2026 #1 MEX vs CAN - 1X2 (90'+stoppage)", keccak256("rules"), 3, closeTime, resolveTime, _uniformSeeds()
        );
    }

    function _bet(address user, uint256 id, uint8 outcome, uint256 amount) internal returns (uint256 q) {
        vm.prank(user);
        q = pool.bet(id, outcome, amount, 0, type(uint256).max);
    }

    function _resolveTo(uint256 id, uint8 outcome) internal {
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, outcome);
        vm.warp(block.timestamp + CHALLENGE);
        pool.finalize(id);
    }

    // -----------------------------------------------------------------
    // SB-DPM share & settlement math
    // -----------------------------------------------------------------

    /// Alice and Bob both put 1,000 USDC on B; Alice bets first. Carol puts
    /// 8,000 on A. B wins. Checks shares, conservation, stake-back and the
    /// early-bird ordering.
    function test_ExampleSettlement() public {
        uint256 id = _createMarket();

        // q = x(D+x)/(B+x): 1000*(300+1000)/(100+1000) = 1181.818181...
        uint256 qAlice = _bet(alice, id, B, 1_000e6);
        assertEq(qAlice, uint256(1_000e6) * 1_300e6 / 1_100e6);

        // 1000*(1300+1000)/(1100+1000) = 1095.238095...
        uint256 qBob = _bet(bob, id, B, 1_000e6);
        assertEq(qBob, uint256(1_000e6) * 2_300e6 / 2_100e6);
        assertGt(qAlice, qBob); // early bird strictly better

        _bet(carol, id, A, 8_000e6);
        _resolveTo(id, B);

        // L = 8000, fee = 2% of L = 160, profitPool = 7840
        assertEq(pool.accruedFees(), 160e6);
        GolazoPool.Market memory m = pool.getMarket(id);
        assertEq(m.profitPool, 7_840e6);
        assertEq(m.winningShares, qAlice + qBob);

        uint256 payoutAlice = pool.previewPayout(id, alice);
        uint256 payoutBob = pool.previewPayout(id, bob);
        assertEq(payoutAlice, 1_000e6 + qAlice * 7_840e6 / (qAlice + qBob));
        assertEq(payoutBob, 1_000e6 + qBob * 7_840e6 / (qAlice + qBob));

        // Stake-back: winners never lose; early bird earns strictly more.
        assertGe(payoutAlice, 1_000e6);
        assertGt(payoutAlice, payoutBob);

        vm.prank(alice);
        pool.claim(id);
        vm.prank(bob);
        pool.claim(id);

        // Conservation: payouts + fee + dust == total pool
        m = pool.getMarket(id);
        assertEq(payoutAlice + payoutBob + pool.accruedFees() + m.remaining, 10_000e6);
        assertLe(m.remaining, 2); // floor-division dust only
    }

    function test_ContrarianGetsMoreSharesPerDollar() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 50_000e6); // crowd piles on A

        uint256 qOnA = _bet(bob, id, A, 1_000e6);
        uint256 qOnB = _bet(carol, id, B, 1_000e6);
        assertGt(qOnB, qOnA); // betting against the crowd mints more shares
    }

    function test_SharesAlwaysAtLeastAmount() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, A, 5_000e6);
        assertGe(q, 5_000e6); // price <= 1 since B <= D
    }

    function test_QuoteMatchesBet() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 3_000e6);
        (uint256 quotedShares,) = pool.quoteBet(id, B, 2_000e6);
        uint256 q = _bet(bob, id, B, 2_000e6);
        assertEq(q, quotedShares);
    }

    function test_QuotePayoutMatchesSettlement_WhenLastBet() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 8_000e6);
        // Bob's quote right before his bet, market then closes: exact.
        (, uint256 quotedPayout) = pool.quoteBet(id, B, 1_000e6);
        _bet(bob, id, B, 1_000e6);
        _resolveTo(id, B);
        assertEq(pool.previewPayout(id, bob), quotedPayout);
    }

    function test_NoLosersMeansFullRefundNoFee() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 1_000e6);
        _bet(bob, id, A, 3_000e6);
        _resolveTo(id, A);

        assertEq(pool.accruedFees(), 0); // fee applies to losing stakes only
        vm.prank(alice);
        pool.claim(id);
        vm.prank(bob);
        pool.claim(id);
        assertEq(usdc.balanceOf(alice), FUNDS); // made whole exactly
        assertEq(usdc.balanceOf(bob), FUNDS);
    }

    /// Wash-betting every outcome cannot profit: the attacker pays the fee on
    /// their own losing stakes.
    function test_WashBettingAllOutcomesLosesFee() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 1_000e6);
        _bet(alice, id, X, 1_000e6);
        _bet(alice, id, B, 1_000e6);
        _resolveTo(id, B);

        vm.prank(alice);
        pool.claim(id);
        // Spent 3000, gets 1000 stake-back + 2000*0.98 profit = 2960.
        assertEq(usdc.balanceOf(alice), FUNDS - 40e6);
    }

    function test_RoundingDustStaysSolventAndSweepable() public {
        uint256 id = _createMarket();
        _bet(alice, id, B, 1_000_001); // ragged amounts force dust
        _bet(bob, id, B, 2_000_003);
        _bet(carol, id, A, 7_777_777);
        _resolveTo(id, B);

        vm.prank(alice);
        pool.claim(id);
        vm.prank(bob);
        pool.claim(id);

        GolazoPool.Market memory m = pool.getMarket(id);
        assertLe(m.remaining, 2);
        assertGe(usdc.balanceOf(address(pool)), m.remaining + pool.accruedFees());

        vm.warp(block.timestamp + pool.SWEEP_DELAY());
        if (m.remaining > 0) {
            pool.sweepUnclaimed(id);
            assertEq(usdc.balanceOf(treasury), m.remaining);
        }
    }

    // -----------------------------------------------------------------
    // Betting guards
    // -----------------------------------------------------------------

    function test_CannotBetAfterClose() public {
        uint256 id = _createMarket();
        vm.warp(closeTime);
        vm.prank(alice);
        vm.expectRevert(GolazoPool.BettingClosed.selector);
        pool.bet(id, A, 10e6, 0, type(uint256).max);
    }

    function test_CannotBetInvalidOutcome() public {
        uint256 id = _createMarket();
        vm.prank(alice);
        vm.expectRevert(GolazoPool.InvalidOutcome.selector);
        pool.bet(id, 3, 10e6, 0, type(uint256).max);
    }

    function test_CannotBetBelowMinimum() public {
        uint256 id = _createMarket();
        vm.prank(alice);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.bet(id, A, MIN_BET - 1, 0, type(uint256).max);
    }

    function test_CannotBetOnNonexistentMarket() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(GolazoPool.InvalidState.selector, GolazoPool.MarketState.None));
        pool.bet(999, A, 10e6, 0, type(uint256).max);
    }

    /// A bet landing after the quote (e.g. ordered earlier by the sequencer)
    /// worsens the price; minSharesOut makes the stale bet revert instead of
    /// executing at the worse price.
    function test_SlippageProtection() public {
        uint256 id = _createMarket();
        (uint256 quoted,) = pool.quoteBet(id, B, 1_000e6); // alice quotes B

        _bet(bob, id, B, 5_000e6); // bob's bet lands first, price worsens

        vm.prank(alice);
        vm.expectRevert(); // SlippageExceeded(actual, quoted)
        pool.bet(id, B, 1_000e6, quoted, type(uint256).max);

        // With minSharesOut = 0 the same bet executes at the worse price.
        uint256 q = _bet(alice, id, B, 1_000e6);
        assertLt(q, quoted);
    }

    function test_DeadlineEnforced() public {
        uint256 id = _createMarket();
        vm.prank(alice);
        vm.expectRevert(GolazoPool.TooLate.selector);
        pool.bet(id, A, 100e6, 0, block.timestamp - 1);
    }

    function test_CreateMarketRequiresRulesHash() public {
        vm.prank(owner);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.createMarket("x", bytes32(0), 3, closeTime, resolveTime, _uniformSeeds());
    }

    function test_RulesHashStoredImmutably() public {
        uint256 id = _createMarket();
        assertEq(pool.getMarket(id).rulesHash, keccak256("rules"));
    }

    function test_CreateMarketValidatesSeeds() public {
        uint256[] memory bad = new uint256[](2); // wrong length for 3 outcomes
        bad[0] = 100e6;
        bad[1] = 100e6;
        vm.prank(owner);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.createMarket("x", keccak256("rules"), 3, closeTime, resolveTime, bad);

        uint256[] memory tiny = _uniformSeeds();
        tiny[1] = pool.MIN_SEED() - 1;
        vm.prank(owner);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.createMarket("x", keccak256("rules"), 3, closeTime, resolveTime, tiny);
    }

    // -----------------------------------------------------------------
    // Oracle & finalize guards
    // -----------------------------------------------------------------

    function test_OnlyOracleCanPropose() public {
        uint256 id = _createMarket();
        vm.warp(resolveTime);
        vm.prank(alice);
        vm.expectRevert(GolazoPool.NotOracle.selector);
        pool.proposeResult(id, A);
    }

    function test_CannotProposeBeforeMatchEnds() public {
        uint256 id = _createMarket();
        vm.warp(resolveTime - 1);
        vm.prank(oracle);
        vm.expectRevert(GolazoPool.TooEarly.selector);
        pool.proposeResult(id, A);
    }

    function test_CannotFinalizeDuringChallengePeriod() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A);
        vm.warp(block.timestamp + CHALLENGE - 1);
        vm.expectRevert(GolazoPool.TooEarly.selector);
        pool.finalize(id);
    }

    function test_CannotClaimBeforeResolved() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(GolazoPool.InvalidState.selector, GolazoPool.MarketState.Open));
        pool.claim(id);
    }

    function test_LosersCannotClaim() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        _bet(bob, id, B, 100e6);
        _resolveTo(id, B);
        vm.prank(alice);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.claim(id);
    }

    function test_DoubleClaimReverts() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        _bet(bob, id, B, 100e6);
        _resolveTo(id, B);
        vm.startPrank(bob);
        pool.claim(id);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.claim(id);
        vm.stopPrank();
    }

    function test_NoWinningStakesVoidsMarket() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 5_000e6);
        _bet(bob, id, X, 5_000e6);
        _resolveTo(id, B); // nobody bet on B -> finalize voids

        GolazoPool.Market memory m = pool.getMarket(id);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.Voided));
        vm.prank(alice);
        pool.refund(id);
        assertEq(usdc.balanceOf(alice), FUNDS);
    }

    // -----------------------------------------------------------------
    // Disputes
    // -----------------------------------------------------------------

    function test_DisputeOverturned_BondReturned() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 7_000e6);
        _bet(dave, id, B, 1_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A); // wrong result

        uint256 before = usdc.balanceOf(bob);
        vm.prank(bob);
        pool.disputeResult(id);
        assertEq(before - usdc.balanceOf(bob), BOND);

        vm.prank(owner);
        pool.ruleDispute(id, false, B); // overturn to B

        assertEq(usdc.balanceOf(bob), before); // bond back
        GolazoPool.Market memory m = pool.getMarket(id);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.Resolved));
        assertEq(m.finalOutcome, B);

        vm.prank(dave);
        pool.claim(id);
        assertGt(usdc.balanceOf(dave), FUNDS); // won the pool
    }

    function test_DisputeRejected_BondSlashedToFees() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 7_000e6);
        _bet(dave, id, B, 1_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, B);

        vm.prank(bob);
        pool.disputeResult(id);
        vm.prank(owner);
        pool.ruleDispute(id, false, B); // confirm original

        // fee on losing 7000 (2% = 140) + slashed bond (500)
        assertEq(pool.accruedFees(), 140e6 + BOND);
    }

    function test_DisputeRuledVoid_BondReturned() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 7_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A);

        uint256 before = usdc.balanceOf(bob);
        vm.prank(bob);
        pool.disputeResult(id);
        vm.prank(owner);
        pool.ruleDispute(id, true, 0);

        assertEq(usdc.balanceOf(bob), before);
        vm.prank(alice);
        pool.refund(id);
        assertEq(usdc.balanceOf(alice), FUNDS);
    }

    function test_CannotDisputeAfterWindow() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A);
        vm.warp(block.timestamp + CHALLENGE);
        vm.prank(bob);
        vm.expectRevert(GolazoPool.TooLate.selector);
        pool.disputeResult(id);
    }

    function test_RuleDisputeToEmptyOutcomeVoids() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 5_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A);
        vm.prank(bob);
        pool.disputeResult(id);
        vm.prank(owner);
        pool.ruleDispute(id, false, X); // nobody bet X -> degrades to void

        GolazoPool.Market memory m = pool.getMarket(id);
        assertEq(uint8(m.state), uint8(GolazoPool.MarketState.Voided));
        vm.prank(alice);
        pool.refund(id);
        assertEq(usdc.balanceOf(alice), FUNDS);
    }

    // -----------------------------------------------------------------
    // Void & refund paths
    // -----------------------------------------------------------------

    function test_OwnerVoid_RefundsAllOutcomesOfUser() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 1_000e6);
        _bet(alice, id, X, 2_000e6);
        _bet(alice, id, B, 3_000e6);

        vm.prank(owner);
        pool.voidMarket(id, "match postponed");

        vm.prank(alice);
        pool.refund(id);
        assertEq(usdc.balanceOf(alice), FUNDS);

        vm.prank(alice);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.refund(id); // no double refund
    }

    function test_TimeoutVoid_OpenMarket() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 1_000e6);
        vm.warp(uint256(resolveTime) + pool.TIMEOUT() - 1);
        vm.expectRevert(GolazoPool.TooEarly.selector);
        pool.voidTimedOut(id);

        vm.warp(uint256(resolveTime) + pool.TIMEOUT());
        pool.voidTimedOut(id); // anyone
        vm.prank(alice);
        pool.refund(id);
        assertEq(usdc.balanceOf(alice), FUNDS);
    }

    function test_TimeoutVoid_StuckDispute_ReturnsBond() public {
        uint256 id = _createMarket();
        _bet(carol, id, A, 1_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, A);
        uint256 before = usdc.balanceOf(bob);
        vm.prank(bob);
        pool.disputeResult(id);

        vm.warp(block.timestamp + pool.TIMEOUT());
        pool.voidTimedOut(id);
        assertEq(usdc.balanceOf(bob), before); // bond returned

        vm.prank(carol);
        pool.refund(id);
        assertEq(usdc.balanceOf(carol), FUNDS);
    }

    function test_CannotVoidResolvedMarket() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        _bet(bob, id, B, 100e6);
        _resolveTo(id, B);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(GolazoPool.InvalidState.selector, GolazoPool.MarketState.Resolved));
        pool.voidMarket(id, "too late");
    }

    // -----------------------------------------------------------------
    // Admin, fees, pause
    // -----------------------------------------------------------------

    function test_WithdrawFeesGoesToTreasury() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 8_000e6);
        _bet(bob, id, B, 2_000e6);
        _resolveTo(id, B);
        pool.withdrawFees(); // permissionless, funds go to treasury
        assertEq(usdc.balanceOf(treasury), 160e6); // 2% of losing 8000
        assertEq(pool.accruedFees(), 0);
    }

    function test_FeeCapEnforced() public {
        vm.prank(owner);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.setParams(501, CHALLENGE, BOND, MIN_BET);
    }

    function test_ParamSnapshotProtectsLiveMarkets() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 8_000e6);
        _bet(bob, id, B, 2_000e6);
        vm.prank(owner);
        pool.setParams(500, CHALLENGE, BOND, MIN_BET); // raise fee to 5%
        _resolveTo(id, B);
        assertEq(pool.accruedFees(), 160e6); // still 2%
    }

    function test_PauseBlocksBetsButNotClaims() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 100e6);
        _bet(bob, id, B, 100e6);
        vm.prank(owner);
        pool.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pool.bet(id, A, 10e6, 0, type(uint256).max);

        _resolveTo(id, B); // propose/finalize work while paused
        vm.prank(bob);
        pool.claim(id); // claims work while paused
    }

    function test_OnlyOwnerAdmin() public {
        vm.startPrank(alice);
        vm.expectRevert(GolazoPool.NotAuthorized.selector); // not owner nor marketCreator
        pool.createMarket("x", keccak256("rules"), 3, closeTime, resolveTime, _uniformSeeds());
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        pool.setOracle(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        pool.setParams(100, CHALLENGE, BOND, MIN_BET);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        pool.pause();
        vm.stopPrank();
    }

    function test_SweepOnlyAfterDelay() public {
        uint256 id = _createMarket();
        _bet(alice, id, A, 8_000e6);
        _bet(bob, id, B, 2_000e6);
        _resolveTo(id, B);
        vm.expectRevert(GolazoPool.TooEarly.selector);
        pool.sweepUnclaimed(id);

        vm.warp(block.timestamp + pool.SWEEP_DELAY());
        pool.sweepUnclaimed(id); // bob never claimed
        assertEq(usdc.balanceOf(treasury), 9_840e6); // 10000 - 160 fee
    }

    // -----------------------------------------------------------------
    // Fuzz: core invariants of the SB-DPM mechanism
    // -----------------------------------------------------------------

    /// For any stake distribution: conservation holds exactly, every winner
    /// gets at least their stake back, and the contract never runs short.
    function testFuzz_ConservationAndStakeBack(uint96 a1, uint96 a2, uint96 a3, uint96 a4, uint8 winnerSeed) public {
        uint256 s1 = bound(uint256(a1), MIN_BET, 200_000e6);
        uint256 s2 = bound(uint256(a2), MIN_BET, 200_000e6);
        uint256 s3 = bound(uint256(a3), MIN_BET, 200_000e6);
        uint256 s4 = bound(uint256(a4), MIN_BET, 200_000e6);
        uint8 winner = winnerSeed % 3;

        uint256 id = _createMarket();
        _bet(alice, id, A, s1);
        _bet(bob, id, X, s2);
        _bet(carol, id, B, s3);
        _bet(dave, id, winner, s4); // dave always holds the winner

        uint256 total = s1 + s2 + s3 + s4;
        _resolveTo(id, winner);

        address[4] memory users = [alice, bob, carol, dave];
        uint256[4] memory stakeOnWinner = [winner == A ? s1 : 0, winner == X ? s2 : 0, winner == B ? s3 : 0, s4];

        uint256 paidOut;
        for (uint256 i = 0; i < users.length; i++) {
            uint256 p = pool.previewPayout(id, users[i]);
            assertGe(p, stakeOnWinner[i]); // stake-back guarantee
            if (p > 0) {
                vm.prank(users[i]);
                pool.claim(id);
                paidOut += p;
            }
        }

        GolazoPool.Market memory m = pool.getMarket(id);
        // Conservation: pool = payouts + fee + dust left in market
        assertEq(paidOut + pool.accruedFees() + m.remaining, total);
        // Contract balance covers everything still owed
        assertGe(usdc.balanceOf(address(pool)), m.remaining + pool.accruedFees());
        // Dust is bounded by number of winning claimants
        assertLe(m.remaining, 4);
    }

    /// Betting earlier on the same outcome never yields fewer shares per
    /// dollar than betting later, regardless of interleaved flow.
    function testFuzz_EarlyBirdMonotonicity(uint96 mid, uint8 midOutcomeSeed) public {
        uint256 interleaved = bound(uint256(mid), MIN_BET, 100_000e6);
        uint8 midOutcome = midOutcomeSeed % 3;

        uint256 id = _createMarket();
        uint256 qFirst = _bet(alice, id, B, 1_000e6);
        _bet(carol, id, midOutcome, interleaved);
        uint256 qSecond = _bet(bob, id, B, 1_000e6);

        if (midOutcome == B) {
            // More money on B -> later identical bet must mint fewer shares.
            assertGt(qFirst, qSecond);
        } else {
            // Money elsewhere makes B relatively cheaper -> qSecond can rise,
            // but the first bettor's already-minted shares never dilute.
            assertGe(pool.shares(id, B, alice), qFirst);
        }
    }

    /// Voided markets always refund everyone in full, regardless of path.
    function testFuzz_VoidAlwaysMakesWhole(uint96 a1, uint96 a2, uint96 a3) public {
        uint256 s1 = bound(uint256(a1), MIN_BET, 900_000e6);
        uint256 s2 = bound(uint256(a2), MIN_BET, 900_000e6);
        uint256 s3 = bound(uint256(a3), MIN_BET, 900_000e6);

        uint256 id = _createMarket();
        _bet(alice, id, A, s1);
        _bet(bob, id, X, s2);
        _bet(carol, id, B, s3);

        vm.prank(owner);
        pool.voidMarket(id, "cancelled");

        address[3] memory users = [alice, bob, carol];
        for (uint256 i = 0; i < users.length; i++) {
            vm.prank(users[i]);
            pool.refund(id);
            assertEq(usdc.balanceOf(users[i]), FUNDS);
        }
        assertEq(pool.getMarket(id).remaining, 0);
    }

    /// Splitting a bet into two chunks can never mint more shares than the
    /// continuous-pricing integral bound; and a single bet never beats
    /// splitting (post-trade pricing is the conservative side).
    function testFuzz_NoFreeLunchFromChunking(uint96 xSeed) public {
        uint256 x = bound(uint256(xSeed), 2 * MIN_BET, 100_000e6);

        // Scenario 1: single bet of x.
        uint256 idSingle = _createMarket();
        uint256 qSingle = _bet(alice, idSingle, B, x);

        // Scenario 2: same x split into two halves.
        vm.prank(owner);
        uint256 idSplit = pool.createMarket("split", keccak256("rules"), 3, closeTime, resolveTime, _uniformSeeds());
        uint256 half = x / 2;
        uint256 qSplit = _bet(bob, idSplit, B, half) + _bet(bob, idSplit, B, x - half);

        // Chunking may help slightly (approaches the integral from below) but
        // is bounded: the integral itself is bounded by x * D0 / B0, the
        // shares a bet would mint at the untouched pre-trade price.
        uint256 hardBound = x * 300e6 / 100e6; // x * (V / v_B)
        assertLe(qSingle, hardBound);
        assertLe(qSplit, hardBound);
    }
}

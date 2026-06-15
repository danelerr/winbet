// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {TestUSDC} from "./tokens/TestUSDC.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @notice Economic simulation via invariant testing. The handler performs
///         random sequences of every protocol action — whale bets, bet
///         splitting, disputes, voids, timeouts, claims, refunds, fee
///         withdrawals, sweeps — across markets with extreme seed and fee
///         configurations. After every step the system must satisfy an EXACT
///         accounting identity (not just an inequality):
///
///           balance(pool) = Σ_m held(m) + Σ_m bondHeld(m) + accruedFees
///
///         where held(m) = totalPool for unsettled markets and `remaining`
///         for settled ones. Any payout-math bug, double-claim path or
///         cross-market leak breaks the identity immediately.
contract Handler is Test {
    GolazoPool public pool;
    TestUSDC public usdc;
    address public owner;
    address public oracleAddr;

    address[5] public actors;

    constructor(GolazoPool pool_, TestUSDC usdc_, address owner_, address oracle_) {
        pool = pool_;
        usdc = usdc_;
        owner = owner_;
        oracleAddr = oracle_;
        for (uint256 i = 0; i < actors.length; i++) {
            actors[i] = address(uint160(0xA11CE + i));
            usdc.mint(actors[i], 100_000_000e6);
            vm.prank(actors[i]);
            usdc.approve(address(pool), type(uint256).max);
        }
        // Chain of referrals so the referral reserve paths get exercised.
        for (uint256 i = 0; i < actors.length; i++) {
            vm.prank(actors[i]);
            pool.setReferrer(actors[(i + 1) % actors.length]);
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _market(uint256 seed) internal view returns (uint256) {
        uint256 n = pool.marketCount();
        return n == 0 ? 0 : (seed % n) + 1;
    }

    function bet(uint256 actorSeed, uint256 marketSeed, uint8 outcome, uint96 amountSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.Open) return;
        if (block.timestamp >= m.bettingCloseTime) return;
        outcome = outcome % m.outcomeCount;
        // From dust-sized to whale-sized bets.
        uint256 amount = bound(uint256(amountSeed), pool.minBet(), 5_000_000e6);

        vm.prank(_actor(actorSeed));
        pool.bet(id, outcome, amount, 0, type(uint256).max);
    }

    function propose(uint256 marketSeed, uint8 outcome) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.Open) return;
        if (block.timestamp < m.earliestResolveTime) {
            vm.warp(m.earliestResolveTime);
        }
        vm.prank(oracleAddr);
        pool.proposeResult(id, outcome % m.outcomeCount);
    }

    function dispute(uint256 actorSeed, uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.ResultProposed) return;
        if (block.timestamp >= m.proposalTime + m.challengePeriod) return;
        vm.prank(_actor(actorSeed));
        pool.disputeResult(id);
    }

    function rule(uint256 marketSeed, bool voidIt, uint8 outcome) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.Disputed) return;
        vm.prank(owner);
        pool.ruleDispute(id, voidIt, outcome % m.outcomeCount);
    }

    function finalizeMarket(uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.ResultProposed) return;
        if (block.timestamp < m.proposalTime + m.challengePeriod) {
            vm.warp(m.proposalTime + m.challengePeriod);
        }
        pool.finalize(id);
    }

    function ownerVoid(uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.MarketState s = pool.getMarket(id).state;
        if (
            s != GolazoPool.MarketState.Open && s != GolazoPool.MarketState.ResultProposed
                && s != GolazoPool.MarketState.Disputed
        ) return;
        vm.prank(owner);
        pool.voidMarket(id, "sim");
    }

    function timeoutVoid(uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state == GolazoPool.MarketState.Open) {
            vm.warp(uint256(m.earliestResolveTime) + pool.TIMEOUT());
        } else if (m.state == GolazoPool.MarketState.Disputed) {
            vm.warp(uint256(m.proposalTime) + pool.TIMEOUT());
        } else {
            return;
        }
        pool.voidTimedOut(id);
    }

    function claimOrRefund(uint256 actorSeed, uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        address actor = _actor(actorSeed);
        if (pool.previewPayout(id, actor) == 0) return;
        GolazoPool.MarketState s = pool.getMarket(id).state;
        vm.prank(actor);
        if (s == GolazoPool.MarketState.Resolved) {
            pool.claim(id);
        } else {
            pool.refund(id);
        }
    }

    function withdrawFees() external {
        if (pool.accruedFees() == 0) return;
        pool.withdrawFees();
    }

    function claimReferral(uint256 actorSeed, uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        if (pool.getMarket(id).state != GolazoPool.MarketState.Resolved) return;
        address actor = _actor(actorSeed);
        if (pool.referralClaimed(id, actor)) return;
        vm.prank(actor);
        try pool.claimReferralReward(id) {} catch {}
    }

    function transferPosition(uint256 actorSeed, uint256 marketSeed, uint8 outcome, uint96 amountSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state == GolazoPool.MarketState.None) return;
        outcome = outcome % m.outcomeCount;
        address from = _actor(actorSeed);
        address to = _actor(actorSeed + 1);
        uint256 stake = pool.stakes(id, outcome, from);
        uint256 q = pool.shares(id, outcome, from);
        if (stake == 0 && q == 0) return;
        uint256 stakeAmt = stake == 0 ? 0 : bound(uint256(amountSeed), 0, stake);
        uint256 shareAmt = q == 0 ? 0 : bound(uint256(amountSeed), 0, q);
        if (stakeAmt == 0 && shareAmt == 0) return;
        vm.prank(from);
        pool.transferPosition(id, outcome, from, to, stakeAmt, shareAmt);
    }

    function sweep(uint256 marketSeed) external {
        uint256 id = _market(marketSeed);
        if (id == 0) return;
        GolazoPool.Market memory m = pool.getMarket(id);
        if (m.state != GolazoPool.MarketState.Resolved && m.state != GolazoPool.MarketState.Voided) return;
        if (m.remaining == 0) return;
        vm.warp(uint256(m.settledTime) + pool.SWEEP_DELAY());
        pool.sweepUnclaimed(id);
    }
}

contract GolazoPoolInvariantTest is Test {
    GolazoPool pool;
    TestUSDC usdc;
    Handler handler;

    address owner = makeAddr("owner");
    address oracle = makeAddr("oracle");
    address treasury = makeAddr("treasury");

    function setUp() public {
        usdc = new TestUSDC();
        pool = new GolazoPool(IERC20(address(usdc)), owner, oracle, treasury, 200, 2 hours, 500e6, 1e6);

        // Markets spanning extreme configurations: fee 0% / 2% / 5%,
        // uniform seeds, minimal seeds, and wildly asymmetric seeds.
        _createMarket(0, _seeds(100e6, 100e6, 100e6));
        _createMarket(200, _seeds(1e6, 1e6, 1e6)); // minimum allowed seeds
        _createMarket(500, _seeds(900_000e6, 50e6, 1e6)); // extreme prior skew

        handler = new Handler(pool, usdc, owner, oracle);
        targetContract(address(handler));
    }

    function _seeds(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory s) {
        s = new uint256[](3);
        s[0] = a;
        s[1] = b;
        s[2] = c;
    }

    function _createMarket(uint16 fee, uint256[] memory seeds) internal {
        vm.startPrank(owner);
        pool.setParams(fee, 2 hours, 500e6, 1e6);
        pool.setReferralShare(2_000); // 20% of the fee goes to referrers
        pool.createMarket(
            "sim", keccak256("rules"), 3, uint64(block.timestamp + 30 days), uint64(block.timestamp + 31 days), seeds
        );
        vm.stopPrank();
    }

    /// Exact system-wide accounting identity. Holds after every action.
    function invariant_ExactAccountingIdentity() public view {
        uint256 owed = pool.accruedFees();
        uint256 n = pool.marketCount();
        for (uint256 id = 1; id <= n; id++) {
            GolazoPool.Market memory m = pool.getMarket(id);
            if (m.state == GolazoPool.MarketState.Resolved || m.state == GolazoPool.MarketState.Voided) {
                owed += m.remaining;
            } else {
                owed += m.totalPool;
            }
            owed += m.disputeBondHeld;
            owed += m.referralReserve;
        }
        assertEq(usdc.balanceOf(address(pool)), owed, "accounting identity broken");
    }

    /// Settled-market payout snapshots are internally consistent.
    function invariant_SettlementSnapshotsConsistent() public view {
        uint256 n = pool.marketCount();
        for (uint256 id = 1; id <= n; id++) {
            GolazoPool.Market memory m = pool.getMarket(id);
            if (m.state == GolazoPool.MarketState.Resolved) {
                // profitPool = (T - S_k) - fee >= 0 and remaining never
                // exceeds what resolution allotted.
                assertLe(m.profitPool, m.totalPool - m.winningStakePool, "profit exceeds losing stakes");
                assertLe(m.remaining, m.winningStakePool + m.profitPool, "remaining exceeds allotment");
                assertGt(m.winningShares, 0, "resolved with zero shares");
            }
        }
    }
}

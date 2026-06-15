// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {GolazoPool} from "../src/GolazoPool.sol";
import {GolazoPositions} from "../src/GolazoPositions.sol";
import {TestUSDC} from "./tokens/TestUSDC.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @notice Tests for the production-hardening feature set: betWithPermit,
///         claimMany, market-creator role, referrals, position transfers,
///         the ERC-1155 secondary-market wrapper and 48-outcome markets.
contract GolazoFeaturesTest is Test {
    bytes32 constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    GolazoPool pool;
    GolazoPositions positions;
    TestUSDC usdc;

    address owner = makeAddr("owner");
    address oracle = makeAddr("oracle");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol"); // referrer
    address buyer = makeAddr("buyer"); // secondary-market buyer

    uint32 constant CHALLENGE = 2 hours;
    uint64 closeTime;
    uint64 resolveTime;

    function setUp() public {
        usdc = new TestUSDC();
        pool = new GolazoPool(IERC20(address(usdc)), owner, oracle, treasury, 200, CHALLENGE, 500e6, 1e6);
        positions = new GolazoPositions(pool);

        closeTime = uint64(block.timestamp + 1 days);
        resolveTime = closeTime + 2 hours;

        address[4] memory users = [alice, bob, carol, buyer];
        for (uint256 i = 0; i < users.length; i++) {
            usdc.mint(users[i], 1_000_000e6);
            vm.prank(users[i]);
            usdc.approve(address(pool), type(uint256).max);
        }
    }

    function _seeds(uint8 n) internal pure returns (uint256[] memory s) {
        s = new uint256[](n);
        for (uint8 i = 0; i < n; i++) {
            s[i] = 100e6;
        }
    }

    function _createMarket() internal returns (uint256 id) {
        vm.prank(owner);
        id = pool.createMarket("1X2", keccak256("rules"), 3, closeTime, resolveTime, _seeds(3));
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
    // 1. betWithPermit — single-transaction UX
    // -----------------------------------------------------------------

    function test_BetWithPermit_SingleTransaction() public {
        (address user, uint256 pk) = makeAddrAndKey("permitUser");
        usdc.mint(user, 10_000e6); // note: NO approve anywhere

        uint256 id = _createMarket();
        uint256 value = 1_000e6;
        uint256 permitDeadline = block.timestamp + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                usdc.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(PERMIT_TYPEHASH, user, address(pool), value, usdc.nonces(user), permitDeadline))
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(user);
        uint256 q = pool.betWithPermit(id, 0, value, 0, type(uint256).max, value, permitDeadline, v, r, s);
        assertGt(q, 0);
        assertEq(pool.stakes(id, 0, user), value);
    }

    function test_BetWithPermit_GriefedPermitDoesNotBlock() public {
        // If the permit was already consumed (front-run), the bet still works
        // as long as allowance exists.
        uint256 id = _createMarket();
        vm.prank(alice); // alice already has a max approve from setUp
        uint256 q = pool.betWithPermit(id, 0, 100e6, 0, type(uint256).max, 100e6, block.timestamp, 27, 0, 0);
        assertGt(q, 0); // invalid sig swallowed, allowance path used
    }

    // -----------------------------------------------------------------
    // 2. Governance: market-creator role separation
    // -----------------------------------------------------------------

    function test_MarketCreatorRole() public {
        address ops = makeAddr("ops");
        vm.prank(ops);
        vm.expectRevert(GolazoPool.NotAuthorized.selector);
        pool.createMarket("x", keccak256("r"), 3, closeTime, resolveTime, _seeds(3));

        vm.prank(owner);
        pool.setMarketCreator(ops);
        vm.prank(ops);
        uint256 id = pool.createMarket("x", keccak256("r"), 3, closeTime, resolveTime, _seeds(3));
        assertGt(id, 0);

        // The ops key cannot touch disputes or parameters.
        vm.prank(ops);
        vm.expectRevert();
        pool.setParams(100, CHALLENGE, 500e6, 1e6);
    }

    // -----------------------------------------------------------------
    // 4. claimMany
    // -----------------------------------------------------------------

    function test_ClaimMany_AcrossMarkets() public {
        uint256 idA = _createMarket();
        vm.prank(owner);
        uint256 idB = pool.createMarket("m2", keccak256("rules"), 3, closeTime, resolveTime, _seeds(3));
        vm.prank(owner);
        uint256 idOpen = pool.createMarket("m3", keccak256("rules"), 3, closeTime, resolveTime + 30 days, _seeds(3));

        _bet(alice, idA, 2, 1_000e6);
        _bet(bob, idA, 0, 4_000e6);
        _bet(alice, idB, 1, 2_000e6);
        _bet(bob, idB, 0, 3_000e6);
        _bet(alice, idOpen, 0, 500e6); // stays unresolved -> skipped

        vm.warp(resolveTime);
        vm.startPrank(oracle);
        pool.proposeResult(idA, 2);
        pool.proposeResult(idB, 1);
        vm.stopPrank();
        vm.warp(block.timestamp + CHALLENGE);
        pool.finalize(idA);
        pool.finalize(idB);

        uint256 expected = pool.previewPayout(idA, alice) + pool.previewPayout(idB, alice);
        uint256[] memory ids = new uint256[](3);
        ids[0] = idA;
        ids[1] = idB;
        ids[2] = idOpen;

        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        pool.claimMany(ids);
        assertEq(usdc.balanceOf(alice) - before, expected);

        // Second pass: everything consumed.
        vm.prank(alice);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.claimMany(ids);
    }

    // -----------------------------------------------------------------
    // 6. Champion market: 48 outcomes
    // -----------------------------------------------------------------

    function test_ChampionMarket48Outcomes() public {
        vm.prank(owner);
        uint256 id =
            pool.createMarket("WC2026 champion (48 teams)", keccak256("rules"), 48, closeTime, resolveTime, _seeds(48));

        _bet(alice, id, 7, 1_000e6); // Bolivia, obviamente
        _bet(bob, id, 0, 9_000e6);
        _bet(carol, id, 47, 500e6);

        _resolveTo(id, 7);
        uint256 payout = pool.previewPayout(id, alice);
        // Alice holds all winning shares: stake + (9500 losing * 0.98)
        assertEq(payout, 1_000e6 + 9_310e6);
        vm.prank(alice);
        pool.claim(id);

        // Refund loop over 48 outcomes also works (void path).
        vm.prank(owner);
        uint256 id2 = pool.createMarket(
            "champion 2", keccak256("rules"), 48, closeTime + 1 days, resolveTime + 1 days, _seeds(48)
        );
        vm.prank(carol);
        pool.bet(id2, 30, 700e6, 0, type(uint256).max);
        vm.prank(owner);
        pool.voidMarket(id2, "cancelled");
        uint256 before = usdc.balanceOf(carol);
        vm.prank(carol);
        pool.refund(id2);
        assertEq(usdc.balanceOf(carol) - before, 700e6);
    }

    // -----------------------------------------------------------------
    // 7. Position transfers + ERC-1155 secondary market
    // -----------------------------------------------------------------

    function test_TransferPosition_OTC() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);
        _bet(bob, id, 0, 4_000e6);

        // Alice sells her whole ticket to buyer off-chain and moves it.
        vm.prank(alice);
        pool.transferPosition(id, 2, alice, buyer, 1_000e6, q);

        _resolveTo(id, 2);
        assertEq(pool.previewPayout(id, alice), 0);
        uint256 expected = 1_000e6 + 4_000e6 * 98 / 100;
        assertEq(pool.previewPayout(id, buyer), expected);
        vm.prank(buyer);
        pool.claim(id);
    }

    function test_TransferPosition_SharesOnlyStillClaimable() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);
        _bet(bob, id, 0, 4_000e6);

        vm.prank(alice);
        pool.transferPosition(id, 2, alice, buyer, 0, q); // sells profit leg only

        _resolveTo(id, 2);
        assertEq(pool.previewPayout(id, alice), 1_000e6); // keeps stake-back
        assertEq(pool.previewPayout(id, buyer), 3_920e6); // all profit
        vm.prank(buyer);
        pool.claim(id); // shares-only position claims fine
        vm.prank(alice);
        pool.claim(id);
    }

    function test_TransferPosition_RequiresAuthorization() public {
        uint256 id = _createMarket();
        _bet(alice, id, 2, 1_000e6);
        vm.prank(bob);
        vm.expectRevert(GolazoPool.NotAuthorized.selector);
        pool.transferPosition(id, 2, alice, bob, 1_000e6, 0);
    }

    function test_Positions1155_WrapTradeRedeem() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);
        _bet(bob, id, 0, 4_000e6);

        vm.startPrank(alice);
        pool.setPositionOperator(address(positions), true);
        positions.wrap(id, 2, 1_000e6, q);
        // Tokens are standard ERC-1155: sell/transfer the whole ticket.
        positions.safeTransferFrom(alice, buyer, positions.stakeTokenId(id, 2), 1_000e6, "");
        positions.safeTransferFrom(alice, buyer, positions.shareTokenId(id, 2), q, "");
        vm.stopPrank();

        _resolveTo(id, 2);
        uint256 before = usdc.balanceOf(buyer);
        vm.prank(buyer);
        positions.redeem(id, 2, 1_000e6, q);
        assertEq(usdc.balanceOf(buyer) - before, 1_000e6 + 3_920e6);
    }

    function test_Positions1155_VoidPaysStakeTokensOnly() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);

        vm.startPrank(alice);
        pool.setPositionOperator(address(positions), true);
        positions.wrap(id, 2, 1_000e6, q);
        vm.stopPrank();

        vm.prank(owner);
        pool.voidMarket(id, "postponed");

        uint256 before = usdc.balanceOf(alice);
        vm.prank(alice);
        positions.redeem(id, 2, 1_000e6, q);
        assertEq(usdc.balanceOf(alice) - before, 1_000e6); // shares pay 0 on void
    }

    function test_Positions1155_UnwrapReturnsPosition() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);
        vm.startPrank(alice);
        pool.setPositionOperator(address(positions), true);
        positions.wrap(id, 2, 1_000e6, q);
        positions.unwrap(id, 2, 1_000e6, q);
        vm.stopPrank();
        assertEq(pool.stakes(id, 2, alice), 1_000e6);
        assertEq(pool.shares(id, 2, alice), q);
    }

    function test_Positions1155_CannotWrapAfterProposal() public {
        uint256 id = _createMarket();
        uint256 q = _bet(alice, id, 2, 1_000e6);
        vm.warp(resolveTime);
        vm.prank(oracle);
        pool.proposeResult(id, 2);

        vm.startPrank(alice);
        pool.setPositionOperator(address(positions), true);
        vm.expectRevert(GolazoPositions.MarketNotOpen.selector);
        positions.wrap(id, 2, 1_000e6, q);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // 8. Referrals
    // -----------------------------------------------------------------

    function test_ReferralRewardOnLosingStakes() public {
        vm.prank(owner);
        pool.setReferralShare(2_000); // 20% of the fee
        uint256 id = _createMarket(); // snapshots 2% fee + 20% referral share

        vm.prank(alice);
        pool.setReferrer(carol);
        _bet(alice, id, 0, 10_000e6); // referred, will LOSE
        _bet(bob, id, 2, 1_000e6); // not referred, wins

        _resolveTo(id, 2);
        // fee = 2% of 10_000 = 200; carol's cut = 20% of her referred slice = 40
        uint256 before = usdc.balanceOf(carol);
        vm.prank(carol);
        pool.claimReferralReward(id);
        assertEq(usdc.balanceOf(carol) - before, 40e6);

        // Double claim blocked; protocol keeps the rest of the fee.
        vm.prank(carol);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.claimReferralReward(id);
        assertEq(pool.accruedFees(), 160e6);

        // withdrawFees cannot strand the referral reserve (already paid out).
        pool.withdrawFees();
        assertEq(usdc.balanceOf(treasury), 160e6);
    }

    function test_ReferralOnWinningStakesPaysNothing() public {
        vm.prank(owner);
        pool.setReferralShare(2_000);
        uint256 id = _createMarket();

        vm.prank(alice);
        pool.setReferrer(carol);
        _bet(alice, id, 2, 1_000e6); // referred, WINS
        _bet(bob, id, 0, 4_000e6);

        _resolveTo(id, 2);
        vm.prank(carol);
        vm.expectRevert(GolazoPool.NothingToClaim.selector);
        pool.claimReferralReward(id); // no reward on winning stakes
    }

    function test_ReferrerIsImmutableAndNotSelf() public {
        vm.prank(alice);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.setReferrer(alice);

        vm.startPrank(alice);
        pool.setReferrer(carol);
        vm.expectRevert(GolazoPool.ReferrerAlreadySet.selector);
        pool.setReferrer(bob);
        vm.stopPrank();
    }

    function test_UnclaimedReferralReserveIsSwept() public {
        vm.prank(owner);
        pool.setReferralShare(2_000);
        uint256 id = _createMarket();
        vm.prank(alice);
        pool.setReferrer(carol);
        _bet(alice, id, 0, 10_000e6);
        _bet(bob, id, 2, 1_000e6);
        _resolveTo(id, 2);

        vm.prank(bob);
        pool.claim(id);
        vm.warp(block.timestamp + pool.SWEEP_DELAY());
        pool.sweepUnclaimed(id); // carol never claimed her 40
        // dust + unclaimed referral reserve land in treasury
        assertGe(usdc.balanceOf(treasury), 40e6);
        assertEq(pool.getMarket(id).referralReserve, 0);
    }

    function test_ReferralShareCap() public {
        vm.prank(owner);
        vm.expectRevert(GolazoPool.InvalidParams.selector);
        pool.setReferralShare(5_001);
    }
}

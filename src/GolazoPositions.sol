// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1155} from "openzeppelin-contracts/contracts/token/ERC1155/ERC1155.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {GolazoPool} from "./GolazoPool.sol";

/// @title GolazoPositions — ERC-1155 wrapper enabling a secondary market
/// @notice Tokenizes GolazoPool positions as two fungible ERC-1155 tokens per
///         (market, outcome):
///
///           STAKE token — redeems 1 USDC-unit per token if the outcome wins
///                         (stake-back) or if the market voids (refund).
///           SHARE token — redeems profitPool / winningShares per token if
///                         the outcome wins; 0 on a void.
///
///         Splitting the position into these two claims keeps every token id
///         perfectly fungible (a position's payout is stake + shares·k, and
///         both legs are linear), so wrapped positions can be sold or
///         transferred like any ERC-1155 — tickets become tradeable.
///
/// @dev Wrapping is only allowed while a market is Open: once the wrapper has
///      settled a market against the pool, late-arriving positions could not
///      be backed and are therefore never minted. Per-redemption floor
///      division can leave dust in the wrapper; it never inflates payouts.
contract GolazoPositions is ERC1155, ReentrancyGuard {
    using SafeERC20 for IERC20;

    GolazoPool public immutable pool;
    IERC20 public immutable collateral;

    /// @notice Whether the wrapper already pulled its claim/refund for a
    ///         market from the pool.
    mapping(uint256 marketId => bool) public settled;

    event Wrapped(uint256 indexed marketId, uint8 indexed outcome, address indexed user, uint256 stake, uint256 shares);
    event Unwrapped(
        uint256 indexed marketId, uint8 indexed outcome, address indexed user, uint256 stake, uint256 shares
    );
    event Redeemed(uint256 indexed marketId, uint8 indexed outcome, address indexed user, uint256 payout);

    error MarketNotOpen();
    error MarketNotSettled();
    error NothingToRedeem();

    constructor(GolazoPool pool_) ERC1155("") {
        pool = pool_;
        collateral = pool_.collateral();
    }

    // ---------------------------------------------------------------------
    // Token ids
    // ---------------------------------------------------------------------

    function stakeTokenId(uint256 marketId, uint8 outcome) public pure returns (uint256) {
        return (marketId << 9) | (uint256(outcome) << 1);
    }

    function shareTokenId(uint256 marketId, uint8 outcome) public pure returns (uint256) {
        return (marketId << 9) | (uint256(outcome) << 1) | 1;
    }

    // ---------------------------------------------------------------------
    // Wrap / unwrap
    // ---------------------------------------------------------------------

    /// @notice Tokenize (part of) the caller's position. Requires a prior
    ///         pool.setPositionOperator(wrapper, true) approval.
    function wrap(uint256 marketId, uint8 outcome, uint256 stakeAmount, uint256 shareAmount) external nonReentrant {
        GolazoPool.Market memory m = pool.getMarket(marketId);
        if (m.state != GolazoPool.MarketState.Open) revert MarketNotOpen();

        pool.transferPosition(marketId, outcome, msg.sender, address(this), stakeAmount, shareAmount);
        if (stakeAmount > 0) _mint(msg.sender, stakeTokenId(marketId, outcome), stakeAmount, "");
        if (shareAmount > 0) _mint(msg.sender, shareTokenId(marketId, outcome), shareAmount, "");
        emit Wrapped(marketId, outcome, msg.sender, stakeAmount, shareAmount);
    }

    /// @notice Burn position tokens and take the underlying position back.
    ///         Available until the wrapper has settled the market.
    function unwrap(uint256 marketId, uint8 outcome, uint256 stakeAmount, uint256 shareAmount) external nonReentrant {
        if (settled[marketId]) revert MarketNotOpen();
        if (stakeAmount > 0) _burn(msg.sender, stakeTokenId(marketId, outcome), stakeAmount);
        if (shareAmount > 0) _burn(msg.sender, shareTokenId(marketId, outcome), shareAmount);
        pool.transferPosition(marketId, outcome, address(this), msg.sender, stakeAmount, shareAmount);
        emit Unwrapped(marketId, outcome, msg.sender, stakeAmount, shareAmount);
    }

    // ---------------------------------------------------------------------
    // Redemption after settlement
    // ---------------------------------------------------------------------

    /// @notice Burn position tokens for USDC once the market is Resolved or
    ///         Voided. STAKE tokens pay 1:1 when their outcome won or the
    ///         market voided; SHARE tokens pay profitPool/winningShares when
    ///         their outcome won. Worthless tokens are simply burned.
    function redeem(uint256 marketId, uint8 outcome, uint256 stakeAmount, uint256 shareAmount)
        external
        nonReentrant
        returns (uint256 payout)
    {
        GolazoPool.Market memory m = pool.getMarket(marketId);
        if (m.state != GolazoPool.MarketState.Resolved && m.state != GolazoPool.MarketState.Voided) {
            revert MarketNotSettled();
        }
        _settleWithPool(marketId, m);

        if (stakeAmount > 0) _burn(msg.sender, stakeTokenId(marketId, outcome), stakeAmount);
        if (shareAmount > 0) _burn(msg.sender, shareTokenId(marketId, outcome), shareAmount);

        if (m.state == GolazoPool.MarketState.Voided) {
            payout = stakeAmount; // stake-back on any outcome; shares pay 0
        } else if (outcome == m.finalOutcome) {
            payout = stakeAmount + shareAmount * m.profitPool / m.winningShares;
        }
        if (stakeAmount == 0 && shareAmount == 0) revert NothingToRedeem();

        if (payout > 0) collateral.safeTransfer(msg.sender, payout);
        emit Redeemed(marketId, outcome, msg.sender, payout);
    }

    /// @dev Pull the wrapper's aggregate claim/refund from the pool exactly
    ///      once per market.
    function _settleWithPool(uint256 marketId, GolazoPool.Market memory m) internal {
        if (settled[marketId]) return;
        settled[marketId] = true;
        if (pool.previewPayout(marketId, address(this)) == 0) return;
        if (m.state == GolazoPool.MarketState.Resolved) {
            pool.claim(marketId);
        } else {
            pool.refund(marketId);
        }
    }
}

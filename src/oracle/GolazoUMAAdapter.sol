// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "openzeppelin-contracts/contracts/access/Ownable2Step.sol";
import {GolazoPool} from "../GolazoPool.sol";

/// @notice Minimal interface of UMA's Optimistic Oracle V3.
///         Arbitrum One deployment: 0xa6147867264374F324524E30C02C331cF28aa879
interface IOptimisticOracleV3 {
    function defaultIdentifier() external view returns (bytes32);
    function getMinimumBond(address currency) external view returns (uint256);
    function assertTruth(
        bytes memory claim,
        address asserter,
        address callbackRecipient,
        address escalationManager,
        uint64 liveness,
        IERC20 currency,
        uint256 bond,
        bytes32 identifier,
        bytes32 domainId
    ) external returns (bytes32 assertionId);
}

/// @title GolazoUMAAdapter — permissionless result proposals via UMA OOv3
/// @notice Anyone can assert a match result by posting a USDC bond to UMA's
///         Optimistic Oracle V3. If the assertion survives UMA's liveness
///         window undisputed (or wins at the DVM after a dispute), the
///         adapter forwards it to GolazoPool.proposeResult — where Golazo's
///         OWN challenge period and dispute bond still apply before any
///         funds move. Two independent optimistic layers must both pass.
///
///         The asserted claim binds the market id, its immutable rulesHash
///         and the outcome index, so UMA voters verify against the exact
///         rules bettors saw.
contract GolazoUMAAdapter is Ownable2Step {
    using SafeERC20 for IERC20;

    struct Assertion {
        uint256 marketId;
        uint8 outcome;
        bool exists;
    }

    GolazoPool public immutable pool;
    IOptimisticOracleV3 public immutable oo;
    IERC20 public immutable currency; // USDC (must be UMA-whitelisted)

    /// @notice UMA liveness for assertions (independent from the pool's own
    ///         challenge period).
    uint64 public liveness;

    mapping(bytes32 assertionId => Assertion) public assertions;
    mapping(uint256 marketId => bytes32) public activeAssertion;

    event ResultAsserted(
        uint256 indexed marketId, uint8 indexed outcome, bytes32 assertionId, address asserter, uint256 bond
    );
    event AssertionResolved(uint256 indexed marketId, bytes32 assertionId, bool truthful, bool proposed);
    event AssertionDisputed(uint256 indexed marketId, bytes32 assertionId);
    event LivenessUpdated(uint64 liveness);

    error NotOO();
    error UnknownAssertion();
    error AssertionPending();
    error MarketNotReady();
    error InvalidOutcome();
    error InvalidParams();
    error ZeroAddress();

    constructor(IOptimisticOracleV3 oo_, GolazoPool pool_, address owner_, uint64 liveness_) Ownable(owner_) {
        if (address(oo_) == address(0) || address(pool_) == address(0)) revert ZeroAddress();
        oo = oo_;
        pool = pool_;
        currency = pool_.collateral();
        _setLiveness(liveness_);
    }

    /// @notice Assert the result of a market. Permissionless: the caller
    ///         funds the UMA bond (returned by UMA if the assertion holds;
    ///         lost if disputed and wrong). Requires prior USDC approval for
    ///         `oo.getMinimumBond(currency)`.
    function assertResult(uint256 marketId, uint8 outcome) external returns (bytes32 assertionId) {
        GolazoPool.Market memory m = pool.getMarket(marketId);
        if (m.state != GolazoPool.MarketState.Open) revert MarketNotReady();
        if (block.timestamp < m.earliestResolveTime) revert MarketNotReady();
        if (outcome >= m.outcomeCount) revert InvalidOutcome();
        if (activeAssertion[marketId] != bytes32(0)) revert AssertionPending();

        uint256 bond = oo.getMinimumBond(address(currency));
        currency.safeTransferFrom(msg.sender, address(this), bond);
        currency.forceApprove(address(oo), bond);

        bytes memory claim = abi.encodePacked(
            "Golazo market ",
            _toString(marketId),
            " (rules keccak256: 0x",
            _toHex(m.rulesHash),
            ") resolved to outcome index ",
            _toString(outcome),
            "."
        );
        assertionId = oo.assertTruth(
            claim,
            msg.sender, // asserter: gets the bond back on success
            address(this), // callback recipient
            address(0), // no escalation manager: disputes go to UMA's DVM
            liveness,
            currency,
            bond,
            oo.defaultIdentifier(),
            bytes32(0)
        );

        assertions[assertionId] = Assertion({marketId: marketId, outcome: outcome, exists: true});
        activeAssertion[marketId] = assertionId;
        emit ResultAsserted(marketId, outcome, assertionId, msg.sender, bond);
    }

    /// @notice UMA callback once the assertion settles (undisputed after
    ///         liveness, or decided by the DVM). Never reverts on pool state:
    ///         if the market was meanwhile voided/settled, UMA settlement
    ///         (and the asserter's bond return) must not be blocked.
    function assertionResolvedCallback(bytes32 assertionId, bool assertedTruthfully) external {
        if (msg.sender != address(oo)) revert NotOO();
        Assertion memory a = assertions[assertionId];
        if (!a.exists) revert UnknownAssertion();

        delete assertions[assertionId];
        delete activeAssertion[a.marketId]; // false result -> re-assertion open

        bool proposed;
        if (assertedTruthfully) {
            try pool.proposeResult(a.marketId, a.outcome) {
                proposed = true;
            } catch {}
        }
        emit AssertionResolved(a.marketId, assertionId, assertedTruthfully, proposed);
    }

    /// @notice UMA callback when someone disputes the assertion. The final
    ///         answer still arrives via assertionResolvedCallback after the
    ///         DVM vote; nothing to do here but surface it.
    function assertionDisputedCallback(bytes32 assertionId) external {
        if (msg.sender != address(oo)) revert NotOO();
        Assertion memory a = assertions[assertionId];
        if (!a.exists) revert UnknownAssertion();
        emit AssertionDisputed(a.marketId, assertionId);
    }

    function setLiveness(uint64 liveness_) external onlyOwner {
        _setLiveness(liveness_);
    }

    function _setLiveness(uint64 liveness_) internal {
        if (liveness_ < 10 minutes || liveness_ > 7 days) revert InvalidParams();
        liveness = liveness_;
        emit LivenessUpdated(liveness_);
    }

    function _toString(uint256 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits--;
            buffer[digits] = bytes1(uint8(48 + value % 10));
            value /= 10;
        }
        return string(buffer);
    }

    function _toHex(bytes32 data) internal pure returns (string memory) {
        bytes16 alphabet = "0123456789abcdef";
        bytes memory str = new bytes(64);
        for (uint256 i = 0; i < 32; i++) {
            str[i * 2] = alphabet[uint8(data[i] >> 4)];
            str[i * 2 + 1] = alphabet[uint8(data[i] & 0x0f)];
        }
        return string(str);
    }
}

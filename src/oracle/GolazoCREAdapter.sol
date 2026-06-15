// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable2Step, Ownable} from "openzeppelin-contracts/contracts/access/Ownable2Step.sol";
import {IERC165} from "openzeppelin-contracts/contracts/utils/introspection/IERC165.sol";
import {GolazoPool} from "../GolazoPool.sol";

/// @notice Receiver interface required by the Chainlink Runtime Environment
///         (CRE) KeystoneForwarder for onchain writes.
///         https://docs.chain.link/cre/guides/workflow/using-evm-client/onchain-write/building-consumer-contracts
interface IReceiver is IERC165 {
    function onReport(bytes calldata metadata, bytes calldata report) external;
}

/// @title GolazoCREAdapter — Chainlink CRE consumer that proposes results
/// @notice Bridges a Chainlink CRE workflow (which fetches FIFA World Cup
///         2026 match results from sports data APIs, reaches DON consensus
///         off-chain, and writes the outcome through the KeystoneForwarder)
///         into GolazoPool's optimistic resolution flow.
///
///         Defense in depth: the adapter only PROPOSES. Every result still
///         passes through GolazoPool's challenge period, dispute bond and
///         owner ruling before any funds move, so a faulty data source or
///         workflow cannot directly mis-settle a market.
///
///         Report payload expected from the workflow (ABI-encoded):
///
///             abi.encode(uint256 marketId, uint8 outcome)
///
///         Replay safety: proposeResult only succeeds while the market is
///         Open, so re-delivering the same report (or any second report for
///         the market) reverts harmlessly.
contract GolazoCREAdapter is Ownable2Step, IReceiver {
    /// @notice CRE KeystoneForwarder for this chain (see Chainlink's
    ///         Forwarder Directory). The only address allowed to deliver.
    address public immutable forwarder;
    GolazoPool public immutable pool;

    /// @notice Workflow owner (author) whose reports are accepted.
    address public expectedAuthor;
    /// @notice Optional pin to a single workflow ID; bytes32(0) = any
    ///         workflow from `expectedAuthor`.
    bytes32 public expectedWorkflowId;

    event ResultForwarded(uint256 indexed marketId, uint8 indexed outcome, bytes32 workflowId, address workflowOwner);
    event ExpectedAuthorUpdated(address author);
    event ExpectedWorkflowIdUpdated(bytes32 workflowId);

    error NotForwarder();
    error UnauthorizedWorkflow();
    error BadMetadata();
    error ZeroAddress();

    constructor(address forwarder_, GolazoPool pool_, address owner_, address expectedAuthor_) Ownable(owner_) {
        if (forwarder_ == address(0) || address(pool_) == address(0) || expectedAuthor_ == address(0)) {
            revert ZeroAddress();
        }
        forwarder = forwarder_;
        pool = pool_;
        expectedAuthor = expectedAuthor_;
    }

    /// @notice Called by the KeystoneForwarder after DON consensus.
    /// @param metadata Packed workflow identity: workflowId (32 bytes) |
    ///        workflowName (10 bytes) | workflowOwner (20 bytes), optionally
    ///        followed by a 2-byte reportId (production forwarder).
    /// @param report ABI-encoded (uint256 marketId, uint8 outcome).
    function onReport(bytes calldata metadata, bytes calldata report) external {
        if (msg.sender != forwarder) revert NotForwarder();

        (bytes32 workflowId, address workflowOwner) = _decodeMetadata(metadata);
        // Name alone is collision-prone (40 bits); owner is the real check.
        if (workflowOwner != expectedAuthor) revert UnauthorizedWorkflow();
        if (expectedWorkflowId != bytes32(0) && workflowId != expectedWorkflowId) revert UnauthorizedWorkflow();

        (uint256 marketId, uint8 outcome) = abi.decode(report, (uint256, uint8));
        pool.proposeResult(marketId, outcome);
        emit ResultForwarded(marketId, outcome, workflowId, workflowOwner);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IReceiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function setExpectedAuthor(address author) external onlyOwner {
        if (author == address(0)) revert ZeroAddress();
        expectedAuthor = author;
        emit ExpectedAuthorUpdated(author);
    }

    function setExpectedWorkflowId(bytes32 workflowId) external onlyOwner {
        expectedWorkflowId = workflowId;
        emit ExpectedWorkflowIdUpdated(workflowId);
    }

    /// @dev metadata layout (KeystoneForwarder): workflowId at [0:32],
    ///      workflowName at [32:42], workflowOwner at [42:62]; production
    ///      forwarders append a 2-byte reportId ([62:64]).
    function _decodeMetadata(bytes calldata metadata)
        internal
        pure
        returns (bytes32 workflowId, address workflowOwner)
    {
        if (metadata.length != 62 && metadata.length != 64) {
            revert BadMetadata();
        }
        workflowId = bytes32(metadata[0:32]);
        workflowOwner = address(bytes20(metadata[42:62]));
    }
}

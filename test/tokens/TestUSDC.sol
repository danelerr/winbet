// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "openzeppelin-contracts/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// @dev Local 6-decimal ERC20 with USDC semantics (including EIP-2612
///      permit, which native Arbitrum USDC supports), used only by the fast
///      unit/fuzz suite (real USDC cannot be minted on a local chain).
///      Integration against the canonical Arbitrum USDC lives in
///      test/fork/GolazoPoolFork.t.sol. Nothing in this file is ever deployed.
contract TestUSDC is ERC20Permit {
    constructor() ERC20("USD Coin", "USDC") ERC20Permit("USD Coin") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

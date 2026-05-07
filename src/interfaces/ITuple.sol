// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface ITuple {
    error InvalidAmount();
    error ETHTransferFailed();
    error InvalidDebtId();
    error InsufficientBalance();
    error SlippageExceeded(uint256 amountToMint, uint256 minAmountToMint);

    function deposit(uint256 minAmountToMint) external payable;
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {ITupleStabilizer} from "./interfaces/ITupleStabilizer.sol";
import {ITuple} from "./interfaces/ITuple.sol";

/// @title Tuple
/// @notice One side of a tuple — an ERC20 with built-in CDP semantics.
///         Deposit base asset (BNB) → mint Tuple tokens against single-sided
///         concentrated-liquidity collateral managed by the Stabilizer.
/// @dev    Ported 1:1 from Mirror Markets' Tuple.sol (Sourcify-verified).
contract Tuple is ERC20, ReentrancyGuard, ITuple {
    using EnumerableSet for EnumerableSet.UintSet;

    ITupleStabilizer public immutable STABILIZER;

    event PositionOpened(
        address indexed user,
        uint256 indexed debtId,
        uint256 debtAmount,
        uint256 collateralAmount,
        uint256 feeAmount,
        uint256 timestamp
    );

    event PositionClosed(
        address indexed user,
        uint256 indexed debtId,
        uint256 debtAmount,
        uint256 collateralAmount,
        uint256 timestamp
    );

    uint256 private _totalCollateralAmount;
    mapping(address => EnumerableSet.UintSet) private _debtIds;
    mapping(uint256 => ITupleStabilizer.DebtInfo) private _debts;
    uint256 private _nextDebtId = 1;

    constructor(string memory _name, string memory _symbol, uint256 _initialSupply)
        ERC20(_name, _symbol)
    {
        STABILIZER = ITupleStabilizer(msg.sender);
        _mint(msg.sender, _initialSupply);
    }

    function deposit(uint256 minAmountToMint) external payable nonReentrant {
        if (msg.value == 0) revert InvalidAmount();

        uint16 feePercentage = STABILIZER.getFeePercentage(address(this));
        uint256 fee = Math.ceilDiv(msg.value * feePercentage, 10000);
        uint256 amount = msg.value - fee;

        uint256 amountToMint = STABILIZER.getAmountToMint(address(this), amount);

        if (amountToMint == 0) revert InvalidAmount();
        if (amountToMint < minAmountToMint) revert SlippageExceeded(amountToMint, minAmountToMint);

        uint256 debtId = _nextDebtId++;
        uint256 positionTokenId =
            STABILIZER.addCollateral{value: amount}(amount, msg.sender, debtId);
        _totalCollateralAmount += amount;

        _debts[debtId] = ITupleStabilizer.DebtInfo({
            debtAmount: amountToMint,
            collateralAmount: amount,
            positionTokenId: positionTokenId,
            timestamp: block.timestamp
        });
        _debtIds[msg.sender].add(debtId);
        _mint(msg.sender, amountToMint);

        (bool ok,) = payable(STABILIZER.feeReceiver()).call{value: fee}("");
        if (!ok) revert ETHTransferFailed();

        emit PositionOpened(msg.sender, debtId, amountToMint, amount, fee, block.timestamp);
    }

    function totalCollateralAmount() external view returns (uint256) {
        return _totalCollateralAmount;
    }

    function getDebtIds(address user) external view returns (uint256[] memory ids) {
        uint256 n = _debtIds[user].length();
        ids = new uint256[](n);
        for (uint256 i = 0; i < n; i++) ids[i] = _debtIds[user].at(i);
    }

    function getDebtCount(address user) external view returns (uint256) {
        return _debtIds[user].length();
    }

    function getUserDebtAtIndex(address user, uint256 index) external view returns (uint256) {
        return _debtIds[user].at(index);
    }

    function getDebt(uint256 debtId) external view returns (ITupleStabilizer.DebtInfo memory) {
        return _debts[debtId];
    }

    function getDebts(address user)
        external
        view
        returns (uint256[] memory ids, ITupleStabilizer.DebtInfo[] memory debts)
    {
        uint256 n = _debtIds[user].length();
        ids = new uint256[](n);
        debts = new ITupleStabilizer.DebtInfo[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 id = _debtIds[user].at(i);
            ids[i] = id;
            debts[i] = _debts[id];
        }
    }

    function repay(uint256 debtId) external nonReentrant {
        if (!_debtIds[msg.sender].contains(debtId)) revert InvalidDebtId();

        ITupleStabilizer.DebtInfo memory debt = _debts[debtId];
        uint256 collateralToReturn = debt.collateralAmount;

        _burn(msg.sender, debt.debtAmount);
        _debtIds[msg.sender].remove(debtId);
        delete _debts[debtId];

        STABILIZER.removeCollateral(collateralToReturn, debt.positionTokenId, msg.sender);
        _totalCollateralAmount -= collateralToReturn;

        emit PositionClosed(msg.sender, debtId, debt.debtAmount, collateralToReturn, block.timestamp);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface ITupleStabilizer {
    event MaxCapacityUpdated(uint256 _maxCapacity);
    event TwapPeriodUpdated(uint32 twapPeriod);
    event FeeReceiverUpdated(address feeReceiver);

    error MaxCapacityExceeded(uint256 _maxCapacity);
    error InvalidTuple();
    error InvalidSqrtPriceX96();
    error InvalidAddress();
    error InvalidAmount();
    error TimepointsNotEnough();
    error InvalidTimeWindow();
    error InsufficientCollateral();
    error ETHTransferFailed();

    struct DebtInfo {
        uint256 debtAmount;
        uint256 collateralAmount;
        uint256 positionTokenId;
        uint256 timestamp;
    }

    function feeReceiver() external view returns (address);
    function getFeePercentage(address _tuple) external view returns (uint16);
    function getAmountToMint(address _tuple, uint256 _collateralAmount) external view returns (uint256);
    function getPrice(address _tuple) external view returns (uint256);
    function setTwapPeriod(uint32 _twapPeriod) external;
    function setFeeReceiver(address _feeReceiver) external;

    function addCollateral(uint256 _amount, address _borrower, uint256 _debtId)
        external
        payable
        returns (uint256 positionTokenId);

    function removeCollateral(uint256 _amount, uint256 _positionTokenId, address _borrower)
        external
        returns (bool);
}

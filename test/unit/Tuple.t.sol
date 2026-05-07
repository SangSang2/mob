// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Tuple} from "../../src/Tuple.sol";
import {ITupleStabilizer} from "../../src/interfaces/ITupleStabilizer.sol";
import {ITuple} from "../../src/interfaces/ITuple.sol";

contract MockStabilizer is ITupleStabilizer {
    address private _feeReceiver;
    uint16 public mintFeeBps = 200;
    /// @dev mint rate scaled by 1e18, e.g. 1000e18 means 1 BNB → 1000 TUPLE per 1 BNB
    uint256 public mintRate = 1000e18;
    mapping(uint256 => uint256) public lastDebtIdSeen;

    function setFeeReceiver(address _r) external override { _feeReceiver = _r; }
    function setTwapPeriod(uint32) external pure override {}
    function feeReceiver() external view override returns (address) { return _feeReceiver; }
    function getFeePercentage(address) external view override returns (uint16) { return mintFeeBps; }

    function getAmountToMint(address, uint256 amount) external view override returns (uint256) {
        return (amount * mintRate) / 1e18;
    }

    function getPrice(address) external view override returns (uint256) { return mintRate; }

    function addCollateral(uint256, address, uint256 debtId) external payable override returns (uint256) {
        lastDebtIdSeen[debtId] = msg.value;
        return debtId * 1000;
    }

    function removeCollateral(uint256, uint256, address borrower) external override returns (bool) {
        (bool ok,) = payable(borrower).call{value: address(this).balance}("");
        require(ok, "send-back-failed");
        return true;
    }

    receive() external payable {}
}

contract TupleTest is Test {
    Tuple internal tuple;
    MockStabilizer internal stab;
    address internal user = address(0xBEEF);
    address internal feeRecv = address(0xFEE);

    function setUp() public {
        stab = new MockStabilizer();
        stab.setFeeReceiver(feeRecv);
        vm.prank(address(stab));
        tuple = new Tuple("Tuple A", "TPA", 100_000_000e18);
        vm.deal(user, 100 ether);
    }

    function test_constructor_mintsInitialSupplyToStabilizer() public view {
        assertEq(tuple.balanceOf(address(stab)), 100_000_000e18);
        assertEq(address(tuple.STABILIZER()), address(stab));
    }

    function test_deposit_revertsOnZeroValue() public {
        vm.prank(user);
        vm.expectRevert(ITuple.InvalidAmount.selector);
        tuple.deposit{value: 0}(0);
    }

    function test_deposit_chargesFeeAndMintsCorrectAmount() public {
        // 1 BNB at fee 2% → fee = ceilDiv(1e18 * 200, 10000) = 0.02e18, net = 0.98e18
        // mintRate = 1000e18 → mint = 0.98e18 * 1000e18 / 1e18 = 980e18
        vm.prank(user);
        tuple.deposit{value: 1 ether}(0);
        assertEq(tuple.balanceOf(user), 980e18);
        assertEq(feeRecv.balance, 0.02 ether);
    }

    function test_deposit_revertsOnSlippage() public {
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(ITuple.SlippageExceeded.selector, 980e18, 1000e18));
        tuple.deposit{value: 1 ether}(1000e18);
    }

    function test_repay_burnsTokensAndReturnsCollateral() public {
        vm.prank(user);
        tuple.deposit{value: 1 ether}(0);

        uint256 debtId = 1;
        // Stabilizer needs liquid BNB to pay back. Fund it.
        vm.deal(address(stab), 0.98 ether);

        uint256 balBefore = user.balance;
        vm.prank(user);
        tuple.repay(debtId);

        assertEq(tuple.balanceOf(user), 0);
        assertEq(user.balance - balBefore, 0.98 ether);
    }

    function test_repay_revertsOnInvalidDebtId() public {
        vm.prank(user);
        vm.expectRevert(ITuple.InvalidDebtId.selector);
        tuple.repay(999);
    }

    function test_getDebts_returnsAllUserDebts() public {
        vm.startPrank(user);
        tuple.deposit{value: 1 ether}(0);
        tuple.deposit{value: 2 ether}(0);
        vm.stopPrank();

        (uint256[] memory ids, ITupleStabilizer.DebtInfo[] memory info) = tuple.getDebts(user);
        assertEq(ids.length, 2);
        assertEq(ids[0], 1);
        assertEq(ids[1], 2);
        assertEq(info[0].collateralAmount, 0.98 ether);
        assertEq(info[1].collateralAmount, 1.96 ether);
    }

    function test_repay_independentPositions() public {
        vm.startPrank(user);
        tuple.deposit{value: 1 ether}(0); // debtId=1
        tuple.deposit{value: 2 ether}(0); // debtId=2
        vm.stopPrank();

        // close only debtId=1; debtId=2 stays open
        vm.deal(address(stab), 0.98 ether);
        vm.prank(user);
        tuple.repay(1);

        (uint256[] memory ids,) = tuple.getDebts(user);
        assertEq(ids.length, 1);
        assertEq(ids[0], 2);
    }
}

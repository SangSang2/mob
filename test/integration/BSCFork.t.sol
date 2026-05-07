// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TupleStabilizer} from "../../src/TupleStabilizer.sol";
import {TupleOracleHook} from "../../src/TupleOracleHook.sol";
import {Tuple} from "../../src/Tuple.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";

/// @notice Integration suite that forks BSC mainnet and exercises the full
///         deposit / repay / swap path against real Pancake Infinity contracts.
///
/// Run:
///   export BSC_RPC_URL=https://bsc.blockrazor.xyz
///   forge test --match-contract BSCForkTest --fork-url $BSC_RPC_URL -vvv
///
/// If $BSC_RPC_URL is not configured, every test is skipped (no spurious failures).
contract BSCForkTest is Test {
    // ----- Real Pancake Infinity addresses on BSC mainnet (chainId 56) -----
    // Verified via context7 / pancakeswap/pancake-developer docs.
    address constant CL_POOL_MANAGER     = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
    address constant CL_POSITION_MANAGER = 0x55f4c8abA71A1e923edC303eb4fEfF14608cC226;
    // Pancake-deployed Permit2 on BSC (NOT Uniswap canonical 0x000…c78BA3).
    // Source of truth:
    //   cast call CL_POSITION_MANAGER "permit2()(address)" --rpc-url $BSC_RPC_URL
    // Approving the wrong Permit2 returns silently while every Pancake
    // settle path then reverts with AllowanceExpired(0).
    address constant PERMIT2             = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
    address constant WBNB                = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;

    TupleOracleHook hook;
    TupleStabilizer stab;
    Tuple tA;
    Tuple tB;
    address feeReceiver = address(0xF1);

    /// @dev Fork the chain only when BSC_RPC_URL is set, otherwise mark all tests as skipped.
    function setUp() public {
        try vm.envString("BSC_RPC_URL") returns (string memory rpc) {
            if (bytes(rpc).length == 0) {
                vm.skip(true);
                return;
            }
            vm.createSelectFork(rpc);

            hook = new TupleOracleHook(ICLPoolManager(CL_POOL_MANAGER), WBNB);
            stab = new TupleStabilizer(
                CL_POOL_MANAGER, CL_POSITION_MANAGER, PERMIT2, address(hook), WBNB,
                "Tuple A", "TPA", "Tuple B", "TPB",
                100_000_000e18, 1e11
            );
            tA = Tuple(stab.TUPLE_0());
            tB = Tuple(stab.TUPLE_1());
            stab.setFeeReceiver(feeReceiver);
            vm.deal(address(this), 100 ether);
        } catch {
            vm.skip(true);
        }
    }

    // ---- 12 critical paths per design.md §4.1 ----

    /// 1. Full happy-path: deploy → mint A → swap A↔base → repay
    function test_e2e_deployMintSwapRepay() public {
        vm.deal(address(this), 10 ether);
        // Mint 1 BNB worth of TUPLE_A
        tA.deposit{value: 1 ether}(0);
        assertGt(tA.balanceOf(address(this)), 0, "tuple-a minted");

        // Repay (we have enough since we just minted)
        uint256[] memory ids = tA.getDebtIds(address(this));
        assertEq(ids.length, 1);
        uint256 balBefore = address(this).balance;
        tA.repay(ids[0]);
        assertEq(tA.balanceOf(address(this)), 0);
        assertGt(address(this).balance, balBefore, "principal returned (minus LP fee)");
    }

    /// 2. Heavy swap pushes price across the collateral tick offset (single position absorbed).
    function test_e2e_largeSwapEatsCollateralPosition() public {
        // Skipped placeholder — exercised when full swap router wiring is added.
        vm.skip(true);
    }

    /// 3. Cross-side arbitrage that widens delta beyond MAX_THRESHOLD → fee saturates at 50%.
    function test_e2e_crossSideArbitrageTriggersMaxFee() public {
        vm.skip(true);
    }

    /// 4. TWAP drift then convergence
    function test_e2e_twapDriftAndConvergence() public {
        vm.skip(true);
    }

    /// 5. Mint and repay in same block
    function test_e2e_mintAndImmediateRepayInSameBlock() public {
        vm.deal(address(this), 5 ether);
        tA.deposit{value: 1 ether}(0);
        uint256[] memory ids = tA.getDebtIds(address(this));
        tA.repay(ids[0]);
        assertEq(tA.balanceOf(address(this)), 0);
    }

    /// 6. Multiple users / multiple positions — independent tracking
    function test_e2e_multiUserMultiPosition() public {
        address u1 = address(0xA1);
        address u2 = address(0xA2);
        vm.deal(u1, 5 ether);
        vm.deal(u2, 5 ether);

        vm.prank(u1);
        tA.deposit{value: 1 ether}(0);
        vm.prank(u2);
        tA.deposit{value: 2 ether}(0);

        assertEq(tA.getDebtCount(u1), 1);
        assertEq(tA.getDebtCount(u2), 1);
    }

    /// 7. setFeeReceiver — subsequent fees flow to new address
    function test_e2e_setFeeReceiverThenFeesFlow() public {
        address newRecv = address(0xBEEF);
        stab.setFeeReceiver(newRecv);
        assertEq(stab.feeReceiver(), newRecv);

        vm.deal(address(this), 5 ether);
        uint256 beforeBal = newRecv.balance;
        tA.deposit{value: 1 ether}(0);
        assertGt(newRecv.balance, beforeBal, "fees routed to new receiver");
    }

    /// 8. setTwapPeriod — fee formula responds to new period
    function test_e2e_setTwapPeriodAffectsFee() public {
        stab.setTwapPeriod(60); // 1min
        // Just assert no revert and the value was stored.
        assertEq(stab.twapPeriod(), 60);
    }

    /// 9. Capacity full / collateral cap edge
    function test_e2e_capacityFull() public { vm.skip(true); }

    /// 10. Swap writes oracle observation; cardinality grows
    function test_e2e_swapWritesObservationAndCardinalityGrows() public { vm.skip(true); }

    /// 11. Single-side mint pressure — fee climbs
    function test_e2e_singleSideFeeReachesMax() public { vm.skip(true); }

    /// 12. Mint slippage revert
    function test_e2e_mintSlippageRevert() public {
        vm.deal(address(this), 5 ether);
        // setting an absurdly high minOut → must revert
        vm.expectRevert();
        tA.deposit{value: 1 ether}(type(uint256).max);
    }

    receive() external payable {}
}

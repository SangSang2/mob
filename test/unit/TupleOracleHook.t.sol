// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TupleOracleHook} from "../../src/TupleOracleHook.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {LPFeeLibrary} from "infinity-core/src/libraries/LPFeeLibrary.sol";

/// @dev Minimal mock that satisfies CLBaseHook constructor's `poolManager.vault()` call.
contract MockPoolManagerWithVault {
    function vault() external pure returns (address) { return address(0); }
}

contract TupleOracleHookConstructTest is Test {
    TupleOracleHook internal hook;
    address internal wbnb = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;

    function setUp() public {
        MockPoolManagerWithVault mock = new MockPoolManagerWithVault();
        hook = new TupleOracleHook(ICLPoolManager(address(mock)), wbnb);
    }

    function test_constants() public view {
        assertEq(hook.LP_FEE(), 10_000);
        assertEq(hook.MAX_CARDINALITY(), 256);
        assertEq(hook.MAX_RANGE_COUNT(), 480);
        assertEq(hook.WRAPPED_NATIVE(), wbnb);
        assertEq(hook.DEBT_LIQUIDITY_MAGIC(), keccak256("TUPLE_DEBT_LIQUIDITY"));
    }

    /// @dev Asserts that the bitmap matches:
    ///   afterInitialize + before/after AddLiquidity + before/after RemoveLiquidity
    ///   + before/after Swap + beforeSwapReturnDelta + afterSwapReturnDelta
    /// Offsets per ICLHooks.sol: AFTER_INIT=1, BAL=2, AAL=3, BRL=4, ARL=5, BS=6, AS=7,
    ///                          BSRD=10, ASRD=11
    function test_hooksRegistrationBitmap_matches() public view {
        uint16 expected = uint16(
            (1 << 1)  // afterInitialize
            | (1 << 2) // beforeAddLiquidity
            | (1 << 3) // afterAddLiquidity
            | (1 << 4) // beforeRemoveLiquidity
            | (1 << 5) // afterRemoveLiquidity
            | (1 << 6) // beforeSwap
            | (1 << 7) // afterSwap
            | (1 << 10) // beforeSwapReturnsDelta
            | (1 << 11) // afterSwapReturnsDelta
        );
        assertEq(hook.getHooksRegistrationBitmap(), expected);
    }

    function test_lpFeeOverrideValue() public pure {
        // What beforeSwap returns for the dynamic LP fee
        uint24 v = uint24(10_000) | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(v, 10_000 | 0x400000);
    }
}

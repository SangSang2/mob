// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../../src/libraries/Oracle.sol";

/// @dev wrapper to expose library on storage Observation array
contract OracleHarness {
    Oracle.Observation[256] public observations;

    function initialize(uint32 time) external returns (uint16, uint16) {
        return Oracle.initialize(observations, time);
    }

    function write(uint16 index, uint32 ts, int24 tick, uint128 liquidity, uint16 c, uint16 cn)
        external
        returns (uint16, uint16)
    {
        return Oracle.write(observations, index, ts, tick, liquidity, c, cn);
    }

    function grow(uint16 current, uint16 next) external returns (uint16) {
        return Oracle.grow(observations, current, next);
    }

    function observe(uint32 time, uint32[] calldata secondsAgos, int24 tick, uint16 index, uint128 liquidity, uint16 cardinality)
        external
        view
        returns (int48[] memory, uint144[] memory)
    {
        return Oracle.observe(observations, time, secondsAgos, tick, index, liquidity, cardinality);
    }

    function read(uint16 i) external view returns (Oracle.Observation memory) {
        return observations[i];
    }
}

contract OracleTest is Test {
    OracleHarness internal h;

    function setUp() public {
        h = new OracleHarness();
    }

    function test_initialize_setsFirstObservation() public {
        (uint16 c, uint16 cn) = h.initialize(uint32(block.timestamp));
        assertEq(c, 1);
        assertEq(cn, 1);
        Oracle.Observation memory o = h.read(0);
        assertEq(o.blockTimestamp, uint32(block.timestamp));
        assertTrue(o.initialized);
    }

    function test_grow_increasesCardinalityNext() public {
        h.initialize(uint32(block.timestamp));
        uint16 newNext = h.grow(1, 16);
        assertEq(newNext, 16);
        // pre-init slots set blockTimestamp=1 sentinel
        for (uint16 i = 1; i < 16; i++) {
            assertEq(h.read(i).blockTimestamp, 1);
        }
    }

    function test_grow_doesNothingIfShrinking() public {
        h.initialize(uint32(block.timestamp));
        h.grow(1, 16);
        uint16 same = h.grow(16, 8);
        assertEq(same, 16);
    }

    function test_write_advancesIndexAndCardinality() public {
        uint32 t0 = uint32(block.timestamp);
        h.initialize(t0);
        h.grow(1, 4);
        uint32 t1 = t0 + 60;
        vm.warp(t1);
        (uint16 ni, uint16 nc) = h.write(0, t1, int24(100), 1e18, 1, 4);
        assertEq(ni, 1);
        assertEq(nc, 4);
        Oracle.Observation memory o = h.read(1);
        assertEq(o.blockTimestamp, t1);
        assertEq(int256(o.tickCumulative), 6000);
    }

    function test_write_skipIfSameBlock() public {
        uint32 t0 = uint32(block.timestamp);
        h.initialize(t0);
        (uint16 ni, uint16 nc) = h.write(0, t0, int24(100), 1e18, 1, 1);
        assertEq(ni, 0);
        assertEq(nc, 1);
    }

    function test_observe_zeroSecondsAgo_extrapolatesCurrent() public {
        uint32 t0 = uint32(block.timestamp);
        h.initialize(t0);
        uint32 t1 = t0 + 120;
        vm.warp(t1);
        uint32[] memory ago = new uint32[](1);
        ago[0] = 0;
        (int48[] memory tcs,) = h.observe(t1, ago, int24(100), 0, 1e18, 1);
        assertEq(tcs.length, 1);
        assertEq(int256(tcs[0]), 12000);
    }

    function test_observe_pastWindow_returnsInterpolatedTwap() public {
        uint32 t0 = uint32(block.timestamp);
        h.initialize(t0);
        h.grow(1, 4);

        uint32 t1 = t0 + 60;
        vm.warp(t1);
        h.write(0, t1, int24(100), 1e18, 1, 4);

        uint32 t2 = t1 + 60;
        vm.warp(t2);

        uint32[] memory ago = new uint32[](2);
        ago[0] = 60; ago[1] = 0;
        (int48[] memory tcs,) = h.observe(t2, ago, int24(100), 1, 1e18, 2);
        assertEq(tcs.length, 2);
        assertEq(int256(tcs[1]) - int256(tcs[0]), 6000);
    }
}

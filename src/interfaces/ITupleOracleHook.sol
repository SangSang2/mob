// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "infinity-core/src/types/PoolKey.sol";

interface ITupleOracleHook {
    struct LiquidityBookRange {
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    struct LiquidityBookTokenRange {
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 amount0;
        uint256 amount1;
    }

    function observe(PoolKey calldata key, uint32[] calldata secondsAgos)
        external
        view
        returns (int48[] memory tickCumulatives, uint144[] memory secondsPerLiquidityCumulativeX128s);

    function getAverageLiquidity(PoolKey calldata key, uint32 secondsAgo) external view returns (uint128);

    function getLiquidityBook(PoolKey calldata key, int24 fromTick, uint16 rangeCount)
        external
        view
        returns (LiquidityBookRange[] memory);

    function getLiquidityBookTokenAmounts(PoolKey calldata key, int24 fromTick, uint16 rangeCount)
        external
        view
        returns (LiquidityBookTokenRange[] memory);

    function increaseCardinalityNext(PoolKey calldata key, uint16 cardinalityNext)
        external
        returns (uint16 cardinalityNextOld, uint16 cardinalityNextNew);

    function getHooksRegistrationBitmap() external view returns (uint16);
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CLBaseHook} from "infinity-hooks-template/src/pool-cl/CLBaseHook.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "infinity-core/src/types/PoolId.sol";
import {LPFeeLibrary} from "infinity-core/src/libraries/LPFeeLibrary.sol";
import {IHooks} from "infinity-core/src/interfaces/IHooks.sol";
import {BalanceDelta} from "infinity-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "infinity-core/src/types/BeforeSwapDelta.sol";
import {CLPoolParametersHelper} from "infinity-core/src/pool-cl/libraries/CLPoolParametersHelper.sol";
import {LiquidityAmounts} from "infinity-periphery/src/pool-cl/libraries/LiquidityAmounts.sol";
import {TickMath} from "infinity-core/src/pool-cl/libraries/TickMath.sol";

import {Oracle} from "./libraries/Oracle.sol";
import {ITupleOracleHook} from "./interfaces/ITupleOracleHook.sol";

/// @title TupleOracleHook
/// @notice PancakeSwap Infinity CL hook providing:
///         (1) V3-style oracle (TWAP / TWAL) for both Tuple/WBNB pools.
///         (2) "Debt liquidity book" — bookkeeping of LP positions tagged with
///             DEBT_LIQUIDITY_MAGIC by TupleStabilizer.addCollateral, so the
///             frontend can render cross-side collateral curves.
///         (3) Dynamic LP fee override: every swap pays exactly LP_FEE (1%)
///             regardless of the pool's stored static fee.
/// @dev    Behaviorally equivalent to Mirror's on-chain OracleHook
///         (0xC545A771...5Fcc) per the bytecode-level reverse engineering in
///         docs/superpowers/specs/2026-05-06-mirror-of-bsc-design.md §2.
contract TupleOracleHook is CLBaseHook, ITupleOracleHook {
    using PoolIdLibrary for PoolKey;
    using CLPoolParametersHelper for bytes32;

    // ---------- Public constants ----------
    uint24  public constant LP_FEE = 10_000;          // 1% in V4 fee unit (hundredth of bip)
    uint16  public constant MAX_CARDINALITY = 256;
    uint16  public constant MAX_RANGE_COUNT = 480;
    bytes32 public constant DEBT_LIQUIDITY_MAGIC = keccak256("TUPLE_DEBT_LIQUIDITY");

    address public immutable WRAPPED_NATIVE;

    // ---------- Errors ----------
    error InvalidTimeWindow();
    error CardinalityTooLarge();
    error RangeCountTooLarge();
    error PoolNotInitialized();

    // ---------- State ----------
    struct State {
        uint16 index;
        uint16 cardinality;
        uint16 cardinalityNext;
        uint128 liquidity;
        Oracle.Observation[256] observations;
    }

    struct DebtBucket {
        uint128 liquidity;
        uint256 amount0; // tracked at deposit time, informational
        uint256 amount1;
    }

    mapping(PoolId => State) internal _states;
    mapping(PoolId => mapping(int24 => mapping(int24 => DebtBucket))) internal _debtBuckets;

    constructor(ICLPoolManager _poolManager, address _wNative) CLBaseHook(_poolManager) {
        WRAPPED_NATIVE = _wNative;
    }

    // ---------- Hook permission bitmap ----------
    function getHooksRegistrationBitmap() external pure override(IHooks, ITupleOracleHook) returns (uint16) {
        return _hooksRegistrationBitmapFrom(
            Permissions({
                beforeInitialize: false,
                afterInitialize: true,
                beforeAddLiquidity: true,
                afterAddLiquidity: true,
                beforeRemoveLiquidity: true,
                afterRemoveLiquidity: true,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    // ---------- IHooks (CL) callbacks ----------

    function _afterInitialize(address, PoolKey calldata key, uint160, int24)
        internal
        override
        returns (bytes4)
    {
        State storage s = _states[key.toId()];
        (s.cardinality, s.cardinalityNext) = Oracle.initialize(s.observations, uint32(block.timestamp));
        s.index = 0;
        return this.afterInitialize.selector;
    }

    function _beforeAddLiquidity(
        address,
        PoolKey calldata key,
        ICLPoolManager.ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        _writeObservation(key);
        if (_isDebtMagic(hookData) && params.liquidityDelta > 0) {
            DebtBucket storage b = _debtBuckets[key.toId()][params.tickLower][params.tickUpper];
            b.liquidity += uint128(uint256(params.liquidityDelta));
        }
        return this.beforeAddLiquidity.selector;
    }

    function _afterAddLiquidity(
        address,
        PoolKey calldata,
        ICLPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function _beforeRemoveLiquidity(
        address,
        PoolKey calldata key,
        ICLPoolManager.ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        _writeObservation(key);
        if (_isDebtMagic(hookData) && params.liquidityDelta < 0) {
            DebtBucket storage b = _debtBuckets[key.toId()][params.tickLower][params.tickUpper];
            uint128 dec = uint128(uint256(-params.liquidityDelta));
            b.liquidity = b.liquidity > dec ? b.liquidity - dec : 0;
        }
        return this.beforeRemoveLiquidity.selector;
    }

    function _afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ICLPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    function _beforeSwap(
        address,
        PoolKey calldata key,
        ICLPoolManager.SwapParams calldata,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        _writeObservation(key);
        return (
            this.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            LP_FEE | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }

    function _afterSwap(
        address,
        PoolKey calldata,
        ICLPoolManager.SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        return (this.afterSwap.selector, int128(0));
    }

    // ---------- ITupleOracleHook views ----------

    function observe(PoolKey calldata key, uint32[] calldata secondsAgos)
        external
        view
        override
        returns (int48[] memory tickCumulatives, uint144[] memory secondsPerLiquidityCumulativeX128s)
    {
        State storage s = _states[key.toId()];
        if (s.cardinality == 0) revert PoolNotInitialized();
        (, int24 currentTick,,) = poolManager.getSlot0(key.toId());
        return Oracle.observe(
            s.observations,
            uint32(block.timestamp),
            secondsAgos,
            currentTick,
            s.index,
            s.liquidity,
            s.cardinality
        );
    }

    function getAverageLiquidity(PoolKey calldata key, uint32 secondsAgo)
        external
        view
        override
        returns (uint128)
    {
        if (secondsAgo == 0) revert InvalidTimeWindow();
        State storage s = _states[key.toId()];
        if (s.cardinality == 0) revert PoolNotInitialized();

        uint32[] memory ago = new uint32[](2);
        ago[0] = secondsAgo;
        ago[1] = 0;

        (, int24 currentTick,,) = poolManager.getSlot0(key.toId());
        (, uint144[] memory spls) = Oracle.observe(
            s.observations,
            uint32(block.timestamp),
            ago,
            currentTick,
            s.index,
            s.liquidity,
            s.cardinality
        );
        uint144 spld = spls[1] - spls[0];
        if (spld == 0) return 0;
        return uint128((uint256(secondsAgo) << 128) / uint256(spld));
    }

    function increaseCardinalityNext(PoolKey calldata key, uint16 cardinalityNext)
        external
        override
        returns (uint16 cardinalityNextOld, uint16 cardinalityNextNew)
    {
        if (cardinalityNext > MAX_CARDINALITY) revert CardinalityTooLarge();
        State storage s = _states[key.toId()];
        if (s.cardinality == 0) revert PoolNotInitialized();

        cardinalityNextOld = s.cardinalityNext;
        cardinalityNextNew = Oracle.grow(s.observations, cardinalityNextOld, cardinalityNext);
        s.cardinalityNext = cardinalityNextNew;
    }

    function getLiquidityBook(PoolKey calldata key, int24 fromTick, uint16 rangeCount)
        external
        view
        override
        returns (LiquidityBookRange[] memory ranges)
    {
        if (rangeCount > MAX_RANGE_COUNT) revert RangeCountTooLarge();

        int24 ts = key.parameters.getTickSpacing();
        require(ts > 0, "tickSpacing=0");

        ranges = new LiquidityBookRange[](rangeCount);
        // anchor a centered window around fromTick
        int24 lowerEdge = _alignDown(fromTick, ts) - int24(uint24(rangeCount / 2)) * ts;
        for (uint16 i = 0; i < rangeCount; i++) {
            int24 a = lowerEdge + int24(uint24(i)) * ts;
            int24 b = a + ts;
            ranges[i] = LiquidityBookRange({
                tickLower: a,
                tickUpper: b,
                liquidity: poolManager.getLiquidity(key.toId(), address(this), a, b, bytes32(0))
            });
        }
    }

    function getLiquidityBookTokenAmounts(PoolKey calldata key, int24 fromTick, uint16 rangeCount)
        external
        view
        override
        returns (LiquidityBookTokenRange[] memory out)
    {
        LiquidityBookRange[] memory base = this.getLiquidityBook(key, fromTick, rangeCount);
        (uint160 sqrtP,,,) = poolManager.getSlot0(key.toId());

        out = new LiquidityBookTokenRange[](base.length);
        for (uint16 i = 0; i < base.length; i++) {
            (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtP,
                TickMath.getSqrtRatioAtTick(base[i].tickLower),
                TickMath.getSqrtRatioAtTick(base[i].tickUpper),
                base[i].liquidity
            );
            out[i] = LiquidityBookTokenRange({
                tickLower: base[i].tickLower,
                tickUpper: base[i].tickUpper,
                liquidity: base[i].liquidity,
                amount0: a0,
                amount1: a1
            });
        }
    }

    /// @notice Public read of the debt-LP bucket aggregated by tick range.
    function getDebtBucket(PoolId poolId, int24 tickLower, int24 tickUpper)
        external
        view
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        DebtBucket storage b = _debtBuckets[poolId][tickLower][tickUpper];
        return (b.liquidity, b.amount0, b.amount1);
    }

    /// @notice Public read of the oracle state (excluding the obs ring buffer).
    function getOracleState(PoolKey calldata key)
        external
        view
        returns (uint16 index, uint16 cardinality, uint16 cardinalityNext, uint128 liquidity)
    {
        State storage s = _states[key.toId()];
        return (s.index, s.cardinality, s.cardinalityNext, s.liquidity);
    }

    // ---------- Internals ----------

    function _writeObservation(PoolKey calldata key) internal {
        State storage s = _states[key.toId()];
        if (s.cardinality == 0) return; // pool not yet initialized

        (, int24 currentTick,,) = poolManager.getSlot0(key.toId());
        uint128 liquidity = poolManager.getLiquidity(key.toId());

        (uint16 newIndex, uint16 newCardinality) = Oracle.write(
            s.observations,
            s.index,
            uint32(block.timestamp),
            currentTick,
            liquidity,
            s.cardinality,
            s.cardinalityNext
        );
        s.index = newIndex;
        s.cardinality = newCardinality;
        s.liquidity = liquidity;
    }

    function _isDebtMagic(bytes calldata hookData) internal pure returns (bool) {
        if (hookData.length < 4) return false;
        bytes4 first4 = bytes4(hookData[0:4]);
        return first4 == bytes4(DEBT_LIQUIDITY_MAGIC);
    }

    function _alignDown(int24 tick, int24 spacing) private pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && tick % spacing != 0) compressed--;
        return compressed * spacing;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";

import {Currency} from "infinity-core/src/types/Currency.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "infinity-core/src/types/PoolId.sol";
import {IHooks} from "infinity-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "infinity-core/src/interfaces/IPoolManager.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {TickMath} from "infinity-core/src/pool-cl/libraries/TickMath.sol";
import {LPFeeLibrary} from "infinity-core/src/libraries/LPFeeLibrary.sol";
import {CLPoolParametersHelper} from "infinity-core/src/pool-cl/libraries/CLPoolParametersHelper.sol";

import {ICLPositionManager} from "infinity-periphery/src/pool-cl/interfaces/ICLPositionManager.sol";
import {Actions} from "infinity-periphery/src/libraries/Actions.sol";
import {Planner, Plan} from "infinity-periphery/src/libraries/Planner.sol";
import {LiquidityAmounts} from "infinity-periphery/src/pool-cl/libraries/LiquidityAmounts.sol";

import {IERC20} from "./interfaces/IERC20.sol";
import {ITupleStabilizer} from "./interfaces/ITupleStabilizer.sol";
import {ITupleOracleHook} from "./interfaces/ITupleOracleHook.sol";
import {Tuple} from "./Tuple.sol";

interface IWETH9 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title TupleStabilizer
/// @notice Coordinator contract for a single tuple market on PancakeSwap Infinity (BSC).
///         Deploys two Tuple ERC20 sides + creates two CL pools + seeds LP +
///         exposes deposit-collateral-as-LP semantics + dynamic fee formula.
/// @dev    Logic ported 1:1 from Mirror Markets' TupleStabilizer.sol (Sourcify-verified
///         at 0xb857118d... on Base). All Uniswap V4 imports replaced with PancakeSwap
///         Infinity equivalents; PoolKey gains a `poolManager` field; pool params
///         encode tickSpacing via CLPoolParametersHelper.
contract TupleStabilizer is ITupleStabilizer, Ownable, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using Planner for Plan;
    using CLPoolParametersHelper for bytes32;

    // ---------- Constants (mirror parity) ----------
    uint256 internal constant FIXED_POINT_SCALE = 1e18;
    uint256 internal constant Q96 = uint256(1) << 96;

    int24 public constant TICK_SPACING = 60;
    uint16 internal constant INITIAL_ORACLE_CARDINALITY = 64;

    uint16 public constant BASE_FEE = 200;            // 2.00%
    uint16 public constant MAX_COMPONENT_FEE = 5000;  // 50.00%
    uint16 public constant MAX_FEE = 10000;           // 100.00%
    bytes4 public constant DEBT_LIQUIDITY_MAGIC = bytes4(keccak256("TUPLE_DEBT_LIQUIDITY"));

    uint256 public constant PRICE_BASE_THRESHOLD = 500;
    uint256 public constant PRICE_MAX_THRESHOLD = 5000;
    int24 public constant COLLATERAL_RANGE_TICK_OFFSET = 2_220;

    // ---------- Immutables ----------
    ICLPoolManager public immutable POOL_MANAGER;
    ICLPositionManager public immutable POSITION_MANAGER;
    address public immutable PERMIT2;
    address public immutable ORACLE_HOOK;
    address public immutable WNATIVE;
    address public immutable TUPLE_0;
    address public immutable TUPLE_1;

    // ---------- Owner-mutable ----------
    uint32 public twapPeriod;
    address private _feeReceiver;

    // ---------- Storage ----------
    mapping(address => uint256) public totalCollateral;
    mapping(address => bytes32) public tuplePoolId;

    modifier onlyTuple() {
        if (msg.sender != TUPLE_0 && msg.sender != TUPLE_1) revert InvalidTuple();
        _;
    }

    constructor(
        address _poolManager,
        address _positionManager,
        address _permit2,
        address _oracleHook,
        address _wNative,
        string memory _nameT0,
        string memory _symbolT0,
        string memory _nameT1,
        string memory _symbolT1,
        uint256 _initialSupply,
        uint256 _initialPrice
    ) Ownable(msg.sender) {
        if (
            _poolManager == address(0) || _positionManager == address(0) || _permit2 == address(0)
                || _oracleHook == address(0) || _wNative == address(0)
        ) revert InvalidAddress();

        POOL_MANAGER = ICLPoolManager(_poolManager);
        POSITION_MANAGER = ICLPositionManager(_positionManager);
        PERMIT2 = _permit2;
        ORACLE_HOOK = _oracleHook;
        WNATIVE = _wNative;

        twapPeriod = 10 minutes;
        _feeReceiver = msg.sender;

        TUPLE_0 = address(new Tuple(_nameT0, _symbolT0, _initialSupply));
        TUPLE_1 = address(new Tuple(_nameT1, _symbolT1, _initialSupply));

        _approvePositionManagerSpender(TUPLE_0);
        _approvePositionManagerSpender(TUPLE_1);
        _approvePositionManagerSpender(WNATIVE);

        _createTuplePool(TUPLE_0, _initialPrice);
        _createTuplePool(TUPLE_1, _initialPrice);

        _seedLiquidity(TUPLE_0, _initialSupply);
        _seedLiquidity(TUPLE_1, _initialSupply);
    }

    receive() external payable {}

    // ---------- Owner controls ----------

    function setTwapPeriod(uint32 _twapPeriod) external onlyOwner {
        twapPeriod = _twapPeriod;
        emit TwapPeriodUpdated(_twapPeriod);
    }

    function setFeeReceiver(address feeReceiver_) external onlyOwner {
        if (feeReceiver_ == address(0)) revert InvalidAddress();
        _feeReceiver = feeReceiver_;
        emit FeeReceiverUpdated(feeReceiver_);
    }

    function feeReceiver() external view returns (address) { return _feeReceiver; }

    // ---------- CDP collateral interface (Tuple-only) ----------

    function addCollateral(uint256 _amount, address _borrower, uint256 _debtId)
        external
        payable
        nonReentrant
        onlyTuple
        returns (uint256 positionTokenId)
    {
        if (msg.value != _amount) revert InvalidAmount();

        totalCollateral[msg.sender] += _amount;
        IWETH9(WNATIVE).deposit{value: _amount}();
        positionTokenId = _mintCollateralPosition(msg.sender, _amount, _borrower, _debtId);
    }

    function removeCollateral(uint256 amount, uint256 positionTokenId, address borrower)
        external
        nonReentrant
        onlyTuple
        returns (bool)
    {
        uint256 currentTotal = totalCollateral[msg.sender];
        if (amount > currentTotal) revert InsufficientCollateral();

        totalCollateral[msg.sender] = currentTotal - amount;
        _burnCollateralPosition(msg.sender, positionTokenId, borrower);
        return true;
    }

    // ---------- Public views: fee + price ----------

    function getFeePercentage(address _tuple) external view returns (uint16) {
        return _getTotalFee(_tuple);
    }

    function getAmountToMint(address _tuple, uint256 _collateralAmount) external view returns (uint256) {
        uint256 price = getPrice(_tuple);
        return Math.mulDiv(_collateralAmount, price, FIXED_POINT_SCALE);
    }

    function getPrice(address _tuple) public view returns (uint256) {
        uint32[] memory secondsAgo = new uint32[](2);
        secondsAgo[0] = twapPeriod;
        secondsAgo[1] = 0;
        return _getTwap(_tuple, secondsAgo);
    }

    function getPriceDeltaBps() external view returns (int256) {
        return _priceDelta();
    }

    // ---------- Fee math ----------

    function _getTotalFee(address token) internal view returns (uint16) {
        uint16 priceFee = _getPriceBasedFee(token);
        return priceFee > MAX_FEE ? MAX_FEE : priceFee;
    }

    function _getPriceBasedFee(address token) internal view returns (uint16) {
        int256 delta = _priceDelta();
        if (delta == 0) return BASE_FEE;

        // The MORE EXPENSIVE side (positive delta on token0 means tuple0 priced higher).
        // We make minting the cheaper side more expensive.
        bool isHigherPriceToken = (token == TUPLE_0 && delta < 0) || (token == TUPLE_1 && delta > 0);
        if (isHigherPriceToken) return BASE_FEE;

        return _scaleFee(_abs(delta), PRICE_BASE_THRESHOLD, PRICE_MAX_THRESHOLD);
    }

    function _priceDelta() internal view returns (int256) {
        uint32[] memory secondsAgo = new uint32[](2);
        secondsAgo[0] = twapPeriod;
        secondsAgo[1] = 0;

        uint256 priceTuple0 = _getTwap(TUPLE_0, secondsAgo);
        uint256 priceTuple1 = _getTwap(TUPLE_1, secondsAgo);
        return _computePriceDeltaBps(priceTuple0, priceTuple1);
    }

    function _computePriceDeltaBps(uint256 p0, uint256 p1) internal pure returns (int256) {
        if (p0 == p1) return 0;
        uint256 avg = Math.ceilDiv(p0 + p1, 2);
        if (p0 > p1) {
            return int256(Math.mulDiv(p0 - p1, 10000, avg));
        }
        return -int256(Math.mulDiv(p1 - p0, 10000, avg));
    }

    function _getTwap(address _tuple, uint32[] memory secondsAgo) internal view returns (uint256) {
        PoolKey memory key = _getPoolKey(_tuple);
        bool isTupleToken0 = _tuple < WNATIVE;

        (int48[] memory tickCumulatives,) = ITupleOracleHook(ORACLE_HOOK).observe(key, secondsAgo);
        if (tickCumulatives.length < 2) revert TimepointsNotEnough();

        int24 mean = _calculateArithmeticMeanTick(tickCumulatives, secondsAgo);
        uint160 sqrtPriceX96 = TickMath.getSqrtRatioAtTick(mean);
        return _calculateOrderedPrice(sqrtPriceX96, isTupleToken0);
    }

    function _calculateArithmeticMeanTick(int48[] memory tickCumulatives, uint32[] memory secondsAgo)
        internal
        pure
        returns (int24)
    {
        if (secondsAgo.length < 2) revert TimepointsNotEnough();
        if (secondsAgo[0] <= secondsAgo[1]) revert InvalidTimeWindow();

        uint32 duration = secondsAgo[0] - secondsAgo[1];
        int56 tickDelta = int56(tickCumulatives[1]) - int56(tickCumulatives[0]);
        int24 mean = int24(tickDelta / int56(uint56(duration)));

        if (tickDelta < 0 && (tickDelta % int56(uint56(duration)) != 0)) {
            mean--;
        }

        if (mean < TickMath.MIN_TICK) mean = TickMath.MIN_TICK;
        else if (mean > TickMath.MAX_TICK) mean = TickMath.MAX_TICK;
        return mean;
    }

    function _calculateOrderedPrice(uint256 sqrtPriceX96, bool isToken0) internal pure returns (uint256 price) {
        if (isToken0) {
            uint256 scaled = Math.mulDiv(FIXED_POINT_SCALE, Q96, sqrtPriceX96);
            price = Math.mulDiv(scaled, Q96, sqrtPriceX96);
        } else {
            uint256 scaled = Math.mulDiv(FIXED_POINT_SCALE, sqrtPriceX96, Q96);
            price = Math.mulDiv(scaled, sqrtPriceX96, Q96);
        }
    }

    function _scaleFee(uint256 value, uint256 minThreshold, uint256 maxThreshold) internal pure returns (uint16) {
        if (value <= minThreshold) return BASE_FEE;
        if (value >= maxThreshold) return MAX_COMPONENT_FEE;

        uint256 numerator = (value - minThreshold) * (MAX_COMPONENT_FEE - BASE_FEE);
        uint256 denominator = maxThreshold - minThreshold;
        return BASE_FEE + uint16(numerator / denominator);
    }

    function _abs(int256 v) internal pure returns (uint256) { return v >= 0 ? uint256(v) : uint256(-v); }

    // ---------- LP / pool plumbing ----------

    function _approvePositionManagerSpender(address token) internal {
        IERC20(token).approve(PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(token, address(POSITION_MANAGER), type(uint160).max, type(uint48).max);
    }

    function _createTuplePool(address tuple, uint256 initialPrice) internal {
        PoolKey memory key = _getPoolKey(tuple);
        POSITION_MANAGER.initializePool(key, _getInitialSqrtPriceX96(tuple < WNATIVE, initialPrice));
        tuplePoolId[tuple] = PoolId.unwrap(key.toId());
        ITupleOracleHook(ORACLE_HOOK).increaseCardinalityNext(key, INITIAL_ORACLE_CARDINALITY);
    }

    function _seedLiquidity(address tuple, uint256 tupleBalance) internal {
        PoolKey memory key = _getPoolKey(tuple);
        (uint160 sqrtPriceX96, int24 tick,,) = POOL_MANAGER.getSlot0(key.toId());

        (int24 tL, int24 tU, uint128 liq, uint128 a0Max, uint128 a1Max) =
            _getMintPositionParams(tuple, tick, sqrtPriceX96, tupleBalance);

        Plan memory plan = Planner.init();
        plan = plan.add(
            Actions.CL_MINT_POSITION,
            abi.encode(key, tL, tU, liq, a0Max, a1Max, owner(), bytes(""))
        );
        // Settle both currencies (pay in tokens that the position consumed)
        bytes memory payload = plan.finalizeModifyLiquidityWithClose(key);
        POSITION_MANAGER.modifyLiquidities(payload, block.timestamp + 1 hours);
    }

    function _mintCollateralPosition(address tuple, uint256 collateralAmount, address borrower, uint256 debtId)
        internal
        returns (uint256 positionTokenId)
    {
        PoolKey memory key = _getPoolKey(tuple);
        (uint160 sqrtPriceX96, int24 tick,,) = POOL_MANAGER.getSlot0(key.toId());

        (int24 tL, int24 tU, uint128 liq, uint128 a0Max, uint128 a1Max) =
            _getCollateralPositionParams(tuple, tick, sqrtPriceX96, collateralAmount);

        positionTokenId = POSITION_MANAGER.nextTokenId();
        bytes memory hookData = abi.encode(DEBT_LIQUIDITY_MAGIC, address(this), tuple, borrower, debtId);

        Plan memory plan = Planner.init();
        plan = plan.add(
            Actions.CL_MINT_POSITION,
            abi.encode(key, tL, tU, liq, a0Max, a1Max, address(this), hookData)
        );
        bytes memory payload = plan.finalizeModifyLiquidityWithClose(key);
        POSITION_MANAGER.modifyLiquidities(payload, block.timestamp + 1 hours);
    }

    function _burnCollateralPosition(address tuple, uint256 positionTokenId, address borrower) internal {
        PoolKey memory key = _getPoolKey(tuple);
        uint256 wethBefore = IERC20(WNATIVE).balanceOf(address(this));
        uint256 tupleBefore = IERC20(tuple).balanceOf(address(this));

        bytes memory hookData = abi.encode(DEBT_LIQUIDITY_MAGIC, address(this), tuple, borrower, uint256(0));

        Plan memory plan = Planner.init();
        // 1) Decrease 0 liquidity to harvest accrued LP fees
        plan = plan.add(
            Actions.CL_DECREASE_LIQUIDITY,
            abi.encode(positionTokenId, uint256(0), uint128(0), uint128(0), bytes(""))
        );
        // 2) Take harvested fees → feeReceiver
        plan = plan.add(Actions.TAKE_PAIR, abi.encode(key.currency0, key.currency1, _feeReceiver));
        // 3) Burn the position to release principal
        plan = plan.add(
            Actions.CL_BURN_POSITION,
            abi.encode(positionTokenId, uint128(0), uint128(0), hookData)
        );
        // 4) Take principal → this contract (then unwrap+send to borrower below)
        plan = plan.add(Actions.TAKE_PAIR, abi.encode(key.currency0, key.currency1, address(this)));

        POSITION_MANAGER.modifyLiquidities(plan.encode(), block.timestamp + 1 hours);

        uint256 wethDelta = IERC20(WNATIVE).balanceOf(address(this)) - wethBefore;
        uint256 tupleDelta = IERC20(tuple).balanceOf(address(this)) - tupleBefore;

        if (wethDelta > 0) {
            IWETH9(WNATIVE).withdraw(wethDelta);
            (bool ok,) = payable(borrower).call{value: wethDelta}("");
            if (!ok) revert ETHTransferFailed();
        }
        if (tupleDelta > 0) IERC20(tuple).transfer(borrower, tupleDelta);
    }

    // ---------- Position param math ----------

    function _getCollateralPositionParams(
        address tuple,
        int24 tick,
        uint160 sqrtPriceX96,
        uint256 collateralAmount
    )
        internal
        view
        returns (int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 amount0Max, uint128 amount1Max)
    {
        bool tupleIsToken0 = tuple < WNATIVE;
        if (tupleIsToken0) {
            tickLower = TickMath.minUsableTick(TICK_SPACING);
            tickUpper = _alignTickDown(tick - COLLATERAL_RANGE_TICK_OFFSET);
            amount0Max = 0;
            amount1Max = uint128(collateralAmount);
        } else {
            tickLower = _alignTickUp(tick + COLLATERAL_RANGE_TICK_OFFSET);
            tickUpper = TickMath.maxUsableTick(TICK_SPACING);
            amount0Max = uint128(collateralAmount);
            amount1Max = 0;
        }

        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtRatioAtTick(tickLower),
            TickMath.getSqrtRatioAtTick(tickUpper),
            amount0Max,
            amount1Max
        );
    }

    function _getMintPositionParams(address tuple, int24 tick, uint160 sqrtPriceX96, uint256 tupleBalance)
        internal
        view
        returns (int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 amount0Max, uint128 amount1Max)
    {
        bool tupleIsToken0 = tuple < WNATIVE;
        if (tupleIsToken0) {
            tickLower = ((tick / TICK_SPACING) * TICK_SPACING) + TICK_SPACING;
            tickUpper = TickMath.maxUsableTick(TICK_SPACING);
            amount0Max = uint128(tupleBalance);
            amount1Max = 0;
        } else {
            tickLower = TickMath.minUsableTick(TICK_SPACING);
            tickUpper = ((tick / TICK_SPACING) * TICK_SPACING) - TICK_SPACING;
            amount0Max = 0;
            amount1Max = uint128(tupleBalance);
        }

        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtRatioAtTick(tickLower),
            TickMath.getSqrtRatioAtTick(tickUpper),
            amount0Max,
            amount1Max
        );
    }

    // ---------- PoolKey + tick helpers ----------

    function _getPoolKey(address tuple) internal view returns (PoolKey memory key) {
        Currency currency0 = Currency.wrap(tuple < WNATIVE ? tuple : WNATIVE);
        Currency currency1 = Currency.wrap(tuple < WNATIVE ? WNATIVE : tuple);
        bytes32 params = bytes32(uint256(ITupleOracleHook(ORACLE_HOOK).getHooksRegistrationBitmap()));
        params = params.setTickSpacing(TICK_SPACING);
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            hooks: IHooks(ORACLE_HOOK),
            poolManager: IPoolManager(address(POOL_MANAGER)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            parameters: params
        });
    }

    function _alignTickDown(int24 tick) internal pure returns (int24) {
        int24 c = tick / TICK_SPACING;
        if (tick < 0 && tick % TICK_SPACING != 0) c--;
        return c * TICK_SPACING;
    }

    function _alignTickUp(int24 tick) internal pure returns (int24) {
        int24 a = _alignTickDown(tick);
        return a == tick ? a : a + TICK_SPACING;
    }

    function _getInitialSqrtPriceX96(bool tupleIsToken0, uint256 wNativePerTuple) internal pure returns (uint160) {
        if (wNativePerTuple == 0) revert InvalidSqrtPriceX96();

        uint256 ratioX192;
        if (tupleIsToken0) {
            ratioX192 = Math.mulDiv(wNativePerTuple * 1e18, uint256(1) << 192, 1e36);
        } else {
            ratioX192 = Math.mulDiv(1e36, uint256(1) << 192, wNativePerTuple * 1e18);
        }

        if (ratioX192 == 0) revert InvalidSqrtPriceX96();

        uint256 sqrtPrice = Math.sqrt(ratioX192);
        if (sqrtPrice == 0) revert InvalidSqrtPriceX96();

        uint160 sqrtPriceX96 = uint160(sqrtPrice);
        if (sqrtPriceX96 == 0) revert InvalidSqrtPriceX96();
        return sqrtPriceX96;
    }

    /// @notice Returns the OracleHook factor for fee calc inspection (test helper).
    function getDebtFee(address token) external view onlyTuple returns (uint16) {
        return _getTotalFee(token);
    }
}

// Tag interface name to satisfy ITupleStabilizer overrides
interface _TaggingOnly { }

// Fix: The `Tuple` import requires the abstract symbol but no abstract usage — kept for solc's
// import resolution. Tuple is constructed inside the constructor.

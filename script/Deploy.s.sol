// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {TupleOracleHook} from "../src/TupleOracleHook.sol";
import {TupleStabilizer} from "../src/TupleStabilizer.sol";
import {ITupleOracleHook} from "../src/interfaces/ITupleOracleHook.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {Currency} from "infinity-core/src/types/Currency.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {IHooks} from "infinity-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "infinity-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "infinity-core/src/libraries/LPFeeLibrary.sol";
import {CLPoolParametersHelper} from "infinity-core/src/pool-cl/libraries/CLPoolParametersHelper.sol";

/// @title Deploy
/// @notice One-shot production deployment.
///         Steps performed atomically in a single broadcast:
///           1. Deploy OracleHook
///           2. Deploy TupleStabilizer (creates both Tuples + initialises both
///              CL pools + seeds LP)
///           3. setFeeReceiver if FEE_RECEIVER env is set
///           4. Pre-expand the oracle ring buffer cardinality on both pools so
///              subsequent swaps can populate enough history for the 600s TWAP
///              window without bumping cardinality on the hot path
///           5. Persist deployment artifacts to deployments/<chain>.json
///
///         What is intentionally NOT done here:
///           - setTwapPeriod() — the constructor already sets 600s (Mirror's
///             value). We only override on testnets via Activate.s.sol if the
///             oracle history can't reach 600s.
///           - Wait for oracle history — that's a time-dependent step and runs
///             in scripts/activate-mainnet.sh after a sufficient delay.
contract Deploy is Script {
    using CLPoolParametersHelper for bytes32;

    int24  public constant TICK_SPACING = 60;
    /// Pre-allocate room for ~640 swaps of price history (each observation slot
    /// is one struct write so this is a one-time SSTORE × CARDINALITY_TARGET).
    uint16 public constant CARDINALITY_TARGET = 64;

    struct Cfg {
        address clPoolManager;
        address clPositionManager;
        address permit2;
        address wNative;
        string  name0;
        string  symbol0;
        string  name1;
        string  symbol1;
        uint256 initialSupply;
        uint256 initialPrice;
        address feeReceiver;
    }

    function _loadCfg() internal view returns (Cfg memory c) {
        uint256 chainId = block.chainid;
        if (chainId == 56) {
            // BSC mainnet — Pancake Infinity production.
            // CRITICAL: Pancake's PositionManager.permit2() returns the
            // Pancake-deployed Permit2 at 0x31c2F6...c768, NOT the Uniswap
            // canonical 0x000…c78BA3. They are different contracts. Approving
            // the wrong one passes the IERC20.approve call but produces zero
            // allowance from Pancake's perspective and the very first
            // modifyLiquidities call reverts with AllowanceExpired(0). Source
            // of truth: cast call CL_POSITION_MANAGER "permit2()(address)".
            c.clPoolManager     = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
            c.clPositionManager = 0x55f4c8abA71A1e923edC303eb4fEfF14608cC226;
            c.wNative           = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
            c.permit2           = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
        } else if (chainId == 97) {
            // BSC testnet (Chapel) — Pancake Infinity deployments from
            // https://github.com/pancakeswap/infinity-{core,periphery}/script/config/bsc-testnet.json
            c.clPoolManager     = 0x36A12c70c9Cf64f24E89ee132BF93Df2DCD199d4;
            c.clPositionManager = 0x77DedB52EC6260daC4011313DBEE09616d30d122;
            c.wNative           = 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd;
            c.permit2           = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
        } else {
            revert("unsupported chain");
        }
        c.name0         = vm.envString("NAME_0");
        c.symbol0       = vm.envString("SYMBOL_0");
        c.name1         = vm.envString("NAME_1");
        c.symbol1       = vm.envString("SYMBOL_1");
        c.initialSupply = vm.envUint("INITIAL_SUPPLY");
        c.initialPrice  = vm.envUint("INITIAL_PRICE");
        c.feeReceiver   = vm.envOr("FEE_RECEIVER", address(0));
    }

    function _poolKey(
        address tuple,
        address wNative,
        address poolManager,
        address hook
    ) internal view returns (PoolKey memory key) {
        Currency currency0 = Currency.wrap(tuple < wNative ? tuple : wNative);
        Currency currency1 = Currency.wrap(tuple < wNative ? wNative : tuple);
        bytes32 params = bytes32(uint256(ITupleOracleHook(hook).getHooksRegistrationBitmap()));
        params = params.setTickSpacing(TICK_SPACING);
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            hooks: IHooks(hook),
            poolManager: IPoolManager(poolManager),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            parameters: params
        });
    }

    function run() external {
        Cfg memory c = _loadCfg();

        vm.startBroadcast();

        // --- Step 1+2: deploy hook + stabilizer (which initialises both pools)
        TupleOracleHook hook = new TupleOracleHook(ICLPoolManager(c.clPoolManager), c.wNative);

        TupleStabilizer stab = new TupleStabilizer(
            c.clPoolManager,
            c.clPositionManager,
            c.permit2,
            address(hook),
            c.wNative,
            c.name0, c.symbol0,
            c.name1, c.symbol1,
            c.initialSupply, c.initialPrice
        );

        // --- Step 3: feeReceiver (optional)
        if (c.feeReceiver != address(0)) {
            stab.setFeeReceiver(c.feeReceiver);
        }

        // --- Step 4: pre-expand oracle cardinality so future swaps can grow
        //             history toward CARDINALITY_TARGET without paying the
        //             cardinality-bump SSTORE on a user transaction.
        PoolKey memory keyA = _poolKey(stab.TUPLE_0(), c.wNative, c.clPoolManager, address(hook));
        PoolKey memory keyB = _poolKey(stab.TUPLE_1(), c.wNative, c.clPoolManager, address(hook));
        hook.increaseCardinalityNext(keyA, CARDINALITY_TARGET);
        hook.increaseCardinalityNext(keyB, CARDINALITY_TARGET);

        vm.stopBroadcast();

        // --- Step 5: persist deployment artifacts
        string memory file = block.chainid == 56 ? "bsc-mainnet.json" : "bsc-testnet.json";
        string memory path = string.concat("./deployments/", file);
        string memory json = string.concat(
            "{\n",
            '  "chainId": ', vm.toString(block.chainid), ',\n',
            '  "stabilizer": "', vm.toString(address(stab)), '",\n',
            '  "tupleA": "',     vm.toString(stab.TUPLE_0()), '",\n',
            '  "tupleB": "',     vm.toString(stab.TUPLE_1()), '",\n',
            '  "oracleHook": "', vm.toString(address(hook)), '",\n',
            '  "feeReceiver": "',vm.toString(stab.feeReceiver()), '",\n',
            '  "wbnb": "',       vm.toString(c.wNative), '",\n',
            '  "clPoolManager": "',     vm.toString(c.clPoolManager), '",\n',
            '  "clPositionManager": "', vm.toString(c.clPositionManager), '",\n',
            '  "cardinalityTarget": ', vm.toString(CARDINALITY_TARGET), ',\n',
            '  "twapPeriodSeconds": 600,\n',
            // Block timestamp at the moment of deploy. Used by the frontend to
            // render an exact 'cooldown ends at' clock during the first
            // twapPeriodSeconds after launch (oracle history must reach the
            // window before getPriceDeltaBps / Tuple.deposit succeed).
            '  "deployedAtSeconds": ', vm.toString(block.timestamp), ',\n',
            '  "names": ["', c.name0, '", "', c.name1, '"],\n',
            '  "symbols": ["', c.symbol0, '", "', c.symbol1, '"]\n',
            "}\n"
        );
        vm.writeFile(path, json);
    }
}

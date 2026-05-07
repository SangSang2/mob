# Mirror of BSC — Smart Contracts

Solidity contracts for a permissionless **conviction market** protocol on BNB Smart Chain, built on PancakeSwap Infinity.

Two side tokens compete for BNB inflow. The price delta between them drives a dynamic mint fee that keeps the cheaper side cheaper to enter and routes capital toward whichever narrative is winning. There are no oracles, no liquidators, and no health factors — every position sits exactly as you left it until you choose to repay.

```
     Deposit BNB ──► Mint Tuple A or Tuple B
        │                    │
        └─► seeded as Pancake CL liquidity ──► fees from swaps
                             │
            Repay Tuple ──► unlock the BNB collateral 1:1
```

## Components

| Contract | Role |
|---|---|
| `TupleStabilizer` | Owns BNB collateral, routes it into Pancake CL positions, mints/burns Tuple tokens, charges the dynamic fee |
| `Tuple` | ERC-20 side token — debt receipt pegged 1:1 to the collateral that backs it |
| `TupleOracleHook` | Pancake hook that writes V3-style oracle observations on every swap and exposes the TWAP/TWAL used by the fee formula |
| `Oracle` library | Ring-buffer observation storage and TWAP/TWAL math, derived from Uniswap V3 |

## Build & test

Requires [Foundry](https://book.getfoundry.sh).

```bash
# install dependencies (forge-std, OpenZeppelin, Pancake Infinity, Permit2, …)
forge install

# unit tests (no fork needed)
forge test --match-path "test/unit/**" -vvv

# integration tests against a real BSC mainnet fork
export BSC_RPC_URL=https://bsc.blockrazor.xyz
forge test --match-path test/integration/BSCFork.t.sol --fork-url $BSC_RPC_URL -vvv
```

## Deploy

```bash
# 1. configure env
export PRIVATE_KEY=0x…              # deployer EOA
export BSC_RPC_URL=https://bsc.blockrazor.xyz   # or any BSC mainnet RPC
export FEE_RECEIVER=0x…             # multisig recommended
export NAME_0=…  SYMBOL_0=…
export NAME_1=…  SYMBOL_1=…
export INITIAL_SUPPLY=100000000000000000000000000   # 100M * 1e18
export INITIAL_PRICE=100000000000                   # encoded sqrtPriceX96 seed

# 2. broadcast (atomic — deploys + seeds liquidity + expands oracle cardinality in one tx)
forge script script/Deploy.s.sol \
  --rpc-url $BSC_RPC_URL \
  --private-key $PRIVATE_KEY \
  --broadcast --verify -vvv
```

The deploy script is self-contained: it deploys the four contracts in dependency order, calls `setFeeReceiver`, and pre-expands the oracle ring buffer cardinality to its target value, all within a single forge broadcast. After it returns the protocol is in its terminal state — no follow-up "activate" step on mainnet.

## Design notes

- **Permit2 wiring** — Pancake's BSC deployment uses its own Permit2 at `0x31c2F6…c768`, NOT the Uniswap canonical `0x000…c78BA3`. Approving the wrong one returns silently and produces zero allowance from Pancake's perspective; the very first `modifyLiquidities` call then reverts with `AllowanceExpired(0)`. `Deploy.s.sol` reflects this.
- **Cold start** — the dynamic fee formula needs ≥ `twapPeriod` seconds of oracle observations before `getFeePercentage` returns. Mainnet ships with `twapPeriod = 600s`. Every swap writes a fresh observation, so real traffic warms the oracle naturally.
- **No external oracle** — the only price source is the Pancake pool itself. There is no Chainlink feed, no off-chain signer, no admin key that can shift the curve mid-flight.
- **Ownership** — the deployer EOA becomes the `Stabilizer` owner via OpenZeppelin `Ownable`. Owner permissions are limited to `setFeeReceiver` and `setTwapPeriod`. Transfer ownership to a multisig immediately after deploy.

## License

[MIT](./LICENSE).

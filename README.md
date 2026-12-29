# lending-vault

Minimal overcollateralized WETH/USDC lending vault written in Solidity `0.8.24` with Foundry.

> Unaudited reference implementation for learning and testing purposes; not intended for mainnet deployment.

## Overview

- **Collateral:** Users deposit WETH (`18` decimals) and withdraw partial or full balances (`type(uint256).max`) while keeping `Health Factor >= 1e18` whenever active debt exists. Debt-free reads (`getPosition`) and withdrawals do not call the oracle.
- **Borrowing:** Users borrow USDC (`6` decimals) from shared vault liquidity.
- **Interest:** Fixed `5%` simple linear APR on active principal only. Accrued interest is stored as an exact integer numerator (`interestScaled`), avoiding rounding drift across checkpoints. Interest never compounds.
- **Repayment:** Applied in strict order: `accrued interest -> principal -> bad debt`. Passing `type(uint256).max` (or any amount `>=` total owed) caps the pull to exact owed USDC (rounded up) and zeroes the position with no residual dust.
- **Liquidation & Bad Debt:** Permissionless liquidation with `100%` close factor and `5%` bonus when `Health Factor < 1e18`. If collateral cannot cover debt plus bonus (`justifiedWad < coverWad`), all collateral is seized, the liquidator pays floor-rounded justified USDC (skipping the transfer if `0` on sub-micro-USDC dust), and uncovered debt moves into a frozen, non-accruing `badDebtWad` bucket that blocks new borrows until repaid.
- **Liquidity Provider:** The `Ownable2Step` owner is the sole LP via `supplyLiquidity` and `withdrawLiquidity`. No ERC-4626 shares or LP tokens.

Full specification, rounding rules, and worked examples are in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md). Threat model, EIP-1153/Cancun requirements, Chainlink oracle assumptions, rounding policy, and storage packing bounds are in [`SECURITY.md`](SECURITY.md).

## Sepolia Testnet Deployment

Live end-to-end interactions (`supplyLiquidity`, `depositCollateral`, `borrow`) were executed on Sepolia (`chainId: 11155111`) against the live Chainlink `ETH/USD` feed.

| Contract | Address | Notes |
| --- | --- | --- |
| `LendingVault` | [`0x9628c9BD0CC9f5543F5D9c4CDcc48854131438bC`](https://sepolia.etherscan.io/address/0x9628c9BD0CC9f5543F5D9c4CDcc48854131438bC) | Verified on Etherscan |
| `MockWETH` | [`0xAE92b935Eb25e93D136F6406986c96a4cbaf6dEa`](https://sepolia.etherscan.io/address/0xAE92b935Eb25e93D136F6406986c96a4cbaf6dEa) | 18-decimal test collateral |
| `MockUSDC` | [`0x0E4547a13206CdBeA08152A40c517C16F9e32601`](https://sepolia.etherscan.io/address/0x0E4547a13206CdBeA08152A40c517C16F9e32601) | 6-decimal test borrow asset |
| Chainlink `ETH/USD` Price Feed | [`0x694AA1769357215DE4FAC081bf1f309aDC325306`](https://sepolia.etherscan.io/address/0x694AA1769357215DE4FAC081bf1f309aDC325306) | Live Sepolia 8-decimal feed |

## Parameters

| Parameter | Constant | Value |
|---|---|---|
| Internal precision | `WAD` | `1e18` |
| Collateral | `i_weth` | WETH (`18` decimals) |
| Borrow asset | `i_usdc` | USDC (`6` decimals) |
| Price feed | `i_priceFeed` | Chainlink ETH/USD (`8` decimals) |
| Liquidation threshold | `LIQUIDATION_THRESHOLD` | `0.8e18` (80%) |
| Liquidation bonus | `LIQUIDATION_BONUS` | `0.05e18` (5%) |
| Close factor | `CLOSE_FACTOR` | `1e18` (100%) |
| Liquidation price scale | `BONUS_PRICE_SCALE` | `(PRICE_PRECISION * (WAD + LIQUIDATION_BONUS)) / WAD` (`105_000_000`) |
| Annual interest rate | `ANNUAL_INTEREST_RATE` | `0.05e18` (5% simple APR) |
| Year length | `SECONDS_PER_YEAR` | `365 days` (`31,536,000` s) |
| Interest numerator scale | `INTEREST_SCALE` | `365 days * 1e18` (`3.1536e25`) |
| Minimum health factor | `MIN_HEALTH_FACTOR` | `1e18` |
| Oracle staleness limit | `ORACLE_TIMEOUT` / `OracleLib.TIMEOUT` | `3 hours` |

## Accounting & Formulas

All internal USD and debt accounting uses `1e18` WAD precision assuming `1 USDC = 1 USD`.

### Decimal Normalization

```text
collateralValueUsdWad = floor(amountWeth * ethUsdPrice / 1e8)
debtValueUsdWad       = amountUsdc * 1e12
owedUsdc              = ceil(totalOwedWad / 1e12)
```

### Simple Linear Interest

```text
interestScaled     += principalWad * ANNUAL_INTEREST_RATE * elapsed
accruedInterestWad  = ceil(interestScaled / (365 days * 1e18))
activeDebtWad       = principalWad + accruedInterestWad
```

- Checkpoint frequency does not affect total accrued interest.
- `interestScaled` is never capitalized into `principalWad`.
- `InterestAccrued(user, elapsed, accruedInterestWad)` emits incremental `elapsed` time and the cumulative unpaid `accruedInterestWad`.

### Health Factor

```text
HF = floor(collateralValueUsdWad * LIQUIDATION_THRESHOLD / activeDebtWad)
```

- Zero active debt returns `type(uint256).max` without querying the oracle.
- `HF >= 1e18`: healthy. `HF < 1e18`: liquidatable.
- `badDebtWad` is excluded from `HF`, accrues no interest, blocks `borrow`, and remains repayable via `repay`.

### Liquidation & Bad Debt

Using `BONUS_PRICE_SCALE = 105_000_000`:

```text
maxCoverWad  = CLOSE_FACTOR == WAD ? activeDebtWad : floor(activeDebtWad * CLOSE_FACTOR / 1e18)
usdcPaid     = min(debtToCoverUsdc, ceil(maxCoverWad / 1e12))
coverWad     = min(usdcPaid * 1e12, maxCoverWad)
justifiedWad = floor(collateralWeth * ethUsdPrice / BONUS_PRICE_SCALE)
```

- **Underwater (`justifiedWad < coverWad`):** Seize all `collateralWeth`; set `usdcPaid = floor(justifiedWad / 1e12)` and `coverWad = usdcPaid * 1e12` (skipping `safeTransferFrom` if `usdcPaid == 0`); move remaining active debt into `badDebtWad` / `s_totalBadDebt`; zero `principalWad`, `interestScaled`, and `lastAccrualTimestamp`; emit `BadDebtRecorded`.
- **Sufficient collateral (`justifiedWad >= coverWad`):** Seize `floor(coverWad * BONUS_PRICE_SCALE / ethUsdPrice)` (reverting `LendingVault__LiquidationAmountTooSmall` if `0`); pull `usdcPaid`, send `collateralSeized`, apply `coverWad`, and write off any remaining debt if collateral reaches `0`.

### Liquidity Tracking

`s_availableLiquidity` tracks lendable/withdrawable USDC explicitly (`+supplyLiquidity`, `+repay`, `+liquidate`, `-borrow`, `-withdrawLiquidity`). Accrued uncollected interest is excluded, and direct ERC-20 transfers are ignored:

```text
s_availableLiquidity <= usdc.balanceOf(vault)
s_totalCollateral    <= weth.balanceOf(vault)
(s_availableLiquidity + ownerWithdrawnUsdc) * 1e12 + s_totalPrincipal + s_totalBadDebt >= ownerSuppliedUsdc * 1e12
```

## Layout

```text
lending-vault/
├── docs/ARCHITECTURE.md
├── SECURITY.md
├── src/
│   ├── LendingVault.sol
│   ├── interfaces/AggregatorV3Interface.sol
│   └── libraries/OracleLib.sol
├── script/
│   ├── DeployLendingVault.s.sol
│   └── HelperConfig.s.sol
├── test/
│   ├── mocks/{MockERC20.sol, MockV3Aggregator.sol}
│   ├── unit/LendingVaultTest.t.sol
│   ├── fuzz/LendingVaultFuzzTest.t.sol
│   └── invariant/{Handler.t.sol, Invariants.t.sol}
├── offchain/
│   └── src/{abi.ts, client.ts, monitor.ts, liquidator.ts, demo.ts}
├── .github/workflows/test.yml
├── .env.example
├── Makefile
├── foundry.toml
└── foundry.lock
```

## Build, Test & Deploy

### Setup

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation) (`forge`, `cast`, `anvil`).

```bash
git clone --recursive <repository-url>
cd lending-vault
# Or initialize submodules after a non-recursive clone:
git submodule update --init --recursive
```

### Build & Format

```bash
forge fmt --check
forge build --sizes
```

Solc `0.8.24`, `evm_version = "cancun"`, optimizer enabled (`200` runs):
- `LendingVault` runtime bytecode: `8,621` bytes (`15,955`-byte EIP-170 margin).

### Tests & Coverage

```bash
forge test -vv
forge test --match-path test/unit/LendingVaultTest.t.sol -vv
forge test --match-path test/fuzz/LendingVaultFuzzTest.t.sol -vv
forge test --match-path test/invariant/Invariants.t.sol -vv
forge coverage
```

### Deployment

`DeployLendingVault` and `HelperConfig` use parameterless `vm.startBroadcast()`, compatible with `--private-key`, `--account`, and hardware wallets.

**Local Anvil (`chainid == 31337`):** deploys mock WETH (`18`), mock USDC (`6`), and mock ETH/USD feed (`8`, `$2,000`), with `initialOwner = vm.envOr("OWNER_ADDRESS", msg.sender)`.

```bash
anvil
```

```bash
forge script script/DeployLendingVault.s.sol:DeployLendingVault \
  --rpc-url http://127.0.0.1:8545 \
  --private-key <ANVIL_PRIVATE_KEY> \
  --broadcast
```

**Testnet / live chains (`chainid != 31337`):** reads `WETH_ADDRESS`, `USDC_ADDRESS`, `ETH_USD_PRICE_FEED`, and `OWNER_ADDRESS` from environment variables.

```bash
cp .env.example .env
# Fill RPC_URL, WETH_ADDRESS, USDC_ADDRESS, ETH_USD_PRICE_FEED, OWNER_ADDRESS
source .env

forge script script/DeployLendingVault.s.sol:DeployLendingVault \
  --rpc-url "$RPC_URL" \
  --account <FOUNDRY_KEYSTORE_NAME> \
  --broadcast \
  --verify
```

## Test & Coverage Results

- Unit tests (`test/unit/LendingVaultTest.t.sol`): `39 / 39` passed (including repeated tiny `borrow`/`repay` rounding and dust-free settlement tests)
- Fuzz tests (`test/fuzz/LendingVaultFuzzTest.t.sol`): `9 / 9` passed (`1,000` runs each)
- Invariant tests (`test/invariant/Invariants.t.sol`): `5 / 5` invariant checks passed (`256` runs x `128` depth = `32,768` calls, `0` discards)

Coverage measured with `forge coverage --ir-minimum`:

| File | % Lines | % Statements | % Branches | % Funcs |
|---|---:|---:|---:|---:|
| `src/LendingVault.sol` | 100.00% (235/235) | 99.65% (282/283) | 98.00% (49/50) | 100.00% (26/26) |
| `src/libraries/OracleLib.sol` | 100.00% (15/15) | 100.00% (21/21) | 100.00% (6/6) | 100.00% (2/2) |
| `script/DeployLendingVault.s.sol` | 100.00% (6/6) | 100.00% (6/6) | N/A (0/0) | 100.00% (1/1) |
| `script/HelperConfig.s.sol` | 100.00% (20/20) | 100.00% (24/24) | 100.00% (2/2) | 100.00% (4/4) |
| `test/mocks/MockERC20.sol` | 100.00% (8/8) | 100.00% (4/4) | N/A (0/0) | 100.00% (4/4) |
| `test/mocks/MockV3Aggregator.sol` | 100.00% (25/25) | 100.00% (17/17) | N/A (0/0) | 100.00% (9/9) |
| `test/unit/LendingVaultTest.t.sol` | 97.44% (38/39) | 91.89% (34/37) | 66.67% (4/6) | 100.00% (7/7) |
| `test/invariant/Handler.t.sol` | 89.35% (302/338) | 93.13% (420/451) | 82.11% (78/95) | 91.30% (21/23) |
| **Total** | **94.61%** (649/686) | **95.85%** (808/843) | **87.42%** (139/159) | **97.37%** (74/76) |

The single uncovered branch/statement in `LendingVault.sol` is the compile-time `CLOSE_FACTOR != WAD` fallback; uncovered lines in `Handler.t.sol` are violation flags that stay unreached while invariants pass.

## Security Considerations & Known Limitations

See [`SECURITY.md`](SECURITY.md) for the full security model—including the `Ownable2Step` threat model, Cancun/EIP-1153 deployment requirements, all 6 fail-closed `OracleLib` checks (plus L2 Sequencer Uptime Feed requirements), rounding policy, and `StoredPosition` `SafeCast` packing bounds.

Key assumptions and limitations:

- **Reentrancy & CEI:** All state-changing external functions use `ReentrancyGuardTransient` (EIP-1153 transient storage, Cancun) and write state before `SafeERC20` transfers. `liquidate` executes inbound `safeTransferFrom` before outbound `safeTransfer`.
- **Oracle Validation (`OracleLib`):** Rejects wrong decimals (`!= 8`), non-positive answers (`<= 0`), zero timestamps, future timestamps (`updatedAt > block.timestamp`), incomplete rounds (`answeredInRound < roundId`), and stale rounds (`> 3 hours`). Single immutable feed with no fallback oracle, `minAnswer`/`maxAnswer` bounds check, or L2 sequencer uptime check. Liquidations pause during outages while deposits, repayments, debt-free withdrawals, and LP operations keep working.
- **USDC Peg Assumption:** `1 USDC = 1 USD` with no USDC/USD feed. A depeg below `$1` accelerates liquidations; a depeg above `$1` delays them and increases bad-debt exposure.
- **Token Restrictions:** Fee-on-transfer, rebasing, ERC-777 callback, and blocklist/pausable tokens are unsupported. Mainnet USDC blocklisting of the vault, a borrower, or a liquidator blocks affected transfers.
- **Rounding Direction:** Owed debt and USDC amounts round up; collateral USD value, Health Factor, seized WETH, and underwater justified USDC round down.
- **Bad Debt & No Insurance Fund:** Sharp price gaps create uncovered bad debt absorbed by the sole LP (owner). Borrowers have no economic incentive to repay written-off bad debt voluntarily and can switch addresses.
- **Minimal Scope:** Single WETH/USDC market, fixed 5% simple APR (no utilization-based IRM), no ERC-4626 shares, no governance or pause switch, no repay-on-behalf, and no minimum borrow size (dust positions may be uneconomic to liquidate for gas; sub-wei collateral seizures revert until underwater).
- **Ownership & Direct Transfers:** `Ownable2Step` restricts only `supplyLiquidity` and `withdrawLiquidity`; `renounceOwnership()` is not disabled and permanently locks LP operations if called. Unsolicited direct token transfers are ignored by accounting and remain locked.

## Off-Chain Toolkit (viem / TypeScript)

[`offchain/`](offchain/) provides a standalone Node.js / TypeScript CLI toolkit built on `viem` v2 (strict TypeScript, ESM, no frontend framework):

- Strictly typed `as const` ABIs for `LendingVault`, `OracleLib`, `MockERC20`, and `MockV3Aggregator`
- Borrower discovery from `Borrowed` logs via `getContractEvents` (configurable via `FROM_BLOCK`, or bypassed via a comma-separated `BORROWERS` override for RPCs with tight `eth_getLogs` block-range limits)
- Batched protocol and position monitoring via `getAccountInfo`
- Pre-flight `simulateContract` checks with custom error decoding (`LendingVault__*` / `OracleLib__*`)
- Automated liquidation execution (`liquidate(borrower, maxUint256)`) with `Liquidated` / `BadDebtRecorded` log parsing

### Quickstart

```bash
# Terminal 1: start local Anvil
make anvil

# Terminal 2: deploy contracts, sync offchain/.env automatically, and run the demo
make deploy-local && make sync-env
make offchain-install && make offchain-demo
```

Additional `Makefile` targets: `make offchain-monitor`, `make offchain-liquidate`, `make offchain-typecheck`, `make test`, `make snapshot-diff`. `make sync-env` parses `broadcast/DeployLendingVault.s.sol/31337/run-latest.json` and verifies mock token symbols/decimals against `LendingVault` constructor arguments before writing `offchain/.env`.

To monitor a live testnet deployment (such as Sepolia) against RPC endpoints with `eth_getLogs` range limits, point `offchain/.env` at the testnet RPC and deployed addresses and pass either `FROM_BLOCK` or `BORROWERS`:

```bash
# Scan Borrowed logs starting from deployment block
FROM_BLOCK=<DEPLOY_BLOCK> make offchain-monitor

# Or query specific borrower addresses directly (skips eth_getLogs)
BORROWERS=0xYourBorrowerAddress make offchain-monitor
```

See [`offchain/README.md`](offchain/README.md) for manual commands and configuration details.

### Example Output

```text
=== After Price Crash (ETH = $1,500) ===
Block #8 | ETH/USD: $1500.00 (age: 0s)
Available Liquidity: 97200.00 USDC | Total Collateral: 2.0000 WETH | Total Principal: 2800.00 USDC | Total Bad Debt: 0.00 USDC

Borrower                                   | Collateral (WETH) | Debt (USDC) | Bad Debt | Health Factor | Status
-------------------------------------------+-------------------+-------------+----------+---------------+-------------
0x70997970C51812dc3A010C7d01b50e0d17dc79C8 |            2.0000 | 2800.000005 | 0.000000 |        0.8571 | LIQUIDATABLE

[liquidator] Liquidated 0x70997970C51812dc3A010C7d01b50e0d17dc79C8 | paid: 2800.000005 USDC | seized: 1.960003 WETH | tx: 0x...
```

## License

MIT

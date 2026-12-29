# Security

Security model, deployment requirements, precision guarantees, and known trade-offs for `LendingVault` (`src/LendingVault.sol`) and `OracleLib` (`src/libraries/OracleLib.sol`).

> Unaudited reference implementation intended for engineering review and testing; not audited for mainnet deployment.

## Scope & Dependencies

- **Contracts:** `src/LendingVault.sol`, `src/libraries/OracleLib.sol`
- **Compiler:** Solidity `0.8.24` (`optimizer = true`, `optimizer_runs = 200`, `evm_version = "cancun"`)
- **Dependencies:** OpenZeppelin Contracts `v5.4.0` (`Ownable2Step`, `ReentrancyGuardTransient`, `SafeERC20`, `Math`, `SafeCast`)

## Threat Model & Trust Assumptions

### Owner (`Ownable2Step` / Sole LP)

`onlyOwner` restricts only `supplyLiquidity(uint256)` and `withdrawLiquidity(uint256)`.

- **Can do:**
  - Supply USDC into `s_availableLiquidity`.
  - Withdraw up to `s_availableLiquidity`, which includes repaid principal, liquidation USDC inflows, and collected interest.
  - Drain all currently unborrowed USDC liquidity at any time, blocking new borrows until liquidity is resupplied or borrowers repay (existing borrowers can still repay and withdraw collateral).
  - Initiate two-step ownership transfer (`transferOwnership` / `acceptOwnership`), or call inherited `renounceOwnership()` (not disabled; calling it permanently locks `supplyLiquidity` and `withdrawLiquidity`).
- **Cannot do:**
  - Seize, freeze, or withdraw user WETH collateral (WETH exits only via `withdrawCollateral` by the depositor or `liquidate` on an unhealthy position).
  - Pause deposits, withdrawals, borrows, repayments, or liquidations (no pause switch).
  - Modify protocol constants (`LIQUIDATION_THRESHOLD`, `LIQUIDATION_BONUS`, `CLOSE_FACTOR`, `ANNUAL_INTEREST_RATE`, `ORACLE_TIMEOUT`), token addresses (`i_weth`, `i_usdc`), or the price feed (`i_priceFeed`).
  - Upgrade contract logic (non-upgradeable) or modify/forgive user debt.
  - Sweep unsolicited direct WETH or USDC transfers (explicitly excluded from `s_totalCollateral` and `s_availableLiquidity`; direct transfers remain locked).

### External Actors & Market Assumptions

- **Permissionless liquidators:** Protocol solvency depends on external liquidators closing positions with `HF < 1e18` before collateral value drops below `105%` of active debt (`LIQUIDATION_THRESHOLD = 80%`, `LIQUIDATION_BONUS = 5%`, `CLOSE_FACTOR = 100%`).
- **No insurance fund:** Uncovered shortfalls become `badDebtWad` absorbed by the sole LP (`owner`). Written-off bad debt blocks `borrow()` on that address, but borrowers have no on-chain economic incentive to repay it voluntarily and can switch addresses.
- **USDC peg assumption:** Internal accounting assumes `1 USDC = 1 USD` with no USDC/USD oracle. A depeg below `$1` accelerates liquidations; a depeg above `$1` delays them and increases bad-debt risk.
- **ERC-20 token assumptions:** `i_weth` and `i_usdc` must be standard non-rebasing, non-fee-on-transfer ERC-20 tokens (`18` and `6` decimals, verified once in the constructor). External token admin actions (such as mainnet USDC blocklisting or pausing of the vault, a borrower, or a liquidator) can block affected transfers.
- **Reentrancy & CEI:** Every state-changing external function uses `nonReentrant` (`ReentrancyGuardTransient`) and updates accounting state before `SafeERC20` transfers (`liquidate` executes inbound `safeTransferFrom` before outbound `safeTransfer`). Read-only views do not check the transient lock, which is safe because all state mutations complete prior to external token transfers.

## EVM / Deployment Requirements

- **Cancun hardfork required (EIP-1153):** `LendingVault` inherits OpenZeppelin `ReentrancyGuardTransient`, which executes `TLOAD` and `TSTORE` opcodes (`TransientSlot`). Deploying or invoking state-changing entrypoints on any pre-Cancun chain (or L2 without EIP-1153 enabled) is unsupported and will revert with an invalid opcode.
- **Constructor invariants:** Rejects zero addresses for `weth`, `usdc`, `priceFeed`, and `initialOwner`, and enforces `weth.decimals() == 18`, `usdc.decimals() == 6`, and `priceFeed.decimals() == 8`.

## Oracle Assumptions (`OracleLib`)

`OracleLib.getValidatedPrice` is fail-closed and enforces on every valuation call:

1. `feed.decimals() == 8` (`OracleLib__InvalidDecimals`)
2. `answer > 0` (`OracleLib__InvalidPrice`)
3. `updatedAt != 0` (`OracleLib__InvalidTimestamp`)
4. `updatedAt <= block.timestamp` (`OracleLib__FutureTimestamp`, prevents subtraction underflow)
5. `answeredInRound >= roundId` (`OracleLib__IncompleteRound`)
6. `block.timestamp - updatedAt <= 3 hours` (`OracleLib__StalePrice`)

**Known oracle limitations:**

- **L2 Sequencer Uptime Feed:** `OracleLib` does **not** query a Chainlink L2 Sequencer Uptime Feed or enforce a post-recovery grace period. Any L2 deployment must add sequencer uptime validation to prevent unfair liquidations immediately after sequencer downtime.
- **Single immutable feed:** No fallback oracle and no aggregator `minAnswer` / `maxAnswer` bounds check (if a Chainlink feed freezes at `minAnswer` during an extreme price crash, fresh rounds at that floor are treated as valid).
- **Outage behavior:** `depositCollateral`, `repay`, debt-free `withdrawCollateral`, `supplyLiquidity`, `withdrawLiquidity`, `getPosition`, `getAccruedDebt`, and `getDebtOwedUsdc` do not query the oracle and stay operational during outages. `borrow`, debt-bearing `withdrawCollateral`, `liquidate`, `getHealthFactor`, `getCollateralValueInUsd`, and `getAccountInfo` revert fail-closed.

## Precision, Rounding & Bad Debt

### WAD Normalization & Interest Precision

- All USD and debt accounting uses `1e18` (`WAD`):
  - `collateralValueUsdWad = Math.mulDiv(amountWeth, ethUsdPrice, 1e8)`
  - `debtValueUsdWad = amountUsdc * 1e12`
- Simple non-compounding `5%` APR accrues on active `principalWad` only, stored as an exact integer numerator `interestScaled += principalWad * ANNUAL_INTEREST_RATE * elapsed` with scale `INTEREST_SCALE = 365 days * 1e18 = 3.1536e25`. Accrual checkpoint frequency introduces zero truncation drift.

### Rounding Policy

| Calculation | Function / Site | Direction | Rationale |
| --- | --- | --- | --- |
| Accrued interest (WAD) | `Math.ceilDiv(interestScaled, INTEREST_SCALE)` | Up | Protocol never loses fractional interest |
| Owed USDC (`repay`, `getDebtOwedUsdc`, `liquidate` cap) | `Math.ceilDiv(owedWad, USDC_TO_WAD)` | Up | Full settlement leaves zero unpaid dust |
| Collateral USD value | `Math.mulDiv(amountWeth, price, PRICE_PRECISION)` | Down | Never over-values collateral |
| Health Factor | `Math.mulDiv(collateralUsdWad, LIQUIDATION_THRESHOLD, activeDebtWad)` | Down | Borderline borrows/withdrawals cannot bypass `HF >= 1e18` |
| Collateral seized (solvent liquidation) | `Math.mulDiv(coverWad, BONUS_PRICE_SCALE, price)` | Down | Never over-seizes borrower WETH; reverts if `0` |
| Underwater justified debt & USDC paid | `Math.mulDiv(collateral, price, BONUS_PRICE_SCALE)` then `/ USDC_TO_WAD` | Down | Underwater liquidator never overpays beyond seized collateral |

### Bad Debt & Dust Write-Off

- Whenever `liquidate` reduces `position.collateralWeth` to `0` (underwater `justifiedWad < coverWad`, or exact collateral exhaustion with leftover debt), `_writeOffBadDebt` moves all remaining active debt into `position.badDebtWad` and `s_totalBadDebt`, zeroes `principalWad`, `interestScaled`, and `lastAccrualTimestamp`, and emits `BadDebtRecorded`.
- When underwater collateral justifies less than `1` micro-USDC (`usdcPaid == 0`), `liquidate` seizes the dust WETH, skips `i_usdc.safeTransferFrom` (avoiding zero-amount ERC-20 transfer issues), and writes off the full active debt.
- `badDebtWad` accrues no interest, is excluded from `healthFactor` (preventing re-liquidation), blocks new `borrow()` calls (`LendingVault__OutstandingBadDebt`), and remains voluntarily repayable via `repay()` after accrued interest and principal.
- Because accrued interest rounds up in WAD and owed USDC rounds up on settlement (while partial repayments cover interest first and retain any unpaid remainder in `principalWad`), repeated tiny `borrow` / `repay` cycles cannot extract free value or leave unpaid dust after full settlement.

## Known Accepted Trade-Offs

### Storage Packing Bounds (`StoredPosition`)

User positions are packed into 3 storage slots (while keeping the external `Position` ABI as `uint256` fields):

| Field | Storage Type | Slot | Checked Via | Max Value |
| --- | --- | --- | --- | --- |
| `collateralWeth` | `uint128` | 0 | `SafeCast.toUint128()` | `~3.40e20` WETH (`2^128 - 1` wei) |
| `principalWad` | `uint128` | 0 | `SafeCast.toUint128()` | `~3.40e20` USDC (`2^128 - 1` WAD) |
| `interestScaled` | `uint256` | 1 | Native Solidity `0.8` overflow check | Full 256-bit (kept `uint256` to hold `interestWad * 3.1536e25`) |
| `badDebtWad` | `uint128` | 2 | `SafeCast.toUint128()` | `~3.40e20` USDC (`2^128 - 1` WAD) |
| `lastAccrualTimestamp` | `uint64` | 2 | `SafeCast.toUint64()` | `~584 billion` years (`2^64 - 1` s) |

Exceeding a `SafeCast` bound reverts cleanly with `SafeCastOverflowedUintDowncast` rather than silently truncating. These bounds are accepted as unreachable under realistic WETH/USDC supplies and Unix timestamps.

### Scope Trade-Offs

- **No minimum borrow size:** Very small positions may be uneconomic to liquidate once gas is considered; sub-wei collateral seizures revert (`LendingVault__LiquidationAmountTooSmall`) until collateral drops underwater and triggers dust write-off.
- **Minimal architecture:** Single WETH/USDC market, fixed `5%` simple APR (no utilization-based interest rate model), no ERC-4626 LP shares, no repay-on-behalf, no governance, and no emergency pause.

## Verification Summary

Automated verification in `test/` (run with `forge test` and `forge coverage`):

- **Unit tests** (`test/unit/LendingVaultTest.t.sol`): `39` tests covering constructor validation, `Ownable2Step`, LP accounting, collateral/borrow/repay/liquidation math and exact `HF = 1e18` boundaries, non-compounding interest preservation across checkpoints, repeated tiny borrow/repay rounding cycles, dust write-offs, all `OracleLib` failure modes, CEI ordering, and `ReentrancyGuardTransient` across all 7 state-changing entrypoints.
- **Stateless fuzz tests** (`test/fuzz/LendingVaultFuzzTest.t.sol`): `9` tests (`1,000` runs each) covering decimal normalization, interest checkpoint invariance, borrow/withdraw HF boundaries, repayment allocation & dust-free settlement, repeated tiny borrow/repay cycles, liquidation seizure rounding & bad debt (including dust regime), multi-user accounting, and oracle staleness/bounds.
- **Stateful invariant tests** (`test/invariant/Invariants.t.sol` + `Handler.t.sol`): `5` invariants across `256` runs × `128` depth (`32,768` calls, `0` discards) verifying collateral solvency & user isolation, HF action boundaries, WETH/USDC conservation & LP balance-sheet solvency, zero arithmetic panics / debt & repayment consistency, and liquidation & bad-debt consistency.
- **Coverage (`src/`, via `forge coverage --ir-minimum`):**
  - `src/LendingVault.sol`: `100.00%` lines (`235/235`), `99.65%` statements (`282/283`), `98.00%` branches (`49/50`), `100.00%` functions (`26/26`) — the single uncovered branch/statement is the compile-time `CLOSE_FACTOR != WAD` fallback.
  - `src/libraries/OracleLib.sol`: `100.00%` lines (`15/15`), `100.00%` statements (`21/21`), `100.00%` branches (`6/6`), `100.00%` functions (`2/2`).

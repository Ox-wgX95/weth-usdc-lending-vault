# lending-vault — Architecture & Mathematical Specification

> Notation: `WAD = 1e18`. `ceilDiv(a, b) = (a + b - 1) / b` (computed with `Math.ceilDiv`). `mulDiv` is OpenZeppelin `Math.mulDiv` (full 512-bit intermediate precision, floor rounding).

---

## Directory Structure

```text
lending-vault/
├── docs/ARCHITECTURE.md
├── src/
│   ├── LendingVault.sol
│   ├── interfaces/AggregatorV3Interface.sol   # minimal local Chainlink price feed interface (5 functions)
│   └── libraries/OracleLib.sol
├── script/
│   ├── DeployLendingVault.s.sol
│   └── HelperConfig.s.sol
├── test/
│   ├── mocks/MockERC20.sol                     # configurable decimals (18 WETH / 6 USDC)
│   ├── mocks/MockV3Aggregator.sol              # configurable decimals + full round data
│   ├── unit/LendingVaultTest.t.sol
│   ├── fuzz/LendingVaultFuzzTest.t.sol
│   └── invariant/{Handler.t.sol, Invariants.t.sol}
├── lib/{forge-std, openzeppelin-contracts}
├── .github/workflows/test.yml
├── .env.example  .gitignore  foundry.toml  foundry.lock  README.md
```

Reentrancy-testing helpers (`CallbackERC20`) live in the test suite rather than `src/`.

## Dependencies

| Dependency | Version | Source | Used for |
|---|---|---|---|
| Solidity | `pragma ^0.8.24`, compiler pinned to `0.8.24` | `foundry.toml` `solc_version` | — |
| forge-std | `v1.18.0` (`429be6ed31a005436cf769b5919680a53d3cefac`) | git submodule | tests and scripts |
| OpenZeppelin Contracts | `v5.4.0` (`c64a1edb67b6e3f4a15cca8909c9482ad33a02b0`) | git submodule | `SafeERC20`, `IERC20`, `IERC20Metadata`, `ReentrancyGuard`, `Ownable2Step` (+ `Ownable` constructor), `Math`; `ERC20` (mocks only) |
| Chainlink | Local `src/interfaces/AggregatorV3Interface.sol` | in-repo | `decimals`, `description`, `version`, `getRoundData`, `latestRoundData` |

## State, Constants, Structs

### Constants (`LendingVault` & `OracleLib`)
| Name | Value | Meaning |
|---|---|---|
| `WAD` | `1e18` | internal fixed-point precision |
| `LIQUIDATION_THRESHOLD` | `0.8e18` | 80% |
| `LIQUIDATION_BONUS` | `0.05e18` | 5% |
| `CLOSE_FACTOR` | `1e18` | 100% of active debt can be covered in one transaction |
| `ANNUAL_INTEREST_RATE` | `0.05e18` | 5% APR, simple linear |
| `SECONDS_PER_YEAR` | `365 days` | `31,536,000` seconds |
| `INTEREST_SCALE` | `SECONDS_PER_YEAR * WAD` | `3.1536e25`; scale of the exact interest numerator |
| `MIN_HEALTH_FACTOR` | `1e18` | minimum post-action health factor |
| `PRICE_PRECISION` | `1e8` | Chainlink ETH/USD price scale |
| `USDC_TO_WAD` | `1e12` | 6 → 18 decimal conversion factor |
| `BONUS_PRICE_SCALE` | `(PRICE_PRECISION * (WAD + LIQUIDATION_BONUS)) / WAD` | `105_000_000` (`1.05e8`, private helper constant cancelling `WAD`) |
| `WETH_DECIMALS` / `USDC_DECIMALS` | `18` / `6` | validated in constructor |
| `ORACLE_TIMEOUT` / `OracleLib.TIMEOUT` | `3 hours` | maximum accepted oracle update age |
| `OracleLib.EXPECTED_DECIMALS` | `8` | validated in constructor and on every price read |

### Immutables
`IERC20 public immutable i_weth; IERC20 public immutable i_usdc; AggregatorV3Interface public immutable i_priceFeed;`

### Structs and Storage
```solidity
struct Position {
    uint256 collateralWeth;       // WETH wei (18 dec)
    uint256 principalWad;         // outstanding principal, USD-WAD (USDC * 1e12, may be fractional after repayments)
    uint256 interestScaled;       // accrued unpaid interest * INTEREST_SCALE (exact numerator)
    uint256 badDebtWad;           // written-off residual debt, USD-WAD, non-accruing
    uint256 lastAccrualTimestamp; // last checkpoint; 0 when the position has no active debt
}
mapping(address user => Position) private s_positions;

uint256 public s_availableLiquidity; // USDC units (6 dec) available to lend or for the owner to withdraw
uint256 public s_totalCollateral;    // sum of user collateralWeth
uint256 public s_totalPrincipal;     // sum of user principalWad
uint256 public s_totalBadDebt;       // sum of user badDebtWad
```

`AccountInfo` is the return type of `getAccountInfo`:
```solidity
struct AccountInfo {
    uint256 collateralWeth;
    uint256 principalWad;
    uint256 accruedInterestWad;
    uint256 badDebtWad;
    uint256 totalDebtWad;
    uint256 totalOwedUsdc;
    uint256 collateralValueUsdWad;
    uint256 healthFactor;
}
```

Terms: **active debt** = `principalWad + ceilDiv(interestScaled, INTEREST_SCALE)`, including interest accrued since the last checkpoint. **Total owed** = active debt + `badDebtWad`.

## Custom Errors
`LendingVault`:
- `LendingVault__ZeroAmount()`
- `LendingVault__ZeroAddress()`
- `LendingVault__InvalidTokenDecimals(address token, uint8 expected, uint8 actual)`
- `LendingVault__InsufficientCollateral(uint256 requested, uint256 available)`: withdrawing more than deposited (or `type(uint256).max` when `collateralWeth == 0`).
- `LendingVault__InsufficientLiquidity(uint256 requested, uint256 available)`: borrow or owner withdrawal larger than `s_availableLiquidity`.
- `LendingVault__HealthFactorTooLow(uint256 healthFactor)`: borrow or withdrawal would leave `HF < 1e18`.
- `LendingVault__PositionHealthy(uint256 healthFactor)`: liquidating a position with `HF >= 1e18`.
- `LendingVault__NoDebt()`: repaying with nothing owed.
- `LendingVault__OutstandingBadDebt(uint256 badDebtWad)`: borrowing while bad debt is outstanding.
- `LendingVault__LiquidationAmountTooSmall()`: sufficient-collateral liquidation whose computed seizure rounds to `0` wei.

`OracleLib`:
- `OracleLib__InvalidPrice(int256 answer)`
- `OracleLib__IncompleteRound(uint80 roundId, uint80 answeredInRound)`
- `OracleLib__InvalidTimestamp()`: `updatedAt == 0`.
- `OracleLib__FutureTimestamp(uint256 updatedAt, uint256 currentTime)`
- `OracleLib__StalePrice(uint256 updatedAt, uint256 currentTime)`
- `OracleLib__InvalidDecimals(uint8 expected, uint8 actual)`

`Ownable` contributes `OwnableUnauthorizedAccount(address)` and `OwnableInvalidOwner(address)`. `SafeERC20` contributes `SafeERC20FailedOperation(address)`.

## Events
```solidity
event CollateralDeposited(address indexed user, uint256 amountWeth);
event CollateralWithdrawn(address indexed user, uint256 amountWeth);
event Borrowed(address indexed user, uint256 amountUsdc);
event InterestAccrued(address indexed user, uint256 elapsed, uint256 accruedInterestWad);
event Repaid(address indexed user, uint256 amountUsdc, uint256 interestPaidWad, uint256 principalPaidWad, uint256 badDebtPaidWad);
event Liquidated(address indexed liquidator, address indexed borrower, uint256 debtCoveredUsdc, uint256 collateralSeized);
event BadDebtRecorded(address indexed borrower, uint256 badDebtWad);
event LiquiditySupplied(address indexed owner, uint256 amountUsdc);
event LiquidityWithdrawn(address indexed owner, uint256 amountUsdc);
```

`InterestAccrued` is emitted when `elapsed > 0` and `principalWad > 0`. Note that `elapsed` is the incremental time since `lastAccrualTimestamp`, whereas `accruedInterestWad` (`ceilDiv(position.interestScaled, INTEREST_SCALE)`) is the **cumulative unpaid interest** balance on the position after the checkpoint (not the incremental delta for `elapsed` alone). Off-chain indexers must treat `accruedInterestWad` as a running unpaid snapshot rather than summing it across checkpoints.

## External State-Changing Functions
```solidity
constructor(address weth, address usdc, address priceFeed, address initialOwner); // Ownable2Step; Ownable(initialOwner)
function depositCollateral(uint256 amountWeth) external nonReentrant;
function withdrawCollateral(uint256 amountWeth) external nonReentrant;            // type(uint256).max = withdraw full collateral balance
function borrow(uint256 amountUsdc) external nonReentrant;
function repay(uint256 amountUsdc) external nonReentrant;                         // type(uint256).max = repay everything owed
function liquidate(address borrower, uint256 debtToCoverUsdc) external nonReentrant; // type(uint256).max = cover maximum possible
function supplyLiquidity(uint256 amountUsdc) external nonReentrant onlyOwner;
function withdrawLiquidity(uint256 amountUsdc) external nonReentrant onlyOwner;
```
The constructor reverts on any zero address, if `decimals()` is not `18` for WETH or `6` for USDC, or if the price feed's decimals are not `8` (`OracleLib.checkDecimals`).

## View Functions
```solidity
function getPosition(address user) external view returns (Position memory);       // raw stored fields, never calls oracle
function getHealthFactor(address user) external view returns (uint256);           // skips oracle when active debt is zero
function getAccruedDebt(address user) external view returns (uint256);            // active debt in USD-WAD incl. pending interest, never calls oracle
function getDebtOwedUsdc(address user) external view returns (uint256);           // exact USDC repay(type(uint256).max) pulls now, never calls oracle
function getCollateralValueInUsd(address user) external view returns (uint256);   // USD-WAD, requires a valid oracle
function getAccountInfo(address user) external view returns (AccountInfo memory); // full snapshot incl. pending interest, requires a valid oracle
```
`OracleLib` exposes `getValidatedPrice(AggregatorV3Interface feed) internal view returns (uint256 price)` and `checkDecimals(AggregatorV3Interface feed) internal view`.

## Decimal Normalization
| Quantity | Formula | Rounding |
|---|---|---|
| WETH → USD-WAD | `mulDiv(amountWeth, price, 1e8)` | floor (collateral is never over-valued) |
| USDC → USD-WAD | `amountUsdc * 1e12` | exact |
| USD-WAD → USDC owed | `ceilDiv(wad, 1e12)` | up (the protocol never under-collects) |
| USD-WAD → WETH seized | `mulDiv(wad, BONUS_PRICE_SCALE, price)` | floor (never over-seizes) |
| WETH → USD-WAD justified (liquidation) | `mulDiv(collateral, price, BONUS_PRICE_SCALE)` | floor |

Here `BONUS_PRICE_SCALE = (1e8 * (1e18 + 0.05e18)) / 1e18 = 105_000_000`, cancelling the common `WAD` factor from numerator and denominator without precision loss.

**USDC peg assumption:** 1 USDC = 1 USD, with no USDC/USD oracle. If USDC trades below \$1, debt is over-valued and positions become liquidatable earlier. If USDC trades above \$1, debt is under-valued, delaying liquidations and increasing bad-debt risk.

## Numerical Examples
1. **1 WETH at \$2,000:** `1e18 * 2000e8 / 1e8 = 2000e18`.
2. **1,000 USDC debt:** `1000e6 * 1e12 = 1000e18`.
3. **Base collateral:** `1000e18 * 1e8 / 2000e8 = 0.5e18` (0.5 WETH).
4. **With 5% bonus:** `1000e18 * 105_000_000 / 2000e8 = 0.525e18` (0.525 WETH, single `mulDiv` with no intermediate truncation).
5. **Interest on 1,000 USDC for 1 hour at 5%:** numerator `1000e18 * 0.05e18 * 3600 = 1.8e41`. `1.8e41 / 3.1536e25 = 5,707,762,557,077,625.57…` wei. Stored as `interestScaled = 1.8e41`. Owed as `ceil = 5,707,762,557,077,626` WAD (`ceilDiv(…, 1e12) = 5,708` micro-USDC = **0.005708 USDC**). Full repay after 1 hour pulls **1,000.005708 USDC**. One year accrues `50e18` (`50 USDC`).
6. **Borrow boundary:** 1 WETH at \$2,000 allows a maximum debt of `1,600 USDC` (`HF = 2000e18 * 0.8e18 / 1600e18 = 1e18`). `1,600.000001 USDC` gives `HF < 1e18` and reverts. One second later, accrued interest pushes `HF < 1e18`.
7. **Partial liquidation:** 1 WETH, `1,600 USDC` debt, price falls to \$1,900 (`HF = 0.95e18`). Covering `1,000 USDC` seizes `0.552631578947368421` WETH, leaving `0.447368421052631579` WETH and `600 USDC` debt (`HF = 1.133333333333333333e18`).
8. **Insufficient collateral:** 1 WETH, `1,600 USDC` debt, price falls to \$1,500 (`HF = 0.75e18`). `justifiedWad = mulDiv(1e18, 1500e8, 105_000_000) = 1,428.571428571428571428e18 < 1600e18`. All `1 WETH` is seized; the liquidator pays `floor(justifiedWad / 1e12) = 1,428.571428 USDC`; uncovered bad debt recorded = **171.428572e18** (`171.428572 USDC`).

## Non-Compounding Interest Design
The linear interest formula is `interest = principal * APR * dt / (365 days * 1e18)` with denominator `INTEREST_SCALE = 3.1536e25`. Truncating on every checkpoint would erode fractional interest; rounding up on every checkpoint would inflate debt across frequent interactions.

**Exact numerator storage:** At each checkpoint:
```text
interestScaled += principalWad * ANNUAL_INTEREST_RATE * (block.timestamp - lastAccrualTimestamp);
lastAccrualTimestamp = block.timestamp;
```
- **Internal precision:** interest is stored as `interestScaled / INTEREST_SCALE` USD-WAD with no division during accrual. Splitting an interval across any number of checkpoints yields a bit-identical result to a single checkpoint (`sum(p * r * dt_i) = p * r * sum(dt_i)`).
- **Non-compounding:** only `principalWad` is multiplied by the rate; `interestScaled` is never capitalized into `principalWad`.
- **Checkpoints (`_accrueInterest`):** run at the start of `borrow`, `repay`, `withdrawCollateral`, and `liquidate`. Not needed in `depositCollateral`, which does not read or modify debt. If `principalWad == 0` accrual is a no-op (`lastAccrualTimestamp` stays `0`); `borrow` sets `lastAccrualTimestamp = block.timestamp` when principal becomes non-zero.
- **Overflow bounds:** for `principalWad <= 1e29` WAD (\$100B), `rate = 5e16`, and `dt <= 3.2e9` s (100 years), each increment is `<= 1.6e55 << type(uint256).max` (`~1.15e77`).

### Repayment Allocation: Interest → Principal → Bad Debt
`repay(amountUsdc)` reverts `ZeroAmount` if `0`, accrues interest, computes `owedWad = activeDebt + badDebt` (reverting `NoDebt` if `0`), and `owedUsdc = ceilDiv(owedWad, 1e12)`.
- **Full repay (`amountUsdc >= owedUsdc`, including `type(uint256).max`):** pulls `owedUsdc`, zeroes `principalWad`, `interestScaled`, `badDebtWad`, and `lastAccrualTimestamp`, and updates global totals. No dust remains; the `< 1e12` WAD (`< 0.000001 USDC`) settlement rounding excess stays in the vault.
- **Partial repay (`amountUsdc < owedUsdc`):** `repayWad = amountUsdc * 1e12`, `interestWad = ceilDiv(interestScaled, INTEREST_SCALE)`.
  - If `repayWad < interestWad`: `interestScaled -= repayWad * INTEREST_SCALE` (exact; `principalWad` untouched).
  - Otherwise: `interestScaled = 0`, remainder reduces `principalWad`, and any further remainder reduces `badDebtWad`.
  - Because `repayWad <= (owedUsdc - 1) * 1e12 < owedWad`, partial repayment never zeroes the position or underflows.
- `_applyPayment` (interest → principal) is shared between `repay` and `liquidate`.

## Precision Preservation Strategy
- No rounding during accrual.
- Every boundary rounding direction favors vault solvency:
  - Viewed and owed debt rounds up (`<= 1` wei WAD).
  - Owed USDC rounds up (`< 1` micro-USDC).
  - Collateral USD value rounds down.
  - Health factor rounds down.
  - Seized collateral rounds down.
  - USDC justified by insufficient collateral rounds down so the liquidator never pays more than the seized collateral justifies.
- `Math.mulDiv` handles scaled products without intermediate overflow or double truncation.

## Health Factor
`HF = mulDiv(collateralValueUsdWad, LIQUIDATION_THRESHOLD, activeDebtWad)`, rounded down.
- `activeDebtWad == 0` returns `type(uint256).max` without querying the oracle.
- `HF >= 1e18` is healthy; `HF < 1e18` is liquidatable.
- `borrow` and `withdrawCollateral` revert with `HealthFactorTooLow` if post-action `HF < 1e18` (`HF == 1e18` is allowed).
- `withdrawCollateral` with zero active debt (including `withdrawCollateral(type(uint256).max)`) and `getPosition(user)` make no oracle calls, so debt-free users and on-chain integrations can always inspect and withdraw full collateral during an oracle outage.
- `badDebtWad` is excluded from `HF`; `borrow` reverts with `OutstandingBadDebt` while `badDebtWad > 0`.

## Liquidation (100% Close Factor)
`liquidate(borrower, debtToCoverUsdc)`:
1. Revert `ZeroAmount` if `debtToCoverUsdc == 0`.
2. Accrue `borrower`. Revert `PositionHealthy(type(uint256).max)` if `activeDebtWad == 0` (including positions holding only `badDebtWad`). Read validated price and revert `PositionHealthy(hf)` if `hf >= 1e18`.
3. `maxCoverWad = CLOSE_FACTOR == WAD ? activeDebtWad : mulDiv(activeDebtWad, CLOSE_FACTOR, WAD)`. `maxCoverUsdc = ceilDiv(maxCoverWad, 1e12)`.
4. `usdcPaid = min(debtToCoverUsdc, maxCoverUsdc)`. `coverWad = min(usdcPaid * 1e12, maxCoverWad)`.
5. Compute `justifiedWad = mulDiv(collateral, price, BONUS_PRICE_SCALE)`. Because `coverWad` is an integer, `justifiedWad < coverWad` holds if and only if `collateral * price < coverWad * BONUS_PRICE_SCALE`:
   - **Insufficient collateral (`justifiedWad < coverWad`):**
     - `collateralSeized = collateral` (all remaining collateral).
     - `usdcPaid = justifiedWad / 1e12` (floor to 6-decimal USDC).
     - `coverWad = usdcPaid * 1e12` (`usdcPaid < debtToCoverUsdc` and `coverWad <= justifiedWad < activeDebtWad`).
   - **Sufficient collateral (`justifiedWad >= coverWad`):**
     - `collateralSeized = mulDiv(coverWad, BONUS_PRICE_SCALE, price)` (floor, guaranteed `<= collateral`).
     - If `collateralSeized == 0`, revert `LiquidationAmountTooSmall`.
6. Apply `coverWad` via `_applyPayment` (interest → principal), reduce `position.collateralWeth` and `s_totalCollateral` by `collateralSeized`, and if `position.collateralWeth == 0` move any remaining active debt into `badDebtWad` (`_writeOffBadDebt`).
7. Increase `s_availableLiquidity += usdcPaid`, emit `Liquidated`, pull `usdcPaid` USDC from liquidator (skipped when `usdcPaid == 0`), and transfer `collateralSeized` WETH to liquidator.

Note: when a position's collateral ratio is below `105%`, a partial liquidation reduces its health factor; full 100% coverage is permitted in a single call. Self-liquidation is permitted (blocking `msg.sender == borrower` is trivially bypassed via a second address and is economically neutral).

## Bad Debt Policy
1. When `justifiedWad < coverWad`, all remaining collateral is seized and the liquidator pays only `floor(justifiedWad / 1e12)` USDC.
2. Uncovered active debt moves into `Position.badDebtWad` and `s_totalBadDebt`, zeroes `principalWad`, `interestScaled`, and `lastAccrualTimestamp`, and emits `BadDebtRecorded`.
3. Bad debt does not accrue interest.
4. Bad debt remains voluntarily repayable via `repay` (allocated after interest and principal). Recovered USDC increases `s_availableLiquidity` and decreases `s_totalBadDebt`.
5. While `badDebtWad > 0`, `borrow` is blocked (`OutstandingBadDebt`). Depositing and withdrawing collateral remain allowed because written-off bad debt is unsecured. Invariant: `badDebtWad > 0 => principalWad == 0 && interestScaled == 0`.
6. **Sub-micro-USDC dust collateral (`justifiedWad < 1e12` and `justifiedWad < coverWad`):** `usdcPaid` floors to `0`, the USDC `safeTransferFrom` is skipped, the liquidator receives the dust collateral, and all remaining active debt is recorded as bad debt so underwater dust positions never remain stuck accruing interest.

## Available Liquidity
`s_availableLiquidity` tracks lendable/withdrawable USDC explicitly (6 decimals):
- Increased by `supplyLiquidity`, `repay` (`paymentUsdc`), and `liquidate` (`usdcPaid`).
- Decreased by `borrow` and `withdrawLiquidity` (reverting `InsufficientLiquidity` if exceeded).
- Accrued uncollected interest is not counted as liquidity.
- Invariants: `s_availableLiquidity <= usdc.balanceOf(vault)` and `s_totalCollateral <= weth.balanceOf(vault)`.
- Unsolicited direct ERC-20 transfers are ignored by accounting and remain locked (`balance - tracked = donations`).
- LP balance-sheet solvency invariant: `(s_availableLiquidity + ownerWithdrawnUsdc) * 1e12 + s_totalPrincipal + s_totalBadDebt >= ownerSuppliedUsdc * 1e12`.

## Oracle Validation (`OracleLib.getValidatedPrice`)
`checkDecimals(feed)` runs first (`feed.decimals() == 8`, else `InvalidDecimals`; also checked in the constructor), followed by `(roundId, answer, , updatedAt, answeredInRound) = feed.latestRoundData()`:
1. `answer > 0`, else `InvalidPrice`.
2. `updatedAt != 0`, else `InvalidTimestamp`.
3. `updatedAt <= block.timestamp`, else `FutureTimestamp` (prevents underflow in staleness subtraction).
4. `answeredInRound >= roundId`, else `IncompleteRound`.
5. `block.timestamp - updatedAt <= TIMEOUT` (`3 hours`), else `StalePrice`.

Actions requiring a valid oracle: `borrow`, `liquidate`, `withdrawCollateral` while active debt exists, `getHealthFactor` while active debt exists, `getCollateralValueInUsd`, and `getAccountInfo`. Actions independent of the oracle: `depositCollateral`, `repay`, debt-free `withdrawCollateral`, `supplyLiquidity`, `withdrawLiquidity`, `getPosition`, `getAccruedDebt`, `getDebtOwedUsdc`, and debt-free `getHealthFactor`.

Limitations: single immutable feed, no fallback oracle, no `minAnswer`/`maxAnswer` circuit-breaker check, and no L2 sequencer uptime check.

## CEI, Reentrancy & Access Control
- Every state-changing external function uses `nonReentrant` and completes all state updates before external token transfers (`SafeERC20`).
- In `liquidate`, the inbound USDC pull (`safeTransferFrom`) executes before the outbound WETH push (`safeTransfer`).
- Views read mid-callback observe consistent post-effect storage.
- `Ownable2Step` restricts `supplyLiquidity` and `withdrawLiquidity` to `owner()`. The owner cannot seize user collateral, alter protocol constants, replace the oracle, or pause user actions. Calling `renounceOwnership` is not disabled and would permanently freeze LP supply/withdrawal.

## Deployment Configuration (`DeployLendingVault` & `HelperConfig`)
- Both scripts use parameterless `vm.startBroadcast()` so Foundry CLI signer flags (`--private-key`, `--account`, `--ledger`) resolve the broadcaster cleanly.
- **Local Anvil (`block.chainid == 31337`):** automatically deploys `MockERC20` WETH (`18` dec), `MockERC20` USDC (`6` dec), and `MockV3Aggregator` (`8` dec, initial price `2000e8`), setting `initialOwner = vm.envOr("OWNER_ADDRESS", defaultOwner)` where `defaultOwner` is the caller of `DeployLendingVault.run()`.
- **Non-Anvil networks:** reads `WETH_ADDRESS`, `USDC_ADDRESS`, `ETH_USD_PRICE_FEED`, and `OWNER_ADDRESS` via `vm.envAddress(...)` (documented in `.env.example`), avoiding script-level `msg.sender` (`DEFAULT_SENDER`) pitfalls on live deployments.

## Risks, Assumptions & Trade-offs
- **1 USDC = \$1 peg assumption:** no USDC/USD price feed.
- **Single oracle & gap risk:** oracle outages pause liquidations; sharp price drops can create bad debt absorbed by the owner (sole LP), as there is no insurance fund.
- **Unsupported token behaviors:** fee-on-transfer, rebasing, ERC-777 hook, and blocklisting/pausable tokens (real USDC blocklisting a borrower, liquidator, or the vault would block transfers).
- **Minimal scope:** fixed 5% simple APR (no utilization-based IRM), single collateral/borrow pair, no ERC-4626 shares, no governance, no pause, no minimum borrow size (sub-wei-collateral healthy-to-unhealthy boundary positions worth `< 1` wei of WETH cannot be seized until collateral value drops below debt + bonus, and tiny positions may be uneconomic to liquidate for gas), and no repay-on-behalf.

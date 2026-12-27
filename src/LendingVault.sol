// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {AggregatorV3Interface} from "./interfaces/AggregatorV3Interface.sol";
import {OracleLib} from "./libraries/OracleLib.sol";

/// @title LendingVault
/// @notice Overcollateralized WETH/USDC lending vault with fixed 5% simple APR.
/// @dev Internal USD and debt accounting uses 18-decimal WAD assuming 1 USDC = 1 USD.
///      Accrued interest is stored as an exact numerator (`interestScaled = interestWad * INTEREST_SCALE`)
///      so checkpoint frequency never introduces rounding drift.
contract LendingVault is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using OracleLib for AggregatorV3Interface;
    using SafeCast for uint256;

    // Packed into 3 storage slots (down from 5) while keeping `Position` external ABI as uint256 fields.
    struct StoredPosition {
        uint128 collateralWeth; // slot 0
        uint128 principalWad; // slot 0
        uint256 interestScaled; // slot 1: exact numerator = interestWad * INTEREST_SCALE
        uint128 badDebtWad; // slot 2: written-off debt; frozen (no interest) and excluded from HF
        uint64 lastAccrualTimestamp; // slot 2: 0 when no active principal exists
    }

    struct Position {
        uint256 collateralWeth;
        uint256 principalWad;
        uint256 interestScaled;
        uint256 badDebtWad;
        uint256 lastAccrualTimestamp;
    }

    struct AccountInfo {
        uint256 collateralWeth;
        uint256 principalWad;
        uint256 accruedInterestWad; // includes pending accrual, rounded up
        uint256 badDebtWad;
        uint256 totalDebtWad; // active debt only (excludes badDebtWad)
        uint256 totalOwedUsdc; // active + bad debt, rounded up to USDC precision
        uint256 collateralValueUsdWad; // rounded down
        uint256 healthFactor; // type(uint256).max when active debt is zero
    }

    error LendingVault__ZeroAmount();
    error LendingVault__ZeroAddress();
    error LendingVault__InvalidTokenDecimals(address token, uint8 expected, uint8 actual);
    error LendingVault__InsufficientCollateral(uint256 requested, uint256 available);
    error LendingVault__InsufficientLiquidity(uint256 requested, uint256 available);
    error LendingVault__HealthFactorTooLow(uint256 healthFactor);
    error LendingVault__PositionHealthy(uint256 healthFactor);
    error LendingVault__NoDebt();
    error LendingVault__OutstandingBadDebt(uint256 badDebtWad);
    error LendingVault__LiquidationAmountTooSmall();

    event CollateralDeposited(address indexed user, uint256 amountWeth);
    event CollateralWithdrawn(address indexed user, uint256 amountWeth);
    event Borrowed(address indexed user, uint256 amountUsdc);
    // `accruedInterestWad` is the cumulative unpaid interest balance (rounded up), not the incremental delta.
    event InterestAccrued(address indexed user, uint256 elapsed, uint256 accruedInterestWad);
    event Repaid(
        address indexed user,
        uint256 amountUsdc,
        uint256 interestPaidWad,
        uint256 principalPaidWad,
        uint256 badDebtPaidWad
    );
    event Liquidated(
        address indexed liquidator, address indexed borrower, uint256 debtCoveredUsdc, uint256 collateralSeized
    );
    event BadDebtRecorded(address indexed borrower, uint256 badDebtWad);
    event LiquiditySupplied(address indexed owner, uint256 amountUsdc);
    event LiquidityWithdrawn(address indexed owner, uint256 amountUsdc);

    uint256 public constant WAD = 1e18;
    uint256 public constant LIQUIDATION_THRESHOLD = 0.8e18;
    uint256 public constant LIQUIDATION_BONUS = 0.05e18;
    uint256 public constant CLOSE_FACTOR = 1e18;
    uint256 public constant ANNUAL_INTEREST_RATE = 0.05e18;
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    uint256 public constant INTEREST_SCALE = SECONDS_PER_YEAR * WAD;
    uint256 public constant MIN_HEALTH_FACTOR = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant USDC_TO_WAD = 1e12;
    uint8 public constant WETH_DECIMALS = 18;
    uint8 public constant USDC_DECIMALS = 6;
    uint256 public constant ORACLE_TIMEOUT = OracleLib.TIMEOUT;
    // Pre-cancelled (PRICE_PRECISION * (WAD + LIQUIDATION_BONUS)) / WAD = 1.05e8 for single-mulDiv conversions.
    uint256 private constant BONUS_PRICE_SCALE = (PRICE_PRECISION * (WAD + LIQUIDATION_BONUS)) / WAD;

    IERC20 public immutable i_weth;
    IERC20 public immutable i_usdc;
    AggregatorV3Interface public immutable i_priceFeed;

    mapping(address user => StoredPosition) private s_positions;

    // Tracked explicitly so unsolicited USDC transfers cannot inflate lendable or withdrawable liquidity.
    uint256 public s_availableLiquidity;
    uint256 public s_totalCollateral;
    uint256 public s_totalPrincipal;
    uint256 public s_totalBadDebt;

    /// @notice Deploys the vault after validating WETH (18), USDC (6), and ETH/USD feed (8) decimals.
    /// @param weth WETH token address.
    /// @param usdc USDC token address.
    /// @param priceFeed Chainlink ETH/USD aggregator address.
    /// @param initialOwner Owner and sole liquidity provider.
    constructor(address weth, address usdc, address priceFeed, address initialOwner) Ownable(initialOwner) {
        if (weth == address(0) || usdc == address(0) || priceFeed == address(0)) revert LendingVault__ZeroAddress();
        _checkTokenDecimals(weth, WETH_DECIMALS);
        _checkTokenDecimals(usdc, USDC_DECIMALS);
        AggregatorV3Interface(priceFeed).checkDecimals();

        i_weth = IERC20(weth);
        i_usdc = IERC20(usdc);
        i_priceFeed = AggregatorV3Interface(priceFeed);
    }

    /// @notice Deposits WETH collateral for the caller.
    /// @param amountWeth Amount of WETH (18 decimals).
    function depositCollateral(uint256 amountWeth) external nonReentrant {
        if (amountWeth == 0) revert LendingVault__ZeroAmount();

        StoredPosition storage position = s_positions[msg.sender];
        position.collateralWeth = (uint256(position.collateralWeth) + amountWeth).toUint128();
        s_totalCollateral += amountWeth;
        emit CollateralDeposited(msg.sender, amountWeth);

        i_weth.safeTransferFrom(msg.sender, address(this), amountWeth);
    }

    /// @notice Withdraws WETH collateral while maintaining HF >= 1e18 if active debt exists.
    /// @param amountWeth Amount of WETH (18 decimals), or `type(uint256).max` for the full balance.
    function withdrawCollateral(uint256 amountWeth) external nonReentrant {
        if (amountWeth == 0) revert LendingVault__ZeroAmount();
        StoredPosition storage position = s_positions[msg.sender];
        uint256 collateral = position.collateralWeth;
        if (amountWeth == type(uint256).max) {
            if (collateral == 0) revert LendingVault__InsufficientCollateral(amountWeth, 0);
            amountWeth = collateral;
        } else if (amountWeth > collateral) {
            revert LendingVault__InsufficientCollateral(amountWeth, collateral);
        }

        (uint256 principalWad, uint256 interestScaled) = _accrueInterest(msg.sender, position);
        uint256 newCollateral;
        unchecked {
            // Safe: amountWeth <= collateral checked above.
            newCollateral = collateral - amountWeth;
        }
        // Safe: newCollateral <= collateral <= type(uint128).max.
        // forge-lint: disable-next-line(unsafe-typecast)
        position.collateralWeth = uint128(newCollateral);
        s_totalCollateral -= amountWeth;
        _revertIfHealthFactorTooLow(newCollateral, principalWad, interestScaled);
        // forge-lint: disable-next-line(reentrancy-events)
        emit CollateralWithdrawn(msg.sender, amountWeth);

        i_weth.safeTransfer(msg.sender, amountWeth);
    }

    /// @notice Borrows USDC against deposited WETH collateral.
    /// @param amountUsdc Amount of USDC (6 decimals).
    function borrow(uint256 amountUsdc) external nonReentrant {
        if (amountUsdc == 0) revert LendingVault__ZeroAmount();
        StoredPosition storage position = s_positions[msg.sender];
        uint256 badDebtWad = position.badDebtWad;
        if (badDebtWad != 0) revert LendingVault__OutstandingBadDebt(badDebtWad);
        uint256 available = s_availableLiquidity;
        if (amountUsdc > available) revert LendingVault__InsufficientLiquidity(amountUsdc, available);

        (uint256 principalWad, uint256 interestScaled) = _accrueInterest(msg.sender, position);
        uint256 amountWad = amountUsdc * USDC_TO_WAD;
        uint256 newPrincipalWad = principalWad + amountWad;
        position.principalWad = newPrincipalWad.toUint128();
        if (principalWad == 0) {
            position.lastAccrualTimestamp = block.timestamp.toUint64();
        }
        s_totalPrincipal += amountWad;
        unchecked {
            // Safe: amountUsdc <= available checked above.
            s_availableLiquidity = available - amountUsdc;
        }
        _revertIfHealthFactorTooLow(position.collateralWeth, newPrincipalWad, interestScaled);
        // forge-lint: disable-next-line(reentrancy-events)
        emit Borrowed(msg.sender, amountUsdc);

        i_usdc.safeTransfer(msg.sender, amountUsdc);
    }

    /// @notice Repays debt in strict order: accrued interest, principal, then bad debt.
    /// @param amountUsdc Amount of USDC (6 decimals), or `type(uint256).max` to settle in full without dust.
    function repay(uint256 amountUsdc) external nonReentrant {
        if (amountUsdc == 0) revert LendingVault__ZeroAmount();
        StoredPosition storage position = s_positions[msg.sender];
        (uint256 principalWad, uint256 interestScaled) = _accrueInterest(msg.sender, position);

        uint256 interestWad = Math.ceilDiv(interestScaled, INTEREST_SCALE);
        uint256 badDebtWad = position.badDebtWad;
        uint256 owedUsdc;
        {
            uint256 owedWad = principalWad + interestWad + badDebtWad;
            if (owedWad == 0) revert LendingVault__NoDebt();
            // Round up to USDC so full settlement leaves zero dust; sub-micro-USDC excess stays in the vault.
            owedUsdc = Math.ceilDiv(owedWad, USDC_TO_WAD);
        }

        uint256 interestPaidWad;
        uint256 principalPaidWad;
        uint256 badDebtPaidWad = 0;
        if (amountUsdc >= owedUsdc) {
            amountUsdc = owedUsdc;
            interestPaidWad = interestWad;
            principalPaidWad = principalWad;
            badDebtPaidWad = badDebtWad;
            if (principalWad != 0) {
                s_totalPrincipal -= principalWad;
                position.principalWad = 0;
                position.lastAccrualTimestamp = 0;
            }
            if (interestScaled != 0) {
                position.interestScaled = 0;
            }
            if (badDebtWad != 0) {
                s_totalBadDebt -= badDebtWad;
                position.badDebtWad = 0;
            }
        } else {
            // amountUsdc < owedUsdc implies amountUsdc * USDC_TO_WAD < owedWad, preventing underflow.
            (interestPaidWad, principalPaidWad, badDebtPaidWad) =
                _applyPayment(position, principalWad, interestScaled, interestWad, amountUsdc * USDC_TO_WAD);
            if (badDebtPaidWad != 0) {
                uint256 newBadDebt;
                unchecked {
                    // Safe: partial repay satisfies badDebtPaidWad < badDebtWad.
                    newBadDebt = badDebtWad - badDebtPaidWad;
                }
                // Safe: newBadDebt < badDebtWad <= type(uint128).max.
                // forge-lint: disable-next-line(unsafe-typecast)
                position.badDebtWad = uint128(newBadDebt);
                s_totalBadDebt -= badDebtPaidWad;
            }
        }

        s_availableLiquidity += amountUsdc;
        // forge-lint: disable-next-line(reentrancy-events)
        emit Repaid(msg.sender, amountUsdc, interestPaidWad, principalPaidWad, badDebtPaidWad);

        i_usdc.safeTransferFrom(msg.sender, address(this), amountUsdc);
    }

    /// @notice Liquidates an unhealthy position (HF < 1e18), seizing collateral plus a 5% bonus.
    /// @param borrower Account to liquidate.
    /// @param debtToCoverUsdc Max USDC (6 decimals) to cover, or `type(uint256).max` to cover all possible debt.
    function liquidate(address borrower, uint256 debtToCoverUsdc) external nonReentrant {
        if (debtToCoverUsdc == 0) revert LendingVault__ZeroAmount();
        StoredPosition storage position = s_positions[borrower];
        (uint256 principalWad, uint256 interestScaled) = _accrueInterest(borrower, position);

        uint256 interestWad = Math.ceilDiv(interestScaled, INTEREST_SCALE);
        uint256 activeDebtWad = principalWad + interestWad;
        if (activeDebtWad == 0) revert LendingVault__PositionHealthy(type(uint256).max);
        uint256 price = i_priceFeed.getValidatedPrice();
        uint256 collateral = position.collateralWeth;
        {
            uint256 healthFactor = _calculateHealthFactor(_getUsdValue(collateral, price), activeDebtWad);
            if (healthFactor >= MIN_HEALTH_FACTOR) revert LendingVault__PositionHealthy(healthFactor);
        }

        (uint256 usdcPaid, uint256 coverWad, uint256 collateralSeized) =
            _calculateLiquidationAmounts(debtToCoverUsdc, activeDebtWad, collateral, price);

        (, uint256 principalPaidWad,) = _applyPayment(position, principalWad, interestScaled, interestWad, coverWad);
        uint256 newCollateral;
        unchecked {
            // Safe: _calculateLiquidationAmounts guarantees collateralSeized <= collateral.
            newCollateral = collateral - collateralSeized;
        }
        // Safe: newCollateral <= collateral <= type(uint128).max.
        // forge-lint: disable-next-line(unsafe-typecast)
        position.collateralWeth = uint128(newCollateral);
        s_totalCollateral -= collateralSeized;
        if (newCollateral == 0) {
            uint256 remainingPrincipal;
            unchecked {
                // Safe: principalPaidWad <= principalWad in _applyPayment.
                remainingPrincipal = principalWad - principalPaidWad;
            }
            _writeOffBadDebt(borrower, position, remainingPrincipal);
        }
        if (usdcPaid != 0) s_availableLiquidity += usdcPaid;
        // forge-lint: disable-next-line(reentrancy-events)
        emit Liquidated(msg.sender, borrower, usdcPaid, collateralSeized);

        // Skip zero-amount USDC pull during sub-micro-USDC dust write-offs.
        if (usdcPaid != 0) i_usdc.safeTransferFrom(msg.sender, address(this), usdcPaid);
        if (collateralSeized != 0) i_weth.safeTransfer(msg.sender, collateralSeized);
    }

    /// @notice Supplies USDC liquidity to the vault (owner only).
    /// @param amountUsdc Amount of USDC (6 decimals).
    function supplyLiquidity(uint256 amountUsdc) external nonReentrant onlyOwner {
        if (amountUsdc == 0) revert LendingVault__ZeroAmount();

        s_availableLiquidity += amountUsdc;
        emit LiquiditySupplied(msg.sender, amountUsdc);

        i_usdc.safeTransferFrom(msg.sender, address(this), amountUsdc);
    }

    /// @notice Withdraws available USDC liquidity from the vault (owner only).
    /// @param amountUsdc Amount of USDC (6 decimals), at most `s_availableLiquidity`.
    function withdrawLiquidity(uint256 amountUsdc) external nonReentrant onlyOwner {
        if (amountUsdc == 0) revert LendingVault__ZeroAmount();
        uint256 available = s_availableLiquidity;
        if (amountUsdc > available) revert LendingVault__InsufficientLiquidity(amountUsdc, available);

        unchecked {
            // Safe: amountUsdc <= available checked above.
            s_availableLiquidity = available - amountUsdc;
        }
        emit LiquidityWithdrawn(msg.sender, amountUsdc);

        i_usdc.safeTransfer(msg.sender, amountUsdc);
    }

    /// @notice Returns the account's health factor (WAD), or `type(uint256).max` when active debt is zero.
    /// @param user Account to query.
    /// @return Health factor in WAD.
    function getHealthFactor(address user) external view returns (uint256) {
        StoredPosition storage position = s_positions[user];
        uint256 principalWad = position.principalWad;
        uint256 activeDebtWad = _activeDebtWad(principalWad, _pendingInterestScaled(position, principalWad));
        if (activeDebtWad == 0) return type(uint256).max;
        uint256 price = i_priceFeed.getValidatedPrice();
        return _calculateHealthFactor(_getUsdValue(position.collateralWeth, price), activeDebtWad);
    }

    /// @notice Returns active debt (principal + accrued interest, rounded up), excluding bad debt.
    /// @param user Account to query.
    /// @return Active debt in USD-WAD.
    function getAccruedDebt(address user) external view returns (uint256) {
        StoredPosition storage position = s_positions[user];
        uint256 principalWad = position.principalWad;
        return _activeDebtWad(principalWad, _pendingInterestScaled(position, principalWad));
    }

    /// @notice Returns the USD-WAD value of the user's collateral (rounded down).
    /// @param user Account to query.
    /// @return Collateral value in USD-WAD.
    function getCollateralValueInUsd(address user) external view returns (uint256) {
        return _getUsdValue(s_positions[user].collateralWeth, i_priceFeed.getValidatedPrice());
    }

    /// @notice Returns the exact USDC amount `repay(type(uint256).max)` would pull now.
    /// @param user Account to query.
    /// @return Total owed (active + bad debt) in USDC units, rounded up.
    function getDebtOwedUsdc(address user) external view returns (uint256) {
        StoredPosition storage position = s_positions[user];
        uint256 principalWad = position.principalWad;
        uint256 owedWad =
            _activeDebtWad(principalWad, _pendingInterestScaled(position, principalWad)) + position.badDebtWad;
        return Math.ceilDiv(owedWad, USDC_TO_WAD);
    }

    /// @notice Returns raw stored position fields without calling the oracle.
    /// @param user Account to query.
    /// @return Stored position struct (pending interest since `lastAccrualTimestamp` not included).
    function getPosition(address user) external view returns (Position memory) {
        StoredPosition storage position = s_positions[user];
        return Position({
            collateralWeth: position.collateralWeth,
            principalWad: position.principalWad,
            interestScaled: position.interestScaled,
            badDebtWad: position.badDebtWad,
            lastAccrualTimestamp: position.lastAccrualTimestamp
        });
    }

    /// @notice Returns a full account snapshot including pending interest and oracle valuation.
    /// @param user Account to query.
    /// @return info Account snapshot.
    function getAccountInfo(address user) external view returns (AccountInfo memory info) {
        StoredPosition storage position = s_positions[user];
        uint256 price = i_priceFeed.getValidatedPrice();
        uint256 collateralWeth = position.collateralWeth;
        uint256 principalWad = position.principalWad;
        info.collateralWeth = collateralWeth;
        info.principalWad = principalWad;
        info.accruedInterestWad = Math.ceilDiv(_pendingInterestScaled(position, principalWad), INTEREST_SCALE);
        info.badDebtWad = position.badDebtWad;
        info.totalDebtWad = principalWad + info.accruedInterestWad;
        info.totalOwedUsdc = Math.ceilDiv(info.totalDebtWad + info.badDebtWad, USDC_TO_WAD);
        info.collateralValueUsdWad = _getUsdValue(collateralWeth, price);
        info.healthFactor = _calculateHealthFactor(info.collateralValueUsdWad, info.totalDebtWad);
    }

    function _accrueInterest(address user, StoredPosition storage position)
        private
        returns (uint256 principalWad, uint256 interestScaled)
    {
        principalWad = position.principalWad;
        // Invariant: principalWad == 0 implies interestScaled == 0 (interest is always paid or written off first).
        if (principalWad == 0) return (0, 0);
        interestScaled = position.interestScaled;
        uint256 elapsed = block.timestamp - position.lastAccrualTimestamp;
        // forge-lint: disable-next-line(block-timestamp)
        if (elapsed == 0) return (principalWad, interestScaled);

        // Simple non-compounding accrual on principal only; no division avoids checkpoint rounding drift.
        interestScaled += principalWad * ANNUAL_INTEREST_RATE * elapsed;
        position.interestScaled = interestScaled;
        position.lastAccrualTimestamp = block.timestamp.toUint64();
        // forge-lint: disable-next-line(reentrancy-events)
        emit InterestAccrued(user, elapsed, Math.ceilDiv(interestScaled, INTEREST_SCALE));
    }

    function _applyPayment(
        StoredPosition storage position,
        uint256 principalWad,
        uint256 interestScaled,
        uint256 interestWad,
        uint256 paymentWad
    ) private returns (uint256 interestPaidWad, uint256 principalPaidWad, uint256 remainingWad) {
        if (paymentWad == 0) return (0, 0, 0);
        if (paymentWad < interestWad) {
            // Safe: paymentWad <= ceil(interestScaled / INTEREST_SCALE) - 1 < interestScaled / INTEREST_SCALE.
            uint256 paymentScaled = paymentWad * INTEREST_SCALE;
            unchecked {
                position.interestScaled = interestScaled - paymentScaled;
            }
            return (paymentWad, 0, 0);
        }

        if (interestScaled != 0) {
            position.interestScaled = 0;
        }
        interestPaidWad = interestWad;
        uint256 rest;
        unchecked {
            // Safe: paymentWad >= interestWad checked above.
            rest = paymentWad - interestWad;
        }
        principalPaidWad = Math.min(rest, principalWad);
        if (principalPaidWad != 0) {
            uint256 newPrincipal;
            unchecked {
                // Safe: principalPaidWad <= principalWad via Math.min.
                newPrincipal = principalWad - principalPaidWad;
            }
            // Safe: newPrincipal < principalWad <= type(uint128).max.
            // forge-lint: disable-next-line(unsafe-typecast)
            position.principalWad = uint128(newPrincipal);
            s_totalPrincipal -= principalPaidWad;
            if (newPrincipal == 0) position.lastAccrualTimestamp = 0;
        }
        unchecked {
            // Safe: principalPaidWad <= rest via Math.min.
            remainingWad = rest - principalPaidWad;
        }
    }

    function _writeOffBadDebt(address borrower, StoredPosition storage position, uint256 remainingPrincipal) private {
        uint256 remainingInterestScaled = position.interestScaled;
        uint256 remainingDebtWad = _activeDebtWad(remainingPrincipal, remainingInterestScaled);
        if (remainingDebtWad == 0) return;

        if (remainingPrincipal != 0) {
            s_totalPrincipal -= remainingPrincipal;
            position.principalWad = 0;
            position.lastAccrualTimestamp = 0;
        }
        if (remainingInterestScaled != 0) {
            position.interestScaled = 0;
        }
        position.badDebtWad = (uint256(position.badDebtWad) + remainingDebtWad).toUint128();
        s_totalBadDebt += remainingDebtWad;
        // forge-lint: disable-next-line(reentrancy-events)
        emit BadDebtRecorded(borrower, remainingDebtWad);
    }

    function _revertIfHealthFactorTooLow(uint256 collateralWeth, uint256 principalWad, uint256 interestScaled)
        private
        view
    {
        uint256 activeDebtWad = _activeDebtWad(principalWad, interestScaled);
        if (activeDebtWad == 0) return;
        uint256 price = i_priceFeed.getValidatedPrice();
        uint256 healthFactor = _calculateHealthFactor(_getUsdValue(collateralWeth, price), activeDebtWad);
        if (healthFactor < MIN_HEALTH_FACTOR) revert LendingVault__HealthFactorTooLow(healthFactor);
    }

    function _pendingInterestScaled(StoredPosition storage position, uint256 principalWad)
        private
        view
        returns (uint256)
    {
        if (principalWad == 0) return 0;
        return position.interestScaled + principalWad * ANNUAL_INTEREST_RATE
            * (block.timestamp - position.lastAccrualTimestamp);
    }

    function _checkTokenDecimals(address token, uint8 expected) private view {
        uint8 actual = IERC20Metadata(token).decimals();
        if (actual != expected) revert LendingVault__InvalidTokenDecimals(token, expected, actual);
    }

    function _calculateLiquidationAmounts(
        uint256 debtToCoverUsdc,
        uint256 activeDebtWad,
        uint256 collateral,
        uint256 price
    ) private pure returns (uint256 usdcPaid, uint256 coverWad, uint256 collateralSeized) {
        uint256 maxCoverWad = CLOSE_FACTOR == WAD ? activeDebtWad : Math.mulDiv(activeDebtWad, CLOSE_FACTOR, WAD);
        usdcPaid = Math.min(debtToCoverUsdc, Math.ceilDiv(maxCoverWad, USDC_TO_WAD));
        coverWad = Math.min(usdcPaid * USDC_TO_WAD, maxCoverWad);

        uint256 justifiedWad = _debtForCollateral(collateral, price);
        if (justifiedWad < coverWad) {
            // Underwater: seize all collateral and floor justified debt to USDC so liquidator never overpays.
            collateralSeized = collateral;
            usdcPaid = justifiedWad / USDC_TO_WAD;
            // forge-lint: disable-next-line(divide-before-multiply)
            coverWad = usdcPaid * USDC_TO_WAD;
        } else {
            collateralSeized = _collateralForDebt(coverWad, price);
            if (collateralSeized == 0) revert LendingVault__LiquidationAmountTooSmall();
        }
    }

    // Rounds down so liquidations never over-seize collateral.
    function _collateralForDebt(uint256 debtWad, uint256 price) private pure returns (uint256) {
        return Math.mulDiv(debtWad, BONUS_PRICE_SCALE, price);
    }

    // Rounds down so underwater liquidators never pay more than seized collateral justifies.
    function _debtForCollateral(uint256 amountWeth, uint256 price) private pure returns (uint256) {
        return Math.mulDiv(amountWeth, price, BONUS_PRICE_SCALE);
    }

    // Rounds down so collateral is never over-valued.
    function _getUsdValue(uint256 amountWeth, uint256 price) private pure returns (uint256) {
        return Math.mulDiv(amountWeth, price, PRICE_PRECISION);
    }

    // Rounds interest up in favor of the protocol.
    function _activeDebtWad(uint256 principalWad, uint256 interestScaled) private pure returns (uint256) {
        return principalWad + Math.ceilDiv(interestScaled, INTEREST_SCALE);
    }

    // Rounds down so borderline positions cannot bypass MIN_HEALTH_FACTOR.
    function _calculateHealthFactor(uint256 collateralValueUsdWad, uint256 activeDebtWad)
        private
        pure
        returns (uint256)
    {
        if (activeDebtWad == 0) return type(uint256).max;
        return Math.mulDiv(collateralValueUsdWad, LIQUIDATION_THRESHOLD, activeDebtWad);
    }
}

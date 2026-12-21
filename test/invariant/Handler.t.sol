// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LendingVault} from "../../src/LendingVault.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";

/// @notice Bounded multi-actor handler for stateful invariant fuzzing of LendingVault.
contract Handler is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant USDC_TO_WAD = 1e12;
    uint256 internal constant PRICE_PRECISION = 1e8;
    uint256 internal constant LIQUIDATION_THRESHOLD = 0.8e18;
    uint256 internal constant BONUS_PRICE_SCALE = 105_000_000;
    uint256 internal constant ORACLE_TIMEOUT = 3 hours;
    bytes4 internal constant PANIC_SELECTOR = 0x4e487b71;

    LendingVault public immutable vault;
    MockERC20 public immutable weth;
    MockERC20 public immutable usdc;
    MockV3Aggregator public immutable priceFeed;
    address public immutable owner;

    address[] public borrowers;
    address[] public liquidators;

    uint256 public ghost_totalWethMinted;
    uint256 public ghost_totalUsdcMinted;

    uint256 public ghost_wethDeposited;
    uint256 public ghost_wethWithdrawn;
    uint256 public ghost_wethSeized;
    uint256 public ghost_wethDonated;

    uint256 public ghost_usdcSupplied;
    uint256 public ghost_usdcWithdrawnByOwner;
    uint256 public ghost_usdcBorrowed;
    uint256 public ghost_usdcRepaid;
    uint256 public ghost_usdcLiquidated;
    uint256 public ghost_usdcDonated;

    uint256 public ghost_badDebtRecorded;
    uint256 public ghost_badDebtRepaid;

    mapping(address user => uint256) public ghost_userCollateral;

    bool public ghost_panicOccurred;
    bool public ghost_borrowLeftUnhealthy;
    bool public ghost_withdrawLeftUnhealthy;
    bool public ghost_crossUserWithdrawViolation;
    bool public ghost_repaymentInconsistent;
    bool public ghost_liquidationViolation;
    bool public ghost_badDebtInconsistent;

    uint256 public ghost_depositSuccess;
    uint256 public ghost_withdrawSuccess;
    uint256 public ghost_borrowSuccess;
    uint256 public ghost_repaySuccess;
    uint256 public ghost_liquidateSuccess;
    uint256 public ghost_zeroUsdcDustLiquidations;
    uint256 public ghost_badDebtEvents;
    uint256 public ghost_supplySuccess;
    uint256 public ghost_ownerWithdrawSuccess;
    uint256 public ghost_priceUpdates;
    uint256 public ghost_timeWarps;
    uint256 public ghost_staleWarps;
    uint256 public ghost_donations;

    struct DebtSnapshot {
        uint256 collateralWeth;
        uint256 principalWad;
        uint256 accruedInterestWad;
        uint256 badDebtWad;
        uint256 totalDebtWad;
        uint256 totalOwedUsdc;
    }

    constructor(
        LendingVault vault_,
        MockERC20 weth_,
        MockERC20 usdc_,
        MockV3Aggregator priceFeed_,
        address owner_,
        uint256 initialLiquidity_
    ) {
        vault = vault_;
        weth = weth_;
        usdc = usdc_;
        priceFeed = priceFeed_;
        owner = owner_;

        ghost_totalUsdcMinted = initialLiquidity_;
        ghost_usdcSupplied = initialLiquidity_;

        borrowers.push(makeAddr("borrower1"));
        borrowers.push(makeAddr("borrower2"));
        borrowers.push(makeAddr("borrower3"));
        borrowers.push(makeAddr("borrower4"));

        liquidators.push(makeAddr("liquidator1"));
        liquidators.push(makeAddr("liquidator2"));

        for (uint256 i = 0; i < borrowers.length; i++) {
            vm.startPrank(borrowers[i]);
            weth.approve(address(vault), type(uint256).max);
            usdc.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        for (uint256 i = 0; i < liquidators.length; i++) {
            vm.prank(liquidators[i]);
            usdc.approve(address(vault), type(uint256).max);
        }
    }

    function getBorrowers() external view returns (address[] memory) {
        return borrowers;
    }

    function getLiquidators() external view returns (address[] memory) {
        return liquidators;
    }

    function isOracleValid() public view returns (bool) {
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = priceFeed.latestRoundData();
        return priceFeed.decimals() == 8 && answer > 0 && updatedAt != 0 && updatedAt <= block.timestamp
            && answeredInRound >= roundId && block.timestamp - updatedAt <= ORACLE_TIMEOUT;
    }

    function depositCollateral(uint256 actorSeed, uint256 amountWeth, bool dustDeposit) external {
        address actor = borrowers[actorSeed % borrowers.length];
        amountWeth = dustDeposit ? bound(amountWeth, 625_000_000, 5e12) : bound(amountWeth, 1e15, 50e18);

        weth.mint(actor, amountWeth);
        ghost_totalWethMinted += amountWeth;

        vm.prank(actor);
        try vault.depositCollateral(amountWeth) {
            ghost_wethDeposited += amountWeth;
            ghost_userCollateral[actor] += amountWeth;
            ghost_depositSuccess++;
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function withdrawCollateral(uint256 actorSeed, uint256 amountWeth, bool tryOverWithdraw, bool useMaxSentinel)
        external
    {
        address actor = _pickBorrowerWithCollateral(actorSeed);
        LendingVault.Position memory pos = vault.getPosition(actor);
        uint256 activeDebtWad = vault.getAccruedDebt(actor);

        if (pos.collateralWeth == 0) {
            uint256 attempt = useMaxSentinel ? type(uint256).max : bound(amountWeth, 1, 1e18);
            vm.prank(actor);
            try vault.withdrawCollateral(attempt) {
                ghost_crossUserWithdrawViolation = true;
            } catch (bytes memory err) {
                _handleRevert(err);
            }
            return;
        }

        uint256 callAmount;
        if (useMaxSentinel && (activeDebtWad == 0 || tryOverWithdraw)) {
            callAmount = type(uint256).max;
        } else if (!tryOverWithdraw && activeDebtWad > 0) {
            if (!isOracleValid()) {
                callAmount = 1;
            } else {
                (, int256 answer,,,) = priceFeed.latestRoundData();
                // forge-lint: disable-next-line(unsafe-typecast)
                uint256 price = uint256(answer);
                uint256 minUsdWad = Math.ceilDiv(activeDebtWad * WAD, LIQUIDATION_THRESHOLD);
                uint256 minCollateral = Math.ceilDiv(minUsdWad * PRICE_PRECISION, price);
                uint256 maxWithdraw = pos.collateralWeth > minCollateral ? pos.collateralWeth - minCollateral : 0;
                if (maxWithdraw == 0) return;
                callAmount = bound(amountWeth, 1, maxWithdraw);
            }
        } else {
            uint256 upper = tryOverWithdraw ? pos.collateralWeth + 1e18 : pos.collateralWeth;
            callAmount = bound(amountWeth, 1, upper);
        }

        vm.prank(actor);
        try vault.withdrawCollateral(callAmount) {
            uint256 withdrawn = callAmount == type(uint256).max ? pos.collateralWeth : callAmount;
            ghost_wethWithdrawn += withdrawn;
            ghost_userCollateral[actor] -= withdrawn;
            ghost_withdrawSuccess++;

            if (vault.getAccruedDebt(actor) > 0) {
                if (!isOracleValid() || vault.getHealthFactor(actor) < WAD) {
                    ghost_withdrawLeftUnhealthy = true;
                }
            }
            _verifyOtherUsersCollateralUnchanged(actor);
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function borrow(uint256 actorSeed, uint256 amountUsdc, bool tryOverBorrow) external {
        address actor = _pickBorrowerWithCollateral(actorSeed);
        LendingVault.Position memory pos = vault.getPosition(actor);
        uint256 available = vault.s_availableLiquidity();
        if (pos.collateralWeth == 0 || available == 0) return;

        if (!isOracleValid()) {
            uint256 attempt = bound(amountUsdc, 1, available);
            vm.prank(actor);
            try vault.borrow(attempt) {
                ghost_borrowLeftUnhealthy = true;
            } catch (bytes memory err) {
                _handleRevert(err);
            }
            return;
        }

        LendingVault.AccountInfo memory beforeInfo = vault.getAccountInfo(actor);
        uint256 maxBorrowUsdc;
        uint256 maxDebtWad = Math.mulDiv(beforeInfo.collateralValueUsdWad, LIQUIDATION_THRESHOLD, WAD);
        if (maxDebtWad > beforeInfo.totalDebtWad) {
            maxBorrowUsdc = (maxDebtWad - beforeInfo.totalDebtWad) / USDC_TO_WAD;
        }
        uint256 safeCap = Math.min(maxBorrowUsdc, available);

        if (!tryOverBorrow) {
            if (safeCap == 0 || beforeInfo.badDebtWad != 0) return;
            amountUsdc = bound(amountUsdc, 1, safeCap);
        } else {
            uint256 cap = Math.max(safeCap, 1e6);
            amountUsdc = bound(amountUsdc, 1, cap + 1000e6);
        }

        vm.prank(actor);
        try vault.borrow(amountUsdc) {
            ghost_usdcBorrowed += amountUsdc;
            ghost_borrowSuccess++;

            if (!isOracleValid() || vault.getHealthFactor(actor) < WAD) {
                ghost_borrowLeftUnhealthy = true;
            }
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function repay(uint256 actorSeed, uint256 amountSeed, bool useMaxSentinel) external {
        address actor = _pickBorrowerWithOwedDebt(actorSeed);
        DebtSnapshot memory beforeSnap = _snapshotDebt(actor);
        if (beforeSnap.totalOwedUsdc == 0) return;

        uint256 amountUsdc;
        if (useMaxSentinel) {
            amountUsdc = type(uint256).max;
        } else {
            // Covers partial repayments, exact settlements, and non-sentinel overpayments.
            amountUsdc = bound(amountSeed, 1, beforeSnap.totalOwedUsdc * 2);
        }

        uint256 needed = beforeSnap.totalOwedUsdc;
        uint256 currentBal = usdc.balanceOf(actor);
        if (currentBal < needed) {
            uint256 topUp = needed - currentBal;
            usdc.mint(actor, topUp);
            ghost_totalUsdcMinted += topUp;
        }

        uint256 actorUsdcBefore = usdc.balanceOf(actor);

        vm.prank(actor);
        try vault.repay(amountUsdc) {
            uint256 usdcPaid = actorUsdcBefore - usdc.balanceOf(actor);
            ghost_usdcRepaid += usdcPaid;
            ghost_repaySuccess++;

            DebtSnapshot memory afterSnap = _snapshotDebt(actor);
            _checkRepaymentConsistency(beforeSnap, afterSnap, amountUsdc, usdcPaid);
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function liquidate(uint256 borrowerSeed, uint256 liqSeed, uint256 coverSeed, uint8 modeSeed) external {
        if (!isOracleValid()) {
            address candidate = _pickBorrowerWithOwedDebt(borrowerSeed);
            vm.prank(liquidators[liqSeed % liquidators.length]);
            try vault.liquidate(candidate, 1) {
                ghost_liquidationViolation = true;
            } catch (bytes memory err) {
                _handleRevert(err);
            }
            return;
        }

        address borrower = _pickUnhealthyBorrower(borrowerSeed);
        LendingVault.AccountInfo memory beforeInfo = vault.getAccountInfo(borrower);
        if (beforeInfo.totalDebtWad == 0) return;

        // Mixes self-liquidation, cross-borrower liquidation, and dedicated liquidators.
        address liq;
        uint8 actorMode = modeSeed % 4;
        if (actorMode == 0) {
            liq = borrower;
        } else if (actorMode == 1) {
            liq = borrowers[liqSeed % borrowers.length];
        } else {
            liq = liquidators[liqSeed % liquidators.length];
        }

        uint256 maxCoverUsdc = Math.ceilDiv(beforeInfo.totalDebtWad, USDC_TO_WAD);
        uint256 debtToCoverUsdc = _selectLiquidationCover(beforeInfo, maxCoverUsdc, coverSeed, modeSeed / 4);

        uint256 currentBal = usdc.balanceOf(liq);
        if (currentBal < maxCoverUsdc) {
            uint256 topUp = maxCoverUsdc - currentBal;
            usdc.mint(liq, topUp);
            ghost_totalUsdcMinted += topUp;
        }

        uint256 liqUsdcBefore = usdc.balanceOf(liq);
        uint256 liqWethBefore = weth.balanceOf(liq);

        vm.prank(liq);
        try vault.liquidate(borrower, debtToCoverUsdc) {
            uint256 usdcPaid = liqUsdcBefore - usdc.balanceOf(liq);
            uint256 seized = weth.balanceOf(liq) - liqWethBefore;
            LendingVault.AccountInfo memory afterInfo = vault.getAccountInfo(borrower);

            ghost_usdcLiquidated += usdcPaid;
            ghost_wethSeized += seized;
            ghost_userCollateral[borrower] -= seized;
            ghost_liquidateSuccess++;
            if (usdcPaid == 0) ghost_zeroUsdcDustLiquidations++;

            _checkLiquidationAndBadDebtConsistency(beforeInfo, afterInfo, debtToCoverUsdc, usdcPaid, seized);
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function updatePrice(uint256 priceSeed, bool extremeCrash) external {
        uint256 newPrice = extremeCrash ? bound(priceSeed, 1e8, 800e8) : bound(priceSeed, 500e8, 6000e8);
        // forge-lint: disable-next-line(unsafe-typecast)
        priceFeed.updateAnswer(int256(newPrice));
        ghost_priceUpdates++;
    }

    function warpTime(uint256 deltaSeconds, uint256 staleSeed) external {
        // 5% stale-oracle warps (> 3h without refresh), 5% aged-but-fresh warps, 90% refreshed warps.
        uint256 mode = staleSeed % 20;
        if (mode == 0) {
            deltaSeconds = bound(deltaSeconds, ORACLE_TIMEOUT + 1, 12 hours);
            skip(deltaSeconds);
            ghost_timeWarps++;
            ghost_staleWarps++;
            return;
        }
        if (mode == 1 && isOracleValid()) {
            (,,, uint256 updatedAt,) = priceFeed.latestRoundData();
            uint256 remainingFresh = ORACLE_TIMEOUT - (block.timestamp - updatedAt);
            if (remainingFresh > 0) {
                deltaSeconds = bound(deltaSeconds, 1, remainingFresh);
                skip(deltaSeconds);
                ghost_timeWarps++;
                return;
            }
        }

        deltaSeconds = bound(deltaSeconds, 1, 30 days);
        skip(deltaSeconds);
        (, int256 answer,,,) = priceFeed.latestRoundData();
        priceFeed.updateAnswer(answer);
        ghost_timeWarps++;
    }

    function supplyLiquidity(uint256 amountUsdc) external {
        amountUsdc = bound(amountUsdc, 1e6, 250_000e6);
        usdc.mint(owner, amountUsdc);
        ghost_totalUsdcMinted += amountUsdc;

        vm.prank(owner);
        try vault.supplyLiquidity(amountUsdc) {
            ghost_usdcSupplied += amountUsdc;
            ghost_supplySuccess++;
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function withdrawLiquidity(uint256 amountUsdc, bool tryOverWithdraw) external {
        uint256 available = vault.s_availableLiquidity();
        if (available == 0 && !tryOverWithdraw) return;

        uint256 upper = tryOverWithdraw ? available + 1000e6 : available;
        amountUsdc = bound(amountUsdc, 1, Math.max(1, upper));

        vm.prank(owner);
        try vault.withdrawLiquidity(amountUsdc) {
            ghost_usdcWithdrawnByOwner += amountUsdc;
            ghost_ownerWithdrawSuccess++;
        } catch (bytes memory err) {
            _handleRevert(err);
        }
    }

    function donateTokens(uint256 wethAmount, uint256 usdcAmount, bool donateWeth) external {
        if (donateWeth) {
            wethAmount = bound(wethAmount, 1, 1e18);
            weth.mint(address(vault), wethAmount);
            ghost_totalWethMinted += wethAmount;
            ghost_wethDonated += wethAmount;
        } else {
            usdcAmount = bound(usdcAmount, 1, 1000e6);
            usdc.mint(address(vault), usdcAmount);
            ghost_totalUsdcMinted += usdcAmount;
            ghost_usdcDonated += usdcAmount;
        }
        ghost_donations++;
    }

    function _snapshotDebt(address user) private view returns (DebtSnapshot memory snap) {
        LendingVault.Position memory pos = vault.getPosition(user);
        uint256 activeDebtWad = vault.getAccruedDebt(user);
        snap.collateralWeth = pos.collateralWeth;
        snap.principalWad = pos.principalWad;
        snap.accruedInterestWad = activeDebtWad - pos.principalWad;
        snap.badDebtWad = pos.badDebtWad;
        snap.totalDebtWad = activeDebtWad;
        snap.totalOwedUsdc = vault.getDebtOwedUsdc(user);
    }

    function _selectLiquidationCover(
        LendingVault.AccountInfo memory beforeInfo,
        uint256 maxCoverUsdc,
        uint256 coverSeed,
        uint8 coverMode
    ) private view returns (uint256) {
        uint8 selector = coverMode % 4;
        if (selector == 0) {
            return type(uint256).max;
        }
        if (selector == 1) {
            // Leaves sub-micro-USDC dust collateral on underwater positions so a follow-up call hits usdcPaid == 0.
            (, int256 answer,,,) = priceFeed.latestRoundData();
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 justifiedUsdc =
                Math.mulDiv(beforeInfo.collateralWeth, uint256(answer), BONUS_PRICE_SCALE) / USDC_TO_WAD;
            if (justifiedUsdc >= 1 && justifiedUsdc < maxCoverUsdc) {
                return justifiedUsdc;
            }
        }
        if (selector == 2) {
            return bound(coverSeed, 1, maxCoverUsdc + 1000e6);
        }
        uint256 coverBps = bound(coverSeed, 1, 10_000);
        return Math.max(1, Math.mulDiv(maxCoverUsdc, coverBps, 10_000));
    }

    function _checkRepaymentConsistency(
        DebtSnapshot memory beforeSnap,
        DebtSnapshot memory afterSnap,
        uint256 requestedUsdc,
        uint256 usdcPaid
    ) private {
        if (usdcPaid > requestedUsdc || usdcPaid > beforeSnap.totalOwedUsdc) {
            ghost_repaymentInconsistent = true;
            return;
        }
        if (afterSnap.principalWad > beforeSnap.principalWad || afterSnap.badDebtWad > beforeSnap.badDebtWad) {
            ghost_repaymentInconsistent = true;
            return;
        }

        if (requestedUsdc >= beforeSnap.totalOwedUsdc) {
            if (
                usdcPaid != beforeSnap.totalOwedUsdc || afterSnap.principalWad != 0 || afterSnap.accruedInterestWad != 0
                    || afterSnap.badDebtWad != 0
            ) {
                ghost_repaymentInconsistent = true;
                return;
            }
            ghost_badDebtRepaid += beforeSnap.badDebtWad;
        } else {
            uint256 paymentWad = usdcPaid * USDC_TO_WAD;
            if (paymentWad < beforeSnap.accruedInterestWad) {
                if (
                    afterSnap.principalWad != beforeSnap.principalWad
                        || afterSnap.accruedInterestWad != beforeSnap.accruedInterestWad - paymentWad
                        || afterSnap.badDebtWad != beforeSnap.badDebtWad
                ) {
                    ghost_repaymentInconsistent = true;
                }
            } else {
                uint256 principalDelta = beforeSnap.principalWad - afterSnap.principalWad;
                uint256 badDebtDelta = beforeSnap.badDebtWad - afterSnap.badDebtWad;
                if (
                    afterSnap.accruedInterestWad != 0
                        || beforeSnap.accruedInterestWad + principalDelta + badDebtDelta != paymentWad
                ) {
                    ghost_repaymentInconsistent = true;
                    return;
                }
                ghost_badDebtRepaid += badDebtDelta;
            }
        }
    }

    function _checkLiquidationAndBadDebtConsistency(
        LendingVault.AccountInfo memory beforeInfo,
        LendingVault.AccountInfo memory afterInfo,
        uint256 debtToCoverUsdc,
        uint256 usdcPaid,
        uint256 seized
    ) private {
        if (
            beforeInfo.healthFactor >= WAD || seized == 0 || seized > beforeInfo.collateralWeth
                || afterInfo.collateralWeth != beforeInfo.collateralWeth - seized || usdcPaid > debtToCoverUsdc
        ) {
            ghost_liquidationViolation = true;
        }

        uint256 coverWadApplied = Math.min(usdcPaid * USDC_TO_WAD, beforeInfo.totalDebtWad);
        if (afterInfo.collateralWeth == 0) {
            uint256 expectedBadDebtAdded = beforeInfo.totalDebtWad - coverWadApplied;
            if (
                afterInfo.principalWad != 0 || afterInfo.accruedInterestWad != 0 || afterInfo.totalDebtWad != 0
                    || afterInfo.badDebtWad != beforeInfo.badDebtWad + expectedBadDebtAdded
            ) {
                ghost_badDebtInconsistent = true;
            } else if (expectedBadDebtAdded > 0) {
                ghost_badDebtRecorded += expectedBadDebtAdded;
                ghost_badDebtEvents++;
            }
        } else {
            if (
                afterInfo.badDebtWad != beforeInfo.badDebtWad
                    || afterInfo.totalDebtWad != beforeInfo.totalDebtWad - coverWadApplied
            ) {
                ghost_badDebtInconsistent = true;
            }
        }
    }

    function _verifyOtherUsersCollateralUnchanged(address actor) private {
        for (uint256 i = 0; i < borrowers.length; i++) {
            address u = borrowers[i];
            if (u == actor) continue;
            if (vault.getPosition(u).collateralWeth != ghost_userCollateral[u]) {
                ghost_crossUserWithdrawViolation = true;
            }
        }
    }

    function _pickBorrowerWithCollateral(uint256 seed) private view returns (address) {
        uint256 len = borrowers.length;
        uint256 start = seed % len;
        for (uint256 i = 0; i < len; i++) {
            address candidate = borrowers[(start + i) % len];
            if (ghost_userCollateral[candidate] > 0) return candidate;
        }
        return borrowers[start];
    }

    function _pickBorrowerWithOwedDebt(uint256 seed) private view returns (address) {
        uint256 len = borrowers.length;
        uint256 start = seed % len;
        for (uint256 i = 0; i < len; i++) {
            address candidate = borrowers[(start + i) % len];
            if (vault.getDebtOwedUsdc(candidate) > 0) return candidate;
        }
        return borrowers[start];
    }

    function _pickUnhealthyBorrower(uint256 seed) private view returns (address) {
        uint256 len = borrowers.length;
        uint256 start = seed % len;
        for (uint256 i = 0; i < len; i++) {
            address candidate = borrowers[(start + i) % len];
            if (vault.getHealthFactor(candidate) < WAD) return candidate;
        }
        return borrowers[start];
    }

    function _handleRevert(bytes memory err) private {
        if (err.length >= 4 && bytes4(err) == PANIC_SELECTOR) {
            ghost_panicOccurred = true;
            return;
        }
        assembly {
            revert(add(err, 32), mload(err))
        }
    }
}

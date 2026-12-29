// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LendingVault} from "../../src/LendingVault.sol";
import {OracleLib} from "../../src/libraries/OracleLib.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";

contract LendingVaultFuzzTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant USDC_TO_WAD = 1e12;
    uint256 internal constant PRICE_PRECISION = 1e8;
    uint256 internal constant LIQUIDATION_THRESHOLD = 0.8e18;
    uint256 internal constant LIQUIDATION_BONUS = 0.05e18;
    uint256 internal constant BONUS_PRICE_SCALE = (PRICE_PRECISION * (WAD + LIQUIDATION_BONUS)) / WAD;
    uint256 internal constant APR = 0.05e18;
    uint256 internal constant INTEREST_SCALE = 365 days * 1e18;
    uint256 internal constant START_TIMESTAMP = 1_700_000_000;
    uint256 internal constant MAX_VAULT_LIQUIDITY = 1_000_000_000e6;

    MockERC20 internal weth;
    MockERC20 internal usdc;
    MockV3Aggregator internal priceFeed;
    LendingVault internal vault;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal liquidator = makeAddr("liquidator");

    function setUp() public {
        vm.warp(START_TIMESTAMP);

        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        priceFeed = new MockV3Aggregator(8, 2000e8);
        vault = new LendingVault(address(weth), address(usdc), address(priceFeed), owner);

        usdc.mint(owner, MAX_VAULT_LIQUIDITY);
        vm.startPrank(owner);
        usdc.approve(address(vault), type(uint256).max);
        vault.supplyLiquidity(MAX_VAULT_LIQUIDITY);
        vm.stopPrank();

        address[3] memory actors = [alice, bob, liquidator];
        for (uint256 i = 0; i < actors.length; i++) {
            vm.startPrank(actors[i]);
            weth.approve(address(vault), type(uint256).max);
            usdc.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _fundWeth(address user, uint256 amount) internal {
        weth.mint(user, amount);
    }

    function _fundUsdc(address user, uint256 amount) internal {
        usdc.mint(user, amount);
    }

    function testFuzz_DecimalNormalizationAndConservativeCollateralValuation(uint256 amountWeth, uint256 ethPrice)
        public
    {
        amountWeth = bound(amountWeth, 1, 100_000e18);
        ethPrice = bound(ethPrice, 1, 1_000_000e8);

        // forge-lint: disable-next-line(unsafe-typecast)
        priceFeed.updateAnswer(int256(ethPrice));
        _fundWeth(alice, amountWeth);
        vm.prank(alice);
        vault.depositCollateral(amountWeth);

        uint256 reportedUsdWad = vault.getCollateralValueInUsd(alice);
        uint256 expectedUsdWad = Math.mulDiv(amountWeth, ethPrice, PRICE_PRECISION);
        assertEq(reportedUsdWad, expectedUsdWad);

        assertLe(reportedUsdWad * PRICE_PRECISION, amountWeth * ethPrice);
        assertLt(amountWeth * ethPrice - reportedUsdWad * PRICE_PRECISION, PRICE_PRECISION);
    }

    function testFuzz_InterestAccrualLinearityAndCheckpointInvariance(
        uint256 principalUsdc,
        uint256 dt1,
        uint256 dt2,
        uint256 dt3
    ) public {
        principalUsdc = bound(principalUsdc, 1, 100_000_000e6);
        dt1 = bound(dt1, 0, 10 * 365 days);
        dt2 = bound(dt2, 0, 10 * 365 days);
        dt3 = bound(dt3, 0, 10 * 365 days);

        uint256 collateral = 1_000_000e18;
        _fundWeth(alice, collateral);
        _fundWeth(bob, collateral);

        vm.startPrank(alice);
        vault.depositCollateral(collateral);
        vault.borrow(principalUsdc);
        vm.stopPrank();

        vm.startPrank(bob);
        vault.depositCollateral(collateral);
        vault.borrow(principalUsdc);
        vm.stopPrank();

        skip(dt1);
        priceFeed.updateAnswer(2000e8);
        vm.prank(alice);
        vault.withdrawCollateral(1);

        skip(dt2);
        priceFeed.updateAnswer(2000e8);
        vm.prank(alice);
        vault.withdrawCollateral(1);

        skip(dt3);
        priceFeed.updateAnswer(2000e8);

        uint256 totalDt = dt1 + dt2 + dt3;
        uint256 principalWad = principalUsdc * USDC_TO_WAD;
        uint256 expectedInterestWad = Math.ceilDiv(principalWad * APR * totalDt, INTEREST_SCALE);
        uint256 expectedActiveDebt = principalWad + expectedInterestWad;

        assertEq(vault.getAccruedDebt(alice), expectedActiveDebt);
        assertEq(vault.getAccruedDebt(bob), expectedActiveDebt);
        assertEq(vault.getDebtOwedUsdc(alice), Math.ceilDiv(expectedActiveDebt, USDC_TO_WAD));
        assertEq(vault.getDebtOwedUsdc(bob), vault.getDebtOwedUsdc(alice));
    }

    function testFuzz_BorrowLimitAndHealthFactorBoundary(uint256 collateralWeth, uint256 ethPrice) public {
        collateralWeth = bound(collateralWeth, 1e15, 10_000e18);
        ethPrice = bound(ethPrice, 10e8, 100_000e8);

        // forge-lint: disable-next-line(unsafe-typecast)
        priceFeed.updateAnswer(int256(ethPrice));
        uint256 collateralUsdWad = Math.mulDiv(collateralWeth, ethPrice, PRICE_PRECISION);
        uint256 maxBorrowWad = Math.mulDiv(collateralUsdWad, LIQUIDATION_THRESHOLD, WAD);
        uint256 maxBorrowUsdc = maxBorrowWad / USDC_TO_WAD;
        vm.assume(maxBorrowUsdc >= 1 && maxBorrowUsdc < MAX_VAULT_LIQUIDITY);

        _fundWeth(alice, collateralWeth);
        vm.prank(alice);
        vault.depositCollateral(collateralWeth);

        vm.expectRevert();
        vm.prank(alice);
        vault.borrow(maxBorrowUsdc + 1);

        vm.prank(alice);
        vault.borrow(maxBorrowUsdc);
        uint256 hf = vault.getHealthFactor(alice);
        assertGe(hf, WAD);
        assertEq(hf, Math.mulDiv(collateralUsdWad, LIQUIDATION_THRESHOLD, maxBorrowUsdc * USDC_TO_WAD));
    }

    function testFuzz_WithdrawCollateralHealthFactorBoundary(
        uint256 collateralWeth,
        uint256 borrowBps,
        uint256 withdrawWeth
    ) public {
        collateralWeth = bound(collateralWeth, 1e16, 1000e18);
        borrowBps = bound(borrowBps, 100, 7900);
        withdrawWeth = bound(withdrawWeth, 1, collateralWeth);

        uint256 collateralUsdWad = Math.mulDiv(collateralWeth, 2000e8, PRICE_PRECISION);
        uint256 borrowUsdc = (collateralUsdWad * borrowBps / 10_000) / USDC_TO_WAD;
        vm.assume(borrowUsdc > 0);

        _fundWeth(alice, collateralWeth);
        vm.startPrank(alice);
        vault.depositCollateral(collateralWeth);
        vault.borrow(borrowUsdc);

        uint256 remainingCollateral = collateralWeth - withdrawWeth;
        uint256 expectedHf = Math.mulDiv(
            Math.mulDiv(remainingCollateral, 2000e8, PRICE_PRECISION), LIQUIDATION_THRESHOLD, borrowUsdc * USDC_TO_WAD
        );

        if (expectedHf < WAD) {
            vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, expectedHf));
            vault.withdrawCollateral(withdrawWeth);
            assertEq(vault.s_totalCollateral(), collateralWeth);
        } else {
            vault.withdrawCollateral(withdrawWeth);
            assertEq(vault.s_totalCollateral(), remainingCollateral);
            assertGe(vault.getHealthFactor(alice), WAD);
        }
        vm.stopPrank();
    }

    function testFuzz_RepaymentAllocationAndDustFreeFullRepay(
        uint256 borrowUsdc,
        uint256 elapsed,
        uint256 repayRequestUsdc
    ) public {
        borrowUsdc = bound(borrowUsdc, 1, 10_000_000e6);
        elapsed = bound(elapsed, 0, 5 * 365 days);

        uint256 collateral = 100_000e18;
        _fundWeth(alice, collateral);
        vm.startPrank(alice);
        vault.depositCollateral(collateral);
        vault.borrow(borrowUsdc);
        vm.stopPrank();

        skip(elapsed);
        priceFeed.updateAnswer(2000e8);

        uint256 owedUsdcBefore = vault.getDebtOwedUsdc(alice);
        // Includes explicit non-sentinel overpayments up to 2x owed.
        repayRequestUsdc = bound(repayRequestUsdc, 1, owedUsdcBefore * 2);
        _fundUsdc(alice, owedUsdcBefore);

        LendingVault.AccountInfo memory beforeInfo = vault.getAccountInfo(alice);
        uint256 availBefore = vault.s_availableLiquidity();
        uint256 aliceUsdcBefore = usdc.balanceOf(alice);

        vm.prank(alice);
        vault.repay(repayRequestUsdc);

        uint256 actualPaidUsdc = aliceUsdcBefore - usdc.balanceOf(alice);
        uint256 expectedPaidUsdc = Math.min(repayRequestUsdc, owedUsdcBefore);
        assertEq(actualPaidUsdc, expectedPaidUsdc);

        LendingVault.AccountInfo memory midInfo = vault.getAccountInfo(alice);
        assertEq(vault.s_availableLiquidity(), availBefore + expectedPaidUsdc);
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());

        if (repayRequestUsdc >= owedUsdcBefore) {
            assertEq(midInfo.principalWad, 0);
            assertEq(midInfo.accruedInterestWad, 0);
            assertEq(midInfo.totalDebtWad, 0);
            assertEq(vault.s_totalPrincipal(), 0);
        } else {
            uint256 paymentWad = repayRequestUsdc * USDC_TO_WAD;
            if (paymentWad < beforeInfo.accruedInterestWad) {
                assertEq(midInfo.principalWad, beforeInfo.principalWad);
                assertEq(midInfo.accruedInterestWad, beforeInfo.accruedInterestWad - paymentWad);
            } else {
                assertEq(midInfo.accruedInterestWad, 0);
                assertEq(midInfo.principalWad, beforeInfo.principalWad - (paymentWad - beforeInfo.accruedInterestWad));
            }
            assertEq(vault.s_totalPrincipal(), midInfo.principalWad);

            skip(12345);
            priceFeed.updateAnswer(2000e8);
            uint256 remainingOwed = vault.getDebtOwedUsdc(alice);
            _fundUsdc(alice, remainingOwed);
            vm.prank(alice);
            vault.repay(type(uint256).max);

            assertEq(vault.getAccruedDebt(alice), 0);
            assertEq(vault.getDebtOwedUsdc(alice), 0);
            assertEq(vault.s_totalPrincipal(), 0);
        }

        skip(365 days);
        assertEq(vault.getAccruedDebt(alice), 0);
    }

    function testFuzz_RepeatedTinyBorrowRepayCyclesNoValueExtractionOrDust(
        uint8 cycles,
        uint256 borrowSeed,
        uint256 dtSeed,
        bool partialEachCycle
    ) public {
        cycles = uint8(bound(cycles, 2, 20));

        uint256 collateral = 1e18;
        _fundWeth(alice, collateral);
        _fundUsdc(alice, 1_000e6);
        vm.prank(alice);
        vault.depositCollateral(collateral);

        uint256 aliceStartUsdc = usdc.balanceOf(alice);
        uint256 totalBorrowedUsdc;
        uint256 totalRepaidUsdc;
        bool anyPositiveDt;

        for (uint256 i = 0; i < cycles; i++) {
            uint256 borrowUsdc = (uint256(keccak256(abi.encode(borrowSeed, i))) % 10) + 1;
            uint256 dt = uint256(keccak256(abi.encode(dtSeed, i))) % 31;
            if (dt > 0) anyPositiveDt = true;

            vm.prank(alice);
            vault.borrow(borrowUsdc);
            totalBorrowedUsdc += borrowUsdc;

            if (dt > 0) {
                skip(dt);
                priceFeed.updateAnswer(2000e8);
            }

            uint256 balBefore = usdc.balanceOf(alice);
            vm.prank(alice);
            vault.repay(partialEachCycle ? borrowUsdc : type(uint256).max);
            totalRepaidUsdc += balBefore - usdc.balanceOf(alice);
        }

        if (vault.getDebtOwedUsdc(alice) > 0) {
            uint256 balBefore = usdc.balanceOf(alice);
            vm.prank(alice);
            vault.repay(type(uint256).max);
            totalRepaidUsdc += balBefore - usdc.balanceOf(alice);
        }

        assertGe(totalRepaidUsdc, totalBorrowedUsdc);
        if (anyPositiveDt) {
            assertGt(totalRepaidUsdc, totalBorrowedUsdc);
        }

        uint256 netProtocolGain = totalRepaidUsdc - totalBorrowedUsdc;
        assertEq(aliceStartUsdc - usdc.balanceOf(alice), netProtocolGain);
        assertEq(vault.s_availableLiquidity(), MAX_VAULT_LIQUIDITY + netProtocolGain);
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());

        LendingVault.Position memory pos = vault.getPosition(alice);
        assertEq(pos.principalWad, 0);
        assertEq(pos.interestScaled, 0);
        assertEq(pos.lastAccrualTimestamp, 0);
        assertEq(pos.badDebtWad, 0);
        assertEq(vault.getAccruedDebt(alice), 0);
        assertEq(vault.getDebtOwedUsdc(alice), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.s_totalBadDebt(), 0);

        skip(365 days);
        assertEq(vault.getAccruedDebt(alice), 0);

        vm.prank(alice);
        vault.withdrawCollateral(type(uint256).max);
        assertEq(vault.s_totalCollateral(), 0);
        assertEq(weth.balanceOf(address(vault)), 0);
        assertEq(weth.balanceOf(alice), collateral);
    }

    struct LiqState {
        uint256 activeDebtBefore;
        uint256 maxCoverUsdc;
        uint256 expectedUsdcCap;
        uint256 expectedCoverWad;
        uint256 justifiedWad;
        uint256 rawSeize;
        uint256 vaultUsdcBefore;
        uint256 vaultWethBefore;
        uint256 liqUsdcBefore;
        uint256 liqWethBefore;
        uint256 availBefore;
    }

    function testFuzz_LiquidationSeizureRoundingAndBadDebt(
        uint256 collateralWeth,
        uint256 ltvBps,
        uint256 elapsed,
        uint256 newPrice,
        uint256 debtToCoverUsdc,
        bool dustPosition
    ) public {
        if (dustPosition) {
            // Dust regime hits sub-micro-USDC justified collateral (usdcPaid == 0).
            collateralWeth = bound(collateralWeth, 625_000_000, 5e12);
            newPrice = bound(newPrice, 1e6, 200e8);
            ltvBps = 8000;
        } else {
            collateralWeth = bound(collateralWeth, 1e15, 500e18);
            newPrice = bound(newPrice, 1e8, 3000e8);
            ltvBps = bound(ltvBps, 5000, 8000);
        }
        elapsed = bound(elapsed, 0, 2 * 365 days);

        {
            uint256 initUsd = Math.mulDiv(collateralWeth, 2000e8, PRICE_PRECISION);
            uint256 borrowUsdc = (initUsd * ltvBps / 10_000) / USDC_TO_WAD;
            vm.assume(borrowUsdc >= 1);

            _fundWeth(alice, collateralWeth);
            vm.startPrank(alice);
            vault.depositCollateral(collateralWeth);
            vault.borrow(borrowUsdc);
            vm.stopPrank();
        }

        skip(elapsed);
        // forge-lint: disable-next-line(unsafe-typecast)
        priceFeed.updateAnswer(int256(newPrice));

        LiqState memory st;
        st.activeDebtBefore = vault.getAccruedDebt(alice);
        st.maxCoverUsdc = Math.ceilDiv(st.activeDebtBefore, USDC_TO_WAD);
        debtToCoverUsdc = bound(debtToCoverUsdc, 1, st.maxCoverUsdc + 10_000e6);
        _fundUsdc(liquidator, debtToCoverUsdc);

        {
            uint256 hfBefore = vault.getHealthFactor(alice);
            if (hfBefore >= WAD) {
                vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__PositionHealthy.selector, hfBefore));
                vm.prank(liquidator);
                vault.liquidate(alice, debtToCoverUsdc);
                return;
            }
        }

        st.expectedUsdcCap = Math.min(debtToCoverUsdc, st.maxCoverUsdc);
        st.expectedCoverWad = Math.min(st.expectedUsdcCap * USDC_TO_WAD, st.activeDebtBefore);
        st.justifiedWad = Math.mulDiv(collateralWeth, newPrice, BONUS_PRICE_SCALE);
        st.rawSeize = Math.mulDiv(st.expectedCoverWad, BONUS_PRICE_SCALE, newPrice);

        if (st.justifiedWad >= st.expectedCoverWad && st.rawSeize == 0) {
            vm.expectRevert(LendingVault.LendingVault__LiquidationAmountTooSmall.selector);
            vm.prank(liquidator);
            vault.liquidate(alice, debtToCoverUsdc);
            return;
        }

        st.vaultUsdcBefore = usdc.balanceOf(address(vault));
        st.vaultWethBefore = weth.balanceOf(address(vault));
        st.liqUsdcBefore = usdc.balanceOf(liquidator);
        st.liqWethBefore = weth.balanceOf(liquidator);
        st.availBefore = vault.s_availableLiquidity();

        vm.prank(liquidator);
        vault.liquidate(alice, debtToCoverUsdc);

        uint256 usdcPaid = st.liqUsdcBefore - usdc.balanceOf(liquidator);
        uint256 seized = weth.balanceOf(liquidator) - st.liqWethBefore;
        LendingVault.AccountInfo memory afterInfo = vault.getAccountInfo(alice);

        assertLe(seized, collateralWeth);
        assertGt(seized, 0);
        assertLe(usdcPaid, debtToCoverUsdc);
        assertLe(usdcPaid, st.maxCoverUsdc);
        assertEq(usdc.balanceOf(address(vault)), st.vaultUsdcBefore + usdcPaid);
        assertEq(vault.s_availableLiquidity(), st.availBefore + usdcPaid);
        assertEq(weth.balanceOf(address(vault)), st.vaultWethBefore - seized);
        assertEq(vault.s_totalCollateral(), collateralWeth - seized);
        assertEq(afterInfo.collateralWeth, collateralWeth - seized);

        if (st.justifiedWad < st.expectedCoverWad) {
            assertEq(seized, collateralWeth);
            assertEq(usdcPaid, st.justifiedWad / USDC_TO_WAD);
            assertEq(afterInfo.principalWad, 0);
            assertEq(afterInfo.accruedInterestWad, 0);
            assertEq(afterInfo.totalDebtWad, 0);
            assertEq(afterInfo.badDebtWad, st.activeDebtBefore - usdcPaid * USDC_TO_WAD);
            assertEq(vault.s_totalBadDebt(), afterInfo.badDebtWad);
            assertEq(vault.s_totalPrincipal(), 0);
            assertLe(usdcPaid * USDC_TO_WAD, st.justifiedWad);
        } else {
            assertEq(seized, st.rawSeize);
            assertEq(usdcPaid, st.expectedUsdcCap);
            assertLe(
                Math.mulDiv(seized, newPrice, PRICE_PRECISION),
                Math.mulDiv(st.expectedCoverWad, WAD + LIQUIDATION_BONUS, WAD)
            );
            if (afterInfo.collateralWeth == 0) {
                assertEq(afterInfo.totalDebtWad, 0);
                assertEq(afterInfo.badDebtWad, st.activeDebtBefore - st.expectedCoverWad);
                assertEq(vault.s_totalBadDebt(), afterInfo.badDebtWad);
            } else {
                assertEq(afterInfo.badDebtWad, 0);
                assertEq(afterInfo.totalDebtWad, st.activeDebtBefore - st.expectedCoverWad);
            }
        }
    }

    function testFuzz_MultiUserAccountingConsistency(
        uint256 aliceCol,
        uint256 bobCol,
        uint256 aliceBorrow,
        uint256 bobBorrow,
        uint256 dt
    ) public {
        aliceCol = bound(aliceCol, 1e18, 100e18);
        bobCol = bound(bobCol, 1e18, 100e18);
        aliceBorrow = bound(aliceBorrow, 1e6, (aliceCol * 1500) / 1e18 * 1e6);
        bobBorrow = bound(bobBorrow, 1e6, (bobCol * 1500) / 1e18 * 1e6);
        dt = bound(dt, 0, 365 days);

        _fundWeth(alice, aliceCol);
        _fundWeth(bob, bobCol);

        vm.startPrank(alice);
        vault.depositCollateral(aliceCol);
        vault.borrow(aliceBorrow);
        vm.stopPrank();

        vm.startPrank(bob);
        vault.depositCollateral(bobCol);
        vault.borrow(bobBorrow);
        vm.stopPrank();

        skip(dt);
        priceFeed.updateAnswer(2000e8);

        assertEq(vault.s_totalCollateral(), aliceCol + bobCol);
        assertEq(weth.balanceOf(address(vault)), aliceCol + bobCol);
        assertEq(vault.s_totalPrincipal(), (aliceBorrow + bobBorrow) * USDC_TO_WAD);
        assertEq(vault.s_availableLiquidity(), MAX_VAULT_LIQUIDITY - aliceBorrow - bobBorrow);
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());

        uint256 aliceOwed = vault.getDebtOwedUsdc(alice);
        uint256 bobOwed = vault.getDebtOwedUsdc(bob);
        _fundUsdc(alice, aliceOwed);
        _fundUsdc(bob, bobOwed);

        vm.startPrank(alice);
        vault.repay(type(uint256).max);
        vault.withdrawCollateral(type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        vault.repay(type(uint256).max);
        vault.withdrawCollateral(type(uint256).max);
        vm.stopPrank();

        assertEq(vault.s_totalCollateral(), 0);
        assertEq(weth.balanceOf(address(vault)), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.s_totalBadDebt(), 0);
        assertEq(vault.s_availableLiquidity(), MAX_VAULT_LIQUIDITY + (aliceOwed - aliceBorrow) + (bobOwed - bobBorrow));
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());
    }

    function testFuzz_OracleStalenessAndInvalidAnswers(uint256 age, int256 nonPositiveAnswer, uint256 futureOffset)
        public
    {
        age = bound(age, 0, 24 hours);
        nonPositiveAnswer = bound(nonPositiveAnswer, type(int128).min, 0);
        futureOffset = bound(futureOffset, 1, 365 days);

        _fundWeth(alice, 1e18);
        vm.prank(alice);
        vault.depositCollateral(1e18);

        uint256 updatedAt = vm.getBlockTimestamp();
        priceFeed.updateRoundData(10, 2000e8, updatedAt, updatedAt, 10);
        vm.warp(updatedAt + age);

        if (age <= 3 hours) {
            assertEq(vault.getCollateralValueInUsd(alice), 2000e18);
        } else {
            vm.expectRevert(
                abi.encodeWithSelector(OracleLib.OracleLib__StalePrice.selector, updatedAt, updatedAt + age)
            );
            vault.getCollateralValueInUsd(alice);
        }

        uint256 currentTs = vm.getBlockTimestamp();
        uint256 futureTs = currentTs + futureOffset;
        priceFeed.updateRoundData(11, 2000e8, currentTs, futureTs, 11);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__FutureTimestamp.selector, futureTs, currentTs));
        vault.getCollateralValueInUsd(alice);

        priceFeed.updateAnswer(nonPositiveAnswer);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidPrice.selector, nonPositiveAnswer));
        vault.getCollateralValueInUsd(alice);
    }
}

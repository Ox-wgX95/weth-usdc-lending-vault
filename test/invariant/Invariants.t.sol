// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LendingVault} from "../../src/LendingVault.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";
import {Handler} from "./Handler.t.sol";

/// @notice Stateful invariant tests for LendingVault solvency, conservation, and accounting rules.
contract Invariants is StdInvariant, Test {
    uint256 internal constant INITIAL_LIQUIDITY = 1_000_000e6;
    uint256 internal constant START_TIMESTAMP = 1_700_000_000;
    uint256 internal constant USDC_TO_WAD = 1e12;

    MockERC20 internal weth;
    MockERC20 internal usdc;
    MockV3Aggregator internal priceFeed;
    LendingVault internal vault;
    Handler internal handler;

    address internal owner = makeAddr("owner");

    function setUp() public {
        vm.warp(START_TIMESTAMP);

        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        priceFeed = new MockV3Aggregator(8, 2000e8);
        vault = new LendingVault(address(weth), address(usdc), address(priceFeed), owner);

        usdc.mint(owner, INITIAL_LIQUIDITY);
        vm.startPrank(owner);
        usdc.approve(address(vault), type(uint256).max);
        vault.supplyLiquidity(INITIAL_LIQUIDITY);
        vm.stopPrank();

        handler = new Handler(vault, weth, usdc, priceFeed, owner, INITIAL_LIQUIDITY);
        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = Handler.depositCollateral.selector;
        selectors[1] = Handler.withdrawCollateral.selector;
        selectors[2] = Handler.borrow.selector;
        selectors[3] = Handler.repay.selector;
        selectors[4] = Handler.liquidate.selector;
        selectors[5] = Handler.updatePrice.selector;
        selectors[6] = Handler.warpTime.selector;
        selectors[7] = Handler.supplyLiquidity.selector;
        selectors[8] = Handler.withdrawLiquidity.selector;
        selectors[9] = Handler.donateTokens.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_CollateralSolvencyAndUserIsolation() public view {
        address[] memory borrowers = handler.getBorrowers();
        uint256 sumCollateral;

        for (uint256 i = 0; i < borrowers.length; i++) {
            uint256 userCol = vault.getPosition(borrowers[i]).collateralWeth;
            assertEq(userCol, handler.ghost_userCollateral(borrowers[i]), "user collateral mismatch");
            sumCollateral += userCol;
        }

        assertEq(vault.s_totalCollateral(), sumCollateral, "s_totalCollateral != sum(positions)");
        assertGe(weth.balanceOf(address(vault)), vault.s_totalCollateral(), "vault WETH < totalCollateral");
        assertEq(
            weth.balanceOf(address(vault)) - vault.s_totalCollateral(),
            handler.ghost_wethDonated(),
            "unexpected WETH delta"
        );
        assertFalse(handler.ghost_crossUserWithdrawViolation(), "cross-user collateral withdrawal violation");
    }

    function invariant_HealthFactorActionBoundaries() public view {
        assertFalse(handler.ghost_borrowLeftUnhealthy(), "borrow left borrower with HF < 1e18 or stale oracle");
        assertFalse(
            handler.ghost_withdrawLeftUnhealthy(), "withdrawCollateral left borrower with HF < 1e18 or stale oracle"
        );
    }

    function invariant_TokenConservationAndLiquidityBounds() public view {
        address[] memory borrowers = handler.getBorrowers();
        address[] memory liquidators = handler.getLiquidators();

        uint256 expectedVaultWeth = handler.ghost_wethDeposited() + handler.ghost_wethDonated()
            - handler.ghost_wethWithdrawn() - handler.ghost_wethSeized();
        assertEq(weth.balanceOf(address(vault)), expectedVaultWeth, "vault WETH conservation violated");

        uint256 expectedAvailableUsdc = handler.ghost_usdcSupplied() + handler.ghost_usdcRepaid()
            + handler.ghost_usdcLiquidated() - handler.ghost_usdcBorrowed() - handler.ghost_usdcWithdrawnByOwner();
        assertEq(vault.s_availableLiquidity(), expectedAvailableUsdc, "s_availableLiquidity conservation violated");
        assertLe(vault.s_availableLiquidity(), usdc.balanceOf(address(vault)), "availableLiquidity > vault USDC");
        assertEq(
            usdc.balanceOf(address(vault)) - vault.s_availableLiquidity(),
            handler.ghost_usdcDonated(),
            "unexpected USDC delta"
        );

        // LP balance sheet: available + withdrawn USDC + active principal + bad debt >= supplied USDC.
        uint256 lpAssetsAndClaimsWad = (vault.s_availableLiquidity() + handler.ghost_usdcWithdrawnByOwner())
            * USDC_TO_WAD + vault.s_totalPrincipal() + vault.s_totalBadDebt();
        uint256 lpSuppliedWad = handler.ghost_usdcSupplied() * USDC_TO_WAD;
        assertGe(lpAssetsAndClaimsWad, lpSuppliedWad, "LP balance-sheet solvency violated");

        uint256 sumWeth = weth.balanceOf(address(vault)) + weth.balanceOf(owner);
        uint256 sumUsdc = usdc.balanceOf(address(vault)) + usdc.balanceOf(owner);
        for (uint256 i = 0; i < borrowers.length; i++) {
            sumWeth += weth.balanceOf(borrowers[i]);
            sumUsdc += usdc.balanceOf(borrowers[i]);
        }
        for (uint256 i = 0; i < liquidators.length; i++) {
            sumWeth += weth.balanceOf(liquidators[i]);
            sumUsdc += usdc.balanceOf(liquidators[i]);
        }
        assertEq(sumWeth, handler.ghost_totalWethMinted(), "system WETH leaked or created");
        assertEq(sumWeth, weth.totalSupply(), "WETH supply mismatch");
        assertEq(sumUsdc, handler.ghost_totalUsdcMinted(), "system USDC leaked or created");
        assertEq(sumUsdc, usdc.totalSupply(), "USDC supply mismatch");
    }

    function invariant_DebtAndRepaymentConsistency() public view {
        assertFalse(handler.ghost_panicOccurred(), "arithmetic panic detected");
        assertFalse(handler.ghost_repaymentInconsistent(), "repayment allocation inconsistent");

        address[] memory borrowers = handler.getBorrowers();
        bool oracleValid = handler.isOracleValid();
        uint256 sumPrincipal;

        for (uint256 i = 0; i < borrowers.length; i++) {
            LendingVault.Position memory pos = vault.getPosition(borrowers[i]);
            uint256 activeDebtWad = vault.getAccruedDebt(borrowers[i]);
            uint256 owedUsdc = vault.getDebtOwedUsdc(borrowers[i]);

            assertGe(activeDebtWad, pos.principalWad, "activeDebtWad < principalWad");
            assertEq(owedUsdc, Math.ceilDiv(activeDebtWad + pos.badDebtWad, USDC_TO_WAD), "getDebtOwedUsdc mismatch");

            if (activeDebtWad == 0) {
                assertEq(pos.interestScaled, 0, "zero active debt with leftover interestScaled");
                assertEq(pos.lastAccrualTimestamp, 0, "zero active debt with non-zero timestamp");
                assertEq(vault.getHealthFactor(borrowers[i]), type(uint256).max, "zero-debt HF must be max");
            }

            if (oracleValid) {
                LendingVault.AccountInfo memory info = vault.getAccountInfo(borrowers[i]);
                assertEq(info.collateralWeth, pos.collateralWeth, "info.collateralWeth mismatch");
                assertEq(info.principalWad, pos.principalWad, "info.principalWad mismatch");
                assertEq(info.badDebtWad, pos.badDebtWad, "info.badDebtWad mismatch");
                assertEq(info.totalDebtWad, info.principalWad + info.accruedInterestWad, "totalDebtWad mismatch");
                assertEq(info.totalDebtWad, activeDebtWad, "getAccruedDebt != info.totalDebtWad");
                assertEq(info.totalOwedUsdc, owedUsdc, "info.totalOwedUsdc != getDebtOwedUsdc");
                assertEq(info.healthFactor, vault.getHealthFactor(borrowers[i]), "info.healthFactor mismatch");
            }

            sumPrincipal += pos.principalWad;
        }

        assertEq(vault.s_totalPrincipal(), sumPrincipal, "s_totalPrincipal != sum(principals)");
    }

    function invariant_LiquidationAndBadDebtConsistency() public view {
        assertFalse(handler.ghost_liquidationViolation(), "liquidation safety invariant violated");
        assertFalse(handler.ghost_badDebtInconsistent(), "bad debt accounting inconsistent after liquidation");

        address[] memory borrowers = handler.getBorrowers();
        uint256 sumBadDebt;

        for (uint256 i = 0; i < borrowers.length; i++) {
            LendingVault.Position memory pos = vault.getPosition(borrowers[i]);
            uint256 activeDebtWad = vault.getAccruedDebt(borrowers[i]);
            if (pos.badDebtWad > 0) {
                assertEq(pos.principalWad, 0, "bad debt coexists with active principal");
                assertEq(pos.interestScaled, 0, "bad debt coexists with interestScaled");
                assertEq(activeDebtWad, 0, "bad debt coexists with active debt");
            }
            sumBadDebt += pos.badDebtWad;
        }

        assertEq(vault.s_totalBadDebt(), sumBadDebt, "s_totalBadDebt != sum(badDebtWad)");
        assertEq(
            vault.s_totalBadDebt(),
            handler.ghost_badDebtRecorded() - handler.ghost_badDebtRepaid(),
            "bad debt ghost flow mismatch"
        );
    }
}

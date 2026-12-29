// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {LendingVault} from "../../src/LendingVault.sol";
import {OracleLib} from "../../src/libraries/OracleLib.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";
import {DeployLendingVault} from "../../script/DeployLendingVault.s.sol";
import {HelperConfig} from "../../script/HelperConfig.s.sol";

/// @notice ERC20 mock with transfer/transferFrom callbacks for reentrancy and CEI checks.
contract CallbackERC20 is MockERC20 {
    enum Mode {
        None,
        ReenterRevert,
        ReadOnlyObserve
    }

    Mode public mode;
    bool public triggerOnTransfer;
    bool public triggerOnTransferFrom;
    address public target;
    bytes public payload;

    bool public observed;
    uint256 public observedAvailableLiquidity;
    uint256 public observedTotalCollateral;
    uint256 public observedUserCollateral;
    uint256 public observedUserPrincipal;
    address public observedUser;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) MockERC20(name_, symbol_, decimals_) {}

    function armReenter(address target_, bytes calldata payload_, bool onTransfer_, bool onTransferFrom_) external {
        mode = Mode.ReenterRevert;
        target = target_;
        payload = payload_;
        triggerOnTransfer = onTransfer_;
        triggerOnTransferFrom = onTransferFrom_;
    }

    function armObserver(address target_, address user_, bool onTransfer_, bool onTransferFrom_) external {
        mode = Mode.ReadOnlyObserve;
        target = target_;
        observedUser = user_;
        observed = false;
        triggerOnTransfer = onTransfer_;
        triggerOnTransferFrom = onTransferFrom_;
    }

    function disarm() external {
        mode = Mode.None;
        triggerOnTransfer = false;
        triggerOnTransferFrom = false;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (triggerOnTransfer) _hook();
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (triggerOnTransferFrom) _hook();
        return super.transferFrom(from, to, value);
    }

    function _hook() private {
        if (mode == Mode.ReenterRevert) {
            mode = Mode.None; // prevent infinite recursion if call were ever allowed
            (bool ok, bytes memory ret) = target.call(payload);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        } else if (mode == Mode.ReadOnlyObserve) {
            mode = Mode.None;
            LendingVault v = LendingVault(target);
            LendingVault.AccountInfo memory info = v.getAccountInfo(observedUser);
            observed = true;
            observedAvailableLiquidity = v.s_availableLiquidity();
            observedTotalCollateral = v.s_totalCollateral();
            observedUserCollateral = info.collateralWeth;
            observedUserPrincipal = info.principalWad;
        }
    }
}

contract LendingVaultTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant USDC_TO_WAD = 1e12;
    int256 internal constant INITIAL_ETH_PRICE = 2000e8;
    uint256 internal constant INITIAL_LIQUIDITY = 1_000_000e6;
    uint256 internal constant START_TIMESTAMP = 1_700_000_000;

    MockERC20 internal weth;
    MockERC20 internal usdc;
    MockV3Aggregator internal priceFeed;
    LendingVault internal vault;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal charlie = makeAddr("charlie");
    address internal liquidator = makeAddr("liquidator");

    function setUp() public {
        vm.warp(START_TIMESTAMP);

        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        priceFeed = new MockV3Aggregator(8, INITIAL_ETH_PRICE);
        vault = new LendingVault(address(weth), address(usdc), address(priceFeed), owner);

        usdc.mint(owner, INITIAL_LIQUIDITY * 2);
        vm.startPrank(owner);
        usdc.approve(address(vault), type(uint256).max);
        vault.supplyLiquidity(INITIAL_LIQUIDITY);
        vm.stopPrank();

        address[3] memory users = [alice, bob, charlie];
        for (uint256 i = 0; i < users.length; i++) {
            weth.mint(users[i], 100e18);
            usdc.mint(users[i], 100_000e6);
            vm.startPrank(users[i]);
            weth.approve(address(vault), type(uint256).max);
            usdc.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }

        usdc.mint(liquidator, 1_000_000e6);
        vm.prank(liquidator);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _depositAndBorrow(address user, uint256 collateralWeth, uint256 borrowUsdc) internal {
        vm.startPrank(user);
        vault.depositCollateral(collateralWeth);
        vault.borrow(borrowUsdc);
        vm.stopPrank();
    }

    function _warpAndRefreshOracle(uint256 deltaSeconds) internal {
        skip(deltaSeconds);
        (, int256 answer,,,) = priceFeed.latestRoundData();
        priceFeed.updateAnswer(answer);
    }

    function test_ConstructorSetsImmutablesAndConstants() public view {
        assertEq(address(vault.i_weth()), address(weth));
        assertEq(address(vault.i_usdc()), address(usdc));
        assertEq(address(vault.i_priceFeed()), address(priceFeed));
        assertEq(vault.owner(), owner);
        assertEq(vault.WAD(), 1e18);
        assertEq(vault.LIQUIDATION_THRESHOLD(), 0.8e18);
        assertEq(vault.LIQUIDATION_BONUS(), 0.05e18);
        assertEq(vault.CLOSE_FACTOR(), 1e18);
        assertEq(vault.ANNUAL_INTEREST_RATE(), 0.05e18);
        assertEq(vault.SECONDS_PER_YEAR(), 365 days);
        assertEq(vault.INTEREST_SCALE(), 365 days * 1e18);
        assertEq(vault.MIN_HEALTH_FACTOR(), 1e18);
        assertEq(vault.PRICE_PRECISION(), 1e8);
        assertEq(vault.USDC_TO_WAD(), 1e12);
        assertEq(vault.WETH_DECIMALS(), 18);
        assertEq(vault.USDC_DECIMALS(), 6);
        assertEq(vault.ORACLE_TIMEOUT(), 3 hours);
    }

    function test_ConstructorRevertsOnZeroAddresses() public {
        vm.expectRevert(LendingVault.LendingVault__ZeroAddress.selector);
        new LendingVault(address(0), address(usdc), address(priceFeed), owner);

        vm.expectRevert(LendingVault.LendingVault__ZeroAddress.selector);
        new LendingVault(address(weth), address(0), address(priceFeed), owner);

        vm.expectRevert(LendingVault.LendingVault__ZeroAddress.selector);
        new LendingVault(address(weth), address(usdc), address(0), owner);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new LendingVault(address(weth), address(usdc), address(priceFeed), address(0));
    }

    function test_ConstructorRevertsOnInvalidTokenDecimals() public {
        MockERC20 badWeth = new MockERC20("Bad WETH", "BWETH", 8);
        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__InvalidTokenDecimals.selector, address(badWeth), 18, 8)
        );
        new LendingVault(address(badWeth), address(usdc), address(priceFeed), owner);

        MockERC20 badUsdc = new MockERC20("Bad USDC", "BUSDC", 18);
        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__InvalidTokenDecimals.selector, address(badUsdc), 6, 18)
        );
        new LendingVault(address(weth), address(badUsdc), address(priceFeed), owner);
    }

    function test_ConstructorRevertsOnInvalidOracleDecimals() public {
        MockV3Aggregator badFeed = new MockV3Aggregator(18, 2000e18);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidDecimals.selector, 8, 18));
        new LendingVault(address(weth), address(usdc), address(badFeed), owner);
    }

    function test_DeployScriptAndHelperConfig() public {
        vm.chainId(31337);
        DeployLendingVault deployer = new DeployLendingVault();
        (LendingVault deployed, HelperConfig config) = deployer.run();

        HelperConfig.NetworkConfig memory net = config.getConfig(address(this));
        HelperConfig.NetworkConfig memory directConfig = config.getConfig();
        assertEq(directConfig.weth, net.weth);
        assertEq(directConfig.usdc, net.usdc);
        assertEq(directConfig.priceFeed, net.priceFeed);
        assertEq(directConfig.owner, address(this));
        assertEq(address(deployed.i_weth()), net.weth);
        assertEq(address(deployed.i_usdc()), net.usdc);
        assertEq(address(deployed.i_priceFeed()), net.priceFeed);
        assertEq(deployed.owner(), address(this));

        vm.setEnv("WETH_ADDRESS", vm.toString(address(weth)));
        vm.setEnv("USDC_ADDRESS", vm.toString(address(usdc)));
        vm.setEnv("ETH_USD_PRICE_FEED", vm.toString(address(priceFeed)));
        vm.setEnv("OWNER_ADDRESS", vm.toString(owner));

        HelperConfig.NetworkConfig memory anvilOverridden = config.getOrCreateAnvilConfig(alice);
        assertEq(anvilOverridden.owner, owner);

        vm.chainId(11155111);
        (LendingVault liveDeployed, HelperConfig liveHelper) = deployer.run();
        HelperConfig.NetworkConfig memory liveNet = liveHelper.getEnvConfig();
        assertEq(liveHelper.getConfig().owner, owner);
        assertEq(liveNet.weth, address(weth));
        assertEq(liveNet.usdc, address(usdc));
        assertEq(liveNet.priceFeed, address(priceFeed));
        assertEq(liveNet.owner, owner);
        assertEq(address(liveDeployed.i_weth()), address(weth));
        assertEq(address(liveDeployed.i_usdc()), address(usdc));
        assertEq(address(liveDeployed.i_priceFeed()), address(priceFeed));
        assertEq(liveDeployed.owner(), owner);
    }

    function test_MocksMetadataAndBurn() public {
        assertEq(priceFeed.description(), "MockV3Aggregator ETH / USD");
        assertEq(priceFeed.version(), 4);
        (uint80 rId, int256 ans, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) =
            priceFeed.getRoundData(1);
        assertEq(rId, 1);
        assertEq(ans, INITIAL_ETH_PRICE);
        assertEq(startedAt, START_TIMESTAMP);
        assertEq(updatedAt, START_TIMESTAMP);
        assertEq(answeredInRound, 1);

        uint256 beforeBal = weth.balanceOf(alice);
        weth.burn(alice, 1e18);
        assertEq(weth.balanceOf(alice), beforeBal - 1e18);
    }

    function test_SupplyAndWithdrawLiquidity() public {
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY);
        assertEq(usdc.balanceOf(address(vault)), INITIAL_LIQUIDITY);

        vm.expectEmit(true, false, false, true);
        emit LendingVault.LiquiditySupplied(owner, 50_000e6);
        vm.prank(owner);
        vault.supplyLiquidity(50_000e6);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY + 50_000e6);

        uint256 ownerBefore = usdc.balanceOf(owner);
        vm.expectEmit(true, false, false, true);
        emit LendingVault.LiquidityWithdrawn(owner, INITIAL_LIQUIDITY + 50_000e6);
        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY + 50_000e6);

        assertEq(vault.s_availableLiquidity(), 0);
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(owner), ownerBefore + INITIAL_LIQUIDITY + 50_000e6);
    }

    function test_OwnerCanWithdrawCollectedInterest() public {
        _depositAndBorrow(alice, 1e18, 1000e6);
        _warpAndRefreshOracle(365 days);

        vm.prank(alice);
        vault.repay(type(uint256).max);

        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY + 50e6);
        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY + 50e6);
        assertEq(vault.s_availableLiquidity(), 0);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_LiquidityRevertsOnUnauthorizedZeroAndExcess() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        vault.supplyLiquidity(100e6);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        vault.withdrawLiquidity(100e6);

        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(owner);
        vault.supplyLiquidity(0);

        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(owner);
        vault.withdrawLiquidity(0);

        vm.expectRevert(
            abi.encodeWithSelector(
                LendingVault.LendingVault__InsufficientLiquidity.selector, INITIAL_LIQUIDITY + 1, INITIAL_LIQUIDITY
            )
        );
        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY + 1);
    }

    function test_UnsolicitedDirectTransfersAreIgnoredByAccounting() public {
        vm.prank(alice);
        assertTrue(usdc.transfer(address(vault), 500e6));

        assertEq(usdc.balanceOf(address(vault)), INITIAL_LIQUIDITY + 500e6);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY);

        vm.expectRevert(
            abi.encodeWithSelector(
                LendingVault.LendingVault__InsufficientLiquidity.selector, INITIAL_LIQUIDITY + 1, INITIAL_LIQUIDITY
            )
        );
        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY + 1);

        vm.prank(alice);
        assertTrue(weth.transfer(address(vault), 2e18));
        assertEq(weth.balanceOf(address(vault)), 2e18);
        assertEq(vault.s_totalCollateral(), 0);
        assertEq(vault.getCollateralValueInUsd(alice), 0);
    }

    function test_Ownable2StepFlow() public {
        address newOwner = makeAddr("newOwner");

        vm.prank(owner);
        vault.transferOwnership(newOwner);
        assertEq(vault.owner(), owner);
        assertEq(vault.pendingOwner(), newOwner);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, newOwner));
        vm.prank(newOwner);
        vault.withdrawLiquidity(1e6);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        vault.acceptOwnership();

        vm.prank(newOwner);
        vault.acceptOwnership();
        assertEq(vault.owner(), newOwner);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        vault.withdrawLiquidity(1e6);

        vm.prank(newOwner);
        vault.withdrawLiquidity(1e6);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY - 1e6);
    }

    function test_DepositAndWithdrawCollateralWithoutDebt() public {
        vm.expectEmit(true, false, false, true);
        emit LendingVault.CollateralDeposited(alice, 2e18);
        vm.prank(alice);
        vault.depositCollateral(2e18);

        assertEq(vault.s_totalCollateral(), 2e18);
        assertEq(weth.balanceOf(address(vault)), 2e18);
        assertEq(vault.getCollateralValueInUsd(alice), 4000e18);
        assertEq(vault.getHealthFactor(alice), type(uint256).max);

        // Debt-free withdrawal must stay available when the oracle is down.
        priceFeed.updateAnswer(0);

        vm.expectEmit(true, false, false, true);
        emit LendingVault.CollateralWithdrawn(alice, 2e18);
        vm.prank(alice);
        vault.withdrawCollateral(2e18);

        assertEq(vault.s_totalCollateral(), 0);
        assertEq(weth.balanceOf(address(vault)), 0);
    }

    function test_GetPositionAndMaxWithdrawCollateralDuringOracleOutage() public {
        vm.prank(alice);
        vault.depositCollateral(2e18);

        priceFeed.updateAnswer(0);
        skip(4 hours);

        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidPrice.selector, int256(0)));
        vault.getAccountInfo(alice);

        LendingVault.Position memory pos = vault.getPosition(alice);
        assertEq(pos.collateralWeth, 2e18);
        assertEq(pos.principalWad, 0);
        assertEq(pos.interestScaled, 0);
        assertEq(pos.badDebtWad, 0);
        assertEq(pos.lastAccrualTimestamp, 0);

        uint256 aliceWethBefore = weth.balanceOf(alice);
        vm.expectEmit(true, false, false, true);
        emit LendingVault.CollateralWithdrawn(alice, 2e18);
        vm.prank(alice);
        vault.withdrawCollateral(type(uint256).max);

        assertEq(weth.balanceOf(alice), aliceWethBefore + 2e18);
        assertEq(vault.getPosition(alice).collateralWeth, 0);
        assertEq(vault.s_totalCollateral(), 0);

        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__InsufficientCollateral.selector, type(uint256).max, 0)
        );
        vm.prank(alice);
        vault.withdrawCollateral(type(uint256).max);

        priceFeed.updateAnswer(INITIAL_ETH_PRICE);
        _depositAndBorrow(alice, 2e18, 500e6);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 0));
        vm.prank(alice);
        vault.withdrawCollateral(type(uint256).max);
    }

    function test_DepositWorksDuringOracleOutage() public {
        priceFeed.updateAnswer(-100);
        vm.prank(alice);
        vault.depositCollateral(1e18);
        assertEq(vault.s_totalCollateral(), 1e18);
    }

    function test_CollateralRevertsOnZeroAndExcessAndIsolation() public {
        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(alice);
        vault.depositCollateral(0);

        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(alice);
        vault.withdrawCollateral(0);

        vm.prank(alice);
        vault.depositCollateral(1e18);

        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__InsufficientCollateral.selector, 1e18 + 1, 1e18)
        );
        vm.prank(alice);
        vault.withdrawCollateral(1e18 + 1);

        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__InsufficientCollateral.selector, 1, 0));
        vm.prank(bob);
        vault.withdrawCollateral(1);
    }

    function test_WithdrawCollateralExactHealthFactorBoundary() public {
        _depositAndBorrow(alice, 2e18, 1600e6);

        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 999999999999999999)
        );
        vm.prank(alice);
        vault.withdrawCollateral(1e18 + 1);

        vm.prank(alice);
        vault.withdrawCollateral(1e18);
        assertEq(vault.getHealthFactor(alice), 1e18);

        _warpAndRefreshOracle(1);
        vm.expectRevert();
        vm.prank(alice);
        vault.withdrawCollateral(1);
    }

    function test_BorrowExactBoundaryAndRevertAbove() public {
        vm.prank(alice);
        vault.depositCollateral(1e18);

        vm.expectRevert(
            abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 999999999375000000)
        );
        vm.prank(alice);
        vault.borrow(1600e6 + 1);

        uint256 aliceUsdcBefore = usdc.balanceOf(alice);
        vm.expectEmit(true, false, false, true);
        emit LendingVault.Borrowed(alice, 1600e6);
        vm.prank(alice);
        vault.borrow(1600e6);

        assertEq(usdc.balanceOf(alice), aliceUsdcBefore + 1600e6);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY - 1600e6);
        assertEq(vault.s_totalPrincipal(), 1600e18);
        assertEq(vault.getHealthFactor(alice), 1e18);
    }

    function test_BorrowRevertsOnZeroNoCollateralAndInsufficientLiquidity() public {
        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(alice);
        vault.borrow(0);

        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 0));
        vm.prank(alice);
        vault.borrow(1e6);

        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY - 100e6);

        vm.prank(alice);
        vault.depositCollateral(1e18);

        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__InsufficientLiquidity.selector, 101e6, 100e6));
        vm.prank(alice);
        vault.borrow(101e6);
    }

    function test_MultipleBorrowersShareVaultLiquidity() public {
        vm.prank(owner);
        vault.withdrawLiquidity(INITIAL_LIQUIDITY - 1500e6);

        _depositAndBorrow(alice, 1e18, 1000e6);
        _depositAndBorrow(bob, 1e18, 500e6);
        assertEq(vault.s_availableLiquidity(), 0);
        assertEq(vault.s_totalPrincipal(), 1500e18);

        vm.prank(charlie);
        vault.depositCollateral(1e18);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__InsufficientLiquidity.selector, 1e6, 0));
        vm.prank(charlie);
        vault.borrow(1e6);

        vm.prank(alice);
        vault.repay(400e6);
        assertEq(vault.s_availableLiquidity(), 400e6);

        vm.prank(charlie);
        vault.borrow(400e6);
        assertEq(vault.s_availableLiquidity(), 0);
        assertEq(vault.s_totalPrincipal(), 1500e18);
    }

    function test_InterestExactNumericalExamples() public {
        _depositAndBorrow(alice, 2e18, 1000e6);

        // 1s accrual (~1.585 micro-USDC) rounds up to 2 micro-USDC in token units.
        _warpAndRefreshOracle(1);
        assertEq(vault.getAccruedDebt(alice), 1000e18 + 1_585_489_599_189);
        assertEq(vault.getDebtOwedUsdc(alice), 1000_000002);

        _warpAndRefreshOracle(3599);
        assertEq(vault.getAccruedDebt(alice), 1000e18 + 5_707_762_557_077_626);
        assertEq(vault.getDebtOwedUsdc(alice), 1000_005708);

        _warpAndRefreshOracle(365 days - 3600);
        assertEq(vault.getAccruedDebt(alice), 1050e18);
        assertEq(vault.getDebtOwedUsdc(alice), 1050e6);

        LendingVault.AccountInfo memory info = vault.getAccountInfo(alice);
        assertEq(info.collateralWeth, 2e18);
        assertEq(info.principalWad, 1000e18);
        assertEq(info.accruedInterestWad, 50e18);
        assertEq(info.badDebtWad, 0);
        assertEq(info.totalDebtWad, 1050e18);
        assertEq(info.totalOwedUsdc, 1050e6);
        assertEq(info.collateralValueUsdWad, 4000e18);
        assertEq(info.healthFactor, (uint256(4000e18) * 0.8e18) / 1050e18);
    }

    function test_InterestNeverCompoundsAcrossCheckpointsAndBorrows() public {
        _depositAndBorrow(alice, 5e18, 1000e6);

        _warpAndRefreshOracle(365 days);
        vm.expectEmit(true, false, false, true);
        emit LendingVault.InterestAccrued(alice, 365 days, 50e18);
        vm.prank(alice);
        vault.withdrawCollateral(1);

        _warpAndRefreshOracle(365 days);
        assertEq(vault.getAccruedDebt(alice), 1100e18);

        vm.prank(alice);
        vault.borrow(1000e6);
        LendingVault.AccountInfo memory afterSecondBorrow = vault.getAccountInfo(alice);
        assertEq(afterSecondBorrow.principalWad, 2000e18);
        assertEq(afterSecondBorrow.accruedInterestWad, 100e18);

        _warpAndRefreshOracle(365 days);
        assertEq(vault.getAccruedDebt(alice), 2200e18);
    }

    function test_FractionalInterestPreservedAcrossFrequentInteractions() public {
        _depositAndBorrow(alice, 2e18, 1000e6);
        _depositAndBorrow(bob, 2e18, 1000e6);

        for (uint256 i = 0; i < 360; i++) {
            _warpAndRefreshOracle(10);
            vm.prank(alice);
            vault.withdrawCollateral(1);
        }

        assertEq(vault.getAccruedDebt(alice), vault.getAccruedDebt(bob));
        assertEq(vault.getDebtOwedUsdc(alice), vault.getDebtOwedUsdc(bob));
        assertEq(vault.getAccruedDebt(alice), 1000e18 + 5_707_762_557_077_626);
    }

    function test_SameTimestampInteractionDoesNotDoubleAccrue() public {
        _depositAndBorrow(alice, 2e18, 1000e6);
        vm.prank(alice);
        vault.borrow(500e6);

        LendingVault.AccountInfo memory info = vault.getAccountInfo(alice);
        assertEq(info.principalWad, 1500e18);
        assertEq(info.accruedInterestWad, 0);
    }

    function test_RepayRevertsOnZeroAndNoDebt() public {
        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(alice);
        vault.repay(0);

        vm.expectRevert(LendingVault.LendingVault__NoDebt.selector);
        vm.prank(alice);
        vault.repay(1e6);

        vm.expectRevert(LendingVault.LendingVault__NoDebt.selector);
        vm.prank(alice);
        vault.repay(type(uint256).max);
    }

    function test_PartialRepayCoversInterestOnlyThenPrincipal() public {
        _depositAndBorrow(alice, 2e18, 1000e6);
        _warpAndRefreshOracle(3600);

        // Repaying < interestWad deducts `paymentWad * INTEREST_SCALE` from `interestScaled` without touching principal.
        vm.expectEmit(true, false, false, true);
        emit LendingVault.Repaid(alice, 1, 1e12, 0, 0);
        vm.prank(alice);
        vault.repay(1);

        LendingVault.AccountInfo memory afterTiny = vault.getAccountInfo(alice);
        assertEq(afterTiny.principalWad, 1000e18);
        assertEq(afterTiny.accruedInterestWad, 5_706_762_557_077_626);

        uint256 expectedPrincipalPaid = 100e18 - 5_706_762_557_077_626;
        vm.expectEmit(true, false, false, true);
        emit LendingVault.Repaid(alice, 100e6, 5_706_762_557_077_626, expectedPrincipalPaid, 0);
        vm.prank(alice);
        vault.repay(100e6);

        LendingVault.AccountInfo memory afterPartial = vault.getAccountInfo(alice);
        assertEq(afterPartial.accruedInterestWad, 0);
        assertEq(afterPartial.principalWad, 1000e18 - expectedPrincipalPaid);
        assertEq(vault.s_totalPrincipal(), afterPartial.principalWad);

        _warpAndRefreshOracle(365 days);
        uint256 expectedNextInterest = (afterPartial.principalWad * 0.05e18) / 1e18;
        assertApproxEqAbs(vault.getAccruedDebt(alice) - afterPartial.principalWad, expectedNextInterest, 1);
    }

    function test_FullRepaySentinelAndOverpaymentLeaveZeroDust() public {
        _depositAndBorrow(alice, 2e18, 1000e6);
        _warpAndRefreshOracle(3600);

        uint256 quotedBeforeWarp = vault.getDebtOwedUsdc(alice);
        _warpAndRefreshOracle(10);
        uint256 exactOwedAtExec = vault.getDebtOwedUsdc(alice);
        assertGt(exactOwedAtExec, quotedBeforeWarp);

        // Repayment must stay available when the oracle is down.
        priceFeed.updateAnswer(0);

        uint256 aliceUsdcBefore = usdc.balanceOf(alice);
        uint256 availBefore = vault.s_availableLiquidity();
        vm.prank(alice);
        vault.repay(type(uint256).max);

        assertEq(usdc.balanceOf(alice), aliceUsdcBefore - exactOwedAtExec);
        assertEq(vault.s_availableLiquidity(), availBefore + exactOwedAtExec);
        assertEq(vault.getAccruedDebt(alice), 0);
        assertEq(vault.getDebtOwedUsdc(alice), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.getHealthFactor(alice), type(uint256).max);

        skip(365 days);
        assertEq(vault.getAccruedDebt(alice), 0);

        priceFeed.updateAnswer(INITIAL_ETH_PRICE);
        _depositAndBorrow(bob, 2e18, 1000e6);
        _warpAndRefreshOracle(3600);
        uint256 bobOwed = vault.getDebtOwedUsdc(bob);
        uint256 bobUsdcBefore = usdc.balanceOf(bob);

        vm.prank(bob);
        vault.repay(bobOwed + 500e6);

        assertEq(usdc.balanceOf(bob), bobUsdcBefore - bobOwed);
        assertEq(vault.getAccruedDebt(bob), 0);
        assertEq(vault.s_totalPrincipal(), 0);
    }

    function test_RepeatedTinyBorrowRepayCyclesPreventValueExtractionAndDust() public {
        // 1. Same-block 1 micro-USDC cycles (dt = 0): zero value extracted, zero residual dust.
        vm.prank(alice);
        vault.depositCollateral(1e18);

        uint256 aliceStartUsdc = usdc.balanceOf(alice);
        for (uint256 i = 0; i < 20; i++) {
            vm.startPrank(alice);
            vault.borrow(1);
            vault.repay(i % 2 == 0 ? 1 : type(uint256).max);
            vm.stopPrank();
        }
        assertEq(usdc.balanceOf(alice), aliceStartUsdc);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY);
        assertEq(vault.s_totalPrincipal(), 0);
        LendingVault.Position memory alicePos = vault.getPosition(alice);
        assertEq(alicePos.principalWad, 0);
        assertEq(alicePos.interestScaled, 0);
        assertEq(alicePos.lastAccrualTimestamp, 0);
        assertEq(alicePos.badDebtWad, 0);

        // 2. Small time-delta (1s..5s) full-repay cycles with 1 micro-USDC: rounding strictly favors vault.
        uint256 totalBorrowed;
        uint256 totalRepaid;
        for (uint256 i = 0; i < 15; i++) {
            vm.prank(alice);
            vault.borrow(1);
            totalBorrowed += 1;

            _warpAndRefreshOracle((i % 5) + 1);

            uint256 balBefore = usdc.balanceOf(alice);
            vm.prank(alice);
            vault.repay(type(uint256).max);
            uint256 paid = balBefore - usdc.balanceOf(alice);
            assertEq(paid, 2);
            totalRepaid += paid;

            alicePos = vault.getPosition(alice);
            assertEq(alicePos.principalWad, 0);
            assertEq(alicePos.interestScaled, 0);
            assertEq(alicePos.lastAccrualTimestamp, 0);
            assertEq(vault.getAccruedDebt(alice), 0);
            assertEq(vault.getDebtOwedUsdc(alice), 0);
        }
        assertEq(totalRepaid, 30);
        assertGt(totalRepaid, totalBorrowed);
        assertEq(aliceStartUsdc - usdc.balanceOf(alice), totalRepaid - totalBorrowed);
        assertEq(vault.s_availableLiquidity(), INITIAL_LIQUIDITY + (totalRepaid - totalBorrowed));
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());

        // 3. Adversarial repeated borrow(1) + partial repay(1) across 1s deltas cannot round away interest dust.
        vm.prank(bob);
        vault.depositCollateral(1e18);
        uint256 bobStartUsdc = usdc.balanceOf(bob);
        uint256 prevPrincipalWad;

        for (uint256 i = 0; i < 25; i++) {
            vm.prank(bob);
            vault.borrow(1);
            _warpAndRefreshOracle(1);
            vm.prank(bob);
            vault.repay(1);

            LendingVault.Position memory bobPos = vault.getPosition(bob);
            assertGt(bobPos.principalWad, prevPrincipalWad);
            assertGt(bobPos.lastAccrualTimestamp, 0);
            prevPrincipalWad = bobPos.principalWad;
        }

        // Bob extracted 0 USDC net, still owes dust debt, and cannot exit full collateral until settling.
        assertEq(usdc.balanceOf(bob), bobStartUsdc);
        assertGe(vault.getDebtOwedUsdc(bob), 1);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 0));
        vm.prank(bob);
        vault.withdrawCollateral(type(uint256).max);

        uint256 bobFinalOwed = vault.getDebtOwedUsdc(bob);
        vm.prank(bob);
        vault.repay(type(uint256).max);
        assertEq(bobStartUsdc - usdc.balanceOf(bob), bobFinalOwed);
        assertGt(bobFinalOwed, 0);

        LendingVault.Position memory bobAfter = vault.getPosition(bob);
        assertEq(bobAfter.principalWad, 0);
        assertEq(bobAfter.interestScaled, 0);
        assertEq(bobAfter.lastAccrualTimestamp, 0);
        assertEq(bobAfter.badDebtWad, 0);
        assertEq(vault.getAccruedDebt(bob), 0);
        assertEq(vault.getDebtOwedUsdc(bob), 0);

        vm.prank(bob);
        vault.withdrawCollateral(type(uint256).max);
        assertEq(vault.getPosition(bob).collateralWeth, 0);

        // 4. 1-wei WETH cannot borrow 1 micro-USDC; minimal collateral (625_000_000 wei) settles cleanly with zero dust.
        vm.startPrank(charlie);
        vault.depositCollateral(1);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__HealthFactorTooLow.selector, 1_600_000_000));
        vault.borrow(1);

        vault.depositCollateral(625_000_000 - 1);
        uint256 charlieStartUsdc = usdc.balanceOf(charlie);
        vault.borrow(1);
        vm.stopPrank();

        _warpAndRefreshOracle(1);
        vm.startPrank(charlie);
        vault.repay(type(uint256).max);
        vault.withdrawCollateral(type(uint256).max);
        vm.stopPrank();

        assertEq(charlieStartUsdc - usdc.balanceOf(charlie), 1);
        assertEq(vault.getPosition(charlie).collateralWeth, 0);
        assertEq(vault.getAccruedDebt(charlie), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(usdc.balanceOf(address(vault)), vault.s_availableLiquidity());
    }

    function test_LiquidateRevertsOnZeroAmountAndHealthyPositions() public {
        vm.expectRevert(LendingVault.LendingVault__ZeroAmount.selector);
        vm.prank(liquidator);
        vault.liquidate(alice, 0);

        // Zero-debt accounts short-circuit before reading the oracle.
        priceFeed.updateAnswer(0);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__PositionHealthy.selector, type(uint256).max));
        vm.prank(liquidator);
        vault.liquidate(alice, 100e6);

        priceFeed.updateAnswer(INITIAL_ETH_PRICE);
        _depositAndBorrow(alice, 1e18, 1600e6);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__PositionHealthy.selector, 1e18));
        vm.prank(liquidator);
        vault.liquidate(alice, 100e6);
    }

    function test_LiquidateExactFivePercentBonusAtTwoThousandEth() public {
        priceFeed.updateAnswer(2500e8);
        _depositAndBorrow(alice, 1e18, 1700e6);

        priceFeed.updateAnswer(2000e8);
        assertEq(vault.getHealthFactor(alice), 941_176_470_588_235_294);

        uint256 liqUsdcBefore = usdc.balanceOf(liquidator);
        uint256 liqWethBefore = weth.balanceOf(liquidator);

        vm.expectEmit(true, true, false, true);
        emit LendingVault.Liquidated(liquidator, alice, 1000e6, 0.525e18);
        vm.prank(liquidator);
        vault.liquidate(alice, 1000e6);

        assertEq(usdc.balanceOf(liquidator), liqUsdcBefore - 1000e6);
        assertEq(weth.balanceOf(liquidator), liqWethBefore + 0.525e18);
        assertEq(vault.s_totalCollateral(), 0.475e18);
        assertEq(vault.getAccruedDebt(alice), 700e18);
    }

    function test_LiquidatePartialAndFullCloseFactor100Percent() public {
        _depositAndBorrow(alice, 1e18, 1600e6);
        _depositAndBorrow(bob, 1e18, 1600e6);
        priceFeed.updateAnswer(1900e8);
        assertEq(vault.getHealthFactor(alice), 0.95e18);

        vm.prank(liquidator);
        vault.liquidate(alice, 1000e6);

        LendingVault.AccountInfo memory aliceInfo = vault.getAccountInfo(alice);
        assertEq(aliceInfo.collateralWeth, 447_368_421_052_631_579);
        assertEq(aliceInfo.totalDebtWad, 600e18);
        assertEq(aliceInfo.healthFactor, 1_133_333_333_333_333_333);
        assertEq(aliceInfo.badDebtWad, 0);

        uint256 liqUsdcBefore = usdc.balanceOf(liquidator);
        uint256 liqWethBefore = weth.balanceOf(liquidator);
        vm.prank(liquidator);
        vault.liquidate(bob, type(uint256).max);

        assertEq(usdc.balanceOf(liquidator), liqUsdcBefore - 1600e6);
        assertEq(weth.balanceOf(liquidator), liqWethBefore + 884_210_526_315_789_473);
        LendingVault.AccountInfo memory bobInfo = vault.getAccountInfo(bob);
        assertEq(bobInfo.collateralWeth, 115_789_473_684_210_527);
        assertEq(bobInfo.principalWad, 0);
        assertEq(bobInfo.totalDebtWad, 0);
        assertEq(bobInfo.healthFactor, type(uint256).max);
    }

    function test_LiquidateTriggeredByInterestAccrual() public {
        _depositAndBorrow(alice, 1e18, 1600e6);
        _warpAndRefreshOracle(1 days);

        assertLt(vault.getHealthFactor(alice), 1e18);
        uint256 expectedUsdc = vault.getDebtOwedUsdc(alice);
        assertEq(expectedUsdc, 1600_219179);

        uint256 liqWethBefore = weth.balanceOf(liquidator);
        vm.prank(liquidator);
        vault.liquidate(alice, type(uint256).max);

        assertEq(weth.balanceOf(liquidator) - liqWethBefore, 840_115_068_493_150_684);
        assertEq(vault.getAccruedDebt(alice), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.getHealthFactor(alice), type(uint256).max);
    }

    function test_LiquidateInsufficientCollateralRecordsBadDebtAndBlocksBorrow() public {
        _depositAndBorrow(alice, 1e18, 1600e6);
        priceFeed.updateAnswer(1500e8);
        assertEq(vault.getHealthFactor(alice), 0.75e18);

        uint256 liqUsdcBefore = usdc.balanceOf(liquidator);
        uint256 liqWethBefore = weth.balanceOf(liquidator);
        uint256 availBefore = vault.s_availableLiquidity();

        vm.expectEmit(true, false, false, true);
        emit LendingVault.BadDebtRecorded(alice, 171_428572e12);
        vm.expectEmit(true, true, false, true);
        emit LendingVault.Liquidated(liquidator, alice, 1428_571428, 1e18);
        vm.prank(liquidator);
        vault.liquidate(alice, type(uint256).max);

        assertEq(usdc.balanceOf(liquidator), liqUsdcBefore - 1428_571428);
        assertEq(weth.balanceOf(liquidator), liqWethBefore + 1e18);
        assertEq(vault.s_availableLiquidity(), availBefore + 1428_571428);
        assertEq(vault.s_totalCollateral(), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.s_totalBadDebt(), 171_428572e12);

        LendingVault.AccountInfo memory info = vault.getAccountInfo(alice);
        assertEq(info.collateralWeth, 0);
        assertEq(info.principalWad, 0);
        assertEq(info.accruedInterestWad, 0);
        assertEq(info.badDebtWad, 171_428572e12);
        assertEq(info.totalDebtWad, 0);
        assertEq(info.totalOwedUsdc, 171_428572);
        assertEq(info.healthFactor, type(uint256).max);

        _warpAndRefreshOracle(365 days);
        assertEq(vault.getAccruedDebt(alice), 0);
        assertEq(vault.getDebtOwedUsdc(alice), 171_428572);

        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__PositionHealthy.selector, type(uint256).max));
        vm.prank(liquidator);
        vault.liquidate(alice, 10e6);

        vm.startPrank(alice);
        vault.depositCollateral(2e18);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__OutstandingBadDebt.selector, 171_428572e12));
        vault.borrow(100e6);
        vault.withdrawCollateral(1e18);

        vm.expectEmit(true, false, false, true);
        emit LendingVault.Repaid(alice, 100e6, 0, 0, 100e18);
        vault.repay(100e6);
        assertEq(vault.s_totalBadDebt(), 71_428572e12);

        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__OutstandingBadDebt.selector, 71_428572e12));
        vault.borrow(10e6);

        vault.repay(type(uint256).max);
        assertEq(vault.s_totalBadDebt(), 0);
        assertEq(vault.getDebtOwedUsdc(alice), 0);

        vault.borrow(500e6);
        assertEq(vault.s_totalPrincipal(), 500e18);
        vm.stopPrank();
    }

    function test_LiquidateDustWriteOffSkipsZeroUsdcTransfer() public {
        _depositAndBorrow(alice, 1e18, 1600e6);
        priceFeed.updateAnswer(1000e8);

        // Leaves 400_000_000 wei WETH whose justified debt (380_952_380_952 WAD) floors to 0 USDC.
        vm.prank(liquidator);
        vault.liquidate(alice, 952_380952);
        assertEq(vault.s_totalCollateral(), 400_000_000);
        assertEq(vault.getAccruedDebt(alice), 647_619048e12);

        address zeroUsdcLiquidator = makeAddr("zeroUsdcLiquidator");
        assertEq(usdc.balanceOf(zeroUsdcLiquidator), 0);

        vm.expectEmit(true, false, false, true);
        emit LendingVault.BadDebtRecorded(alice, 647_619048e12);
        vm.expectEmit(true, true, false, true);
        emit LendingVault.Liquidated(zeroUsdcLiquidator, alice, 0, 400_000_000);
        vm.prank(zeroUsdcLiquidator);
        vault.liquidate(alice, type(uint256).max);

        assertEq(weth.balanceOf(zeroUsdcLiquidator), 400_000_000);
        assertEq(vault.s_totalCollateral(), 0);
        assertEq(vault.s_totalPrincipal(), 0);
        assertEq(vault.s_totalBadDebt(), 647_619048e12);
    }

    function test_LiquidateExactCollateralExhaustionWithAndWithoutBadDebt() public {
        priceFeed.updateAnswer(2500e8);
        _depositAndBorrow(alice, 0.525e18, 1000e6);
        _depositAndBorrow(bob, 0.525e18, 1050e6);
        priceFeed.updateAnswer(2000e8);

        vm.prank(liquidator);
        vault.liquidate(alice, 1000e6);
        LendingVault.AccountInfo memory aliceInfo = vault.getAccountInfo(alice);
        assertEq(aliceInfo.collateralWeth, 0);
        assertEq(aliceInfo.totalDebtWad, 0);
        assertEq(aliceInfo.badDebtWad, 0);
        assertEq(vault.s_totalBadDebt(), 0);

        vm.expectEmit(true, false, false, true);
        emit LendingVault.BadDebtRecorded(bob, 50e18);
        vm.prank(liquidator);
        vault.liquidate(bob, 1000e6);
        LendingVault.AccountInfo memory bobInfo = vault.getAccountInfo(bob);
        assertEq(bobInfo.collateralWeth, 0);
        assertEq(bobInfo.totalDebtWad, 0);
        assertEq(bobInfo.badDebtWad, 50e18);
        assertEq(vault.s_totalBadDebt(), 50e18);
    }

    function test_LiquidateOneWeiBoundaryAndZeroUsdcDustWriteOff() public {
        // Leaves 1 wei WETH collateral and 1586 wei WAD residual principal.
        _depositAndBorrow(alice, 625_000_000, 1);
        _warpAndRefreshOracle(1);

        vm.startPrank(alice);
        vault.repay(1);
        vault.withdrawCollateral(624_999_999);
        vm.stopPrank();

        assertEq(vault.getPosition(alice).collateralWeth, 1);
        assertEq(vault.getPosition(alice).principalWad, 1586);

        // At $1,800: justifiedWad (1714) >= debt (1586), but seizure floors to 0 wei.
        priceFeed.updateAnswer(1800e8);
        assertLt(vault.getHealthFactor(alice), 1e18);
        vm.expectRevert(LendingVault.LendingVault__LiquidationAmountTooSmall.selector);
        vm.prank(liquidator);
        vault.liquidate(alice, type(uint256).max);

        // At $1,500: justifiedWad (1428) < debt (1586), triggering 0-USDC dust write-off.
        priceFeed.updateAnswer(1500e8);
        address zeroUsdcLiquidator = makeAddr("zeroUsdcLiquidatorOneWei");
        vm.expectEmit(true, false, false, true);
        emit LendingVault.BadDebtRecorded(alice, 1586);
        vm.expectEmit(true, true, false, true);
        emit LendingVault.Liquidated(zeroUsdcLiquidator, alice, 0, 1);
        vm.prank(zeroUsdcLiquidator);
        vault.liquidate(alice, type(uint256).max);

        assertEq(weth.balanceOf(zeroUsdcLiquidator), 1);
        assertEq(vault.getPosition(alice).collateralWeth, 0);
        assertEq(vault.getPosition(alice).badDebtWad, 1586);
        vm.expectRevert(abi.encodeWithSelector(LendingVault.LendingVault__OutstandingBadDebt.selector, 1586));
        vm.prank(alice);
        vault.borrow(1);

        // 700_000_000_000_000_001 wei justifies 1000e18 + 1428 WAD (< 1000e18 + 1586 debt) -> liquidator pays 1000e6.
        priceFeed.updateAnswer(2500e8);
        _depositAndBorrow(bob, 1e18, 1);
        _warpAndRefreshOracle(1);
        vm.startPrank(bob);
        vault.repay(1);
        vault.borrow(1000e6);
        vault.withdrawCollateral(1e18 - 700_000_000_000_000_001);
        vm.stopPrank();

        priceFeed.updateAnswer(1500e8);
        uint256 liqUsdcBefore = usdc.balanceOf(liquidator);
        vm.prank(liquidator);
        vault.liquidate(bob, type(uint256).max);

        assertEq(liqUsdcBefore - usdc.balanceOf(liquidator), 1000e6);
        assertEq(vault.getPosition(bob).collateralWeth, 0);
        assertEq(vault.getPosition(bob).badDebtWad, 1586);
    }

    function test_LiquidateRevertsWhenAmountTooSmallForOneWeiCollateral() public {
        // $1.5e12 -> $1.2e12 puts 1 wei / 1 micro-USDC at HF = 0.96e18 while seizure floors to 0 wei.
        priceFeed.updateAnswer(15e19);
        _depositAndBorrow(alice, 1, 1);

        priceFeed.updateAnswer(12e19);
        vm.expectRevert(LendingVault.LendingVault__LiquidationAmountTooSmall.selector);
        vm.prank(liquidator);
        vault.liquidate(alice, 1);
    }

    function test_OracleFailureModes() public {
        _depositAndBorrow(alice, 2e18, 1000e6);

        priceFeed.updateAnswer(0);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidPrice.selector, int256(0)));
        vault.getCollateralValueInUsd(alice);

        priceFeed.updateAnswer(-50e8);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidPrice.selector, int256(-50e8)));
        vault.getHealthFactor(alice);

        priceFeed.updateRoundData(10, INITIAL_ETH_PRICE, 0, 0, 10);
        vm.expectRevert(OracleLib.OracleLib__InvalidTimestamp.selector);
        vault.getCollateralValueInUsd(alice);

        uint256 nowTs = vm.getBlockTimestamp();
        uint256 futureTs = nowTs + 1;
        priceFeed.updateRoundData(11, INITIAL_ETH_PRICE, nowTs, futureTs, 11);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__FutureTimestamp.selector, futureTs, nowTs));
        vault.getHealthFactor(alice);

        priceFeed.updateRoundData(12, INITIAL_ETH_PRICE, nowTs, nowTs, 11);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__IncompleteRound.selector, uint80(12), uint80(11)));
        vault.getAccountInfo(alice);

        uint256 freshTs = vm.getBlockTimestamp();
        priceFeed.updateRoundData(13, INITIAL_ETH_PRICE, freshTs, freshTs, 13);
        vm.warp(freshTs + 3 hours);
        assertEq(vault.getCollateralValueInUsd(alice), 4000e18);

        vm.warp(freshTs + 3 hours + 1);
        vm.expectRevert(
            abi.encodeWithSelector(OracleLib.OracleLib__StalePrice.selector, freshTs, freshTs + 3 hours + 1)
        );
        vault.getCollateralValueInUsd(alice);

        priceFeed.updateAnswer(INITIAL_ETH_PRICE);
        priceFeed.setDecimals(6);
        vm.expectRevert(abi.encodeWithSelector(OracleLib.OracleLib__InvalidDecimals.selector, 8, 6));
        vault.getCollateralValueInUsd(alice);
    }

    function _deployCallbackVault()
        internal
        returns (LendingVault cbVault, CallbackERC20 cbWeth, CallbackERC20 cbUsdc, MockV3Aggregator cbFeed)
    {
        cbWeth = new CallbackERC20("CB WETH", "CBWETH", 18);
        cbUsdc = new CallbackERC20("CB USDC", "CBUSDC", 6);
        cbFeed = new MockV3Aggregator(8, INITIAL_ETH_PRICE);
        cbVault = new LendingVault(address(cbWeth), address(cbUsdc), address(cbFeed), owner);

        cbUsdc.mint(owner, 500_000e6);
        vm.startPrank(owner);
        cbUsdc.approve(address(cbVault), type(uint256).max);
        cbVault.supplyLiquidity(200_000e6);
        vm.stopPrank();

        cbWeth.mint(alice, 10e18);
        cbUsdc.mint(alice, 50_000e6);
        vm.startPrank(alice);
        cbWeth.approve(address(cbVault), type(uint256).max);
        cbUsdc.approve(address(cbVault), type(uint256).max);
        vm.stopPrank();

        cbUsdc.mint(liquidator, 50_000e6);
        vm.prank(liquidator);
        cbUsdc.approve(address(cbVault), type(uint256).max);
    }

    function test_ReentrancyBlockedOnAllStateChangingEntryPoints() public {
        (LendingVault cbVault, CallbackERC20 cbWeth, CallbackERC20 cbUsdc, MockV3Aggregator cbFeed) =
            _deployCallbackVault();

        cbWeth.armReenter(address(cbVault), abi.encodeCall(LendingVault.depositCollateral, (1e18)), false, true);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(alice);
        cbVault.depositCollateral(2e18);
        cbWeth.disarm();

        vm.prank(alice);
        cbVault.depositCollateral(2e18);

        cbWeth.armReenter(address(cbVault), abi.encodeCall(LendingVault.borrow, (100e6)), true, false);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(alice);
        cbVault.withdrawCollateral(0.5e18);
        cbWeth.disarm();

        cbUsdc.armReenter(address(cbVault), abi.encodeCall(LendingVault.withdrawCollateral, (1e18)), true, false);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(alice);
        cbVault.borrow(1000e6);
        cbUsdc.disarm();

        vm.prank(alice);
        cbVault.borrow(1600e6);

        cbUsdc.armReenter(address(cbVault), abi.encodeCall(LendingVault.repay, (100e6)), false, true);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(alice);
        cbVault.repay(100e6);
        cbUsdc.disarm();

        cbUsdc.armReenter(address(cbVault), abi.encodeCall(LendingVault.withdrawLiquidity, (100e6)), false, true);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(owner);
        cbVault.supplyLiquidity(100e6);
        cbUsdc.disarm();

        cbUsdc.armReenter(address(cbVault), abi.encodeCall(LendingVault.withdrawLiquidity, (100e6)), true, false);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(owner);
        cbVault.withdrawLiquidity(100e6);
        cbUsdc.disarm();

        cbFeed.updateAnswer(900e8);
        cbWeth.armReenter(address(cbVault), abi.encodeCall(LendingVault.liquidate, (alice, 100e6)), true, false);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(liquidator);
        cbVault.liquidate(alice, 500e6);
        cbWeth.disarm();
    }

    function test_CEIStateUpdatedBeforeExternalTokenTransfers() public {
        (LendingVault cbVault, CallbackERC20 cbWeth, CallbackERC20 cbUsdc,) = _deployCallbackVault();

        vm.prank(alice);
        cbVault.depositCollateral(2e18);

        cbUsdc.armObserver(address(cbVault), alice, true, false);
        vm.prank(alice);
        cbVault.borrow(1000e6);
        assertTrue(cbUsdc.observed());
        assertEq(cbUsdc.observedAvailableLiquidity(), 200_000e6 - 1000e6);
        assertEq(cbUsdc.observedUserPrincipal(), 1000e18);

        cbWeth.armObserver(address(cbVault), alice, true, false);
        vm.prank(alice);
        cbVault.withdrawCollateral(0.5e18);
        assertTrue(cbWeth.observed());
        assertEq(cbWeth.observedTotalCollateral(), 1.5e18);
        assertEq(cbWeth.observedUserCollateral(), 1.5e18);
    }
}

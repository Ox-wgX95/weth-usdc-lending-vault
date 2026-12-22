import { maxUint256, parseEventLogs, type Address, type Hex } from "viem";
import { lendingVaultAbi, mockErc20Abi } from "./abi.js";
import {
  ANVIL_CHAIN_ID,
  USDC_DECIMALS,
  USDC_TO_WAD,
  WAD,
  WETH_DECIMALS,
  createVaultPublicClient,
  createVaultWalletClient,
  formatFixed,
  formatHealthFactor,
  formatRevertError,
  isDirectRun,
  loadConfig,
  type OffchainConfig,
  type VaultPublicClient,
  type VaultWalletClient,
} from "./client.js";
import { fetchProtocolSnapshot } from "./monitor.js";

export interface LiquidationExecution {
  borrower: Address;
  txHash: Hex;
  debtCoveredUsdc: bigint;
  collateralSeized: bigint;
  badDebtRecordedWad: bigint;
}

function ceilDiv(a: bigint, b: bigint): bigint {
  return a === 0n ? 0n : (a + b - 1n) / b;
}

async function ensureLiquidatorUsdcAndAllowance(
  publicClient: VaultPublicClient,
  walletClient: VaultWalletClient,
  config: OffchainConfig,
  requiredUsdc: bigint,
  isAnvil: boolean,
): Promise<boolean> {
  const liquidator = walletClient.account.address;

  const balance = await publicClient.readContract({
    address: config.usdcAddress,
    abi: mockErc20Abi,
    functionName: "balanceOf",
    args: [liquidator],
  });

  if (balance < requiredUsdc) {
    if (!isAnvil) {
      console.warn(
        `[liquidator] Insufficient USDC balance (${formatFixed(balance, USDC_DECIMALS, 2)} < ${formatFixed(requiredUsdc, USDC_DECIMALS, 2)}); skipping.`,
      );
      return false;
    }

    const deficit = requiredUsdc - balance;
    console.log(
      `[liquidator] Minting ${formatFixed(deficit, USDC_DECIMALS, 6)} mock USDC to ${liquidator} on Anvil...`,
    );
    const { request: mintReq } = await publicClient.simulateContract({
      address: config.usdcAddress,
      abi: mockErc20Abi,
      functionName: "mint",
      args: [liquidator, deficit],
      account: walletClient.account,
    });
    const mintHash = await walletClient.writeContract(mintReq);
    await publicClient.waitForTransactionReceipt({ hash: mintHash });
  }

  const allowance = await publicClient.readContract({
    address: config.usdcAddress,
    abi: mockErc20Abi,
    functionName: "allowance",
    args: [liquidator, config.vaultAddress],
  });

  if (allowance < requiredUsdc) {
    console.log(`[liquidator] Approving vault ${config.vaultAddress} for USDC...`);
    const { request: approveReq } = await publicClient.simulateContract({
      address: config.usdcAddress,
      abi: mockErc20Abi,
      functionName: "approve",
      args: [config.vaultAddress, maxUint256],
      account: walletClient.account,
    });
    const approveHash = await walletClient.writeContract(approveReq);
    await publicClient.waitForTransactionReceipt({ hash: approveHash });
  }

  return true;
}

export async function runLiquidator(
  publicClient: VaultPublicClient,
  walletClient: VaultWalletClient,
  config: OffchainConfig,
): Promise<LiquidationExecution[]> {
  const chainId = await publicClient.getChainId();
  const isAnvil = chainId === ANVIL_CHAIN_ID;
  const snapshot = await fetchProtocolSnapshot(publicClient, config);

  const targets = snapshot.positions.filter(
    (pos) => pos.totalDebtWad > 0n && pos.healthFactor < WAD,
  );

  if (targets.length === 0) {
    console.log("[liquidator] No liquidatable positions found.");
    return [];
  }

  console.log(
    `[liquidator] Found ${targets.length} liquidatable position(s); executor: ${walletClient.account.address}`,
  );

  const executions: LiquidationExecution[] = [];

  for (const target of targets) {
    // Match Solidity ceilDiv(totalDebtWad, 1e12); add 1 USDC buffer on Anvil for inter-block accrual.
    const requiredUsdc = ceilDiv(target.totalDebtWad, USDC_TO_WAD) + (isAnvil ? 1_000_000n : 0n);

    console.log(
      `[liquidator] Evaluating ${target.borrower} (HF: ${formatHealthFactor(target.healthFactor)}, debt: ${formatFixed(target.totalDebtWad, 18, 6)} USDC)...`,
    );

    const ready = await ensureLiquidatorUsdcAndAllowance(
      publicClient,
      walletClient,
      config,
      requiredUsdc,
      isAnvil,
    );
    if (!ready) continue;

    try {
      const { request } = await publicClient.simulateContract({
        address: config.vaultAddress,
        abi: lendingVaultAbi,
        functionName: "liquidate",
        args: [target.borrower, maxUint256],
        account: walletClient.account,
      });

      const txHash = await walletClient.writeContract(request);
      const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });

      const liquidatedLogs = parseEventLogs({
        abi: lendingVaultAbi,
        eventName: "Liquidated",
        logs: receipt.logs,
      });
      const badDebtLogs = parseEventLogs({
        abi: lendingVaultAbi,
        eventName: "BadDebtRecorded",
        logs: receipt.logs,
      });

      const liqEvent = liquidatedLogs[0];
      const debtCoveredUsdc = liqEvent?.args.debtCoveredUsdc ?? 0n;
      const collateralSeized = liqEvent?.args.collateralSeized ?? 0n;
      const badDebtRecordedWad = badDebtLogs[0]?.args.badDebtWad ?? 0n;

      console.log(
        `[liquidator] Liquidated ${target.borrower} | paid: ${formatFixed(debtCoveredUsdc, USDC_DECIMALS, 6)} USDC | seized: ${formatFixed(collateralSeized, WETH_DECIMALS, 6)} WETH${badDebtRecordedWad > 0n ? ` | bad debt: ${formatFixed(badDebtRecordedWad, 18, 6)} USDC` : ""} | tx: ${receipt.transactionHash}`,
      );

      executions.push({
        borrower: target.borrower,
        txHash: receipt.transactionHash,
        debtCoveredUsdc,
        collateralSeized,
        badDebtRecordedWad,
      });
    } catch (err: unknown) {
      console.error(
        `[liquidator] Liquidation failed for ${target.borrower}: ${formatRevertError(err)}`,
      );
    }
  }

  return executions;
}

async function main(): Promise<void> {
  const config = loadConfig();
  const publicClient = createVaultPublicClient(config.rpcUrl);
  const walletClient = createVaultWalletClient(config.rpcUrl, config.liquidatorPrivateKey);
  await runLiquidator(publicClient, walletClient, config);
}

if (isDirectRun(import.meta.url)) {
  main().catch((err: unknown) => {
    console.error(`[liquidator] Error: ${formatRevertError(err)}`);
    process.exitCode = 1;
  });
}

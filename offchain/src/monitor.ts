import type { Address } from "viem";
import { lendingVaultAbi, mockV3AggregatorAbi } from "./abi.js";
import {
  USDC_DECIMALS,
  WAD,
  WETH_DECIMALS,
  createVaultPublicClient,
  formatFixed,
  formatHealthFactor,
  formatRevertError,
  isDirectRun,
  loadConfig,
  type OffchainConfig,
  type VaultPublicClient,
} from "./client.js";

export type PositionStatus = "HEALTHY" | "LIQUIDATABLE";

export interface BorrowerPosition {
  borrower: Address;
  collateralWeth: bigint;
  principalWad: bigint;
  accruedInterestWad: bigint;
  badDebtWad: bigint;
  totalDebtWad: bigint;
  totalOwedUsdc: bigint;
  collateralValueUsdWad: bigint;
  healthFactor: bigint;
  status: PositionStatus;
}

export interface ProtocolSnapshot {
  blockNumber: bigint;
  blockTimestamp: bigint;
  ethPrice: bigint;
  priceDecimals: number;
  priceUpdatedAt: bigint;
  availableLiquidity: bigint;
  totalCollateral: bigint;
  totalPrincipal: bigint;
  totalBadDebt: bigint;
  positions: BorrowerPosition[];
}

export async function discoverBorrowers(
  publicClient: VaultPublicClient,
  vaultAddress: Address,
): Promise<Address[]> {
  if (process.env.BORROWERS) {
    return process.env.BORROWERS.split(",")
      .map((a) => a.trim() as Address)
      .filter(Boolean);
  }

  const fromBlock = process.env.FROM_BLOCK ? BigInt(process.env.FROM_BLOCK) : 0n;
  const logs = await publicClient.getContractEvents({
    address: vaultAddress,
    abi: lendingVaultAbi,
    eventName: "Borrowed",
    fromBlock,
    toBlock: "latest",
  });

  const unique = new Map<string, Address>();
  for (const log of logs) {
    const user = log.args.user;
    if (user) unique.set(user.toLowerCase(), user);
  }
  return Array.from(unique.values());
}

export async function fetchProtocolSnapshot(
  publicClient: VaultPublicClient,
  config: OffchainConfig,
): Promise<ProtocolSnapshot> {
  const [
    block,
    availableLiquidity,
    totalCollateral,
    totalPrincipal,
    totalBadDebt,
    latestRound,
    priceDecimals,
    borrowers,
  ] = await Promise.all([
    publicClient.getBlock({ blockTag: "latest" }),
    publicClient.readContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "s_availableLiquidity",
    }),
    publicClient.readContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "s_totalCollateral",
    }),
    publicClient.readContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "s_totalPrincipal",
    }),
    publicClient.readContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "s_totalBadDebt",
    }),
    publicClient.readContract({
      address: config.priceFeedAddress,
      abi: mockV3AggregatorAbi,
      functionName: "latestRoundData",
    }),
    publicClient.readContract({
      address: config.priceFeedAddress,
      abi: mockV3AggregatorAbi,
      functionName: "decimals",
    }),
    discoverBorrowers(publicClient, config.vaultAddress),
  ]);

  const [, ethPrice, , priceUpdatedAt] = latestRound;

  const accountInfos = await Promise.all(
    borrowers.map((borrower) =>
      publicClient.readContract({
        address: config.vaultAddress,
        abi: lendingVaultAbi,
        functionName: "getAccountInfo",
        args: [borrower],
      }),
    ),
  );

  const positions: BorrowerPosition[] = borrowers.map((borrower, index) => {
    const info = accountInfos[index];
    if (!info) {
      throw new Error(`Missing account info for borrower ${borrower}`);
    }
    const status: PositionStatus = info.healthFactor < WAD ? "LIQUIDATABLE" : "HEALTHY";
    return {
      borrower,
      collateralWeth: info.collateralWeth,
      principalWad: info.principalWad,
      accruedInterestWad: info.accruedInterestWad,
      badDebtWad: info.badDebtWad,
      totalDebtWad: info.totalDebtWad,
      totalOwedUsdc: info.totalOwedUsdc,
      collateralValueUsdWad: info.collateralValueUsdWad,
      healthFactor: info.healthFactor,
      status,
    };
  });

  return {
    blockNumber: block.number,
    blockTimestamp: block.timestamp,
    ethPrice,
    priceDecimals,
    priceUpdatedAt,
    availableLiquidity,
    totalCollateral,
    totalPrincipal,
    totalBadDebt,
    positions,
  };
}

function renderTable(headers: readonly string[], rows: readonly (readonly string[])[]): string {
  const widths = headers.map((header, col) =>
    rows.reduce((max, row) => Math.max(max, (row[col] ?? "").length), header.length),
  );

  const formatRow = (cols: readonly string[]) =>
    cols
      .map((cell, i) => {
        const w = widths[i] ?? cell.length;
        return i === 0 || i === cols.length - 1 ? cell.padEnd(w) : cell.padStart(w);
      })
      .join(" | ");

  const divider = widths.map((w) => "-".repeat(w)).join("-+-");
  return [formatRow(headers), divider, ...rows.map(formatRow)].join("\n");
}

export function printMonitorReport(snapshot: ProtocolSnapshot, heading?: string): void {
  const title = heading ? `=== ${heading} ===` : "=== LendingVault Monitor ===";
  const priceAge = snapshot.blockTimestamp >= snapshot.priceUpdatedAt
    ? `${(snapshot.blockTimestamp - snapshot.priceUpdatedAt).toString()}s`
    : "future";

  console.log(`\n${title}`);
  console.log(
    `Block #${snapshot.blockNumber.toString()} | ETH/USD: $${formatFixed(snapshot.ethPrice, snapshot.priceDecimals, 2)} (age: ${priceAge})`,
  );
  // Vault stores liquidity in 6-decimal USDC, collateral in 18-decimal WETH, and principal/debt/bad debt in 18-decimal WAD.
  console.log(
    [
      `Available Liquidity: ${formatFixed(snapshot.availableLiquidity, USDC_DECIMALS, 2)} USDC`,
      `Total Collateral: ${formatFixed(snapshot.totalCollateral, WETH_DECIMALS, 4)} WETH`,
      `Total Principal: ${formatFixed(snapshot.totalPrincipal, 18, 2)} USDC`,
      `Total Bad Debt: ${formatFixed(snapshot.totalBadDebt, 18, 2)} USDC`,
    ].join(" | "),
  );

  if (snapshot.positions.length === 0) {
    console.log("No borrowers discovered via Borrowed events.");
    return;
  }

  const headers = [
    "Borrower",
    "Collateral (WETH)",
    "Debt (USDC)",
    "Bad Debt",
    "Health Factor",
    "Status",
  ] as const;

  const rows = snapshot.positions.map((pos) => [
    pos.borrower,
    formatFixed(pos.collateralWeth, WETH_DECIMALS, 4),
    formatFixed(pos.totalDebtWad, 18, 6),
    formatFixed(pos.badDebtWad, 18, 6),
    formatHealthFactor(pos.healthFactor),
    pos.status,
  ]);

  console.log(`\n${renderTable(headers, rows)}`);
}

export async function runMonitor(
  publicClient: VaultPublicClient,
  config: OffchainConfig,
  heading?: string,
): Promise<ProtocolSnapshot> {
  const snapshot = await fetchProtocolSnapshot(publicClient, config);
  printMonitorReport(snapshot, heading);
  return snapshot;
}

async function main(): Promise<void> {
  const config = loadConfig();
  const publicClient = createVaultPublicClient(config.rpcUrl);
  await runMonitor(publicClient, config);
}

if (isDirectRun(import.meta.url)) {
  main().catch((err: unknown) => {
    console.error(`[monitor] Error: ${formatRevertError(err)}`);
    process.exitCode = 1;
  });
}

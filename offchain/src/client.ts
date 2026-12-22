import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  BaseError,
  ContractFunctionRevertedError,
  createPublicClient,
  createWalletClient,
  decodeErrorResult,
  formatUnits,
  http,
  isAddress,
  isHex,
  maxUint256,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import { allErrorsAbi } from "./abi.js";

export const ANVIL_CHAIN_ID = 31337;
export const DEFAULT_RPC_URL = "http://127.0.0.1:8545";

export const WAD = 10n ** 18n;
export const WETH_DECIMALS = 18;
export const USDC_DECIMALS = 6;
export const PRICE_DECIMALS = 8;
export const USDC_TO_WAD = 10n ** 12n; // 6-decimal USDC <-> 18-decimal WAD scaling factor

// Standard Foundry Anvil deterministic accounts (#0, #1, #2). Local development only.
export const ANVIL_DEFAULT_KEYS = {
  owner: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  borrower: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  liquidator: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
} as const satisfies Record<"owner" | "borrower" | "liquidator", Hex>;

export interface OffchainConfig {
  rpcUrl: string;
  vaultAddress: Address;
  wethAddress: Address;
  usdcAddress: Address;
  priceFeedAddress: Address;
  ownerPrivateKey: Hex;
  borrowerPrivateKey: Hex;
  liquidatorPrivateKey: Hex;
}

let envLoaded = false;

export function loadEnvFile(): void {
  if (envLoaded) return;
  envLoaded = true;

  const envPath = fileURLToPath(new URL("../.env", import.meta.url));
  if (!existsSync(envPath)) return;

  const content = readFileSync(envPath, "utf8");
  for (const rawLine of content.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;

    const normalized = line.startsWith("export ") ? line.slice(7).trim() : line;
    const eqIndex = normalized.indexOf("=");
    if (eqIndex <= 0) continue;

    const key = normalized.slice(0, eqIndex).trim();
    if (!key || process.env[key] !== undefined) continue;

    let value = normalized.slice(eqIndex + 1).trim();
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }
    process.env[key] = value;
  }
}

function requireAddress(name: string): Address {
  const value = process.env[name]?.trim();
  if (!value || !isAddress(value)) {
    throw new Error(`Missing or invalid ${name} in environment (set it in offchain/.env).`);
  }
  return value;
}

function optionalPrivateKey(name: string, fallback: Hex): Hex {
  const value = process.env[name]?.trim();
  if (!value) return fallback;
  if (!isHex(value) || value.length !== 66) {
    throw new Error(`Invalid ${name}: expected 32-byte 0x-prefixed hex private key.`);
  }
  return value;
}

export function loadConfig(): OffchainConfig {
  loadEnvFile();
  return {
    rpcUrl: process.env.RPC_URL?.trim() || DEFAULT_RPC_URL,
    vaultAddress: requireAddress("VAULT_ADDRESS"),
    wethAddress: requireAddress("WETH_ADDRESS"),
    usdcAddress: requireAddress("USDC_ADDRESS"),
    priceFeedAddress: requireAddress("PRICE_FEED_ADDRESS"),
    ownerPrivateKey: optionalPrivateKey("OWNER_PRIVATE_KEY", ANVIL_DEFAULT_KEYS.owner),
    borrowerPrivateKey: optionalPrivateKey("BORROWER_PRIVATE_KEY", ANVIL_DEFAULT_KEYS.borrower),
    liquidatorPrivateKey: optionalPrivateKey("LIQUIDATOR_PRIVATE_KEY", ANVIL_DEFAULT_KEYS.liquidator),
  };
}

export function createVaultPublicClient(rpcUrl: string) {
  return createPublicClient({
    chain: foundry,
    transport: http(rpcUrl),
  });
}

export type VaultPublicClient = ReturnType<typeof createVaultPublicClient>;

export function createVaultWalletClient(rpcUrl: string, privateKey: Hex) {
  const account = privateKeyToAccount(privateKey);
  return createWalletClient({
    account,
    chain: foundry,
    transport: http(rpcUrl),
  });
}

export type VaultWalletClient = ReturnType<typeof createVaultWalletClient>;

export function formatFixed(value: bigint, decimals: number, fractionDigits: number): string {
  const raw = formatUnits(value, decimals);
  const [intPart = "0", fracPart = ""] = raw.split(".");
  if (fractionDigits === 0) return intPart;
  return `${intPart}.${fracPart.padEnd(fractionDigits, "0").slice(0, fractionDigits)}`;
}

export function formatHealthFactor(hf: bigint): string {
  return hf === maxUint256 ? "∞" : formatFixed(hf, 18, 4);
}

export function isDirectRun(metaUrl: string): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  return path.resolve(entry) === path.resolve(fileURLToPath(metaUrl));
}

function extractRawRevertData(err: unknown): Hex | undefined {
  if (!(err instanceof BaseError)) return undefined;

  const reverted = err.walk((e) => e instanceof ContractFunctionRevertedError);
  if (reverted instanceof ContractFunctionRevertedError && reverted.raw && isHex(reverted.raw)) {
    return reverted.raw;
  }

  const withData = err.walk((e) => {
    if (typeof e !== "object" || e === null || !("data" in e)) return false;
    return typeof e.data === "string" && isHex(e.data) && e.data.length >= 10;
  });

  if (withData && typeof withData === "object" && "data" in withData) {
    if (typeof withData.data === "string" && isHex(withData.data)) return withData.data;
  }

  return undefined;
}

function formatDecodedCustomError(errorName: string, args: readonly unknown[] | undefined): string {
  const a0 = args?.[0];
  const a1 = args?.[1];
  const a2 = args?.[2];

  switch (errorName) {
    case "LendingVault__ZeroAmount":
      return "LendingVault__ZeroAmount: amount must be greater than zero";
    case "LendingVault__ZeroAddress":
      return "LendingVault__ZeroAddress: address argument cannot be zero";
    case "LendingVault__InvalidTokenDecimals":
      return `LendingVault__InvalidTokenDecimals: token ${String(a0)} has ${String(a2)} decimals (expected ${String(a1)})`;
    case "LendingVault__InsufficientCollateral":
      return `LendingVault__InsufficientCollateral: requested ${typeof a0 === "bigint" ? formatFixed(a0, WETH_DECIMALS, 6) : String(a0)} WETH, available ${typeof a1 === "bigint" ? formatFixed(a1, WETH_DECIMALS, 6) : String(a1)} WETH`;
    case "LendingVault__InsufficientLiquidity":
      return `LendingVault__InsufficientLiquidity: requested ${typeof a0 === "bigint" ? formatFixed(a0, USDC_DECIMALS, 2) : String(a0)} USDC, available ${typeof a1 === "bigint" ? formatFixed(a1, USDC_DECIMALS, 2) : String(a1)} USDC`;
    case "LendingVault__HealthFactorTooLow":
      return `LendingVault__HealthFactorTooLow: resulting health factor ${typeof a0 === "bigint" ? formatHealthFactor(a0) : String(a0)} < 1.0000`;
    case "LendingVault__PositionHealthy":
      return `LendingVault__PositionHealthy: position is healthy (HF = ${typeof a0 === "bigint" ? formatHealthFactor(a0) : String(a0)} >= 1.0000)`;
    case "LendingVault__NoDebt":
      return "LendingVault__NoDebt: caller has no outstanding debt";
    case "LendingVault__OutstandingBadDebt":
      return `LendingVault__OutstandingBadDebt: account holds ${typeof a0 === "bigint" ? formatFixed(a0, 18, 6) : String(a0)} USD bad debt`;
    case "LendingVault__LiquidationAmountTooSmall":
      return "LendingVault__LiquidationAmountTooSmall: collateral seized would floor to 0 wei";
    case "OracleLib__InvalidPrice":
      return `OracleLib__InvalidPrice: oracle returned non-positive answer (${String(a0)})`;
    case "OracleLib__IncompleteRound":
      return `OracleLib__IncompleteRound: answeredInRound (${String(a1)}) < roundId (${String(a0)})`;
    case "OracleLib__InvalidTimestamp":
      return "OracleLib__InvalidTimestamp: oracle updatedAt is 0";
    case "OracleLib__FutureTimestamp":
      return `OracleLib__FutureTimestamp: updatedAt (${String(a0)}) > block.timestamp (${String(a1)})`;
    case "OracleLib__StalePrice": {
      const age = typeof a0 === "bigint" && typeof a1 === "bigint" ? `${(a1 - a0).toString()}s` : "unknown";
      return `OracleLib__StalePrice: oracle price is stale (age ${age} > 10800s)`;
    }
    case "OracleLib__InvalidDecimals":
      return `OracleLib__InvalidDecimals: price feed has ${String(a1)} decimals (expected ${String(a0)})`;
    case "OwnableUnauthorizedAccount":
      return `OwnableUnauthorizedAccount: caller ${String(a0)} is not vault owner`;
    case "OwnableInvalidOwner":
      return `OwnableInvalidOwner: invalid owner address ${String(a0)}`;
    case "ReentrancyGuardReentrantCall":
      return "ReentrancyGuardReentrantCall: reentrant call rejected";
    case "SafeERC20FailedOperation":
      return `SafeERC20FailedOperation: ERC20 call failed on token ${String(a0)}`;
    case "ERC20InsufficientBalance":
      return `ERC20InsufficientBalance: sender ${String(a0)} balance ${String(a1)} < needed ${String(a2)}`;
    case "ERC20InsufficientAllowance":
      return `ERC20InsufficientAllowance: spender ${String(a0)} allowance ${String(a1)} < needed ${String(a2)}`;
    default:
      return args && args.length > 0
        ? `${errorName}(${args.map((v) => String(v)).join(", ")})`
        : errorName;
  }
}

export function formatRevertError(err: unknown): string {
  const raw = extractRawRevertData(err);
  if (raw) {
    try {
      const decoded = decodeErrorResult({ abi: allErrorsAbi, data: raw });
      return formatDecodedCustomError(decoded.errorName, decoded.args);
    } catch {
      // Fall through to viem's pre-decoded error data or shortMessage.
    }
  }

  if (err instanceof BaseError) {
    const reverted = err.walk((e) => e instanceof ContractFunctionRevertedError);
    if (reverted instanceof ContractFunctionRevertedError) {
      if (reverted.data?.errorName) {
        return formatDecodedCustomError(reverted.data.errorName, reverted.data.args);
      }
      if (reverted.reason) return reverted.reason;
    }
    return err.shortMessage;
  }

  return err instanceof Error ? err.message : String(err);
}

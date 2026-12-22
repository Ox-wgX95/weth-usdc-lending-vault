import { maxUint256, parseUnits, type Address } from "viem";
import { lendingVaultAbi, mockErc20Abi, mockV3AggregatorAbi } from "./abi.js";
import {
  ANVIL_CHAIN_ID,
  PRICE_DECIMALS,
  USDC_DECIMALS,
  WETH_DECIMALS,
  createVaultPublicClient,
  createVaultWalletClient,
  formatRevertError,
  isDirectRun,
  loadConfig,
  type VaultPublicClient,
  type VaultWalletClient,
} from "./client.js";
import { runLiquidator } from "./liquidator.js";
import { runMonitor } from "./monitor.js";

const INITIAL_ETH_PRICE = parseUnits("2000", PRICE_DECIMALS);
const CRASH_ETH_PRICE = parseUnits("1500", PRICE_DECIMALS);
const OWNER_SUPPLY_USDC = parseUnits("100000", USDC_DECIMALS);
const BORROWER_DEPOSIT_WETH = parseUnits("2", WETH_DECIMALS);
const BORROWER_BORROW_USDC = parseUnits("2800", USDC_DECIMALS);

async function ensureBalanceAndApproval(
  publicClient: VaultPublicClient,
  walletClient: VaultWalletClient,
  tokenAddress: Address,
  spender: Address,
  requiredAmount: bigint,
): Promise<void> {
  const holder = walletClient.account.address;

  const balance = await publicClient.readContract({
    address: tokenAddress,
    abi: mockErc20Abi,
    functionName: "balanceOf",
    args: [holder],
  });

  if (balance < requiredAmount) {
    const { request: mintReq } = await publicClient.simulateContract({
      address: tokenAddress,
      abi: mockErc20Abi,
      functionName: "mint",
      args: [holder, requiredAmount - balance],
      account: walletClient.account,
    });
    const mintHash = await walletClient.writeContract(mintReq);
    await publicClient.waitForTransactionReceipt({ hash: mintHash });
  }

  const allowance = await publicClient.readContract({
    address: tokenAddress,
    abi: mockErc20Abi,
    functionName: "allowance",
    args: [holder, spender],
  });

  if (allowance < requiredAmount) {
    const { request: approveReq } = await publicClient.simulateContract({
      address: tokenAddress,
      abi: mockErc20Abi,
      functionName: "approve",
      args: [spender, maxUint256],
      account: walletClient.account,
    });
    const approveHash = await walletClient.writeContract(approveReq);
    await publicClient.waitForTransactionReceipt({ hash: approveHash });
  }
}

async function runDemo(): Promise<void> {
  const config = loadConfig();
  const publicClient = createVaultPublicClient(config.rpcUrl);

  const chainId = await publicClient.getChainId();
  if (chainId !== ANVIL_CHAIN_ID) {
    throw new Error(`demo.ts must only run on local Anvil (chainId ${ANVIL_CHAIN_ID}), got ${chainId}.`);
  }

  const ownerClient = createVaultWalletClient(config.rpcUrl, config.ownerPrivateKey);
  const borrowerClient = createVaultWalletClient(config.rpcUrl, config.borrowerPrivateKey);
  const liquidatorClient = createVaultWalletClient(config.rpcUrl, config.liquidatorPrivateKey);

  const vaultOwner = await publicClient.readContract({
    address: config.vaultAddress,
    abi: lendingVaultAbi,
    functionName: "owner",
  });
  if (vaultOwner.toLowerCase() !== ownerClient.account.address.toLowerCase()) {
    throw new Error(
      `OWNER_PRIVATE_KEY resolves to ${ownerClient.account.address}, but vault.owner() is ${vaultOwner}.`,
    );
  }

  console.log("[demo] Accounts:");
  console.log(`  owner:      ${ownerClient.account.address}`);
  console.log(`  borrower:   ${borrowerClient.account.address}`);
  console.log(`  liquidator: ${liquidatorClient.account.address}`);

  // Reset feed to a fresh $2,000 so repeated runs on the same Anvil node stay deterministic.
  console.log("\n[demo] 1. Setting mock ETH/USD feed to $2,000...");
  {
    const { request } = await publicClient.simulateContract({
      address: config.priceFeedAddress,
      abi: mockV3AggregatorAbi,
      functionName: "updateAnswer",
      args: [INITIAL_ETH_PRICE],
      account: ownerClient.account,
    });
    const hash = await ownerClient.writeContract(request);
    await publicClient.waitForTransactionReceipt({ hash });
  }

  console.log("[demo] 2. Supplying 100,000 USDC liquidity as owner...");
  await ensureBalanceAndApproval(
    publicClient,
    ownerClient,
    config.usdcAddress,
    config.vaultAddress,
    OWNER_SUPPLY_USDC,
  );
  {
    const { request } = await publicClient.simulateContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "supplyLiquidity",
      args: [OWNER_SUPPLY_USDC],
      account: ownerClient.account,
    });
    const hash = await ownerClient.writeContract(request);
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`  tx: ${hash}`);
  }

  console.log("[demo] 3. Depositing 2 WETH and borrowing 2,800 USDC as borrower...");
  await ensureBalanceAndApproval(
    publicClient,
    borrowerClient,
    config.wethAddress,
    config.vaultAddress,
    BORROWER_DEPOSIT_WETH,
  );
  {
    const { request: depReq } = await publicClient.simulateContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "depositCollateral",
      args: [BORROWER_DEPOSIT_WETH],
      account: borrowerClient.account,
    });
    const depHash = await borrowerClient.writeContract(depReq);
    await publicClient.waitForTransactionReceipt({ hash: depHash });
    console.log(`  deposit tx: ${depHash}`);

    const { request: borrowReq } = await publicClient.simulateContract({
      address: config.vaultAddress,
      abi: lendingVaultAbi,
      functionName: "borrow",
      args: [BORROWER_BORROW_USDC],
      account: borrowerClient.account,
    });
    const borrowHash = await borrowerClient.writeContract(borrowReq);
    await publicClient.waitForTransactionReceipt({ hash: borrowHash });
    console.log(`  borrow tx:  ${borrowHash}`);
  }

  await runMonitor(publicClient, config, "Initial State (ETH = $2,000)");

  console.log("\n[demo] 4. Crashing ETH/USD oracle price: $2,000 -> $1,500...");
  {
    const { request } = await publicClient.simulateContract({
      address: config.priceFeedAddress,
      abi: mockV3AggregatorAbi,
      functionName: "updateAnswer",
      args: [CRASH_ETH_PRICE],
      account: ownerClient.account,
    });
    const hash = await ownerClient.writeContract(request);
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`  price update tx: ${hash}`);
  }

  await runMonitor(publicClient, config, "After Price Crash (ETH = $1,500)");

  console.log("\n[demo] 5. Running liquidation keeper as liquidator...");
  await runLiquidator(publicClient, liquidatorClient, config);

  await runMonitor(publicClient, config, "Final State (Post-Liquidation)");
}

if (isDirectRun(import.meta.url)) {
  runDemo().catch((err: unknown) => {
    console.error(`[demo] Error: ${formatRevertError(err)}`);
    process.exitCode = 1;
  });
}

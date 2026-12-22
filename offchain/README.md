# lending-vault off-chain toolkit

TypeScript / `viem` v2 CLI scripts for monitoring `LendingVault` positions, running automated liquidations, and executing a full local Anvil lifecycle demo.

## Prerequisites

- Node.js `>= 20`
- Foundry (`anvil`, `forge`)

## Structure

- `src/abi.ts` — `as const` ABIs for `LendingVault` (including `OracleLib` and OZ errors), `MockERC20`, and `MockV3Aggregator`
- `src/client.ts` — env loader, `viem` v2 public/wallet client factories, and `formatRevertError` custom-error decoder
- `src/monitor.ts` — discovers borrowers from `Borrowed` logs, reads protocol globals and `getAccountInfo`, prints a formatted table
- `src/liquidator.ts` — finds unhealthy positions (`HF < 1e18`), ensures USDC balance/allowance, simulates and executes `liquidate(borrower, maxUint256)`, parses `Liquidated` logs
- `src/demo.ts` — end-to-end Anvil demo: supply `100,000 USDC` -> deposit `2 WETH` & borrow `2,800 USDC` -> crash ETH `$2,000 -> $1,500` -> liquidate -> print final state

## Quickstart (Local Anvil)

### 1. Start Anvil

In terminal 1 (from repo root):

```bash
anvil
```

### 2. Deploy Contracts

In terminal 2 (from repo root), deploy `LendingVault` and local mocks using Anvil's default account `#0`:

```bash
forge script script/DeployLendingVault.s.sol \
  --rpc-url http://127.0.0.1:8545 \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
  --broadcast
```

Note the deployed contract addresses from the broadcast output (or `broadcast/DeployLendingVault.s.sol/31337/run-latest.json`): `LendingVault`, WETH `MockERC20`, USDC `MockERC20`, and `MockV3Aggregator`.

### 3. Install & Configure

```bash
cd offchain
npm install
cp .env.example .env
```

Set `VAULT_ADDRESS`, `WETH_ADDRESS`, `USDC_ADDRESS`, and `PRICE_FEED_ADDRESS` in `offchain/.env`. Private keys are optional on Anvil and default to Anvil accounts `#0` (owner), `#1` (borrower), and `#2` (liquidator).

### 4. Run Scripts

```bash
# Type-check with strict TypeScript
npm run typecheck

# Full E2E lifecycle demo (supply -> deposit/borrow -> price crash -> liquidate)
npm run demo

# Inspect current protocol globals and borrower positions
npm run monitor

# Run the liquidation keeper once against any liquidatable positions
npm run liquidator
```

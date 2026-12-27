ANVIL_RPC_URL ?= http://127.0.0.1:8545
ANVIL_PRIVATE_KEY ?= 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
BROADCAST_FILE ?= broadcast/DeployLendingVault.s.sol/31337/run-latest.json
OFFCHAIN_ENV ?= offchain/.env
OFFCHAIN_ENV_EXAMPLE ?= offchain/.env.example

define SYNC_ENV_PY
import json, os, re, sys

bc = os.environ["BROADCAST_FILE"]
env_file = os.environ["OFFCHAIN_ENV"]
example_file = os.environ["OFFCHAIN_ENV_EXAMPLE"]

if not os.path.exists(bc):
    sys.exit(f"Broadcast file not found: {bc} (run 'make deploy-local' first)")

txs = [
    t for t in json.load(open(bc)).get("transactions", [])
    if t.get("transactionType") == "CREATE"
]

weth = usdc = feed = vault = None
vault_args = None
for t in txs:
    name = t.get("contractName")
    addr = t.get("contractAddress")
    args = t.get("arguments") or []
    if name == "MockERC20" and len(args) >= 3:
        if args[1] == "WETH" and str(args[2]) == "18":
            weth = addr
        elif args[1] == "USDC" and str(args[2]) == "6":
            usdc = addr
    elif name == "MockV3Aggregator" and len(args) >= 1 and str(args[0]) == "8":
        feed = addr
    elif name == "LendingVault":
        vault = addr
        vault_args = args

missing = [k for k, v in [("VAULT", vault), ("WETH", weth), ("USDC", usdc), ("PRICE_FEED", feed)] if not v]
if missing:
    sys.exit(f"Missing CREATE deployments in {bc}: {missing}")
if not vault_args or len(vault_args) < 3:
    sys.exit(f"Missing LendingVault constructor arguments in {bc}")
if vault_args[0].lower() != weth.lower():
    sys.exit(f"WETH mismatch: vault arg {vault_args[0]} != WETH mock {weth}")
if vault_args[1].lower() != usdc.lower():
    sys.exit(f"USDC mismatch: vault arg {vault_args[1]} != USDC mock {usdc}")
if vault_args[2].lower() != feed.lower():
    sys.exit(f"Price feed mismatch: vault arg {vault_args[2]} != feed mock {feed}")

updates = {
    "VAULT_ADDRESS": vault,
    "WETH_ADDRESS": vault_args[0],
    "USDC_ADDRESS": vault_args[1],
    "PRICE_FEED_ADDRESS": vault_args[2],
}

src = env_file if os.path.exists(env_file) else example_file
lines = open(src).read().splitlines()
seen = set()
out = []
for line in lines:
    m = re.match(r"^([A-Z0-9_]+)=", line)
    if m and m.group(1) in updates:
        k = m.group(1)
        out.append(f"{k}={updates[k]}")
        seen.add(k)
    else:
        out.append(line)
for k, v in updates.items():
    if k not in seen:
        out.append(f"{k}={v}")

with open(env_file, "w") as f:
    f.write("\n".join(out) + "\n")

print(f"Synced {env_file} from {bc}:")
for k, v in updates.items():
    print(f"  {k}={v}")
endef
export SYNC_ENV_PY

.PHONY: anvil build test coverage snapshot snapshot-diff deploy-local sync-env \
	offchain-install offchain-typecheck offchain-demo offchain-monitor offchain-liquidate

anvil:
	anvil

build:
	forge build --sizes

test:
	forge test -vv

coverage:
	forge coverage

snapshot:
	forge snapshot

snapshot-diff:
	forge snapshot --diff

deploy-local:
	forge script script/DeployLendingVault.s.sol \
		--rpc-url $(ANVIL_RPC_URL) \
		--private-key $(ANVIL_PRIVATE_KEY) \
		--broadcast

sync-env:
	@BROADCAST_FILE="$(BROADCAST_FILE)" OFFCHAIN_ENV="$(OFFCHAIN_ENV)" OFFCHAIN_ENV_EXAMPLE="$(OFFCHAIN_ENV_EXAMPLE)" python3 -c "$$SYNC_ENV_PY"

offchain-install:
	cd offchain && npm install

offchain-typecheck:
	cd offchain && npm run typecheck

offchain-demo:
	cd offchain && npm run demo

offchain-monitor:
	cd offchain && npm run monitor

offchain-liquidate:
	cd offchain && npm run liquidator

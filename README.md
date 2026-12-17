# GoldTrader

Swaps USDT and Tether Gold (XAUt) on PancakeSwap for the CEO wallet.

- Funds stay in the CEO wallet. Every swap takes tokens from it and returns the result to it in one transaction.
- The contract never holds funds, cannot be upgraded and cannot send tokens to any other address.
- The CEO wallet, the tokens, the pool and the price feed are fixed at deployment.

## Roles

| Role | Can do |
|---|---|
| CEO wallet | Approve tokens, pause, unpause, change the operator, guardian, limits and price guard, recover stuck tokens |
| Operator (KMS key) | `buy` and `sell` within the limits |
| Guardian | `pause` only |

## Test (WSL)

```bash
forge test
BSC_RPC_URL=https://bsc-dataseed.bnbchain.org forge test --match-contract Fork -vv
```

The second command buys and sells on a local copy of the real pool. No real money moves.

## Deploy

1. Create the KMS key and read its address (see `../gold-signer/README.md`). That is `OPERATOR`.
2. Copy `.env.example` to `.env` and fill it in. Never put a private key in it.
3. Import a deployer wallet once: `cast wallet import gold-deployer --interactive`
4. Dry run, then deploy:

```bash
set -a; source .env; set +a
forge script script/DeployGoldTrader.s.sol --rpc-url bsc --account gold-deployer
forge script script/DeployGoldTrader.s.sol --rpc-url bsc --account gold-deployer --broadcast --verify
```

5. Check on BscScan that `ceoWallet`, `operator`, `guardian` and `limits` are correct **before** the CEO approves anything.

## CEO approvals

Sign `approve` once on each token from the CEO wallet, with the GoldTrader address as `spender`.

| Token | Contract |
|---|---|
| USDT | `0x55d398326f99059fF775485246999027B3197955` |
| XAUt | `0x21cAef8A43163Eea865baeE23b9C2E327696A3bf` |

Full permission is this amount:

```
115792089237316195423570985008687907853269984665640564039457584007913129639935
```

To stop GoldTrader completely, approve `0` on both tokens.

## Emergency

| Problem | Action |
|---|---|
| Something looks wrong | Guardian or CEO calls `pause` |
| Signing key may be stolen | `pause`, then CEO calls `setOperator` with a new key |
| Contract problem | CEO approves `0` on both tokens |

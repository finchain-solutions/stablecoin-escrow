# Stablecoin Escrow

[![tests](https://github.com/finchain-solutions/stablecoin-escrow/actions/workflows/tests.yml/badge.svg)](https://github.com/finchain-solutions/stablecoin-escrow/actions/workflows/tests.yml)
![solidity](https://img.shields.io/badge/solidity-0.8.39-blue)
![license](https://img.shields.io/badge/license-MIT-green)

**Escrow for USDC/USDT payments on EVM chains**, with delivery and review deadlines, arbitration, platform fees and
gasless signatures. Tested with fuzzing and invariants, with a written [security review](audit/SECURITY-REVIEW.md).

> Not independently audited. Do not use with real funds before an external audit.

## Lifecycle

```
                 markDelivered              release (payer) / claim (anyone, after review window)
  create ──► Funded ──────────► Delivered ─────────────────────────────────────► Closed
               │ │                  │                                              ▲
               │ │ dispute (payee)  │ dispute (payer or payee)                     │
               │ └──────────────────┴──► Disputed ── resolve (arbiter, any split) ─┤
               │                                  └─ expireDispute (30 days) ──────┤
               └── reclaim (payer, delivery deadline missed) / refund (payee) ─────┘
```

Every path ends with the money credited to the payee, the payer or both. Recipients then `withdraw`.

## What makes it safe to build on

- **The owner cannot touch escrowed money.** It can list tokens, set the fee for *new* deals (capped at 5%) and
  pause *creation*. Exits and withdrawals cannot be paused.
- **The payer sets a fee ceiling** (`maxFeeBps`), so a fee change cannot be slipped in front of a deal.
- **Pull payments:** a blocked recipient never stops the other party.
- **Reentrancy guard**, checks-effects-interactions, `SafeERC20`, exact-amount check against fee-on-transfer tokens.
- **No deal can be locked forever**, even if the arbiter disappears.
- **No proxy, no upgrades:** what is audited is what runs.

## Gasless for your users

| Function | Who signs | Who pays gas |
|---|---|---|
| `createBySig` + EIP-2612 permit | payer (two signatures) | your relayer |
| `releaseBySig` | payer | your relayer |
| `withdraw(token, account)` | nobody: funds only go to `account` | anyone |

Smart wallets (multisig, ERC-4337 accounts) work as payers through ERC-1271.

```
EIP712Domain: name "FinChain StablecoinEscrow", version "1"
Create(address payer,address payee,address arbiter,address token,uint96 amount,uint16 maxFeeBps,
       uint32 deliveryWindow,uint32 reviewWindow,bytes32 ref,uint256 nonce,uint256 deadline)
Release(uint256 id,uint256 nonce,uint256 deadline)
```

## Build and test

Requires [Foundry](https://getfoundry.sh) and Node (for OpenZeppelin).

```bash
npm ci
git clone --depth 1 --branch v1.9.7 https://github.com/foundry-rs/forge-std lib/forge-std
forge test
forge coverage --ir-minimum
slither . --fail-medium
```

31 tests: every state transition, access control, hostile tokens (reentrant, fee-on-transfer, blocklist), permit
front-running, EIP-712 and ERC-1271 signatures, a fuzzed split, and two solvency invariants over random action
sequences.

## Deploy

```bash
export OWNER=0xYourMultisig FEE_RECIPIENT=0xTreasury FEE_BPS=100 TOKEN=0xUSDCOnThisChain
forge script script/Deploy.s.sol --rpc-url $RPC_URL --account deployer --broadcast
```

The new owner must then call `acceptOwnership()`. Check the token address against the issuer's documentation.
The contract targets EVM `cancun` (it uses transient storage): confirm your chain supports it.

## Related

[payout-ledger](https://github.com/finchain-solutions/payout-ledger) (off-chain ledger and payouts) ·
[stablecoin-payment-gateway](https://github.com/finchain-solutions/stablecoin-payment-gateway)

## Built by FinChain Solutions

Smart contract development and security review: [finchain-solutions.com](https://finchain-solutions.com)

MIT licensed.

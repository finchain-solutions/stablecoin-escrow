# Security review: StablecoinEscrow

> **This is an internal review by the authors, not an independent audit.** Do not put real funds into this
> contract before an independent audit of the exact code and deployment you intend to use.

| | |
|---|---|
| Scope | `src/StablecoinEscrow.sol` (OpenZeppelin 5.6.1 is assumed correct) |
| Compiler | solc 0.8.39, `via_ir`, optimizer 10 000 runs, EVM `cancun` |
| Methods | manual review, unit and regression tests, fuzzing, stateful invariants, Slither 0.11.6 |
| Date | December 2026 |

## Summary

| ID | Severity | Title | Status |
|----|----------|-------|--------|
| H-01 | High | Payer could block delivery with an early dispute and get a full refund | Fixed |
| M-01 | Medium | An unresponsive arbiter lets a dishonest party recover part of the money | Accepted, by design |
| M-02 | Medium | A payer who does not watch the chain loses the right to object | Accepted, by design |
| L-01 | Low | Issuer controls of the token can freeze funds | Accepted, external |
| L-02 | Low | `resolve` and `expireDispute` race after the arbitration deadline | Accepted |
| I-01 | Info | `transferFrom` with a `from` other than the caller | Intended |
| I-02 | Info | Create and release signatures share one nonce | Intended |
| I-03 | Info | Rounding favours the payer on splits and the payee on fees | Accepted |
| I-04 | Info | Owner can redirect future fee credits and renounce ownership | Accepted |

## H-01: early dispute blocked delivery (fixed)

**Before the fix** either party could call `dispute` while the deal was `Funded`. A payer could watch for the
payee's `markDelivered` and front-run it with `dispute`. `markDelivered` then reverted, the deal had
`delivered == false`, and if the arbiter did not act within 30 days `expireDispute` refunded the payer in full,
although the work had been done.

**Fix:** before delivery only the payee can open a dispute. After delivery both can. A payer whose payee never
delivers uses `reclaim` after the deadline.

**Regression test:** `test_regression_payerCannotDisputeBeforeDelivery`.

## M-01: unresponsive arbiter

So that money cannot be locked forever, an unresolved dispute expires after 30 days: 50/50 if delivery was
marked, a full refund if not. Consequently a payer who disputes good work still gets half if the arbiter is
absent, and a payee who marks empty delivery still gets half if the arbiter is absent.
**Recommendation:** use an arbiter with a service commitment, monitor `Disputed` events, and alert well before
the arbitration deadline.

## M-02: the review window requires attention

If the payer neither releases nor disputes within the review window, anyone can `claim` for the payee, including
after a false `markDelivered`. **Recommendation:** the application must notify the payer on `Delivered`, and set
`reviewWindow` to match how fast real users react (at least 1 day is enforced).

## L-01: token issuer risk

USDC, USDT and similar tokens can pause transfers or block addresses, including the escrow contract, and some are
upgradeable. A blocked recipient cannot withdraw; others are unaffected thanks to pull payments. A blocked
contract would freeze everyone. A token that starts charging transfer fees after listing would leave the contract
short; delist it for new deals.

## L-02: late resolution

The arbiter may still `resolve` after the arbitration deadline, until somebody calls `expireDispute`. Whichever
transaction lands first wins. Integrators should treat the deadline as the arbiter's last moment.

## Informational

- **I-01** (`arbitrary-send-erc20` in Slither): in `createBySig` the payer is not the caller. Funds move only after
  an EIP-712 signature over every deal term, with a nonce and deadline, is verified (ERC-1271 for contracts).
  The warning is suppressed on that line.
- **I-02:** using a release signature invalidates a pending create signature from the same payer, and vice versa.
- **I-03:** all divisions round down; `toPayee + toPayer + fee` always equals the deal amount (fuzzed).
- **I-04:** `feeRecipient` applies when a deal settles; the fee *rate* is fixed when the deal is created. The owner
  never controls principal.

## Verification

| Check | Result |
|---|---|
| Unit and regression tests | 29 passed, one of them fuzzed with 1 000 runs |
| Invariants: contract balance equals open deals plus unwithdrawn credits; conservation | 256 runs × depth 100 each, no violations |
| Coverage of the contract | 98% lines, 99% statements, 100% branches, 100% functions |
| Slither, after triage | 0 results. `timestamp` and `reentrancy-benign` excluded (deadlines are hours or longer; guarded functions) |

**Limit of the static analysis:** Slither 0.11.6 could not build its intermediate representation for three
inherited OpenZeppelin `EIP712` functions, so those were not analysed by it.

Not done: formal verification, testnet or mainnet fork tests against real USDC/USDT, economic modelling.

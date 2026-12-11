# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## One vault, two implementations

The HuffSwap vault (Uniswap V2 pools inside one singleton contract, with ERC-6909 internal balances, called directly: there is no router) exists twice:

- **Reference**: `src/vault/HuffSwapVault.sol` (pools, liquidity, swaps) and `src/vault/VaultLedger.sol` (ledger, `deposit`, `withdraw`, the lock). It is the spec.
- **Port**: `src/Vault.huff` (selector dispatcher) and `src/vault/huff/` (the function bodies, written in [BALLS](https://github.com/eugenioclrc/balls) and compiled to Huff). Experimental.

Seen from outside, the port must be the reference: same ABI, return data, events (topics and data) and revert data, with the same check failing first when several would fail. Change behaviour in the reference first, then port it. One deviation is accepted: the port's `pools(id)`, `oracles(id)` and `totalSupply(id)` read raw slots, so they are exact only for ids that come from `poolId(a, b)`.

The equivalence is tested, not proven: the halmos harness has not been run on the current bytecode. Neither implementation is audited. Word every claim to match.

`README.md` is the source for the vault's behaviour (functions, events, token support, reentrancy rules, how each `UniswapV2Router02` function maps to the vault) and for how each gas figure is measured.

## Commands

Pinned tools: forge 1.10.1, `hnc` (Huff Neo) 1.7.1, BALLS 0.0.5, solc 0.8.25 (by pragma), EVM `cancun`. CI runs `forge build --sizes` and `forge test -vvv`. There is no lint or format step, and the tree is not `forge fmt` clean: format only the lines you change, since a repo-wide `forge fmt` rewrites files you did not touch.

```bash
forge build
forge test                                   # needs hnc on PATH: the tests compile src/Vault.huff through ffi (test/Deploy.sol)
forge test --mc '^SwapTest$'                 # one contract; --mc is a regex, so anchor it: SwapTest alone also
                                             # matches SwapTestHuff and HuffVaultSwapTest
forge test --mc '^SwapTest$' --mt '<regex>'  # one test
forge test --mp test/vault/Swap.t.sol        # one file
forge test --mt test_gasEveryFunction -vv    # gas of every function, both implementations
forge test --mt "test_gasComparison|test_gasMixedSwaps|test_gasExactOut" -vv   # gas against Uniswap V2 core and Router02

./build.sh                                   # regenerate the .huff files from the .balls sources (needs BALLS 0.0.5)
FORCE=1 ./build.sh                           # the same, ignoring .build-cache/
test/halmos/equiv/gen-bytecode.sh            # re-pin the initcode the halmos harness checks
```

Profiles (`foundry.toml`): `ir` is the via-IR build, used to measure gas: it skips `test/halmos/**`, and `--mp 'test/vault/{Vault.gas,HuffSwap}.t.sol'` keeps its compile to the gas tests; `deep` is the long fuzz campaign (400,000 calls per invariant contract); `ci` equals the default.

## Generated files

Edit the source and regenerate; a hand edit to a generated file is overwritten by the next `./build.sh`.

| Generated | From | By |
|---|---|---|
| `src/vault/huff/{Slots,Ledger,Liquidity,Swap,SwapOut,Views}.huff`, `src/libraries/{SafeMath,SafeERC20}.huff` | the `.balls` file beside each | `./build.sh` |
| `src/vault/huff/main.huff` | `template.huff` followed by the six vault parts | `./build.sh` |
| `test/halmos/equiv/VaultBytecode.sol` | `hnc -e cancun -b src/Vault.huff` | `gen-bytecode.sh` |

Hand-written Huff: `src/Vault.huff`, `src/vault/huff/template.huff`, `src/libraries/Errors.huff`, `src/libraries/ReentrancyGuard.huff`.

## Changing the port

Read the header of `src/vault/huff/template.huff` first. It holds the map of the port, the storage layout (not Solidity's: a pool lives at slot `poolId`, ledger entries at tagged keccak slots), the five numbered invariants the unchecked code cites, the memory rules (no free memory pointer: scratch `0x00..0x7f`, a liquidity frame at `0x80..0x17f`, and `flashSwapThenPay`'s callback calldata from `0x1c`, dead once the call returns) and the stack convention. Each `.balls` header then documents its own functions (for the swaps: calldata layout, memory use and revert order).

After any change to the Huff bytecode: `./build.sh`, then `test/halmos/equiv/gen-bytecode.sh`, then `forge test`. `VaultBytecodeTest` fails while the pinned initcode is stale.

What ties the files together:

- **`extern` declarations.** BALLS has no branches and no loops, so the control flow is written by hand in `template.huff`. Every `.balls` file that calls a Huff macro or function declares it as `extern NAME() stack(in, out) reads(...) writes(...)`, and the BALLS scheduler reorders statements around the call from those effect lists. Keep those declarations in step with the Huff implementation.
- **Callbacks by name.** Hand-written Huff calls back into BALLS fns. `HOPS` (the exact-input hop loop) calls into `Swap.balls` (`_HOPS_START`, `_HOP_NEXT`, `_HOP_01`, `_HOP_10`, `_SWAP_TWAP`). `HOPS_OUT` (the exact-output loop, walked from the last pool to the first) calls into `SwapOut.balls` (`_HOPS_OUT_START`, `_HOP_OUT_NEXT`, `_HOP_OUT_01`, `_HOP_OUT_10`). The liquidity branches call into `Liquidity.balls` (`_MINT_FIRST`, `_MINT_NEXT`, `_REPAIR`). Those names, arguments and results are a contract between the two files.
- **Stack order.** Comments list the bottom first. A BALLS call `F(x, y, z)` leaves `x` on top, so a hand-written `F` sees `[z, y, x]`.
- **Revert order.** The first failing check decides the revert data, so checks run in the reference's order (for a swap: the ABI decoder's empty revert, then `Expired()`, then `Reentrancy()`, then `InvalidPath()`, and so on).
- **The lock.** `transfer`, `transferFrom`, `approve` and `setOperator` take none, by design. Functions that call a token or WETH use `LOCK` / `UNLOCK`; pool functions with no external call use `CHECK_UNLOCKED`, which still writes transient storage so that a static call halts where the reference halts. `flashSwapThenPay` keeps the lock across its callback: the callee reaches those four and the views, nothing else.
- **Late payment.** An exact-output swap from a wallet pulls its input after it has written the pools, because the amount is only known then. A token hook can run the four lock-free ledger functions from inside that pull, so a balance or pool value read before a token call is read again after it, never reused. `flashSwapThenPay` pays the same way after its callback, which runs arbitrary code: the same `_PULL_EXACT`, and nothing read before the callback is reused after it.
- **Call value.** `depositETH` is the only payable function. Every other dispatch target folds `callvalue` into its selector re-check, and `build.sh` accepts a re-check without it for `depositETH` alone.
- **WETH.** The reference takes it as a constructor argument (an immutable). The port fixes it at build time: the constant `WETH` in `template.huff`, mainnet WETH9 by default, `hnc -e cancun -c WETH=0x... -b src/Vault.huff` for another chain. The tests put a WETH at that address with `etchWETH(vm)` (`test/vault/mocks.sol`) and hand it to the reference.
- **`ponytail:` comments** mark a deliberate simplification and the limit it accepts. Keep the comment when you keep the simplification.

A new external function touches the reference, `test/vault/IVault.sol`, the `#define function` table, a `jt_N` target and its `VAULT_DISPATCH` entry in `src/Vault.huff`. The dispatcher's hash, `((sig * 337) >> 25) & 63` over 64 buckets, is collision-free only for the current selector set (`swapInternal` is compared before the table), so the new selector needs a free bucket or a new multiplier and shift; those go in both `MAIN` and the check at the end of `build.sh`. That check fails on a collision, on a bucket that does not hold its `jt_N`, on a selector re-check that is missing or not right under its label, and on an empty bucket that is not `not_found`. A new selector can also move existing gas rows: adding `flashSwapThenPay` moved no Huff row and no default-profile Solidity row, and 33 of the 47 via-IR Solidity gas rows of `test_gasEveryFunction` (+11 to +47 gas). After adding a selector, diff the gas rows of both profiles against the base branch.

## Tests

- **The `_deployVault()` seam.** `LedgerTest`, `LiquidityTest`, `SwapTest`, `FlashSwapTest`, `ExampleFlashLiquidatorTest`, `VaultGasTest` and `VaultDifferentialTest` deploy through a virtual `_deployVault()`. A `*Huff` subclass (in `test/vault/Huff*.t.sol`, or beside its base for `FlashSwapTest` and `ExampleFlashLiquidatorTest`) overrides it with `deployVault(vm)` (`test/Deploy.sol`), so a test added to a base suite runs on both implementations. Give a new suite the same seam and subclass.
- **Same call, both vaults.** The abstract `VaultEquivalence` in `test/vault/HuffVault.t.sol` provides `_same(from, data)`, and `_sameValue(from, value, data)` for a call with ETH: each sends one call to each vault and asserts the same success flag, return or revert bytes and vault logs. Use them for anything the byte-for-byte rule covers (malformed calldata, dirty addresses, call value, panics, static calls, reentrancy). `test/invariant/VaultEquivalence.t.sol` is a different thing with a similar name: the stateful fuzz of both vaults (`VaultEquivalenceInvariant`), with a hook token (`test/invariant/HookScript.sol`) that calls back into the vault while the vault moves it.
- **Against Uniswap V2.** `test/invariant/VaultDifferential.t.sol` runs a vault pool beside the official `UniswapV2Pair` build from `test/artifacts/`.
- **Invariant sizes** are `forge-config` comments on each invariant function. A subclass does not inherit them (`VaultDifferentialTestHuff` runs forge's defaults, 256 runs of 500 calls), and a `default.*` comment applies under every profile without a comment of its own, so each one repeats its `deep.*` lines.

## Halmos harness (`test/halmos/equiv/`)

Read `test/halmos/equiv/README.md` before writing or running a check: it states the claim, its assumptions, the harness API and the cost per path.

- `forge test` runs only this directory's `test*` functions (the pinned-bytecode test, the harness on concrete states, the lemma fuzz tests). The `check_*` and `mut_*` functions run under halmos 0.3.3 alone.
- The harness predates the exact-output swaps, `depositETH`, `WETH()` and `flashSwapThenPay`: none of the seven has a `check_` function, and the checks in `dispatch.t.sol` are out of date: they hard-code the earlier dispatcher (23 functions, a 32-entry table).
- Run halmos through `run-remote.sh` (needs `FV_HOST`, a Linux host with a systemd user session): its runner, `halmos-run.sh`, caps memory, disk and time, and is Linux-only. A bare local `halmos` run has no cap and one check can take hours.
- New checks inherit `VaultEquivBase` from their own file; the base stays as it is.

## Measured figures in the docs

`README.md` and `test/halmos/equiv/README.md` quote what was measured, with the tool versions: the gas tables, test and suite counts, bytecode sizes (also in the generated `VaultBytecode.sol`), campaign sizes and halmos results. After a change that moves one of them, rerun the command the README gives and update the figure, or tell the user which figures are now stale. State a result only when it was run on the current code.

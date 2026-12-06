# Two implementations, one behaviour

The HuffSwap vault exists twice. The Solidity contract is the main implementation and the spec. The BALLS/Huff port (a fork of Philogy's BALLS, see [03-balls-to-huff.md](03-balls-to-huff.md)) is experimental: it must behave like the Solidity contract, as seen from outside, in every call, for every real pool and account (one deviation is accepted, see [The one accepted deviation](#the-one-accepted-deviation)). The equivalence is tested, not proven: the halmos harness has not been run on the current bytecode. Neither implementation is audited.

For what the vault does, see [README: The vault](../../README.md#the-vault). For the two implementations in one paragraph each, see [README: Two implementations](../../README.md#two-implementations).

## Why two

The Solidity contract, [HuffSwapVault.sol](../../src/vault/HuffSwapVault.sol) and [VaultLedger.sol](../../src/vault/VaultLedger.sol), is the readable statement of the design. A reviewer can check the pool math against Uniswap V2 and the ledger against ERC-6909 line by line. Behaviour changes go there first.

The port, [Vault.huff](../../src/Vault.huff) and [src/vault/huff/](../../src/vault/huff/), exists for gas. It is written in BALLS and compiled to Huff (see [03-balls-to-huff.md](03-balls-to-huff.md)). Its storage layout is its own: a pool lives at slot `poolId`, which saves a keccak per hop ([README: Two implementations](../../README.md#two-implementations), "Storage layout"; [04-layout.md](04-layout.md)). The README's per-function table ([Solidity and BALLS/Huff, every function](../../README.md#solidity-and-ballshuff-every-function)) reports that the port costs less than both Solidity builds on every function; against the via-IR build it saves 7.0% to 7.8% on `swapInternal` and `swapExactOutInternal`. [05-gas.md](05-gas.md) explains where the savings come from.

The port is hand-scheduled bytecode. Keeping the Solidity contract as the spec turns "is the Huff correct?" into "does the Huff do what the Solidity does?", which the halmos harness is meant to check once it runs on this bytecode. The rest of this page is about how that question is checked.

## What "the same" means

The header of [template.huff:2-7](../../src/vault/huff/template.huff#L2) states the contract. Seen from outside, the port must match the reference in:

- **ABI:** the same selectors and argument encoding. The tests call both vaults through one Solidity interface, [IVault.sol](../../test/vault/IVault.sol).
- **Return data:** the same bytes.
- **Events:** the same topics and data, in the same order.
- **Revert data:** the same custom errors, the same `Panic(0x11)`, and empty data wherever Solidity reverts without a reason (an unknown selector, ETH sent to a nonpayable function, calldata the ABI decoder rejects).
- **Which check fails first.** When several checks would fail, the revert data comes from the first one, so the port runs its checks in the reference's order. The order for the exact-input swaps is written out in [Swap.balls:50](../../src/vault/huff/Swap.balls#L50): the ABI decoder's empty revert, then `Expired()` (the `ensure` modifier, [HuffSwapVault.sol:64](../../src/vault/HuffSwapVault.sol#L64)), then `Reentrancy()` (the `nonReentrant` modifier, [VaultLedger.sol:32](../../src/vault/VaultLedger.sol#L32)), then `InvalidPath()`, and so on down to the output transfer.
- **Exceptional halts.** The reference's `nonReentrant` writes transient storage right after reading it, and a `TSTORE` inside a static call halts. The port's pool functions that make no external call use `CHECK_UNLOCKED` ([template.huff:248](../../src/vault/huff/template.huff#L248)), which also writes transient storage, so a static call halts at the same point.
- **Call value.** Only `depositETH` is payable. The dispatcher folds `callvalue` into each target's selector re-check ([Vault.huff:74](../../src/Vault.huff#L74)), except for `depositETH` ([Vault.huff:136](../../src/Vault.huff#L136)).

Two differences are internal and invisible from outside. The storage layouts differ, and the WETH address is a constructor argument (an immutable) in the reference ([HuffSwapVault.sol:58](../../src/vault/HuffSwapVault.sol#L58)) but a build-time constant in the port. The tests place a WETH at the port's address and hand that same address to the reference, so both wrap into the same token.

### The one accepted deviation

`pools(id)`, `oracles(id)` and `totalSupply(id)` in the port read raw slots: `id`, `id + 1`, `id + 2` and `id + 3` ([template.huff:65](../../src/vault/huff/template.huff#L65), [Views.balls:22](../../src/vault/huff/Views.balls#L22)). The reference reads Solidity mappings ([HuffSwapVault.sol:69](../../src/vault/HuffSwapVault.sol#L69)). For an id that comes from `poolId(a, b)`, both return the same value, whether the pool exists or not. For any other id, the port can return a word of another kind (someone's balance, for example) where the reference returns 0. No function that writes takes a caller-supplied id as a raw slot. The README states the rule for integrators under "Storage layout" in [Two implementations](../../README.md#two-implementations); [04-layout.md](04-layout.md) explains the layout.

The equivalence invariant compares these views on token and pool ids only, and the halmos harness leaves crafted ids out of its claim ([harness README](../../test/halmos/equiv/README.md#assumptions-and-limits)).

## The verification stack

```mermaid
flowchart TB
    REF["Solidity reference<br/>HuffSwapVault.sol + VaultLedger.sol<br/>(the spec)"]
    PORT["BALLS/Huff port<br/>Vault.huff + src/vault/huff/<br/>(experimental)"]
    UNI["UniswapV2Pair<br/>official npm build artifact"]

    subgraph L1["1. Shared suites (_deployVault seam)"]
        S1["Ledger, Liquidity, Swap, flash swap, gas bench<br/>run once per implementation"]
    end
    subgraph L2["2. Same call, both vaults (_same / _sameValue)"]
        S2["test/vault/Huff*.t.sol<br/>success, return/revert bytes, vault logs"]
    end
    subgraph L3["3. Stateful fuzz, both vaults"]
        S3["VaultEquivalenceInvariant<br/>hook token, fee-on-transfer token, WETH<br/>results, logs, every view, solvency"]
    end
    subgraph L4["4. Differential against Uniswap V2"]
        S4["VaultDifferentialTest / ...Huff<br/>reserves, supply, TWAP, solvency"]
    end
    subgraph L5["5. Symbolic (not run on this bytecode)"]
        S5["halmos harness test/halmos/equiv/<br/>pinned initcode, checked by VaultBytecodeTest"]
    end

    REF --> S1
    PORT --> S1
    REF --> S2
    PORT --> S2
    REF --> S3
    PORT --> S3
    REF --> S4
    PORT --> S4
    UNI --> S4
    REF -.-> S5
    PORT -.-> S5
```

Layers 1 to 4 run in `forge test`, in CI ([test.yml](../../.github/workflows/test.yml)) and locally. Layer 5 has forge tests of its own, but its symbolic checks run only under halmos, and they have not been run on this bytecode.

### 1. One suite, two deployments: the `_deployVault()` seam

Each base suite deploys its vault through a virtual function that returns the Solidity contract:

- [Ledger.t.sol:49](../../test/vault/Ledger.t.sol#L49), [Liquidity.t.sol:35](../../test/vault/Liquidity.t.sol#L35), [Swap.t.sol:36](../../test/vault/Swap.t.sol#L36), [FlashSwap.t.sol:40](../../test/vault/FlashSwap.t.sol#L40)
- the example flash liquidator's test, [ExampleFlashLiquidator.t.sol:47](../../test/examples/ExampleFlashLiquidator.t.sol#L47), and the flash callee base's, [FlashCalleeBase.t.sol:53](../../test/examples/FlashCalleeBase.t.sol#L53)
- the gas bench, [Vault.gas.t.sol:373](../../test/vault/Vault.gas.t.sol#L373)
- the differential test, [VaultDifferential.t.sol:400](../../test/invariant/VaultDifferential.t.sol#L400)

A `*Huff` subclass overrides it with `deployVault(vm)` ([Deploy.sol:7](../../test/Deploy.sol#L7)), which compiles [src/Vault.huff](../../src/Vault.huff) with `hnc -e cancun --bytecode` through `ffi` and deploys the result. The subclasses are [LedgerTestHuff](../../test/vault/HuffVault.t.sol#L162), [LiquidityTestHuff](../../test/vault/HuffLiquidity.t.sol#L14), [SwapTestHuff](../../test/vault/HuffSwap.t.sol#L16), [VaultDifferentialTestHuff](../../test/vault/HuffSwap.t.sol#L23), [VaultGasTestHuff](../../test/vault/HuffSwap.t.sol#L30), [FlashSwapTestHuff](../../test/vault/FlashSwap.t.sol#L554), [ExampleFlashLiquidatorTestHuff](../../test/examples/ExampleFlashLiquidator.t.sol#L180) and [FlashCalleeBaseTestHuff](../../test/examples/FlashCalleeBase.t.sol#L138). The Huff vault's ABI is the reference's, so the subclass casts the address to `HuffSwapVault` and every assertion of the base suite applies unchanged.

The seam means a test added to a base suite runs on both implementations with no extra code. The tests compile the Huff source on every run, so they always check the current source, not a stale build.

This layer checks that both vaults pass the same assertions. It does not compare their outputs with each other. That is layer 2.

### 2. Same call, both vaults: `_same` and `_sameValue`

The abstract [`VaultEquivalence`](../../test/vault/HuffVault.t.sol#L15) deploys both vaults side by side. [`_same(from, data)`](../../test/vault/HuffVault.t.sol#L24) sends the same calldata from the same sender to each vault, records the logs of each call, and asserts ([`_assertSame`](../../test/vault/HuffVault.t.sol#L32)):

- the same success flag;
- the same return or revert bytes;
- the same number of logs;
- for each log the reference vault emitted, a log from the port at the same index with the same topics and data.

Token-side logs are compared only in count, because each vault moves its own token balances. [`_sameValue(from, value, data)`](../../test/vault/HuffVault.t.sol#L59) does the same with ETH attached.

The suites built on it target the cases where a byte-for-byte rule is easiest to break:

| File | What it sends to both vaults |
|---|---|
| [HuffDispatch.t.sol](../../test/vault/HuffDispatch.t.sol) | every selector, short and over-long calldata; [`testFuzz_unknownSelectorRevertsEmpty`](../../test/vault/HuffDispatch.t.sol#L71) fuzzes random arguments under random unknown selectors |
| [HuffCallvalue.t.sol](../../test/vault/HuffCallvalue.t.sol#L18) | ETH with each of the 29 nonpayable selectors (the 28 nonpayable table targets plus `swapInternal`), and `depositETH` |
| [HuffStatic.t.sol](../../test/vault/HuffStatic.t.sol#L40) | a static call into the vault from inside its own pull |
| [HuffPanic.t.sol](../../test/vault/HuffPanic.t.sol#L11) | token balances that drive checked arithmetic to `Panic(0x11)` |
| [HuffReentrancy.t.sol](../../test/vault/HuffReentrancy.t.sol#L43) | re-entry from a token hook during a pull and during a push, and from a flash swap's callback |
| [HuffLock.t.sol](../../test/vault/HuffLock.t.sol#L35) | each function twice in one transaction, so a lock left set shows up |
| [HuffVault.t.sol](../../test/vault/HuffVault.t.sol), [HuffLiquidity.t.sol](../../test/vault/HuffLiquidity.t.sol#L22), [HuffSwap.t.sol](../../test/vault/HuffSwap.t.sol#L136), [HuffSwapOut.t.sol](../../test/vault/HuffSwapOut.t.sol#L22), [HuffDepositETH.t.sol](../../test/vault/HuffDepositETH.t.sol#L23) | ledger, liquidity, the eight swaps, `depositETH` and `WETH()`, including dirty addresses and fee-on-transfer tokens |
| [HuffFlashSwap.t.sol](../../test/vault/HuffFlashSwap.t.sol#L93) | `flashSwapThenPay`: malformed `bytes data`, dirty padding, call value, static calls, a dirty `to`, the callback's calldata byte for byte, the state the callback sees, the callee's revert data, callers with no code and payment failures |

Agreement alone can hide a gap: two vaults that fail the same way early never reach the code behind that failure. [HuffSwapOut.t.sol](../../test/vault/HuffSwapOut.t.sol#L19) therefore also asserts the outcome each call should have, and so does [HuffFlashSwap.t.sol](../../test/vault/HuffFlashSwap.t.sol#L90).

### 3. Stateful fuzz of both vaults: `VaultEquivalenceInvariant`

Layer 2 checks chosen states. [test/invariant/VaultEquivalence.t.sol](../../test/invariant/VaultEquivalence.t.sol) checks random sequences. Its handler, [`EquivalenceHandler`](../../test/invariant/VaultEquivalence.t.sol#L19), applies each random action to both vaults through [`_bothValue`](../../test/invariant/VaultEquivalence.t.sol#L151), which compares success, return or revert bytes and vault logs, and records the first difference. The actions are the ledger functions, `depositETH`, the four liquidity functions, all eight swaps and `flashSwapThenPay`. Deadlines, amounts, receivers and paths are drawn to hit reverts as well as successes.

The two vaults share four tokens, with pools for every pair:

- a hook token ([`HookToken`](../../test/vault/mocks.sol#L197));
- a plain `MockERC20`;
- WETH, so `depositETH` feeds the same ledger and pools as any token;
- a fee-on-transfer token ([`FeeOnTransferToken`](../../test/vault/mocks.sol#L20)), which burns 1% of every `transferFrom`.

The hook token tests the reentrancy rules under random state. [`setHook`](../../test/invariant/HookScript.sol#L52) draws a script. While the hook is armed, each time a vault moves the token, the token first calls back into that vault. The callback is one of the four lock-free ledger functions (`transfer`, `transferFrom`, `approve`, `setOperator`), which must give the same result in both vaults, or a function that keeps the lock (`flashSwapThenPay` among them, [HookScript.sol:156](../../test/invariant/HookScript.sol#L156)), which must revert `Reentrancy()`. The handler arms the token once, before both calls, so both vaults receive the same callback bytes. The callbacks reach the exact-output swaps from a wallet too, which pull their input after they have written the pools ([README: The vault](../../README.md#the-vault), "Reentrancy").

`flashSwapThenPay` is sent from a contract actor, [`FlashCallee`](../../test/vault/mocks.sol#L251), one for both vaults, because the vault names the caller in its logs and its ledger. The [handler](../../test/invariant/VaultEquivalence.t.sol#L529) arms it once, before both calls, with one script for its callback: pay by approval, underpay, pay by transfer alone, transfer and approve (the second payment is counted as a donation), call a function that keeps the lock and pass its revert on, call the four ledger functions, or revert with custom data, a string, empty data or a panic.

After every call, three invariants run:

- [`invariant_everyActionAgrees`](../../test/invariant/VaultEquivalence.t.sol#L748): no action differed.
- [`invariant_everyViewAgrees`](../../test/invariant/VaultEquivalence.t.sol#L758): balances, allowances, operators, supplies, pools and oracles are equal for every actor, the hook token, the flash actor and the peer of its ledger calls, `address(0)`, and every token and pool id.
- [`invariant_bothVaultsExactlySolvent`](../../test/invariant/VaultEquivalence.t.sol#L801): each vault holds exactly its internal balances plus its reserves plus what was donated to it.

The default size, from [README: Testing](../../README.md#testing), is 32 runs of 100 calls, 3,200 calls.

### 4. Differential against `UniswapV2Pair`

Equivalence between the two vaults says nothing about whether both are right. [test/invariant/VaultDifferential.t.sol](../../test/invariant/VaultDifferential.t.sol) checks one vault pool against the official Uniswap V2 pair. The handler deploys `UniswapV2Pair` from the npm build artifact in [test/artifacts/](../../test/artifacts/NOTICE) ([VaultDifferential.t.sol:50](../../test/invariant/VaultDifferential.t.sol#L50)), behind a factory stub with no `feeTo` ([VaultDifferential.t.sol:10](../../test/invariant/VaultDifferential.t.sol#L10)), so no protocol-fee shares make the share counts differ. The handler plays the router for the pair and computes the optimal liquidity amounts itself, so the vault's own choice of amounts is checked too.

It drives liquidity changes, the eight swaps (not `flashSwapThenPay`, whose hops are the exact-output ones), deposits, withdrawals, transfers, donations and time jumps. After every call it checks:

- [`invariant_parity`](../../test/invariant/VaultDifferential.t.sol#L436): the same success, reserves, timestamp, supply, TWAP accumulators and locked minimum liquidity;
- [`invariant_solvency`](../../test/invariant/VaultDifferential.t.sol#L445): the vault holds what it owes, plus donations;
- [`invariant_sharesSumToSupply`](../../test/invariant/VaultDifferential.t.sol#L457).

Through the seam it runs once per implementation. Sizes, from [README: Testing](../../README.md#testing): `VaultDifferentialTest` (Solidity) makes 32 runs of 100 calls, 3,200 calls. `VaultDifferentialTestHuff` runs forge's defaults, 256 runs of 500 calls, 128,000 calls, because a subclass does not inherit the `forge-config` comments that set the smaller size.

### The long campaign

The `deep` profile (`FOUNDRY_PROFILE=deep forge test`) runs each fuzz test 20,000 times and each invariant contract for 2,000 runs of 200 calls, 400,000 calls. The figures below are copied from [README: Long campaign](../../README.md#long-campaign-the-deep-profile):

- It ran on commit `8bf059a` with forge 1.10.1: 377 tests passed in 27 suites, in 701 s.
- `VaultDifferentialTest`, `VaultDifferentialTestHuff` and `VaultEquivalence` each made 2,000 runs of 200 calls, 400,000 calls.
- In `VaultEquivalence` the hook token called back into each vault 61,919 times from inside its pulls and pushes, with the same outcome in both vaults every time.
- `transfer`, `transferFrom`, `approve` and `setOperator` succeeded 33,380 times. All 9,021 calls to a function that keeps the lock reverted `Reentrancy()`.
- In 2,384 of those callbacks the hook moved the caller's balance of the id the outer call was moving.
- The log of the run is not published.
- That run predates `flashSwapThenPay`: the `deep` campaign has not yet run with the flash actor, which so far has run only at the default size (32 runs of 100 calls).

### 5. The pinned bytecode and the halmos harness

halmos does not compile Huff. The harness therefore checks a pinned copy of the initcode, [VaultBytecode.sol](../../test/halmos/equiv/VaultBytecode.sol), written by [gen-bytecode.sh](../../test/halmos/equiv/gen-bytecode.sh). The file records the source commit it was built from ([VaultBytecode.sol:6](../../test/halmos/equiv/VaultBytecode.sol#L6)). [`test_pinnedInitcodeMatchesHuffSource`](../../test/halmos/equiv/VaultBytecode.t.sol#L11) is an ordinary forge test: it compiles `src/Vault.huff` and fails as soon as the result differs from the pinned copy. Any change to the Huff bytecode breaks `forge test` until the copy is regenerated. Per [README: Formal verification](../../README.md#formal-verification), the pinned initcode is 19,182 bytes: the 19,172-byte runtime plus a 10-byte constructor.

The harness ([test/halmos/equiv/README.md](../../test/halmos/equiv/README.md#the-claim)) is built as a relational inductive step. Each `check_` function starts from a symbolic state in which both vaults hold the same abstract state over a fixed universe of addresses, ids and pools, and in which the invariants the Huff code relies on hold. It sends the same call to both vaults ([`_equivValue`](../../test/halmos/equiv/VaultEquivBase.sol#L344)) and asserts the same success flag, the same return or revert bytes, the same token movements, and the same state again afterwards. Once every function's check passes, induction from the empty vault would cover every call sequence over that universe.

Logs are not compared, because halmos 0.3.3 cannot record them. Layers 2 and 3 compare them.

The directory also has 35 forge tests (README figure): the staleness test, the harness run on concrete states, and fuzz tests of the arithmetic lemmas some checks assume. These run in `forge test`.

**Status: not run on this bytecode.** The figures that follow come from [README: Formal verification](../../README.md#formal-verification) and [the harness README's Status section](../../test/halmos/equiv/README.md#status). The harness has 281 `check_` functions and two mutation checks (`mut_*`) that must fail. It was written and partly run in huffswap-v2-core, against older bytecode: commit `a03f141`, 12,869 bytes of initcode, with a Solidity reference compiled without the optimizer. Those partial runs gave 57 PASS, 3 FAIL and 6 ERROR in total:

- two of the FAILs are the mutation checks, which must fail;
- the third is a counterexample in `check_equiv_views_longCalldata` that has not been adjudicated yet;
- three of the ERRORs are in the dispatch `pathDecode` checks.

Until the harness runs clean on this bytecode, the equivalence rests on the tests.

## What is not covered yet

From [README: Formal verification](../../README.md#formal-verification), [README: Security](../../README.md#security) and the [harness README](../../test/halmos/equiv/README.md#assumptions-and-limits):

- Neither implementation has been audited. The checks so far are the tests in this repository.
- No halmos check has been run on the pinned initcode.
- Seven functions have no check. `swapExactOut`, `swapExactOutInternal`, `swapExactOutToInternal`, `swapExactOutFromInternal`, `depositETH`, `WETH()` and `flashSwapThenPay` have no `check_` function, although the pinned bytecode includes them. So even a clean run would not close the induction over this bytecode. The tests cover these seven.
- The dispatch checks are out of date. [dispatch.t.sol](../../test/halmos/equiv/dispatch.t.sol) hard-codes the earlier dispatcher (23 functions, a 32-entry table). Those checks fail on this bytecode until they are rewritten for the 64-entry table and 30 functions.
- An open counterexample. The wider, earlier form of `check_equiv_views_longCalldata` produced a counterexample that has not been adjudicated. The narrower form in the repository passed on the older bytecode; that pass does not explain the earlier result.
- Limits of the claim, even once it runs. It covers callers, addresses and ids from a fixed universe. Tokens in the harness do not re-enter the vault; reentrancy is left to [HuffReentrancy.t.sol](../../test/vault/HuffReentrancy.t.sol) and the hook token of layer 3. Gas is not modelled, so out-of-gas behaviour is not compared. Logs are not compared. `AddInternalLemmas` is covered only while it stays a copy of the fuzzed `AddWalletLemmas`.
- Crafted ids. `pools`, `oracles` and `totalSupply` for ids that do not come from `poolId(a, b)` differ by design. That is the accepted deviation above.

## Where to read next

- [01-overview.md](01-overview.md): The vault's design: pools as storage records, one ledger, wallet and internal variants, multi-hop and exact-output flow, the flash swap, ETH, events, reentrancy.
- [03-balls-to-huff.md](03-balls-to-huff.md): The toolchain: .balls fns to Huff macros, extern effects, hand-written macros and callbacks, the stack convention, parameter-order commits, the build.sh cache and dispatcher check.
- [04-layout.md](04-layout.md): The port's internals: storage layout and tagged slots, the five invariants, memory rules, the lock, and the dispatcher.
- [05-gas.md](05-gas.md): Gas: a summary of how README's figures are measured, why the vault costs less than Uniswap V2, why the port costs less than the Solidity vault, and the runtime-size cost.
- [README.md](../../README.md): what the vault does, every gas table and how each is measured.
- [test/halmos/equiv/README.md](../../test/halmos/equiv/README.md): the harness, its claim, its assumptions and how to run it

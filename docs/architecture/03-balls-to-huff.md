# From BALLS to Huff: how the port is built

This is the toolchain behind the experimental BALLS/Huff port of the vault: what a `.balls` source looks like, what the compiler does with it, which parts are still written by hand in Huff, and what `build.sh` checks. The Solidity contract (`src/vault/HuffSwapVault.sol`, `src/vault/VaultLedger.sol`) is the main implementation and the spec. The port's equivalence to it is tested, not proven: the halmos harness has not been run on the current bytecode. Neither implementation is audited. For what the vault does and how to install the tools, read [README: Two implementations](../../README.md#two-implementations) and [README: Build](../../README.md#build). BALLS (Bytecode Assembler with Low-Level Scheduling) was originally written by Philippe Dumonet ([Philogy](https://github.com/Philogy/balls)); this project uses the author's fork, [eugenioclrc/balls](https://github.com/eugenioclrc/balls) 0.0.5, which adds a faster Dijkstra scheduler ([benchmark against Philogy's BALLS](https://github.com/eugenioclrc/balls#benchmark-against-philogys-balls)) and a SWAP-proof mode (the build does not use it).

## The pipeline

Three tools turn the sources into bytecode:

- **BALLS 0.0.5** ([github.com/eugenioclrc/balls](https://github.com/eugenioclrc/balls)), this repository author's fork of Philogy's BALLS. It compiles each `.balls` file into Huff macros. `build.sh` refuses any other version ([build.sh:11-17](../../build.sh#L11-L17)).
- **`build.sh`**, which runs BALLS with `-d` ([build.sh:19](../../build.sh#L19)), concatenates the outputs behind `template.huff` into `main.huff`, compiles once, and checks the dispatcher.
- **Huff Neo `hnc` 1.7.1**, run as `hnc -e cancun` ([build.sh:20](../../build.sh#L20)). The tests call it too, through `ffi` ([test/Deploy.sol:15-24](../../test/Deploy.sol#L15-L24)).

```mermaid
flowchart TD
    subgraph sources["Sources (edit these)"]
        B6["src/vault/huff/*.balls<br/>Slots, Ledger, Liquidity,<br/>Swap, SwapOut, Views"]
        BL["src/libraries/SafeMath.balls<br/>src/libraries/SafeERC20.balls"]
        T["src/vault/huff/template.huff<br/>(hand-written)"]
        HW["src/libraries/Errors.huff<br/>src/libraries/ReentrancyGuard.huff<br/>(hand-written)"]
        V["src/Vault.huff<br/>(hand-written dispatcher)"]
    end
    C{".build-cache/ stamp<br/>matches?"}
    B6 --> C
    BL --> C
    C -- "no, or FORCE=1" --> BALLS["balls -d"]
    BALLS --> P["generated part .huff files"]
    C -- yes --> P
    T --> A["assemble: template.huff + 6 parts"]
    P --> A
    A --> M["src/vault/huff/main.huff<br/>(generated)"]
    M -- "included by" --> V
    HW -- "included by template.huff" --> M
    V --> H["hnc -e cancun -b src/Vault.huff"]
    H --> D["dispatcher check<br/>(build.sh, uses cast sig)"]
    V --> F["forge test<br/>(hnc through ffi)"]
    V --> G["gen-bytecode.sh<br/>pins VaultBytecode.sol"]
```

The libraries are not concatenated: `template.huff` includes them ([template.huff:100-103](../../src/vault/huff/template.huff#L100-L103)), and `src/Vault.huff` includes `main.huff` ([Vault.huff:5](../../src/Vault.huff#L5)). CI does not run BALLS or `build.sh`. It runs `forge build --sizes` and `forge test` ([.github/workflows/test.yml](../../.github/workflows/test.yml)), so what CI tests is the committed `.huff` output.

## What BALLS does

BALLS describes itself as an experimental compiler for Huff authors: you write EVM operations on named values, and it chooses their evaluation order and inserts the `DUP`, `SWAP` and `POP` instructions that put operands in place. Each `fn` becomes one Huff macro, with a comment that shows the stack after each instruction. The README of this repository says the same ([README.md:41](../../README.md#L41)).

What BALLS cannot express is control flow. It has no `if`/`else` and no loops ([template.huff:183-184](../../src/vault/huff/template.huff#L183-L184)). A `fn` body is straight-line code. The branches and the two hop loops are written by hand in `template.huff`.

### A fn and its output

`_QUOTE` is the Uniswap V2 price with the 0.3% fee ([Swap.balls:147-152](../../src/vault/huff/Swap.balls#L147-L152)):

```text
fn _QUOTE(amountIn, reserveOut, reserveIn) -> (amountOut) {
    REQUIRE<__FUNC_SIG(InsufficientLiquidity)>(mul(reserveIn, reserveOut))
    withFee = mul(amountIn, 0x3e5)
    amountOut = div(mul(withFee, reserveOut), add(mul(reserveIn, 0x3e8), withFee))
    REQUIRE<__FUNC_SIG(InsufficientOutputAmount)>(amountOut)
}
```

BALLS 0.0.5 with `-d` produces this macro ([Swap.huff:354-374](../../src/vault/huff/Swap.huff#L354-L374)):

```huff
#define macro _QUOTE() = takes(3) returns(1) {
    // takes:                      [reserveIn, reserveOut, amountIn]
    0x3e5                       // [reserveIn, reserveOut, amountIn, 0x3e5]
    mul                         // [reserveIn, reserveOut, withFee]
    dup3                        // [reserveIn, reserveOut, withFee, reserveIn]
    0x3e8                       // [reserveIn, reserveOut, withFee, reserveIn, 0x3e8]
    mul                         // [reserveIn, reserveOut, withFee, mul(0x3e8, reserveIn)]
    dup2                        // [reserveIn, reserveOut, withFee, mul(0x3e8, reserveIn), withFee]
    add                         // [reserveIn, reserveOut, withFee, add(withFee, mul(0x3e8, reserveIn))]
    swap3                       // [add(withFee, mul(0x3e8, reserveIn)), reserveOut, withFee, reserveIn]
    dup3                        // [add(withFee, mul(0x3e8, reserveIn)), reserveOut, withFee, reserveIn, reserveOut]
    mul                         // [add(withFee, mul(0x3e8, reserveIn)), reserveOut, withFee, mul(reserveOut, reserveIn)]
    REQUIRE(__FUNC_SIG(InsufficientLiquidity))
    //                             [add(withFee, mul(0x3e8, reserveIn)), reserveOut, withFee]
    mul                         // [add(withFee, mul(0x3e8, reserveIn)), mul(withFee, reserveOut)]
    div                         // [amountOut]
    dup1                        // [amountOut, amountOut]
    REQUIRE(__FUNC_SIG(InsufficientOutputAmount))
    //                             [amountOut]
    // returns:                    [amountOut]
}
```

Notes on the output:

1. The first parameter arrives on top. The `takes` line lists `[reserveIn, reserveOut, amountIn]`, bottom first, so `amountIn` is on top.
2. Order is chosen, not copied. The source checks the reserves first, but the macro computes `withFee` and the denominator before the first `REQUIRE`. Those are pure operations with no effects, so the scheduler may move them across a check. Nothing that writes state, memory or logs can move across it (see the next section). The revert data stays the same; only the gas spent before a revert differs.
3. Macro arguments and stack arguments mix. `REQUIRE<__FUNC_SIG(...)>(cond)` passes the error selector inline, as a Huff macro argument, and the condition on the stack.
4. The whole body has one `SWAP` (`swap3`); `-d` searches for the schedule with the fewest.

A call to another `fn` becomes a macro invocation, which `hnc` expands in place: `_HOP_01` calls `_POOL_ID()` ([Swap.huff:263](../../src/vault/huff/Swap.huff#L263)). BALLS writes the macros of a file in alphabetical order, whatever the order of the `fn`s in the source ([Liquidity.balls:26-27](../../src/vault/huff/Liquidity.balls#L26-L27)). With `--output-path`, it replaces the region between `// balls-insert-start` and `// balls-insert-end` in the output file ([Slots.huff:1](../../src/vault/huff/Slots.huff#L1), [Slots.huff:45](../../src/vault/huff/Slots.huff#L45)).

### The `-d` scheduler

BALLS has a default heuristic scheduler and a Dijkstra scheduler. According to the BALLS 0.0.5 README, the Dijkstra one searches the action graph of its backward scheduler by SWAP cost. `build.sh` uses it for every source ([build.sh:19](../../build.sh#L19), [build.sh:33](../../build.sh#L33)), and the README states that the gas figures come from the `.huff` files it generates ([README.md:58](../../README.md#L58)).

BALLS also has a separate proof mode (`--prove-swaps`) that certifies the minimum SWAP count of a macro at a given stack depth. The build does not use it, so this repository makes no claim that any macro has the minimum number of SWAPs.

The search runs inside one macro body. The layout at entry (the order of the parameters) and at exit (the order of the returns) is fixed by the `fn` signature, and every call site has to produce that entry layout. The scheduler does not choose that order; the author does. The section "Parameter order changes the SWAP count" shows what that order costs.

## `extern` declarations

BALLS compiles one file at a time. A macro the file calls but does not define, whether hand-written Huff or a `fn` of another `.balls` file, must be declared:

```text
extern NAME(inlineArgs) stack(in, out) reads(...) writes(...)
```

The declarations of `Swap.balls` are at [Swap.balls:75-89](../../src/vault/huff/Swap.balls#L75-L89), for example:

```text
extern REQUIRE(err) stack(1, 0) writes(CONTROL_FLOW)                     // src/libraries/Errors.huff
extern HOPS() stack(3, 1) writes(CONTROL_FLOW, STORAGE, MEMORY, RECEIPT_LOGS) // template.huff
extern _CREDIT() stack(3, 0) writes(CONTROL_FLOW, STORAGE, MEMORY)       // Ledger.balls
```

- `stack(in, out)` is the number of words the macro takes from the stack and leaves on it. BALLS cannot read Huff, so this is all it knows about the macro's stack.
- `reads(...)` and `writes(...)` list its effects on named resources (`CONTROL_FLOW`, `MEMORY`, `STORAGE`, `RECEIPT_LOGS` and others). Per the BALLS README, `reads(X)` keeps the call after the last write to X, and `writes(X)` keeps it after the last write to X and after every read of X since. Built-in opcodes that write state read `CONTROL_FLOW`.

The scheduler reorders statements to save stack operations, and these lists are the only thing that tells it which reorders would change behaviour ([template.huff:179-183](../../src/vault/huff/template.huff#L179-L183)). Three cases from this repository:

- **Checks.** `REQUIRE`, `REVERT_EMPTY_IF` and `LOAD_ADDRESS` write `CONTROL_FLOW`. An `sstore`, `mstore` or `log` cannot move above them, so state is written only after its checks, and checks keep their source order. The port relies on that: the first failing check decides the revert data, and it must be the reference's.
- **Scratch memory.** The slot helpers declare `writes(MEMORY)`, so they stay ordered against other writes to scratch ([Slots.balls:9-11](../../src/vault/huff/Slots.balls#L9-L11)). The same holds for `_POOL_ID` where `SwapOut.balls` calls it ([SwapOut.balls:106](../../src/vault/huff/SwapOut.balls#L106)).
- **Pure helpers.** `TERNARY`, `SQRT` and `MIN` declare no effects in `Liquidity.balls` ([Liquidity.balls:38-40](../../src/vault/huff/Liquidity.balls#L38-L40)), so the scheduler may place them anywhere their operands allow.

BALLS has no way to check a declaration against the Huff it describes. A wrong `stack` count or a missing effect gives a schedule built on a false assumption. That is why CLAUDE.md asks to change a macro's stack or effects and every declaration of it together. A `fn` of another file is declared by hand too, with effects written to match its body (`_CREDIT` above).

## Branches, loops and reverts in Huff

The following control flow lives in `template.huff` and `src/libraries/`.

- `LOAD_ADDRESS` and `REVERT_EMPTY_IF` send malformed calldata to the dispatcher's empty revert. `CHECK_DEADLINE` and `CHECK_UINT112` branch to shared custom errors. `PANIC_IF` encodes an arithmetic panic and `BUBBLE_REVERT_UNLESS` propagates the callee's revert data. See [Errors.huff:2-12](../../src/libraries/Errors.huff#L2-L12) and [template.huff:189-240](../../src/vault/huff/template.huff#L189-L240).
- **The lock:** `LOCK` and `UNLOCK` in transient storage ([ReentrancyGuard.huff:12-21](../../src/libraries/ReentrancyGuard.huff#L12-L21)), and `CHECK_UNLOCKED` for the pool functions with no external call ([template.huff:254-257](../../src/vault/huff/template.huff#L254-L257)).
- **`AUTHORIZE`**, `transferFrom`'s permission check, with its three exits ([template.huff:267-283](../../src/vault/huff/template.huff#L267-L283)).
- **Branches that pick one of two BALLS fns:** `FIRST_OR_NEXT`, `REPAIR_UNLESS`, `CREDIT_EXCESS_IF_ANY`, `TWAP_IF` (liquidity), `FIRST_HOP_CHECKS`, `HOP_BY_DIRECTION`, `SWAP_TWAP_IF` (exact-input swaps) and `HOP_OUT_BY_DIRECTION` (exact-output swaps), between [template.huff:292](../../src/vault/huff/template.huff#L292) and [template.huff:438](../../src/vault/huff/template.huff#L438).
- The four exact-input entry points call `HOPS`, which walks the pools in forward order and checks the minimum output. The five exact-output entry points call `HOPS_OUT`, which walks them in reverse and checks the maximum input. Each loop is a Huff `fn` and appears once in the runtime. See [template.huff:361-375](../../src/vault/huff/template.huff#L361-L375) and [template.huff:412-426](../../src/vault/huff/template.huff#L412-L426).

Each macro's comment gives its stack shape and effects, and the `extern` lines in the `.balls` files must match them.

## Callbacks by name

BALLS and hand-written Huff can call each other by name because `hnc` compiles the assembled `main.huff` as one file. For example, `SWAP_INTERNAL` calls `HOPS`, which calls back into `Swap.balls` for each hop. See [Swap.balls:292](../../src/vault/huff/Swap.balls#L292).

```mermaid
flowchart LR
    R["SWAP_INTERNAL (BALLS)"] --> H["HOPS (template.huff)"]
    H --> S["_HOPS_START (BALLS)"]
    H --> D{"HOP_BY_DIRECTION<br/>tokenIn below tokenOut?"}
    D -- yes --> H01["_HOP_01 (BALLS)"]
    D -- no --> H10["_HOP_10 (BALLS)"]
    H01 --> U["_SWAP_UPDATE (BALLS)"]
    H10 --> U
    U --> TW{"SWAP_TWAP_IF (template.huff)<br/>elapsed != 0?"}
    TW -- yes --> T["_SWAP_TWAP (BALLS)"]
    H --> N["_HOP_NEXT (BALLS)<br/>until the last position"]
```

The full list of callbacks:

| Huff caller | Calls these BALLS fns |
|---|---|
| `HOPS`, `HOP_BY_DIRECTION` | `_HOPS_START`, `_HOP_01`, `_HOP_10`, `_HOP_NEXT` (`Swap.balls`) |
| `SWAP_TWAP_IF` | `_SWAP_TWAP` (`Swap.balls`) |
| `HOPS_OUT`, `HOP_OUT_BY_DIRECTION` | `_HOPS_OUT_START`, `_HOP_OUT_01`, `_HOP_OUT_10`, `_HOP_OUT_NEXT` (`SwapOut.balls`) |
| `FIRST_OR_NEXT` | `_MINT_FIRST`, `_MINT_NEXT` (`Liquidity.balls`) |
| `REPAIR_UNLESS` | `_REPAIR` (`Liquidity.balls`) |
| `CREDIT_EXCESS_IF_ANY` | `_CREDIT_EXCESS` (`Liquidity.balls`) |
| `TWAP_IF` | `_TWAP` (`Liquidity.balls`) |

The name, the arguments and the results of each callback are a contract between the two files ([Swap.balls:29-31](../../src/vault/huff/Swap.balls#L29-L31)). Take `_HOP_NEXT` ([Swap.balls:259-262](../../src/vault/huff/Swap.balls#L259-L262)):

```text
fn _HOP_NEXT(amountIn, pos, tokenIn) -> (tokenIn, tokenOut, amountIn, nextPos, tokenOut) {
    nextPos = add(pos, 0x20)
    tokenOut = LOAD_ADDRESS(nextPos)
}
```

It returns five words in the layout `HOPS` expects at the top of its loop ([template.huff:370](../../src/vault/huff/template.huff#L370)). The loop then reads `nextPos` with a fixed `dup3` ([template.huff:369](../../src/vault/huff/template.huff#L369)). If someone reorders the results of `_HOP_NEXT` and does not edit `HOPS`, the loop reads the wrong word. The repository relies on the tests to catch such a mismatch. The commit that last changed this layout, c9f3dca, added `test_threeHopsExactIn` and `test_threeHopsExactOut`, because only a path of three pools runs a hop that starts from what `_HOP_NEXT` or `_HOP_OUT_NEXT` left. Its message says both tests fail with the old `dup` indices.

## The stack convention

Every stack comment in the port lists the bottom first and the top last: `[a, b, top]`. When BALLS calls a macro `F(x, y, z)`, `x` ends on top, so `F` sees `[z, y, x]`. A `fn`'s first return value is left on top ([template.huff:96-97](../../src/vault/huff/template.huff#L96-L97)).

So the hand-written `HOPS` comment `takes: [last, amount, pos]` describes the BALLS call `HOPS(pos, amount, last)` ([Swap.balls:29-31](../../src/vault/huff/Swap.balls#L29-L31)), which `SWAP_INTERNAL` writes as `HOPS(firstPos, amountIn, lastPos)` ([Swap.balls:292](../../src/vault/huff/Swap.balls#L292)). A hand-written caller of a BALLS `fn` pushes the last argument first. `AUTHORIZE` does this for the slot helpers ([Slots.balls:26-27](../../src/vault/huff/Slots.balls#L26-L27)).

## Parameter order changes the SWAP count

Because the scheduler cannot change a `fn`'s entry and exit layouts, the order of parameters and results is a hand-tuned input. Three commits reordered parameters or results without changing what the code computes:

- **39623f4**, "gas optimization: param reorder". It moved `amount` to the front of `_EMIT_TRANSFER`'s parameters and rewrote its call sites in `Ledger.balls` and `Liquidity.balls`. It did not commit the regenerated `.huff` files; **3ae7d2d** did. Its message reports runtime 17,893 to 17,851 bytes and 9 to 12 gas less on liquidity, `deposit`, `withdraw`, `depositETH`, `transfer` and `transferFrom`.
- **2ab4e6a**, "perf: reorder the parameters of eight BALLS fns". Its message describes an exhaustive search over the parameter orders of every `fn` with two or more parameters that no hand-written macro calls: all permutations, every call site rewritten, scored by runtime size, two passes. It found better orders for eight: `ERC20_TRANSFER`, `_SWAP_UPDATE`, `_MULC`, `_DECODE_PATH`, `_QUOTE`, `_TRANSFER_FROM_CALLER`, `_REMOVE` and `_ADD_PREPARE`. It reports runtime 17,851 to 17,778 bytes, 6 to 27 gas less per swap, and no figure going up.
- **c9f3dca**, "perf: reorder the loop and TWAP callbacks of the Huff swaps". It searched the `fn`s that hand-written macros call, which the previous search had left out; changing one of them means editing `template.huff` too. `_SWAP_TWAP` became `(id, elapsed, packed)` and `SWAP_TWAP_IF` now tests `elapsed` with `dup2`. `_HOPS_START`, `_HOP_NEXT` and their exact-output twins now return the position above the carried token, and `HOPS` and `HOPS_OUT` read it with `dup3`. It reports runtime 17,778 to 17,754 bytes, and every swap 6 gas cheaper for one hop and 9 for two (3 in the same block).

These figures come from the commit messages and were measured at those commits. The current runtime size, 12,393 bytes, is the one in the "Runtime bytecode (bytes)" row of the table under [README: Solidity and BALLS/Huff, every function](../../README.md#solidity-and-ballshuff-every-function) ([README.md:212](../../README.md#L212)). Current gas figures are in that table; see also [05-gas.md](05-gas.md).

If hand-written Huff calls a `fn`, changing the order of its parameters or results means editing both files, and it changes the SWAP count.

## Generated and hand-written files

| File | Kind | Made by |
|---|---|---|
| `src/vault/huff/{Slots,Ledger,Liquidity,Swap,SwapOut,Views}.huff` | generated | `balls -d` from the `.balls` beside it |
| `src/libraries/{SafeMath,SafeERC20}.huff` | generated | `balls -d` from the `.balls` beside it |
| `src/vault/huff/main.huff` | generated | `build.sh`: `template.huff`, then the six parts in the order above, a blank line between each ([build.sh:39-51](../../build.sh#L39-L51)) |
| `test/halmos/equiv/VaultBytecode.sol` | generated | `test/halmos/equiv/gen-bytecode.sh` (`hnc -e cancun -b src/Vault.huff`) |
| `src/Vault.huff`, `src/vault/huff/template.huff`, `src/libraries/Errors.huff`, `src/libraries/ReentrancyGuard.huff` | hand-written | |

A hand edit to a generated file is lost at the next `./build.sh`. The generated files are committed, and the README states that `FORCE=1 ./build.sh` regenerates them byte for byte with BALLS 0.0.5 ([README.md:291](../../README.md#L291)). After any change to the Huff bytecode, CLAUDE.md asks for `./build.sh`, then `gen-bytecode.sh`, then `forge test`; `VaultBytecodeTest` fails while the pinned initcode is stale.

## The build cache

BALLS reruns only when needed ([build.sh:26-36](../../build.sh#L26-L36)). For each source, `build.sh` hashes the BALLS version string, the flags and the source into a key. It stores the key and a hash of the output in `.build-cache/<source>.sha256`. On the next run it skips BALLS when the output exists and the stamp matches both hashes. So a changed source, a changed flag, a different BALLS version or a hand-edited output each cause a rebuild. `FORCE=1` skips the comparison. `.build-cache/` is in `.gitignore`.

The cache covers BALLS only. `main.huff` is reassembled and `src/Vault.huff` is compiled on every run ([build.sh:51-52](../../build.sh#L51-L52)).

## The dispatcher checks

`src/Vault.huff` routes a call in three steps ([Vault.huff:41-58](../../src/Vault.huff#L41-L58)). `swapInternal` is compared first. Every other selector indexes a 64-entry jump table, `VAULT_DISPATCH`, through the hash `((sig * 337) >> 25) & 63` ([Vault.huff:62-71](../../src/Vault.huff#L62-L71), [Vault.huff:81-87](../../src/Vault.huff#L81-L87)). Every target re-checks the full selector, with `callvalue` folded in through `SEL_NONPAYABLE` ([Vault.huff:74-76](../../src/Vault.huff#L74-L76)); `depositETH`, the only payable function, compares the selector alone ([Vault.huff:151-154](../../src/Vault.huff#L151-L154)).

The hash is perfect only for this set of selectors, and the table and labels are written by hand. A mistake there would not fail to compile: a wrong label sends a selector to the wrong body or to `not_found`. So after compiling, `build.sh` checks the table against the `#define function` list ([build.sh:54-76](../../build.sh#L54-L76)). For every function but `swapInternal`, it computes the selector with `cast sig` and the bucket with the same hash, and fails when:

- `VAULT_DISPATCH` does not have 64 entries;
- two selectors fall in the same bucket;
- the selector re-check (`SEL_NONPAYABLE(__FUNC_SIG(name))`, or the plain `sub` for `depositETH`) does not appear exactly once, on the line right under `jt_<bucket>:`;
- bucket N of the table does not hold `jt_N`;
- a bucket no selector hashes to holds anything but `not_found`.

A new external function therefore needs a free bucket, or a new multiplier and shift in both `MAIN` and this check ([Vault.huff:59-61](../../src/Vault.huff#L59-L61)).

## Where to read next

- [01-overview.md](01-overview.md): The vault's design: pools as storage records, one ledger, wallet and internal variants, multi-hop and exact-output flow, the flash swap, ETH, events, reentrancy.
- [02-two-implementations.md](02-two-implementations.md): How the Solidity reference and the BALLS/Huff port are kept equivalent: what "same" means, the one accepted deviation, the five test layers, the long campaign and the halmos status.
- [04-layout.md](04-layout.md): The port's internals: storage layout and tagged slots, the five invariants, memory rules, the lock, and the dispatcher.
- [05-gas.md](05-gas.md): Gas: a summary of how README's figures are measured, why the vault costs less than Uniswap V2, why the port costs less than the Solidity vault, and the runtime-size cost.
- [README.md](../../README.md): what the vault does, every gas table and how each is measured.

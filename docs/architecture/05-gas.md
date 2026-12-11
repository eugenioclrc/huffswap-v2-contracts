# Gas: where it goes and where it is saved

The vault costs less than Uniswap V2, and the BALLS/Huff port (a fork of Philogy's BALLS, see [03-balls-to-huff.md](03-balls-to-huff.md)) costs less than the Solidity vault. This page gives the reasons. The [Gas section of the README](../../README.md#gas) gives the per-function measurements, compiler settings and commands.

Two levels of saving stack up:

1. **Design.** The vault is one contract that holds every pool and every balance. This removes token transfers, contract calls and refund-dependent storage writes that Uniswap V2 core and Router02 pay for. Both implementations get this saving.
2. **Implementation.** The BALLS/Huff port runs the same design with fewer instructions and fewer hashes. Its four exact-input entry points share one hop loop and its five exact-output entry points share another.

The Solidity contract is the main implementation. The BALLS/Huff port is experimental: its equivalence to the Solidity contract is tested, not proven, and the halmos harness has not been run on the current bytecode (see [Formal verification](../../README.md#formal-verification)). Neither implementation is audited.

## How the figures are taken

The short version, from README.md (read [Against Uniswap V2](../../README.md#against-uniswap-v2) for the rest):

- **One caller.** A contract, `VaultBot` ([Vault.gas.t.sol:97](../../test/vault/Vault.gas.t.sol#L97)), makes every call in every arm: Uniswap V2 core, Uniswap V2 + Router02, the Solidity vault and the BALLS/Huff vault. A figure is `gasleft()` around the call inside the bot. It includes the bot's ABI encoding, the `CALL` and the decoding of the result. It excludes the 21,000 base cost and the calldata.
- **Cold, from a snapshot.** Every row replays the same snapshot, so every contract and slot is touched for the first time in the transaction ([Vault.gas.t.sol:31-39](../../test/vault/Vault.gas.t.sol#L31-L39)). The snapshot is 12 seconds after the pools' last update, so every swap pays the TWAP write.
- **Same trade.** Every arm trades on pools with the same history and must return the same amount.
- **Refunds.** Uniswap V2 gets gas back at the end of the transaction: 2,800 per pair called (its storage lock returns to its original value) and 19,900 more in `removeLiquidity` (the pair's own LP balance returns to zero). `gasleft()` does not see refunds, so the table shows them in parentheses, and the comparisons below take Uniswap V2 net of them. The vault locks with transient storage and gets no refund.
- **Core arm.** The bot pushes the input to the first pair and calls `swap` on each pair with amounts computed off-chain ([Vault.gas.t.sol:110-122](../../test/vault/Vault.gas.t.sol#L110-L122)). This is the cheapest way to use the pairs. Computing the amounts is not measured.

The second table, [Solidity and BALLS/Huff, every function](../../README.md#solidity-and-ballshuff-every-function), measures the `CALL` into the vault alone, made from assembly with the same calldata for both implementations. Its figures are lower than the first table's: `swapExactIn`, one hop, Solidity vault, default build, is 61,273 there and 62,104 in the first table. Each of its two runs (default and via-IR) measures both vaults, and figures from different runs do not compare. Compare the Δ columns instead.

## Level 1: the design against Uniswap V2

Figures in this section come from the first table in [Against Uniswap V2](../../README.md#against-uniswap-v2), default build. Each pair of vault figures is Solidity / BALLS/Huff.

### The chart

One hop and two hops, wallet to wallet, exact input (`swapExactIn` on the vault). Uniswap V2 is net of its refund. The one-hop figures and the two-hop core figure are the ones README.md states in its "In detail" bullets. The two-hop Router02 figure is not stated net in those bullets: it is the table's 140,153 minus its refund of 5,600.

```mermaid
xychart-beta horizontal
    title "Swap, wallet to wallet, exact input (gas, default build, V2 net of refund)"
    x-axis ["1 hop: V2 core", "1 hop: V2 Router02", "1 hop: vault Solidity", "1 hop: vault BALLS/Huff", "2 hops: V2 core", "2 hops: V2 Router02", "2 hops: vault Solidity", "2 hops: vault BALLS/Huff"]
    y-axis "Gas (thousands)" 0 --> 140
    bar [66.524, 79.404, 62.104, 58.966, 117.248, 134.553, 83.499, 78.858]
```

| | V2 core (net) | V2 Router02 (net) | Vault, Solidity | Vault, BALLS/Huff |
|---|---:|---:|---:|---:|
| 1 hop | 66,524 | 79,404 | 62,104 | 58,966 |
| 2 hops | 117,248 | 134,553 | 83,499 | 78,858 |

### In short, from README.md

README.md sums up the first table this way (default build, Uniswap V2 net of its refunds; each range runs from the Solidity vault, at the low end, to the BALLS/Huff vault):

- A swap through the vault costs 6.6% to 11.4% less than V2 core for one hop wallet to wallet, 28.8% to 32.7% less for two hops, and 44.0% to 54.1% less from internal balances.
- An exact-output swap costs what the exact-input swap on the same path costs, give or take 101 gas, and, wallet to wallet (`swapExactOut`), 21.8% to 41.4% less than Router02's `swapTokensForExactTokens`.
- Liquidity from the wallet costs 22.1% to 33.6% less than through Router02, and the BALLS/Huff vault costs less than the Solidity vault in every row.

### No token transfer between hops

In Uniswap V2 each pool is its own contract and holds its own tokens. A multi-hop swap moves the intermediate token from one pair to the next, and calls each pair. In the vault every pool is a storage record in the same contract, and the tokens of all pools sit in the same balance. The hop loop, `_route` ([HuffSwapVault.sol:330-342](../../src/vault/HuffSwapVault.sol#L330-L342)), calls the private `_swap` once per hop. `_swap` reads the pool, applies the V2 formula, writes the pool and emits `Sync` and `Swap` ([HuffSwapVault.sol:345-370](../../src/vault/HuffSwapVault.sol#L345-L370)). It makes no external call.

```mermaid
flowchart LR
    subgraph V2["Uniswap V2 core, 2 hops"]
        direction LR
        B1[bot] -- "transfer A" --> P1[pair A/B]
        P1 -- "swap: transfer B" --> P2[pair B/C]
        P2 -- "swap: transfer C" --> B2[bot]
    end
    subgraph VA["Vault, swapExactIn, 2 hops"]
        direction LR
        W1[wallet] -- "transferFrom A" --> PA["vault: pool A/B"]
        PA -.->|"storage only, no transfer"| PB["vault: pool B/C"]
        PB -- "transfer C" --> W2[wallet]
    end
```

The core arm of the bench does exactly the left side: one transfer to the first pair, then one `swap` call per pair, each sending its output to the next pair or to the bot ([Vault.gas.t.sol:116-120](../../test/vault/Vault.gas.t.sol#L116-L120)). On the right, only the input and the output cross the vault's boundary, however long the path is.

In README.md's figures the second hop adds 21,395 / 19,892 gas on the vault, against 50,724 on V2 core.

### Internal balances

The vault keeps an ERC-6909 ledger ([VaultLedger.sol:26-30](../../src/vault/VaultLedger.sol#L26-L30)). A trader who keeps funds in it can swap with `swapInternal`, which debits the input and credits the output in storage and calls no token at all ([HuffSwapVault.sol:278-288](../../src/vault/HuffSwapVault.sol#L278-L288); `_debit` and `_credit` at [VaultLedger.sol:111-122](../../src/vault/VaultLedger.sol#L111-L122)).

This is the largest saving: `swapInternal` costs 37,249 / 33,934 for one hop and 58,644 / 53,826 for two. The balance has to get there first. In the bench a `deposit` costs 31,289 / 30,377 and a `withdraw` 27,123 / 26,441, and README.md works out that, for a balance that already exists, they are paid back from the third swap on. A first deposit into an empty balance costs more. The [In detail](../../README.md#against-uniswap-v2) bullets give the full arithmetic.

Internal moves also skip some logs. A balance move between a user and a pool is carried by `Mint`, `Burn` and `Swap`, not by an ERC-6909 `Transfer`. README.md lists what each function saves, and states that this departs from ERC-6909 ([The vault](../../README.md#the-vault), "Events").

### No pair contract to call

A pool is one packed storage word, reserves and timestamp, like the pair's `reserve0`, `reserve1` and `blockTimestampLast` ([HuffSwapVault.sol:42-46](../../src/vault/HuffSwapVault.sol#L42-L46)), plus two slots for the TWAP accumulators. Reading a pool is an `SLOAD`, not a call to another contract. The vault also computes amounts from the reserves it reads itself: there is no router asking each pair for `getReserves` before the swap, which is what Router02 measures in its arm ([Against Uniswap V2](../../README.md#against-uniswap-v2), arm 2).

### A transient lock, so no refund dependency

The Solidity vault's `nonReentrant` uses `TLOAD` and `TSTORE` ([VaultLedger.sol:32-46](../../src/vault/VaultLedger.sol#L32-L46)); the port's `LOCK` / `UNLOCK` do the same ([ReentrancyGuard.huff:12-21](../../src/libraries/ReentrancyGuard.huff#L12-L21)). A Uniswap V2 pair locks with a storage slot and gets 2,800 back per pair when the slot returns to its original value. That refund comes only at the end of the transaction. The vault's figure is what the transaction pays: there is nothing to subtract. All comparisons on this page already take Uniswap V2 net of its refund, so the savings shown are net of refunds.

### LP shares in the ledger, so no LP token transfer and no permit

LP shares are ERC-6909 balances in the same ledger, with `id = uint256(poolId)`. `removeLiquidity` debits the caller's shares and lowers the supply in place ([HuffSwapVault.sol:270-271](../../src/vault/HuffSwapVault.sol#L270-L271)). Through Router02, the LP tokens first move to the pair, which then burns them; this is why its `removeLiquidity` row carries a refund of 22,700 (2,800 for the lock, 19,900 for the pair's own LP balance returning to zero). There is also no LP token to approve, so the `*WithPermit` functions of Router02 have no counterpart ([Without a router](../../README.md#without-a-router)).

From the wallet, `addLiquidity` costs 78,344 / 75,058 against 100,603 through Router02, and `removeLiquidity` 69,482 / 66,877 against 100,696 (README.md, "In detail").

## Level 2: the BALLS/Huff port against both Solidity builds

Figures in this section come from the table in [Solidity and BALLS/Huff, every function](../../README.md#solidity-and-ballshuff-every-function). Its first four columns are the default run, its last four the via-IR run. Δ is the Solidity figure minus the BALLS/Huff figure of the same run.

README.md's summary: the port costs less than both Solidity builds on every function. Against via-IR it saves 6.7% to 7.6% on `swapInternal` and `swapExactOutInternal` (9.5% on `swapInternal` when the pool was already updated in the same block), 1.3% to 6.6% on the other functions that write, and 2.1% to 16.4% on the views. Against the default build it saves 8.3% to 9.2% on those two swaps (11.7% to 11.8% on `swapInternal` in the same block), 1.4% to 6.8% on the other functions that write, and 3.6% to 10.3% on the views. via-IR is the cheaper Solidity build on every function that writes except `withdraw`, `depositETH` and `transferFrom`.

A few rows from that table:

| Function | Δ vs default | % | Δ vs via-IR | % |
|---|---:|---:|---:|---:|
| `swapInternal`, 1 hop | 3,315 | 9.1% | 2,688 | 7.5% |
| `swapInternal`, 2 hops | 4,818 | 8.4% | 3,964 | 7.0% |
| `swapExactIn`, 1 hop | 3,138 | 5.1% | 2,546 | 4.2% |
| `addLiquidity` | 3,286 | 4.2% | 2,598 | 3.4% |
| `removeLiquidity` | 2,605 | 3.8% | 2,101 | 3.1% |
| `transfer` | 824 | 5.1% | 593 | 3.7% |

Among the functions that write, `swapInternal` and `swapExactOutInternal` save the most in percent (in gas, `swapInternal` saves the most): they call no token, so all their work is vault code (the hops, the pool words, the logs). Rows that call a token (`addLiquidity`, `removeLiquidity`, `deposit`) spend part of their gas inside the token, which both vaults pay the same.

The choices below are listed without a per-technique measurement: README does not break the Δ down.

### The dispatcher

`MAIN` ([Vault.huff:81-87](../../src/Vault.huff#L81-L87)) routes a call in three steps ([Vault.huff:41-58](../../src/Vault.huff#L41-L58)):

1. `swapInternal`, the arbitrage hot path, is compared first and skips the rest ([Vault.huff:83](../../src/Vault.huff#L83)).
2. Every other selector goes through a 64-entry jump table ([Vault.huff:62-71](../../src/Vault.huff#L62-L71)) indexed by a hash of the selector, `((sig * 337) >> 25) & 63`. That is a constant number of instructions for every function, with no chain of comparisons.
3. Each target re-checks its full selector and folds `callvalue` into the same test, so one jump rejects both a wrong selector and ETH sent to a nonpayable function ([Vault.huff:74-76](../../src/Vault.huff#L74-L76)).

The hash is collision-free only for the current selector set; `build.sh` checks that on every build.

### `poolId` is the slot

In the Solidity vault, `pools` is a mapping ([HuffSwapVault.sol:69](../../src/vault/HuffSwapVault.sol#L69)), so reading a pool hashes `poolId` with the mapping's slot. In the port, the pool word lives at slot `poolId` itself, and its accumulators at `poolId + 1` and `poolId + 2` ([template.huff:54-58](../../src/vault/huff/template.huff#L54-L58)). A hop computes `poolId` and loads it directly ([Swap.balls:211-219](../../src/vault/huff/Swap.balls#L211-L219)). README.md states the effect: this saves a keccak per hop ([Two implementations](../../README.md#two-implementations), "Storage layout").

The cost is a documented deviation. `pools(id)`, `oracles(id)` and `totalSupply(id)` read raw slots, so they are exact only for ids that come from `poolId(a, b)`. Ledger slots carry a tag in the first word of their keccak preimage so that a pool slot and a balance slot cannot collide, as long as every address is clean ([template.huff:62-66](../../src/vault/huff/template.huff#L62-L66), invariant 1 at [template.huff:72-73](../../src/vault/huff/template.huff#L72-L73)).

### Raw memory, no free memory pointer

The Solidity vault copies each pool into a `Pool memory` struct ([HuffSwapVault.sol:350](../../src/vault/HuffSwapVault.sol#L350)), which goes through Solidity's memory allocator. The port has no free memory pointer ([template.huff:89-94](../../src/vault/huff/template.huff#L89-L94)). The swaps keep their values on the stack and use only the scratch area `0x00..0x7f` for hash preimages, token calls, event data and return data; each write is consumed before the next one overwrites it ([Swap.balls:39-43](../../src/vault/huff/Swap.balls#L39-L43)). `flashSwapThenPay` also writes its callback's calldata from `0x1c`, past `0x80` when its `data` is not empty, and leaves it dead after the call. The liquidity functions keep one fixed frame at `0x80..0x17f`, the counterpart of the reference's `Pool memory p` and its locals ([Liquidity.balls:68-69](../../src/vault/huff/Liquidity.balls#L68-L69)), and emit `Mint` and `Burn` straight from it.

### Stack scheduling

BALLS compiles named values into stack code: it orders the operations and inserts the `DUP`, `SWAP` and `POP` instructions ([Two implementations](../../README.md#two-implementations)). `build.sh` runs it with `-d` ([build.sh:19](../../build.sh#L19)), its Dijkstra scheduler ([Gas](../../README.md#gas), compiler settings). Branches and loops are hand-written Huff in `template.huff`, and each one is declared to BALLS with its stack effect and its reads and writes, so the scheduler knows which statements it may move around the call ([template.huff:179-184](../../src/vault/huff/template.huff#L179-L184)). [03-balls-to-huff.md](03-balls-to-huff.md) covers this pipeline.

### Parameter order

With a stack machine, the order in which a function takes its arguments changes how many `DUP` and `SWAP` instructions its callers need. Three commits reordered parameters and kept the cheaper orders: `39623f4` (with the regenerated output in `3ae7d2d`) for `_EMIT_TRANSFER`, `2ab4e6a` for eight BALLS fns that no hand-written macro calls, and `c9f3dca` for the callbacks of the hop loops, such as `_SWAP_TWAP(id, elapsed, packed)` ([Swap.balls:161](../../src/vault/huff/Swap.balls#L161)), which `SWAP_TWAP_IF` tests with one `dup2` ([template.huff:393-400](../../src/vault/huff/template.huff#L393-L400)). The current figures in README.md include all three.

### Work moved out of the loop

Some checks run once per swap instead of once per hop, because an invariant makes them redundant later:

- **Amount checks on the first hop only.** The reference checks `amountIn == 0` and `amountIn > type(uint112).max` in every hop. The port runs them once, in `_HOPS_START` and `FIRST_HOP_CHECKS`: every later hop takes the previous hop's output, which is in `[1, reserveOut)` and so below 2^112 ([Swap.balls:240-245](../../src/vault/huff/Swap.balls#L240-L245), [template.huff:336-353](../../src/vault/huff/template.huff#L336-L353)).
- **One body per direction.** `_HOP_01` and `_HOP_10` ([Swap.balls:211-234](../../src/vault/huff/Swap.balls#L211-L234)) each is written for one direction, so neither selects between values at run time; `HOP_BY_DIRECTION` takes one jump to pick one ([template.huff:377-387](../../src/vault/huff/template.huff#L377-L387)). README.md measures the other direction at 10 gas more per hop in both vaults (one jump in the port), and 35 more in the via-IR Solidity build.
- **No lock held where nothing can re-enter.** The pool functions that call no token (`swapInternal`, `swapExactOutInternal`, `addLiquidityInternal`, `removeLiquidityInternal`) use `CHECK_UNLOCKED`: it reverts if a lock is held, and writes 0 back without ever setting it ([template.huff:244-257](../../src/vault/huff/template.huff#L244-L257)). That write is kept on purpose, so that a static call halts where the reference's `nonReentrant` halts.

### Runtime size and deployment

The BALLS/Huff runtime occupies 12,393 bytes. It is 2,851 bytes smaller than default Solidity (15,244 bytes) and 548 bytes smaller than via-IR Solidity (12,941 bytes). Declaring the two hop loops as Huff functions lets `hnc` emit each loop once. The previous runtime occupied 19,172 bytes and inlined a copy at each entry point.

A local Foundry measurement on Cancun used 3,871,934 gas to create the previous Huff contract and 2,514,029 gas to create this version, saving 1,357,905 gas. The caller measured `gasleft()` around `CREATE` with each initcode already in memory and `FOUNDRY_ISOLATE=false`. The figures exclude transaction overhead.

## The flash swap against a loan

`flashSwapThenPay` gives the caller the output before it pays ([01-overview.md](01-overview.md#flash-swap-the-output-before-the-payment)). Without it, the same trade borrows the input from an outside lender and swaps it with `swapExactOut`. README's [Flash swap against a loan](../../README.md#flash-swap-against-a-loan) rows measure both, from two instances of one bot contract, against a zero-fee lender stub that only transfers the input out, calls back and pulls it back. Net of the loan's refund of 5,600, the flash swap costs 16,252 / 16,586 gas less for one hop and 16,493 / 16,827 less for two (Solidity / BALLS/Huff, default run). That gap is the loan's own work, measured on a stub that is a lower bound on what an outside lender costs; it does not make the swap itself cheaper.

## What these figures do not claim

- They are measured on one bench, with the bot's steady state (balances and approvals already set), pools of about 1,000 tokens a side and a 1-token trade. README.md notes that a first deposit into an empty balance costs more.
- They hold for the compilers and settings README.md lists (forge 1.10.1, solc 0.8.25, Huff Neo 1.7.1, BALLS 0.0.5, EVM `cancun`). After any change to either vault, rerun the commands in [Gas](../../README.md#gas) before quoting a figure.
- A lower gas figure for the port says nothing about its correctness. Its equivalence to the Solidity vault rests on tests; the halmos harness has not been run on this bytecode; nothing here is audited ([Security](../../README.md#security)).

## Where to read next

- [01-overview.md](01-overview.md): The vault's design: pools as storage records, one ledger, wallet and internal variants, multi-hop and exact-output flow, the flash swap, ETH, events, reentrancy.
- [02-two-implementations.md](02-two-implementations.md): How the Solidity reference and the BALLS/Huff port are kept equivalent: what "same" means, the one accepted deviation, the five test layers, the long campaign and the halmos status.
- [03-balls-to-huff.md](03-balls-to-huff.md): The toolchain: .balls fns to Huff macros, extern effects, hand-written macros and callbacks, the stack convention, parameter-order commits, the build.sh cache and dispatcher check.
- [04-layout.md](04-layout.md): The port's internals: storage layout and tagged slots, the five invariants, memory rules, the lock, and the dispatcher.
- [README.md](../../README.md): what the vault does, every gas table and how each is measured.

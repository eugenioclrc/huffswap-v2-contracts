# Overview

[README.md](../../README.md) lists what each function does and how each gas figure is measured. This file gives the structure behind that list, why the vault is built that way, and links to the code.

**Status.** The Solidity contract ([HuffSwapVault.sol](../../src/vault/HuffSwapVault.sol) and [VaultLedger.sol](../../src/vault/VaultLedger.sol)) is the main implementation and the spec. The BALLS/Huff port (a fork of Philogy's BALLS, see [03-balls-to-huff.md](03-balls-to-huff.md); code in [Vault.huff](../../src/Vault.huff) and [src/vault/huff/](../../src/vault/huff/)) is experimental. The tests check that the two behave the same for every real pool and account; one deviation is accepted ([02-two-implementations.md](02-two-implementations.md#the-one-accepted-deviation)). Nothing proves it: the halmos harness has not been run on the current bytecode. Neither implementation is audited. Unless a section says otherwise, the code links below point to the Solidity contract.

## From pair, factory and router to one contract

Uniswap V2 spreads a pool over three kinds of contract. `UniswapV2Factory.createPair` deploys one `UniswapV2Pair` per token pair. Each pair holds its two tokens and its reserves, and is itself the ERC-20 of its LP shares. `UniswapV2Router02` sits in front: it computes the amounts, pulls the user's tokens with `transferFrom` and calls each pair.

The vault puts all of this into one contract:

| | Uniswap V2 | HuffSwap vault |
|---|---|---|
| A pool | a `UniswapV2Pair` contract, deployed by the factory | a storage record keyed by `poolId(token0, token1)` |
| Who holds the tokens | each pair holds its own two | the vault holds every token of every pool |
| LP shares | an ERC-20 per pair | ERC-6909 ids in the vault's ledger |
| Multi-hop routing | Router02, one call into each pair | the vault walks the path itself |
| User balances | none, everything is in wallets | optional internal balances in the same ledger |
| ETH | Router02's ETH functions | `depositETH` in, WETH out |

The pool math is Uniswap V2's: the 0.3% fee ([HuffSwapVault.sol:358-359](../../src/vault/HuffSwapVault.sol#L358)), `MINIMUM_LIQUIDITY` ([HuffSwapVault.sol:53](../../src/vault/HuffSwapVault.sol#L53)), uint112 reserves and the TWAP accumulators ([HuffSwapVault.sol:517-530](../../src/vault/HuffSwapVault.sol#L517)). README lists what the vault leaves out (no protocol fee, no `skim`/`sync`) under [The vault](../../README.md#the-vault).

## Pools as storage records

A pool is the struct `Pool` (`reserve0`, `reserve1`, `blockTimestampLast`, one packed slot) plus an `Oracle` struct with the two price accumulators ([HuffSwapVault.sol:42-51](../../src/vault/HuffSwapVault.sol#L42)). Both live in mappings keyed by `poolId` ([HuffSwapVault.sol:69-70](../../src/vault/HuffSwapVault.sol#L69)). `poolId(token0, token1)` is the keccak256 of the two addresses, which the caller passes sorted (`token0 < token1`) ([HuffSwapVault.sol:84-90](../../src/vault/HuffSwapVault.sol#L84)).

There is no `createPair` step. The first liquidity added to a pair creates its pool. `_mintShares` takes the `supply == 0` branch, locks `MINIMUM_LIQUIDITY` on `address(0)` and mints the first shares ([HuffSwapVault.sol:205-216](../../src/vault/HuffSwapVault.sol#L205)). The same branch reverts `PoolIdCollision()` if a `poolId` fits in 160 bits. That check keeps every LP id apart from every token id in the shared ledger (invariant 2 in [template.huff:74-75](../../src/vault/huff/template.huff#L74)).

Every write to a pool goes through `_update` ([HuffSwapVault.sol:517-530](../../src/vault/HuffSwapVault.sol#L517)). It checks the uint112 bounds, accumulates the TWAP when time has passed, writes the packed record and emits `Sync`, as `UniswapV2Pair._update` does.

The port stores a pool differently: the pool word sits at slot `poolId` itself, and the accumulators and the LP supply in the next three slots ([template.huff:54-61](../../src/vault/huff/template.huff#L54)). README's [Two implementations](../../README.md#two-implementations) section gives the reason (one keccak less per hop) and the cost (the `pools`, `oracles` and `totalSupply` views are exact only for ids that come from `poolId`). [04-layout.md](04-layout.md) covers the layout.

## One ledger for tokens and LP shares

[VaultLedger.sol](../../src/vault/VaultLedger.sol) is an ERC-6909 ledger: `balanceOf`, `allowance`, `isOperator` and `totalSupply` ([VaultLedger.sol:26-30](../../src/vault/VaultLedger.sol#L26)). It holds two kinds of id:

- **Tokens:** `id = uint256(uint160(token))` ([VaultLedger.sol:154-156](../../src/vault/VaultLedger.sol#L154)). `totalSupply` is not tracked for them.
- **LP shares:** `id = uint256(poolId)`. `totalSupply(id)` is the pool's share supply.

`deposit` and `withdraw` move tokens between a wallet and the ledger ([VaultLedger.sol:91-103](../../src/vault/VaultLedger.sol#L91)). They are optional: every action also has a wallet variant. A deposit credits what the vault received, capped at the amount asked for ([VaultLedger.sol:125-137](../../src/vault/VaultLedger.sol#L125)). That makes fee-on-transfer tokens work on the input side. [Token support](../../README.md#token-support) lists which tokens work and which do not.

LP shares never leave the ledger. `removeLiquidity` burns the caller's shares directly ([HuffSwapVault.sol:270-271](../../src/vault/HuffSwapVault.sol#L270)), so there is no LP token to approve and no need for a permit.

## Wallet and internal variants

Each action comes in variants that differ only in where the input comes from and where the output goes:

| Action | Input from | Output to | Function |
|---|---|---|---|
| Swap, exact input | wallet | `to` | `swapExactIn` |
| | internal balance | internal balance | `swapInternal` |
| | wallet | internal balance | `swapToInternal` |
| | internal balance | `to` | `swapFromInternal` |
| Swap, exact output | the same four, in the same order | | `swapExactOut`, `swapExactOutInternal`, `swapExactOutToInternal`, `swapExactOutFromInternal` |
| Flash swap | wallet, pulled after a callback | `to` | `flashSwapThenPay` |
| Add liquidity | wallet / internal balance | shares in the ledger | `addLiquidity` / `addLiquidityInternal` |
| Remove liquidity | shares in the ledger | wallet / internal balance | `removeLiquidity` / `removeLiquidityInternal` |

The variants share one private body each: `_add` with a `fromWallet` flag ([HuffSwapVault.sol:121-148](../../src/vault/HuffSwapVault.sol#L121)), `_remove` ([HuffSwapVault.sol:255-275](../../src/vault/HuffSwapVault.sol#L255)), `_route` for exact input ([HuffSwapVault.sol:330-342](../../src/vault/HuffSwapVault.sol#L330)) and `_routeOut` for exact output ([HuffSwapVault.sol:460-476](../../src/vault/HuffSwapVault.sol#L460)). A variant only picks the first and the last step: a pull from the wallet or a debit of the internal balance, then a token transfer or a credit. Compare `swapInternal` and `swapExactIn` ([HuffSwapVault.sol:278-301](../../src/vault/HuffSwapVault.sol#L278)).

The liquidity functions take the two tokens already sorted and revert `UnsortedTokens()` otherwise ([HuffSwapVault.sol:510-513](../../src/vault/HuffSwapVault.sol#L510)). Router02 sorts on-chain. The vault leaves that to the caller. [Without a router](../../README.md#without-a-router) maps each Router02 function to its vault counterpart.

## Multi-hop swaps: tokens stay in the vault

`_route` loops over the path and calls `_swap` once per pool ([HuffSwapVault.sol:330-370](../../src/vault/HuffSwapVault.sol#L330)). A hop reads the pool record, computes the V2 output, writes the record through `_update` and emits `Swap`. The output of one hop becomes the input of the next as a plain number. No token moves between pools, because the vault holds both sides of every pool. Only the first step (pull or debit) and the last step (transfer or credit) touch a token, and `swapInternal` touches none.

In the port, BALLS has no loops, so the four exact-input entry points share the hand-written Huff function `HOPS` ([template.huff:361](../../src/vault/huff/template.huff#L361)). It calls back into the hop functions of `Swap.balls`. [03-balls-to-huff.md](03-balls-to-huff.md) explains that split.

The two diagrams below show a two-hop swap A to B to C. The Uniswap V2 one is simplified. README's gas bench names the router's quotes from `getReserves`, its `transferFrom` and one `swap` per pair. The arrows from each pair to the next token follow Uniswap V2's design, which this repository holds only as build artifacts. The diagram leaves out the pairs' own balance reads.

**Uniswap V2 with Router02** (`swapExactTokensForTokens`):

```mermaid
sequenceDiagram
    actor User
    participant Router as UniswapV2Router02
    participant PairAB as Pair A/B
    participant PairBC as Pair B/C
    participant A as Token A
    participant B as Token B
    participant C as Token C
    User->>Router: swapExactTokensForTokens(amountIn, amountOutMin, path, to, deadline)
    Router->>PairAB: getReserves()
    Router->>PairBC: getReserves()
    Router->>A: transferFrom(User, Pair A/B, amountIn)
    Router->>PairAB: swap(amountB, to Pair B/C)
    PairAB->>B: transfer(Pair B/C, amountB)
    Router->>PairBC: swap(amountC, to User)
    PairBC->>C: transfer(to, amountC)
```

**HuffSwap vault** (`swapExactIn`):

```mermaid
sequenceDiagram
    actor User
    participant Vault as HuffSwapVault
    participant A as Token A
    participant C as Token C
    User->>Vault: swapExactIn(path, amountIn, amountOutMin, to, deadline)
    Vault->>A: balanceOf, transferFrom(User, Vault, amountIn), balanceOf
    Note over Vault: hop 1, pool A/B: read record, quote, write record, Sync, Swap
    Note over Vault: hop 2, pool B/C: read record, quote, write record, Sync, Swap
    Vault->>C: transfer(to, amountC)
    Note over Vault: swapInternal skips both token calls: a debit before the hops and a credit after
```

The vault has no call to a second contract per extra hop and no token transfer between pools. The gas bench measures what that saves. In README's [Against Uniswap V2](../../README.md#against-uniswap-v2) table (default build), a two-hop wallet-to-wallet swap costs 122,848 (refund 5,600) on Uniswap V2 core, 140,153 (refund 5,600) through Router02, 83,499 on the Solidity vault and 78,858 on the BALLS/Huff vault. README's "In detail" notes under that table put the cost of the second hop at 21,395 / 19,892 gas on the vault (Solidity / BALLS/Huff), against 50,724 on V2 core.

## Exact output: last pool first

An exact-output swap fixes `amountOut` and computes the input. Each pool needs to know what the pool after it must receive, so `_routeOut` walks the path from the last pool to the first ([HuffSwapVault.sol:460-476](../../src/vault/HuffSwapVault.sol#L460)). `_swapOut` applies V2's `getAmountIn` formula and writes the pool before moving on ([HuffSwapVault.sol:480-502](../../src/vault/HuffSwapVault.sol#L480)). Two consequences follow:

- Each hop quotes on the pool as the hop after it left it. A path that visits the same pool twice therefore stays consistent. README notes that Router02 quotes every hop on the reserves it starts from.
- `Sync` and `Swap` logs come out in reverse path order.

`amountInMax` is checked once, after all hops (`ExcessiveInputAmount()`, [HuffSwapVault.sol:475](../../src/vault/HuffSwapVault.sol#L475)). The port's loop is `HOPS_OUT` ([template.huff:412](../../src/vault/huff/template.huff#L412)), with its callbacks in `SwapOut.balls`.

## Flash swap: the output before the payment

`flashSwapThenPay` is `swapExactOut` with its two token steps in the other order and a callback between them ([HuffSwapVault.sol:442-456](../../src/vault/HuffSwapVault.sol#L442)). It runs the same `_routeOut`, sends `amountOut` of the last token to `to`, calls `huffSwapFlashCallback(amountIn, data)` on `msg.sender` ([IHuffSwapFlashCallee.sol](../../src/interfaces/IHuffSwapFlashCallee.sol)), and then pulls exactly `amountIn` of `path[0]` from `msg.sender` with the same `_pullExact`. The caller can spend the output inside the callback, on a liquidation or an arbitrage, and pay the input from what that brought in, with no capital of its own and no outside lender. [ExampleFlashLiquidator.sol](../../src/examples/ExampleFlashLiquidator.sol) shows a liquidation; it is example code, not audited.

Payment is the pull alone: tokens the callee sends straight to the vault do not count, and belong to nobody, like any token sent to the vault. The lock is held across the callback (see [Late payment](#late-payment-in-exact-output-wallet-swaps) below). In the port the function is `FLASH_SWAP_THEN_PAY` ([SwapOut.balls:325](../../src/vault/huff/SwapOut.balls#L325)); it writes the callback's calldata into memory just before the call ([04-layout.md](04-layout.md#memory-rules)).

## ETH: `depositETH` only

`depositETH` is the only payable function ([HuffSwapVault.sol:72-81](../../src/vault/HuffSwapVault.sol#L72)). It wraps `msg.value` into WETH and credits it to the caller's internal balance. WETH is trusted: the credit is `msg.value`, with no balance measurement. Nothing in the vault sends ETH, and there is no `receive`. To get ETH out, a user withdraws WETH and unwraps it.

This keeps ETH out of every other code path. In the Solidity vault, WETH is a constructor argument ([HuffSwapVault.sol:56-60](../../src/vault/HuffSwapVault.sol#L56)). In the port it is a build-time constant ([template.huff:118-120](../../src/vault/huff/template.huff#L118)). Every other dispatch target of the port folds `callvalue` into its selector re-check (`SEL_NONPAYABLE`, [Vault.huff:74-75](../../src/Vault.huff#L74)). README's [Without a router](../../README.md#without-a-router) shows how Router02's ETH functions map to two calls.

## Events: a deliberate deviation from ERC-6909

`_credit` and `_debit` emit nothing ([VaultLedger.sol:110-122](../../src/vault/VaultLedger.sol#L110)). Each caller decides which log to emit. The vault emits the ERC-6909 `Transfer` for `deposit`, `depositETH`, `withdraw`, `transfer`, `transferFrom`, LP share mints and burns, and the unpaired rest a wallet `addLiquidity` credits. A balance move between a user and a pool (add, remove, swap) is carried by `Mint`, `Burn` and `Swap` instead. For example, `removeLiquidityInternal` credits both tokens with no `Transfer` ([HuffSwapVault.sol:250-251](../../src/vault/HuffSwapVault.sol#L250)), while the share burn inside `_remove` emits one ([HuffSwapVault.sol:272](../../src/vault/HuffSwapVault.sol#L272)).

ERC-6909 requires a `Transfer` whenever a balance is created or destroyed. README calls the departure a deliberate trade of the standard's logs for gas and counts the logs saved per function under [The vault](../../README.md#the-vault). Two consequences for an indexer follow from the event definitions ([HuffSwapVault.sol:30-40](../../src/vault/HuffSwapVault.sol#L30)):

- To track internal balances, it must read `Mint`, `Burn` and `Swap` as well as `Transfer`.
- The pool events carry a `poolId`, not the token addresses. The indexer maps a `poolId` to its tokens by computing `poolId(token0, token1)` for the tokens it knows, or from the call's input.

## Reentrancy

The model is set in the Solidity contract. The port is tested to behave the same from outside. The diagram shows the order of the steps in an exact-output wallet swap (`swapExactOut`). The first check that fails decides the revert data.

```mermaid
flowchart LR
    D["deadline check<br/>Expired()"] --> L["lock check<br/>Reentrancy()"]
    L --> P["path and receiver checks"]
    P --> H["hops: write the pools"]
    H --> M["amountInMax check<br/>ExcessiveInputAmount()"]
    M --> T["token calls: pull, transfer out"]
    T --> U["unlock"]
```

An exact-input wallet swap differs: it pulls its input between the path checks and the hops, and checks `amountOutMin` after them, as the late-payment paragraph below explains.

### A transient lock

`nonReentrant` reads a transient-storage slot, reverts `Reentrancy()` if it is set, sets it, runs the body and clears it ([VaultLedger.sol:32-46](../../src/vault/VaultLedger.sol#L32)). Every function that writes takes it, with four exceptions.

### Four lock-free ledger functions

`transfer`, `transferFrom`, `approve` and `setOperator` take no lock ([VaultLedger.sol:48-85](../../src/vault/VaultLedger.sol#L48)). They make no external call and touch neither pools nor `totalSupply`, so, in the words of the code comment, running one inside a token hook of a locked call is harmless. `_add` uses that: it reads the pool's supply once, before the token calls ([HuffSwapVault.sol:133-135](../../src/vault/HuffSwapVault.sol#L133)).

### Pool functions with no external call keep the check

`addLiquidityInternal`, `removeLiquidityInternal`, `swapInternal` and `swapExactOutInternal` call no token, yet they still revert inside a locked call. README gives the reason: run from a token hook during a wallet `addLiquidity`'s pull, one of them would change the reserves that call has already read. The port checks the lock for these four without holding it (`CHECK_UNLOCKED`, [template.huff:254](../../src/vault/huff/template.huff#L254)). It still writes the transient slot, so a static call halts where the reference halts.

### Deadline before the lock

The `ensure` modifier is listed before `nonReentrant` ([HuffSwapVault.sol:62-67](../../src/vault/HuffSwapVault.sol#L62)). An expired call reverts `Expired()` before the lock is read, even inside a locked call or a static call.

### Late payment in exact-output wallet swaps

`swapExactIn` pulls its input before the hops ([HuffSwapVault.sol:299](../../src/vault/HuffSwapVault.sol#L299)). `swapExactOut` cannot, because the input is only known after the hops. It writes the pools, then pulls exactly `amountIn`, then sends `amountOut` ([HuffSwapVault.sol:385-387](../../src/vault/HuffSwapVault.sol#L385)). `_pullExact` reverts unless exactly `amountIn` arrived ([HuffSwapVault.sol:506-508](../../src/vault/HuffSwapVault.sol#L506)), so a short or long delivery reverts and the pool writes are undone with it. During the pull the lock is held, so a token hook can reach only the four ledger functions. Those can move the caller's ledger balances. So the exact-output swaps read no balance or pool value before a token call and reuse it after: in the port, `_DEBIT` and `_CREDIT` read their slot afresh ([SwapOut.balls:79-82](../../src/vault/huff/SwapOut.balls#L79)), as `_debit` and `_credit` do in the reference ([VaultLedger.sol:111-122](../../src/vault/VaultLedger.sol#L111)). README states that the vault stays solvent under such a hook. The invariant suite `VaultEquivalence` tests this with a hook token that calls back into the vault while the vault moves it (see [Testing](../../README.md#testing)). It is tested, not proven.

`flashSwapThenPay` pulls the same way, after its callback has run arbitrary code ([HuffSwapVault.sol:453-455](../../src/vault/HuffSwapVault.sol#L453)). The lock is still held during the callback, so the callee too can reach only the four ledger functions and the views, and `_pullExact` reads the vault's balance right before and right after its own `transferFrom`. The same invariant suite drives it from a contract actor whose callback follows a random script.

## Who benefits

What the code and README's measurements support:

- Aggregators and bots call the vault directly, with no router in between ([Without a router](../../README.md#without-a-router)). A multi-hop path costs less per extra hop than on V2 core, because the tokens stay in the vault between pools (figures above).
- Traders who keep funds in the vault, such as arbitrage bots (README's example), can swap between internal balances. `swapInternal` makes no token call at all. README's "In detail" notes under the gas table state when the `deposit` and `withdraw` pay for themselves.
- Liquidity providers get the same V2 pool math and fee, with no protocol fee. Their shares stay in the ledger, so removing liquidity needs no approval or permit. README's "In short" notes under the [Against Uniswap V2](../../README.md#against-uniswap-v2) table state that liquidity from the wallet costs 22.1% to 33.6% less than through Router02.
- Liquidators and arbitrageurs without capital can start from the vault with `flashSwapThenPay`. README's [Flash swap against a loan](../../README.md#flash-swap-against-a-loan) rows put it 16,252 to 16,827 gas below the same trade made with a zero-fee loan and `swapExactOut` (default run, the loan net of its refund). The lender there is a minimal stub, a lower bound on what an outside lender costs, and the flash row's callback is empty: a callee that approves inside it pays for that on top.

The figures come from one bench under the conditions README describes.

## Where to read next

- [02-two-implementations.md](02-two-implementations.md): How the Solidity reference and the BALLS/Huff port are kept equivalent: what "same" means, the one accepted deviation, the five test layers, the long campaign and the halmos status.
- [03-balls-to-huff.md](03-balls-to-huff.md): The toolchain: .balls fns to Huff macros, extern effects, hand-written macros and callbacks, the stack convention, parameter-order commits, the build.sh cache and dispatcher check.
- [04-layout.md](04-layout.md): The port's internals: storage layout and tagged slots, the five invariants, memory rules, the lock, and the dispatcher.
- [05-gas.md](05-gas.md): Gas: a summary of how README's figures are measured, why the vault costs less than Uniswap V2, why the port costs less than the Solidity vault, and the runtime-size cost.
- [README.md](../../README.md): what the vault does, every gas table and how each is measured.

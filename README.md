# HuffSwap V2 Contracts

The HuffSwap vault: Uniswap V2 pools inside one singleton contract, with ERC-6909 internal balances. The Solidity contract is the main implementation; a port written in BALLS/Huff is experimental. Neither has been audited.

- [The vault](#the-vault)
- [Provenance](#provenance)
- [Two implementations](#two-implementations)
- [Gas](#gas)
- [Token support](#token-support)
- [Without a router](#without-a-router)
- [Build](#build)
- [Testing](#testing)
- [Formal verification](#formal-verification)
- [Layout](#layout)
- [Security](#security)
- [License](#license)

## The vault

One contract holds every token. Each pool is a storage record in it instead of a pair contract, and users can keep balances in it:

- **Ledger:** ERC-6909 (`balanceOf(owner, id)`, `allowance`, `isOperator`, `transfer`, `transferFrom`, `approve`, `setOperator`). A token's id is `uint256(uint160(token))`. LP shares live in the same ledger with `id = uint256(poolId)`, and `totalSupply(id)` counts them.
- **Pools:** Uniswap V2 math (0.3% fee, `MINIMUM_LIQUIDITY`, uint112 reserves, TWAP accumulators). A pool takes one packed slot (both reserves and the time of its last update) plus two slots for the TWAP accumulators. `poolId(token0, token1)` is `keccak256(abi.encode(token0, token1))` with `token0 < token1`, and the first liquidity added to a pair creates its pool. There is no protocol fee and no `skim`/`sync`: tokens sent straight to the vault belong to nobody. Flash swaps go through `flashSwapThenPay` (below).
- **Wallet and internal variants:** every action but the flash swap can use the caller's wallet or its internal balance, and swaps can also mix the two. `deposit`/`withdraw` move tokens between a wallet and the ledger, and are optional. LP shares always live in the ledger.
  - Swaps, exact input along a path of tokens, with `amountOutMin` and a deadline: `swapExactIn` (wallet to wallet), `swapInternal` (internal to internal), `swapToInternal` (pulls the input, credits the output to the internal balance) and `swapFromInternal` (debits the internal balance, sends the output to `to`).
  - Swaps, exact output, with `amountOut`, `amountInMax` and a deadline, each returning the `amountIn` it charged: `swapExactOut` (wallet to wallet), `swapExactOutInternal`, `swapExactOutToInternal` and `swapExactOutFromInternal`, the mirror of the exact-input four. The path is walked from the last pool to the first, and each hop is quoted on the pool as the hop after it left it, so a path that repeats a pool stays consistent (Router02 quotes every hop on the reserves it starts from).
  - Flash swap, wallet only: `flashSwapThenPay(path, amountOut, amountInMax, to, data, deadline)` runs the route of `swapExactOut`, sends `amountOut` of the last token to `to`, calls `huffSwapFlashCallback(amountIn, data)` on `msg.sender` (`src/interfaces/IHuffSwapFlashCallee.sol`), and only then pulls exactly `amountIn` of `path[0]` from `msg.sender`, by approval. It returns `amountIn`. The caller holds the output before it pays, so a liquidation or an arbitrage that starts here needs no capital and no outside lender. A callee checks `msg.sender == vault` and gates the function that starts the flash swap to its owner; it gets only `amountIn` and `data`, so the tokens and the outside route go in `data`; it checks its profit itself, as a balance delta, because `amountInMax` bounds only the vault's slippage; and it approves exactly `amountIn` inside the callback. There is no magic return value. For a liquidation, `path` is `[B, ..., A]` with `amountOut` the debt in A: liquidate in the callback, approve `amountIn` of the collateral B, and the profit stays in B. The interface's NatSpec has the full list. `src/examples/FlashCalleeBase.sol` is a base contract that does the `msg.sender` check and the exact approval, and `src/examples/ExampleFlashLiquidator.sol` a liquidator built on it (both example code, not audited).
  - Liquidity, with router-style optimal amounts, mins and a deadline: `addLiquidity` / `removeLiquidity` use the caller's wallet (tokens pulled and sent); `addLiquidityInternal` / `removeLiquidityInternal` use the internal balance. All four take the two tokens sorted (`token0 < token1`, as in `poolId`, and `token0` not zero) and revert `UnsortedTokens` otherwise: Router02 sorts `tokenA` and `tokenB` itself, while the vault leaves the sorting to the caller.
- **ETH:** `depositETH()` is the only function that takes ETH: it wraps `msg.value` into WETH and credits it to the caller's internal balance, and reverts `InsufficientInputAmount` when nothing is sent. Nothing sends ETH out and there is no `receive`: to get ETH, `withdraw` WETH and unwrap it. `WETH()` returns the token it wraps into: a constructor argument of the Solidity vault, and a constant of the BALLS/Huff vault (mainnet WETH9 by default, `hnc -e cancun -c WETH=0x... -b src/Vault.huff` for another chain, with `-b` after `-c`, as in `template.huff`).
- **Events:** `Transfer` (ERC-6909) only for `deposit`, `depositETH`, `withdraw`, `transfer`, `transferFrom`, LP share mints and burns, and the unpaired rest a wallet `addLiquidity` credits (see [Token support](#token-support)). Balance moves between a user and a pool (add, remove, swap) are carried by `Mint`, `Burn` and `Swap` instead. That saves two `Transfer` logs per `swapInternal` (the input debited from the caller's internal balance and the output credited to it), one per `swapToInternal` (the output credited) and one per `swapFromInternal` (the input debited), and the same for the exact-output variants; `swapExactIn`, `swapExactOut` and `flashSwapThenPay` move no internal balance, so they have none to save. The exact-output swaps and `flashSwapThenPay` emit their `Sync` and `Swap` logs from the last pool to the first. `addLiquidityInternal` and `removeLiquidityInternal` save two each (the two token balances). An indexer must read `Mint`, `Burn` and `Swap` too. This departs from ERC-6909, which requires a `Transfer` whenever a balance is created or destroyed: a deliberate trade of the standard's logs for gas.
- **Reentrancy:** every function that writes takes a lock in transient storage, except the four that only touch the ledger (`transfer`, `transferFrom`, `approve`, `setOperator`): they make no external call and touch neither pools nor `totalSupply`, so running one from a token hook during a locked call is harmless. The pool functions with no external call (`addLiquidityInternal`, `removeLiquidityInternal`, `swapInternal`, `swapExactOutInternal`) keep the check: one of them inside a wallet `addLiquidity`'s pull would change the reserves that call has already read. An exact-output swap from a wallet pulls its input after it has written the pools, because the amount is only known then; a token that re-enters from that pull can reach only the four ledger functions, and the vault stays solvent. `flashSwapThenPay` keeps the lock across its callback too: from the callback only the four ledger functions and the views run, every other function reverts `Reentrancy()`, and the pull that follows is the one `swapExactOut` makes. During the callback the pools on the path already hold their post-swap reserves and the vault's balance of `path[0]` is short by `amountIn`, so a callee must not price anything from the vault's spot reserves; no view tells whether a flash swap is running, and anyone can open this window for free, with no capital, so integrators must never price from the vault's spot reserves. The deadline is checked before the lock, so an expired call reverts `Expired()` even inside a locked call or a static call.

## Provenance

The vault was designed and built in [huffswap-v2-core](https://github.com/eugenioclrc/huffswap-v2-core), after the Uniswap V2 pair in Huff/BALLS that repository holds; its tag [`pre-vault`](https://github.com/eugenioclrc/huffswap-v2-core/tree/pre-vault) marks where the vault work starts, its branch [`feat/vault`](https://github.com/eugenioclrc/huffswap-v2-core/tree/feat/vault) holds the Solidity vault, and [`feat/vault-huff`](https://github.com/eugenioclrc/huffswap-v2-core/tree/feat/vault-huff) adds the BALLS/Huff port. This repository starts from `feat/vault-huff` at commit [`88ec5bf`](https://github.com/eugenioclrc/huffswap-v2-core/commit/88ec5bf): the vault moved here on its own, without the pair, its factory or their tests. The pool math is Uniswap V2's, and so is the `UniswapV2Pair` the tests compare against.

## Two implementations

**Solidity, the main implementation:** `src/vault/HuffSwapVault.sol` (pools, liquidity, swaps) and `src/vault/VaultLedger.sol` (the ledger, `deposit`, `withdraw`, the lock).

**BALLS/Huff, experimental:** `src/Vault.huff` is the entry point (the dispatcher) and `src/vault/huff/` holds the rest. The logic is written in [BALLS](https://github.com/eugenioclrc/balls) (`*.balls`), an experimental compiler for Huff authors: you write EVM operations on named values, and BALLS orders them and inserts the `DUP`, `SWAP` and `POP` instructions. `./build.sh` compiles each source to the `.huff` next to it and assembles them, with the hand-written macros of `template.huff` (branches, checks, the hop loop), into `main.huff`, which [Huff Neo](https://github.com/cakevm/huff-neo) (`hnc`) compiles. Don't edit the generated files.

For every real pool and account, the port has the same ABI, events (topics and data), errors, return data and revert data as the Solidity contract (the exception, ids that are not pools, is under Storage layout below). This is tested byte for byte, not proven:

- Every vault suite (ledger, liquidity, swaps, the flash swap, the differential against `UniswapV2Pair`, the gas bench) runs on both implementations through a `_deployVault()` seam; its `*Huff` subclass deploys `src/Vault.huff`.
- `test/vault/Huff*.t.sol` sends the same call to both vaults and compares success, return or revert data and the vault's logs, including malformed calldata, dirty addresses, ETH sent to a nonpayable function, panics, static calls and reentrancy.
- `test/invariant/VaultEquivalence.t.sol` applies the same random actions to both and compares results, logs and every view after each step: 32 runs of 100 calls, 3,200 calls, with all its invariants checked after every call (see [Testing](#testing)).

A halmos harness for a symbolic proof of the equivalence is in `test/halmos/equiv/`; it has not been run on this bytecode (see [Formal verification](#formal-verification)).

**Storage layout.** The port's storage is not the Solidity contract's. A pool lives at slot `poolId`, its price accumulators at `poolId + 1` and `poolId + 2`, and its LP supply at `poolId + 3`. Balances, allowances and operators are keccak slots with a tag in the first word (see the header of `template.huff`). Using `poolId` as the slot saves a keccak per hop, but `pools`, `oracles` and `totalSupply` read those raw slots: for an id that is not a pool they can return a word of another kind (someone's balance, for example) where the Solidity vault returns 0. For any real token pair, created or not, `pools(poolId(a, b))`, `oracles(poolId(a, b))` and `totalSupply(poolId(a, b))` are exact, so `totalSupply(poolId(token0, token1)) == 0` is a valid "no pool yet" test. Don't pass ids from anywhere else. No function that writes uses a caller-supplied id as a raw storage slot.

## Gas

Every figure comes from the gas bench, run in this repository with forge 1.10.1: `test/vault/Vault.gas.t.sol` (`VaultGasTest`, the Solidity vault) and `VaultGasTestHuff` in `test/vault/HuffSwap.t.sol` (the same bench on the BALLS/Huff vault). Compiler settings:

- Solidity vault, the bench contracts and the mock tokens (forge-std's `MockERC20`): solc 0.8.25, the version the pragmas pin (`pragma solidity 0.8.25` in the vault and the bench); the optimizer (on, 1,000,000 runs) and the EVM version (`cancun`) come from `foundry.toml`. The via-IR figures use its `ir` profile: the same settings plus `via_ir = true`.
- BALLS/Huff vault: `hnc -e cancun` (Huff Neo 1.7.1) on the `.huff` files generated by BALLS 0.0.5 with `-d` (its Dijkstra scheduler), as `build.sh` runs it.
- Uniswap V2: the official build artifacts published on npm. `UniswapV2Factory` and `UniswapV2Pair` from `@uniswap/v2-core` 1.0.1 (solc 0.5.16, optimizer on, 999,999 runs); `UniswapV2Router02` from `@uniswap/v2-periphery` 1.1.0-beta.0 (solc 0.6.6; the artifact does not record the optimizer settings), deployed with solady's `WETH`. Their runtime code is the code deployed on Ethereum mainnet, checked with `cast code` on 2026-12-02: byte for byte for `UniswapV2Factory` (`0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f`) and `UniswapV2Pair` (the factory's first pair, `0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc`), and for `UniswapV2Router02` (`0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D`) once its two immutables, the factory and WETH addresses, are filled in.

### Against Uniswap V2

```bash
forge test --mt "test_gasComparison|test_gasMixedSwaps|test_gasExactOut" -vv
```

The same bot (`VaultBot`, a contract) makes every call, in four arms:

1. **Uniswap V2 core:** the cheapest way to use the pairs, the one MEV bots use. The bot pushes the input token to the first pair and calls `swap` on each pair with amounts computed off-chain; computing them is not measured.
2. **Uniswap V2 + Router02:** the bot, with its approvals to the router already set, calls `swapExactTokensForTokens`, `swapTokensForExactTokens`, `addLiquidity` and `removeLiquidity`. Everything the router does on-chain is measured (quotes from `getReserves`, the pair addresses, the `transferFrom`s), and so is decoding the amounts it returns; the approvals are not.
3. **HuffSwap vault (Solidity):** the bot calls the vault, with its approvals set and, for the internal variants, balances deposited before.
4. **HuffSwap vault (BALLS/Huff):** the same calls on the port.

How each figure is taken:

- The pairs come from `UniswapV2Factory.createPair`, at the addresses Router02 derives from its `INIT_CODE_HASH`. The factory's `feeTo` is never set, so Uniswap V2 takes no protocol fee, like the vault. `setUp` gives the pairs and the vault pools the same history, then asserts that both hold the same reserves and LP supply and that the bot has the same A/B position in both. The pools hold about 1,000 tokens a side. An exact-input swap puts in 1 token, and every arm must return the same amount out; an exact-output swap asks for the amount out that 1 token buys, and every vault row must charge the amount in that Router02 charges; `addLiquidity` offers 1 token of each; `removeLiquidity` burns a quarter of the bot's A/B position.
- The bot is in a steady state: it already holds every token in its wallet and in the vault, its LP tokens and shares, and maximum approvals to the router and the vault, so no row writes one of its balances or allowances for the first time.
- A figure is `gasleft()` around the call inside the bot, so every arm includes the bot's call overhead (ABI encoding, the `CALL`, decoding what it returns), and none includes the 21,000 base cost or the calldata.
- Every row replays the same snapshot, 12 seconds after the pools' last update, so it starts cold (first access to every contract and slot in the transaction) and pays the TWAP write.
- Uniswap V2 gets part of its gas refunded at the end of the transaction, shown in parentheses: 2,800 for each pair called (its reentrancy lock goes back to its original value), and 19,900 more in `removeLiquidity` (the pair's own LP balance goes back to zero). `gasleft()` doesn't see refunds, so the V2 figures are before them: the transaction pays the figure minus the refund. The vault locks with transient storage and gets no refund.

`n/a` marks a cell with no figure: Uniswap V2 has no internal balances, `deposit` or `withdraw`, and its core arm only swaps (this bench adds and removes V2 liquidity through Router02 only). The core arm has no exact-output rows either: a bot's direct pair swap is the same call for exact input and exact output (the bot computes the amounts off-chain), so its figure in the exact-input row stands for both.

| Action | Uniswap V2 core | Uniswap V2 + Router02 | HuffSwap vault (Solidity) | HuffSwap vault (BALLS/Huff) |
|---|---:|---:|---:|---:|
| Swap, 1 hop, wallet to wallet (vault: `swapExactIn`) | 69,324 (refund 2,800) | 82,204 (refund 2,800) | 62,360 | 58,969 |
| Swap, 1 hop, internal balances (`swapInternal`) | n/a | n/a | 37,505 | 33,940 |
| Swap, 1 hop, wallet in, internal out (`swapToInternal`) | n/a | n/a | 51,923 | 48,471 |
| Swap, 1 hop, internal in, wallet out (`swapFromInternal`) | n/a | n/a | 47,942 | 44,619 |
| Swap, 2 hops, wallet to wallet (vault: `swapExactIn`) | 122,848 (refund 5,600) | 140,153 (refund 5,600) | 84,149 | 78,872 |
| Swap, 2 hops, internal balances (`swapInternal`) | n/a | n/a | 59,294 | 53,843 |
| Swap, 2 hops, wallet in, internal out (`swapToInternal`) | n/a | n/a | 73,712 | 68,374 |
| Swap, 2 hops, internal in, wallet out (`swapFromInternal`) | n/a | n/a | 69,731 | 64,522 |
| Swap, 1 hop, exact output, wallet to wallet (vault: `swapExactOut`) | n/a | 82,213 (refund 2,800) | 62,172 | 58,953 |
| Swap, 1 hop, exact output, internal balances (`swapExactOutInternal`) | n/a | n/a | 37,442 | 34,003 |
| Swap, 1 hop, exact output, wallet in, internal out (`swapExactOutToInternal`) | n/a | n/a | 51,734 | 48,452 |
| Swap, 1 hop, exact output, internal in, wallet out (`swapExactOutFromInternal`) | n/a | n/a | 47,858 | 44,609 |
| Swap, 2 hops, exact output, wallet to wallet (vault: `swapExactOut`) | n/a | 140,218 (refund 5,600) | 83,829 | 78,854 |
| Swap, 2 hops, exact output, internal balances (`swapExactOutInternal`) | n/a | n/a | 59,099 | 53,904 |
| Swap, 2 hops, exact output, wallet in, internal out (`swapExactOutToInternal`) | n/a | n/a | 73,391 | 68,353 |
| Swap, 2 hops, exact output, internal in, wallet out (`swapExactOutFromInternal`) | n/a | n/a | 69,515 | 64,510 |
| Add liquidity, from the wallet (`addLiquidity`) | n/a | 103,403 (refund 2,800) | 78,344 | 75,078 |
| Add liquidity, from internal balances (`addLiquidityInternal`) | n/a | n/a | 49,442 | 46,204 |
| Remove liquidity, to the wallet (`removeLiquidity`) | n/a | 123,396 (refund 22,700) | 69,482 | 66,893 |
| Remove liquidity, to internal balances (`removeLiquidityInternal`) | n/a | n/a | 48,913 | 45,929 |
| `deposit` | n/a | n/a | 31,289 | 30,385 |
| `withdraw` | n/a | n/a | 27,123 | 26,449 |

**In short** (default build, Uniswap V2 net of its refunds; each range runs from the Solidity vault, at the low end, to the BALLS/Huff vault):

- A swap through the vault costs 6.3% to 11.4% less than V2 core for one hop wallet to wallet, 28.2% to 32.7% less for two hops, and 43.6% to 54.1% less from internal balances.
- An exact-output swap costs what the exact-input swap on the same path costs, give or take 321 gas, and, wallet to wallet (`swapExactOut`), 21.7% to 41.4% less than Router02's `swapTokensForExactTokens`.
- Liquidity from the wallet costs 22.1% to 33.6% less than through Router02, and the BALLS/Huff vault costs less than the Solidity vault in every row.

In detail (each pair of figures is Solidity / BALLS/Huff, and Uniswap V2 is taken net of its refund):

- **Wallet to wallet, the vault costs less, with no deposit.** One hop costs 62,360 / 58,969 gas, against 66,524 on V2 core and 79,404 through Router02: 6.3% / 11.4% less than core, 21.5% / 25.7% less than Router02.
- **Extra hops are cheap.** The second hop adds 21,789 / 19,903 gas, against 50,724 on V2 core: between pools the tokens stay in the vault, with no token transfer and no call to another pair. Two hops cost 84,149 / 78,872, against 117,248 on core (28.2% / 32.7% less).
- **Internal balances save the most.** `swapInternal` costs 37,505 / 33,940 for one hop (43.6% / 49.0% less than core) and 59,294 / 53,843 for two (49.4% / 54.1% less). It spends a balance deposited before: in this bench a `deposit` costs 31,289 / 30,385 and a `withdraw` 27,123 / 26,449. An internal swap saves 24,855 / 25,029 against `swapExactIn`, so for a balance that already exists, as in this bench, the deposit and the withdraw are paid back from the third swap on. A first deposit into an empty balance costs more. Internal balances suit traders who keep funds in the vault, such as arbitrage bots.
- **Exact output costs the same as exact input.** Across the sixteen vault figures of the table, an exact-output swap costs between 321 gas less and 63 gas more than the exact-input swap on the same path and route (wallet, internal, mixed). Against Router02's `swapTokensForExactTokens`, 79,413 for one hop and 134,618 for two (net of refund), `swapExactOut` costs 62,172 / 58,953 and 83,829 / 78,854: 21.7% / 25.8% and 37.7% / 41.4% less.
- **Liquidity.** From the wallet, `addLiquidity` costs 78,344 / 75,078 against 100,603 through Router02 (22.1% / 25.4% less), and `removeLiquidity` 69,482 / 66,893 against 100,696 (31.0% / 33.6% less).

<details>
<summary>The same table, via-IR build</summary>

`FOUNDRY_PROFILE=ir forge test --mp 'test/vault/{Vault.gas,HuffSwap}.t.sol' --mt "test_gasComparison|test_gasMixedSwaps|test_gasExactOut" -vv`. This build compiles the bot and the mock tokens with via-IR too, so the Uniswap V2 and BALLS/Huff figures change as well: compare within this table, not with the one above. `n/a` as above.

| Action | Uniswap V2 core | Uniswap V2 + Router02 | HuffSwap vault (Solidity) | HuffSwap vault (BALLS/Huff) |
|---|---:|---:|---:|---:|
| Swap, 1 hop, wallet to wallet (vault: `swapExactIn`) | 68,773 (refund 2,800) | 81,498 (refund 2,800) | 60,957 | 58,300 |
| Swap, 1 hop, internal balances (`swapInternal`) | n/a | n/a | 36,632 | 33,836 |
| Swap, 1 hop, wallet in, internal out (`swapToInternal`) | n/a | n/a | 50,243 | 47,955 |
| Swap, 1 hop, internal in, wallet out (`swapFromInternal`) | n/a | n/a | 47,103 | 44,362 |
| Swap, 2 hops, wallet to wallet (vault: `swapExactIn`) | 121,849 (refund 5,600) | 139,196 (refund 5,600) | 82,264 | 78,180 |
| Swap, 2 hops, internal balances (`swapInternal`) | n/a | n/a | 57,939 | 53,716 |
| Swap, 2 hops, wallet in, internal out (`swapToInternal`) | n/a | n/a | 71,550 | 67,835 |
| Swap, 2 hops, internal in, wallet out (`swapFromInternal`) | n/a | n/a | 68,410 | 64,242 |
| Swap, 1 hop, exact output, wallet to wallet (vault: `swapExactOut`) | n/a | 81,506 (refund 2,800) | 60,708 | 58,263 |
| Swap, 1 hop, exact output, internal balances (`swapExactOutInternal`) | n/a | n/a | 36,505 | 33,899 |
| Swap, 1 hop, exact output, wallet in, internal out (`swapExactOutToInternal`) | n/a | n/a | 50,175 | 47,936 |
| Swap, 1 hop, exact output, internal in, wallet out (`swapExactOutFromInternal`) | n/a | n/a | 46,769 | 44,352 |
| Swap, 2 hops, exact output, wallet to wallet (vault: `swapExactOut`) | n/a | 139,260 (refund 5,600) | 81,972 | 78,141 |
| Swap, 2 hops, exact output, internal balances (`swapExactOutInternal`) | n/a | n/a | 57,769 | 53,777 |
| Swap, 2 hops, exact output, wallet in, internal out (`swapExactOutToInternal`) | n/a | n/a | 71,439 | 67,814 |
| Swap, 2 hops, exact output, internal in, wallet out (`swapExactOutFromInternal`) | n/a | n/a | 68,033 | 64,230 |
| Add liquidity, from the wallet (`addLiquidity`) | n/a | 102,626 (refund 2,800) | 76,890 | 74,312 |
| Add liquidity, from internal balances (`addLiquidityInternal`) | n/a | n/a | 49,019 | 46,284 |
| Remove liquidity, to the wallet (`removeLiquidity`) | n/a | 122,995 (refund 22,700) | 68,645 | 66,560 |
| Remove liquidity, to internal balances (`removeLiquidityInternal`) | n/a | n/a | 48,222 | 46,019 |
| `deposit` | n/a | n/a | 30,599 | 30,023 |
| `withdraw` | n/a | n/a | 27,300 | 26,354 |

</details>

### Solidity and BALLS/Huff, every function

```bash
forge test --mt test_gasEveryFunction -vv
```

It prints one row per function for each implementation (`VaultGasTest` is the Solidity vault, `VaultGasTestHuff` the BALLS/Huff one), except `flashSwapThenPay`, which has its own rows (see [Flash swap against a loan](#flash-swap-against-a-loan)). How each figure is taken:

- A figure is the `CALL` into the vault alone, made from assembly with the same calldata for both implementations, without the 21,000 base cost or calldata. The table above goes through the bot's Solidity helpers, which cost a little more: `swapExactIn`, one hop, Solidity vault, default build, costs 61,529 here and 62,360 above.
- The same bot makes every call on the same pools, and each row replays the same state from a snapshot. Every row starts cold: the vault, the tokens and every slot are touched for the first time in the transaction.
- Swaps and liquidity changes run 12 seconds after the pool's last update, so they pay the TWAP write, unless the row says "same block".
- Swaps go from token A to token B (`zeroForOne`) unless the row says otherwise. The other direction costs 10 gas more per hop in both vaults (in the BALLS/Huff vault, one jump), except in the via-IR Solidity build, where it costs 38 more per hop.
- The `depositETH` row sends 1 ETH, so its CALL includes the value-transfer surcharge (9,000 less the 2,300 stipend), which a transaction from a wallet does not pay.

The Solidity vault is measured in two builds, both solc 0.8.25 with the optimizer at 1,000,000 runs: the default one, with the command above, and via-IR, with `FOUNDRY_PROFILE=ir forge test --mp 'test/vault/{Vault.gas,HuffSwap}.t.sol' --mt test_gasEveryFunction -vv` (`--mp` keeps the via-IR compile to the gas tests). Each run measures both vaults, and the table keeps the two runs apart: after the function name, the first four columns come from the default run and the last four from the via-IR run. Δ is the Solidity figure minus the BALLS/Huff figure of the same run, and % is that Δ over the Solidity figure.

A run also compiles the bench contracts and the mock tokens with its own settings. The BALLS/Huff vault is the same code in both runs, yet it measures differently: in the default run it costs 4 gas less on the rows that don't call a token, and 196 to 820 gas more on those that do, except `depositETH`, which calls the WETH contract and costs 176 gas less. Within a run, both vaults make the same token calls at the same cost and are measured by the same code, so a Δ doesn't include this shift. Figures from different runs don't compare. To compare the two Solidity builds, compare their Δs: the build with the smaller Δ is the cheaper one, by the difference. On `withdraw`, for example, the Solidity columns read 26,852 and 26,928, but the port saves 674 against the default build and 946 against via-IR, so the default build is the cheaper one, by 272 gas.

In short:

- **The BALLS/Huff port costs less than both Solidity builds on every function** (on `flashSwapThenPay` too, in [its own rows](#flash-swap-against-a-loan)). Against via-IR it saves 7.0% to 7.8% on `swapInternal` and `swapExactOutInternal` (9.9% to 10.1% on `swapInternal` when the pool was already updated in the same block), 1.2% to 6.6% on the other functions that write, and 2.1% to 16.4% on the views. Against the default build it saves 8.9% to 9.7% on `swapInternal` and `swapExactOutInternal` (12.6% to 13.2% on `swapInternal` in the same block), 1.4% to 7.6% on the other functions that write, and 3.6% to 10.2% on the views.
- **via-IR is the cheaper Solidity build on every function that writes except `withdraw`, `depositETH` and `transferFrom`, and on three of the ten views.** On those three functions and on the seven other views (`allowance`, `isOperator`, `totalSupply`, `pools`, `oracles`, `MINIMUM_LIQUIDITY` and `WETH`) the default build is the cheaper one; against it the port saves 674 gas (2.5%) on `withdraw`, 574 gas (1.4%) on `depositETH`, 1,390 gas (5.7%) on `transferFrom` and 119 to 427 gas (3.6% to 7.9%) on those views.
- **The BALLS/Huff runtime is larger** than both Solidity builds: 19,172 bytes, against 15,327 (default) and 12,994 (via-IR).

| Function | Solidity (default) | BALLS/Huff (default run) | Δ vs default | % | Solidity (via-IR) | BALLS/Huff (via-IR run) | Δ vs via-IR | % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `swapInternal`, 1 hop | 36,704 | 33,139 | 3,565 | 9.7% | 35,939 | 33,143 | 2,796 | 7.8% |
| `swapInternal`, 2 hops | 58,341 | 52,890 | 5,451 | 9.3% | 57,117 | 52,894 | 4,223 | 7.4% |
| `swapInternal`, 1 hop, B to A | 36,714 | 33,149 | 3,565 | 9.7% | 35,977 | 33,153 | 2,824 | 7.8% |
| `swapInternal`, 2 hops, C to A | 58,361 | 52,910 | 5,451 | 9.3% | 57,193 | 52,914 | 4,279 | 7.5% |
| `swapInternal`, 1 hop, same block (no TWAP write) | 26,351 | 23,034 | 3,317 | 12.6% | 25,559 | 23,038 | 2,521 | 9.9% |
| `swapInternal`, 2 hops, same block | 37,635 | 32,680 | 4,955 | 13.2% | 36,357 | 32,684 | 3,673 | 10.1% |
| `swapExactIn`, 1 hop | 61,529 | 58,138 | 3,391 | 5.5% | 60,187 | 57,530 | 2,657 | 4.4% |
| `swapExactIn`, 2 hops | 83,166 | 77,889 | 5,277 | 6.3% | 81,365 | 77,281 | 4,084 | 5.0% |
| `swapToInternal`, 1 hop | 51,122 | 47,670 | 3,452 | 6.8% | 49,550 | 47,262 | 2,288 | 4.6% |
| `swapToInternal`, 2 hops | 72,759 | 67,421 | 5,338 | 7.3% | 70,728 | 67,013 | 3,715 | 5.3% |
| `swapFromInternal`, 1 hop | 47,111 | 43,788 | 3,323 | 7.1% | 46,333 | 43,592 | 2,741 | 5.9% |
| `swapFromInternal`, 2 hops | 68,748 | 63,539 | 5,209 | 7.6% | 67,511 | 63,343 | 4,168 | 6.2% |
| `swapExactOutInternal`, 1 hop | 36,640 | 33,201 | 3,439 | 9.4% | 35,811 | 33,205 | 2,606 | 7.3% |
| `swapExactOutInternal`, 2 hops | 58,145 | 52,950 | 5,195 | 8.9% | 56,946 | 52,954 | 3,992 | 7.0% |
| `swapExactOut`, 1 hop | 61,340 | 58,121 | 3,219 | 5.2% | 59,958 | 57,513 | 2,445 | 4.1% |
| `swapExactOut`, 2 hops | 82,845 | 77,870 | 4,975 | 6.0% | 81,093 | 77,262 | 3,831 | 4.7% |
| `swapExactOutToInternal`, 1 hop | 50,932 | 47,650 | 3,282 | 6.4% | 49,481 | 47,242 | 2,239 | 4.5% |
| `swapExactOutToInternal`, 2 hops | 72,437 | 67,399 | 5,038 | 7.0% | 70,616 | 66,991 | 3,625 | 5.1% |
| `swapExactOutFromInternal`, 1 hop | 47,026 | 43,777 | 3,249 | 6.9% | 45,998 | 43,581 | 2,417 | 5.3% |
| `swapExactOutFromInternal`, 2 hops | 68,531 | 63,526 | 5,005 | 7.3% | 67,133 | 63,330 | 3,803 | 5.7% |
| `addLiquidity` | 77,893 | 74,627 | 3,266 | 4.2% | 76,385 | 73,807 | 2,578 | 3.4% |
| `addLiquidityInternal` | 49,001 | 45,763 | 3,238 | 6.6% | 48,502 | 45,767 | 2,735 | 5.6% |
| `removeLiquidity` | 69,075 | 66,486 | 2,589 | 3.7% | 68,175 | 66,090 | 2,085 | 3.1% |
| `removeLiquidityInternal` | 48,517 | 45,533 | 2,984 | 6.2% | 47,740 | 45,537 | 2,203 | 4.6% |
| `deposit` | 31,014 | 30,110 | 904 | 2.9% | 30,278 | 29,702 | 576 | 1.9% |
| `withdraw` | 26,852 | 26,178 | 674 | 2.5% | 26,928 | 25,982 | 946 | 3.5% |
| `depositETH` | 40,850 | 40,276 | 574 | 1.4% | 41,361 | 40,452 | 909 | 2.2% |
| `transfer` | 16,295 | 15,475 | 820 | 5.0% | 16,068 | 15,479 | 589 | 3.7% |
| `transferFrom` (spends an allowance) | 24,256 | 22,866 | 1,390 | 5.7% | 24,476 | 22,870 | 1,606 | 6.6% |
| `approve` (new allowance) | 27,604 | 27,146 | 458 | 1.7% | 27,492 | 27,150 | 342 | 1.2% |
| `setOperator` (new operator) | 27,186 | 26,759 | 427 | 1.6% | 27,172 | 26,763 | 409 | 1.5% |
| Runtime bytecode (bytes) | 15,327 | 19,172 | -3,845 | -25.1% | 12,994 | 19,172 | -6,178 | -47.5% |

<details>
<summary>View functions</summary>

| Function | Solidity (default) | BALLS/Huff (default run) | Δ vs default | % | Solidity (via-IR) | BALLS/Huff (via-IR run) | Δ vs via-IR | % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `balanceOf` | 5,248 | 4,965 | 283 | 5.4% | 5,073 | 4,969 | 104 | 2.1% |
| `allowance` | 5,419 | 4,992 | 427 | 7.9% | 5,485 | 4,996 | 489 | 8.9% |
| `isOperator` | 5,344 | 4,971 | 373 | 7.0% | 5,651 | 4,975 | 676 | 12.0% |
| `totalSupply` | 5,134 | 4,886 | 248 | 4.8% | 5,486 | 4,890 | 596 | 10.9% |
| `pools` | 5,282 | 4,928 | 354 | 6.7% | 5,486 | 4,932 | 554 | 10.1% |
| `oracles` | 7,262 | 7,004 | 258 | 3.6% | 7,500 | 7,008 | 492 | 6.6% |
| `poolId` | 3,191 | 2,865 | 326 | 10.2% | 3,086 | 2,869 | 217 | 7.0% |
| `supportsInterface` | 3,050 | 2,813 | 237 | 7.8% | 2,885 | 2,817 | 68 | 2.4% |
| `MINIMUM_LIQUIDITY` | 2,871 | 2,752 | 119 | 4.1% | 3,297 | 2,756 | 541 | 16.4% |
| `WETH` | 2,913 | 2,752 | 161 | 5.5% | 3,237 | 2,756 | 481 | 14.9% |

</details>

### Flash swap against a loan

```bash
forge test --mt test_gasFlashSwap -vv
FOUNDRY_PROFILE=ir forge test --mp 'test/vault/{Vault.gas,HuffSwap}.t.sol' --mt test_gasFlashSwap -vv
```

`test_gasFlashSwap` measures `flashSwapThenPay` against the same trade made with borrowed input: a zero-fee loan of `path[0]` from an outside lender, `swapExactOut` from the wallet inside the lender's callback, then the repayment. Both rows ask for the amount out that 1 token buys in the exact-input rows above, and both must charge the amount in that Router02 charges. How each figure is taken:

- Two instances of `FlashBot` (`test/vault/Vault.gas.t.sol`), a contract apart from `VaultBot` so that the rows above do not move, make the calls: one calls the vault, the other borrows from the lender, and both hold standing approvals. A figure is `gasleft()` around the call inside the bot, as in [Against Uniswap V2](#against-uniswap-v2): every row starts cold from the same snapshot, 12 seconds after the pools' last update, without the 21,000 base cost or the calldata.
- The flash row is `flashSwapThenPay` with empty `data`, the output sent to the bot. Its callback is empty: the bot's standing approval of the vault pays the pull, as for every other row of the bench. A callee that approves `amountIn` inside the callback, as `IHuffSwapFlashCallee` asks, pays for that approval on top.
- The loan row is the call on `FlashLender`, a zero-fee lender stub written for this bench: it transfers the input to the bot, calls the bot back with the route ABI-encoded in its data, and pulls the same amount back. The callback decodes the route and calls `swapExactOut`. The stub does nothing else (no fee, no check, no access control), so its row is a lower bound on what an outside lender costs. Its transaction gets 5,600 gas refunded at the end, shown in parentheses; the flash row gets no refund.

| Path | Call | Solidity (default) | BALLS/Huff (default run) | Solidity (via-IR) | BALLS/Huff (via-IR run) |
|---|---|---:|---:|---:|---:|
| 1 hop | `flashSwapThenPay` | 63,398 | 59,849 | 61,616 | 59,139 |
| 1 hop | zero-fee loan + `swapExactOut` | 85,250 (refund 5,600) | 82,031 (refund 5,600) | 83,088 (refund 5,600) | 80,643 (refund 5,600) |
| 2 hops | `flashSwapThenPay` | 85,055 | 79,750 | 82,907 | 79,044 |
| 2 hops | zero-fee loan + `swapExactOut` | 107,148 (refund 5,600) | 102,173 (refund 5,600) | 104,644 (refund 5,600) | 100,813 (refund 5,600) |

On these rows, with the loan taken net of its refund, the flash swap costs 16,252 / 16,582 gas less than the loan and swap for one hop and 16,493 / 16,823 less for two (Solidity / BALLS/Huff, default run); in the via-IR run, 15,872 / 15,904 and 16,137 / 16,169. That gap is the loan around the swap (the lender's transfer out, its callback and the repayment), measured against a stub: it does not make the swap itself cheaper. Within each run the BALLS/Huff vault costs less than the Solidity vault on `flashSwapThenPay`: 3,549 gas less for one hop and 5,305 for two in the default run, 2,477 and 3,863 in the via-IR run.

## Token support

- **Fee-on-transfer, input side:** supported. `deposit`, `addLiquidity`, `swapExactIn` and `swapToInternal` credit what the vault actually received, and never more than the amount asked for: tokens a third party delivers during the `transferFrom` belong to nobody. With a fee-on-transfer token, `addLiquidity` pairs the received amounts, mints shares on them and credits the unpaired rest of the other token to the caller's internal balance; the mins apply to the paired amounts, on a pool's first mint too (there the paired amounts are what arrived, at any ratio, and nothing is left unpaired).
- **Fee-on-transfer, exact output:** `swapExactOut`, `swapExactOutToInternal` and `flashSwapThenPay` need the wallet's input to arrive exactly: the vault charges the amount in the swap needs and nothing else, so a token that delivers less (fee on transfer) or more reverts `InsufficientInputAmount`, and the pools stay unchanged. `swapExactOutInternal` and `swapExactOutFromInternal` spend the internal balance and have no such limit.
- **Fee-on-transfer, output side:** the minimums of the functions that send tokens out (`amountOutMin` in `swapExactIn` and `swapFromInternal`, `amount0Min` / `amount1Min` in `removeLiquidity`) bound what the vault sends, not what the receiver gets (same as Uniswap V2's plain router functions). Include the output token's fee in the minimum. The exact-output swaps and `flashSwapThenPay` send exactly `amountOut`, and the receiver gets what the token lets through.
- **Flash swap payment:** `flashSwapThenPay` takes its input only by approval. After the callback it pulls exactly `amountIn` of `path[0]` from `msg.sender` with `transferFrom` and checks what arrived, as `swapExactOut` does. Tokens the callee sends straight to the vault are not a payment: like any token sent to the vault, they belong to nobody. A callee that only transfers, with no approval, reverts `TransferFromFailed()`; one that transfers and also approves pays twice.
- **Not supported:** rebasing and reflection tokens, and tokens that charge the sender on top of the amount. The ledger never syncs with the real balance, so these break the solvency rule `balanceOf(vault) >= Σ balances + Σ reserves`.
- **WETH is trusted:** `depositETH` credits `msg.value` without measuring any balance. The WETH address is fixed when the vault is deployed or built (see [The vault](#the-vault)) and `depositETH` only calls `deposit()` on it and nothing calls `withdraw()` (everywhere else WETH is an ordinary token); a WETH that does not credit what it receives would break the solvency rule.
- **`balanceOf` must succeed:** a failed or short `balanceOf` reverts the pull instead of reading as zero.
- **Nothing received:** a wallet `addLiquidity` that delivers nothing of a token (a zero amount with zero minimums, or an amount a transfer fee takes whole) reverts `InsufficientInputAmount`, while `addLiquidityInternal` with a zero amount and zero minimums reverts `InsufficientLiquidityMinted`.
- **Receivers:** `transfer`/`transferFrom` to `address(0)` or the vault revert, and so do `swapExactIn`, `swapFromInternal`, `swapExactOut`, `swapExactOutFromInternal` and `flashSwapThenPay` with `to` set to the vault.

## Without a router

Nothing that `UniswapV2Router02` does needs a separate contract here: the vault takes the path itself, and what is left is on the wallet side. Aggregators and bots call the vault directly. This is how each Router02 function maps (the vault takes both tokens of a pool sorted, `token0 < token1`, and sends shares and tokens to `msg.sender`, so there is no `to` in the liquidity functions and the frontend does the sorting Router02 does on-chain):

| Router02 | With the vault |
|---|---|
| `swapExactTokensForTokens`, `swapExactTokensForTokensSupportingFeeOnTransferTokens` | `swapExactIn(path, amountIn, amountOutMin, to, deadline)`, or `swapInternal`, `swapToInternal` and `swapFromInternal` when the input or the output stays in the vault. One function covers both Router02 variants: the input side accepts fee-on-transfer tokens, and `amountOutMin` bounds what the vault sends, not what `to` receives (see [Token support](#token-support)). |
| `swapTokensForExactTokens` | `swapExactOut(path, amountOut, amountInMax, to, deadline)`, or `swapExactOutInternal`, `swapExactOutToInternal` and `swapExactOutFromInternal`. They return the `amountIn` charged. Its input does not take fee-on-transfer tokens. |
| `addLiquidity`, `removeLiquidity` | The same names, with the tokens sorted and a deadline: `addLiquidity` and `removeLiquidity` use the wallet, `addLiquidityInternal` and `removeLiquidityInternal` the internal balance. |
| `removeLiquidityWithPermit` and the other `*WithPermit` functions | Not needed: the shares are in the ledger of the caller and `removeLiquidity` burns them without an approval, so there is no LP token to approve or sign for. |
| `swapExactETHForTokens`, `swapExactETHForTokensSupportingFeeOnTransferTokens`, `swapETHForExactTokens`, `addLiquidityETH` | `depositETH{value}()`, then the internal function you need (`swapFromInternal`, `swapExactOutFromInternal`, `swapInternal`, `addLiquidityInternal`, with WETH as one of the tokens). `addLiquidityInternal` takes both tokens from the internal balance, so for `addLiquidityETH` the other token must be there too: `deposit(token, amount)` first. `depositETH` credits exactly `msg.value`; what the swap or the liquidity does not spend stays in the internal WETH balance, where Router02 would refund ETH. |
| `swapExactTokensForETH`, `swapTokensForExactETH`, `removeLiquidityETH` and their fee-on-transfer variants | End the swap or the removal in the wallet (`swapExactIn` or `swapExactOut` with a path that ends in WETH and `to` = the wallet, or `removeLiquidity` on a pool with WETH, which sends both tokens to the wallet), then `WETH.withdraw(amount)` to turn the WETH into ETH. That is one call shorter and cheaper than ending in the internal balance (`swapToInternal`, `swapExactOutToInternal` or `removeLiquidityInternal`, then `withdraw(WETH, amount)`), which suits users who keep balances in the vault; `removeLiquidityInternal` also leaves the other token in the internal balance, where Router02 would send it to `to`. |
| A flash swap: `UniswapV2Pair.swap` with non-empty `data`, and the `uniswapV2Call` callback (pair functions, not Router02's) | `flashSwapThenPay(path, amountOut, amountInMax, to, data, deadline)` and the callback `huffSwapFlashCallback(amountIn, data)` of `IHuffSwapFlashCallee`. The vault quotes the whole path as an exact-output swap and tells the callback the `amountIn` it will charge; after the callback it pulls exactly that amount of `path[0]` by approval, where a pair checks its balances against its invariant after `uniswapV2Call`. So the callee repays in `path[0]` alone, where a pair takes either of its tokens, and a transfer to the vault does not count as repayment. There is no `uniswapV2Call` adapter. |
| `quote`, `getAmountOut`, `getAmountIn`, `getAmountsOut`, `getAmountsIn` | Off-chain, from the reserves in `pools(poolId(token0, token1))` with the V2 formulas (`amountOut = amountIn * 997 * reserveOut / (reserveIn * 1000 + amountIn * 997)`, `amountIn = reserveIn * amountOut * 1000 / ((reserveOut - amountOut) * 997) + 1`, and `quote`: `amountB = amountA * reserveB / reserveA`), or with an `eth_call` of the swap itself. A multi-hop exact-output quote walks the path from the last pool to the first with each pool as the hop after it left it; that matches `getAmountsIn` unless the path repeats a pool. |

The rest of Router02: `WETH()` maps to the vault's own `WETH()`; `factory()` has no counterpart (pools are keyed by `poolId(token0, token1)`); `receive()` has none (ETH enters only through `depositETH`).

ETH works in two steps because the vault takes it only through `depositETH` and gives it back only as WETH. A wallet that batches calls (EIP-5792) can send `depositETH` and the internal calls that follow as one batch, atomically when the wallet supports it; if they run as separate transactions and a later one fails, the ETH stays in the internal WETH balance. The vault has no multicall of its own.

## Build

You need:

- [Foundry](https://getfoundry.sh) (`forge`, `cast`). The figures above come from forge 1.10.1, the version CI installs.
- Huff Neo's `hnc` 1.7.1 on your `PATH`, from its [v1.7.1 release](https://github.com/cakevm/huff-neo/releases/tag/v1.7.1). The tests compile `src/Vault.huff` with it through `ffi` (`test/Deploy.sol`), so `forge test` needs it.
- [BALLS](https://github.com/eugenioclrc/balls) 0.0.5, only to regenerate the `.huff` files from the `.balls` sources: `build.sh` stops unless `balls --version` prints `balls 0.0.5`. The committed `.huff` files are BALLS 0.0.5 output, and `FORCE=1 ./build.sh` regenerates them byte for byte.
  ```bash
  cargo install --locked --git https://github.com/eugenioclrc/balls --tag v0.0.5
  ```

```bash
git clone --recursive https://github.com/eugenioclrc/huffswap-v2-contracts.git
cd huffswap-v2-contracts
forge build
```

To regenerate the Huff files after editing a `.balls` source or `template.huff`:

```bash
./build.sh          # reruns BALLS only for sources that changed
FORCE=1 ./build.sh  # rebuilds everything
```

`build.sh` compiles the `.balls` sources of the vault and of the libraries it includes with `balls -d`, assembles `src/vault/huff/main.huff`, compiles `src/Vault.huff` with `hnc`, and checks the dispatcher's selector hash for collisions and missing entries.

## Testing

```bash
forge test
```

With forge 1.10.1 and the default profile, this runs 491 tests in 36 suites. Every vault suite runs on both implementations: on the Solidity vault, and on the BALLS/Huff vault through a `*Huff` subclass that overrides `_deployVault()`.

- **Unit tests:** `test/vault/Ledger.t.sol`, `Liquidity.t.sol`, `Swap.t.sol` and `FlashSwap.t.sol`, and the examples' tests in `test/examples/`.
- **Solidity against BALLS/Huff:** `test/vault/Huff*.t.sol` makes the same call on both vaults and compares the outcomes byte for byte (see [Two implementations](#two-implementations)). One of these tests is fuzzed: `HuffDispatchTest` sends random arguments under random unknown selectors, and both vaults must revert with empty data.
- **Invariant tests** (stateful fuzzing). forge runs the invariants of a contract as one campaign and checks all of them after every call. The sizes below are the ones forge prints.
  - `test/invariant/VaultDifferential.t.sol` runs one vault pool and a `UniswapV2Pair` side by side (the official build, with no protocol fee) under random liquidity changes, swaps in all eight variants (exact input and exact output; not `flashSwapThenPay`, whose hops are the exact-output ones), deposits, withdrawals, transfers, donations and time jumps. After every call it checks that both hold the same state, that the vault is solvent and that the shares add up to the supply. `VaultDifferentialTest` (Solidity vault) makes 32 runs of 100 calls, 3,200 calls. `VaultDifferentialTestHuff` (BALLS/Huff vault) runs forge's defaults, 256 runs of 500 calls, 128,000 calls, because a subclass does not inherit the `forge-config` comments that set the smaller size.
  - `test/invariant/VaultEquivalence.t.sol` applies the same random action to both vaults (the ledger functions, `depositETH`, liquidity, all eight swaps and `flashSwapThenPay`, on four tokens: a hook token, a plain one, WETH and a fee-on-transfer one) and compares results, logs, every view and solvency: 32 runs of 100 calls, 3,200 calls. The hook token is off at the start of each run, and one `setHook` draw in eight turns it off. While it is armed, each time a vault moves it, it first calls back into that vault with a scripted call: `transfer`, `transferFrom`, `approve` or `setOperator`, which run without the lock and must do the same in both vaults, or a function that keeps the lock (`flashSwapThenPay` among them), which must revert `Reentrancy()`. `flashSwapThenPay` comes from a contract actor shared by both vaults, armed before both calls with one script for its callback: pay by approval, underpay, pay by transfer alone, transfer and approve (the second payment is counted as a donation), call a function that keeps the lock (the callee passes its `Reentrancy()` on), call the four ledger functions, or revert with custom data, a string, empty data or a panic. With `-vv`, `afterInvariant` prints campaign totals: each action's successes and reverts, the hook's calls by kind and outcome, each flash script's successes and reverts, and how often a hook call moved the caller's balance of the id the action moves.
- **Gas bench:** `test/vault/Vault.gas.t.sol` and `VaultGasTestHuff` (see [Gas](#gas)).
- **The forge tests of the halmos harness** (`test/halmos/equiv/`, 35 tests): `VaultBytecode.t.sol` fails when the bytecode the harness checks no longer matches `src/Vault.huff`, `VaultEquivConcrete.t.sol` runs the harness's step on concrete states, and `RemoveLemmasFuzz.t.sol` and `AddWalletLemmasFuzz.t.sol` fuzz the arithmetic facts some halmos checks assume. forge does not run the halmos checks themselves (see [Formal verification](#formal-verification)).

The CI workflow (`.github/workflows/test.yml`) installs forge 1.10.1 and `hnc` 1.7.1 (checking its sha256), and runs `forge build --sizes` and `forge test` with the `ci` profile, which has the default settings, on every push and pull request.

### Long campaign: the `deep` profile

```bash
FOUNDRY_PROFILE=deep forge test
```

This runs each fuzz test 20,000 times and each invariant contract for 2,000 runs of 200 calls, 400,000 calls, `VaultDifferentialTestHuff` included; everything else is the default profile. The invariants that set their size in `forge-config` comments repeat these values in `deep.*` lines, because forge applies a `default.*` comment under every profile that has no comment of its own.

The campaign ran on commit `8bf059a` (forge 1.10.1): 377 tests passed in 27 suites, in 701 s. `VaultDifferentialTest`, `VaultDifferentialTestHuff` and `VaultEquivalence` each made 2,000 runs of 200 calls, 400,000 calls. In `VaultEquivalence` the hook token called back into each vault 61,919 times from inside its pulls and pushes, with the same outcome in both vaults every time: `transfer`, `transferFrom`, `approve` and `setOperator` succeeded 33,380 times, and all 9,021 calls to a function that keeps the lock reverted `Reentrancy()`. In 2,384 of those callbacks the hook moved the caller's balance of the id the outer call was moving. The log of the run is not published. That run predates `flashSwapThenPay`: the `deep` campaign has not yet run with the flash actor, which so far has run only at the default size above (32 runs of 100 calls).

## Formal verification

`test/halmos/equiv/` holds a [halmos](https://github.com/a16z/halmos) 0.3.3 harness for a symbolic proof that the BALLS/Huff vault behaves like the Solidity vault. Each `check_` function covers one step of one function: from any state in which both vaults hold the same balances, allowances, operators, supplies and pools over a fixed set of addresses, ids and pools, and in which the invariants the Huff code relies on hold, the same call on both vaults must give the same success flag, the same return or revert bytes and the same token movements, and leave both vaults in the same state again. Logs are not compared, because halmos 0.3.3 cannot record them. The tests compare them. The harness checks a pinned copy of the Huff bytecode (`VaultBytecode.sol`, 19,182 bytes of initcode: the 19,172-byte runtime plus a 10-byte constructor), and `VaultBytecode.t.sol` fails when it no longer matches `src/Vault.huff`. The harness does not cover the functions added after it was written: `swapExactOut`, `swapExactOutInternal`, `swapExactOutToInternal`, `swapExactOutFromInternal`, `depositETH`, `WETH()` and `flashSwapThenPay` have no `check_` function, although the pinned bytecode includes them. The tests cover them (see [Two implementations](#two-implementations)). Its dispatch checks (`dispatch.t.sol`) still describe the earlier dispatcher, with 23 functions and a 32-entry table, so they fail on this bytecode until they are rewritten. The [harness README](test/halmos/equiv/README.md) states the claim, its assumptions and how to write a check.

**Status: not run on this bytecode.** The harness has 281 `check_` functions and two mutation checks (`mut_*`) that must fail. It was written and partly run in huffswap-v2-core, against older bytecode (commit [`a03f141`](https://github.com/eugenioclrc/huffswap-v2-core/commit/a03f141) on `feat/vault-huff`: 12,869 bytes of initcode, before the last changes to the Huff vault) and a Solidity reference compiled without the optimizer. Those partial runs gave 57 PASS, 3 FAIL and 6 ERROR in total:

- two of the FAILs are the mutation checks, which must fail;
- the third is a counterexample in `check_equiv_views_longCalldata` that has not been adjudicated yet (details in the harness README);
- three of the ERRORs are in the dispatch `pathDecode` checks.

Until the harness runs clean on this bytecode, the equivalence rests on the tests.

**Running it.** halmos and its solvers can use many gigabytes of memory and disk, and one check can run for hours. The harness comes with a runner that caps them on a remote Linux host:

```bash
export FV_HOST='<[user@]host>'   # the host's ssh destination; there is no default
test/halmos/equiv/run-remote.sh start <name> <timeout-s> '<contract-regex>' '<function-regex>'
```

`run-remote.sh` copies the repository to the host and starts `test/halmos/equiv/halmos-run.sh` there; it passes halmos `--storage-layout=generic --loop 100000 --solver-timeout-assertion 120s --solver-max-memory 3000 --solver-threads 2` before your own flags (keep `--loop` high, see the harness README). The runner runs at most three halmos processes at once, gives each a 16 GB memory cap without swap, keeps temporary files on disk, kills a run at its timeout, and refuses to start with less than 40 GB of free disk or 20 GB of available memory. You can also run halmos locally (the harness README has the commands); without the runner, nothing caps its memory or disk use.

## Layout

```
src/
  vault/HuffSwapVault.sol  Solidity vault: pools, liquidity, swaps
  vault/VaultLedger.sol    its ERC-6909 ledger: balances, allowances, operators, deposit, withdraw, the lock
  Vault.huff               BALLS/Huff vault: entry point and selector dispatcher
  vault/huff/              BALLS/Huff vault: the .balls sources, the .huff files generated from them,
                           template.huff (storage layout, invariants, hand-written macros), main.huff (assembled)
  libraries/               Huff macros the port includes: Errors, ReentrancyGuard, SafeMath and SafeERC20
                           (the last two generated from .balls)
  interfaces/              IHuffSwapFlashCallee (the flash swap callback, for integrators) and the interfaces the tests
                           use (ILPToken is the pair interface used for UniswapV2Pair)
  examples/                example integrations: VaultOracleLibrary, ExampleVaultTwap (a fixed-window TWAP),
                           FlashCalleeBase (a base for flash swap callees) and ExampleFlashLiquidator (a
                           liquidation paid by a flash swap, built on FlashCalleeBase)
test/
  vault/                   unit tests (Ledger, Liquidity, Swap, FlashSwap), Solidity vs BALLS/Huff tests (Huff*.t.sol),
                           the gas bench (Vault.gas.t.sol), mock tokens (mocks.sol)
  examples/                the example TWAP, the flash callee base and the example flash liquidator, on both vaults
  invariant/               VaultDifferential (a vault pool against UniswapV2Pair),
                           VaultEquivalence (Solidity vault against BALLS/Huff vault)
  halmos/equiv/            halmos harness for the equivalence (not run on this bytecode), its forge tests,
                           and the scripts that run it on a remote host
  artifacts/               Uniswap V2 build artifacts: UniswapV2Pair, UniswapV2Factory, UniswapV2Router02
                           (GPL-3.0-or-later, see artifacts/NOTICE)
  Deploy.sol               compiles src/Vault.huff with hnc (ffi) and deploys it
build.sh                   regenerates the .huff files from BALLS and checks the dispatcher
foundry.toml               compiler settings and the profiles: default, ci, ir (via-IR), deep (long campaign)
```

## Security

Not audited. The checks so far are the tests in this repository: unit tests, differential fuzzing against `UniswapV2Pair`, and the equivalence tests between the two implementations. The halmos harness for the equivalence has not been run on this bytecode (see [Formal verification](#formal-verification)), and the BALLS/Huff vault is experimental.

## License

This repository's code is MIT, see [LICENSE](LICENSE). The Uniswap V2 build artifacts in `test/artifacts/`, which only the tests use, are GPL-3.0-or-later: [test/artifacts/NOTICE](test/artifacts/NOTICE) gives their source and [test/artifacts/LICENSE-GPL-3.0](test/artifacts/LICENSE-GPL-3.0) the license text. The submodules in `lib/` keep their own licenses: forge-std is MIT or Apache-2.0, solady is MIT, and halmos-cheatcodes, which only the halmos harness imports (`test/halmos/equiv/VaultEquivBase.sol`), is AGPL-3.0.

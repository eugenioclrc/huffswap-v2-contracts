# HuffSwap V2 Contracts

The HuffSwap vault: Uniswap V2 pools inside one singleton contract, with ERC-6909 internal balances. The Solidity contract is the main implementation; a port written in BALLS/Huff is experimental. Neither has been audited.

- [The vault](#the-vault)
- [Provenance](#provenance)
- [Two implementations](#two-implementations)
- [Gas](#gas)
- [Token support](#token-support)
- [Build](#build)
- [Testing](#testing)
- [Formal verification](#formal-verification)
- [Layout](#layout)
- [Security](#security)
- [License](#license)

## The vault

One contract holds every token. Each pool is a storage record in it instead of a pair contract, and users can keep balances in it:

- **Ledger:** ERC-6909 (`balanceOf(owner, id)`, `allowance`, `isOperator`, `transfer`, `transferFrom`, `approve`, `setOperator`). A token's id is `uint256(uint160(token))`. LP shares live in the same ledger with `id = uint256(poolId)`, and `totalSupply(id)` counts them.
- **Pools:** Uniswap V2 math (0.3% fee, `MINIMUM_LIQUIDITY`, uint112 reserves, TWAP accumulators). A pool takes one packed slot (both reserves and the time of its last update) plus two slots for the TWAP accumulators. `poolId(token0, token1)` is `keccak256(abi.encode(token0, token1))` with `token0 < token1`, and the first liquidity added to a pair creates its pool. There is no protocol fee, no flash swap and no `skim`/`sync`: tokens sent straight to the vault belong to nobody.
- **Wallet and internal variants:** every action can use the caller's wallet or its internal balance, and swaps can also mix the two. `deposit`/`withdraw` move tokens between a wallet and the ledger, and are optional. LP shares always live in the ledger.
  - Swaps, exact input along a path of tokens, with `amountOutMin` and a deadline: `swapExactIn` (wallet to wallet), `swapInternal` (internal to internal), `swapToInternal` (pulls the input, credits the output to the internal balance) and `swapFromInternal` (debits the internal balance, sends the output to `to`).
  - Liquidity, with router-style optimal amounts, mins and a deadline: `addLiquidity` / `removeLiquidity` use the caller's wallet (tokens pulled and sent); `addLiquidityInternal` / `removeLiquidityInternal` use the internal balance. All four take the two tokens sorted (`token0 < token1`, as in `poolId`, and `token0` not zero) and revert `UnsortedTokens` otherwise: Router02 sorts `tokenA` and `tokenB` itself, while the vault leaves the sorting to the caller.
- **Events:** `Transfer` (ERC-6909) only for `deposit`, `withdraw`, `transfer`, `transferFrom`, LP share mints and burns, and the unpaired rest a wallet `addLiquidity` credits (see [Token support](#token-support)). Balance moves between a user and a pool (add, remove, swap) are carried by `Mint`, `Burn` and `Swap` instead. That saves two `Transfer` logs per `swapInternal` (the input debited from the caller's internal balance and the output credited to it), one per `swapToInternal` (the output credited) and one per `swapFromInternal` (the input debited); `swapExactIn` moves no internal balance, so it has none to save. `addLiquidityInternal` and `removeLiquidityInternal` save two each (the two token balances). An indexer must read `Mint`, `Burn` and `Swap` too.
- **Reentrancy:** every function that writes takes a lock in transient storage, except the four that only touch the ledger (`transfer`, `transferFrom`, `approve`, `setOperator`): they make no external call and touch neither pools nor `totalSupply`, so running one from a token hook during a locked call is harmless. The pool functions with no external call (`addLiquidityInternal`, `removeLiquidityInternal`, `swapInternal`) keep the check: one of them inside a wallet `addLiquidity`'s pull would change the reserves that call has already read.

## Provenance

The vault was designed and built in [huffswap-v2-core](https://github.com/eugenioclrc/huffswap-v2-core), after the Uniswap V2 pair in Huff/BALLS that repository holds; its tag [`pre-vault`](https://github.com/eugenioclrc/huffswap-v2-core/tree/pre-vault) marks where the vault work starts, its branch [`feat/vault`](https://github.com/eugenioclrc/huffswap-v2-core/tree/feat/vault) holds the Solidity vault, and [`feat/vault-huff`](https://github.com/eugenioclrc/huffswap-v2-core/tree/feat/vault-huff) adds the BALLS/Huff port. This repository starts from `feat/vault-huff` at commit [`88ec5bf`](https://github.com/eugenioclrc/huffswap-v2-core/commit/88ec5bf): the vault moved here on its own, without the pair, its factory or their tests. The pool math is Uniswap V2's, and so is the `UniswapV2Pair` the tests compare against.

## Two implementations

**Solidity, the main implementation:** `src/vault/HuffSwapVault.sol` (pools, liquidity, swaps) and `src/vault/VaultLedger.sol` (the ledger, `deposit`, `withdraw`, the lock).

**BALLS/Huff, experimental:** `src/Vault.huff` is the entry point (the dispatcher) and `src/vault/huff/` holds the rest. The logic is written in [BALLS](https://github.com/eugenioclrc/balls) (`*.balls`), an experimental compiler for Huff authors: you write EVM operations on named values, and BALLS orders them and inserts the `DUP`, `SWAP` and `POP` instructions. `./build.sh` compiles each source to the `.huff` next to it and assembles them, with the hand-written macros of `template.huff` (branches, checks, the hop loop), into `main.huff`, which [Huff Neo](https://github.com/cakevm/huff-neo) (`hnc`) compiles. Don't edit the generated files.

For every real pool and account, the port has the same ABI, events (topics and data), errors, return data and revert data as the Solidity contract (the exception, ids that are not pools, is under Storage layout below). The tests check this byte for byte; it is not proven:

- Every vault suite (ledger, liquidity, swaps, the differential against `UniswapV2Pair`, the gas bench) runs on both implementations through a `_deployVault()` seam; its `*Huff` subclass deploys `src/Vault.huff`.
- `test/vault/Huff*.t.sol` sends the same call to both vaults and compares success, return or revert data and the vault's logs, including malformed calldata, dirty addresses, ETH sent to a nonpayable function, panics, static calls and reentrancy.
- `test/invariant/VaultEquivalence.t.sol` applies the same random actions to both and compares results, logs and every view after each step: 32 runs of 100 calls, 3,200 calls, with all its invariants checked after every call (see [Testing](#testing)).

A halmos harness for a symbolic proof of the equivalence is in `test/halmos/equiv/`; it has not been run on this bytecode (see [Formal verification](#formal-verification)).

**Storage layout.** The port's storage is not the Solidity contract's. A pool lives at slot `poolId`, its price accumulators at `poolId + 1` and `poolId + 2`, and its LP supply at `poolId + 3`. Balances, allowances and operators are keccak slots with a tag in the first word (see the header of `template.huff`). Using `poolId` as the slot saves a keccak per hop, but `pools`, `oracles` and `totalSupply` read those raw slots: for an id that is not a pool they can return a word of another kind (someone's balance, for example) where the Solidity vault returns 0. For any real token pair, created or not, `pools(poolId(a, b))`, `oracles(poolId(a, b))` and `totalSupply(poolId(a, b))` are exact, so `totalSupply(poolId(token0, token1)) == 0` is a valid "no pool yet" test; don't pass ids from anywhere else. No function that writes uses a caller-supplied id as a raw storage slot.

## Gas

Every figure comes from the gas bench, run in this repository with forge 1.10.1: `test/vault/Vault.gas.t.sol` (`VaultGasTest`, the Solidity vault) and `VaultGasTestHuff` in `test/vault/HuffSwap.t.sol` (the same bench on the BALLS/Huff vault). Compiler settings:

- Solidity vault, the bench contracts and the mock tokens (forge-std's `MockERC20`): solc 0.8.25, the version the pragmas pin (`pragma solidity 0.8.25` in the vault and the bench); the optimizer (on, 1,000,000 runs) and the EVM version (`cancun`) come from `foundry.toml`. The via-IR figures use its `ir` profile: the same settings plus `via_ir = true`.
- BALLS/Huff vault: `hnc -e cancun` (Huff Neo 1.7.1) on the `.huff` files generated by BALLS 0.0.4 with `-d` (its Dijkstra scheduler), as `build.sh` runs it.
- Uniswap V2: the official build artifacts published on npm. `UniswapV2Factory` and `UniswapV2Pair` from `@uniswap/v2-core` 1.0.1 (solc 0.5.16, optimizer on, 999,999 runs); `UniswapV2Router02` from `@uniswap/v2-periphery` 1.1.0-beta.0 (solc 0.6.6; the artifact does not record the optimizer settings), deployed with solady's `WETH`. Their runtime code is the code deployed on Ethereum mainnet, checked with `cast code` on 2026-12-02: byte for byte for `UniswapV2Factory` (`0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f`) and `UniswapV2Pair` (the factory's first pair, `0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc`), and for `UniswapV2Router02` (`0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D`) once its two immutables, the factory and WETH addresses, are filled in.

### Against Uniswap V2

```bash
forge test --mt "test_gasComparison|test_gasMixedSwaps" -vv
```

The same bot (`VaultBot`, a contract) makes every call, in four arms:

1. **Uniswap V2 core:** the cheapest way to use the pairs, the one MEV bots use. The bot pushes the input token to the first pair and calls `swap` on each pair with amounts computed off-chain; computing them is not measured.
2. **Uniswap V2 + Router02:** the bot, with its approvals to the router already set, calls `swapExactTokensForTokens`, `addLiquidity` and `removeLiquidity`. Everything the router does on-chain is measured (quotes from `getReserves`, the pair addresses, the `transferFrom`s), and so is decoding the amounts it returns; the approvals are not.
3. **HuffSwap vault (Solidity):** the bot calls the vault, with its approvals set and, for the internal variants, balances deposited before.
4. **HuffSwap vault (BALLS/Huff):** the same calls on the port.

How each figure is taken:

- The pairs come from `UniswapV2Factory.createPair`, at the addresses Router02 derives from its `INIT_CODE_HASH`. The factory's `feeTo` is never set, so Uniswap V2 takes no protocol fee, like the vault. `setUp` gives the pairs and the vault pools the same history, then asserts that both hold the same reserves and LP supply and that the bot has the same A/B position in both. The pools hold about 1,000 tokens a side. A swap puts in 1 token, and every arm must return the same amount out; `addLiquidity` offers 1 token of each; `removeLiquidity` burns a quarter of the bot's A/B position.
- The bot is in a steady state: it already holds every token in its wallet and in the vault, its LP tokens and shares, and maximum approvals to the router and the vault, so no row writes one of its balances or allowances for the first time.
- A figure is `gasleft()` around the call inside the bot, so every arm includes the bot's call overhead (ABI encoding, the `CALL`, decoding what it returns), and none includes the 21,000 base cost or the calldata.
- Every row replays the same snapshot, 12 seconds after the pools' last update, so it starts cold (first access to every contract and slot in the transaction) and pays the TWAP write.
- Uniswap V2 gets part of its gas refunded at the end of the transaction, shown in parentheses: 2,800 for each pair called (its reentrancy lock goes back to its original value), and 19,900 more in `removeLiquidity` (the pair's own LP balance goes back to zero). `gasleft()` doesn't see refunds, so the V2 figures are before them: the transaction pays the figure minus the refund. The vault locks with transient storage and gets no refund.

A dash (—) marks a cell with no figure: Uniswap V2 has no internal balances, `deposit` or `withdraw`, and its core arm only swaps (this bench adds and removes V2 liquidity through Router02 only).

| Action | Uniswap V2 core | Uniswap V2 + Router02 | HuffSwap vault (Solidity) | HuffSwap vault (BALLS/Huff) |
|---|---:|---:|---:|---:|
| Swap, 1 hop, wallet to wallet (vault: `swapExactIn`) | 69,316 (refund 2,800) | 82,204 (refund 2,800) | 62,768 | 59,000 |
| Swap, 1 hop, internal balances (`swapInternal`) | — | — | 38,027 | 33,955 |
| Swap, 1 hop, wallet in, internal out (`swapToInternal`) | — | — | 52,287 | 48,493 |
| Swap, 1 hop, internal in, wallet out (`swapFromInternal`) | — | — | 48,419 | 44,643 |
| Swap, 2 hops, wallet to wallet (vault: `swapExactIn`) | 122,832 (refund 5,600) | 140,153 (refund 5,600) | 85,038 | 78,912 |
| Swap, 2 hops, internal balances (`swapInternal`) | — | — | 60,297 | 53,867 |
| Swap, 2 hops, wallet in, internal out (`swapToInternal`) | — | — | 74,557 | 68,405 |
| Swap, 2 hops, internal in, wallet out (`swapFromInternal`) | — | — | 70,689 | 64,555 |
| Add liquidity, from the wallet (`addLiquidity`) | — | 103,403 (refund 2,800) | 78,696 | 75,165 |
| Add liquidity, from internal balances (`addLiquidityInternal`) | — | — | 49,849 | 46,265 |
| Remove liquidity, to the wallet (`removeLiquidity`) | — | 123,396 (refund 22,700) | 69,500 | 66,973 |
| Remove liquidity, to internal balances (`removeLiquidityInternal`) | — | — | 48,864 | 45,991 |
| `deposit` | — | — | 31,197 | 30,411 |
| `withdraw` | — | — | 27,123 | 26,464 |

**In short** (default build, Uniswap V2 net of its refunds; each range runs from the Solidity vault, at the low end, to the BALLS/Huff vault):

- A swap through the vault costs 5.6% to 11.3% less than V2 core for one hop wallet to wallet, 27.5% to 32.7% less for two hops, and 42.8% to 54.1% less from internal balances.
- Liquidity from the wallet costs 21.8% to 33.5% less than through Router02, and the BALLS/Huff vault costs less than the Solidity vault in every row.

In detail (each pair of figures is Solidity / BALLS/Huff, and Uniswap V2 is taken net of its refund):

- **Wallet to wallet, the vault costs less, with no deposit.** One hop costs 62,768 / 59,000 gas, against 66,516 on V2 core and 79,404 through Router02: 5.6% / 11.3% less than core, 21.0% / 25.7% less than Router02.
- **Extra hops are cheap.** The second hop adds 22,270 / 19,912 gas, against 50,716 on V2 core: between pools the tokens stay in the vault, with no token transfer and no call to another pair. Two hops cost 85,038 / 78,912, against 117,232 on core (27.5% / 32.7% less).
- **Internal balances save the most.** `swapInternal` costs 38,027 / 33,955 for one hop (42.8% / 49.0% less than core) and 60,297 / 53,867 for two (48.6% / 54.1% less). It spends a balance deposited before: in this bench a `deposit` costs 31,197 / 30,411 and a `withdraw` 27,123 / 26,464. An internal swap saves 24,741 / 25,045 against `swapExactIn`, so for a balance that already exists, as in this bench, the deposit and the withdraw are paid back from the third swap on; a first deposit into an empty balance costs more. Internal balances suit traders who keep funds in the vault, such as arbitrage bots.
- **Liquidity.** From the wallet, `addLiquidity` costs 78,696 / 75,165 against 100,603 through Router02 (21.8% / 25.3% less), and `removeLiquidity` 69,500 / 66,973 against 100,696 (31.0% / 33.5% less).

<details>
<summary>The same table, via-IR build</summary>

`FOUNDRY_PROFILE=ir forge test --mp 'test/vault/{Vault.gas,HuffSwap}.t.sol' --mt "test_gasComparison|test_gasMixedSwaps" -vv`. This build compiles the bot and the mock tokens with via-IR too, so the Uniswap V2 and BALLS/Huff figures change as well: compare within this table, not with the one above. Dashes as above.

| Action | Uniswap V2 core | Uniswap V2 + Router02 | HuffSwap vault (Solidity) | HuffSwap vault (BALLS/Huff) |
|---|---:|---:|---:|---:|
| Swap, 1 hop, wallet to wallet (vault: `swapExactIn`) | 68,773 (refund 2,800) | 81,465 (refund 2,800) | 61,091 | 58,310 |
| Swap, 1 hop, internal balances (`swapInternal`) | — | — | 36,819 | 33,851 |
| Swap, 1 hop, wallet in, internal out (`swapToInternal`) | — | — | 50,509 | 47,977 |
| Swap, 1 hop, internal in, wallet out (`swapFromInternal`) | — | — | 47,262 | 44,386 |
| Swap, 2 hops, wallet to wallet (vault: `swapExactIn`) | 121,849 (refund 5,600) | 139,163 (refund 5,600) | 82,717 | 78,199 |
| Swap, 2 hops, internal balances (`swapInternal`) | — | — | 58,445 | 53,740 |
| Swap, 2 hops, wallet in, internal out (`swapToInternal`) | — | — | 72,135 | 67,866 |
| Swap, 2 hops, internal in, wallet out (`swapFromInternal`) | — | — | 68,888 | 64,275 |
| Add liquidity, from the wallet (`addLiquidity`) | — | 102,626 (refund 2,800) | 77,086 | 74,399 |
| Add liquidity, from internal balances (`addLiquidityInternal`) | — | — | 49,216 | 46,345 |
| Remove liquidity, to the wallet (`removeLiquidity`) | — | 122,995 (refund 22,700) | 68,605 | 66,640 |
| Remove liquidity, to internal balances (`removeLiquidityInternal`) | — | — | 48,204 | 46,081 |
| `deposit` | — | — | 30,549 | 30,049 |
| `withdraw` | — | — | 27,146 | 26,369 |

</details>

### Solidity and BALLS/Huff, every function

```bash
forge test --mt test_gasEveryFunction -vv
```

It prints one row per function for each implementation (`VaultGasTest` is the Solidity vault, `VaultGasTestHuff` the BALLS/Huff one). The same bot makes every call on the same pools, and each row replays the same state from a snapshot, so every row starts cold: the vault, the tokens and every slot are touched for the first time in the transaction. Swaps and liquidity changes run 12 seconds after the pool's last update, so they pay the TWAP write, unless the row says "same block". A figure here is the `CALL` into the vault alone, made from assembly with the same calldata for both implementations, without the 21,000 base cost or calldata; the table above goes through the bot's Solidity helpers, which cost a little more (`swapExactIn`, one hop, Solidity vault, default build: 61,936 here, 62,768 above). Swaps go from token A to token B (`zeroForOne`) unless the row says otherwise; the other direction costs 10 gas more per hop in both vaults (in the BALLS/Huff vault, one jump), except in the via-IR Solidity build, where it costs 38 more per hop.

The Solidity vault is measured in two builds, both solc 0.8.25 with the optimizer at 1,000,000 runs: the default one, with the command above, and via-IR, with `FOUNDRY_PROFILE=ir forge test --mp 'test/vault/{Vault.gas,HuffSwap}.t.sol' --mt test_gasEveryFunction -vv` (`--mp` keeps the via-IR compile to the gas tests). Each run measures both vaults, and the table keeps the two runs apart: after the function name, the first four columns come from the default run and the last four from the via-IR run. Δ is the Solidity figure minus the BALLS/Huff figure of the same run, and % is that Δ over the Solidity figure.

A run also compiles the bench contracts and the mock tokens with its own settings, so the BALLS/Huff vault, whose code is the same in both runs, measures differently: in the default run, 5 gas less on the rows that don't call a token and 195 to 819 gas more on those that do. Both vaults make the same token calls, at the same cost within a run, and are measured by the same code, so a Δ doesn't include this shift, but figures from different runs don't compare. To compare the two Solidity builds, compare their Δs: the build with the smaller Δ is the cheaper one, by the difference. On `withdraw`, for example, the Solidity columns read 26,851 and 26,774, but the port saves 659 against the default build and 777 against via-IR, so the default build is the cheaper one, by 118 gas.

In short:

- **The BALLS/Huff port costs less than both Solidity builds on every function.** Against via-IR it saves 8.2% to 8.3% on `swapInternal` (10.5% to 11.3% when the pool was already updated in the same block), 1.1% to 6.8% on the other functions that write, and 1.8% to 12.5% on the views. Against the default build it saves 10.8% to 10.9% on `swapInternal` (14.2% to 15.4% in the same block), 1.7% to 8.8% on the other functions that write, and 3.3% to 10.2% on the views.
- **via-IR is the cheaper Solidity build on every function that writes except `withdraw` and `transferFrom`, and on four of the nine views.** On `withdraw`, `transferFrom`, `isOperator`, `totalSupply`, `pools`, `oracles` and `MINIMUM_LIQUIDITY` the default build is the cheaper one; against it the port saves 659 gas (2.5%) on `withdraw`, 1,422 gas (5.9%) on `transferFrom` and 97 to 417 gas (3.3% to 7.7%) on those views.
- **The BALLS/Huff runtime is larger** than both Solidity builds: 12,780 bytes, against 11,286 (default) and 9,678 (via-IR).

| Function | Solidity (default) | BALLS/Huff (default run) | Δ vs default | % | Solidity (via-IR) | BALLS/Huff (via-IR run) | Δ vs via-IR | % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `swapInternal`, 1 hop | 37,225 | 33,153 | 4,072 | 10.9% | 36,126 | 33,158 | 2,968 | 8.2% |
| `swapInternal`, 2 hops | 59,343 | 52,913 | 6,430 | 10.8% | 57,623 | 52,918 | 4,705 | 8.2% |
| `swapInternal`, 1 hop, B to A | 37,235 | 33,163 | 4,072 | 10.9% | 36,164 | 33,168 | 2,996 | 8.3% |
| `swapInternal`, 2 hops, C to A | 59,363 | 52,933 | 6,430 | 10.8% | 57,699 | 52,938 | 4,761 | 8.3% |
| `swapInternal`, 1 hop, same block (no TWAP write) | 26,872 | 23,045 | 3,827 | 14.2% | 25,746 | 23,050 | 2,696 | 10.5% |
| `swapInternal`, 2 hops, same block | 38,637 | 32,697 | 5,940 | 15.4% | 36,863 | 32,702 | 4,161 | 11.3% |
| `swapExactIn`, 1 hop | 61,936 | 58,168 | 3,768 | 6.1% | 60,342 | 57,561 | 2,781 | 4.6% |
| `swapExactIn`, 2 hops | 84,054 | 77,928 | 6,126 | 7.3% | 81,839 | 77,321 | 4,518 | 5.5% |
| `swapToInternal`, 1 hop | 51,485 | 47,691 | 3,794 | 7.4% | 49,816 | 47,284 | 2,532 | 5.1% |
| `swapToInternal`, 2 hops | 73,603 | 67,451 | 6,152 | 8.4% | 71,313 | 67,044 | 4,269 | 6.0% |
| `swapFromInternal`, 1 hop | 47,587 | 43,811 | 3,776 | 7.9% | 46,492 | 43,616 | 2,876 | 6.2% |
| `swapFromInternal`, 2 hops | 69,705 | 63,571 | 6,134 | 8.8% | 67,989 | 63,376 | 4,613 | 6.8% |
| `addLiquidity` | 78,244 | 74,713 | 3,531 | 4.5% | 76,581 | 73,894 | 2,687 | 3.5% |
| `addLiquidityInternal` | 49,407 | 45,823 | 3,584 | 7.3% | 48,699 | 45,828 | 2,871 | 5.9% |
| `removeLiquidity` | 69,092 | 66,565 | 2,527 | 3.7% | 68,135 | 66,170 | 1,965 | 2.9% |
| `removeLiquidityInternal` | 48,467 | 45,594 | 2,873 | 5.9% | 47,722 | 45,599 | 2,123 | 4.4% |
| `deposit` | 30,921 | 30,135 | 786 | 2.5% | 30,228 | 29,728 | 500 | 1.7% |
| `withdraw` | 26,851 | 26,192 | 659 | 2.5% | 26,774 | 25,997 | 777 | 2.9% |
| `transfer` | 16,316 | 15,483 | 833 | 5.1% | 16,057 | 15,488 | 569 | 3.5% |
| `transferFrom` (spends an allowance) | 24,296 | 22,874 | 1,422 | 5.9% | 24,371 | 22,879 | 1,492 | 6.1% |
| `approve` (new allowance) | 27,625 | 27,145 | 480 | 1.7% | 27,456 | 27,150 | 306 | 1.1% |
| `setOperator` (new operator) | 27,207 | 26,758 | 449 | 1.7% | 27,114 | 26,763 | 351 | 1.3% |
| Runtime bytecode (bytes) | 11,286 | 12,780 | -1,494 | -13.2% | 9,678 | 12,780 | -3,102 | -32.1% |

<details>
<summary>View functions</summary>

| Function | Solidity (default) | BALLS/Huff (default run) | Δ vs default | % | Solidity (via-IR) | BALLS/Huff (via-IR run) | Δ vs via-IR | % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `balanceOf` | 5,247 | 4,964 | 283 | 5.4% | 5,059 | 4,969 | 90 | 1.8% |
| `allowance` | 5,440 | 4,991 | 449 | 8.3% | 5,422 | 4,996 | 426 | 7.9% |
| `isOperator` | 5,387 | 4,970 | 417 | 7.7% | 5,502 | 4,975 | 527 | 9.6% |
| `totalSupply` | 5,111 | 4,885 | 226 | 4.4% | 5,339 | 4,890 | 449 | 8.4% |
| `pools` | 5,237 | 4,927 | 310 | 5.9% | 5,336 | 4,932 | 404 | 7.6% |
| `oracles` | 7,239 | 7,003 | 236 | 3.3% | 7,378 | 7,008 | 370 | 5.0% |
| `poolId` | 3,190 | 2,864 | 326 | 10.2% | 3,047 | 2,869 | 178 | 5.8% |
| `supportsInterface` | 3,049 | 2,812 | 237 | 7.8% | 2,878 | 2,817 | 61 | 2.1% |
| `MINIMUM_LIQUIDITY` | 2,848 | 2,751 | 97 | 3.4% | 3,149 | 2,756 | 393 | 12.5% |

</details>

## Token support

- **Fee-on-transfer, input side:** supported. `deposit`, `addLiquidity`, `swapExactIn` and `swapToInternal` credit what the vault actually received, and never more than the amount asked for: tokens a third party delivers during the `transferFrom` belong to nobody. With a fee-on-transfer token, `addLiquidity` pairs the received amounts, mints shares on them and credits the unpaired rest of the other token to the caller's internal balance; the mins apply to the paired amounts.
- **Fee-on-transfer, output side:** the minimums of the functions that send tokens out (`amountOutMin` in `swapExactIn` and `swapFromInternal`, `amount0Min` / `amount1Min` in `removeLiquidity`) bound what the vault sends, not what the receiver gets (same as Uniswap V2's plain router functions). Include the output token's fee in the minimum.
- **Not supported:** rebasing and reflection tokens, and tokens that charge the sender on top of the amount. The ledger never syncs with the real balance, so these break the solvency rule `balanceOf(vault) >= Σ balances + Σ reserves`.
- **`balanceOf` must succeed:** a failed or short `balanceOf` reverts the pull instead of reading as zero.
- **Nothing received:** a wallet `addLiquidity` that delivers nothing of a token (a zero amount with zero minimums, or an amount a transfer fee takes whole) reverts `InsufficientInputAmount`, while `addLiquidityInternal` with a zero amount and zero minimums reverts `InsufficientLiquidityMinted`.
- **Receivers:** `transfer`/`transferFrom` to `address(0)` or the vault revert, and so does `swapExactIn` / `swapFromInternal` with `to` set to the vault.

## Build

You need:

- [Foundry](https://getfoundry.sh) (`forge`, `cast`). The figures above come from forge 1.10.1, the version CI installs.
- Huff Neo's `hnc` 1.7.1 on your `PATH`, from its [v1.7.1 release](https://github.com/cakevm/huff-neo/releases/tag/v1.7.1). The tests compile `src/Vault.huff` with it through `ffi` (`test/Deploy.sol`), so `forge test` needs it.
- [BALLS](https://github.com/eugenioclrc/balls) 0.0.4, only to regenerate the `.huff` files from the `.balls` sources: `build.sh` stops unless `balls --version` prints `balls 0.0.4`. The committed `.huff` files are BALLS 0.0.4 output, and `FORCE=1 ./build.sh` regenerates them byte for byte.
  ```bash
  cargo install --locked --git https://github.com/eugenioclrc/balls --tag v0.0.4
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

With forge 1.10.1 and the default profile, this runs 267 tests in 24 suites. Every vault suite runs on both implementations: on the Solidity vault, and on the BALLS/Huff vault through a `*Huff` subclass that overrides `_deployVault()`.

- **Unit tests:** `test/vault/Ledger.t.sol`, `Liquidity.t.sol` and `Swap.t.sol`.
- **Solidity against BALLS/Huff:** `test/vault/Huff*.t.sol` makes the same call on both vaults and compares the outcomes byte for byte (see [Two implementations](#two-implementations)). One of these tests is fuzzed: `HuffDispatchTest` sends random arguments under random unknown selectors, and both vaults must revert with empty data.
- **Invariant tests** (stateful fuzzing). forge runs the invariants of a contract as one campaign and checks all of them after every call. The sizes below are the ones forge prints.
  - `test/invariant/VaultDifferential.t.sol` runs one vault pool and a `UniswapV2Pair` side by side (the official build, with no protocol fee) under random liquidity changes, swaps in all four variants, deposits, withdrawals, transfers, donations and time jumps. After every call it checks that both hold the same state, that the vault is solvent and that the shares add up to the supply. `VaultDifferentialTest` (Solidity vault) makes 32 runs of 100 calls, 3,200 calls. `VaultDifferentialTestHuff` (BALLS/Huff vault) runs forge's defaults, 256 runs of 500 calls, 128,000 calls, because a subclass does not inherit the `forge-config` comments that set the smaller size.
  - `test/invariant/VaultEquivalence.t.sol` applies the same random action to both vaults (the ledger functions, liquidity and all four swaps, on three plain tokens and a fee-on-transfer one) and compares results, logs, every view and solvency: 32 runs of 100 calls, 3,200 calls.
- **Gas bench:** `test/vault/Vault.gas.t.sol` and `VaultGasTestHuff` (see [Gas](#gas)).
- **The forge tests of the halmos harness** (`test/halmos/equiv/`, 35 tests): `VaultBytecode.t.sol` fails when the bytecode the harness checks no longer matches `src/Vault.huff`, `VaultEquivConcrete.t.sol` runs the harness's step on concrete states, and `RemoveLemmasFuzz.t.sol` and `AddWalletLemmasFuzz.t.sol` fuzz the arithmetic facts some halmos checks assume. forge does not run the halmos checks themselves (see [Formal verification](#formal-verification)).

The CI workflow (`.github/workflows/test.yml`) installs forge 1.10.1 and `hnc` 1.7.1 (checking its sha256), and runs `forge build --sizes` and `forge test` with the `ci` profile, which has the default settings, on every push and pull request.

### Long campaign: the `deep` profile

```bash
FOUNDRY_PROFILE=deep forge test
```

This runs each fuzz test 20,000 times and each invariant contract for 2,000 runs of 200 calls, 400,000 calls, `VaultDifferentialTestHuff` included; everything else is the default profile. The invariants that set their size in `forge-config` comments repeat these values in `deep.*` lines, because forge applies a `default.*` comment under every profile that has no comment of its own.

The campaign has not been run in this repository. An earlier campaign ran `VaultEquivalence` at this size, 2,000 runs of 200 calls, on the vault before it moved here: commit [`ac491ac`](https://github.com/eugenioclrc/huffswap-v2-core/commit/ac491ac) of huffswap-v2-core, on `feat/vault-huff`. Its Solidity sources and its Huff bytecode are this repository's before `transfer`, `transferFrom`, `approve` and `setOperator` dropped the reentrancy lock (commit `590913b`), and its Solidity vault was compiled without the optimizer. It passed, as recorded at the time; the log of that run is not published.

## Formal verification

`test/halmos/equiv/` holds a [halmos](https://github.com/a16z/halmos) 0.3.3 harness for a symbolic proof that the BALLS/Huff vault behaves like the Solidity vault. Each `check_` function covers one step of one function: from any state in which both vaults hold the same balances, allowances, operators, supplies and pools over a fixed set of addresses, ids and pools, and in which the invariants the Huff code relies on hold, the same call on both vaults must give the same success flag, the same return or revert bytes and the same token movements, and leave both vaults in the same state again. Logs are not compared, because halmos 0.3.3 cannot record them; the tests compare them. The harness checks a pinned copy of the Huff bytecode (`VaultBytecode.sol`, 12,790 bytes of initcode: the 12,780-byte runtime plus a 10-byte constructor), and `VaultBytecode.t.sol` fails when it no longer matches `src/Vault.huff`. The [harness README](test/halmos/equiv/README.md) states the claim, its assumptions and how to write a check.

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
  interfaces/              Solidity interfaces for the tests (ILPToken is the pair interface used for UniswapV2Pair)
test/
  vault/                   unit tests (Ledger, Liquidity, Swap), Solidity vs BALLS/Huff tests (Huff*.t.sol),
                           the gas bench (Vault.gas.t.sol), mock tokens (mocks.sol)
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

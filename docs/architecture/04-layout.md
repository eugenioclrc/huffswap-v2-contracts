# Storage, memory and dispatch of the Huff port

Here is how the BALLS/Huff port (a fork of Philogy's BALLS, see [03-balls-to-huff.md](03-balls-to-huff.md)) lays out its state, uses memory and routes a call to a function body, and why. It covers the port only. The Solidity contract (`src/vault/HuffSwapVault.sol` and `src/vault/VaultLedger.sol`) is the main implementation and the spec; the port is experimental. The two are tested to behave the same from outside, byte for byte, for every real pool and account (one deviation is accepted, see [The consequence for views with non-pool ids](#the-consequence-for-views-with-non-pool-ids)), but that is not proven: the halmos harness has not been run on the current bytecode, and neither implementation is audited (README: [Two implementations](../../README.md#two-implementations), [Formal verification](../../README.md#formal-verification), [Security](../../README.md#security)).

The source of truth for everything below is the header of [template.huff](../../src/vault/huff/template.huff#L1) and the dispatcher in [Vault.huff](../../src/Vault.huff#L41). The line links point at the working tree (checked after commit `e7ae7e8`).

## Storage layout

### The map

The port does not use Solidity's mapping layout. The header says so at the top of its storage section: only what the getters return matches the reference, for every real pool and account ([template.huff:54-55](../../src/vault/huff/template.huff#L54)).

| Value | Port slot ([template.huff:56-61](../../src/vault/huff/template.huff#L56)) | Reference slot (Solidity mappings, `p` = the mapping's own slot) |
|---|---|---|
| pool word (reserve0, reserve1, blockTimestampLast) | `poolId` | `keccak256(poolId ‖ p)` (`pools`) |
| price0CumulativeLast | `poolId + 1` | `keccak256(poolId ‖ p) + 0` (`oracles`) |
| price1CumulativeLast | `poolId + 2` | `keccak256(poolId ‖ p) + 1` (`oracles`) |
| totalSupply of an LP id | `LP id + 3` (LP id = `uint256(poolId)`) | `keccak256(id ‖ p)` (`totalSupply`) |
| balanceOf[owner][id] | `keccak256(owner \| BALANCE_TAG ‖ id)` | two nested keccaks |
| allowance[owner][spender][id] | `keccak256(owner \| ALLOWANCE_TAG ‖ spender ‖ id)` | three nested keccaks |
| isOperator[owner][spender] | `keccak256(owner \| OPERATOR_TAG ‖ spender)` | two nested keccaks |
| reentrancy lock (transient) | `LOCKED_SLOT` = 0 | `keccak256("huffswap.vault.lock") - 1` |

Here `poolId = keccak256(token0 ‖ token1)` with `token0 < token1` ([template.huff:43](../../src/vault/huff/template.huff#L43)), `|` is bitwise or and `‖` is concatenation of 32-byte words ([template.huff:51](../../src/vault/huff/template.huff#L51)). The reference declarations are in [VaultLedger.sol:24-30](../../src/vault/VaultLedger.sol#L24) and [HuffSwapVault.sol:42-51](../../src/vault/HuffSwapVault.sol#L42) and [HuffSwapVault.sol:69-70](../../src/vault/HuffSwapVault.sol#L69).

```mermaid
flowchart LR
    T["token0, token1<br/>(sorted, clean)"] -->|keccak256| P["poolId"]
    P -->|"slot poolId"| W["pool word<br/>reserve0, reserve1, timestamp"]
    P -->|"slot poolId + 1"| O0["price0CumulativeLast"]
    P -->|"slot poolId + 2"| O1["price1CumulativeLast"]
    P -->|"slot poolId + 3"| S["totalSupply of the LP id"]
    P -.->|"LP id = uint256(poolId)"| B["balanceOf slot<br/>keccak256(owner + BALANCE_TAG, id)"]
```

### Why the pool lives at slot `poolId`

`poolId` is already a keccak256 output, so it is already a well-spread 256-bit key. The reference reads `pools[id]`, which hashes `id` with the mapping's slot a second time. The port uses `id` itself as the slot: a hop hashes the two tokens once ([Swap.balls:133-137](../../src/vault/huff/Swap.balls#L133)) and loads the pool word with `sload(id)` ([Swap.balls:213](../../src/vault/huff/Swap.balls#L213)). README states the effect as "Using `poolId` as the slot saves a keccak per hop" ([README, Two implementations](../../README.md#two-implementations)). The oracle and supply slots follow the same idea: they sit at fixed offsets from `poolId`, much as Solidity places the fields of a struct at consecutive slots after a mapping hash. The oracle update writes `id + 1` and `id + 2` ([Swap.balls:161-168](../../src/vault/huff/Swap.balls#L161)); the mint and burn paths write `id + 3` ([Liquidity.balls:324](../../src/vault/huff/Liquidity.balls#L324), [Liquidity.balls:365](../../src/vault/huff/Liquidity.balls#L365)).

### Why the ledger slots carry tags

Each ledger entry is one keccak256 of a tagged preimage, not one keccak per mapping level ([Slots.balls:5-7](../../src/vault/huff/Slots.balls#L5)). A balance (`owner ‖ id`), an operator flag (`owner ‖ spender`) and a pool (`token0 ‖ token1`) all hash 64 bytes. Without a tag, `balanceOf[token0][uint160(token1)]` would share the slot of the pool word of `(token0, token1)`, and `balanceOf[owner][uint160(spender)]` that of `isOperator[owner][spender]` ([Slots.balls:13-17](../../src/vault/huff/Slots.balls#L13)).

The tags are `1 << 160`, `2 << 160` and `3 << 160` ([template.huff:108-110](../../src/vault/huff/template.huff#L108)). They sit in bits 160..161 of the first preimage word, above any clean address, so each family's first word lies in its own range: `[0, 2^160)` for pools, `[1 << 160, 2 << 160)` for balances, `[3 << 160, 4 << 160)` for operators ([Slots.balls:17-20](../../src/vault/huff/Slots.balls#L17)). The allowance preimage is 96 bytes and cannot meet the others; its tag keeps the scheme uniform. This holds only when `owner` is a clean address, which is invariant 1 below ([Slots.balls:22-24](../../src/vault/huff/Slots.balls#L22)).

### The consequence for views with non-pool ids

`pools(id)`, `oracles(id)` and `totalSupply(id)` take a caller-supplied `bytes32` or `uint256` and read raw slots: `sload(id)`, `sload(id + 1)`, `sload(id + 2)` and `sload(id + 3)` ([Views.balls:79-108](../../src/vault/huff/Views.balls#L79)). For an id that is not a pool, they can return a word of another family where the reference returns 0. The header marks this as a deliberate simplification ([template.huff:65-66](../../src/vault/huff/template.huff#L65)):

> ponytail: pools(id) / oracles(id) / totalSupply(id) read raw slots, so for an id that is no pool they can return another family's word where the reference returns 0. No write path takes a raw id.

This is the one accepted deviation from the reference. For any real token pair, created or not, `pools(poolId(a, b))`, `oracles(poolId(a, b))` and `totalSupply(poolId(a, b))` are exact (README, [Two implementations](../../README.md#two-implementations), "Storage layout"). `totalSupply` of a token id (below `2^160`) also reads 0, as in the reference except with negligible probability (about `2^-96`): every slot the contract writes is a keccak256 output `k` or `k + 1..3`, and such a value below `2^160 + 3` has a probability of about `2^-96` ([Views.balls:73-78](../../src/vault/huff/Views.balls#L73)).

### The packed pool word

The pool word is `reserve0 | reserve1 << 112 | blockTimestampLast << 224` ([template.huff:45-46](../../src/vault/huff/template.huff#L45)), the same packing Solidity uses for `struct Pool` ([HuffSwapVault.sol:42-46](../../src/vault/HuffSwapVault.sol#L42)). One `sload` gives both reserves and the last timestamp. The port unpacks with `and(packed, MASK112)`, `and(shr(0x70, packed), MASK112)` and `shr(0xe0, packed)` ([Views.balls:92-95](../../src/vault/huff/Views.balls#L92)). It writes the word in one `sstore` with the low 32 bits of the timestamp ([Swap.balls:175](../../src/vault/huff/Swap.balls#L175)). The fields do not overlap because every new reserve is checked against `type(uint112).max` first (invariant 5).

## Invariants the unchecked code relies on

The header lists five invariants. The port's files cite them by number wherever an unchecked operation or a skipped check depends on one ([template.huff:71-87](../../src/vault/huff/template.huff#L71)). Each follows with the justification the header gives.

1. **Clean addresses** ([template.huff:72-73](../../src/vault/huff/template.huff#L72)). Every address that reaches a hash, a slot or the ledger has none of bits 160..255 set. Why it holds: the decoders check the fixed arguments with `REVERT_EMPTY_IF`, and `LOAD_ADDRESS` and `FIRST_HOP_CHECKS` check the path elements. What depends on it: the tag scheme above (`owner | TAG` is `owner + TAG` only for a clean owner).
2. **Disjoint ids** ([template.huff:74-75](../../src/vault/huff/template.huff#L74)). Every LP id is above `type(uint160).max`, so it never equals a token id and no token credit can reach an LP balance. Why it holds: a pool's first mint reverts `PoolIdCollision()` otherwise ([Liquidity.balls:288](../../src/vault/huff/Liquidity.balls#L288)).
3. **Supply equals the sum of LP balances** ([template.huff:76-79](../../src/vault/huff/template.huff#L76)). Why it holds: mints credit and raise the supply, burns debit and lower it, transfers move balances, and invariant 2 keeps every other credit off LP ids. The first mint locks `MINIMUM_LIQUIDITY` on `address(0)`, which never calls, so it never burns, moves or approves those shares. A pool's supply therefore never returns to 0, and a burn always has `shares < supply`.
4. **Live reserves** ([template.huff:80](../../src/vault/huff/template.huff#L80)). `supply != 0` implies `reserve0 != 0` and `reserve1 != 0`. The header points to the argument in [Liquidity.balls:85-91](../../src/vault/huff/Liquidity.balls#L85), a comment: a first mint needs `sqrt(amount0 * amount1) > MINIMUM_LIQUIDITY`; by 3 a burn takes less than each reserve; a swap's output is below its output reserve. The unchecked divisions by a reserve rely on it.
5. **uint112 reserves** ([template.huff:81-87](../../src/vault/huff/template.huff#L81)). Every new reserve is checked against `type(uint112).max` (`Overflow()`) before it is written, and the sum that makes it cannot wrap. In liquidity and exact-input swaps every amount added to a reserve fits in 112 bits: the desired amounts and a swap's first input are checked, `_PULL` never returns more than it was asked for, and a later hop's input is the previous hop's output, below a reserve. An exact-output hop's input can pass `2^112` before its `Overflow()` check, but `_QUOTE_IN` keeps it below `2^234`, so `reserveIn + amountIn` stays below `2^235`.

These are stated and argued in comments, and exercised by the tests and invariant campaigns described in README ([Testing](../../README.md#testing)). They are not machine-checked proofs.

## Memory rules

The port has no free memory pointer ([template.huff:89-94](../../src/vault/huff/template.huff#L89)). Memory has two regions, and one call frame that can span both:

| Range | Use | Rule |
|---|---|---|
| `0x00..0x7f` | scratch: slot preimages, token call buffers, event data, return data | each write is consumed (hashed, logged, sent or returned) before the next one overwrites it |
| `0x80..0x17f` | the per-call frame of `Liquidity.balls` | lives across that file's token calls, so no macro it calls writes at `0x80` or above |
| `0x1c..0x80 + ceil32(len)` | `flashSwapThenPay`'s callback calldata: the selector, `amountIn`, the offset and length of `data`, then `data` and its zero padding (`len` is its length) | written right before the callback's `CALL` and dead once it returns; no liquidity frame is live during a swap |

Solidity keeps a free memory pointer and allocates; the port instead fixes where each value goes. The swaps keep their values on the stack and use only scratch, and each function writes and consumes its own scratch ([Swap.balls:39-43](../../src/vault/huff/Swap.balls#L39)). The exception is `flashSwapThenPay`'s callback calldata, which runs past `0x80` when `data` is not empty ([SwapOut.balls:44-50](../../src/vault/huff/SwapOut.balls#L44)). The liquidity functions need values that survive the token calls of `_PULL` and `ERC20_TRANSFER`, which also use scratch, so they keep a frame above it ([Liquidity.balls:65-77](../../src/vault/huff/Liquidity.balls#L65)):

| Offset | Frame word |
|---|---|
| `0x80` | poolId |
| `0xa0`, `0xc0`, `0xe0` | reserve0, reserve1, blockTimestampLast as loaded (the reference's `Pool memory p`) |
| `0x100` | totalSupply as loaded (`MINIMUM_LIQUIDITY` after a first mint) |
| `0x120`, `0x140` | amount0, amount1 |
| `0x160` | shares |

The frame is filled once by `_LOAD_POOL` ([Liquidity.balls:396-405](../../src/vault/huff/Liquidity.balls#L396)) and trusted across the token calls, as the reference reads `totalSupply` once. That is safe only because every function that writes a pool or a supply holds or checks the lock ([Liquidity.balls:81-83](../../src/vault/huff/Liquidity.balls#L81)). The layout also saves copies: `0x120..0x17f` is both the `Mint` / `Burn` event data and the return data ([Liquidity.balls:108-109](../../src/vault/huff/Liquidity.balls#L108)).

## The lock

The lock lives in transient storage (EIP-1153) at slot `LOCKED_SLOT = 0` ([template.huff:105](../../src/vault/huff/template.huff#L105)). The reference uses `keccak256("huffswap.vault.lock") - 1` ([VaultLedger.sol:24](../../src/vault/VaultLedger.sol#L24)). The header explains why the slot number can differ: transient storage is private to the contract and cleared after the transaction, so the number cannot be observed ([template.huff:67-69](../../src/vault/huff/template.huff#L67)).

Three behaviours, matching the reference's `nonReentrant` ([VaultLedger.sol:32-46](../../src/vault/VaultLedger.sol#L32)):

- **`LOCK` / `UNLOCK`** ([ReentrancyGuard.huff:12-21](../../src/libraries/ReentrancyGuard.huff#L12)) for functions that call a token or WETH. `LOCK` reverts `Reentrancy()` if the slot is set, then writes 1; `UNLOCK` writes 0. The swaps release it in `_FINISH` ([Swap.balls:270-274](../../src/vault/huff/Swap.balls#L270)).
- **`CHECK_UNLOCKED`** ([template.huff:244-257](../../src/vault/huff/template.huff#L244)) for the four pool functions with no external call: `addLiquidityInternal`, `removeLiquidityInternal`, `swapInternal` and `swapExactOutInternal`. Nothing can re-enter them while they run, so they refuse to start inside a locked call but never hold the lock. They still write 0 back to the slot. Only the TSTORE matters, not the value written. The reference's modifier always executes a `TSTORE`, and a `TSTORE` in a static call frame is an exceptional halt. Without the write, a static call to the port would run on and revert later with a custom error instead of halting where the reference halts.
- **No lock** for `transfer`, `transferFrom`, `approve` and `setOperator`, by design, as in the reference ([VaultLedger.sol:48-49](../../src/vault/VaultLedger.sol#L48)). README gives the reasoning ([The vault](../../README.md#the-vault), "Reentrancy").

The deadline check runs before the lock in both implementations, so an expired call reverts `Expired()` even inside a locked call or a static call ([HuffSwapVault.sol:62-66](../../src/vault/HuffSwapVault.sol#L62), [Liquidity.balls:115-116](../../src/vault/huff/Liquidity.balls#L115)).

## Dispatch

### Flow

`MAIN` in [Vault.huff:81-90](../../src/Vault.huff#L81) routes a call in three steps, documented in [Vault.huff:41-58](../../src/Vault.huff#L41).

```mermaid
flowchart TD
    A["Load the 4-byte selector"] --> B{"Is it swapInternal?"}
    B -->|yes| SI["swapInternal body<br/>callvalue checked by its decoder"]
    B -->|no| H["Hash the selector to a bucket 0..63"]
    H --> C["Copy the bucket's 2-byte label<br/>from the code table into memory 0x1e..0x1f"]
    C --> J["Jump to mload(0x00)"]
    J --> E{"Bucket empty?"}
    E -->|yes| NF["not_found: revert with empty data"]
    E -->|no| R{"Re-check: selector matches<br/>and callvalue is zero?<br/>(depositETH: selector only)"}
    R -->|no| NF
    R -->|yes| BODY["Function body<br/>ends in return, stop or revert"]
```

### Step 1: swapInternal first

`swapInternal` is compared before any hashing ([Vault.huff:83](../../src/Vault.huff#L83)). It is the arbitrage hot path, so it skips the hash and the table. It is not in the table: its selector hashes to bucket 12, which `depositETH` holds ([Vault.huff:42-43](../../src/Vault.huff#L42)).

### Step 2: the perfect hash

Every other selector is hashed as `((sig * 337) >> 25) & 63`, an index into 64 buckets. `MAIN` computes `((sig * 337) >> 24) & 0x7e`, which is the bucket times 2, the byte offset of its entry in a packed table of 2-byte code offsets ([Vault.huff:84](../../src/Vault.huff#L84)). It copies the 2-byte entry from code to memory `0x1e..0x1f` and jumps to `mload(0x00)`. Memory is still all zero at that point, so the loaded word is the label ([Vault.huff:86-87](../../src/Vault.huff#L86)). The table is [Vault.huff:62-71](../../src/Vault.huff#L62): 29 buckets hold `jt_N` targets, the rest hold `not_found`.

The reference's 30 external functions are listed in [Vault.huff:7-39](../../src/Vault.huff#L7). Solidity's own dispatcher compares selectors; the port replaces that with one multiply, shift and mask, one `codecopy` and one jump for any selector.

### Step 3: the selector re-check, with call value folded in

Any 4 bytes land in some bucket, so each target re-checks the full selector. The re-check is the macro `SEL_NONPAYABLE` ([Vault.huff:74-76](../../src/Vault.huff#L74)):

```
<sel> sub callvalue or not_found jumpi
```

`sel sub` is 0 only for the target's own selector. `callvalue` is or-ed in, so a call with value also jumps to `not_found` and reverts with empty data, which is what Solidity does for a nonpayable function. One `jumpi` covers both checks. Three cases exist:

- 28 targets use `SEL_NONPAYABLE`.
- `depositETH`, the only payable function, compares the selector alone ([Vault.huff:151-154](../../src/Vault.huff#L151)). Its body rejects a call without value with `InsufficientInputAmount()` ([Ledger.balls:297](../../src/vault/huff/Ledger.balls#L297)).
- `swapInternal` skips the table, so it folds `callvalue` into its decoder's empty revert instead ([Swap.balls:284-285](../../src/vault/huff/Swap.balls#L284)).

The reference has no fallback and no `receive`. Both implementations therefore revert with empty data on an unknown selector, on calldata shorter than 4 bytes, and on any call with value except to `depositETH` ([Vault.huff:52-57](../../src/Vault.huff#L52)). The equivalence tests send such calls to both vaults and compare the results ([README, Two implementations](../../README.md#two-implementations)).

### The build.sh check

The hash is collision-free only for the current selector set ([Vault.huff:59-61](../../src/Vault.huff#L59)). `build.sh` checks the source text after it compiles `src/Vault.huff` ([build.sh:54-76](../../build.sh#L54)). For each `#define function` except `swapInternal`, it computes the selector with `cast sig` and the bucket with the same formula ([build.sh:64](../../build.sh#L64)). It fails when:

- two selectors share a bucket ([build.sh:69](../../build.sh#L69));
- the selector's re-check is missing, appears more than once, or is not on the line right under `jt_N:` ([build.sh:70](../../build.sh#L70)); the expected re-check is `SEL_NONPAYABLE(__FUNC_SIG(name))`, or the selector-only form for `depositETH()` alone ([build.sh:65-66](../../build.sh#L65));
- bucket `N` of `VAULT_DISPATCH` is not `jt_N` ([build.sh:71](../../build.sh#L71));
- an empty bucket holds anything but `not_found` ([build.sh:74-76](../../build.sh#L74)).

The multiplier and shift appear twice, in `MAIN` and in `build.sh`. A new function needs a free bucket, or a new multiplier and shift, new `jt_N` labels and the same change in both places ([Vault.huff:59-61](../../src/Vault.huff#L59)).

## Where to read next

- [01-overview.md](01-overview.md): The vault's design: pools as storage records, one ledger, wallet and internal variants, multi-hop and exact-output flow, the flash swap, ETH, events, reentrancy.
- [02-two-implementations.md](02-two-implementations.md): How the Solidity reference and the BALLS/Huff port are kept equivalent: what "same" means, the one accepted deviation, the five test layers, the long campaign and the halmos status.
- [03-balls-to-huff.md](03-balls-to-huff.md): The toolchain: .balls fns to Huff macros, extern effects, hand-written macros and callbacks, the stack convention, parameter-order commits, the build.sh cache and dispatcher check.
- [05-gas.md](05-gas.md): Gas: a summary of how README's figures are measured, why the vault costs less than Uniswap V2, why the port costs less than the Solidity vault, and the runtime-size cost.
- [README.md](../../README.md): what the vault does, every gas table and how each is measured.

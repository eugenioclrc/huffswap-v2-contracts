# Architecture

How the HuffSwap vault is built and why. [README.md](../../README.md) says what the vault does and holds every measured figure; these pages explain the design behind it.

| Page | What it covers |
|---|---|
| [01-overview.md](01-overview.md) | The vault's design: pools as storage records, one ledger, wallet and internal variants, multi-hop and exact-output flow, the flash swap, ETH, events, reentrancy. |
| [02-two-implementations.md](02-two-implementations.md) | How the Solidity reference and the BALLS/Huff port are kept equivalent: what "same" means, the one accepted deviation, the five test layers, the long campaign and the halmos status. |
| [03-balls-to-huff.md](03-balls-to-huff.md) | The toolchain: `.balls` fns to Huff macros, `extern` effects, hand-written macros and callbacks, the stack convention, parameter-order commits, the `build.sh` cache and dispatcher check. |
| [04-layout.md](04-layout.md) | The port's internals: storage layout and tagged slots, the five invariants, memory rules, the lock, and the dispatcher. |
| [05-gas.md](05-gas.md) | Gas: a summary of how README's figures are measured, why the vault costs less than Uniswap V2, why the port costs less than the Solidity vault, and the runtime-size cost. |

Status, as in README.md: the Solidity contract is the main implementation and the BALLS/Huff port is experimental. Their equivalence is tested, not proven: the halmos harness has not been run on the current bytecode. Neither implementation is audited.

Line links point at the files as they are on `main`; a later commit can move them.

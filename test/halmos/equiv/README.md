# Harness for a relational equivalence proof: Huff vault vs Solidity reference

A halmos 0.3.3 harness for a symbolic proof, not yet run on this bytecode (see [Status](#status)), that the Huff vault
(`src/Vault.huff`, sources in `src/vault/huff/`) is observationally equivalent to the Solidity reference
(`src/vault/HuffSwapVault.sol` + `VaultLedger.sol`) over a fixed universe of addresses, ids and pools. It works as a
relational inductive step (a product program).

## Status

**Not run on this bytecode.** The harness has 281 `check_` functions and two mutation checks (`mut_*`, which must
fail). It was written and partly run in huffswap-v2-core, against:

- the Huff vault of commit `a03f141` of huffswap-v2-core (branch `feat/vault-huff`), 12,869 bytes of initcode.
  The Huff code changed after it, among other things so that a static call halts like the Solidity modifier, and
  later transfer, transferFrom, approve and setOperator lost their lock (in both vaults); the pinned initcode was
  then 12,790 bytes (the 12,780-byte runtime plus a 10-byte constructor) and is now 19,182 (the 19,172-byte runtime
  plus the same constructor), with the functions listed under Coverage below;
- a Solidity reference compiled without the optimizer (that repository's `foundry.toml` did not enable it at that
  commit). This repository compiles it with the optimizer at 1,000,000 runs.

Partial runs on that bytecode gave 57 PASS, 3 FAIL and 6 ERROR in total:

- 2 of the FAILs are the mutation checks `mut_deposit` and `mut_stateFlip`, which must fail (see
  [Earlier results](#earlier-results-older-bytecode-not-repeated)).
- 1 is a counterexample in `check_equiv_views_longCalldata`, not adjudicated yet. The log that has it ran an
  earlier, wider form of the check, `check_equiv_views_longCalldata(uint256[4],uint256)`. The narrower form in this
  directory, with one universe argument tuple per view, passed in a later run on the same bytecode. That pass does
  not explain the wider form's counterexample.
- 3 of the 6 ERRORs are in the dispatch `pathDecode` checks (`check_equiv_dispatch_pathDecode_*` in `dispatch.t.sol`).

**Coverage.** The harness does not cover the functions added after it was written: `swapExactOut`,
`swapExactOutInternal`, `swapExactOutToInternal`, `swapExactOutFromInternal`, `depositETH`, `WETH()` and
`flashSwapThenPay`. None has a `check_` function, although the pinned bytecode includes them, so [the claim](#the-claim)
covers only the functions that have a check, not these seven, and its induction does not close over this bytecode.
The tests cover them: `test/vault/HuffSwapOut.t.sol`, `test/vault/HuffDepositETH.t.sol`,
`test/vault/HuffFlashSwap.t.sol`, `test/vault/FlashSwap.t.sol` and `test/invariant/VaultEquivalence.t.sol`.
The dispatch checks in `dispatch.t.sol` are out of date, not only incomplete: they hard-code the earlier dispatcher
(23 functions, a 32-entry table and its hash), so they fail on this bytecode until they are rewritten for the
64-entry table and the 30 functions.

Nothing in this directory has been run with halmos since then. Without halmos, `forge test --match-path 'test/halmos/equiv/*'` runs
the 35 forge tests of this directory (below); they pass on this bytecode.

## The claim

- **R(σ_ref, σ_huff)**: both vaults hold the same abstract state on every universe key, each in its own layout
  (reference mappings, Huff tagged slots; SELF is each vault's own address). The shared tokens hold the same
  balance and allowance for each vault, and both transient locks are 0.
- **I(σ)**: the reachable-state invariant the Huff code relies on (`VaultEquivBase._initState` documents it):
  - I1: per live pool, supply == 0 means both reserves are 0. Supply != 0 means both reserves are >= 1,
    supply >= 1000 and address(0) holds 1000 shares.
  - I2: per live pool, supply == the exact sum of the holders' shares.
  - I3: the pools with X are never created, and nobody holds id(X).
  - I4: address(0) has no allowance and no operator.
  - I5: operator words are 0 or 1.
  - I6: an id that is not a pool has totalSupply 0.
- **Step** (`_equiv`): start from a symbolic σ with R ∧ I. Call the reference, then the Huff vault, with the same
  msg.sender and the same arguments (up to SELF). Then the success flag and the returndata/revert bytes are equal.
  The token-side effects are equal: actor balances, actor→vault allowances, and each vault's own holdings.
  R ∧ I hold again on every universe key, with both vaults unlocked.
- Both vaults start empty, where R ∧ I hold. So once the checks of every function pass, by induction every call
  sequence over the universe gives the same results. A passing check proves the step for one function (and the
  argument choices it makes).

Logs are **not** compared. halmos 0.3.3 has no `recordLogs` / `getRecordedLogs` / `expectEmit`: in its source
(`halmos/cheatcodes.py`) those selectors are only display names in `utils.py`, with no handler. Its only state
snapshots (`snapshotStorage`, `snapshotState`) are structural hashes, with no logs and no revert. Event
equality is covered by the concrete and fuzz equivalence tests (`test/vault/HuffVault.t.sol`,
`test/invariant/VaultEquivalence.t.sol`), which compare logs byte for byte.

## Files

| file | what |
|---|---|
| `VaultEquivBase.sol` | the harness: state, choices, `_equiv`. **Inherit it, do not edit it.** |
| `EquivUniverse.sol` | universe constants, the slot of every key in both layouts, branch-free bool helpers |
| `EquivToken.sol` | the mock ERC20 with storage-held behaviour knobs (`RET_*`, `BAL_*` modes) |
| `VaultBytecode.sol` | GENERATED: the Huff initcode under proof + the source commit (`VAULT_SOURCE_COMMIT`) |
| `gen-bytecode.sh` | regenerates `VaultBytecode.sol` (`hnc -e cancun -b src/Vault.huff`) |
| `VaultBytecode.t.sol` | forge test: fails when the pinned initcode is stale |
| `VaultEquivConcrete.t.sol` | forge tests: `_equiv` on concrete states (all functions, token behaviours, mutants it must reject) |
| `VaultEquivSmoke.t.sol` | `check_equiv_balanceOf`, `check_equiv_deposit`, `check_equiv_deposit_transferFromModes` (must PASS); `VaultEquivMutantTest` (`mut_*`, must FAIL). No forge tests. |
| `transfer.t.sol`, `approve-operator.t.sol`, `deposit-withdraw.t.sol`, `add-wallet.t.sol`, `add-internal.t.sol`, `remove.t.sol`, `swap-internal.t.sol`, `swap-wallet-in.t.sol`, `swap-from-internal.t.sol`, `views.t.sol`, `dispatch.t.sol` | the other 278 `check_` functions, one file per group of functions: `check_equiv_*`, and five `check_witness_*` in `deposit-withdraw.t.sol` that also assert the outcome of one branch |
| `RemoveLemmasFuzz.t.sol`, `AddWalletLemmasFuzz.t.sol` | forge fuzz tests of the arithmetic facts that `remove.t.sol` and `add-wallet.t.sol` assume (`RemoveLemmas`, `AddWalletLemmas`): each must hold for every input, so assuming it excludes no state. `add-internal.t.sol` assumes `AddInternalLemmas`, a copy of the `AddWalletLemmas` formulas that no test fuzzes directly: it is covered only while the two copies stay identical |
| `run-remote.sh` | runs halmos on the host named by `FV_HOST`, through `halmos-run.sh` |
| `halmos-run.sh` | the resource-capped runner that `run-remote.sh` starts on the host |

Pinned bytecode: 19,182 bytes of initcode (hnc 1.7.1); `VAULT_SOURCE_COMMIT` in `VaultBytecode.sol` names the commit of this
repository it was generated from. After changing the Huff sources, run `test/halmos/equiv/gen-bytecode.sh`, then
`forge test --match-path test/halmos/equiv/VaultBytecode.t.sol`.

## Universe

| index | address | role |
|---|---|---|
| `U_A` 0 | `0xA11CE` | EOA |
| `U_B` 1 | `0xB0B0B` | EOA |
| `U_ZERO` 2 | `address(0)` | holds the locked LP shares; never a caller |
| `U_T0`..`U_T2` 3-5 | `0x10000`, `0x20000`, `0x30000` | EquivToken (T0 < T1 < T2); also actors |
| `U_X` 6 | `0x40000` | no code; a token argument only |
| `U_SELF` 7 | the vault being called | reference vault on the reference side, Huff vault on the Huff side |

Masks: `M_HOLDERS` (owners, spenders, receivers, `to`: all but X), `M_CALLERS` (all but X and address(0)),
`M_TOKENS` (T0, T1, T2, X), `M_ALL`.
Ids: `ID_T0`, `ID_T1`, `ID_T2`, `ID_X` (uint160 of the token), `ID_P01`, `ID_P02`, `ID_P12` (poolId = LP id),
`ID_OTHER` (`2^255 | 0xD0D0`, neither). Id masks: `MI_ALL`, `MI_TOKENS` (T0, T1, T2, X), `MI_LP`.
Pools: `P_01`, `P_02`, `P_12` carry a fully symbolic state. `P_0X`, `P_1X`, `P_2X` are never created (I3).
The universe keys are every balance (holder × id), allowance (holder × holder × id), operator (holder × holder),
totalSupply (id, X pools), pool word and the two oracle words (6 pools). For each token they are also the balances
of A, B, address(0), T0, T1, T2 and each vault, and the allowance of each caller to each vault.

## Writing a check

Put it in your own file under `test/halmos/equiv/` (pragma 0.8.25), in a contract that inherits `VaultEquivBase`.
The example shows the shape; its names are taken, since `transfer.t.sol` holds the real transfer checks:

```solidity
import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {RET_WORD, BAL_OK} from "./EquivToken.sol";

contract EquivTransferTest is VaultEquivBase {
    function check_equiv_transfer(uint256 amount) public {
        _initState();                                              // 1. symbolic R ∧ I state (standard tokens)
        uint256 caller = _pickCaller();                            // 2. choices: one halmos path per value
        Addr memory to = _pickAddr("receiver", M_HOLDERS, true);   //    a universe address, or one dirty word
        uint256 id = _pickId("id", MI_ALL);
        _equiv(                                                    // 3. the step; asserts everything
            caller,
            abi.encodeWithSelector(IVault.transfer.selector, _w(to, false), id, amount), // reference calldata
            abi.encodeWithSelector(IVault.transfer.selector, _w(to, true), id, amount)   // Huff calldata
        );
    }
}
```

API (all `internal`):

- `_initState()`: writes a fresh symbolic value on every universe key into both layouts and the tokens, and
  assumes I. It also sets `block.timestamp` to a symbolic 64-bit value. Call it first, once.
- `_pick(name, mask) → u`: a universe address index in `mask`. `_pickCaller()` is `_pick("caller", M_CALLERS)`.
- `_pickAddr(name, mask, allowDirty) → Addr{u, hi}`: an address argument. With `allowDirty` there is one extra
  path: the lowest address of `mask` with symbolic nonzero bits above 160.
  - `_w(a, huffSide) → uint256` is its ABI word on one side (SELF substituted).
  - `_addr(u, huffSide) → address` is the same for a bare index.
  - `_words(Addr[] path, huffSide) → uint256[]` builds a path for `address[]` arguments: encode it with
    `abi.encodeWithSelector` (same layout as `address[]`).
- `_pickId(name, imask) → id value`, `_pickIdIndex(name, imask) → index`, `_id(i)`, `_poolId(p)`, `_choice(name, n)`
  (a symbolic index in [0, n), one path each).
- `_equiv(caller, dataRef, dataHuff) → (okRef, retRef)` and `_equivValue(caller, value, dataRef, dataHuff)`
  (call with ETH). `caller` is a universe index; pass SELF-dependent arguments through `_w` / `_addr`. It
  asserts:
  - the same success flag and returndata bytes;
  - the same vault ETH balance;
  - the same token-side effects;
  - R on every universe key, plus I3-I6 on the way;
  - I1/I2 for every pool whose words changed;
  - both vaults unlocked: `swapInternal([], 0, 0, type(uint256).max)` must revert `InvalidPath()` on both.

  It returns the reference outcome and leaves a consistent product state, so calls can be chained (each one costs
  a full step).
- Token behaviour, per token index `t` in {`U_T0`, `U_T1`, `U_T2`}. The default is a standard token. Set it after
  `_initState`, with concrete or symbolic values:
  - `_setTokenModes(t, transferFromMode, transferMode, balanceOfMode)`. Return modes (`RET_*`): `RET_TRUE`,
    `RET_NOTHING`, `RET_WORD` (the scripted word), `RET_REVERT`, `RET_SHORT` (31 bytes), `RET_LONG` (64 bytes).
    `balanceOf` modes (`BAL_*`): `BAL_OK`, `BAL_REVERT`, `BAL_SHORT` (31 bytes), `BAL_EMPTY`, `BAL_LONG`,
    `BAL_REVERT_ABOVE` (reverts above the threshold, so the read before a pull and the read after it can differ).
  - `_setTokenFlows(t, fee, extra)`: transferFrom credits its receiver `amount + extra - fee`, checked. This
    covers fee on transfer, everything withheld, a balance that drops, and a third-party inflow.
  - `_setTokenWord(t, w)`, `_setTokenThreshold(t, thr)`.
  - `_symbolicToken(t)`: every knob symbolic. That is 6 × 6 × 6 modes per token call, so use it only for the token
    a check is about. It is built from the same setters, but halmos has not run it yet. The narrower
    `check_equiv_deposit_transferFromModes` (symbolic transferFrom mode and word) passed on the older bytecode (see
    [Earlier results](#earlier-results-older-bytecode-not-repeated)).
- Narrowing the pre-state (`vm.assume` on them, to split a check or reach a branch):
  - views: `_refBalance(h, i)`, `_refSupply(p)`, `_refReserves(p)`, `_tokenBalance(t, h)`, `_refLoad(slot)`;
  - the slot functions of `EquivUniverse` (`_refBalSlot`, `_huffBalSlot`, ...).

  Do not overwrite universe keys after `_initState` unless R ∧ I still hold: the `_put*` writers write both
  layouts and exist for concrete tests.

Rules:

- Keep arguments in the universe. Holders and receivers come from `M_HOLDERS`, token arguments from `M_TOKENS`,
  ids from the id masks. A call can only change keys the arguments name, and R checks universe keys only.
  - Never pass SELF as a token: its id would differ between the sides.
  - `address(0)` as a token argument is fine where the call cannot write (`UnsortedTokens`).
  - Crafted ids are excluded (known deviation, below).
- One `_initState` per check. Name checks `check_equiv_<function>[_<variant>]` and do not edit the base. A
  base change you need goes in a local helper in your file; say so in your pull request.
- Each `_choice`/`_pick` multiplies paths. halmos cost, measured on the older bytecode (see [Status](#status)):
  - setup about 3 s;
  - about 3 s per path where neither vault wrote storage (views, reverts: the R pass is skipped, see below);
  - about 18-20 s per path where a vault wrote (R reads about 1050 storage words: halmos walks a Store chain
    per read). Reading a key shape no store created also counts as a change: it only costs time.

  Measured: `check_equiv_balanceOf` took 482 paths in 23 min; `check_equiv_deposit` took 358 paths in 25 min (about
  30 of them writes, an estimate from the timings). Budget the picks: split a function into several checks (by caller, by branch with
  `vm.assume`), or narrow a mask when the extra values are covered by another check. Describe the
  narrowing in the check's comment.

## Running

You need halmos 0.3.3 and forge: halmos builds the project with forge, so use any profile but `ir` (it skips this
directory). halmos and its solvers can use many GB of RAM and disk, and one check can run for hours (see
the costs above): run one check at a time, with a timeout and a memory cap.

### On a remote Linux host, through the capped runner

```sh
export FV_HOST='<[user@]host>'   # the host's ssh destination or ssh config alias; no default, every command needs it
# start one detached run in the work directory ~/fv/work/<name> on the host; prints the remote log path
test/halmos/equiv/run-remote.sh start <name> <timeout-s> '<contract-regex>' '<function-regex>' [extra halmos flags]
test/halmos/equiv/run-remote.sh tail  ~/fv/logs/<file>.log [lines]
test/halmos/equiv/run-remote.sh wait  ~/fv/logs/<file>.log [max-s]   # poll until FV-EXIT (default 540 s)
test/halmos/equiv/run-remote.sh fetch ~/fv/logs/<file>.log [dest]
test/halmos/equiv/run-remote.sh status [<name>]
test/halmos/equiv/run-remote.sh clean <name>                         # when done (logs stay)
```

Example: `run-remote.sh start transfer 7200 '^EquivTransferTest$' '^check_equiv_transfer_A[(]'`. The function
regex goes to `--match-test`, which searches the function signature (`check_equiv_transfer_A(uint256)`). Start it
with `^`; without one, halmos prepends `(check|invariant)_.*`.

- The host needs Linux with a systemd user session (`systemd-run --user`), `flock`, GNU coreutils (`df --output`,
  `timeout`), and forge and halmos 0.3.3 on a login shell's `PATH` (`bash -l`). `run-remote.sh` needs ssh and
  rsync access to it without a prompt (it runs `ssh -o BatchMode=yes`).
- `start` creates `~/fv/work` and `~/fv/logs` on the host if they are missing, rsyncs this worktree to
  `~/fv/work/<name>` (without out, cache, .git) and starts the copy of `halmos-run.sh` it just sent, detached. The
  log goes to `~/fv/logs/`.
- `halmos-run.sh` caps the host:
  - at most `FV_SLOTS` (default 3) halmos runs at once; a run waits for a free slot (locks in `~/fv/locks`);
  - each run is its own systemd scope with `MemoryMax=16G` and no swap, so only that run is killed;
  - `TMPDIR` on disk under `~/fv/tmp` (`/tmp` can be a RAM tmpfs), deleted when the run ends;
  - it refuses to start with less than 40 GB free disk or 20 GB available RAM;
  - `timeout --signal=KILL` ends the run after `<timeout-s>`.
- `run-remote.sh` passes these flags before yours: `--storage-layout=generic --loop 100000
  --solver-timeout-assertion 120s --solver-max-memory 3000 --solver-threads 2`.
- On the host, `run-remote.sh` exports `FOUNDRY_DYNAMIC_TEST_LINKING=false`. This forge links `new X()` in tests
  through `vm.deployCode`, which halmos 0.3.3 lacks, and `setUp` would fail.
- `--loop` must stay high. halmos counts every undecided JUMPI by (pc, return addresses) and silently cuts a
  direction after `--loop` visits; picks, per-key asserts and per-pool checks repeat such JUMPIs. Any
  `loop unrolling bound` warning in a log means the result does not count.
- `-st` prints statistics. Other useful flags: `--solver z3`, `-vv` (traces of a counterexample),
  `--early-exit` (the mutant run used it). `--solver-timeout-branching 1s` should prune infeasible branches early,
  where the default 1 ms leaves them to the assertion solver, but it is untried here.
- The log ends with `FV-EXIT <code>`:
  - 0: every check passed;
  - 1: a FAIL / counterexample / error, so read the log;
  - 137: killed by the timeout or the 16 GB cap. That is a timeout, not a proof;
  - 3: the runner refused to start (low disk or RAM);
  - 2: the runner found no project directory.

### Locally (not exercised here)

From the repository root, with the flags `run-remote.sh` passes:

```sh
FOUNDRY_DYNAMIC_TEST_LINKING=false halmos --match-contract '^EquivTransferTest$' --match-test '^check_equiv_transfer_A[(]' \
  --storage-layout=generic --loop 100000 --solver-timeout-assertion 120s --solver-max-memory 3000 --solver-threads 2
```

Nothing caps halmos's memory, disk or time here. On a Linux machine with a systemd user session you can run it
through the runner instead, with the same caps and guards as on a remote host (it keeps its locks and temporary
files under `~/fv/`):

```sh
FOUNDRY_DYNAMIC_TEST_LINKING=false bash test/halmos/equiv/halmos-run.sh . <timeout-s> \
  --match-contract '^EquivTransferTest$' --match-test '^check_equiv_transfer_A[(]' \
  --storage-layout=generic --loop 100000 --solver-timeout-assertion 120s --solver-max-memory 3000 --solver-threads 2
```

Without halmos: `forge test --match-path 'test/halmos/equiv/*'` runs the staleness test, the concrete harness tests
and the lemma fuzz tests (35 tests).

## Assumptions and limits

- **Universe**: the claim covers call sequences whose callers, address arguments and ids come from the universe
  above (each address argument may also be a dirty word). Keys outside it are 0 in both vaults; R does not
  look at them.
- **I** is assumed before the call and asserted after it (reference side; the Huff side is equal by R), with these
  reasons:
  - I1/I2 are what the Huff code's unchecked arithmetic relies on: divisions by reserves, `supply - shares`,
    paired <= received (see the comments in `src/vault/huff/Liquidity.balls`).
  - I3/I4 keep the X pools and address(0)'s 1000 shares as they are: address(0) never calls, and X has no code,
    so deposits of X always fail.
  - I5 is the bool encoding.
  - I6 holds because the reference writes totalSupply only for pools.
- **Known accepted deviation**: Huff's `pools(id)`, `oracles(id)` and `totalSupply(id)` read raw slots
  (id, id + 1, id + 2, id + 3). A crafted id equal to another family's slot can return that word where the
  reference returns 0. Ids are only the universe ids, none of which is crafted.
- **Tokens**: one EquivToken per address serves both vaults. Its token words are saved after the reference call
  and restored before the Huff call, and the effects are compared over the universe token words. Tokens do not
  re-enter the vault (reentrancy is covered by `test/vault/HuffReentrancy.t.sol` and by the hook token of the
  equivalence invariant, `test/invariant/VaultEquivalence.t.sol`). X has no code: calls to it succeed with empty
  returndata.
- **Environment**: `block.timestamp` is symbolic (64 bits) and the same for both calls. Gas is not modelled, so
  out-of-gas behaviour is not compared. ETH only enters through `_equivValue`.
- **Skipping R when nothing was written**: `_equiv` takes `svm.snapshotStorage` digests of both vaults before and
  after. When neither changed, R ∧ I still hold from the pre-state and the R pass is skipped. This is sound:
  the digest hashes the id of every storage term, and every store creates a new term. Concrete runs (no SVM)
  always check everything.
- **SELF as caller** is allowed, although the vault never calls itself. address(0) is never a caller.

## Earlier results (older bytecode, not repeated)

halmos 0.3.3 with the `run-remote.sh` flags above, on a remote host, against the Huff bytecode of commit `a03f141`
of huffswap-v2-core (12,869 bytes of initcode) and the unoptimized Solidity reference (see [Status](#status)). These
are some of the individual results recorded during that work in huffswap-v2-core (its harness README and run
logs); none has been repeated on this bytecode.

| check | result | paths | time |
|---|---|---|---|
| `check_equiv_balanceOf()` | PASS | 482 | 1382 s |
| `check_equiv_deposit(uint256)` (standard tokens) | PASS | 358 | 1482 s |
| `check_equiv_deposit_transferFromModes(uint256)` (A, T0, every RET_* mode, any word) | PASS | 84 | 303 s |
| `mut_deposit(uint256)` (TransferFromFailed selector patched) | FAIL, as it must | 3 | 11 s |
| `mut_stateFlip()` (one Huff balance word + 1) | FAIL, as it must | 1 | 9 s |
| `check_equiv_views_longCalldata(uint256[4],uint256)` (the earlier, wider form) | FAIL: counterexample, not adjudicated | 158 | 317 s |
| `check_equiv_views_longCalldata(uint256,uint256,uint256,uint256)` (the form in this directory) | PASS | 45 | 125 s |

- `mut_deposit` counterexample: caller A, token T0, amount = 2^255; in the model, A's T0 balance and its T0
  allowance to the vaults are 0, so the token's `transferFrom` reverts. The reference then reverts
  `TransferFromFailed()` (`0x7939f424`). The mutant reverts `0x7939f425`: halmos prints inputs only, so this
  selector follows from the patch. `_assertSameBytes` fails.
- `mut_stateFlip` counterexample: every symbolic balance 0. After `approve` (a write, so the R pass runs), the
  reference holds balanceOf[B][id(T1)] = 0 and the Huff vault holds 1, and the R pass fails.
- The wider `check_equiv_views_longCalldata` took its argument words as a symbolic `uint256[4]`. Fully symbolic
  words can name keys outside the universe and crafted ids, which the claim excludes; the form here uses one
  universe argument tuple per view (`_viewArgs`). Whether the counterexample comes from that or from a real
  difference has not been checked.
- No log of the runs above has a loop-bound, revert-all or unsupported-cheatcode warning (only halmos's "unknown
  deployed bytecode" note for the Huff vault).
- The two mutant models also show the assumptions (I) are satisfiable, so the PASS results are not vacuous.
- The same first two checks also passed on the harness one revision earlier, before `_initState` read the two
  extra key shapes: 486 / 358 paths.

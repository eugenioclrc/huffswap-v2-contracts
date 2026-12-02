// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Dispatch and calldata decoding of all 23 vault functions: unknown selectors, callvalue, short calldata,
/// dirty address / bool / bytes4 words, the address[] decoder of the four swaps, trailing bytes.
///
/// halmos 0.3.3 cannot run the Huff dispatcher on a symbolic selector: its jump table is read with CODECOPY at
/// an offset computed from the selector, and halmos models CODECOPY at a symbolic offset as a fresh
/// unconstrained value (sevm.py, OP_CODECOPY), so the JUMP after it has no concrete target. The unknown-selector
/// claim is therefore three checks: the reference on a symbolic selector (unknownSelector_ref,
/// shortSelector_ref), a concrete structural lemma on the deployed Huff bytes (huffTable) and the Huff vault
/// executed on concrete non-members of every bucket (unknownSelector_huff).
///
/// Every address[] offset word is concrete: both decoders CALLDATALOAD at a position derived from it, and
/// halmos needs that position concrete. Lengths are enumerated per path (calldata sizes are concrete in halmos).
contract EquivDispatchTest is VaultEquivBase {
    // function indices (alphabetical, like IVault)
    uint256 private constant F_MINLIQ = 0;
    uint256 private constant F_ADD = 1;
    uint256 private constant F_ADDI = 2;
    uint256 private constant F_ALLOW = 3;
    uint256 private constant F_APPROVE = 4;
    uint256 private constant F_BAL = 5;
    uint256 private constant F_DEPOSIT = 6;
    uint256 private constant F_ISOP = 7;
    uint256 private constant F_ORACLES = 8;
    uint256 private constant F_POOLID = 9;
    uint256 private constant F_POOLS = 10;
    uint256 private constant F_REM = 11;
    uint256 private constant F_REMI = 12;
    uint256 private constant F_SETOP = 13;
    uint256 private constant F_SUPPORTS = 14;
    uint256 private constant F_SWAPIN = 15; // swapExactIn
    uint256 private constant F_SWAPFROM = 16; // swapFromInternal
    uint256 private constant F_SWAPINT = 17; // swapInternal
    uint256 private constant F_SWAPTO = 18; // swapToInternal
    uint256 private constant F_SUPPLY = 19;
    uint256 private constant F_TRANSFER = 20;
    uint256 private constant F_TRANSFERFROM = 21;
    uint256 private constant F_WITHDRAW = 22;
    uint256 private constant NFN = 23;

    /// address[] offsets that are not inside the calldata: around 2^64 (the decoders' bound) and the wrap
    /// of offset + 0x24 (Huff's firstPos) to 0
    uint256 private constant NBIG = 5;

    // ================================================================ the function table

    function _sel(uint256 f) internal pure returns (bytes4) {
        bytes4[23] memory s = [
            IVault.MINIMUM_LIQUIDITY.selector,
            IVault.addLiquidity.selector,
            IVault.addLiquidityInternal.selector,
            IVault.allowance.selector,
            IVault.approve.selector,
            IVault.balanceOf.selector,
            IVault.deposit.selector,
            IVault.isOperator.selector,
            IVault.oracles.selector,
            IVault.poolId.selector,
            IVault.pools.selector,
            IVault.removeLiquidity.selector,
            IVault.removeLiquidityInternal.selector,
            IVault.setOperator.selector,
            IVault.supportsInterface.selector,
            IVault.swapExactIn.selector,
            IVault.swapFromInternal.selector,
            IVault.swapInternal.selector,
            IVault.swapToInternal.selector,
            IVault.totalSupply.selector,
            IVault.transfer.selector,
            IVault.transferFrom.selector,
            IVault.withdraw.selector
        ];
        return s[f];
    }

    /// static head words of the arguments
    function _headWords(uint256 f) internal pure returns (uint256) {
        uint8[23] memory h = [0, 7, 7, 3, 3, 2, 2, 2, 1, 2, 1, 6, 6, 2, 1, 5, 5, 4, 4, 1, 3, 4, 2];
        return h[f];
    }

    /// bit j set: head word j is an address
    function _addrWords(uint256 f) internal pure returns (uint256) {
        if (f == F_ADD || f == F_ADDI || f == F_ALLOW || f == F_ISOP || f == F_POOLID) return 3;
        if (f == F_REM || f == F_REMI || f == F_TRANSFERFROM) return 3;
        if (f == F_APPROVE || f == F_BAL || f == F_DEPOSIT || f == F_SETOP || f == F_TRANSFER) return 1;
        if (f == F_WITHDRAW) return 1;
        if (f == F_SWAPIN || f == F_SWAPFROM) return 8; // to
        return 0;
    }

    function _isSwap(uint256 f) internal pure returns (bool) {
        return f >= F_SWAPIN && f <= F_SWAPTO;
    }

    /// the head word of the swap deadline
    function _deadlineWord(uint256 f) internal pure returns (uint256) {
        return f == F_SWAPIN || f == F_SWAPFROM ? 4 : 3;
    }

    // ================================================================ helpers

    /// a concrete k in [0, n), one path each. Decided bit by bit (a binary tree), so at most 8 sibling paths
    /// wait at a time: a linear scan (_nth) leaves up to n - 1 pending forks, each with the whole symbolic state,
    /// and ran the in-process z3 out of memory for n around 230.
    function _pickN(string memory name, uint256 n) internal returns (uint256 k) {
        uint256 i = _choice(name, n);
        for (uint256 bit = 128; bit != 0; bit >>= 1) {
            if (i & bit != 0) k |= bit;
        }
    }

    /// n symbolic bytes (none for n == 0)
    function _sym(uint256 n, string memory name) internal returns (bytes memory) {
        if (n == 0) return "";
        return svm.createBytes(n, name);
    }

    /// the head of f, symbolic; a swap's path offset word is the canonical one (32 * head words)
    function _symHead(uint256 f) internal returns (bytes memory) {
        uint256 h = _headWords(f);
        if (!_isSwap(f)) return _sym(32 * h, "args");
        return bytes.concat(bytes32(32 * h), _sym(32 * (h - 1), "args"));
    }

    /// d cut to its first len bytes (in place: the bytes after len stay in memory, readable by _word)
    function _cut(bytes memory d, uint256 len) internal pure returns (bytes memory) {
        require(len <= d.length, "cut");
        assembly {
            mstore(d, len)
        }
        return d;
    }

    /// the calldata word at byte pos of d (d must have 32 readable bytes from pos on)
    function _word(bytes memory d, uint256 pos) internal pure returns (uint256 w) {
        assembly {
            w := mload(add(add(d, 0x20), pos))
        }
    }

    function _assertEmptyRevert(bool ok, bytes memory ret) internal pure {
        assert(!ok);
        assert(ret.length == 0);
    }

    /// the selector of a custom error in revert data (0 if it has none)
    function _errSel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length >= 4) {
            assembly {
                s := mload(add(ret, 0x20))
            }
        }
    }

    // ================================================================ unknown selectors

    /// Concrete structural lemma on the deployed Huff runtime. With it, any selector sig (the first 4 calldata
    /// bytes, zero padded) that is none of the 23 reverts with empty data in the Huff vault, for any calldata
    /// and callvalue:
    ///   0x00..0x27 (pinned below): sig := calldataload(0) >> 224; sig == swapInternal jumps, else
    ///   b2 := ((sig * 0x0df3) >> 0x1c) & 0x3e; codecopy(0x1e, TS + b2, 2) into fresh memory; jump(mload(0)),
    ///   the 16-bit entry b2 / 2 of the table at TS (inside the code: TS + 64 == code length).
    ///   Every entry is NF (0x28: JUMPDEST PUSH0 DUP1 REVERT) or a JUMPDEST PUSHn SEL SUB CALLVALUE OR PUSH2 NF
    ///   JUMPI with SEL one of the 22 table selectors: SEL - sig != 0 for a non-member, so it jumps to NF.
    /// The lemma also shows each of the 22 sits in its own bucket, and that no selector ends in a zero byte, so
    /// calldata of 1 to 3 bytes (sig zero padded) is never a member.
    function check_equiv_dispatch_huffTable() public view {
        bytes memory code = huffVault.code;
        // 0x0d..0x0e: the swapInternal label; 0x1c..0x1d: TS
        bytes memory pre = hex"5f3560e01c8063a241de991461000057" hex"80610df302601c1c603e166100000160029060" hex"1e395f5156";
        assert(pre.length == 0x28);
        for (uint256 i; i < 0x28; i++) {
            if (i == 0x0d || i == 0x0e || i == 0x1c || i == 0x1d) continue;
            assert(code[i] == pre[i]);
        }
        assert(bytes4(0xa241de99) == _sel(F_SWAPINT));
        uint256 si = (uint256(uint8(code[0x0d])) << 8) | uint8(code[0x0e]);
        assert(code[si] == 0x5b);
        uint256 ts = (uint256(uint8(code[0x1c])) << 8) | uint8(code[0x1d]);
        assert(ts + 64 == code.length);
        uint256 nf = 0x28;
        assert(code[nf] == 0x5b && code[nf + 1] == 0x5f && code[nf + 2] == 0x80 && code[nf + 3] == 0xfd);

        uint256 seen;
        for (uint256 k; k < 32; k++) {
            uint256 l = (uint256(uint8(code[ts + 2 * k])) << 8) | uint8(code[ts + 2 * k + 1]);
            assert(l + 12 < code.length);
            assert(code[l] == 0x5b);
            if (l == nf) continue;
            uint256 op = uint8(code[l + 1]);
            assert(op >= 0x60 && op <= 0x63); // PUSH1..PUSH4
            uint256 n = op - 0x5f;
            uint256 sig;
            for (uint256 j; j < n; j++) {
                sig = (sig << 8) | uint8(code[l + 2 + j]);
            }
            uint256 p = l + 2 + n;
            assert(code[p] == 0x03 && code[p + 1] == 0x34 && code[p + 2] == 0x17 && code[p + 3] == 0x61);
            assert(((uint256(uint8(code[p + 4])) << 8) | uint8(code[p + 5])) == nf);
            assert(code[p + 6] == 0x57);
            assert(((sig * 0x0df3) >> 0x1c) & 0x3e == 2 * k);
            uint256 f = NFN;
            for (uint256 g; g < NFN; g++) {
                if (g != F_SWAPINT && uint32(_sel(g)) == sig) f = g;
            }
            assert(f < NFN);
            assert(seen & (1 << f) == 0);
            seen |= 1 << f;
        }
        assert(seen == ((1 << NFN) - 1) & ~(1 << F_SWAPINT));
        for (uint256 g; g < NFN; g++) {
            assert(uint32(_sel(g)) & 0xff != 0);
        }
    }

    /// The reference on a symbolic selector that is none of the 23, symbolic arguments of 0, 1, 32 or 0x101
    /// bytes and any callvalue: it reverts with empty data.
    function check_equiv_dispatch_unknownSelector_ref() public {
        uint256 sig = svm.createUint(32, "selector");
        for (uint256 f; f < NFN; f++) {
            vm.assume(sig != uint32(_sel(f)));
        }
        uint256[4] memory lens = [uint256(0), 1, 32, 0x101];
        bytes memory d = bytes.concat(bytes4(uint32(sig)), _sym(lens[_pickN("argsLength", 4)], "args"));
        (bool ok, bytes memory ret) = _callAs(U_A, false, svm.createUint256("value"), d);
        _assertEmptyRevert(ok, ret);
    }

    /// The reference on 0 to 3 symbolic calldata bytes and any callvalue: it reverts with empty data.
    function check_equiv_dispatch_shortSelector_ref() public {
        bytes memory d = _sym(_pickN("length", 4), "calldata");
        (bool ok, bytes memory ret) = _callAs(U_A, false, svm.createUint256("value"), d);
        _assertEmptyRevert(ok, ret);
    }

    /// One concrete non-member per bucket of the Huff table, each selector + 1 (a near miss, mostly in the
    /// selector's own bucket, so it reaches the re-check), the 1-, 2- and 3-byte prefixes of each selector and
    /// empty calldata; symbolic arguments (0x104 bytes after a full selector) and any callvalue.
    function check_equiv_dispatch_unknownSelector_huff() public {
        _initState();
        uint32[32] memory reps = [
            0x100ee947, 0x1011348d, 0x10137fd3, 0x1015cb19, 0x1018165e, 0x101a61a4, 0x101cacea, 0x101ef830,
            0x10214376, 0x10238ebc, 0x1025da02, 0x10282548, 0x102a708e, 0x102cbbd3, 0x102f0719, 0x1031525f,
            0x10339da5, 0x1035e8eb, 0x10383431, 0x103a7f77, 0x103ccabd, 0x103f1603, 0x10416149, 0x1043ac8e,
            0x1045f7d4, 0x10000000, 0x100125a3, 0x100370e9, 0x1005bc2f, 0x10080775, 0x100a52bb, 0x100c9e01
        ];
        uint256 c = _pickN("case", 32 + NFN + 3 * NFN + 1);
        bytes memory d;
        if (c < 32 + NFN) {
            uint256 sig = c < 32 ? reps[c] : uint32(_sel(c - 32)) + 1;
            if (c < 32) assert(((sig * 0x0df3) >> 0x1c) & 0x3e == 2 * c);
            for (uint256 f; f < NFN; f++) {
                assert(sig != uint32(_sel(f)));
            }
            d = bytes.concat(bytes4(uint32(sig)), _sym(0x104, "args"));
        } else if (c < 32 + 4 * NFN) {
            uint256 k = c - 32 - NFN;
            d = _cut(abi.encodePacked(_sel(k / 3)), 1 + k % 3);
        }
        (bool ok, bytes memory ret) = _equivValue(U_A, svm.createUint256("value"), d, d);
        _assertEmptyRevert(ok, ret);
    }

    // ================================================================ callvalue

    /// Any callvalue > 0 on each of the 23 selectors, with the bare selector or a symbolic head + 0x40 bytes;
    /// the swaps' path offset is 0, 2^64, 2^256 - 1 or the canonical one.
    function check_equiv_dispatch_callvalue() public {
        _initState();
        uint256 f = _pickN("function", NFN);
        uint256 value = svm.createUint256("value");
        vm.assume(value != 0);
        uint256 h = _headWords(f);
        uint256 shape = _pickN("shape", _isSwap(f) ? 5 : 2);
        bytes memory d = abi.encodePacked(_sel(f));
        if (shape == 1) {
            d = bytes.concat(d, _symHead(f), _sym(0x40, "tail"));
        } else if (shape > 1) {
            uint256[3] memory offs = [uint256(0), 1 << 64, type(uint256).max];
            d = bytes.concat(d, bytes32(offs[shape - 2]), _sym(32 * (h - 1) + 0x40, "args"));
        }
        (bool ok, bytes memory ret) = _equivValue(U_A, value, d, d);
        _assertEmptyRevert(ok, ret);
    }

    // ================================================================ short calldata

    /// Every calldata length from 4 (the selector) to one byte short of the static head, symbolic bytes (a
    /// swap's offset word is the canonical one): both revert with empty data.
    function _shortStep(uint256 f) internal {
        _initState();
        uint256 h = _headWords(f);
        uint256 len = 4 + _pickN("length", 32 * h);
        bytes memory d = _cut(bytes.concat(_sel(f), _symHead(f)), len);
        (bool ok, bytes memory ret) = _equiv(U_A, d, d);
        _assertEmptyRevert(ok, ret);
    }

    function check_equiv_dispatch_short_addLiquidity() public {
        _shortStep(F_ADD);
    }

    function check_equiv_dispatch_short_addLiquidityInternal() public {
        _shortStep(F_ADDI);
    }

    function check_equiv_dispatch_short_allowance() public {
        _shortStep(F_ALLOW);
    }

    function check_equiv_dispatch_short_approve() public {
        _shortStep(F_APPROVE);
    }

    function check_equiv_dispatch_short_balanceOf() public {
        _shortStep(F_BAL);
    }

    function check_equiv_dispatch_short_deposit() public {
        _shortStep(F_DEPOSIT);
    }

    function check_equiv_dispatch_short_isOperator() public {
        _shortStep(F_ISOP);
    }

    function check_equiv_dispatch_short_oracles() public {
        _shortStep(F_ORACLES);
    }

    function check_equiv_dispatch_short_poolId() public {
        _shortStep(F_POOLID);
    }

    function check_equiv_dispatch_short_pools() public {
        _shortStep(F_POOLS);
    }

    function check_equiv_dispatch_short_removeLiquidity() public {
        _shortStep(F_REM);
    }

    function check_equiv_dispatch_short_removeLiquidityInternal() public {
        _shortStep(F_REMI);
    }

    function check_equiv_dispatch_short_setOperator() public {
        _shortStep(F_SETOP);
    }

    function check_equiv_dispatch_short_supportsInterface() public {
        _shortStep(F_SUPPORTS);
    }

    function check_equiv_dispatch_short_swapExactIn() public {
        _shortStep(F_SWAPIN);
    }

    function check_equiv_dispatch_short_swapFromInternal() public {
        _shortStep(F_SWAPFROM);
    }

    function check_equiv_dispatch_short_swapInternal() public {
        _shortStep(F_SWAPINT);
    }

    function check_equiv_dispatch_short_swapToInternal() public {
        _shortStep(F_SWAPTO);
    }

    function check_equiv_dispatch_short_totalSupply() public {
        _shortStep(F_SUPPLY);
    }

    function check_equiv_dispatch_short_transfer() public {
        _shortStep(F_TRANSFER);
    }

    function check_equiv_dispatch_short_transferFrom() public {
        _shortStep(F_TRANSFERFROM);
    }

    function check_equiv_dispatch_short_withdraw() public {
        _shortStep(F_WITHDRAW);
    }

    // ================================================================ dirty words

    /// The 15 non-swap functions with an address, bool or bytes4 argument: every head word symbolic, at least
    /// one of them malformed (an address word with a bit above 160, setOperator's bool above 1,
    /// supportsInterface's bytes4 with a nonzero low byte), any trailing 0 or 0x21 bytes: both revert empty.
    function check_equiv_dispatch_dirty() public {
        _initState();
        uint8[15] memory fs = [
            uint8(F_ADD), uint8(F_ADDI), uint8(F_ALLOW), uint8(F_APPROVE), uint8(F_BAL), uint8(F_DEPOSIT),
            uint8(F_ISOP), uint8(F_POOLID), uint8(F_REM), uint8(F_REMI), uint8(F_SETOP), uint8(F_SUPPORTS),
            uint8(F_TRANSFER), uint8(F_TRANSFERFROM), uint8(F_WITHDRAW)
        ];
        uint256 f = fs[_pickN("function", 15)];
        uint256 h = _headWords(f);
        uint256 mask = _addrWords(f);
        bytes memory d = abi.encodePacked(_sel(f));
        bool bad;
        for (uint256 j; j < h; j++) {
            uint256 w = svm.createUint256("arg");
            d = bytes.concat(d, bytes32(w));
            if (mask & (1 << j) != 0) bad = _or(bad, w >> 160 != 0);
            if (f == F_SETOP && j == 1) bad = _or(bad, w > 1);
            if (f == F_SUPPORTS) bad = _or(bad, w << 32 != 0);
        }
        vm.assume(bad);
        if (_pickN("trailing", 2) == 1) d = bytes.concat(d, _sym(0x21, "tail"));
        (bool ok, bytes memory ret) = _equiv(U_A, d, d);
        _assertEmptyRevert(ok, ret);
    }

    /// swapExactIn / swapFromInternal with a dirty `to`: canonical path offset, symbolic count, two symbolic
    /// element words, every other word symbolic. Both revert empty (the decoder checks `to`).
    function check_equiv_dispatch_dirty_swapTo() public {
        _initState();
        uint256 f = _pickN("function", 2) == 0 ? F_SWAPIN : F_SWAPFROM;
        uint256 to = svm.createUint256("to");
        vm.assume(to >> 160 != 0);
        bytes memory d = bytes.concat(
            _sel(f), bytes32(uint256(0xa0)), _sym(0x40, "amounts"), bytes32(to), _sym(0x80, "deadlineCountPath")
        );
        (bool ok, bytes memory ret) = _equiv(U_A, d, d);
        _assertEmptyRevert(ok, ret);
    }

    /// The swaps' path (canonical offset, 2 or 3 elements) with a dirty path[0]; the other elements, amounts
    /// and deadline symbolic; `to` a symbolic clean address that is neither vault, or SELF. Both revert: Expired,
    /// InvalidReceiver (to = SELF), else empty (the decoder on access of path[0]).
    function check_equiv_dispatch_dirty_path0() public {
        _initState();
        uint256 f = F_SWAPIN + _pickN("function", 4);
        bytes memory tail = _dirtyPath0Tail();
        (uint256 toRef, uint256 toHuff, bool toIsSelf) = _pickTo(f == F_SWAPIN || f == F_SWAPFROM);
        uint256[3] memory nums =
            [svm.createUint256("amountIn"), svm.createUint256("amountOutMin"), svm.createUint256("deadline")];
        bytes memory dRef = _swapCalldata(f, toRef, nums, tail);
        bytes memory dHuff = _swapCalldata(f, toHuff, nums, tail);
        (bool ok, bytes memory ret) = _equiv(U_A, dRef, dHuff);
        assert(!ok);
        if (_and(block.timestamp <= nums[2], !toIsSelf)) assert(ret.length == 0);
    }

    /// count 2 or 3, a dirty path[0], the other elements symbolic
    function _dirtyPath0Tail() internal returns (bytes memory) {
        uint256 n = 2 + _pickN("pathLength", 2);
        uint256 p0 = svm.createUint256("path0");
        vm.assume(p0 >> 160 != 0);
        return bytes.concat(bytes32(n), bytes32(p0), _sym(32 * (n - 1), "path"));
    }

    /// `to` of a swap that has one: a symbolic clean address that is neither vault, or SELF (per side)
    function _pickTo(bool hasTo) internal returns (uint256 toRef, uint256 toHuff, bool toIsSelf) {
        if (!hasTo) return (0, 0, false);
        toIsSelf = _pickN("toIsSelf", 2) == 1;
        if (toIsSelf) {
            Addr memory to = Addr(U_SELF, 0);
            return (_w(to, false), _w(to, true), true);
        }
        toRef = svm.createUint(160, "to");
        vm.assume(toRef != uint160(refVault));
        vm.assume(toRef != uint160(huffVault));
        toHuff = toRef;
    }

    /// Canonical swap calldata: head (amountIn, amountOutMin, deadline from `nums`; `to` given), then the
    /// path (count and elements)
    function _swapCalldata(uint256 f, uint256 to, uint256[3] memory nums, bytes memory path)
        internal
        pure
        returns (bytes memory)
    {
        bool hasTo = f == F_SWAPIN || f == F_SWAPFROM;
        bytes memory head = bytes.concat(bytes32(uint256(hasTo ? 0xa0 : 0x80)), bytes32(nums[0]), bytes32(nums[1]));
        if (hasTo) head = bytes.concat(head, bytes32(to));
        return bytes.concat(_sel(f), head, bytes32(nums[2]), path);
    }

    /// path = [token, dirty] with token in T0, T1, T2, X; amount symbolic; deadline not expired; `to` = B. Both
    /// revert (whatever the debit or the pull of path[0] gives, then the decoder on access of path[1]).
    function check_equiv_dispatch_dirty_path1() public {
        _initState();
        uint256 f = F_SWAPIN + _pickN("function", 4);
        uint256 token = uint160(_addr(_pick("token", M_TOKENS), false));
        uint256 p1 = svm.createUint256("path1");
        vm.assume(p1 >> 160 != 0);
        bool hasTo = f == F_SWAPIN || f == F_SWAPFROM;
        uint256 deadline = svm.createUint256("deadline");
        vm.assume(block.timestamp <= deadline);
        bytes memory head = bytes.concat(
            bytes32(uint256(hasTo ? 0xa0 : 0x80)), bytes32(svm.createUint256("amountIn")), bytes32(uint256(0))
        );
        if (hasTo) head = bytes.concat(head, bytes32(uint256(uint160(B))));
        bytes memory d = bytes.concat(_sel(f), head, bytes32(deadline), bytes32(uint256(2)), bytes32(token), bytes32(p1));
        (bool ok,) = _equiv(U_A, d, d);
        assert(!ok);
    }

    // ================================================================ the address[] decoder

    /// The four swaps at calldata length 4 + 32 * head + 0x41 (197 bytes, or 229 with `to`): the path offset is
    /// every value from 0 to the length - 1 (split in chunks [lo, hi) of 48, one check each: a check with a
    /// few hundred paths outgrew the 16 GB cap), or, in the last chunk (hi = max), one of 2^64 - 1, 2^64,
    /// 2^255, 2^256 - 0x24, 2^256 - 1; the count and every other byte symbolic. Excluded: the decoder accepts,
    /// the path has 2 elements or more and the deadline has not passed (the swap body, other groups). So both
    /// see the decoder fail (empty revert) or pass (Expired, InvalidPath).
    function _pathDecodeStep(uint256 f, uint256 lo, uint256 hi) internal {
        _initState();
        uint256 h = _headWords(f);
        uint256 len = 4 + 32 * h + 0x41;
        bool last = hi == type(uint256).max;
        if (last) hi = len;
        uint256 i = lo + _pickN("offset", hi - lo + (last ? NBIG : 0));
        uint256[NBIG] memory big =
            [uint256(type(uint64).max), 1 << 64, 1 << 255, type(uint256).max - 0x23, type(uint256).max];
        uint256 off = i < hi ? i : big[i - hi];
        bytes memory d =
            _cut(bytes.concat(_sel(f), bytes32(off), _sym(32 * (h - 1) + 0x41, "args"), new bytes(64)), len);
        if (off < len) {
            uint256 deadline = _word(d, 4 + 32 * _deadlineWord(f));
            uint256 count = _word(d, 4 + off);
            // the reference decoder's checks pass: 4 + off + 32 + 32 * count <= len (the others follow)
            bool fits = off + 36 <= len ? count <= (len - 36 - off) / 32 : false;
            vm.assume(_or(block.timestamp > deadline, _or(count < 2, !fits)));
        }
        (bool ok,) = _equiv(U_A, d, d);
        assert(!ok);
    }

    function check_equiv_dispatch_pathDecode_swapExactIn_0() public {
        _pathDecodeStep(F_SWAPIN, 0, 48);
    }

    function check_equiv_dispatch_pathDecode_swapExactIn_1() public {
        _pathDecodeStep(F_SWAPIN, 48, 96);
    }

    function check_equiv_dispatch_pathDecode_swapExactIn_2() public {
        _pathDecodeStep(F_SWAPIN, 96, 144);
    }

    function check_equiv_dispatch_pathDecode_swapExactIn_3() public {
        _pathDecodeStep(F_SWAPIN, 144, 192);
    }

    function check_equiv_dispatch_pathDecode_swapExactIn_4() public {
        _pathDecodeStep(F_SWAPIN, 192, type(uint256).max);
    }

    function check_equiv_dispatch_pathDecode_swapFromInternal_0() public {
        _pathDecodeStep(F_SWAPFROM, 0, 48);
    }

    function check_equiv_dispatch_pathDecode_swapFromInternal_1() public {
        _pathDecodeStep(F_SWAPFROM, 48, 96);
    }

    function check_equiv_dispatch_pathDecode_swapFromInternal_2() public {
        _pathDecodeStep(F_SWAPFROM, 96, 144);
    }

    function check_equiv_dispatch_pathDecode_swapFromInternal_3() public {
        _pathDecodeStep(F_SWAPFROM, 144, 192);
    }

    function check_equiv_dispatch_pathDecode_swapFromInternal_4() public {
        _pathDecodeStep(F_SWAPFROM, 192, type(uint256).max);
    }

    function check_equiv_dispatch_pathDecode_swapInternal_0() public {
        _pathDecodeStep(F_SWAPINT, 0, 48);
    }

    function check_equiv_dispatch_pathDecode_swapInternal_1() public {
        _pathDecodeStep(F_SWAPINT, 48, 96);
    }

    function check_equiv_dispatch_pathDecode_swapInternal_2() public {
        _pathDecodeStep(F_SWAPINT, 96, 144);
    }

    function check_equiv_dispatch_pathDecode_swapInternal_3() public {
        _pathDecodeStep(F_SWAPINT, 144, type(uint256).max);
    }

    function check_equiv_dispatch_pathDecode_swapToInternal_0() public {
        _pathDecodeStep(F_SWAPTO, 0, 48);
    }

    function check_equiv_dispatch_pathDecode_swapToInternal_1() public {
        _pathDecodeStep(F_SWAPTO, 48, 96);
    }

    function check_equiv_dispatch_pathDecode_swapToInternal_2() public {
        _pathDecodeStep(F_SWAPTO, 96, 144);
    }

    function check_equiv_dispatch_pathDecode_swapToInternal_3() public {
        _pathDecodeStep(F_SWAPTO, 144, type(uint256).max);
    }

    // ================================================================ trailing bytes

    /// The 9 views with well-formed arguments and 1, 31, 32 or 64 symbolic trailing bytes: both succeed alike.
    function check_equiv_dispatch_trailing_views() public {
        _initState();
        uint256 v = _pickN("view", 9);
        bytes memory d;
        uint256 lp = _id(ID_P01);
        if (v == 0) d = abi.encodeWithSelector(IVault.MINIMUM_LIQUIDITY.selector);
        if (v == 1) d = abi.encodeWithSelector(IVault.allowance.selector, A, B, uint256(uint160(T0)));
        if (v == 2) d = abi.encodeWithSelector(IVault.balanceOf.selector, A, lp);
        if (v == 3) d = abi.encodeWithSelector(IVault.isOperator.selector, A, B);
        if (v == 4) d = abi.encodeWithSelector(IVault.oracles.selector, lp);
        if (v == 5) {
            d = abi.encodeWithSelector(
                IVault.poolId.selector, svm.createUint(160, "token0"), svm.createUint(160, "token1")
            );
        }
        if (v == 6) d = abi.encodeWithSelector(IVault.pools.selector, lp);
        if (v == 7) d = abi.encodeWithSelector(IVault.supportsInterface.selector, svm.createUint(32, "iid") << 224);
        if (v == 8) d = abi.encodeWithSelector(IVault.totalSupply.selector, lp);
        uint256[4] memory ts = [uint256(1), 31, 32, 64];
        d = bytes.concat(d, _sym(ts[_pickN("trailing", 4)], "trailing"));
        (bool ok,) = _equiv(U_A, d, d);
        assert(ok);
    }

    /// approve, setOperator and transfer from A to B (id T0, any amount / bool) with 1, 32 or 33 symbolic
    /// trailing bytes: the whole step is compared, writes included.
    function check_equiv_dispatch_trailing_writes() public {
        _initState();
        uint256 w = _pickN("function", 3);
        bytes memory d;
        uint256 id = uint160(T0);
        if (w == 0) d = abi.encodeWithSelector(IVault.approve.selector, B, id, svm.createUint256("amount"));
        if (w == 1) d = abi.encodeWithSelector(IVault.setOperator.selector, B, svm.createUint(1, "approved"));
        if (w == 2) d = abi.encodeWithSelector(IVault.transfer.selector, B, id, svm.createUint256("amount"));
        uint256[3] memory ts = [uint256(1), 32, 33];
        d = bytes.concat(d, _sym(ts[_pickN("trailing", 3)], "trailing"));
        _equiv(U_A, d, d);
    }

    /// The other 11 state-changing functions with well-formed arguments and 1, 32 or 33 symbolic trailing
    /// bytes, on a branch where the body reverts with a custom error right after decoding: Expired (liquidity
    /// and swaps: deadline passed; T0/T1, path [T0, T1], to = B), InvalidReceiver (transferFrom to address(0)),
    /// BalanceReadFailed (deposit of X), InsufficientBalance (withdraw of X > 0). Both revert with the same
    /// 4-byte error: the decoder accepted the trailing bytes on both.
    function check_equiv_dispatch_trailing_early() public {
        _initState();
        uint256 e = _pickN("function", 11);
        uint256 deadline = svm.createUint256("deadline");
        vm.assume(block.timestamp > deadline);
        uint256 a0 = svm.createUint256("a0");
        uint256 a1 = svm.createUint256("a1");
        bytes memory d;
        if (e == 0) d = abi.encodeWithSelector(IVault.addLiquidity.selector, T0, T1, a0, a1, a0, a1, deadline);
        if (e == 1) {
            d = abi.encodeWithSelector(IVault.addLiquidityInternal.selector, T0, T1, a0, a1, a0, a1, deadline);
        }
        if (e == 2) d = abi.encodeWithSelector(IVault.removeLiquidity.selector, T0, T1, a0, a1, a0, deadline);
        if (e == 3) {
            d = abi.encodeWithSelector(IVault.removeLiquidityInternal.selector, T0, T1, a0, a1, a0, deadline);
        }
        if (e >= 4 && e <= 7) d = _swapPathT0T1(F_SWAPIN + e - 4, a0, a1, deadline);
        if (e == 8) d = abi.encodeWithSelector(IVault.transferFrom.selector, A, address(0), a0, a1);
        if (e == 9) d = abi.encodeWithSelector(IVault.deposit.selector, X, a0);
        if (e == 10) {
            vm.assume(a0 != 0);
            d = abi.encodeWithSelector(IVault.withdraw.selector, X, a0);
        }
        uint256[3] memory ts = [uint256(1), 32, 33];
        d = bytes.concat(d, _sym(ts[_pickN("trailing", 3)], "trailing"));
        (bool ok, bytes memory ret) = _equiv(U_A, d, d);
        assert(!ok);
        assert(ret.length == 4);
    }

    /// canonical calldata of swap f with path [T0, T1], to = B
    function _swapPathT0T1(uint256 f, uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        internal
        pure
        returns (bytes memory)
    {
        address[] memory path = new address[](2);
        path[0] = T0;
        path[1] = T1;
        if (f == F_SWAPIN) {
            return abi.encodeWithSelector(IVault.swapExactIn.selector, path, amountIn, amountOutMin, B, deadline);
        }
        if (f == F_SWAPFROM) {
            return abi.encodeWithSelector(IVault.swapFromInternal.selector, path, amountIn, amountOutMin, B, deadline);
        }
        if (f == F_SWAPINT) {
            return abi.encodeWithSelector(IVault.swapInternal.selector, path, amountIn, amountOutMin, deadline);
        }
        return abi.encodeWithSelector(IVault.swapToInternal.selector, path, amountIn, amountOutMin, deadline);
    }
}

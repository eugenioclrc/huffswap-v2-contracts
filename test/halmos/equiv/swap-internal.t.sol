// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Equivalence of swapInternal(address[] path, uint256 amountIn, uint256 amountOutMin, uint256 deadline) between
/// the reference and the Huff vault (see README.md for the claim and VaultEquivBase for what _equiv asserts).
/// amountIn, amountOutMin and deadline are fully symbolic 256-bit words, the state is the symbolic R and I state,
/// so every check covers expired / not expired, zero amount, amountIn above uint112, insufficient internal
/// balance, empty or live pools, reserve overflow, minOut and credit overflow as branches of the same call.
///
/// HOP BOUND: paths have 0 to 3 elements (at most 2 hops). Path elements are universe tokens (T0, T1, T2, X)
/// or a dirty word (X with nonzero bits above 160); SELF, A, B and address(0) are never path elements.
contract EquivSwapInternalTest is VaultEquivBase {
    uint256 private constant M_LIVE = 0x38; // T0, T1, T2: the tokens of the live pools
    uint256 private constant M_EOAS = 0x03; // callers A, B
    uint256 private constant M_TOKEN_CALLERS = 0x38; // callers T0, T1, T2
    uint256 private constant M_SELF = 0x80; // caller SELF
    uint256 private constant NHEADER = 20; // cases of _headerCase

    // ================================================================ helpers

    function _swapStep(uint256 caller, Addr[] memory path, uint256 amountIn, uint256 minOut, uint256 deadline)
        internal
    {
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.swapInternal.selector, _words(path, false), amountIn, minOut, deadline),
            abi.encodeWithSelector(IVault.swapInternal.selector, _words(path, true), amountIn, minOut, deadline)
        );
    }

    /// n elements, each a live token (T0, T1, T2), one path each
    function _livePath(uint256 n) internal returns (Addr[] memory path) {
        path = new Addr[](n);
        for (uint256 k; k < n; k++) {
            path[k] = _pickAddr("pathElement", M_LIVE, false);
        }
    }

    /// n elements: the one at a symbolic index is X or a dirty word (X with high bits), the others live tokens
    function _badPath(uint256 n) internal returns (Addr[] memory path) {
        uint256 bad = _choice("badIndex", n);
        path = new Addr[](n);
        for (uint256 k; k < n; k++) {
            path[k] = k == bad ? _pickAddr("badElement", 1 << U_X, true) : _pickAddr("pathElement", M_LIVE, false);
        }
    }

    function _hops(uint256 callerMask, uint256 n, bool bad, uint256 amountIn, uint256 minOut, uint256 deadline)
        internal
    {
        _initState();
        uint256 caller = _pick("caller", callerMask);
        Addr[] memory path = bad ? _badPath(n) : _livePath(n);
        _routeHints(path, amountIn);
        _swapStep(caller, path, amountIn, minOut, deadline);
    }

    // ================================================================ arithmetic hints (tautologies)

    /// halmos first solves with mul / div of two symbolic words as uninterpreted functions and only falls back
    /// to full 256-bit semantics (where yices and z3 time out) when that abstract query is satisfiable. The
    /// reference's checked arithmetic and the post-state invariant then need a few nonlinear facts. Each
    /// vm.assume below is an instance of a lemma that holds for EVERY value of its variables (proof next to
    /// it), so it removes no state, input or behaviour: it only hands the solver the lemma instance on the
    /// same terms the vaults compute (congruence closes the abstract query).
    ///   L1  1 <= a <= 2^112-1               =>  (997 * a) / a == 997         (997a < 2^122: no wrap)
    ///   L2  1 <= r <= 2^112-1               =>  (1000 * r) / r == 1000       (1000r < 2^122: no wrap)
    ///   L3  1 <= rIn, rOut <= 2^112-1       =>  rIn * rOut != 0 (both orders) (product < 2^224: no wrap)
    ///   L4  L1, L3 guards, w = 997a, d = w + 1000 rIn, p = rOut * w:
    ///       p / w == rOut, p / rOut == w     (p < 2^234 and d < 2^123: no wrap)
    ///       p / d < rOut                     (w / (w + 1000 rIn) < 1 because 1000 rIn >= 1000)
    ///   L5  x * y == y * x for all x, y      (EVM mul is commutative mod 2^256)
    function _quoteHints(uint256 a, uint256 rIn, uint256 rOut) internal returns (uint256 out) {
        bool gA = _in112(a);
        bool gIn = _in112(rIn);
        bool gOut = _in112(rOut);
        (bool l1, bool l2, bool l3) = _lemmas123(a, rIn, rOut);
        bool l4;
        bool l5;
        (out, l4, l5) = _lemmas45(a, rIn, rOut);
        vm.assume(_or(!gA, l1));
        vm.assume(_or(!gIn, l2));
        vm.assume(_or(!_and(gIn, gOut), l3));
        vm.assume(_or(!_and(gA, _and(gIn, gOut)), l4));
        vm.assume(l5);
    }

    /// 1 <= x <= 2^112 - 1
    function _in112(uint256 x) internal pure returns (bool g) {
        assembly {
            g := and(iszero(iszero(x)), iszero(gt(x, 0xffffffffffffffffffffffffffff)))
        }
    }

    function _lemmas123(uint256 a, uint256 rIn, uint256 rOut) internal pure returns (bool l1, bool l2, bool l3) {
        assembly {
            l1 := eq(div(mul(997, a), a), 997)
            l2 := eq(div(mul(1000, rIn), rIn), 1000)
            l3 := and(iszero(iszero(mul(rIn, rOut))), iszero(iszero(mul(rOut, rIn))))
        }
    }

    function _lemmas45(uint256 a, uint256 rIn, uint256 rOut) internal pure returns (uint256 out, bool l4, bool l5) {
        assembly {
            let w := mul(997, a)
            let d := add(w, mul(1000, rIn))
            let p := mul(rOut, w)
            let q := mul(w, rOut)
            out := div(p, d)
            l4 := and(
                and(eq(div(p, w), rOut), eq(div(p, rOut), w)),
                and(and(eq(div(q, w), rOut), eq(div(q, rOut), w)), and(lt(out, rOut), lt(div(q, d), rOut)))
            )
            l5 := eq(p, q)
        }
    }

    /// L5 on the oracle terms of a pool's first update: (r1 << 112) / r0 and (r0 << 112) / r1 times the
    /// elapsed time (uint32 arithmetic), in both operand orders.
    function _twapHints(uint256 r0, uint256 r1, uint256 tsLast) internal {
        bool l5;
        assembly {
            let e := and(sub(timestamp(), tsLast), 0xffffffff)
            let q0 := div(shl(112, r1), r0)
            let q1 := div(shl(112, r0), r1)
            l5 := and(eq(mul(q0, e), mul(e, q0)), eq(mul(q1, e), mul(e, q1)))
        }
        vm.assume(l5);
    }

    /// The live pool of a hop and its direction; live is false for X, equal tokens or a dirty word (the swap
    /// reverts there and no later hop runs).
    function _hopPool(Addr memory tIn, Addr memory tOut) internal pure returns (bool live, uint256 p, bool zeroForOne) {
        if (tIn.u == tOut.u || tIn.u < U_T0 || tIn.u > U_T2 || tOut.u < U_T0 || tOut.u > U_T2) return (false, 0, false);
        zeroForOne = tIn.u < tOut.u;
        (uint256 lo, uint256 hi) = zeroForOne ? (tIn.u, tOut.u) : (tOut.u, tIn.u);
        p = lo == U_T0 ? (hi == U_T1 ? P_01 : P_02) : P_12;
        live = true;
    }

    /// The hints along a path: the hop quotes on the reserves as the route leaves them (a pool swapped twice
    /// is quoted on its updated reserves), starting from the reference's pre-state.
    function _routeHints(Addr[] memory path, uint256 amountIn) internal {
        uint256[2][3] memory r;
        bool[3] memory seen;
        uint256 a = amountIn;
        for (uint256 k; k + 1 < path.length; k++) {
            (bool live, uint256 p, bool zeroForOne) = _hopPool(path[k], path[k + 1]);
            if (!live) return;
            if (!seen[p]) {
                uint256 tsLast;
                (r[p][0], r[p][1], tsLast) = _refReserves(p);
                _twapHints(r[p][0], r[p][1], tsLast);
                seen[p] = true;
            }
            uint256 i = zeroForOne ? 0 : 1;
            uint256 out = _quoteHints(a, r[p][i], r[p][1 - i]);
            unchecked {
                r[p][i] += a;
                r[p][1 - i] -= out;
            }
            a = out;
        }
    }

    // ================================================================ path length 0 and 1: InvalidPath / Expired

    /// any caller, length 0 or 1, the element (length 1) any token or a dirty word
    function check_equiv_swapInternal_short(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _initState();
        uint256 caller = _pickCaller();
        // concrete length per path (halmos needs concrete allocation sizes)
        Addr[] memory path;
        if (_choice("length", 2) == 0) {
            path = new Addr[](0);
        } else {
            path = new Addr[](1);
            path[0] = _pickAddr("pathElement", M_TOKENS, true);
        }
        _swapStep(caller, path, amountIn, minOut, deadline);
    }

    /// swapInternal is nonpayable, and the Huff dispatcher reaches it before any callvalue test (the decoder
    /// tests it): any caller, a live one-hop path, any nonzero value
    function check_equiv_swapInternal_value(uint256 value, uint256 amountIn, uint256 minOut, uint256 deadline)
        public
    {
        _initState();
        vm.assume(value != 0);
        uint256 caller = _pickCaller();
        Addr[] memory path = _livePath(2);
        _equivValue(
            caller,
            value,
            abi.encodeWithSelector(IVault.swapInternal.selector, _words(path, false), amountIn, minOut, deadline),
            abi.encodeWithSelector(IVault.swapInternal.selector, _words(path, true), amountIn, minOut, deadline)
        );
    }

    // ================================================================ one hop (length 2)

    /// live tokens at both positions (9 pairs: the 6 live directed pools and the 3 equal pairs)
    function check_equiv_swapInternal_hop1_eoa(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(M_EOAS, 2, false, amountIn, minOut, deadline);
    }

    function check_equiv_swapInternal_hop1_tokenCaller(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(M_TOKEN_CALLERS, 2, false, amountIn, minOut, deadline);
    }

    function check_equiv_swapInternal_hop1_self(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(M_SELF, 2, false, amountIn, minOut, deadline);
    }

    /// X or a dirty word at index 0 or 1, a live token at the other; any caller
    function check_equiv_swapInternal_hop1_bad(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(M_CALLERS, 2, true, amountIn, minOut, deadline);
    }

    // ================================================================ two hops (length 3)
    // The hop arithmetic does not involve the caller: the caller only names the two balance keys of the debit
    // and the credit, which the one-hop checks cover for every caller (A, B, T0, T1, T2, SELF). The two-hop
    // checks use caller A and caller SELF (the address that differs between the two sides).

    /// live tokens at the three positions: A->B->C, A->B->A and every equal neighbour (27 paths), caller A
    function check_equiv_swapInternal_hop2_A(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(1 << U_A, 3, false, amountIn, minOut, deadline);
    }

    /// the same 27 paths, caller SELF
    function check_equiv_swapInternal_hop2_self(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(M_SELF, 3, false, amountIn, minOut, deadline);
    }

    /// X or a dirty word at index 0, 1 or 2, live tokens elsewhere (54 paths), caller A
    function check_equiv_swapInternal_hop2_bad_A(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _hops(1 << U_A, 3, true, amountIn, minOut, deadline);
    }

    // ================================================================ malformed / non-canonical calldata

    /// Hand-built calldata, the same bytes on both sides (caller A, no SELF in it). Offsets and lengths are
    /// concrete (halmos needs concrete calldata positions); amountIn, minOut, deadline stay symbolic where the
    /// case does not reuse their words.
    function check_equiv_swapInternal_header(uint256 amountIn, uint256 minOut, uint256 deadline) public {
        _initState();
        Addr[] memory path = new Addr[](2);
        path[0] = Addr(U_T0, 0);
        path[1] = Addr(U_T1, 0);
        _routeHints(path, amountIn);
        _routeHints(path, 2);
        bytes memory data = _headerCase(_choice("headerCase", NHEADER), amountIn, minOut, deadline);
        _equiv(U_A, data, data);
    }

    function _headerCase(uint256 c, uint256 amountIn, uint256 minOut, uint256 deadline)
        internal
        returns (bytes memory)
    {
        bytes4 sel = IVault.swapInternal.selector;
        uint256 t0 = uint160(T0);
        uint256 t1 = uint160(T1);
        bytes memory head = abi.encodePacked(sel, uint256(0x80), amountIn, minOut, deadline);
        // too short: the head ends before the deadline word / one byte into it
        if (c == 0) return abi.encodePacked(sel, uint256(0x80), amountIn, minOut);
        if (c == 1) return abi.encodePacked(sel, uint256(0x80), amountIn, minOut, bytes31(bytes32(deadline)));
        // length too large: 2^64, 2^64 - 1 (passes the size test, fails the bounds test), 2^251 (32 * length
        // wraps to 0), 2^256 - 1, 3 with only 2 elements present
        if (c == 2) return abi.encodePacked(head, uint256(1) << 64, t0, t1);
        if (c == 3) return abi.encodePacked(head, (uint256(1) << 64) - 1, t0, t1);
        if (c == 4) return abi.encodePacked(head, uint256(1) << 251, t0, t1);
        if (c == 5) return abi.encodePacked(head, type(uint256).max, t0, t1);
        if (c == 6) return abi.encodePacked(head, uint256(3), t0, t1);
        // the last element one byte short
        if (c == 7) return abi.encodePacked(head, uint256(2), t0, bytes31(bytes32(t1)));
        // valid, non-canonical: trailing bytes; a gap word before the array; a misaligned array (offset 0x81)
        if (c == 8) return abi.encodePacked(head, uint256(2), t0, t1, bytes5(0x0102030405));
        if (c == 9) {
            return abi.encodePacked(
                sel, uint256(0xa0), amountIn, minOut, deadline, svm.createUint256("gap"), uint256(2), t0, t1
            );
        }
        if (c == 10) {
            return abi.encodePacked(sel, uint256(0x81), amountIn, minOut, deadline, bytes1(0x77), uint256(2), t0, t1);
        }
        // offset too large: 2^64 - 1 (passes the size test, the length word is outside calldata), 2^64,
        // 2^256 - 0x24 and 2^256 - 4 (offset + 0x24 wraps)
        if (c == 11) return abi.encodePacked(sel, (uint256(1) << 64) - 1, amountIn, minOut, deadline, uint256(2), t0, t1);
        if (c == 12) return abi.encodePacked(sel, uint256(1) << 64, amountIn, minOut, deadline, uint256(2), t0, t1);
        if (c == 13) {
            return abi.encodePacked(sel, type(uint256).max - 0x23, amountIn, minOut, deadline, uint256(2), t0, t1);
        }
        if (c == 14) {
            return abi.encodePacked(sel, type(uint256).max - 3, amountIn, minOut, deadline, uint256(2), t0, t1);
        }
        // the array overlaps the head: offset 0x20 makes amountIn the length (2) and minOut, deadline the
        // elements (T0, T1); offset 0x60 makes deadline the length (2)
        if (c == 15) return abi.encodePacked(sel, uint256(0x20), uint256(2), t0, t1, uint256(2), t0, t1);
        if (c == 16) return abi.encodePacked(sel, uint256(0x60), amountIn, minOut, uint256(2), t0, t1);
        // the length word half present; absent
        if (c == 17) return abi.encodePacked(head, bytes16(0));
        if (c == 18) return head;
        // empty array: InvalidPath (or Expired)
        return abi.encodePacked(head, uint256(0));
    }
}

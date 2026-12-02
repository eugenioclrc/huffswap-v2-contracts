// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {NRET, RET_TRUE, BAL_OK} from "./EquivToken.sol";

/// Group swap-from-internal: swapFromInternal(path, amountIn, amountOutMin, to, deadline). The input is debited
/// from the caller's internal balance, the output pushed to `to` with the token's transfer.
/// Every check is one relational step (VaultEquivBase._equiv) from a symbolic R and I state, with amountIn,
/// amountOutMin and deadline free 256-bit words (block.timestamp is symbolic in _initState). Slices:
///   _shortPath:      any caller, a path of 0 or 1 element (T0, T1, T2, X or dirty), to over every holder or
///                    dirty: dirty to (decoder) before Expired before InvalidPath before InvalidReceiver
///   _deadPair:       caller A, path [p0, p1] over T0, T1, T2, X, address(0) or dirty (the lowest of them,
///                    address(0), with symbolic bits above 160), every pair that is NOT a live pool (no
///                    quote runs: dirty element, X pools, (t, t) pools, address(0)); to in {B, SELF}
///   _1hop_<caller>:  one caller, path [a, b] over the 6 ordered live pairs (P01, P02, P12 both ways), to B
///   _to:             caller A, path [T0, T1], to over every holder (address(0), the caller, the tokens, SELF)
///                    or dirty
///   _push:           caller A, path [T0, T1], to B, T1's transfer return mode (every RET_*) and word symbolic
///   _2hop_<pair>:    caller A, to B, path [a, b, c] with [a, b] one live pair and c over T0, T1, T2, X,
///                    address(0) or dirty: both live 2-hop paths (one of them back through the same pool), the
///                    dead second hops, the dirty third element read after the first hop
///   _2hopDeadFirst:  caller A, to B, path [p0, p1, c]: [p0, p1] as in _deadPair, c in {T2, dirty T2}: the first
///                    hop fails before path[2] is read
/// The checks with live hops first assume the arithmetic hints (_routeHints): instances of lemmas that hold
/// for every value (tautologies, proofs next to them), so they remove no state or input; they only let the
/// solver close halmos's abstract mul / div queries.
/// Bound: paths of at most 3 elements (2 hops). Standard tokens except in _push.
contract EquivSwapFromInternalTest is VaultEquivBase {
    /// path elements: T0, T1, T2, X and address(0) (a token argument only where every call reverts: its pools
    /// do not exist and no one holds its id)
    uint256 internal constant M_PATH = M_TOKENS | (1 << U_ZERO);

    // ---------------------------------------------------------------- helpers

    function _fixed(uint256 u) internal pure returns (Addr memory a) {
        a.u = u;
    }

    function _path2(Addr memory p0, Addr memory p1) internal pure returns (Addr[] memory p) {
        p = new Addr[](2);
        p[0] = p0;
        p[1] = p1;
    }

    function _path3(Addr memory p0, Addr memory p1, Addr memory p2) internal pure returns (Addr[] memory p) {
        p = new Addr[](3);
        p[0] = p0;
        p[1] = p1;
        p[2] = p2;
    }

    function _fromInternal(
        uint256 caller,
        Addr[] memory path,
        uint256 amountIn,
        uint256 amountOutMin,
        Addr memory to,
        uint256 deadline
    ) internal {
        _equiv(
            caller,
            abi.encodeWithSelector(
                IVault.swapFromInternal.selector, _words(path, false), amountIn, amountOutMin, _w(to, false), deadline
            ),
            abi.encodeWithSelector(
                IVault.swapFromInternal.selector, _words(path, true), amountIn, amountOutMin, _w(to, true), deadline
            )
        );
    }

    /// live pair k (a pool with a symbolic state): 0 T0>T1, 1 T1>T0, 2 T0>T2, 3 T2>T0, 4 T1>T2, 5 T2>T1
    function _livePair(uint256 k) internal pure returns (uint256 a, uint256 b) {
        if (k == 0) return (U_T0, U_T1);
        if (k == 1) return (U_T1, U_T0);
        if (k == 2) return (U_T0, U_T2);
        if (k == 3) return (U_T2, U_T0);
        if (k == 4) return (U_T1, U_T2);
        if (k == 5) return (U_T2, U_T1);
        revert("no such live pair");
    }

    function _isToken(Addr memory a) internal pure returns (bool) {
        return a.hi == 0 && (a.u == U_T0 || a.u == U_T1 || a.u == U_T2);
    }

    /// [p0, p1] over M_PATH or dirty, minus the 6 live pairs (one halmos path per remaining pair)
    function _pickDeadPair() internal returns (Addr memory p0, Addr memory p1) {
        p0 = _pickAddr("path0", M_PATH, true);
        p1 = _pickAddr("path1", M_PATH, true);
        vm.assume(!(_isToken(p0) && _isToken(p1) && p0.u != p1.u));
    }

    // ---------------------------------------------------------------- arithmetic hints (tautologies)
    // Copied from swap-internal.t.sol (same lemmas, same proofs). halmos first solves with mul / div of two
    // symbolic words as uninterpreted functions and only falls back to full 256-bit semantics (where the
    // solvers time out) when that abstract query is satisfiable. Each vm.assume below is an instance of a lemma
    // that holds for EVERY value of its variables, so it removes no state, input or behaviour: it only hands
    // the solver the lemma instance on the terms the vaults compute.
    //   L1  1 <= a <= 2^112-1               =>  (997 * a) / a == 997         (997a < 2^122: no wrap)
    //   L2  1 <= r <= 2^112-1               =>  (1000 * r) / r == 1000       (1000r < 2^122: no wrap)
    //   L3  1 <= rIn, rOut <= 2^112-1       =>  rIn * rOut != 0 (both orders) (product < 2^224: no wrap)
    //   L4  L1, L3 guards, w = 997a, d = w + 1000 rIn, p = rOut * w:
    //       p / w == rOut, p / rOut == w     (p < 2^234 and d < 2^123: no wrap)
    //       p / d < rOut                     (w / (w + 1000 rIn) < 1 because 1000 rIn >= 1000)
    //   L5  x * y == y * x for all x, y      (EVM mul is commutative mod 2^256)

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

    /// The live pool of a hop and its direction; live is false for X, address(0), equal tokens or a dirty
    /// word (the swap reverts there and no later hop runs).
    function _hopPool(Addr memory tIn, Addr memory tOut) internal pure returns (bool live, uint256 p, bool zeroForOne) {
        if (tIn.hi != 0 || tOut.hi != 0) return (false, 0, false);
        if (tIn.u == tOut.u || tIn.u < U_T0 || tIn.u > U_T2 || tOut.u < U_T0 || tOut.u > U_T2) return (false, 0, false);
        zeroForOne = tIn.u < tOut.u;
        (uint256 lo, uint256 hi) = zeroForOne ? (tIn.u, tOut.u) : (tOut.u, tIn.u);
        p = lo == U_T0 ? (hi == U_T1 ? P_01 : P_02) : P_12;
        live = true;
    }

    /// The hints along a path, the first hop on amount a, from the reference's pre-state; a pool swapped twice
    /// is quoted on its updated reserves.
    function _routeHints(Addr[] memory path, uint256 a) internal {
        uint256[2][3] memory r;
        bool[3] memory seen;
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

    /// The step on a path with live hops: the hints first, then the relational step.
    function _hinted(
        uint256 caller,
        Addr[] memory path,
        uint256 amountIn,
        uint256 amountOutMin,
        Addr memory to,
        uint256 deadline
    ) internal {
        _routeHints(path, amountIn);
        _fromInternal(caller, path, amountIn, amountOutMin, to, deadline);
    }

    // ---------------------------------------------------------------- reverts before any quote

    function check_equiv_swapFromInternal_shortPath(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        uint256 caller = _pickCaller();
        // a concrete length on each halmos path (a symbolic allocation size makes every later step slow)
        Addr[] memory path;
        if (_choice("pathLength", 2) == 0) {
            path = new Addr[](0);
        } else {
            path = new Addr[](1);
            path[0] = _pickAddr("path0", M_TOKENS, true);
        }
        _fromInternal(caller, path, amountIn, amountOutMin, _pickAddr("to", M_HOLDERS, true), deadline);
    }

    function check_equiv_swapFromInternal_deadPair(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        Addr memory to = _fixed(_choice("toIsSelf", 2) == 0 ? U_B : U_SELF);
        _fromInternal(U_A, _path2(p0, p1), amountIn, amountOutMin, to, deadline);
    }

    function check_equiv_swapFromInternal_2hopDeadFirst(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        Addr memory p2 = _pickAddr("path2", 1 << U_T2, true);
        _fromInternal(U_A, _path3(p0, p1, p2), amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    // ---------------------------------------------------------------- one hop through a live pool

    function _1hop(uint256 caller, uint256 amountIn, uint256 amountOutMin, uint256 deadline) internal {
        _initState();
        (uint256 a, uint256 b) = _livePair(_choice("pair", 6));
        _hinted(caller, _path2(_fixed(a), _fixed(b)), amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapFromInternal_1hop_A(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _1hop(U_A, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_1hop_B(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _1hop(U_B, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_1hop_T0(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _1hop(U_T0, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_1hop_T1(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _1hop(U_T1, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_1hop_T2(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _1hop(U_T2, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_1hop_SELF(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _1hop(U_SELF, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_to(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        Addr memory to = _pickAddr("to", M_HOLDERS, true);
        _hinted(U_A, _path2(_fixed(U_T0), _fixed(U_T1)), amountIn, amountOutMin, to, deadline);
    }

    function check_equiv_swapFromInternal_push(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _setTokenModes(U_T1, RET_TRUE, _choice("transferMode", NRET), BAL_OK);
        _setTokenWord(U_T1, svm.createUint256("returnWord"));
        _hinted(U_A, _path2(_fixed(U_T0), _fixed(U_T1)), amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    // ---------------------------------------------------------------- two hops

    function _2hop(uint256 k, uint256 amountIn, uint256 amountOutMin, uint256 deadline) internal {
        _initState();
        (uint256 a, uint256 b) = _livePair(k);
        Addr memory c = _pickAddr("path2", M_PATH, true);
        _hinted(U_A, _path3(_fixed(a), _fixed(b), c), amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapFromInternal_2hop_01(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(0, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_2hop_10(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(1, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_2hop_02(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(2, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_2hop_20(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(3, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_2hop_12(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(4, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapFromInternal_2hop_21(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _2hop(5, amountIn, amountOutMin, deadline);
    }
}

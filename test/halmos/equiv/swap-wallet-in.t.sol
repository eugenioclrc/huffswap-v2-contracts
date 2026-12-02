// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {NRET, NBAL, RET_TRUE, BAL_OK} from "./EquivToken.sol";

/// Group swap-wallet-in: swapExactIn(path, amountIn, amountOutMin, to, deadline) and
/// swapToInternal(path, amountIn, amountOutMin, deadline): the input is pulled from the caller's wallet (what
/// arrived, capped at amountIn, is swapped), the output pushed to `to` / credited to the caller.
/// Every check is one relational step (VaultEquivBase._equiv) from a symbolic R and I state, with amountIn,
/// amountOutMin and deadline free 256-bit words (block.timestamp is symbolic in _initState). <F> is either function.
///   <F>_shortPath:     any caller, a path of 0 or 1 element (T0, T1, T2, X or dirty); swapExactIn: to over every
///                      holder or dirty (decoder, Expired, InvalidPath, InvalidReceiver in the reference's order)
///   <F>_deadPair:      caller A, path [p0, p1] over T0, T1, T2, X, address(0) or dirty, every pair that is NOT a
///                      live pool (pull failures: no-code X / address(0) balanceOf; dirty elements; X pools,
///                      (t, t) pools); swapExactIn: to in {B, SELF}
///   <F>_1hop_A:        caller A, path [a, b] over the 6 ordered live pairs (P01, P02, P12 both ways)
///   <F>_1hop_callers:  callers B, T0, T1, T2, SELF, path [T0, T1] (zeroForOne) or [T2, T1] (oneForZero)
///   <F>_2hop_<ab>:     caller A, path [a, b, c], [a, b] one live pair and c over T0, T1, T2, X, address(0) or
///                      dirty: the live 2-hop paths (one back through the same pool), dead second hops, the dirty
///                      third element read after the first hop
///   <F>_2hopDeadFirst: caller A, path [p0, p1, c], [p0, p1] as in _deadPair, c in {T2, dirty}
///   <F>_tokenIn_*:     caller A, path [T0, T1], one family of T0's behaviour knobs symbolic (see below)
///   swapExactIn_to:    caller A, path [T0, T1], to over every holder (address(0), the caller, the tokens, SELF)
///                      or dirty
///   swapExactIn_push:  caller A, path [T0, T1], to B, T1's transfer return mode (every RET_*) and word symbolic
/// Bound: paths of at most 3 elements (2 hops).
contract EquivSwapWalletInTest is VaultEquivBase {
    /// path elements: T0, T1, T2, X and address(0) (a token argument only where every call reverts: its pools
    /// do not exist, it has no code and no one holds its id)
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

    function _toInternal(uint256 caller, Addr[] memory path, uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        internal
    {
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.swapToInternal.selector, _words(path, false), amountIn, amountOutMin, deadline),
            abi.encodeWithSelector(IVault.swapToInternal.selector, _words(path, true), amountIn, amountOutMin, deadline)
        );
    }

    function _exactIn(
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
                IVault.swapExactIn.selector, _words(path, false), amountIn, amountOutMin, _w(to, false), deadline
            ),
            abi.encodeWithSelector(
                IVault.swapExactIn.selector, _words(path, true), amountIn, amountOutMin, _w(to, true), deadline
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

    /// a path of 0 or 1 element; its element over the tokens or dirty
    function _pickShortPath() internal returns (Addr[] memory p) {
        if (_choice("pathLength", 2) == 0) return new Addr[](0);
        p = new Addr[](1);
        p[0] = _pickAddr("path0", M_TOKENS, true);
    }

    /// a live pair (one path each) as a path of two
    function _pickLivePath2() internal returns (Addr[] memory) {
        (uint256 a, uint256 b) = _livePair(_choice("pair", 6));
        return _path2(_fixed(a), _fixed(b));
    }

    /// live pair k, then c over M_PATH or dirty
    function _pickPath3(uint256 k) internal returns (Addr[] memory) {
        (uint256 a, uint256 b) = _livePair(k);
        return _path3(_fixed(a), _fixed(b), _pickAddr("path2", M_PATH, true));
    }

    /// callers other than A for the caller slices
    uint256 internal constant M_OTHER_CALLERS = M_CALLERS & ~uint256(1 << U_A);

    /// [T0, T1] or [T2, T1]: both hop directions
    function _pickDirPath() internal returns (Addr[] memory) {
        return _choice("direction", 2) == 0 ? _path2(_fixed(U_T0), _fixed(U_T1)) : _path2(_fixed(U_T2), _fixed(U_T1));
    }

    // ---------------------------------------------------------------- arithmetic hints (tautologies)
    // Copied from swap-internal.t.sol (same lemmas, same proofs): halmos first solves with mul / div of two
    // symbolic words as uninterpreted functions; each vm.assume below is an instance of a lemma that holds for
    // EVERY value of its variables, so it removes no state, input or behaviour, it only hands the solver the
    // lemma instance on the terms the vaults compute.
    //   L1  1 <= a <= 2^112-1               =>  (997 * a) / a == 997         (997a < 2^122: no wrap)
    //   L2  1 <= r <= 2^112-1               =>  (1000 * r) / r == 1000       (1000r < 2^122: no wrap)
    //   L3  1 <= rIn, rOut <= 2^112-1       =>  rIn * rOut != 0 (both orders) (product < 2^224: no wrap)
    //   L4  L1, L3 guards, w = 997a, d = w + 1000 rIn, p = rOut * w:
    //       p / w == rOut, p / rOut == w     (p < 2^234 and d < 2^123: no wrap)
    //       p / d < rOut                     (w / (w + 1000 rIn) < 1 because 1000 rIn >= 1000)
    //   L5  x * y == y * x for all x, y      (EVM mul is commutative mod 2^256)
    // The hop amount a is given as a term of the test (amountIn for a standard token): when the vaults compute
    // the same value through another term, the solver closes the gap by congruence.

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

    /// L5 on the oracle terms of a pool's first update, both operand orders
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

    /// the live pool of a hop and its direction; live is false for X, equal tokens or a dirty word
    function _hopPool(Addr memory tIn, Addr memory tOut) internal pure returns (bool live, uint256 p, bool zeroForOne) {
        if (tIn.hi != 0 || tOut.hi != 0) return (false, 0, false);
        if (tIn.u == tOut.u || tIn.u < U_T0 || tIn.u > U_T2 || tOut.u < U_T0 || tOut.u > U_T2) return (false, 0, false);
        zeroForOne = tIn.u < tOut.u;
        (uint256 lo, uint256 hi) = zeroForOne ? (tIn.u, tOut.u) : (tOut.u, tIn.u);
        p = lo == U_T0 ? (hi == U_T1 ? P_01 : P_02) : P_12;
        live = true;
    }

    /// the hints along a path, the first hop on amount a; a pool swapped twice is quoted on its updated reserves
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

    // ---------------------------------------------------------------- swapToInternal

    function check_equiv_swapToInternal_shortPath(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _toInternal(_pickCaller(), _pickShortPath(), amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_deadPair(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        _toInternal(U_A, _path2(p0, p1), amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hopDeadFirst(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        Addr memory p2 = _pickAddr("path2", 1 << U_T2, true);
        _toInternal(U_A, _path3(p0, p1, p2), amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_1hop_A(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        Addr[] memory path = _pickLivePath2();
        _routeHints(path, amountIn);
        _toInternal(U_A, path, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_1hop_callers(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        uint256 caller = _pick("caller", M_OTHER_CALLERS);
        Addr[] memory path = _pickDirPath();
        _routeHints(path, amountIn);
        _toInternal(caller, path, amountIn, amountOutMin, deadline);
    }

    function _toInternal2hop(uint256 k, uint256 amountIn, uint256 amountOutMin, uint256 deadline) internal {
        _initState();
        Addr[] memory path = _pickPath3(k);
        _routeHints(path, amountIn);
        _toInternal(U_A, path, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_01(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(0, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_10(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(1, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_02(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(2, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_20(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(3, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_12(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(4, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_2hop_21(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _toInternal2hop(5, amountIn, amountOutMin, deadline);
    }

    // ---------------------------------------------------------------- swapExactIn

    function check_equiv_swapExactIn_shortPath(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        uint256 caller = _pickCaller();
        Addr[] memory path = _pickShortPath();
        _exactIn(caller, path, amountIn, amountOutMin, _pickAddr("to", M_HOLDERS, true), deadline);
    }

    function check_equiv_swapExactIn_deadPair(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        Addr memory to = _fixed(_choice("toIsSelf", 2) == 0 ? U_B : U_SELF);
        _exactIn(U_A, _path2(p0, p1), amountIn, amountOutMin, to, deadline);
    }

    function check_equiv_swapExactIn_2hopDeadFirst(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        (Addr memory p0, Addr memory p1) = _pickDeadPair();
        Addr memory p2 = _pickAddr("path2", 1 << U_T2, true);
        _exactIn(U_A, _path3(p0, p1, p2), amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapExactIn_1hop_A(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        Addr[] memory path = _pickLivePath2();
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapExactIn_1hop_callers(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        uint256 caller = _pick("caller", M_OTHER_CALLERS);
        Addr[] memory path = _pickDirPath();
        _routeHints(path, amountIn);
        _exactIn(caller, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function _exactIn2hop(uint256 k, uint256 amountIn, uint256 amountOutMin, uint256 deadline) internal {
        _initState();
        Addr[] memory path = _pickPath3(k);
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapExactIn_2hop_01(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(0, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_2hop_10(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(1, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_2hop_02(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(2, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_2hop_20(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(3, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_2hop_12(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(4, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_2hop_21(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _exactIn2hop(5, amountIn, amountOutMin, deadline);
    }

    /// receivers: address(0) (allowed: the push succeeds), A (the caller), B, the tokens, SELF (InvalidReceiver),
    /// dirty (decoder)
    function check_equiv_swapExactIn_to(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        Addr memory to = _pickAddr("to", M_HOLDERS, true);
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, to, deadline);
    }

    /// the output push: T1's transfer in every RET_* mode (revert, false, garbage word, short, long, nothing)
    /// with any word; a standard transfer also fails when the vault holds less than amountOut
    function check_equiv_swapExactIn_push(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _setTokenModes(U_T1, RET_TRUE, _choice("transferMode", NRET), BAL_OK);
        _setTokenWord(U_T1, svm.createUint256("returnWord"));
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    // ---------------------------------------------------------------- input token behaviours (T0, path [T0, T1])
    // One knob family per slice, the others standard (a fully symbolic token ran out of the 16 GB cap):
    //   tf:   transferFrom returns any RET_* mode with any word (false, garbage, short, long, revert, nothing)
    //   bal:  balanceOf in any BAL_* mode (revert, short, empty, long, revert above a symbolic threshold, so
    //         the reads before and after the pull can differ)
    //   flow: fee withheld and extra inflow, both any 256-bit value (fee-on-transfer, everything withheld,
    //         balance drop, third-party inflow above amountIn: capped). The hop amount is what arrived,
    //         capped: the hints are given on that term.

    function _tokenInTf() internal {
        _setTokenModes(U_T0, _choice("transferFromMode", NRET), RET_TRUE, BAL_OK);
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
    }

    function _tokenInBal() internal {
        _setTokenModes(U_T0, RET_TRUE, RET_TRUE, _choice("balanceOfMode", NBAL));
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        _setTokenThreshold(U_T0, svm.createUint256("balanceThreshold"));
    }

    /// sets the flows and returns the hop amount of a successful pull: min(amountIn + extra - fee, amountIn)
    /// (the token's checked arithmetic makes the sum exact whenever the pull succeeds)
    function _tokenInFlow(uint256 amountIn) internal returns (uint256 received) {
        uint256 fee = svm.createUint256("fee");
        uint256 extra = svm.createUint256("extra");
        _setTokenFlows(U_T0, fee, extra);
        assembly {
            let d := sub(add(amountIn, extra), fee)
            received := xor(amountIn, mul(xor(amountIn, d), lt(d, amountIn)))
        }
    }

    function check_equiv_swapToInternal_tokenIn_tf(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _tokenInTf();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _toInternal(U_A, path, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_tokenIn_bal(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _tokenInBal();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _toInternal(U_A, path, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapToInternal_tokenIn_flow(uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        public
    {
        _initState();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, _tokenInFlow(amountIn));
        _toInternal(U_A, path, amountIn, amountOutMin, deadline);
    }

    function check_equiv_swapExactIn_tokenIn_tf(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _tokenInTf();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapExactIn_tokenIn_bal(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        _tokenInBal();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, amountIn);
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }

    function check_equiv_swapExactIn_tokenIn_flow(uint256 amountIn, uint256 amountOutMin, uint256 deadline) public {
        _initState();
        Addr[] memory path = _path2(_fixed(U_T0), _fixed(U_T1));
        _routeHints(path, _tokenInFlow(amountIn));
        _exactIn(U_A, path, amountIn, amountOutMin, _fixed(U_B), deadline);
    }
}

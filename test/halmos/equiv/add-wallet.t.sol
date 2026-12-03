// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {RET_TRUE, RET_WORD, RET_REVERT, NRET, BAL_OK, BAL_REVERT, BAL_REVERT_ABOVE, NBAL} from "./EquivToken.sol";

/// Facts of EVM arithmetic for the addLiquidity terms, each true for EVERY value of its variables (proofs in the
/// comments; AddWalletLemmasFuzz.t.sol fuzzes them). halmos models a MUL / DIV of two symbolic words as the
/// uninterpreted f_evm_bvmul_256 / f_evm_bvudiv_256 and only falls back to real 256-bit arithmetic when an
/// abstract query is SAT, which the solver does not finish on these products. The checks vm.assume instances of
/// these facts on values the solver can prove equal (without non-linear reasoning) to the operands both vaults
/// build, so congruence carries them into every query. Assuming a valid formula excludes no state or input.
abstract contract AddWalletLemmas {
    /// c in {0, 1}: mul(c, v) == mul(v, c) == (c == 1 ? v : 0). The Huff vault's TERNARY / MIN and solady's min
    /// select with such a product (c = a comparison).
    function _lFlag(uint256 c, uint256 v) internal pure returns (bool ok) {
        assembly {
            let m := and(v, sub(0, c))
            ok := or(gt(c, 1), and(eq(mul(c, v), m), eq(mul(v, c), m)))
        }
    }

    /// x, y <= 2^112 - 1 (so x * y < 2^224 does not wrap): mul(x, y) == mul(y, x); the product is 0 iff x or y
    /// is; solc's overflow test (x == 0 || xy / x == y) and its mirror (y == 0 || xy / y == x) hold.
    function _lSmallMul(uint256 x, uint256 y) internal pure returns (bool ok) {
        assembly {
            let m := 0xffffffffffffffffffffffffffff
            let p := mul(x, y)
            let fits := and(iszero(gt(x, m)), iszero(gt(y, m)))
            let facts :=
                and(
                    and(eq(p, mul(y, x)), eq(iszero(p), or(iszero(x), iszero(y)))),
                    and(or(iszero(x), eq(div(p, x), y)), or(iszero(y), eq(div(p, y), x)))
                )
            ok := or(iszero(fits), facts)
        }
    }

    /// Router V2 quote with a, b, x, y <= 2^112 - 1 and x, y >= 1, q1 = a * y / x, q0 = b * x / y:
    /// q1 > b implies q0 < a. (q1 >= b + 1 gives a * y >= (b + 1) * x > b * x, so b * x / y < a; no product
    /// wraps.) So the side the reference recomputes is never above what was given (paired <= received, and an
    /// optimal amount stays below 2^112).
    function _lPair(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (bool ok) {
        assembly {
            let m := 0xffffffffffffffffffffffffffff
            let fits :=
                and(
                    and(iszero(gt(a, m)), iszero(gt(b, m))),
                    and(and(iszero(gt(x, m)), iszero(gt(y, m))), and(iszero(iszero(x)), iszero(iszero(y))))
                )
            let q1 := div(mul(a, y), x)
            let q0 := div(mul(b, x), y)
            ok := or(iszero(and(fits, gt(q1, b))), lt(q0, a))
        }
    }

    /// x = an amount, y = the supply (any 256-bit values), z = x * y mod 2^256:
    ///   mul(x, y) == mul(y, x);
    ///   solc's test (x == 0 || z / x == y) == the Huff _MULC test (y == 0 || z / y == x): both say x * y < 2^256
    ///   (if x, y != 0 and x * y >= 2^256 then z < x * y, so z / x < y and z / y < x; if x or y is 0, z == 0 and
    ///   both hold);
    ///   c = (z / y != x) is 0 or 1: the flag product mul(y, c) as in _lFlag.
    function _lMulChecked(uint256 x, uint256 y) internal pure returns (bool ok) {
        assembly {
            let z := mul(x, y)
            let comm := eq(z, mul(y, x))
            let noOvRef := or(iszero(x), eq(div(z, x), y))
            let c := iszero(eq(div(z, y), x))
            let noOvHuff := or(iszero(y), iszero(c))
            let m := and(y, sub(0, c))
            ok := and(and(comm, eq(noOvRef, noOvHuff)), and(eq(mul(c, y), m), eq(mul(y, c), m)))
        }
    }

    /// The TWAP increments of a pool with reserves r0, r1 and elapsed time e: q * e == e * q for
    /// q = (r1 << 112) / r0 and q = (r0 << 112) / r1.
    function _lTwap(uint256 r0, uint256 r1, uint256 e) internal pure returns (bool ok) {
        assembly {
            let q0 := div(shl(112, r1), r0)
            let q1 := div(shl(112, r0), r1)
            ok := and(eq(mul(q0, e), mul(e, q0)), eq(mul(q1, e), mul(e, q1)))
        }
    }

    /// solady / Huff sqrt(x): its only product of two symbolic words, z * (x >> r + 65536), commutes.
    function _lSqrt(uint256 x) internal pure returns (bool ok) {
        assembly {
            let r := shl(7, lt(0xffffffffffffffffffffffffffffffffff, x))
            r := or(r, shl(6, lt(0xffffffffffffffffff, shr(r, x))))
            r := or(r, shl(5, lt(0xffffffffff, shr(r, x))))
            r := or(r, shl(4, lt(0xffffff, shr(r, x))))
            let z := shl(shr(1, r), 181)
            let w := add(shr(r, x), 65536)
            ok := eq(mul(z, w), mul(w, z))
        }
    }

    // ---------------------------------------------------------------- branch-free values (no product)

    /// c ? a : b for c in {0, 1}
    function _sel(uint256 c, uint256 a, uint256 b) internal pure returns (uint256 r) {
        assembly {
            r := xor(b, and(xor(a, b), sub(0, c)))
        }
    }
}

/// Group add-wallet: addLiquidity(token0, token1, desired0, desired1, min0, min1, deadline), paid from the
/// caller's wallet. Every check is one _equiv step; desired, mins and deadline are free 256-bit words and
/// block.timestamp is symbolic (_initState), so Expired, Overflow, the mins and the TWAP wrap are solver cases.
///
/// Slices:
///   rejectedPairs  any caller; token arguments over T0, T1, T2, X, address(0) and a dirty word each: every pair
///                  that is not a clean sorted pair of nonzero addresses (dirty, unsorted, address(0))
///   xPairs         any caller; (T0|T1|T2, X): the X pool is never created, the pull of X fails
///   std_<pool>_<caller>_<first|next>  one live pool (P01, P02, P12), one caller (A, B, T0, T1, T2, SELF),
///                  standard tokens, totalSupply == 0 (first mint) or != 0 (next mint): Expired, Overflow, the
///                  optimal amounts, the mins, the pulls in order (allowance, balance, receiver overflow, nothing
///                  received), sqrt / MINIMUM_LIQUIDITY or the share ratios, the TWAP, Overflow of the reserves
///   tfModes0/1     caller A, pool P01 (both mints), transferFrom of T0 (resp. T1) in every RET_* mode, any word
///   balModes0/1    caller A, pool P01, balanceOf of T0 (resp. T1) in every BAL_* mode, any second word and
///                  threshold (BAL_REVERT_ABOVE: the read before and after the pull can differ)
///   flowsExtra0/1  caller A, pool P01, T0 (resp. T1) with fee 0 and any extra inflow: received capped at amount
///   flowsFirst0/1  caller A, pool P01 with supply 0, T0 (resp. T1) with any fee and extra: a short side re-pairs
///                  at any ratio, the mins apply to it, no excess
///   flowsNext0/1   caller A, pool P01 with supply != 0, T0 (resp. T1) with any fee and extra: re-pairing, the
///                  mins re-checked on the paired amounts, the excess credited
///   flowsBoth      caller A, pool P01 with supply != 0, both tokens with any fee and extra
///   order          caller A, pool P01, each token one of {standard, transferFrom reverts, transferFrom returns
///                  any word, balanceOf reverts, balanceOf reverts above any threshold}: token0 is pulled first
/// The live-pool slices assume the AddWalletLemmas instances of _hints (valid formulas, no state excluded).
contract EquivAddWalletTest is VaultEquivBase, AddWalletLemmas {
    /// token arguments of the rejected-pair slice: T0, T1, T2, X and address(0)
    uint256 internal constant M_PAIR = M_TOKENS | (1 << U_ZERO);

    struct AddArgs {
        uint256 desired0;
        uint256 desired1;
        uint256 min0;
        uint256 min1;
        uint256 deadline;
    }

    /// transferFrom flows of T0 and T1 (EquivToken: the receiver gets amount + extra - fee)
    struct Flow {
        uint256 fee0;
        uint256 extra0;
        uint256 fee1;
        uint256 extra1;
    }

    /// a live pool's pre-state as both vaults read it
    struct PoolPre {
        uint256 r0;
        uint256 r1;
        uint256 s;
    }

    function _addData(uint256 w0, uint256 w1, AddArgs memory a) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            IVault.addLiquidity.selector, w0, w1, a.desired0, a.desired1, a.min0, a.min1, a.deadline
        );
    }

    function _addStep(uint256 caller, Addr memory t0, Addr memory t1, AddArgs memory a) internal {
        _equiv(caller, _addData(_w(t0, false), _w(t1, false), a), _addData(_w(t0, true), _w(t1, true), a));
    }

    /// addLiquidity on live pool p (its sorted tokens, clean words), with the lemma instances of _hints
    function _addPool(uint256 caller, uint256 p, AddArgs memory a, Flow memory f) internal {
        _hints(p, a, f);
        (address token0, address token1) = _poolTokens(p);
        bytes memory data = _addData(uint160(token0), uint160(token1), a);
        _equiv(caller, data, data);
    }

    function _noFlow() internal pure returns (Flow memory) {}

    // ---------------------------------------------------------------- lemma instances on the vaults' terms

    /// The AddWalletLemmas instances on the terms of addLiquidity on live pool p: the optimal amounts of the
    /// desired amounts, what the pulls give (min(amount + extra - fee, amount): the token's checked sum is
    /// exact whenever the pull succeeds), the re-paired amounts, then the mint (sqrt of the product, or the
    /// share ratios and their min) and the TWAP. Each value is built branch-free from the pre-state so the
    /// solver can prove it equal to the vaults' operands; no instance constrains any input.
    function _hints(uint256 p, AddArgs memory a, Flow memory f) internal {
        PoolPre memory pre;
        uint256 ts;
        (pre.r0, pre.r1, ts) = _refReserves(p);
        pre.s = _refSupply(p);
        uint256 e;
        assembly {
            e := and(sub(timestamp(), ts), 0xffffffff)
        }
        vm.assume(_lSmallMul(pre.r0, pre.r1));
        vm.assume(_lTwap(pre.r0, pre.r1, e));
        (uint256 a0, uint256 a1) = _hintOptimal(a.desired0, a.desired1, pre);
        uint256 rec0 = _hintPull(a0, f.fee0, f.extra0);
        uint256 rec1 = _hintPull(a1, f.fee1, f.extra1);
        (uint256 p0, uint256 p1) = _hintOptimal(rec0, rec1, pre);
        uint256 skip;
        uint256 s = pre.s;
        assembly {
            skip := or(iszero(s), and(eq(rec0, a0), eq(rec1, a1)))
        }
        _hintMint(_sel(skip, rec0, p0), _sel(skip, rec1, p1), pre);
    }

    /// Router V2 optimal amounts of (x, y): the reference branches, the Huff vault selects with TERNARY
    function _hintOptimal(uint256 x, uint256 y, PoolPre memory pre) internal returns (uint256 o0, uint256 o1) {
        vm.assume(_lSmallMul(x, pre.r1));
        vm.assume(_lSmallMul(y, pre.r0));
        vm.assume(_lPair(x, y, pre.r0, pre.r1));
        (uint256 q1, uint256 q0, uint256 useFirst, uint256 c1) = _optTerms(x, y, pre.r0, pre.r1, pre.s);
        vm.assume(_lFlag(useFirst, x ^ q0));
        vm.assume(_lFlag(c1, q1 ^ y));
        o0 = _sel(useFirst, x, q0);
        o1 = _sel(c1, q1, y);
    }

    /// the Huff _OPTIMAL operands: q1 = x * r1 / r0, q0 = y * r0 / r1, its two TERNARY conditions
    function _optTerms(uint256 x, uint256 y, uint256 r0, uint256 r1, uint256 s)
        internal
        pure
        returns (uint256 q1, uint256 q0, uint256 useFirst, uint256 c1)
    {
        assembly {
            q1 := div(mul(x, r1), r0)
            q0 := div(mul(y, r0), r1)
            useFirst := or(iszero(s), iszero(gt(q1, y)))
            c1 := and(useFirst, lt(0, s))
        }
    }

    /// what a pull of amount gives: the Huff vault's MIN(delta, amount), the reference's cap
    function _hintPull(uint256 amount, uint256 fee, uint256 extra) internal returns (uint256 received) {
        uint256 c;
        uint256 delta;
        assembly {
            delta := sub(add(amount, extra), fee)
            c := lt(delta, amount)
        }
        vm.assume(_lFlag(c, delta ^ amount));
        received = _sel(c, delta, amount);
    }

    /// the mint of (x, y): first, sqrt(x * y); next, min(x * s / r0, y * s / r1) (solady min in the reference,
    /// TERNARY in the Huff vault)
    function _hintMint(uint256 x, uint256 y, PoolPre memory pre) internal {
        (uint256 r0, uint256 r1, uint256 s) = (pre.r0, pre.r1, pre.s);
        uint256 xy;
        uint256 s0;
        uint256 s1;
        assembly {
            xy := mul(x, y)
            s0 := div(mul(x, s), r0)
            s1 := div(mul(y, s), r1)
        }
        vm.assume(_lSmallMul(x, y));
        vm.assume(_lSqrt(xy));
        vm.assume(_lMulChecked(x, s));
        vm.assume(_lMulChecked(y, s));
        uint256 lo;
        uint256 hi;
        assembly {
            lo := lt(s1, s0)
            hi := lt(s0, s1)
        }
        vm.assume(_lFlag(lo, s0 ^ s1));
        vm.assume(_lFlag(hi, s0 ^ s1));
    }

    // ---------------------------------------------------------------- argument slices (no live pool)

    function check_equiv_addLiquidity_rejectedPairs(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        AddArgs memory a = AddArgs(d0, d1, m0, m1, dl);
        _initState();
        uint256 caller = _pickCaller();
        Addr memory t0 = _pickAddr("token0", M_PAIR, true);
        Addr memory t1 = _pickAddr("token1", M_PAIR, true);
        // the complement (clean, nonzero, sorted) is the live pools (std_*) and the X pairs (xPairs); t0.hi /
        // t1.hi are symbolic on the dirty paths: branch-free so they do not fork
        bool accepted = _and(_and(t0.hi == 0, t1.hi == 0), _and(t0.u != U_ZERO, _fixedAddr(t0.u) < _fixedAddr(t1.u)));
        vm.assume(!accepted);
        _addStep(caller, t0, t1, a);
    }

    function check_equiv_addLiquidity_xPairs(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        AddArgs memory a = AddArgs(d0, d1, m0, m1, dl);
        _initState();
        uint256 caller = _pickCaller();
        Addr memory t0 = Addr(_pick("token0", (1 << U_T0) | (1 << U_T1) | (1 << U_T2)), 0);
        _addStep(caller, t0, Addr(U_X, 0), a);
    }

    // ---------------------------------------------------------------- live pools, standard tokens

    /// pool p from one caller; first: totalSupply == 0 (first mint), else != 0
    function _std(uint256 caller, uint256 p, bool first, AddArgs memory a) internal {
        _initState();
        uint256 supply = _refSupply(p);
        vm.assume(first ? supply == 0 : supply != 0);
        _addPool(caller, p, a, _noFlow());
    }

    function check_equiv_addLiquidity_std_P01_A_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_A_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_B_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_B_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T0_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T0_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T1_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T1_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T2_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_T2_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_SELF_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_01, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P01_SELF_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_01, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_A_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_A_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_B_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_B_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T0_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T0_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T1_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T1_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T2_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_T2_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_SELF_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_02, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P02_SELF_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_02, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_A_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_A_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_A, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_B_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_B_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_B, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T0_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T0_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T0, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T1_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T1_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T1, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T2_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_T2_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_T2, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_SELF_first(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_12, true, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_std_P12_SELF_next(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _std(U_SELF, P_12, false, AddArgs(d0, d1, m0, m1, dl));
    }

    // ---------------------------------------------------------------- token behaviours (caller A, pool P01)

    function _tfModes(uint256 t, AddArgs memory a) internal {
        _initState();
        _setTokenModes(t, _choice("transferFromMode", NRET), RET_TRUE, BAL_OK);
        _setTokenWord(t, svm.createUint256("returnWord"));
        _addPool(U_A, P_01, a, _noFlow());
    }

    function check_equiv_addLiquidity_tfModes0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _tfModes(U_T0, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_tfModes1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _tfModes(U_T1, AddArgs(d0, d1, m0, m1, dl));
    }

    function _balModes(uint256 t, AddArgs memory a) internal {
        _initState();
        _setTokenModes(t, RET_TRUE, RET_TRUE, _choice("balanceOfMode", NBAL));
        _setTokenWord(t, svm.createUint256("returnWord"));
        _setTokenThreshold(t, svm.createUint256("balanceThreshold"));
        _addPool(U_A, P_01, a, _noFlow());
    }

    function check_equiv_addLiquidity_balModes0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _balModes(U_T0, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_balModes1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _balModes(U_T1, AddArgs(d0, d1, m0, m1, dl));
    }

    /// Flows of token t (the other token stays standard), pool P01, caller A, split at the re-pair boundary:
    ///   kind 0 (extra): fee 0, any extra inflow: received >= amount, capped at amount, nothing re-pairs
    ///   kind 1 (first): any fee and extra, P01 has supply 0: a short side re-pairs at any ratio, mins on it, no
///                   excess
    ///   kind 2 (next):  any fee and extra, P01 has supply != 0: re-pairing, mins on the paired amounts, excess
    function _flows(uint256 t, uint256 kind, AddArgs memory a) internal {
        _initState();
        uint256 fee = kind == 0 ? 0 : svm.createUint256("fee");
        uint256 extra = svm.createUint256("extra");
        _setTokenFlows(t, fee, extra);
        if (kind == 1) vm.assume(_refSupply(P_01) == 0);
        if (kind == 2) vm.assume(_refSupply(P_01) != 0);
        Flow memory f;
        if (t == U_T0) (f.fee0, f.extra0) = (fee, extra);
        else (f.fee1, f.extra1) = (fee, extra);
        _addPool(U_A, P_01, a, f);
    }

    function check_equiv_addLiquidity_flowsExtra0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T0, 0, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_flowsExtra1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T1, 0, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_flowsFirst0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T0, 1, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_flowsFirst1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T1, 1, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_flowsNext0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T0, 2, AddArgs(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidity_flowsNext1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _flows(U_T1, 2, AddArgs(d0, d1, m0, m1, dl));
    }

    /// both tokens with any fee and extra, P01 with supply != 0 (both sides can re-pair and leave an excess)
    function check_equiv_addLiquidity_flowsBoth(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _initState();
        Flow memory f = Flow(
            svm.createUint256("fee0"),
            svm.createUint256("extra0"),
            svm.createUint256("fee1"),
            svm.createUint256("extra1")
        );
        _setTokenFlows(U_T0, f.fee0, f.extra0);
        _setTokenFlows(U_T1, f.fee1, f.extra1);
        vm.assume(_refSupply(P_01) != 0);
        _addPool(U_A, P_01, AddArgs(d0, d1, m0, m1, dl), f);
    }

    /// one of five behaviours for token t: standard, transferFrom reverts, transferFrom returns any word,
    /// balanceOf reverts, balanceOf reverts above any threshold
    function _failureMode(uint256 t, string memory name) internal {
        uint256 k = _choice(name, 5);
        if (k == 1) {
            _setTokenModes(t, RET_REVERT, RET_TRUE, BAL_OK);
        } else if (k == 2) {
            _setTokenModes(t, RET_WORD, RET_TRUE, BAL_OK);
            _setTokenWord(t, svm.createUint256("returnWord"));
        } else if (k == 3) {
            _setTokenModes(t, RET_TRUE, RET_TRUE, BAL_REVERT);
        } else if (k == 4) {
            _setTokenModes(t, RET_TRUE, RET_TRUE, BAL_REVERT_ABOVE);
            _setTokenThreshold(t, svm.createUint256("balanceThreshold"));
        }
    }

    function check_equiv_addLiquidity_order(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        _initState();
        _failureMode(U_T0, "mode0");
        _failureMode(U_T1, "mode1");
        _addPool(U_A, P_01, AddArgs(d0, d1, m0, m1, dl), _noFlow());
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Equivalence of addLiquidityInternal(token0, token1, desired0, desired1, min0, min1, deadline), split in slices
/// that each finish under halmos. desired, mins and deadline are symbolic uint256 in every slice, and
/// block.timestamp is symbolic (64 bits, _initState) against a symbolic 32-bit blockTimestampLast, so Expired,
/// Overflow (desired above uint112), the mins, the internal balances, and the TWAP elapsed time (including its
/// uint32 wrap) are covered by the solver, not by picks.
///   badPair:  every token pair that is not a clean sorted universe pair (unsorted, identical, address(0),
///             dirty words): reverts before any write
///   xPool:    the three pairs with X (never created, nobody holds id(X)): always reverts
///   first_*:  a live pool with totalSupply == 0 (first mint: sqrt, MINIMUM_LIQUIDITY, too small)
///   next_*:   a live pool with totalSupply != 0 (both optimal-amount branches, min of the share ratios,
///             zero shares, checked products)
/// The live-pool slices assume the AddInternalLemmas instances of _hints (valid formulas, no state excluded).
/// PoolIdCollision is unreachable here: every universe pool id is above uint160 (VaultEquivBase.setUp).
/// Facts of EVM arithmetic, each true for EVERY value of its variables (proof in each comment). Same technique and
/// formulas as AddWalletLemmas in add-wallet.t.sol (copied, not imported, so this file does not change with that
/// one). No test fuzzes this copy: AddWalletLemmasFuzz.t.sol fuzzes AddWalletLemmas, which covers these facts only
/// while the two copies stay identical. halmos models a MUL / DIV of two symbolic words as the
/// uninterpreted f_evm_bvmul_256 / f_evm_bvudiv_256 and falls back to real 256-bit arithmetic only when an
/// abstract query is SAT; on the addLiquidityInternal terms those refined queries time out (120 s) and the
/// un-hinted run reached the 16 GB cap. The checks vm.assume instances of these facts on values the solver can
/// prove equal (without non-linear reasoning) to the operands both vaults build, so congruence carries them into
/// every query. A valid formula holds in the real EVM semantics, so assuming it excludes no state or input.
abstract contract AddInternalLemmas {
    /// c in {0, 1}: mul(c, v) == mul(v, c) == (c == 1 ? v : 0). The Huff TERNARY / MIN and solady's min select
    /// with such a product (c = a comparison).
    function _lFlag(uint256 c, uint256 v) internal pure returns (bool ok) {
        assembly {
            let m := and(v, sub(0, c))
            ok := or(gt(c, 1), and(eq(mul(c, v), m), eq(mul(v, c), m)))
        }
    }

    /// x, y <= 2^112 - 1 (x * y < 2^224 does not wrap): mul(x, y) == mul(y, x); the product is 0 iff x or y is;
    /// solc's overflow test (x == 0 || xy / x == y) and its mirror (y == 0 || xy / y == x) hold.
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

    /// Router V2 quote with a, b, x, y <= 2^112 - 1 and x, y >= 1, q1 = a * y / x, q0 = b * x / y: q1 > b implies
    /// q0 < a (q1 >= b + 1 gives a * y >= (b + 1) * x > b * x, so b * x / y < a; no product wraps). So an
    /// optimal amount stays below 2^112.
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

    /// x = an amount, y = the supply (any 256-bit values), z = x * y mod 2^256: mul(x, y) == mul(y, x); solc's
    /// test (x == 0 || z / x == y) == the Huff _MULC test (y == 0 || z / y == x): both say x * y < 2^256 (if
    /// x, y != 0 and x * y >= 2^256 then z < x * y, so z / x < y and z / y < x; if x or y is 0, z == 0 and both
    /// hold; EVM division by 0 is 0); c = (z / y != x) is 0 or 1: the flag product as in _lFlag.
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

    /// c ? a : b for c in {0, 1}, branch-free and without a product
    function _sel(uint256 c, uint256 a, uint256 b) internal pure returns (uint256 r) {
        assembly {
            r := xor(b, and(xor(a, b), sub(0, c)))
        }
    }
}

contract EquivAddLiquidityInternalTest is VaultEquivBase, AddInternalLemmas {
    /// token arguments: address(0), T0, T1, T2, X
    uint256 private constant M_TOKEN_ARGS = M_TOKENS | (1 << U_ZERO);

    struct Amounts {
        uint256 desired0;
        uint256 desired1;
        uint256 min0;
        uint256 min1;
        uint256 deadline;
    }

    function _data(uint256 w0, uint256 w1, Amounts memory a) private pure returns (bytes memory) {
        return abi.encodeWithSelector(
            IVault.addLiquidityInternal.selector, w0, w1, a.desired0, a.desired1, a.min0, a.min1, a.deadline
        );
    }

    /// a clean, sorted pair with a nonzero token0 (the pairs that get past UnsortedTokens)
    function _validPair(Addr memory a0, Addr memory a1) private pure returns (bool) {
        bool sorted = a0.u != U_ZERO && uint160(_fixedAddr(a0.u)) < uint160(_fixedAddr(a1.u));
        return _and(sorted, _and(a0.hi == 0, a1.hi == 0));
    }

    function _badPairStep(Amounts memory a) private {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory t0 = _pickAddr("token0", M_TOKEN_ARGS, true);
        Addr memory t1 = _pickAddr("token1", M_TOKEN_ARGS, true);
        vm.assume(!_validPair(t0, t1));
        _equiv(caller, _data(_w(t0, false), _w(t1, false), a), _data(_w(t0, true), _w(t1, true), a));
    }

    /// pool p (P_01 .. P_2X) with its sorted tokens; first: assume totalSupply == 0, else != 0 (live pools)
    function _poolStep(uint256 p, uint256 caller, bool first, Amounts memory a) private {
        _initState();
        if (p < NLIVE) {
            uint256 supply = _refSupply(p);
            vm.assume(first ? supply == 0 : supply != 0);
            _hints(p, a);
        }
        (address token0, address token1) = _poolTokens(p);
        bytes memory data = _data(uint160(token0), uint160(token1), a);
        _equiv(caller, data, data);
    }

    // ---------------------------------------------------------------- lemma instances (live pools)

    /// The AddInternalLemmas instances on the terms of addLiquidityInternal on live pool p: the reserve product
    /// (Huff's TWAP guard), the TWAP quotients times the elapsed time, the optimal amounts of the desired amounts
    /// (the reference branches, Huff selects with TERNARY), then the mint: sqrt of the product (first) or the
    /// checked share ratios and their min (next). Each value is built branch-free from the pre-state and the
    /// arguments; no instance constrains an input.
    function _hints(uint256 p, Amounts memory a) private {
        (uint256 r0, uint256 r1, uint256 ts) = _refReserves(p);
        uint256 s = _refSupply(p);
        uint256 e;
        assembly {
            e := and(sub(timestamp(), ts), 0xffffffff)
        }
        vm.assume(_lSmallMul(r0, r1));
        vm.assume(_lTwap(r0, r1, e));
        vm.assume(_lSmallMul(a.desired0, r1));
        vm.assume(_lSmallMul(a.desired1, r0));
        vm.assume(_lPair(a.desired0, a.desired1, r0, r1));
        uint256 q1;
        uint256 q0;
        uint256 useFirst;
        uint256 c1;
        {
            (uint256 d0, uint256 d1) = (a.desired0, a.desired1);
            // the Huff _OPTIMAL operands and its two TERNARY conditions
            assembly {
                q1 := div(mul(d0, r1), r0)
                q0 := div(mul(d1, r0), r1)
                useFirst := or(iszero(s), iszero(gt(q1, d1)))
                c1 := and(useFirst, lt(0, s))
            }
        }
        vm.assume(_lFlag(useFirst, a.desired0 ^ q0));
        vm.assume(_lFlag(c1, q1 ^ a.desired1));
        _hintMint(_sel(useFirst, a.desired0, q0), _sel(c1, q1, a.desired1), r0, r1, s);
    }

    /// the mint of (x, y): first, sqrt(x * y); next, min(x * s / r0, y * s / r1) (solady min in the reference,
    /// TERNARY in the Huff vault)
    function _hintMint(uint256 x, uint256 y, uint256 r0, uint256 r1, uint256 s) private {
        uint256 xy;
        uint256 s0;
        uint256 s1;
        uint256 lo;
        uint256 hi;
        assembly {
            xy := mul(x, y)
            s0 := div(mul(x, s), r0)
            s1 := div(mul(y, s), r1)
            lo := lt(s1, s0)
            hi := lt(s0, s1)
        }
        vm.assume(_lSmallMul(x, y));
        vm.assume(_lSqrt(xy));
        vm.assume(_lMulChecked(x, s));
        vm.assume(_lMulChecked(y, s));
        vm.assume(_lFlag(lo, s0 ^ s1));
        vm.assume(_lFlag(hi, s0 ^ s1));
    }

    // ---------------------------------------------------------------- slices

    function check_equiv_addLiquidityInternal_badPair(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _badPairStep(Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_xPool(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl) public {
        uint256 p = P_0X + _choice("xPool", 3);
        _poolStep(p, _pickCaller(), false, Amounts(d0, d1, m0, m1, dl));
    }

    // one check per (pool, caller): with every caller in one run, the first-mint check reached the 16 GB cap
    function check_equiv_addLiquidityInternal_first_P01_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_A, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P01_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_B, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P01_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T0, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P01_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T1, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P01_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T2, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P01_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_SELF, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_A, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_B, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T0, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T1, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T2, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P02_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_SELF, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_A, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_B, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T0, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T1, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T2, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_first_P12_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_SELF, true, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_A, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_B, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T0, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T1, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_T2, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P01_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_01, U_SELF, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_A, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_B, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T0, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T1, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_T2, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P02_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_02, U_SELF, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_A(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_A, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_B(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_B, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_T0(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T0, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_T1(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T1, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_T2(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_T2, false, Amounts(d0, d1, m0, m1, dl));
    }

    function check_equiv_addLiquidityInternal_next_P12_SELF(uint256 d0, uint256 d1, uint256 m0, uint256 m1, uint256 dl)
        public
    {
        _poolStep(P_12, U_SELF, false, Amounts(d0, d1, m0, m1, dl));
    }
}

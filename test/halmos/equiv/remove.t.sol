// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {NRET, RET_TRUE, BAL_OK} from "./EquivToken.sol";

/// Equivalence of removeLiquidityInternal / removeLiquidity (Huff vs reference), one slice per check:
///   args:   token arguments that reach no live pool (dirty word, address(0), unsorted, the X pools that are
///           never created) plus Expired, for every caller
///   pool:   the three live pools (symbolic reserves, supply, timestamps, oracles, LP balances), every caller,
///           symbolic shares / mins / deadline: Expired, empty pool, Panic(0x11) of shares * reserve, a side
///           rounding to 0, the mins, insufficient shares, the credit overflow (internal) or a failing push
///           of a standard token (wallet), the TWAP update or not
///   modes:  the wallet pushes with every transfer return mode (RET_*) and any returned word on both tokens
///   short:  calldata one byte short
/// Facts of EVM arithmetic (each true for every input; proofs below) that halmos cannot see: it models a
/// symbolic MUL / DIV as the uninterpreted f_evm_bvmul_256 / f_evm_bvudiv_256 and only falls back to real
/// 256-bit multiplication when an abstract query is SAT, which yices does not finish in 120 s. The reference
/// computes shares * reserve as f_mul(shares, reserve) and the Huff vault as f_mul(reserve, shares), the
/// overflow tests differ (solc: x == 0 || xy / x == y; Huff: y * (yx / y != x) != 0), and both TWAP products
/// may be built in either order. Assumed through vm.assume on the very terms both vaults build (same
/// operands, so congruence carries them into every query). Assuming a valid formula excludes no input.
abstract contract RemoveLemmas {
    uint256 internal constant LEMMA_MASK112 = (1 << 112) - 1;

    /// x = shares, y = a reserve, s = the supply; z = x * y mod 2^256.
    ///   comm:     mul(x, y) == mul(y, x)
    ///   ovEq:     (x == 0 || z / x == y) == (y == 0 || z / y == x): both say x * y < 2^256 (if x, y != 0 and
    ///             x * y >= 2^256 then z < 2^256 <= x * y, so z / x < y and z / y < x; with x or y == 0, z == 0
    ///             and both sides hold)
    ///   flag:     c = (z / y != x) is 0 or 1, so mul(c, y) == mul(y, c) and mul(c, y) == 0 iff c == 0 or y == 0
    ///   bound:    no overflow, x < s and y != 0 imply z / s < y (z == x * y < s * y)
    function _mulDivLemmas(uint256 x, uint256 y, uint256 s) internal pure returns (bool ok) {
        assembly {
            let xy := mul(x, y)
            let yx := mul(y, x)
            let comm := eq(xy, yx)
            let noOvRef := or(iszero(x), eq(div(xy, x), y))
            let c := iszero(eq(div(yx, y), x))
            let noOvHuff := or(iszero(y), iszero(c))
            let ovEq := eq(noOvRef, noOvHuff)
            let flag := and(eq(mul(c, y), mul(y, c)), eq(iszero(mul(c, y)), or(iszero(c), iszero(y))))
            let bound := or(iszero(and(and(noOvRef, lt(x, s)), iszero(iszero(y)))), lt(div(xy, s), y))
            ok := and(and(comm, ovEq), and(flag, bound))
        }
    }

    /// r0, r1 the reserves, e the elapsed time (uint32):
    ///   mul(r0, r1) == mul(r1, r0), and for reserves below 2^112 the product does not wrap: it is 0 iff one is
    ///   mul(q, e) == mul(e, q) for q = (r1 << 112) / r0 and q = (r0 << 112) / r1 (the TWAP increments)
    function _twapLemmas(uint256 r0, uint256 r1, uint256 e) internal pure returns (bool ok) {
        assembly {
            let pr := mul(r0, r1)
            let nz :=
                or(or(gt(r0, LEMMA_MASK112), gt(r1, LEMMA_MASK112)), eq(iszero(pr), or(iszero(r0), iszero(r1))))
            let q0 := div(shl(112, r1), r0)
            let q1 := div(shl(112, r0), r1)
            ok := and(and(eq(pr, mul(r1, r0)), nz), and(eq(mul(q0, e), mul(e, q0)), eq(mul(q1, e), mul(e, q1))))
        }
    }
}

contract EquivRemoveTest is VaultEquivBase, RemoveLemmas {
    /// token arguments of the args slice: address(0), T0, T1, T2, X (plus one dirty word)
    uint256 private constant M_TOKEN_ARGS = M_TOKENS | (1 << U_ZERO);

    function _sel(bool wallet) private pure returns (bytes4) {
        return wallet ? IVault.removeLiquidity.selector : IVault.removeLiquidityInternal.selector;
    }

    function _data(bool wallet, uint256 t0, uint256 t1, uint256 shares, uint256 min0, uint256 min1, uint256 deadline)
        private
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(_sel(wallet), t0, t1, shares, min0, min1, deadline);
    }

    /// a sorted pair of tokens with a live pool (P01, P02, P12), clean words: covered by the pool slices
    function _isLivePair(Addr memory a0, Addr memory a1) private pure returns (bool) {
        if (a0.hi != 0 || a1.hi != 0) return false;
        return (a0.u == U_T0 && (a1.u == U_T1 || a1.u == U_T2)) || (a0.u == U_T1 && a1.u == U_T2);
    }

    function _argsStep(bool wallet, uint256 shares, uint256 min0, uint256 min1, uint256 deadline) private {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory a0 = _pickAddr("token0", M_TOKEN_ARGS, true);
        Addr memory a1 = _pickAddr("token1", M_TOKEN_ARGS, true);
        vm.assume(!_isLivePair(a0, a1));
        _equiv(
            caller,
            _data(wallet, _w(a0, false), _w(a1, false), shares, min0, min1, deadline),
            _data(wallet, _w(a0, true), _w(a1, true), shares, min0, min1, deadline)
        );
    }

    /// pool p (P_01, P_02, P_12) from any caller; the token arguments are the pool's (never SELF)
    function _poolStep(bool wallet, uint256 p, uint256 shares, uint256 min0, uint256 min1, uint256 deadline) private {
        _poolStepFrom(wallet, p, M_CALLERS, shares, min0, min1, deadline);
    }

    /// The lemmas of RemoveLemmas on pool p's pre-state terms (the ones both vaults read).
    function _assumeLemmas(uint256 p, uint256 shares) private {
        (uint256 r0, uint256 r1, uint256 tsLast) = _refReserves(p);
        uint256 supply = _refSupply(p);
        uint256 elapsed;
        assembly {
            elapsed := and(sub(timestamp(), tsLast), 0xffffffff)
        }
        vm.assume(_mulDivLemmas(shares, r0, supply));
        vm.assume(_mulDivLemmas(shares, r1, supply));
        vm.assume(_twapLemmas(r0, r1, elapsed));
    }

    /// pool p from the callers in mask
    function _poolStepFrom(
        bool wallet,
        uint256 p,
        uint256 callers,
        uint256 shares,
        uint256 min0,
        uint256 min1,
        uint256 deadline
    ) private {
        _assumeLemmas(p, shares);
        uint256 caller = _pick("caller", callers);
        (address t0, address t1) = _poolTokens(p);
        bytes memory data = _data(wallet, uint160(t0), uint160(t1), shares, min0, min1, deadline);
        _equiv(caller, data, data);
    }

    // ---------------------------------------------------------------- args

    function check_equiv_removeInternal_args(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _argsStep(false, shares, min0, min1, deadline);
    }

    function check_equiv_removeWallet_args(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _argsStep(true, shares, min0, min1, deadline);
    }

    // ---------------------------------------------------------------- live pools, standard tokens

    function check_equiv_removeInternal_P01(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(false, P_01, shares, min0, min1, deadline);
    }

    /// probe: P01, caller A only
    function check_equiv_removeInternal_P01_A(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStepFrom(false, P_01, 1 << U_A, shares, min0, min1, deadline);
    }

    function check_equiv_removeInternal_P02(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(false, P_02, shares, min0, min1, deadline);
    }

    function check_equiv_removeInternal_P12(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(false, P_12, shares, min0, min1, deadline);
    }

    function check_equiv_removeWallet_P01(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(true, P_01, shares, min0, min1, deadline);
    }

    function check_equiv_removeWallet_P02(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(true, P_02, shares, min0, min1, deadline);
    }

    function check_equiv_removeWallet_P12(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        _poolStep(true, P_12, shares, min0, min1, deadline);
    }

    // ---------------------------------------------------------------- wallet pushes, every transfer mode

    /// A removes from P01; T0 and T1 transfer with every RET_* mode and any returned word (transferFrom and
    /// balanceOf stay standard: remove never calls them).
    function check_equiv_removeWallet_transferModes(uint256 shares, uint256 min0, uint256 min1, uint256 deadline)
        public
    {
        _initState();
        _setTokenModes(U_T0, RET_TRUE, _choice("transferMode0", NRET), BAL_OK);
        _setTokenWord(U_T0, svm.createUint256("returnWord0"));
        _setTokenModes(U_T1, RET_TRUE, _choice("transferMode1", NRET), BAL_OK);
        _setTokenWord(U_T1, svm.createUint256("returnWord1"));
        _assumeLemmas(P_01, shares);
        bytes memory data = _data(true, uint160(T0), uint160(T1), shares, min0, min1, deadline);
        _equiv(U_A, data, data);
    }

    // ---------------------------------------------------------------- short calldata

    /// Both functions with the calldata cut one byte short of the six words: both revert with empty data.
    function check_equiv_remove_short(uint256 shares, uint256 min0, uint256 min1, uint256 deadline) public {
        _initState();
        bool wallet = _choice("function", 2) == 1;
        bytes memory data = _data(wallet, uint160(T0), uint160(T1), shares, min0, min1, deadline);
        assembly {
            mstore(data, sub(mload(data), 1))
        }
        _equiv(U_A, data, data);
    }
}

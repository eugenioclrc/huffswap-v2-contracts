// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Relational equivalence of the view functions: balanceOf, allowance, isOperator, totalSupply, pools,
/// oracles, poolId, supportsInterface, MINIMUM_LIQUIDITY. Each check is one slice that halmos finishes in one
/// run; together they cover every universe key and id, the dirty address words, a symbolic interface id (clean
/// and with dirty low bytes), nonzero callvalue, and short and long calldata.
///
/// Ids: balances and allowances use the universe ids (MI_ALL: T0, T1, T2, X, P01, P02, P12, OTHER).
/// totalSupply / pools / oracles also use the ids of the never-created X pools (P0X, P1X, P2X), whose words
/// R checks to be 0. Excluded on purpose (known accepted deviation): crafted ids. Huff reads pools / oracles /
/// totalSupply from the raw slots id, id + 1, id + 2, id + 3, so an id equal to another slot family's slot
/// (minus 0..3) can return that word where the reference returns 0. None of the ids here is crafted.
contract EquivViewsTest is VaultEquivBase {
    /// the 8 universe ids, then the ids of the never-created pools P0X, P1X, P2X
    uint256 internal constant NVIEW_IDS = NID + 3;

    function _viewId(uint256 k) internal pure returns (uint256) {
        if (k < NID) return _id(k);
        return _poolId(P_0X + (k - NID));
    }

    /// one path per id of the 11 above
    function _pickViewId(string memory name) internal returns (uint256) {
        return _viewId(_choice(name, NVIEW_IDS));
    }

    /// a concrete value per path for a symbolic i in [0, n)
    function _concrete(uint256 i, uint256 n) internal pure returns (uint256) {
        for (uint256 j; j < n; j++) {
            if (i == j) return j;
        }
        revert("concrete: out of range");
    }

    // ================================================================ balanceOf

    /// any universe caller, owner in M_HOLDERS (or a dirty word), every universe id
    function check_equiv_balanceOf_views() public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory owner = _pickAddr("owner", M_HOLDERS, true);
        uint256 id = _pickId("id", MI_ALL);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.balanceOf.selector, _w(owner, false), id),
            abi.encodeWithSelector(IVault.balanceOf.selector, _w(owner, true), id)
        );
    }

    // ================================================================ allowance (split by caller)

    /// owner and spender in M_HOLDERS (each also a dirty word), every universe id
    function _allowanceStep(uint256 caller) internal {
        _initState();
        Addr memory owner = _pickAddr("owner", M_HOLDERS, true);
        Addr memory spender = _pickAddr("spender", M_HOLDERS, true);
        uint256 id = _pickId("id", MI_ALL);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.allowance.selector, _w(owner, false), _w(spender, false), id),
            abi.encodeWithSelector(IVault.allowance.selector, _w(owner, true), _w(spender, true), id)
        );
    }

    function check_equiv_allowance_callerA() public {
        _allowanceStep(U_A);
    }

    function check_equiv_allowance_callerB() public {
        _allowanceStep(U_B);
    }

    function check_equiv_allowance_callerT0() public {
        _allowanceStep(U_T0);
    }

    function check_equiv_allowance_callerT1() public {
        _allowanceStep(U_T1);
    }

    function check_equiv_allowance_callerT2() public {
        _allowanceStep(U_T2);
    }

    function check_equiv_allowance_callerSelf() public {
        _allowanceStep(U_SELF);
    }

    // ================================================================ isOperator

    /// any universe caller, owner and spender in M_HOLDERS (each also a dirty word)
    function check_equiv_isOperator() public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory owner = _pickAddr("owner", M_HOLDERS, true);
        Addr memory spender = _pickAddr("spender", M_HOLDERS, true);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.isOperator.selector, _w(owner, false), _w(spender, false)),
            abi.encodeWithSelector(IVault.isOperator.selector, _w(owner, true), _w(spender, true))
        );
    }

    // ================================================================ totalSupply, pools, oracles

    /// any universe caller, the 8 universe ids and the 3 never-created pool ids
    function check_equiv_totalSupply() public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.totalSupply.selector, _pickViewId("id"));
        _equiv(caller, data, data);
    }

    function check_equiv_pools() public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.pools.selector, _pickViewId("id"));
        _equiv(caller, data, data);
    }

    function check_equiv_oracles() public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.oracles.selector, _pickViewId("id"));
        _equiv(caller, data, data);
    }

    // ================================================================ pure functions

    /// poolId(token0, token1): both argument words fully symbolic (every address, sorted or not, equal or not,
    /// and every dirty word). The word is the same on both sides: poolId is a pure function of its arguments.
    function check_equiv_poolId(uint256 word0, uint256 word1) public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.poolId.selector, word0, word1);
        _equiv(caller, data, data);
    }

    /// supportsInterface with a symbolic, ABI-clean bytes4
    function check_equiv_supportsInterface(bytes4 interfaceId) public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.supportsInterface.selector, interfaceId);
        _equiv(caller, data, data);
    }

    /// supportsInterface with a symbolic argument word whose low 28 bytes are dirty (nonzero): both must revert
    /// with empty data
    function check_equiv_supportsInterface_dirty(uint256 word) public {
        vm.assume(word << 32 != 0);
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.supportsInterface.selector, word);
        _equiv(caller, data, data);
    }

    function check_equiv_MINIMUM_LIQUIDITY() public {
        _initState();
        uint256 caller = _pickCaller();
        bytes memory data = abi.encodeWithSelector(IVault.MINIMUM_LIQUIDITY.selector);
        _equiv(caller, data, data);
    }

    // ================================================================ beyond the ABI: value and calldata length

    uint256 internal constant NVIEWS = 9;

    /// view k: its selector and number of argument words
    function _view(uint256 k) internal pure returns (bytes4 sel, uint256 nargs) {
        if (k == 0) return (IVault.balanceOf.selector, 2);
        if (k == 1) return (IVault.allowance.selector, 3);
        if (k == 2) return (IVault.isOperator.selector, 2);
        if (k == 3) return (IVault.totalSupply.selector, 1);
        if (k == 4) return (IVault.pools.selector, 1);
        if (k == 5) return (IVault.oracles.selector, 1);
        if (k == 6) return (IVault.poolId.selector, 2);
        if (k == 7) return (IVault.supportsInterface.selector, 1);
        if (k == 8) return (IVault.MINIMUM_LIQUIDITY.selector, 0);
        revert("no such view");
    }

    /// selector and 4 argument words (the view reads its first nargs, ABI decoding ignores the rest)
    function _viewCalldata(bytes4 sel, uint256[4] memory w) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel, w[0], w[1], w[2], w[3]);
    }

    /// Every view with a nonzero callvalue, any universe caller, fully symbolic argument words: both vaults are
    /// nonpayable, so both must revert with empty data and keep their ETH balance.
    function check_equiv_views_value(uint256 value, uint256[4] memory w) public {
        vm.assume(value != 0);
        _initState();
        uint256 caller = _pickCaller();
        (bytes4 sel,) = _view(_choice("view", NVIEWS));
        bytes memory data = _viewCalldata(sel, w);
        _equivValue(caller, value, data, data);
    }

    /// One universe argument tuple per view, with the SELF substitution where an address is SELF: owner A,
    /// spender SELF, id P01 (a live pool); poolId (T0, T1); supportsInterface the ERC-6909 id. Fully symbolic
    /// argument words would name keys outside the universe (and crafted ids), which the claim excludes.
    function _viewArgs(uint256 k, bool huffSide) internal view returns (uint256[4] memory w) {
        uint256 self = uint160(_addr(U_SELF, huffSide));
        uint256 p01 = _id(ID_P01);
        if (k == 0) w[0] = uint160(A);
        if (k == 0) w[1] = p01;
        if (k == 1) (w[0], w[1], w[2]) = (uint160(A), self, p01);
        if (k == 2) (w[0], w[1]) = (uint160(A), self);
        if (k == 3 || k == 4 || k == 5) w[0] = p01;
        if (k == 6) (w[0], w[1]) = (uint160(T0), uint160(T1));
        if (k == 7) w[0] = uint256(bytes32(bytes4(0x0f632fb3)));
    }

    /// Every view with calldata longer than its ABI arguments by 1, 31, 32 or 64 bytes of symbolic data, caller
    /// A, one universe argument tuple per view (_viewArgs): both ignore the extra bytes.
    function check_equiv_views_longCalldata(uint256 t0, uint256 t1, uint256 t2, uint256 t3) public {
        _initState();
        uint256 k = _concrete(_choice("view", NVIEWS), NVIEWS);
        (bytes4 sel, uint256 nargs) = _view(k);
        uint256 e = _concrete(_choice("extra", 4), 4);
        uint256 len = 4 + 32 * nargs + (e == 0 ? 1 : e == 1 ? 31 : e == 2 ? 32 : 64);
        uint256[4] memory ref = _viewArgs(k, false);
        uint256[4] memory huff = _viewArgs(k, true);
        // the argument words, then symbolic words from nargs on
        uint256[4] memory tail = [t0, t1, t2, t3];
        for (uint256 j = nargs; j < 4; j++) {
            ref[j] = tail[j - nargs];
            huff[j] = tail[j - nargs];
        }
        bytes memory dataRef = bytes.concat(_viewCalldata(sel, ref), abi.encode(t2, t3));
        bytes memory dataHuff = bytes.concat(_viewCalldata(sel, huff), abi.encode(t2, t3));
        assembly {
            mstore(dataRef, len)
            mstore(dataHuff, len)
        }
        _equiv(U_A, dataRef, dataHuff);
    }

    /// Every view with arguments with calldata cut short: every length from 4 (selector only) up to one byte
    /// short of its ABI arguments, fully symbolic words, caller A. Both must revert with empty data. (Symbolic
    /// words are fine here: both revert whatever storage holds, so no key outside the universe can matter.)
    function check_equiv_views_shortCalldata(uint256[4] memory w) public {
        _initState();
        (bytes4 sel, uint256 nargs) = _view(_choice("view", NVIEWS - 1)); // all but MINIMUM_LIQUIDITY (no args)
        bytes memory data = _viewCalldata(sel, w);
        uint256 len = 4 + _concrete(_choice("cut", 32 * nargs), 32 * nargs);
        assembly {
            mstore(data, len)
        }
        _equiv(U_A, data, data);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// The universe of the relational proof (concrete keys, so every storage slot is concrete) and the slot of
/// each universe key in the two layouts. Reference (forge inspect): balanceOf 0, allowance 1, isOperator 2,
/// totalSupply 3, pools 4, oracles 5. Huff (src/vault/huff/template.huff): pool word at poolId, price0/price1
/// at poolId + 1 / + 2, totalSupply at id + 3, balanceOf keccak(owner | 1 << 160 . id), allowance
/// keccak(owner | 2 << 160 . spender . id), isOperator keccak(owner | 3 << 160 . spender).
abstract contract EquivUniverse {
    // ---------------------------------------------------------------- addresses: index u in [0, NU)
    uint256 internal constant U_A = 0; // EOA
    uint256 internal constant U_B = 1; // EOA
    uint256 internal constant U_ZERO = 2; // address(0): holds the locked LP shares, never calls
    uint256 internal constant U_T0 = 3; // EquivToken, T0 < T1 < T2
    uint256 internal constant U_T1 = 4;
    uint256 internal constant U_T2 = 5;
    uint256 internal constant U_X = 6; // no code; a token argument only (never a holder or caller)
    uint256 internal constant U_SELF = 7; // the vault being called: the reference or the Huff vault
    uint256 internal constant NU = 8;

    uint256 internal constant M_HOLDERS = 0xBF; // owners, spenders, receivers, `to`: all but X
    uint256 internal constant M_CALLERS = 0xBB; // msg.sender: all but X and address(0)
    uint256 internal constant M_TOKENS = 0x78; // token arguments: T0, T1, T2, X
    uint256 internal constant M_ALL = 0xFF;

    address internal constant A = address(0xA11CE);
    address internal constant B = address(0xB0B0B);
    address internal constant T0 = address(0x10000);
    address internal constant T1 = address(0x20000);
    address internal constant T2 = address(0x30000);
    address internal constant X = address(0x40000);

    // ---------------------------------------------------------------- ids: index i in [0, NID)
    uint256 internal constant ID_T0 = 0; // uint160(T0)
    uint256 internal constant ID_T1 = 1;
    uint256 internal constant ID_T2 = 2;
    uint256 internal constant ID_X = 3; // uint160(X): nobody holds it (I3)
    uint256 internal constant ID_P01 = 4; // LP id poolId(T0, T1)
    uint256 internal constant ID_P02 = 5;
    uint256 internal constant ID_P12 = 6;
    uint256 internal constant ID_OTHER = 7; // OTHER_ID: neither a token id nor a pool id
    uint256 internal constant NID = 8;

    uint256 internal constant MI_ALL = 0xFF;
    uint256 internal constant MI_TOKENS = 0x0F; // T0, T1, T2, X
    uint256 internal constant MI_LP = 0x70; // P01, P02, P12
    /// above uint160 like an LP id, but no pool: its pools / oracles / totalSupply slots in Huff are empty
    uint256 internal constant OTHER_ID = (1 << 255) | 0xD0D0;

    // ---------------------------------------------------------------- pools: index p in [0, NPOOL)
    uint256 internal constant P_01 = 0;
    uint256 internal constant P_02 = 1;
    uint256 internal constant P_12 = 2;
    uint256 internal constant P_0X = 3; // the X pools are never created (I3)
    uint256 internal constant P_1X = 4;
    uint256 internal constant P_2X = 5;
    uint256 internal constant NLIVE = 3; // P01, P02, P12 carry a symbolic state
    uint256 internal constant NPOOL = 6;

    uint256 internal constant MIN_LIQ = 1000;
    uint256 internal constant MASK112 = (1 << 112) - 1;

    uint256 private constant BALANCE_TAG = 1 << 160;
    uint256 private constant ALLOWANCE_TAG = 2 << 160;
    uint256 private constant OPERATOR_TAG = 3 << 160;

    /// the address of a universe index other than SELF
    function _fixedAddr(uint256 u) internal pure returns (address) {
        if (u == U_A) return A;
        if (u == U_B) return B;
        if (u == U_ZERO) return address(0);
        if (u == U_T0) return T0;
        if (u == U_T1) return T1;
        if (u == U_T2) return T2;
        if (u == U_X) return X;
        revert("EquivUniverse: SELF has no fixed address");
    }

    function _poolTokens(uint256 p) internal pure returns (address token0, address token1) {
        if (p == P_01) return (T0, T1);
        if (p == P_02) return (T0, T2);
        if (p == P_12) return (T1, T2);
        if (p == P_0X) return (T0, X);
        if (p == P_1X) return (T1, X);
        if (p == P_2X) return (T2, X);
        revert("EquivUniverse: no such pool");
    }

    /// poolId(token0, token1) = keccak(token0 . token1), the pool's LP id
    function _poolId(uint256 p) internal pure returns (uint256) {
        (address token0, address token1) = _poolTokens(p);
        return uint256(_h2(uint160(token0), uint160(token1)));
    }

    function _id(uint256 i) internal pure returns (uint256) {
        if (i == ID_T0) return uint160(T0);
        if (i == ID_T1) return uint160(T1);
        if (i == ID_T2) return uint160(T2);
        if (i == ID_X) return uint160(X);
        if (i == ID_P01) return _poolId(P_01);
        if (i == ID_P02) return _poolId(P_02);
        if (i == ID_P12) return _poolId(P_12);
        if (i == ID_OTHER) return OTHER_ID;
        revert("EquivUniverse: no such id");
    }

    // ---------------------------------------------------------------- reference layout
    function _refBalSlot(address owner, uint256 id) internal pure returns (bytes32) {
        return _h2(id, uint256(_h2(uint160(owner), 0)));
    }

    function _refAllowSlot(address owner, address spender, uint256 id) internal pure returns (bytes32) {
        return _h2(id, uint256(_h2(uint160(spender), uint256(_h2(uint160(owner), 1)))));
    }

    function _refOpSlot(address owner, address spender) internal pure returns (bytes32) {
        return _h2(uint160(spender), uint256(_h2(uint160(owner), 2)));
    }

    function _refSupplySlot(uint256 id) internal pure returns (bytes32) {
        return _h2(id, 3);
    }

    function _refPoolSlot(uint256 pid) internal pure returns (bytes32) {
        return _h2(pid, 4);
    }

    /// k = 0: price0CumulativeLast, k = 1: price1CumulativeLast
    function _refOracleSlot(uint256 pid, uint256 k) internal pure returns (bytes32) {
        unchecked {
            return bytes32(uint256(_h2(pid, 5)) + k);
        }
    }

    // ---------------------------------------------------------------- Huff layout
    function _huffBalSlot(address owner, uint256 id) internal pure returns (bytes32) {
        return _h2(uint256(uint160(owner)) | BALANCE_TAG, id);
    }

    function _huffAllowSlot(address owner, address spender, uint256 id) internal pure returns (bytes32) {
        return _h3(uint256(uint160(owner)) | ALLOWANCE_TAG, uint160(spender), id);
    }

    function _huffOpSlot(address owner, address spender) internal pure returns (bytes32) {
        return _h2(uint256(uint160(owner)) | OPERATOR_TAG, uint160(spender));
    }

    function _huffSupplySlot(uint256 id) internal pure returns (bytes32) {
        unchecked {
            return bytes32(id + 3);
        }
    }

    function _huffPoolSlot(uint256 pid) internal pure returns (bytes32) {
        return bytes32(pid);
    }

    function _huffOracleSlot(uint256 pid, uint256 k) internal pure returns (bytes32) {
        unchecked {
            return bytes32(pid + 1 + k);
        }
    }

    // ---------------------------------------------------------------- EquivToken layout
    function _tokBalSlot(address account) internal pure returns (bytes32) {
        return _h2(uint160(account), 0);
    }

    function _tokAllowSlot(address owner, address spender) internal pure returns (bytes32) {
        return _h2(uint160(spender), uint256(_h2(uint160(owner), 1)));
    }

    // ---------------------------------------------------------------- hashing without allocating memory
    // (abi.encode allocates on every call: thousands of slots per step would grow memory without bound)
    function _h2(uint256 a, uint256 b) internal pure returns (bytes32 r) {
        assembly {
            mstore(0x00, a)
            mstore(0x20, b)
            r := keccak256(0x00, 0x40)
        }
    }

    /// in the free memory area, without moving the free memory pointer
    function _h3(uint256 a, uint256 b, uint256 c) internal pure returns (bytes32 r) {
        assembly {
            let m := mload(0x40)
            mstore(m, a)
            mstore(add(m, 0x20), b)
            mstore(add(m, 0x40), c)
            r := keccak256(m, 0x60)
        }
    }

    // ---------------------------------------------------------------- branch-free boolean helpers
    // Solidity's && / || compile to JUMPIs: on symbolic operands halmos would fork a path per operand.
    function _and(bool a, bool b) internal pure returns (bool c) {
        assembly {
            c := and(a, b)
        }
    }

    function _or(bool a, bool b) internal pure returns (bool c) {
        assembly {
            c := or(a, b)
        }
    }

    function _bit(bool a) internal pure returns (uint256 b) {
        assembly {
            b := a
        }
    }

    function _popcount(uint256 mask) internal pure returns (uint256 n) {
        for (; mask != 0; mask &= mask - 1) n++;
    }
}

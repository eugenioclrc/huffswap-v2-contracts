// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {SymTest} from "halmos-cheatcodes/SymTest.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {etchWETH} from "../../vault/mocks.sol";
import {IVault} from "../../vault/IVault.sol";
import {VAULT_INITCODE} from "./VaultBytecode.sol";
import {EquivUniverse} from "./EquivUniverse.sol";
import {EquivToken, NRET, NBAL} from "./EquivToken.sol";

/// Relational inductive step between the Solidity reference vault and the Huff vault (product program).
/// A check builds the symbolic state (_initState: R and I hold by construction / assumption), picks a caller
/// and arguments over the universe (EquivUniverse) and runs _equiv, which calls the reference, then the Huff
/// vault from the same token state, and asserts: same success, same returndata bytes, the same token-side
/// effects, R (both layouts hold the same value on every universe key, both vaults unlocked) and I afterwards.
/// See README.md for the claim, the API and the assumptions. Do not edit: inherit it.
abstract contract VaultEquivBase is Test, SymTest, EquivUniverse {
    /// An address argument: universe index u, plus nonzero high bits (above bit 160) for the dirty variant.
    struct Addr {
        uint256 u;
        uint256 hi;
    }

    address internal refVault;
    address internal huffVault;

    uint256 private constant NTOK = 3; // T0, T1, T2
    uint256 private constant TW = 20; // token words per token, see _tokenSlot
    uint256 private constant PW = 9; // pool words per live pool, see _poolWords
    uint256 private constant ZERO_POS = 2; // position of address(0) among the holders (A, B, address(0), ...)

    function setUp() public virtual {
        refVault = address(new HuffSwapVault(etchWETH(vm)));
        huffVault = _create(_huffInitcode());
        bytes memory tokenCode = address(new EquivToken()).code;
        vm.etch(T0, tokenCode);
        vm.etch(T1, tokenCode);
        vm.etch(T2, tokenCode);
        for (uint256 p; p < NPOOL; p++) {
            require(_poolId(p) > type(uint160).max, "LP id in the token-id range");
        }
    }

    /// The Huff initcode under proof (pinned in VaultBytecode.sol). Mutation tests override it.
    function _huffInitcode() internal view virtual returns (bytes memory) {
        return VAULT_INITCODE;
    }

    function _create(bytes memory initcode) internal returns (address a) {
        assembly {
            a := create(0, add(initcode, 0x20), mload(initcode))
        }
        require(a != address(0), "vault deploy failed");
    }

    // ================================================================ addresses and choices

    /// The address of universe index u on one side: SELF is the vault being called.
    function _addr(uint256 u, bool huffSide) internal view returns (address) {
        if (u == U_SELF) return huffSide ? huffVault : refVault;
        return _fixedAddr(u);
    }

    /// The ABI word of an address argument on one side (with its dirty high bits).
    function _w(Addr memory a, bool huffSide) internal view returns (uint256) {
        return (a.hi << 160) | uint160(_addr(a.u, huffSide));
    }

    /// The words of a path (address[] calldata) on one side, for abi.encodeWithSelector(sel, words, ...).
    function _words(Addr[] memory path, bool huffSide) internal view returns (uint256[] memory w) {
        w = new uint256[](path.length);
        for (uint256 k; k < path.length; k++) {
            w[k] = _w(path[k], huffSide);
        }
    }

    /// A symbolic choice in [0, n): halmos follows one path per value. Concrete tests override it.
    function _choice(string memory name, uint256 n) internal virtual returns (uint256 i) {
        require(n > 0 && n < 256, "choice range");
        i = svm.createUint(8, name);
        vm.assume(i < n);
    }

    /// Nonzero high bits for a dirty address word. Concrete tests override it.
    function _dirtyHigh(string memory name) internal virtual returns (uint256 hi) {
        hi = svm.createUint(96, name);
        vm.assume(hi != 0);
    }

    /// The i-th set bit of mask (i symbolic: one path per set bit).
    function _nth(uint256 mask, uint256 i, uint256 width) internal pure returns (uint256 k) {
        uint256 j;
        for (k = 0; k < width; k++) {
            if (mask & (1 << k) == 0) continue;
            if (i == j) return k;
            j++;
        }
        revert("choice out of range");
    }

    /// A universe index in mask (one path each).
    function _pick(string memory name, uint256 mask) internal returns (uint256) {
        return _nth(mask, _choice(name, _popcount(mask)), NU);
    }

    function _pickCaller() internal returns (uint256) {
        return _pick("caller", M_CALLERS);
    }

    /// An address argument over mask, plus (allowDirty) one dirty word: the lowest address of mask with
    /// symbolic nonzero bits above 160, which both vaults must reject with empty revert data.
    function _pickAddr(string memory name, uint256 mask, bool allowDirty) internal returns (Addr memory a) {
        uint256 n = _popcount(mask);
        uint256 i = _choice(name, allowDirty ? n + 1 : n);
        if (allowDirty && i == n) {
            a.u = _nth(mask, 0, NU);
            a.hi = _dirtyHigh(name);
        } else {
            a.u = _nth(mask, i, NU);
        }
    }

    /// An id index in mask (MI_*), one path each.
    function _pickIdIndex(string memory name, uint256 mask) internal returns (uint256) {
        return _nth(mask, _choice(name, _popcount(mask)), NID);
    }

    /// An id value in mask (MI_*), one path each.
    function _pickId(string memory name, uint256 mask) internal returns (uint256) {
        return _id(_pickIdIndex(name, mask));
    }

    // ================================================================ state writers (both layouts)

    function _put2(bytes32 refSlot, bytes32 huffSlot, uint256 v) internal {
        vm.store(refVault, refSlot, bytes32(v));
        vm.store(huffVault, huffSlot, bytes32(v));
    }

    function _putBalance(uint256 h, uint256 i, uint256 v) internal {
        uint256 id = _id(i);
        _put2(_refBalSlot(_addr(h, false), id), _huffBalSlot(_addr(h, true), id), v);
    }

    function _putAllowance(uint256 o, uint256 s, uint256 i, uint256 v) internal {
        uint256 id = _id(i);
        _put2(
            _refAllowSlot(_addr(o, false), _addr(s, false), id), _huffAllowSlot(_addr(o, true), _addr(s, true), id), v
        );
    }

    /// v is the bool's storage word: 0 or 1 in both layouts
    function _putOperator(uint256 o, uint256 s, uint256 v) internal {
        _put2(_refOpSlot(_addr(o, false), _addr(s, false)), _huffOpSlot(_addr(o, true), _addr(s, true)), v);
    }

    function _putPool(uint256 p, uint256 r0, uint256 r1, uint256 tsLast, uint256 c0, uint256 c1, uint256 supply)
        internal
    {
        uint256 pid = _poolId(p);
        _put2(_refPoolSlot(pid), _huffPoolSlot(pid), r0 | (r1 << 112) | (tsLast << 224));
        _put2(_refOracleSlot(pid, 0), _huffOracleSlot(pid, 0), c0);
        _put2(_refOracleSlot(pid, 1), _huffOracleSlot(pid, 1), c1);
        _put2(_refSupplySlot(pid), _huffSupplySlot(pid), supply);
    }

    // ================================================================ token writers (shared tokens)

    function _token(uint256 t) internal pure returns (address) {
        require(t == U_T0 || t == U_T1 || t == U_T2, "not a token");
        return _fixedAddr(t);
    }

    /// Token balance of holder h; SELF sets the balance of each vault (R: the same value).
    function _putTokenBalance(uint256 t, uint256 h, uint256 v) internal {
        address tok = _token(t);
        if (h == U_SELF) {
            vm.store(tok, _tokBalSlot(refVault), bytes32(v));
            vm.store(tok, _tokBalSlot(huffVault), bytes32(v));
        } else {
            vm.store(tok, _tokBalSlot(_fixedAddr(h)), bytes32(v));
        }
    }

    /// Token allowance of caller c to the vault, for both vaults (c = SELF: each vault to itself).
    function _putTokenAllowance(uint256 t, uint256 c, uint256 v) internal {
        address tok = _token(t);
        vm.store(tok, _tokAllowSlot(_addr(c, false), refVault), bytes32(v));
        vm.store(tok, _tokAllowSlot(_addr(c, true), huffVault), bytes32(v));
    }

    /// RET_* for transferFrom and transfer, BAL_* for balanceOf (EquivToken.sol)
    function _setTokenModes(uint256 t, uint256 transferFromMode, uint256 transferMode, uint256 balanceOfMode)
        internal
    {
        address tok = _token(t);
        vm.store(tok, bytes32(uint256(2)), bytes32(transferFromMode));
        vm.store(tok, bytes32(uint256(3)), bytes32(transferMode));
        vm.store(tok, bytes32(uint256(4)), bytes32(balanceOfMode));
    }

    /// transferFrom credits its receiver amount + extra - fee
    function _setTokenFlows(uint256 t, uint256 fee, uint256 extra) internal {
        address tok = _token(t);
        vm.store(tok, bytes32(uint256(5)), bytes32(fee));
        vm.store(tok, bytes32(uint256(6)), bytes32(extra));
    }

    function _setTokenWord(uint256 t, uint256 word) internal {
        vm.store(_token(t), bytes32(uint256(7)), bytes32(word));
    }

    function _setTokenThreshold(uint256 t, uint256 threshold) internal {
        vm.store(_token(t), bytes32(uint256(8)), bytes32(threshold));
    }

    /// Every behaviour knob of token t symbolic: modes, fee, extra inflow, returned word, threshold.
    /// Each token call then forks per mode: use it for the tokens a check is about.
    function _symbolicToken(uint256 t) internal {
        uint256 transferFromMode = svm.createUint(8, "transferFromMode");
        uint256 transferMode = svm.createUint(8, "transferMode");
        uint256 balanceOfMode = svm.createUint(8, "balanceOfMode");
        vm.assume(transferFromMode < NRET);
        vm.assume(transferMode < NRET);
        vm.assume(balanceOfMode < NBAL);
        _setTokenModes(t, transferFromMode, transferMode, balanceOfMode);
        _setTokenFlows(t, svm.createUint256("fee"), svm.createUint256("extra"));
        _setTokenWord(t, svm.createUint256("returnWord"));
        _setTokenThreshold(t, svm.createUint256("balanceThreshold"));
    }

    // ================================================================ the symbolic state

    /// The symbolic abstract state: a fresh value on every universe key, written into both layouts and the
    /// shared tokens (R by construction), with the invariant I assumed. Tokens behave as standard ERC20s.
    ///   I1 per live pool: supply == 0 => reserves 0; supply != 0 => both reserves >= 1, supply >= 1000 and
    ///      address(0) holds 1000 shares (the reserves are uint112 by their packing)
    ///   I2 per live pool: supply == the sum of the holders' shares (exact, no overflow)
    ///   I3 the pools with X are never created (all their words 0) and nobody holds id(X)
    ///   I4 address(0) has no allowance and no operator (it never calls)
    ///   I5 operator words are 0 or 1
    ///   I6 totalSupply of an id that is no pool is 0
    function _initState() internal virtual {
        vm.warp(svm.createUint(64, "timestamp"));
        // halmos keeps a vault's storage as one Store chain per key shape and a load walks it from the newest
        // store: the keys every step reads (pools, LP balances) go in last
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) != 0) _symApprovals(h);
        }
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) != 0) _symBalances(h);
        }
        for (uint256 p; p < NLIVE; p++) {
            _symPool(p);
        }
        for (uint256 t = U_T0; t <= U_T2; t++) {
            _symTokenState(t);
        }
        // halmos adds a key shape to a storage the first time it reads one, which changes the storage digest
        // (see _equivValue): read the shapes no store above created (totalSupply / pools / oracles of an id
        // that is no pool: keccak(id . 3) in the reference, raw id + 3 in Huff) so a view does not look like
        // a write
        _refLoad(_refSupplySlot(_id(ID_T0)));
        vm.load(huffVault, _huffSupplySlot(_id(ID_T0)));
    }

    function _symPool(uint256 p) private {
        uint256 supply = svm.createUint256("totalSupply");
        uint256 r0 = svm.createUint(112, "reserve0");
        uint256 r1 = svm.createUint(112, "reserve1");
        _putPool(
            p,
            r0,
            r1,
            svm.createUint(32, "blockTimestampLast"),
            svm.createUint256("price0CumulativeLast"),
            svm.createUint256("price1CumulativeLast"),
            supply
        );
        vm.assume(_or(supply != 0, _and(r0 == 0, r1 == 0)));
        vm.assume(_or(supply == 0, _and(_and(r0 != 0, r1 != 0), supply >= MIN_LIQ)));
        uint256 sum;
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) == 0) continue;
            uint256 b;
            unchecked {
                // unchecked: a checked product would branch on its symbolic overflow test
                b = h == U_ZERO ? MIN_LIQ * _bit(supply != 0) : svm.createUint256("lpBalance");
            }
            _putBalance(h, ID_P01 + p, b);
            uint256 next;
            unchecked {
                next = sum + b;
            }
            vm.assume(next >= sum);
            sum = next;
        }
        vm.assume(sum == supply);
    }

    function _symBalances(uint256 o) private {
        _putBalance(o, ID_T0, svm.createUint256("balance"));
        _putBalance(o, ID_T1, svm.createUint256("balance"));
        _putBalance(o, ID_T2, svm.createUint256("balance"));
        _putBalance(o, ID_OTHER, svm.createUint256("balance"));
    }

    function _symApprovals(uint256 o) private {
        if (o == U_ZERO) return; // I4
        for (uint256 s; s < NU; s++) {
            if (M_HOLDERS & (1 << s) == 0) continue;
            _putOperator(o, s, svm.createUint(1, "isOperator"));
            for (uint256 i; i < NID; i++) {
                _putAllowance(o, s, i, svm.createUint256("allowance"));
            }
        }
    }

    function _symTokenState(uint256 t) private {
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) != 0) _putTokenBalance(t, h, svm.createUint256("tokenBalance"));
        }
        for (uint256 c; c < NU; c++) {
            if (M_CALLERS & (1 << c) != 0) _putTokenAllowance(t, c, svm.createUint256("tokenAllowance"));
        }
    }

    // ================================================================ the relational step

    function _equiv(uint256 caller, bytes memory dataRef, bytes memory dataHuff)
        internal
        returns (bool ok, bytes memory ret)
    {
        return _equivValue(caller, 0, dataRef, dataHuff);
    }

    /// Calls the reference with dataRef, restores the shared token words, calls the Huff vault with dataHuff
    /// (same caller, SELF substituted), then asserts the outcomes, the token-side effects, R and I. Leaves
    /// the product state consistent (the reference vault's token words set to their post-call values), so
    /// a check can chain calls. Returns the reference's outcome.
    function _equivValue(uint256 caller, uint256 value, bytes memory dataRef, bytes memory dataHuff)
        internal
        returns (bool okRef, bytes memory retRef)
    {
        uint256[] memory poolPre = _poolWords();
        uint256[] memory pre = _tokenWords();
        (bytes32 refDigest, bytes32 huffDigest) = (_storageDigest(refVault), _storageDigest(huffVault));
        (okRef, retRef) = _callAs(caller, false, value, dataRef);
        uint256[] memory postRef = _tokenWords();
        _storeTokenWords(pre, false);
        (bool okHuff, bytes memory retHuff) = _callAs(caller, true, value, dataHuff);

        assert(okRef == okHuff);
        _assertSameBytes(retRef, retHuff);
        assert(refVault.balance == huffVault.balance);
        _assertTokenEffects(pre, postRef, _tokenWords());
        // R and I held before the call; if neither vault's storage changed, they still hold
        if (
            refDigest == bytes32(0) || refDigest != _storageDigest(refVault)
                || huffDigest != _storageDigest(huffVault)
        ) {
            _assertRelatedAndFixedInvariant();
            _assertPoolInvariantAfter(poolPre);
        }
        _assertUnlocked();
        _storeTokenWords(postRef, true);
    }

    /// halmos: a digest of the address's storage terms, which changes with every store (svm.snapshotStorage);
    /// a concrete EVM has no such cheatcode and returns 0, so concrete runs always check everything.
    function _storageDigest(address a) internal view returns (bytes32 d) {
        (bool ok, bytes memory ret) =
            address(svm).staticcall(abi.encodeWithSelector(bytes4(0x5dbb8438), a)); // snapshotStorage(address)
        if (ok && ret.length == 32) d = abi.decode(ret, (bytes32));
    }

    function _callAs(uint256 caller, bool huffSide, uint256 value, bytes memory data)
        internal
        returns (bool ok, bytes memory ret)
    {
        address from = _addr(caller, huffSide);
        if (value != 0) vm.deal(from, value);
        vm.prank(from);
        (ok, ret) = (huffSide ? huffVault : refVault).call{value: value}(data);
    }

    /// Same length and same bytes (the tail word masked to the length).
    function _assertSameBytes(bytes memory a, bytes memory b) internal pure {
        assert(a.length == b.length);
        uint256 diff;
        for (uint256 i; i < a.length; i += 32) {
            uint256 x;
            uint256 y;
            assembly {
                x := mload(add(add(a, 0x20), i))
                y := mload(add(add(b, 0x20), i))
            }
            uint256 left = a.length - i;
            if (left < 32) {
                uint256 keep = ~(type(uint256).max >> (left * 8));
                x &= keep;
                y &= keep;
            }
            diff |= x ^ y;
        }
        assert(diff == 0);
    }

    // ================================================================ token words

    /// Token word k of token U_T0 + k / TW, j = k % TW:
    ///   j < 6: balance of universe index j (A, B, address(0), T0, T1, T2): one key shared by both vaults
    ///   j = 6 / 7: balance of the reference / Huff vault
    ///   j = 8 + 2c / 9 + 2c: allowance of the c-th caller (M_CALLERS order, SELF = the vault itself) to
    ///   the reference / Huff vault
    function _tokenSlot(uint256 k) internal view returns (address tok, bytes32 slot) {
        uint256 j = k % TW;
        tok = _token(U_T0 + k / TW);
        if (j < 6) return (tok, _tokBalSlot(_fixedAddr(j)));
        if (j < 8) return (tok, _tokBalSlot(j == 6 ? refVault : huffVault));
        bool huffSide = (j - 8) % 2 == 1;
        uint256 c = _nth(M_CALLERS, (j - 8) / 2, NU);
        return (tok, _tokAllowSlot(_addr(c, huffSide), huffSide ? huffVault : refVault));
    }

    function _tokenWords() internal view returns (uint256[] memory w) {
        w = new uint256[](NTOK * TW);
        for (uint256 k; k < w.length; k++) {
            (address tok, bytes32 slot) = _tokenSlot(k);
            w[k] = uint256(vm.load(tok, slot));
        }
    }

    /// refSideOnly: only the reference vault's own words (j = 6 and the even allowance words)
    function _storeTokenWords(uint256[] memory w, bool refSideOnly) internal {
        for (uint256 k; k < w.length; k++) {
            uint256 j = k % TW;
            if (refSideOnly && j != 6 && (j < 8 || j % 2 == 1)) continue;
            (address tok, bytes32 slot) = _tokenSlot(k);
            vm.store(tok, slot, bytes32(w[k]));
        }
    }

    /// Both calls had the same effect on the shared keys and on each vault's own keys, and neither touched
    /// the other vault's keys.
    function _assertTokenEffects(uint256[] memory pre, uint256[] memory postRef, uint256[] memory postHuff)
        internal
        pure
    {
        for (uint256 t; t < NTOK; t++) {
            uint256 o = t * TW;
            for (uint256 j; j < 6; j++) {
                assert(postRef[o + j] == postHuff[o + j]);
            }
            for (uint256 j = 6; j < TW; j += 2) {
                assert(postRef[o + j] == postHuff[o + j + 1]);
                assert(postRef[o + j + 1] == pre[o + j + 1]);
                assert(postHuff[o + j] == pre[o + j]);
            }
        }
    }

    // ================================================================ R and I after the call

    function _refLoad(bytes32 slot) internal view returns (uint256) {
        return uint256(vm.load(refVault, slot));
    }

    /// R on one key: the same word in both layouts; returns it (reference side).
    function _sameWord(bytes32 refSlot, bytes32 huffSlot) internal view returns (uint256 v) {
        v = uint256(vm.load(refVault, refSlot));
        assert(v == uint256(vm.load(huffVault, huffSlot)));
    }

    /// R on every universe key (SELF: each vault's own address in its own layout), and on the way the
    /// clauses of I that fix single words: I3 (X pools empty, nobody holds id(X)), I4 (address(0) has no
    /// allowance or operator), I5 (operator words 0/1), I6 (no supply for an id that is no pool).
    function _assertRelatedAndFixedInvariant() internal view {
        for (uint256 o; o < NU; o++) {
            if (M_HOLDERS & (1 << o) == 0) continue;
            for (uint256 i; i < NID; i++) {
                uint256 id = _id(i);
                uint256 v = _sameWord(_refBalSlot(_addr(o, false), id), _huffBalSlot(_addr(o, true), id));
                if (i == ID_X) assert(v == 0);
            }
            for (uint256 s; s < NU; s++) {
                if (M_HOLDERS & (1 << s) != 0) _assertRelatedPair(o, s);
            }
        }
        for (uint256 i; i < NID; i++) {
            uint256 v = _sameWord(_refSupplySlot(_id(i)), _huffSupplySlot(_id(i)));
            if (MI_LP & (1 << i) == 0) assert(v == 0);
        }
        for (uint256 p; p < NPOOL; p++) {
            uint256 pid = _poolId(p);
            uint256 v = _sameWord(_refPoolSlot(pid), _huffPoolSlot(pid));
            v |= _sameWord(_refOracleSlot(pid, 0), _huffOracleSlot(pid, 0));
            v |= _sameWord(_refOracleSlot(pid, 1), _huffOracleSlot(pid, 1));
            if (p >= NLIVE) {
                v |= _sameWord(_refSupplySlot(pid), _huffSupplySlot(pid));
                assert(v == 0);
            }
        }
    }

    function _assertRelatedPair(uint256 o, uint256 s) private view {
        address oRef = _addr(o, false);
        address sRef = _addr(s, false);
        address oHuff = _addr(o, true);
        address sHuff = _addr(s, true);
        uint256 v = _sameWord(_refOpSlot(oRef, sRef), _huffOpSlot(oHuff, sHuff));
        assert(v >> 1 == 0);
        if (o == U_ZERO) assert(v == 0);
        for (uint256 i; i < NID; i++) {
            uint256 id = _id(i);
            v = _sameWord(_refAllowSlot(oRef, sRef, id), _huffAllowSlot(oHuff, sHuff, id));
            if (o == U_ZERO) assert(v == 0);
        }
    }

    /// Reference side, per live pool: supply, packed reserves, then the LP balance of each holder.
    function _poolWords() internal view returns (uint256[] memory w) {
        w = new uint256[](NLIVE * PW);
        for (uint256 p; p < NLIVE; p++) {
            uint256 pid = _poolId(p);
            uint256 k = p * PW;
            w[k++] = _refLoad(_refSupplySlot(pid));
            w[k++] = _refLoad(_refPoolSlot(pid));
            for (uint256 h; h < NU; h++) {
                if (M_HOLDERS & (1 << h) != 0) w[k++] = _refLoad(_refBalSlot(_addr(h, false), pid));
            }
        }
    }

    /// I1/I2 after the call (reference side; the Huff side equals it by R), only for the pools whose words
    /// changed: an unchanged pool satisfies them by assumption, and the solver is not asked.
    function _assertPoolInvariantAfter(uint256[] memory poolPre) internal view {
        uint256[] memory post = _poolWords();
        for (uint256 p; p < NLIVE; p++) {
            uint256 changed;
            for (uint256 k = p * PW; k < (p + 1) * PW; k++) {
                changed |= post[k] ^ poolPre[k];
            }
            if (changed != 0) _assertPoolInvariant(post, p * PW);
        }
    }

    /// R and every clause of I on the current state (concrete tests use it on their pre-state).
    function _assertInvariantNow() internal view {
        _assertRelatedAndFixedInvariant();
        uint256[] memory w = _poolWords();
        for (uint256 p; p < NLIVE; p++) {
            _assertPoolInvariant(w, p * PW);
        }
    }

    /// I1 and I2 from a pool's words at offset o of _poolWords.
    function _assertPoolInvariant(uint256[] memory w, uint256 o) internal pure {
        uint256 supply = w[o];
        uint256 r0 = w[o + 1] & MASK112;
        uint256 r1 = (w[o + 1] >> 112) & MASK112;
        uint256 zeroShares = w[o + 2 + ZERO_POS];
        assert(_or(supply != 0, _and(r0 == 0, r1 == 0)));
        assert(_or(supply == 0, _and(_and(r0 != 0, r1 != 0), _and(supply >= MIN_LIQ, zeroShares == MIN_LIQ))));
        uint256 sum;
        bool overflow;
        for (uint256 k = o + 2; k < o + PW; k++) {
            uint256 next;
            unchecked {
                next = sum + w[k];
            }
            overflow = _or(overflow, next < sum);
            sum = next;
        }
        assert(_and(!overflow, sum == supply));
    }

    /// The transient lock is part of R: both vaults must be unlocked after the call. swapInternal with an empty
    /// path and no deadline reverts Reentrancy() while locked and InvalidPath() otherwise, and writes nothing.
    /// (transfer is no probe: it has no lock.)
    function _assertUnlocked() internal {
        bytes memory probe =
            abi.encodeCall(IVault.swapInternal, (new address[](0), uint256(0), uint256(0), type(uint256).max));
        vm.prank(A);
        (bool okRef, bytes memory retRef) = refVault.call(probe);
        vm.prank(A);
        (bool okHuff, bytes memory retHuff) = huffVault.call(probe);
        assert(!okRef && !okHuff);
        _assertSameBytes(retRef, retHuff);
        assert(keccak256(retRef) == keccak256(abi.encodeWithSelector(HuffSwapVault.InvalidPath.selector)));
    }

    // ================================================================ reading the pre-state (to narrow a check)

    function _refBalance(uint256 h, uint256 i) internal view returns (uint256) {
        return _refLoad(_refBalSlot(_addr(h, false), _id(i)));
    }

    function _refSupply(uint256 p) internal view returns (uint256) {
        return _refLoad(_refSupplySlot(_poolId(p)));
    }

    function _refReserves(uint256 p) internal view returns (uint256 r0, uint256 r1, uint256 tsLast) {
        uint256 packed = _refLoad(_refPoolSlot(_poolId(p)));
        return (packed & MASK112, (packed >> 112) & MASK112, packed >> 224);
    }

    function _tokenBalance(uint256 t, uint256 h) internal view returns (uint256) {
        return uint256(vm.load(_token(t), _tokBalSlot(_addr(h, false))));
    }

    // ================================================================ mutation sanity helper

    /// A copy of code with every PUSH4 `from` (0x63 . from) replaced by PUSH4 `to`; reverts if there is none.
    function _patchPush4(bytes memory code, bytes4 from, bytes4 to) internal pure returns (bytes memory out) {
        out = bytes.concat(code);
        uint256 hits;
        assembly {
            let want := or(0x6300000000, shr(224, from))
            let keep := not(shl(216, 0xffffffff))
            let p := add(out, 0x20)
            for { let end := add(p, sub(mload(out), 4)) } lt(p, end) { p := add(p, 1) } {
                let w := mload(p)
                if eq(shr(216, w), want) {
                    mstore(p, or(and(w, keep), shr(8, to)))
                    hits := add(hits, 1)
                }
            }
        }
        require(hits > 0, "selector not found");
    }
}

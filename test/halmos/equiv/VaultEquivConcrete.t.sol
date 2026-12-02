// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {
    RET_NOTHING, RET_WORD, RET_REVERT, RET_SHORT, RET_LONG, BAL_REVERT, BAL_SHORT, BAL_EMPTY, BAL_LONG,
    BAL_REVERT_ABOVE
} from "./EquivToken.sol";

/// The harness logic without halmos: _equiv (outcome, returndata, token effects, R, I, lock) over a concrete
/// state that satisfies R and I, on calls of every function and token behaviour; the pick helpers; and
/// mutants it must reject. Every call chains on the product state the previous _equiv left.
contract VaultEquivConcreteTest is VaultEquivBase {
    uint256 internal constant NOW = 1_700_000_000;
    uint256 internal constant MAX = type(uint256).max;
    bytes internal constant PANIC_ASSERT = abi.encodeWithSignature("Panic(uint256)", 1);

    uint256[] internal choices;
    uint256 internal nextChoice;

    function setUp() public override {
        super.setUp();
        vm.warp(NOW);
        _seedState();
        _assertInvariantNow();
    }

    // ---------------------------------------------------------------- concrete choices

    function _choice(string memory, uint256 n) internal override returns (uint256 i) {
        i = choices[nextChoice++];
        require(i < n, "choice out of range");
    }

    function _dirtyHigh(string memory) internal pure override returns (uint256) {
        return 0xdead;
    }

    // ---------------------------------------------------------------- a concrete R and I state

    function _seedState() internal {
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) == 0) continue;
            _putBalance(h, ID_T0, 1e21 + h);
            _putBalance(h, ID_T1, 2e21 + h);
            _putBalance(h, ID_T2, 3e21 + h);
            _putBalance(h, ID_OTHER, 7 + h);
        }
        _putAllowance(U_A, U_B, ID_T0, 5e20);
        _putAllowance(U_A, U_B, ID_P01, MAX);
        _putAllowance(U_B, U_T0, ID_T1, 1);
        _putAllowance(U_SELF, U_A, ID_T2, 3);
        _putOperator(U_B, U_A, 1);
        // P01 and P02 live, P12 never created
        _putPool(P_01, 1e21, 4e21, NOW - 100, 11, 22, 2e21);
        _putBalance(U_ZERO, ID_P01, 1000);
        _putBalance(U_A, ID_P01, 15e20);
        _putBalance(U_B, ID_P01, 5e20 - 1000);
        _putPool(P_02, 5e20, 5e20, NOW, 0, 0, 5e20);
        _putBalance(U_ZERO, ID_P02, 1000);
        _putBalance(U_T0, ID_P02, 2e20);
        _putBalance(U_SELF, ID_P02, 1e20);
        _putBalance(U_A, ID_P02, 2e20 - 1000);
        for (uint256 t = U_T0; t <= U_T2; t++) {
            for (uint256 h; h < NU; h++) {
                if (M_HOLDERS & (1 << h) != 0) _putTokenBalance(t, h, 1e24);
            }
            for (uint256 c; c < NU; c++) {
                if (M_CALLERS & (1 << c) != 0) _putTokenAllowance(t, c, c == U_B ? 1e21 : MAX);
            }
        }
    }

    // ---------------------------------------------------------------- helpers

    function _a(uint256 u, bool huffSide) internal view returns (uint256) {
        return uint160(_addr(u, huffSide));
    }

    function _path(uint256 a, uint256 b) internal view returns (uint256[] memory p) {
        p = new uint256[](2);
        (p[0], p[1]) = (_a(a, false), _a(b, false));
    }

    function _path3(uint256 a, uint256 b, uint256 c) internal view returns (uint256[] memory p) {
        p = new uint256[](3);
        (p[0], p[1], p[2]) = (_a(a, false), _a(b, false), _a(c, false));
    }

    /// same calldata for both sides (no SELF argument)
    function _same(uint256 caller, bytes memory data) internal returns (bool ok, bytes memory ret) {
        return _equiv(caller, data, data);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length >= 4) s = bytes4(ret);
    }

    function equivExternal(uint256 caller, bytes calldata dataRef, bytes calldata dataHuff) external {
        _equiv(caller, dataRef, dataHuff);
    }

    function _expectRejected(uint256 caller, bytes memory data) internal {
        (bool ok, bytes memory err) = address(this).call(abi.encodeCall(this.equivExternal, (caller, data, data)));
        assertFalse(ok, "the harness accepted a difference");
        assertEq(err, PANIC_ASSERT);
    }

    // ---------------------------------------------------------------- views and pure functions

    function test_balanceViews() public {
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) == 0) continue;
            for (uint256 i; i < NID; i++) {
                _equiv(
                    U_B,
                    abi.encodeCall(IVault.balanceOf, (_addr(h, false), _id(i))),
                    abi.encodeCall(IVault.balanceOf, (_addr(h, true), _id(i)))
                );
            }
            _equiv(
                U_A,
                abi.encodeCall(IVault.isOperator, (_addr(h, false), A)),
                abi.encodeCall(IVault.isOperator, (_addr(h, true), A))
            );
        }
    }

    function test_otherViews() public {
        (bool ok, bytes memory ret) = _same(U_A, abi.encodeCall(IVault.balanceOf, (A, _id(ID_P01))));
        assertTrue(ok);
        assertEq(abi.decode(ret, (uint256)), 15e20);
        _same(U_A, abi.encodeCall(IVault.allowance, (A, B, _id(ID_T0))));
        _same(U_A, abi.encodeCall(IVault.allowance, (A, B, _id(ID_P01))));
        _equiv(
            U_A,
            abi.encodeCall(IVault.allowance, (refVault, A, _id(ID_T2))),
            abi.encodeCall(IVault.allowance, (huffVault, A, _id(ID_T2)))
        );
        _same(U_A, abi.encodeCall(IVault.isOperator, (B, A)));
        for (uint256 i; i < NID; i++) {
            _same(U_T1, abi.encodeCall(IVault.totalSupply, (_id(i))));
        }
        for (uint256 p; p < NPOOL; p++) {
            _same(U_A, abi.encodeCall(IVault.pools, (bytes32(_poolId(p)))));
            _same(U_A, abi.encodeCall(IVault.oracles, (bytes32(_poolId(p)))));
            _same(U_A, abi.encodeCall(IVault.totalSupply, (_poolId(p))));
        }
        _same(U_A, abi.encodeCall(IVault.poolId, (T0, T1)));
        _same(U_A, abi.encodeCall(IVault.MINIMUM_LIQUIDITY, ()));
        _same(U_A, abi.encodeCall(IVault.supportsInterface, (0x0f632fb3)));
        _same(U_A, abi.encodeCall(IVault.supportsInterface, (0x01ffc9a7)));
        _same(U_A, abi.encodeCall(IVault.supportsInterface, (0xdeadbeef)));
        // malformed: dirty owner, short calldata, unknown selector, empty calldata
        (ok, ret) = _same(U_A, abi.encodeWithSelector(IVault.balanceOf.selector, (uint256(1) << 160) | uint160(A), 1));
        assertFalse(ok);
        assertEq(ret.length, 0);
        _same(U_A, abi.encodeWithSelector(IVault.balanceOf.selector, uint256(uint160(A))));
        _same(U_A, hex"deadbeef");
        _same(U_A, "");
    }

    function test_callValueReverts() public {
        bytes memory data = abi.encodeCall(IVault.MINIMUM_LIQUIDITY, ());
        (bool ok,) = _equivValue(U_A, 1, data, data);
        assertFalse(ok);
        data = abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T1), 1e18, 0, NOW);
        (ok,) = _equivValue(U_B, 5, data, data);
        assertFalse(ok);
    }

    // ---------------------------------------------------------------- ledger

    function test_ledger() public {
        uint256 id = _id(ID_T0);
        (bool ok,) = _same(U_A, abi.encodeCall(IVault.transfer, (B, id, 1e20)));
        assertTrue(ok);
        _same(U_A, abi.encodeCall(IVault.transfer, (A, id, 5))); // to self
        (ok,) = _same(U_A, abi.encodeCall(IVault.transfer, (B, id, 1e30))); // InsufficientBalance
        assertFalse(ok);
        _same(U_A, abi.encodeCall(IVault.transfer, (address(0), id, 1))); // InvalidReceiver
        _equiv(
            U_A,
            abi.encodeCall(IVault.transfer, (refVault, id, 1)),
            abi.encodeCall(IVault.transfer, (huffVault, id, 1))
        );
        // SELF transfers its own balance out
        (ok,) = _same(U_SELF, abi.encodeCall(IVault.transfer, (B, _id(ID_P02), 1e19)));
        assertTrue(ok);
        // transferFrom: allowance, max allowance, operator, no permission, own funds
        (ok,) = _same(U_B, abi.encodeCall(IVault.transferFrom, (A, T2, id, 1e20)));
        assertTrue(ok);
        _same(U_B, abi.encodeCall(IVault.transferFrom, (A, T2, _id(ID_P01), 1e20)));
        _same(U_A, abi.encodeCall(IVault.transferFrom, (B, A, _id(ID_T1), 1e20))); // operator
        (ok,) = _same(U_T1, abi.encodeCall(IVault.transferFrom, (A, B, id, 1))); // InsufficientPermission
        assertFalse(ok);
        _same(U_T0, abi.encodeCall(IVault.transferFrom, (B, T0, _id(ID_T1), 1))); // exact allowance
        _same(U_T0, abi.encodeCall(IVault.transferFrom, (T0, A, _id(ID_OTHER), 3)));
        // approve / setOperator
        _same(U_T2, abi.encodeCall(IVault.approve, (A, _id(ID_P12), MAX)));
        _equiv(
            U_B,
            abi.encodeCall(IVault.approve, (refVault, _id(ID_X), 9)),
            abi.encodeCall(IVault.approve, (huffVault, _id(ID_X), 9))
        );
        _same(U_A, abi.encodeCall(IVault.setOperator, (T1, true)));
        _same(U_A, abi.encodeCall(IVault.setOperator, (T1, false)));
        (ok,) = _same(U_A, abi.encodeWithSelector(IVault.setOperator.selector, uint256(uint160(B)), uint256(2)));
        assertFalse(ok);
    }

    // ---------------------------------------------------------------- deposit / withdraw

    function test_depositAndWithdrawStandard() public {
        (bool ok, bytes memory ret) = _same(U_A, abi.encodeCall(IVault.deposit, (T0, 5e20)));
        assertTrue(ok);
        assertEq(abi.decode(ret, (uint256)), 5e20);
        _same(U_SELF, abi.encodeCall(IVault.deposit, (T1, 1))); // the vault pulls from itself: nothing arrives
        (ok, ret) = _same(U_B, abi.encodeCall(IVault.deposit, (T2, 2e21))); // above B's token allowance
        assertEq(_selector(ret), bytes4(0x7939f424));
        (ok, ret) = _same(U_A, abi.encodeCall(IVault.deposit, (X, 1))); // no code: BalanceReadFailed
        assertEq(_selector(ret), bytes4(0x90156b69));
        _same(U_A, abi.encodeCall(IVault.deposit, (T0, 0))); // InsufficientInputAmount
        _same(U_A, abi.encodeWithSelector(IVault.deposit.selector, (uint256(1) << 200) | uint160(T0), 1));
        (ok,) = _same(U_T1, abi.encodeCall(IVault.withdraw, (T1, 1e20)));
        assertTrue(ok);
        _same(U_SELF, abi.encodeCall(IVault.withdraw, (T2, 1e18)));
        _same(U_A, abi.encodeCall(IVault.withdraw, (T1, 1e30))); // InsufficientBalance
        (ok,) = _same(U_A, abi.encodeCall(IVault.withdraw, (X, 0))); // no code, nothing owed
        assertTrue(ok);
    }

    function test_depositTokenBehaviours() public {
        bytes memory dep = abi.encodeCall(IVault.deposit, (T0, 1e20));
        _setTokenFlows(U_T0, 1e18, 0); // fee on transfer
        (bool ok, bytes memory ret) = _same(U_A, dep);
        assertEq(abi.decode(ret, (uint256)), 1e20 - 1e18);
        _setTokenFlows(U_T0, 0, 7e19); // extra inflow: credit capped at amount
        (, ret) = _same(U_A, dep);
        assertEq(abi.decode(ret, (uint256)), 1e20);
        _setTokenFlows(U_T0, 1e20, 0); // everything withheld: InsufficientInputAmount
        _same(U_A, dep);
        _setTokenFlows(U_T0, 2e20, 0); // the vault's balance drops: Panic(0x11)
        (ok, ret) = _same(U_A, dep);
        assertEq(_selector(ret), bytes4(0x4e487b71));
        _setTokenFlows(U_T0, 0, 0);
        uint256[6] memory tf = [RET_NOTHING, RET_WORD, RET_REVERT, RET_SHORT, RET_LONG, uint256(0)];
        uint256[5] memory words = [uint256(0), 1, 2, MAX, 1 << 255];
        for (uint256 m; m < tf.length; m++) {
            _setTokenModes(U_T0, tf[m], 0, 0);
            for (uint256 k; k < words.length; k++) {
                _setTokenWord(U_T0, words[k]);
                _same(U_A, dep);
            }
        }
        uint256[5] memory bo = [BAL_REVERT, BAL_SHORT, BAL_EMPTY, BAL_LONG, BAL_REVERT_ABOVE];
        for (uint256 m; m < bo.length; m++) {
            _setTokenModes(U_T0, 0, 0, bo[m]);
            // BAL_REVERT_ABOVE: the read before the pull succeeds, the one after it fails
            _setTokenThreshold(U_T0, _tokenBalance(U_T0, U_SELF) + 5e19);
            (ok, ret) = _same(U_A, dep);
            assertEq(ok, bo[m] == BAL_LONG);
        }
    }

    function test_withdrawTokenBehaviours() public {
        bytes memory wd = abi.encodeCall(IVault.withdraw, (T2, 1e20));
        uint256[6] memory tr = [RET_NOTHING, RET_WORD, RET_REVERT, RET_SHORT, RET_LONG, uint256(0)];
        for (uint256 m; m < tr.length; m++) {
            _setTokenModes(U_T2, 0, tr[m], 0);
            _setTokenWord(U_T2, m == 1 ? 0 : 1);
            _same(U_B, wd);
        }
    }

    // ---------------------------------------------------------------- liquidity

    function test_liquidity() public {
        uint256 d = NOW;
        (bool ok, bytes memory ret) =
            _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, T1, 1e20, 1e21, 0, 0, d)));
        assertTrue(ok);
        _same(U_B, abi.encodeCall(IVault.addLiquidity, (T0, T1, 1e20, 1e20, 0, 0, d)));
        // first mint of P12, from the wallet and from internal balances
        (ok, ret) = _same(U_T2, abi.encodeCall(IVault.addLiquidity, (T1, T2, 4e20, 9e20, 0, 0, d)));
        assertTrue(ok);
        _same(U_SELF, abi.encodeCall(IVault.addLiquidityInternal, (T1, T2, 1e19, 1e19, 0, 0, d)));
        // fee on transfer on the wallet path: re-pairing and the excess credit
        _setTokenFlows(U_T1, 1e17, 0);
        _same(U_A, abi.encodeCall(IVault.addLiquidity, (T0, T1, 1e19, 4e19, 0, 0, d)));
        _setTokenFlows(U_T1, 0, 0);
        // failures: expired, unsorted, equal, address(0), X, mins, overflow, too little
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, T1, 1e20, 1e20, 0, 0, d - 1)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T1, T0, 1e20, 1e20, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T1, T1, 1e20, 1e20, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (address(0), T1, 1e20, 1e20, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidity, (T0, X, 1e20, 1e20, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, X, 1e20, 0, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, T1, 1e20, 1e20, 1e21, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, T1, 1 << 112, 1, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.addLiquidityInternal, (T0, T2, 1, 1, 0, 0, d)));
        // remove
        (ok,) = _same(U_A, abi.encodeCall(IVault.removeLiquidity, (T0, T1, 1e20, 0, 0, d)));
        assertTrue(ok);
        _same(U_SELF, abi.encodeCall(IVault.removeLiquidityInternal, (T0, T2, 5e19, 0, 0, d)));
        _same(U_T0, abi.encodeCall(IVault.removeLiquidityInternal, (T0, T2, 1e30, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.removeLiquidity, (T0, T1, 1, 0, 0, d)));
        _same(U_A, abi.encodeCall(IVault.removeLiquidityInternal, (T0, T1, 1e20, 1e30, 0, d)));
        _same(U_A, abi.encodeCall(IVault.removeLiquidity, (T0, X, 1, 0, 0, d)));
        _setTokenModes(U_T1, 0, RET_REVERT, 0);
        _same(U_A, abi.encodeCall(IVault.removeLiquidity, (T0, T1, 1e19, 0, 0, d)));
    }

    // ---------------------------------------------------------------- swaps

    function test_swaps() public {
        uint256 d = NOW;
        (bool ok,) = _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T1), 1e19, 0, d));
        assertTrue(ok);
        _same(U_B, abi.encodeWithSelector(IVault.swapInternal.selector, _path3(U_T1, U_T0, U_T2), 1e19, 0, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path3(U_T0, U_T1, U_T2), 1e19, 0, d)); // P12 empty
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T0), 1e19, 0, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T1), 0, 0, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T1), 1 << 112, 0, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, _path(U_T0, U_T1), 1e19, 1e30, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, new uint256[](1), 1e19, 0, d));
        uint256[] memory dirty = _path(U_T0, U_T1);
        dirty[1] |= uint256(1) << 170;
        _same(U_A, abi.encodeWithSelector(IVault.swapInternal.selector, dirty, 1e19, 0, d));
        (ok,) = _same(U_A, abi.encodeWithSelector(IVault.swapExactIn.selector, _path(U_T1, U_T0), 1e19, 0, B, d));
        assertTrue(ok);
        _same(U_T2, abi.encodeWithSelector(IVault.swapToInternal.selector, _path(U_T2, U_T0), 1e19, 0, d));
        _same(U_T0, abi.encodeWithSelector(IVault.swapFromInternal.selector, _path(U_T0, U_T2), 1e19, 0, address(0), d));
        _equiv(
            U_A,
            abi.encodeWithSelector(IVault.swapFromInternal.selector, _path(U_T0, U_T2), 1e19, 0, refVault, d),
            abi.encodeWithSelector(IVault.swapFromInternal.selector, _path(U_T0, U_T2), 1e19, 0, huffVault, d)
        );
        _setTokenFlows(U_T1, 5e17, 0);
        _same(U_B, abi.encodeWithSelector(IVault.swapExactIn.selector, _path(U_T1, U_T0), 1e19, 0, A, d));
        _same(U_A, abi.encodeWithSelector(IVault.swapExactIn.selector, _path(U_T1, U_T0), 1e19, 0, A, d - 1));
    }

    // ---------------------------------------------------------------- the pick helpers

    function test_picks() public {
        // _pick(M_CALLERS) index 5 is SELF; _pickAddr(M_TOKENS, dirty) index 4 is the dirty word; _pickId index 6
        choices.push(5);
        choices.push(4);
        choices.push(6);
        choices.push(0);
        uint256 caller = _pick("caller", M_CALLERS);
        assertEq(caller, U_SELF);
        Addr memory tok = _pickAddr("token", M_TOKENS, true);
        assertEq(tok.u, U_T0);
        assertEq(_w(tok, true), (uint256(0xdead) << 160) | uint160(T0));
        assertEq(_pickId("id", MI_ALL), _id(ID_P12));
        Addr memory owner = _pickAddr("owner", M_HOLDERS, false);
        assertEq(_w(owner, false), uint160(A));
        (bool ok, bytes memory ret) = _equiv(
            caller,
            abi.encodeWithSelector(IVault.deposit.selector, _w(tok, false), 1),
            abi.encodeWithSelector(IVault.deposit.selector, _w(tok, true), 1)
        );
        assertFalse(ok);
        assertEq(ret.length, 0);
    }

    // ---------------------------------------------------------------- mutants the harness must reject

    /// a Huff vault with a different InsufficientBalance() selector
    function test_rejectsRevertDataDifference() public {
        vm.etch(huffVault, _patchPush4(huffVault.code, 0xf4d678b8, 0xf4d678b9));
        _expectRejected(U_A, abi.encodeCall(IVault.transfer, (B, _id(ID_T0), 1e30)));
    }

    /// a state difference on a key the call never reads
    function test_rejectsStateDifference() public {
        vm.store(huffVault, _huffBalSlot(B, _id(ID_T1)), bytes32(uint256(1)));
        _expectRejected(U_A, abi.encodeCall(IVault.balanceOf, (A, _id(ID_T0))));
    }

    /// a token-side difference: the Huff vault's token balance differs from the reference's
    function test_rejectsTokenDifference() public {
        vm.store(T1, _tokBalSlot(huffVault), bytes32(uint256(5)));
        _expectRejected(U_A, abi.encodeCall(IVault.balanceOf, (A, _id(ID_T0))));
    }

    /// I is checked after the call: a pool whose supply no longer matches its shares
    function test_rejectsBrokenInvariant() public {
        _putBalance(U_B, ID_P01, 1);
        _expectRejected(U_A, abi.encodeCall(IVault.transfer, (T0, _id(ID_P01), 1)));
    }
}

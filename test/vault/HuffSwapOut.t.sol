// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Vm} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {IVault} from "./IVault.sol";
import {HuffSwapFixture} from "./HuffSwap.t.sol";
import {
    ExtraInflowToken,
    FailingPushToken,
    FeeOnTransferToken,
    FlakyBalanceToken,
    ReentrantToken,
    ScriptedBalanceToken
} from "./mocks.sol";

/// The four exact-output swaps on both implementations: same return or revert data, same logs (the last pool's
/// first), same state afterwards. Each call also asserts the outcome it should have, so two vaults that fail the
/// same way early never pass for coverage of the path behind that failure.
contract HuffVaultSwapOutTest is HuffSwapFixture {
    enum O {
        Internal,
        ExactOut,
        ToInternal,
        FromInternal
    }

    uint256 constant MAX = type(uint256).max;
    bytes constant PANIC_OVERFLOW = abi.encodeWithSignature("Panic(uint256)", 0x11);
    bytes4 constant BALANCE_READ_FAILED = 0x90156b69; // VaultLedger.BalanceReadFailed()
    bytes4 constant TRANSFER_FROM_FAILED = 0x7939f424; // solady SafeTransferLib.TransferFromFailed()
    bytes4 constant TRANSFER_FAILED = 0x90b8ec18; // solady SafeTransferLib.TransferFailed()

    function _sel(O v) internal pure returns (bytes4) {
        if (v == O.Internal) return IVault.swapExactOutInternal.selector;
        if (v == O.ExactOut) return IVault.swapExactOut.selector;
        if (v == O.ToInternal) return IVault.swapExactOutToInternal.selector;
        return IVault.swapExactOutFromInternal.selector;
    }

    function _hasTo(O v) internal pure returns (bool) {
        return v == O.ExactOut || v == O.FromInternal;
    }

    function _enc(O v, uint256[] memory path, uint256 amountOut, uint256 maxIn, address to, uint256 deadline)
        internal
        pure
        returns (bytes memory)
    {
        if (_hasTo(v)) return abi.encodeWithSelector(_sel(v), path, amountOut, maxIn, to, deadline);
        return abi.encodeWithSelector(_sel(v), path, amountOut, maxIn, deadline);
    }

    /// alice swaps with no input limit; the variants with `to` send to carol
    function _swap(O v, uint256[] memory path, uint256 amountOut) internal returns (bytes memory) {
        return _same(alice, _enc(v, path, amountOut, MAX, carol, block.timestamp));
    }

    // ---- expected outcomes (of the reference; _same has checked that Huff matches it)

    /// success: the amountIn word
    function _ok(bytes memory ret) internal pure returns (uint256) {
        assertEq(ret.length, 32, "expected success");
        return abi.decode(ret, (uint256));
    }

    function _err(bytes memory ret, bytes4 sel) internal pure {
        assertEq(ret.length, 4, "expected a custom error");
        assertEq(bytes4(ret), sel);
    }

    /// the ABI decoder's (or the dispatcher's) revert
    function _empty(bytes memory ret) internal pure {
        assertEq(ret.length, 0, "expected an empty revert");
    }

    // ---- helpers

    function _w(MockERC20 t) internal pure returns (uint256) {
        return uint256(uint160(address(t)));
    }

    function _pid(address x, address y) internal view returns (bytes32) {
        return x < y ? sol.poolId(x, y) : sol.poolId(y, x);
    }

    function _reserves(address x, address y) internal view returns (uint256 rx, uint256 ry) {
        (uint112 r0, uint112 r1,) = sol.pools(_pid(x, y));
        (rx, ry) = x < y ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// V2 getAmountIn on the current pool of x and y: the x it takes to get amountOut of y
    function _in(address x, address y, uint256 amountOut) internal view returns (uint256) {
        (uint256 rx, uint256 ry) = _reserves(x, y);
        return rx * amountOut * 1000 / ((ry - amountOut) * 997) + 1;
    }

    /// _same for a call that pulls a ScriptedBalanceToken: each vault's call starts from the same script (a pull
    /// that succeeds leaves the token at `next`)
    function _sameScripted(ScriptedBalanceToken s, uint256 reported, uint256 next, address from, bytes memory data)
        internal
        returns (bytes memory)
    {
        s.script(reported, next);
        (bool okS, bytes memory retS, Vm.Log[] memory logsS) = _call(sol, from, data);
        s.script(reported, next);
        (bool okH, bytes memory retH, Vm.Log[] memory logsH) = _call(huff, from, data);
        _assertSame(okS, retS, logsS, okH, retH, logsH);
        return retS;
    }

    /// A ScriptedBalanceToken in a 1000e18 / 1000e18 pool with a, bob's liquidity in both vaults.
    function _scriptedPool() internal returns (ScriptedBalanceToken s) {
        s = new ScriptedBalanceToken();
        _sameScripted(s, 0, 1000e18, bob, abi.encodeCall(IVault.deposit, (address(s), 1000e18)));
        _seedPool(MockERC20(address(s)), a, 1000e18, 1000e18);
    }

    // ---- the four swaps

    function test_oneHop() public {
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            uint256 need = _in(address(a), address(b), 10e18);
            assertEq(_ok(_swap(v, _p(address(a), address(b)), 10e18)), need);
            _ok(_swap(v, _p(address(b), address(a)), 7e18)); // other orientation
            _ok(_swap(v, _p(address(c), address(b)), 3e18));
            vm.warp(block.timestamp + 5);
        }
        _agree();
    }

    function test_twoHops() public {
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            uint256 need = _in(address(a), address(b), _in(address(b), address(c), 10e18));
            assertEq(_ok(_swap(v, _p(address(a), address(b), address(c)), 10e18)), need);
            _ok(_swap(v, _p(address(c), address(b), address(a)), 10e18));
            vm.warp(block.timestamp + 5);
        }
        _agree();
    }

    /// Each hop quotes on its pool as the hop after it in the path left it: a/b crossed back and forth, and twice
    /// in the same direction.
    function test_repeatedPoolSeesTheLaterHopsWrite() public {
        uint256[] memory abab = new uint256[](4);
        (abab[0], abab[1], abab[2], abab[3]) = (_w(a), _w(b), _w(a), _w(b));
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            _ok(_swap(v, _p(address(a), address(b), address(a)), 50e18));
            _ok(_swap(v, _p(address(b), address(a), address(b)), 50e18));
            _ok(_swap(v, abab, 20e18));
        }
        _agree();
    }

    function test_longPath() public {
        uint256[] memory p = new uint256[](5);
        (p[0], p[1], p[2], p[3], p[4]) = (_w(a), _w(b), _w(c), _w(b), _w(a));
        for (uint256 i; i < 4; i++) {
            _ok(_swap(O(i), p, 5e18));
        }
        _agree();
    }

    function test_samePoolSameBlock() public {
        for (uint256 i; i < 4; i++) {
            _ok(_swap(O(i), _p(address(a), address(b)), 1e18));
            _ok(_swap(O(i), _p(address(a), address(b)), 1e18)); // same timestamp: no second TWAP step
        }
        _agree();
    }

    function test_emptyPoolAndSameToken() public {
        bytes4 noLiquidity = HuffSwapVault.InsufficientLiquidity.selector;
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            _err(_swap(v, _p(address(a), address(c)), 1e18), noLiquidity); // no pool
            _err(_swap(v, _p(address(a), address(a)), 1e18), noLiquidity); // same token twice
            _err(_swap(v, _p(address(a), address(c), address(b)), 1e18), noLiquidity); // c/b passes, a/c is empty
            _err(_swap(v, _p(address(b), address(a), address(c)), 1e18), noLiquidity); // the last pool is empty
            _err(_swap(v, _p(address(a), makeAddr("nobody")), 1e18), noLiquidity);
            _err(_swap(v, _p(address(0), address(a)), 1e18), noLiquidity);
        }
        _agree();
    }

    /// amountOut at the edges of the last pool's reserve, and an input above uint112 in the last pool.
    function test_amountEdges() public {
        bytes4 noLiquidity = HuffSwapVault.InsufficientLiquidity.selector;
        bytes4 overflow = HuffSwapVault.Overflow.selector;
        uint256[] memory ab = _p(address(a), address(b));
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            (, uint256 rB) = _reserves(address(a), address(b));
            (, uint256 rC) = _reserves(address(b), address(c));
            _err(_swap(v, ab, 0), HuffSwapVault.InsufficientOutputAmount.selector);
            _err(_swap(v, ab, rB - 1), overflow); // the input passes uint112
            _err(_swap(v, ab, rB), noLiquidity);
            _err(_swap(v, ab, rB + 1), noLiquidity);
            _err(_swap(v, ab, 2 ** 112), noLiquidity);
            _err(_swap(v, ab, MAX), noLiquidity);
            _err(_swap(v, _p(address(a), address(b), address(c)), rC - 1), overflow); // the last pool first
            uint256 dust = _in(address(a), address(b), 1);
            assertEq(_ok(_swap(v, ab, 1)), dust);
            _ok(_swap(v, ab, 50e18));
        }
        _agree();
    }

    /// The first pool's input passes uint112 after the last pool passed: d/b holds 4e33 of d.
    function test_earlierPoolOverflows() public {
        MockERC20 d = _token();
        _deposit(bob, d, 4e33);
        _seedPool(d, b, 4e33, 1000e18);
        // b/c needs about 430e18 of b, which d/b prices at about 3e33 of d
        for (uint256 i; i < 4; i++) {
            _err(_swap(O(i), _p(address(d), address(b), address(c)), 300e18), HuffSwapVault.Overflow.selector);
        }
        _agree();
        _agreePool(_pid(address(d), address(b)));
    }

    /// amountInMax at the boundary, checked before the payment.
    function test_maxIn() public {
        bytes4 excessive = HuffSwapVault.ExcessiveInputAmount.selector;
        uint256[] memory ab = _p(address(a), address(b));
        uint256[] memory abc = _p(address(a), address(b), address(c));
        address nobody = makeAddr("nobody");
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            uint256 need = _in(address(a), address(b), 10e18);
            _err(_same(alice, _enc(v, ab, 10e18, need - 1, carol, block.timestamp)), excessive);
            _err(_same(alice, _enc(v, ab, 10e18, 0, carol, block.timestamp)), excessive);
            // nobody has no balance and no allowance
            _err(_same(nobody, _enc(v, ab, 10e18, need - 1, carol, block.timestamp)), excessive);
            assertEq(_ok(_same(alice, _enc(v, ab, 10e18, need, carol, block.timestamp))), need);
            // two hops: the max bounds the first pool's input
            need = _in(address(a), address(b), _in(address(b), address(c), 5e18));
            _err(_same(alice, _enc(v, abc, 5e18, need - 1, carol, block.timestamp)), excessive);
            assertEq(_ok(_same(alice, _enc(v, abc, 5e18, need, carol, block.timestamp))), need);
        }
        _agree();
    }

    function test_deadline() public {
        bytes4 expired = HuffSwapVault.Expired.selector;
        uint256[] memory p = _p(address(a), address(b));
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            _err(_same(alice, _enc(v, p, 1e18, MAX, carol, block.timestamp - 1)), expired);
            _err(_same(alice, _enc(v, p, 1e18, MAX, carol, 0)), expired);
            _ok(_same(alice, _enc(v, p, 1e18, MAX, carol, block.timestamp)));
            _ok(_same(alice, _enc(v, p, 1e18, MAX, carol, MAX)));
            // the deadline outranks the path length, a zero amount and the max
            _err(_same(alice, _enc(v, new uint256[](1), 0, 0, carol, block.timestamp - 1)), expired);
        }
        _agree();
    }

    function test_pathLength() public {
        bytes4 invalid = HuffSwapVault.InvalidPath.selector;
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            _err(_swap(v, new uint256[](0), 1e18), invalid);
            uint256[] memory one = new uint256[](1);
            one[0] = _w(a);
            _err(_swap(v, one, 1e18), invalid);
            one[0] = BALANCE_TAG | _w(a); // dirty, but InvalidPath comes first
            _err(_swap(v, one, 0), invalid); // and before the zero amount
        }
        _agree();
    }

    /// The payment comes after the hops wrote the pools: a payer who cannot pay reverts the whole call.
    function test_paymentFails() public {
        bytes4 noBalance = VaultLedger.InsufficientBalance.selector;
        address nobody = makeAddr("nobody");
        uint256[] memory ab = _p(address(a), address(b));
        _err(_same(nobody, _enc(O.Internal, ab, 1e18, MAX, carol, block.timestamp)), noBalance);
        _err(_same(nobody, _enc(O.FromInternal, ab, 1e18, MAX, carol, block.timestamp)), noBalance);
        // alice holds 500e18 of a in each vault; 400e18 of b costs about 669e18
        _err(_swap(O.Internal, ab, 400e18), noBalance);
        _err(_swap(O.FromInternal, ab, 400e18), noBalance);
        // no wallet funds, then funds without allowance
        _err(_same(nobody, _enc(O.ToInternal, ab, 1e18, MAX, carol, block.timestamp)), TRANSFER_FROM_FAILED);
        _err(_same(nobody, _enc(O.ExactOut, ab, 1e18, MAX, carol, block.timestamp)), TRANSFER_FROM_FAILED);
        deal(address(a), nobody, 100e18);
        _err(_same(nobody, _enc(O.ExactOut, ab, 1e18, MAX, carol, block.timestamp)), TRANSFER_FROM_FAILED);
        _agree();
    }

    function test_receivers() public {
        uint256[] memory ab = _p(address(a), address(b));
        _ok(_swap(O.ExactOut, ab, 1e18)); // to carol
        _same(alice, _enc(O.ExactOut, ab, 1e18, MAX, address(0), block.timestamp)); // up to the token
        _same(alice, _enc(O.FromInternal, ab, 1e18, MAX, address(0), block.timestamp));
        _ok(_same(alice, _enc(O.ExactOut, ab, 1e18, MAX, alice, block.timestamp)));
        _ok(_same(alice, _enc(O.FromInternal, ab, 1e18, MAX, alice, block.timestamp)));
        // each vault rejects itself as receiver, with the same revert data: after the deadline and the path
        // length, before the hops
        address[] memory path = new address[](2);
        (path[0], path[1]) = (address(a), address(b));
        address[] memory one = new address[](1);
        one[0] = address(a);
        for (uint256 i; i < 2; i++) {
            HuffSwapVault v = i == 0 ? sol : huff;
            vm.startPrank(alice);
            vm.expectRevert(VaultLedger.InvalidReceiver.selector);
            v.swapExactOut(path, 1e18, MAX, address(v), block.timestamp);
            vm.expectRevert(VaultLedger.InvalidReceiver.selector);
            v.swapExactOutFromInternal(path, 1e18, MAX, address(v), block.timestamp);
            vm.expectRevert(VaultLedger.InvalidReceiver.selector);
            v.swapExactOut(path, 0, 0, address(v), block.timestamp);
            vm.expectRevert(HuffSwapVault.InvalidPath.selector);
            v.swapExactOut(one, 1e18, MAX, address(v), block.timestamp);
            vm.expectRevert(HuffSwapVault.Expired.selector);
            v.swapExactOutFromInternal(one, 1e18, MAX, address(v), block.timestamp - 1);
            vm.stopPrank();
        }
        _agree();
    }

    // ---- tokens that do not deliver exactly

    /// The vault must receive exactly amountIn: a fee-on-transfer input and an over-delivering one revert
    /// InsufficientInputAmount() after the hops. Paid from the internal balance, or as the output, they work.
    function test_inexactInputTokens() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        MockERC20 f = MockERC20(address(fot));
        ExtraInflowToken extra = new ExtraInflowToken();
        extra.initialize("X", "X", 18);
        MockERC20 x = MockERC20(address(extra));
        _deposit(bob, f, 1000e18); // 990e18 arrive
        _deposit(bob, x, 1000e18);
        _deposit(bob, a, 1000e18);
        _seedPool(f, a, 900e18, 900e18);
        _seedPool(x, a, 900e18, 900e18);
        _deposit(alice, f, 100e18); // 99e18 arrive
        _fund(address(f), alice, 100e18);
        _fund(address(x), alice, 100e18);
        bytes4 inexact = VaultLedger.InsufficientInputAmount.selector;
        uint256[] memory fa = _p(address(f), address(a));
        uint256[] memory xa = _p(address(x), address(a));
        _err(_swap(O.ExactOut, fa, 10e18), inexact);
        _err(_swap(O.ToInternal, fa, 10e18), inexact);
        _err(_swap(O.ExactOut, _p(address(f), address(a), address(b)), 10e18), inexact);
        _ok(_swap(O.Internal, fa, 10e18));
        _ok(_swap(O.FromInternal, fa, 10e18));
        _ok(_swap(O.ExactOut, _p(address(a), address(f)), 10e18));
        _ok(_swap(O.FromInternal, _p(address(a), address(f)), 10e18));
        extra.setExtra(1);
        _err(_swap(O.ExactOut, xa, 10e18), inexact);
        _err(_swap(O.ToInternal, xa, 10e18), inexact);
        extra.setExtra(0);
        _ok(_swap(O.ExactOut, xa, 10e18));
        _ok(_swap(O.ToInternal, xa, 10e18));
        _agree();
        _agreeToken(f);
        _agreeToken(x);
        _agreePool(_pid(address(f), address(a)));
        _agreePool(_pid(address(x), address(a)));
    }

    /// The late pull fails in the order of the reference's _pullExact on _pullUncapped: BalanceReadFailed() before
    /// the transfer, TransferFromFailed() (test_paymentFails), Panic(0x11) when the balance went down, then
    /// InsufficientInputAmount() when nothing arrived and when what arrived is not amountIn.
    function test_latePullFailures() public {
        FlakyBalanceToken flaky = new FlakyBalanceToken();
        flaky.mint(bob, 2000e18);
        _same(bob, abi.encodeCall(IVault.deposit, (address(flaky), 1000e18)));
        _seedPool(MockERC20(address(flaky)), c, 1000e18, 1000e18);
        flaky.mint(alice, 100e18);
        flaky.arm(); // balanceOf reverts until the next transferFrom
        _err(_swap(O.ExactOut, _p(address(flaky), address(c)), 1e18), BALANCE_READ_FAILED);
        _err(_swap(O.ToInternal, _p(address(flaky), address(c)), 1e18), BALANCE_READ_FAILED);

        ScriptedBalanceToken s = _scriptedPool();
        bytes4 inexact = VaultLedger.InsufficientInputAmount.selector;
        uint256[] memory sa = _p(address(s), address(a));
        for (uint256 i = 1; i < 3; i++) {
            bytes memory data = _enc(O(i), sa, 1e18, MAX, carol, block.timestamp);
            uint256 need = _in(address(s), address(a), 1e18);
            assertEq(_sameScripted(s, 5, 4, alice, data), PANIC_OVERFLOW);
            _err(_sameScripted(s, 5, 5, alice, data), inexact); // nothing arrived
            _err(_sameScripted(s, 5, 5 + need - 1, alice, data), inexact);
            _err(_sameScripted(s, 5, 5 + need + 1, alice, data), inexact);
            _err(_sameScripted(s, 0, MAX, alice, data), inexact);
            assertEq(_ok(_sameScripted(s, 5, 5 + need, alice, data)), need);
        }
        _agree();
        _agreePool(_pid(address(s), address(a)));
        _agreePool(_pid(address(flaky), address(c)));
    }

    /// The output side, after the payment: a push that fails reverts TransferFailed(), a credit that overflows
    /// Panic(0x11), and the whole call with them.
    function test_outputFails() public {
        FailingPushToken fp = new FailingPushToken();
        fp.initialize("P", "P", 18);
        MockERC20 o = MockERC20(address(fp));
        _deposit(bob, o, 1000e18);
        _seedPool(a, o, 1000e18, 1000e18);
        uint256[] memory ao = _p(address(a), address(o));
        fp.setFailPush(true);
        _err(_swap(O.ExactOut, ao, 1e18), TRANSFER_FAILED);
        _err(_swap(O.FromInternal, ao, 1e18), TRANSFER_FAILED);
        _ok(_swap(O.Internal, ao, 1e18)); // credited, not pushed
        _ok(_swap(O.ToInternal, ao, 1e18));
        fp.setFailPush(false);
        _ok(_swap(O.ExactOut, ao, 1e18));
        _agree();
        _agreeToken(o);
        _agreePool(_pid(address(a), address(o)));
    }

    function test_outputCreditOverflows() public {
        ScriptedBalanceToken s = _scriptedPool();
        _sameScripted(s, 0, MAX, alice, abi.encodeCall(IVault.deposit, (address(s), MAX))); // alice holds 2^256 - 1
        uint256[] memory as_ = _p(address(a), address(s));
        assertEq(_swap(O.Internal, as_, 1), PANIC_OVERFLOW);
        assertEq(_swap(O.ToInternal, as_, 1), PANIC_OVERFLOW);
        _ok(_swap(O.FromInternal, as_, 1)); // pushed instead
        _ok(_swap(O.ExactOut, as_, 1));
        _agree();
        _agreePool(_pid(address(a), address(s)));
        _agreeBalances(uint256(uint160(address(s))));
    }

    /// The payment runs before the output: when both would fail, the payment's error is the one returned. The payer
    /// has no a (none in the wallet, no allowance, no internal balance), and the output either fails to push (o) or
    /// overflows the payer's internal balance of s, 2^256 - 1 in each vault.
    function test_paymentBeforeOutput() public {
        bytes4 noBalance = VaultLedger.InsufficientBalance.selector;
        address payer = makeAddr("payer");
        FailingPushToken fp = new FailingPushToken();
        fp.initialize("P", "P", 18);
        MockERC20 o = MockERC20(address(fp));
        _deposit(bob, o, 1000e18);
        _seedPool(a, o, 1000e18, 1000e18);
        fp.setFailPush(true);
        uint256[] memory ao = _p(address(a), address(o));
        _err(_same(payer, _enc(O.ExactOut, ao, 1e18, MAX, carol, block.timestamp)), TRANSFER_FROM_FAILED);
        _err(_same(payer, _enc(O.FromInternal, ao, 1e18, MAX, carol, block.timestamp)), noBalance);

        _deposit(bob, a, 1000e18); // the pools a/b and a/o took bob's first 2000e18
        ScriptedBalanceToken s = _scriptedPool();
        _sameScripted(s, 0, MAX, payer, abi.encodeCall(IVault.deposit, (address(s), MAX)));
        assertEq(sol.balanceOf(payer, uint256(uint160(address(s)))), MAX);
        assertEq(huff.balanceOf(payer, uint256(uint160(address(s)))), MAX);
        uint256[] memory as_ = _p(address(a), address(s));
        _err(_same(payer, _enc(O.ToInternal, as_, 1, MAX, carol, block.timestamp)), TRANSFER_FROM_FAILED);
        _err(_same(payer, _enc(O.Internal, as_, 1, MAX, carol, block.timestamp)), noBalance);
        _agree();
        _agreeToken(o);
        _agreePool(_pid(address(a), address(o)));
        _agreePool(_pid(address(a), address(s)));
    }

    // ---- malformed calldata

    function test_dirtyPathElements() public {
        uint256[3] memory dirt = [BALANCE_TAG | _w(a), uint256(1) << 255, MAX];
        for (uint256 i; i < 4; i++) {
            for (uint256 d; d < 3; d++) {
                for (uint256 pos; pos < 3; pos++) {
                    uint256[] memory p = _p(address(a), address(b), address(c));
                    p[pos] = dirt[d] | p[pos];
                    _empty(_swap(O(i), p, 1e18));
                    // path[0] is read by the first pool's hop, which a zero amount never reaches
                    bytes memory zero = _swap(O(i), p, 0);
                    if (pos == 0) _err(zero, HuffSwapVault.InsufficientOutputAmount.selector);
                    else _empty(zero);
                }
            }
        }
        _agree();
    }

    /// The hops run from the last pool to the first and each reads its two elements before anything else: a
    /// dirty element wins over the errors of the hop that reads it and of the hops before it in the path, and
    /// loses to those of the hops after it.
    function test_dirtyElementOrdering() public {
        bytes4 noLiquidity = HuffSwapVault.InsufficientLiquidity.selector;
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            uint256[] memory p = _p(address(b), address(a), address(c)); // the last pool, a/c, is empty
            p[0] |= BALANCE_TAG;
            _err(_swap(v, p, 1e18), noLiquidity); // path[0] is never read
            uint256[] memory q = _p(address(a), address(b), address(c));
            q[2] |= BALANCE_TAG;
            _empty(_swap(v, q, 0)); // the last element is read before the zero amount check
            q[2] = _w(c);
            q[1] |= BALANCE_TAG;
            _empty(_swap(v, q, 0)); // and so is the one before it
            q[1] = _w(b);
            q[0] |= BALANCE_TAG;
            _err(_swap(v, q, 2000e18), noLiquidity); // the last pool fails before path[0] is read
            _empty(_same(alice, _enc(v, q, 1e18, 1, carol, block.timestamp))); // path[0] is read before the max
        }
        _agree();
    }

    /// A path element with bits above 160 can make keccak(token0 . token1) equal the preimage of a balance slot
    /// (owner | BALANCE_TAG . id). It must revert before it is hashed, wherever it sits in the path.
    function test_dirtyElementNeverReachesStorage() public {
        (MockERC20 lo, MockERC20 hi) = address(a) < address(b) ? (a, b) : (b, a);
        uint256 lpId = uint256(sol.poolId(address(lo), address(hi)));
        uint256 token0Slot = BALANCE_TAG | uint160(bob); // first word of a bob balance preimage
        uint256 shares = huff.balanceOf(bob, lpId);
        assertGt(shares, 0);
        assertGt(lpId, token0Slot);
        uint256 balA = huff.balanceOf(bob, _w(a));
        uint256 balAlice = huff.balanceOf(alice, _w(a));

        uint256[][] memory paths = new uint256[][](3);
        paths[0] = new uint256[](2);
        (paths[0][0], paths[0][1]) = (token0Slot, lpId); // hashed unchecked, this pool is bob's shares slot
        paths[1] = new uint256[](3);
        (paths[1][0], paths[1][1], paths[1][2]) = (token0Slot, lpId, _w(b));
        paths[2] = new uint256[](3);
        (paths[2][0], paths[2][1], paths[2][2]) = (_w(b), token0Slot, lpId);
        for (uint256 i; i < 4; i++) {
            for (uint256 k; k < 3; k++) {
                bytes memory data = _enc(O(i), paths[k], 1e18, MAX, carol, block.timestamp);
                vm.prank(alice);
                (bool ok, bytes memory ret) = address(huff).call(data);
                assertFalse(ok, "dirty path must revert");
                assertEq(ret.length, 0, "the empty revert is what proves nothing was hashed");
                _same(alice, data);
            }
        }
        assertEq(huff.balanceOf(bob, lpId), shares, "shares untouched");
        assertEq(huff.balanceOf(bob, _w(a)), balA);
        assertEq(huff.balanceOf(alice, _w(a)), balAlice);
        _agree();
    }

    function _raw(O v, uint256 offset, uint256 amountOut, address to, bytes memory tail)
        internal
        pure
        returns (bytes memory)
    {
        if (_hasTo(v)) return abi.encodePacked(_sel(v), offset, amountOut, MAX, uint256(uint160(to)), MAX, tail);
        return abi.encodePacked(_sel(v), offset, amountOut, MAX, MAX, tail);
    }

    function _headSize(O v) internal pure returns (uint256) {
        return _hasTo(v) ? 0xa0 : 0x80;
    }

    function test_malformedOffsetsAndLengths() public {
        bytes4 invalid = HuffSwapVault.InvalidPath.selector;
        bytes memory ok2 = abi.encode(uint256(2), address(a), address(b));
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            uint256 h = _headSize(v);
            _ok(_same(alice, _raw(v, h, 1e18, carol, ok2))); // well formed
            _ok(_same(alice, _raw(v, h + 1, 1e18, carol, bytes.concat(hex"00", ok2)))); // unaligned array
            _ok(_same(alice, _raw(v, h + 0x20, 1e18, carol, bytes.concat(bytes32(0), ok2)))); // gap before the array
            _ok(_same(alice, _raw(v, h, 1e18, carol, bytes.concat(ok2, hex"deadbeef")))); // trailing bytes
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode(uint256(2), address(a))))); // one element short
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode(uint256(3), address(a), address(b)))));
            _empty(_same(alice, _raw(v, h, 1e18, carol, hex""))); // offset at calldatasize
            _empty(_same(alice, _raw(v, h, 1e18, carol, new bytes(31))));
            _err(_same(alice, _raw(v, h, 1e18, carol, new bytes(32))), invalid); // length 0
            _err(_same(alice, _raw(v, h, 1e18, carol, abi.encode(uint256(1), address(a)))), invalid);
            _empty(_same(alice, _raw(v, 1 << 64, 1e18, carol, ok2)));
            _empty(_same(alice, _raw(v, (1 << 64) - 1, 1e18, carol, ok2)));
            _empty(_same(alice, _raw(v, MAX, 1e18, carol, ok2)));
            _same(alice, _raw(v, h - 0x20, 1e18, carol, ok2)); // offset into the head
            _same(alice, _raw(v, 0x20, 2, carol, ok2)); // the array is the head: length = amountOut
            _same(alice, _raw(v, 0, 1e18, carol, ok2));
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode(uint256(1) << 64, address(a), address(b)))));
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode((uint256(1) << 64) - 1, address(a), address(b)))));
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode(uint256(1) << 255, address(a), address(b)))));
            _empty(_same(alice, _raw(v, h, 1e18, carol, abi.encode(MAX, address(a), address(b)))));
        }
        _agree();
    }

    function test_shortCalldata() public {
        for (uint256 i; i < 4; i++) {
            O v = O(i);
            bytes memory full = _raw(v, _headSize(v), 1e18, carol, abi.encode(uint256(2), address(a), address(b)));
            for (uint256 n = 0; n <= 4 + _headSize(v) + 0x20; n++) {
                bytes memory cut = new bytes(n);
                for (uint256 k; k < n; k++) {
                    cut[k] = full[k];
                }
                _empty(_same(alice, cut));
            }
        }
        _agree();
    }

    function test_dirtyReceiverRevertsEmpty() public {
        uint256 dirty = (uint256(1) << 160) | uint160(carol);
        uint256[] memory p = _p(address(a), address(b));
        bytes memory good = _enc(O.ExactOut, p, 1e18, MAX, carol, block.timestamp);
        bytes memory data = abi.encodeWithSelector(IVault.swapExactOut.selector, p, 1e18, MAX, dirty, block.timestamp);
        assertEq(data.length, good.length);
        _empty(_same(alice, data));
        data = abi.encodeWithSelector(IVault.swapExactOutFromInternal.selector, p, 1e18, MAX, dirty, block.timestamp);
        _empty(_same(alice, data));
        // decode errors outrank the path length and the deadline
        data = abi.encodeWithSelector(IVault.swapExactOutFromInternal.selector, new uint256[](1), 1e18, MAX, dirty, 0);
        _empty(_same(alice, data));
        _agree();
    }

    function test_valueRevertsEmpty() public {
        vm.deal(alice, 2);
        for (uint256 i; i < 4; i++) {
            bytes memory data = _enc(O(i), _p(address(a), address(b)), 1e18, MAX, carol, block.timestamp);
            for (uint256 k; k < 2; k++) {
                vm.prank(alice);
                (bool ok, bytes memory ret) = address(k == 0 ? sol : huff).call{value: 1}(data);
                assertFalse(ok);
                assertEq(ret.length, 0);
            }
        }
        assertEq(address(huff).balance, 0);
    }

    // ---- a token hook during the late pull

    /// swapExactOut on v alone, paying with a fresh ReentrantToken (its hook fires once, against one vault) in a
    /// 100e18 / 100e18 pool with b. During the pull the hook either moves 1e18 of b that the token holds in v's
    /// ledger to carol (transfer has no lock) or re-enters swapExactOutInternal. v must stay exactly solvent.
    function _hookedExactOut(HuffSwapVault v, bool ledgerOnly)
        internal
        returns (uint256 amountIn, bool hookOk, bytes memory hookErr)
    {
        ReentrantToken rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        address t = address(rt);
        (address lo, address hi) = t < address(b) ? (t, address(b)) : (address(b), t);
        deal(t, bob, 100e18);
        vm.startPrank(bob);
        rt.approve(address(v), MAX);
        v.deposit(t, 100e18);
        v.addLiquidityInternal(lo, hi, 100e18, 100e18, 0, 0, block.timestamp);
        vm.stopPrank();
        deal(address(b), t, 1e18);
        vm.startPrank(t);
        b.approve(address(v), 1e18);
        v.deposit(address(b), 1e18);
        vm.stopPrank();
        address[] memory path = new address[](2);
        (path[0], path[1]) = (t, address(b));
        rt.arm(
            address(v),
            ledgerOnly
                ? abi.encodeCall(IVault.transfer, (carol, _w(b), 1e18))
                : abi.encodeCall(IVault.swapExactOutInternal, (path, 1, MAX, block.timestamp))
        );
        deal(t, alice, 10e18);
        vm.prank(alice);
        rt.approve(address(v), MAX);
        uint256 vaultB = b.balanceOf(address(v));
        vm.prank(alice);
        amountIn = v.swapExactOut(path, 1e18, MAX, alice, block.timestamp);
        assertTrue(rt.reentered(), "the hook ran");
        (hookOk, hookErr) = (rt.reentrySucceeded(), rt.reentryError());
        (uint112 r0, uint112 r1,) = v.pools(v.poolId(lo, hi));
        assertEq(rt.balanceOf(address(v)), t == lo ? r0 : r1, "the vault holds exactly the reserve");
        assertEq(t == lo ? r1 : r0, 99e18, "b reserve");
        assertEq(b.balanceOf(address(v)), vaultB - 1e18, "b left only as the output");
        assertEq(v.balanceOf(carol, _w(b)), ledgerOnly ? 1e18 : 0, "moved by the hook");
        assertEq(v.balanceOf(t, _w(b)), ledgerOnly ? 0 : 1e18, "left with the token");
    }

    function test_hookDuringLatePull() public {
        for (uint256 k; k < 2; k++) {
            bool ledgerOnly = k == 1;
            (uint256 inS, bool okS, bytes memory errS) = _hookedExactOut(sol, ledgerOnly);
            (uint256 inH, bool okH, bytes memory errH) = _hookedExactOut(huff, ledgerOnly);
            assertEq(inH, inS, "amountIn differs");
            assertEq(okH, okS, "hook outcome differs");
            assertEq(errH, errS, "hook revert data differs");
            assertEq(okS, ledgerOnly);
            if (!ledgerOnly) assertEq(bytes4(errS), VaultLedger.Reentrancy.selector);
        }
    }
}

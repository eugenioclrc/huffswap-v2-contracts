// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {IVault} from "./IVault.sol";
import {deployVault} from "../Deploy.sol";
import {
    ConstructorFlashCaller,
    ExtraInflowToken,
    FailingPushToken,
    FeeOnTransferToken,
    FlakyBalanceToken,
    FlashCallee,
    ReentrantToken,
    etchWETH
} from "./mocks.sol";

/// snapshotState/revertToState, which forge-std 1.8.2's Vm lacks (the deprecated snapshot/revertTo warn).
interface VmState {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

/// flashSwapThenPay: an exact-output swap that writes the pools, pushes the output, calls back msg.sender and only
/// then pulls the input by approval. Pools a/b (100e18/50e18) and b/c (100e18/100e18), bob's liquidity.
contract FlashSwapTest is Test {
    error CalleeError(uint256 code);

    uint256 constant MAX = type(uint256).max;
    bytes4 constant TRANSFER_FROM_FAILED = 0x7939f424; // solady SafeTransferLib.TransferFromFailed()
    bytes4 constant TRANSFER_FAILED = 0x90b8ec18; // solady SafeTransferLib.TransferFailed()

    HuffSwapVault vault;
    MockERC20 a;
    MockERC20 b;
    MockERC20 c;
    FlashCallee callee;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    /// The implementation under test: the Solidity reference here, the Huff port in the *Huff subclass.
    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        a = _token("A");
        b = _token("B");
        c = _token("C");
        _seed(a, b, 100e18, 50e18);
        _seed(b, c, 100e18, 100e18);
        callee = new FlashCallee(address(vault));
    }

    // ------------------------------------------------------------ fixture

    function _token(string memory n) internal returns (MockERC20 t) {
        t = new MockERC20();
        t.initialize(n, n, 18);
    }

    function _sorted(MockERC20 x, MockERC20 y) internal pure returns (MockERC20, MockERC20) {
        return address(x) < address(y) ? (x, y) : (y, x);
    }

    function _deposit(address who, MockERC20 t, uint256 amount) internal {
        deal(address(t), who, amount);
        vm.startPrank(who);
        t.approve(address(vault), amount);
        vault.deposit(address(t), amount);
        vm.stopPrank();
    }

    function _seed(MockERC20 x, MockERC20 y, uint256 ax, uint256 ay) internal {
        (MockERC20 t0, MockERC20 t1) = _sorted(x, y);
        (uint256 a0, uint256 a1) = t0 == x ? (ax, ay) : (ay, ax);
        _deposit(bob, t0, a0);
        _deposit(bob, t1, a1);
        vm.prank(bob);
        vault.addLiquidityInternal(address(t0), address(t1), a0, a1, 0, 0, block.timestamp);
    }

    function _pid(MockERC20 x, MockERC20 y) internal view returns (bytes32) {
        (MockERC20 t0, MockERC20 t1) = _sorted(x, y);
        return vault.poolId(address(t0), address(t1));
    }

    function _reserves(MockERC20 x, MockERC20 y) internal view returns (uint256 rx, uint256 ry) {
        (MockERC20 t0,) = _sorted(x, y);
        (uint112 r0, uint112 r1,) = vault.pools(_pid(x, y));
        (rx, ry) = t0 == x ? (r0, r1) : (r1, r0);
    }

    /// The pool and its TWAP accumulators, for comparing two runs.
    function _poolState(MockERC20 x, MockERC20 y) internal view returns (bytes memory) {
        bytes32 id = _pid(x, y);
        (uint112 r0, uint112 r1, uint32 t) = vault.pools(id);
        (uint256 p0, uint256 p1) = vault.oracles(id);
        return abi.encode(r0, r1, t, p0, p1);
    }

    function _path(MockERC20 x, MockERC20 y) internal pure returns (address[] memory p) {
        p = new address[](2);
        p[0] = address(x);
        p[1] = address(y);
    }

    function _path(MockERC20 x, MockERC20 y, MockERC20 z) internal pure returns (address[] memory p) {
        p = new address[](3);
        p[0] = address(x);
        p[1] = address(y);
        p[2] = address(z);
    }

    function _id(MockERC20 t) internal pure returns (uint256) {
        return uint256(uint160(address(t)));
    }

    /// V2 getAmountIn.
    function _in(uint256 amountOut, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        return rIn * amountOut * 1000 / ((rOut - amountOut) * 997) + 1;
    }

    function _fundWallet(address who, MockERC20 t, uint256 amount) internal {
        deal(address(t), who, amount);
        vm.prank(who);
        t.approve(address(vault), amount);
    }

    function _flash(address[] memory path, uint256 amountOut, address to, uint256 deadline)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(IVault.flashSwapThenPay, (path, amountOut, MAX, to, "", deadline));
    }

    /// One call from `from` that must revert with exactly `expected` (also when `expected` is empty).
    function _expectRevertFrom(address from, address target, bytes memory data, bytes memory expected) internal {
        vm.prank(from);
        (bool ok, bytes memory ret) = target.call(data);
        assertFalse(ok, "call succeeded");
        assertEq(ret, expected, "revert data");
    }

    // ------------------------------------------------------------ the swap

    /// One hop, B in, A out to bob: the V2 quote, the output at `to`, the input paid by the callee, and the pool and
    /// its accumulators equal to a swapExactOut of the same amounts.
    function test_flashOneHop() public {
        vm.warp(block.timestamp + 100); // the accumulators move
        (uint256 rb, uint256 ra) = _reserves(b, a);
        uint256 quote = _in(1e18, rb, ra);
        deal(address(b), address(callee), 10e18);

        uint256 snap = VmState(address(vm)).snapshotState();
        _fundWallet(alice, b, 10e18);
        vm.prank(alice);
        assertEq(vault.swapExactOut(_path(b, a), 1e18, MAX, bob, block.timestamp), quote);
        bytes memory twin = _poolState(a, b);
        VmState(address(vm)).revertToState(snap);

        uint256 vaultB = b.balanceOf(address(vault));
        uint256 amountIn = callee.run(_path(b, a), 1e18, MAX, bob, "");

        assertEq(amountIn, quote);
        assertEq(a.balanceOf(bob), 1e18);
        assertEq(b.balanceOf(address(callee)), 10e18 - amountIn);
        assertEq(b.balanceOf(address(vault)), vaultB + amountIn);
        assertEq(callee.calls(), 1);
        assertEq(callee.seenAmountIn(), amountIn);
        assertEq(_poolState(a, b), twin);
    }

    /// Two hops, C in, A out: the pools are written last first, so the a/b Swap log comes before the b/c one, and the
    /// callee is the sender in both.
    function test_flashTwoHops() public {
        vm.warp(block.timestamp + 100);
        (uint256 rbAB, uint256 raAB) = _reserves(b, a);
        (uint256 rcBC, uint256 rbBC) = _reserves(c, b);
        uint256 midB = _in(1e18, rbAB, raAB);
        uint256 quote = _in(midB, rcBC, rbBC);
        deal(address(c), address(callee), 10e18);

        uint256 snap = VmState(address(vm)).snapshotState();
        _fundWallet(alice, c, 10e18);
        vm.prank(alice);
        assertEq(vault.swapExactOut(_path(c, b, a), 1e18, MAX, bob, block.timestamp), quote);
        bytes memory twinAB = _poolState(a, b);
        bytes memory twinBC = _poolState(b, c);
        VmState(address(vm)).revertToState(snap);

        uint256 vaultC = c.balanceOf(address(vault));
        vm.recordLogs();
        uint256 amountIn = callee.run(_path(c, b, a), 1e18, MAX, bob, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(amountIn, quote);
        assertEq(a.balanceOf(bob), 1e18);
        assertEq(c.balanceOf(address(callee)), 10e18 - amountIn);
        assertEq(c.balanceOf(address(vault)), vaultC + amountIn);
        assertEq(_poolState(a, b), twinAB);
        assertEq(_poolState(b, c), twinBC);

        bytes32[2] memory want = [_pid(a, b), _pid(b, c)];
        uint256 swaps;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != HuffSwapVault.Swap.selector) continue;
            assertEq(logs[i].topics[1], want[swaps]);
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(address(callee)))));
            swaps++;
        }
        assertEq(swaps, 2);
    }

    /// Inside the callback the callee (also `to`) already holds the output, and the vault has not been paid.
    function test_flashReceivesBeforePaying() public {
        deal(address(b), address(callee), 10e18);
        uint256 vaultB = b.balanceOf(address(vault));
        uint256 amountIn = callee.run(_path(b, a), 1e18, MAX, address(callee), "data");

        assertEq(callee.seenOutAtTo(), 1e18);
        assertEq(callee.seenVaultIn(), vaultB);
        assertEq(callee.seenData(), bytes("data"));
        assertEq(a.balanceOf(address(callee)), 1e18);
        assertEq(b.balanceOf(address(vault)), vaultB + amountIn);
    }

    /// [A, B, A]: the same pool twice, the last hop first. A same-token loan at the cost of two fees.
    function test_flashCircular() public {
        (uint256 ra, uint256 rb) = _reserves(a, b);
        uint256 midB = _in(1e18, rb, ra);
        uint256 quote = _in(midB, ra - 1e18, rb + midB);
        deal(address(a), address(callee), 10e18);

        uint256 amountIn = callee.run(_path(a, b, a), 1e18, MAX, address(callee), "");

        assertEq(amountIn, quote);
        assertGt(amountIn - 1e18, 0);
        assertEq(a.balanceOf(address(callee)), 10e18 + 1e18 - amountIn);
    }

    /// A/B, B/C and C/A priced so that A -> B -> C -> A gains: a callee with no A at all keeps amountOut - amountIn.
    function test_flashCyclicArbitrage() public {
        _seed(c, a, 100e18, 300e18);
        address[] memory p = new address[](4);
        (p[0], p[1], p[2], p[3]) = (address(a), address(b), address(c), address(a));
        (uint256 rcCA, uint256 raCA) = _reserves(c, a);
        (uint256 rbBC, uint256 rcBC) = _reserves(b, c);
        (uint256 raAB, uint256 rbAB) = _reserves(a, b);
        uint256 quote = _in(_in(_in(1e18, rcCA, raCA), rbBC, rcBC), raAB, rbAB);
        assertEq(a.balanceOf(address(callee)), 0);

        uint256 amountIn = callee.run(p, 1e18, MAX, address(callee), "");

        assertEq(amountIn, quote);
        assertLt(amountIn, 1e18);
        assertEq(a.balanceOf(address(callee)), 1e18 - amountIn);
    }

    function test_flashSameTokenReverts() public {
        deal(address(a), address(callee), 10e18);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        callee.run(_path(a, a), 1e18, MAX, address(callee), "");
    }

    // ------------------------------------------------------------ payment

    /// Tokens sent to the vault are not payment: only the pull after the callback is.
    function test_flashTransferOnlyReverts() public {
        deal(address(b), address(callee), 10e18);
        uint256 vaultA = a.balanceOf(address(vault));
        uint256 vaultB = b.balanceOf(address(vault));
        bytes memory pool = _poolState(a, b);
        callee.arm(FlashCallee.Mode.TransferOnly, "");

        vm.expectRevert(TRANSFER_FROM_FAILED);
        callee.run(_path(b, a), 1e18, MAX, bob, "");

        assertEq(b.balanceOf(address(callee)), 10e18);
        assertEq(a.balanceOf(bob), 0);
        assertEq(a.balanceOf(address(vault)), vaultA);
        assertEq(b.balanceOf(address(vault)), vaultB);
        assertEq(_poolState(a, b), pool);
    }

    /// Transfer and approval both go through: the vault keeps 2x amountIn, the surplus belongs to nobody.
    function test_flashTransferAndApprovePaysTwice() public {
        (uint256 rb, uint256 ra) = _reserves(b, a);
        deal(address(b), address(callee), 10e18);
        uint256 vaultB = b.balanceOf(address(vault));
        callee.arm(FlashCallee.Mode.TransferAndApprove, "");

        uint256 amountIn = callee.run(_path(b, a), 1e18, MAX, bob, "");

        assertEq(amountIn, _in(1e18, rb, ra));
        assertEq(b.balanceOf(address(vault)), vaultB + 2 * amountIn);
        assertEq(b.balanceOf(address(callee)), 10e18 - 2 * amountIn);
        (uint256 rb2, uint256 ra2) = _reserves(b, a);
        assertEq(rb2, rb + amountIn);
        assertEq(ra2, ra - 1e18);
    }

    /// 1 wei of the input sent to the vault during the callback is a donation: the pull still takes exactly amountIn.
    function test_flashThirdPartyWeiIsADonation() public {
        deal(address(b), address(callee), 10e18);
        uint256 vaultB = b.balanceOf(address(vault));
        callee.arm(FlashCallee.Mode.ThirdPartyWei, "");

        uint256 amountIn = callee.run(_path(b, a), 1e18, MAX, bob, "");

        assertEq(b.balanceOf(address(vault)), vaultB + amountIn + 1);
        (uint256 rb,) = _reserves(b, a);
        assertEq(rb, 50e18 + amountIn);
    }

    function test_flashUnderpayReverts() public {
        deal(address(b), address(callee), 10e18);
        callee.arm(FlashCallee.Mode.Underpay, "");
        vm.expectRevert(TRANSFER_FROM_FAILED);
        callee.run(_path(b, a), 1e18, MAX, bob, "");
    }

    function test_flashFeeOnTransferInputReverts() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        MockERC20 f = MockERC20(address(fot));
        _deposit(bob, f, 100e18); // loses 1%: 99e18 is credited
        _deposit(bob, b, 50e18);
        (MockERC20 t0, MockERC20 t1) = _sorted(f, b);
        (uint256 s0, uint256 s1) = t0 == f ? (99e18, 50e18) : (50e18, 99e18);
        vm.prank(bob);
        vault.addLiquidityInternal(address(t0), address(t1), s0, s1, 0, 0, block.timestamp);
        deal(address(f), address(callee), 10e18);

        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        callee.run(_path(f, b), 1e18, MAX, bob, "");
    }

    function test_flashOverDeliveryReverts() public {
        ExtraInflowToken x = new ExtraInflowToken();
        x.initialize("X", "X", 18);
        MockERC20 t = MockERC20(address(x));
        _seed(t, b, 100e18, 50e18);
        deal(address(t), address(callee), 10e18);
        x.setExtra(1);

        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        callee.run(_path(t, b), 1e18, MAX, bob, "");
    }

    // ------------------------------------------------------------ callback

    /// The lock is held during the callback: a swap from the callee reverts Reentrancy(), bubbled to the caller.
    function test_flashReenterReverts() public {
        deal(address(b), address(callee), 10e18);
        deal(address(a), address(callee), 10e18);
        callee.arm(
            FlashCallee.Mode.Reenter,
            abi.encodeCall(IVault.swapExactIn, (_path(a, b), 1e18, 0, address(callee), block.timestamp))
        );
        vm.expectRevert(abi.encodeWithSelector(VaultLedger.Reentrancy.selector));
        callee.run(_path(b, a), 1e18, MAX, bob, "");
    }

    /// The four lock-free ledger functions run from the callback.
    function test_flashLedgerCallsAllowed() public {
        _deposit(address(callee), b, 2);
        deal(address(b), address(callee), 10e18);
        callee.arm(FlashCallee.Mode.LedgerCall, "");
        address peer = callee.LEDGER_PEER();

        callee.run(_path(b, a), 1e18, MAX, bob, "");

        assertEq(vault.balanceOf(peer, _id(b)), 2);
        assertEq(vault.balanceOf(address(callee), _id(b)), 0);
        assertEq(vault.allowance(address(callee), peer, _id(b)), 1);
        assertTrue(vault.isOperator(address(callee), peer));
        assertEq(a.balanceOf(bob), 1e18);
    }

    /// Whatever the callback reverts with reaches the caller byte for byte.
    function test_flashBubblesRevertData() public {
        address[] memory p = _path(b, a);
        bytes memory custom = abi.encodeWithSelector(CalleeError.selector, 42);
        callee.arm(FlashCallee.Mode.RevertCustom, custom);
        vm.expectRevert(custom);
        callee.run(p, 1e18, MAX, bob, "");

        callee.arm(FlashCallee.Mode.RevertString, "");
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "FlashCallee"));
        callee.run(p, 1e18, MAX, bob, "");

        callee.arm(FlashCallee.Mode.Panic, "");
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x01));
        callee.run(p, 1e18, MAX, bob, "");

        bytes memory long = new bytes(1001);
        for (uint256 i; i < long.length; i++) {
            long[i] = bytes1(uint8(i * 7 + 1));
        }
        callee.arm(FlashCallee.Mode.RevertCustom, long);
        vm.expectRevert(long);
        callee.run(p, 1e18, MAX, bob, "");

        callee.arm(FlashCallee.Mode.RevertEmpty, "");
        _expectRevertFrom(
            address(this), address(callee), abi.encodeCall(FlashCallee.run, (p, 1e18, MAX, bob, "")), ""
        );
    }

    /// A caller with no code cannot be called back: an empty revert after the push.
    function test_flashEoaCallerRevertsEmpty() public {
        _fundWallet(alice, b, 10e18);
        _expectRevertFrom(alice, address(vault), _flash(_path(b, a), 1e18, bob, block.timestamp), "");
    }

    function test_flashCallerUnderConstructionRevertsEmpty() public {
        ConstructorFlashCaller k = new ConstructorFlashCaller(address(vault), _path(b, a), 1e18, bob);
        assertFalse(k.ok());
        assertEq(k.ret(), "");
        assertEq(a.balanceOf(bob), 0);
    }

    // ------------------------------------------------------------ revert order, one check each

    function test_flashExpiredReverts() public {
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.flashSwapThenPay(_path(b, a), 1e18, MAX, bob, "", block.timestamp - 1);
    }

    /// From a token hook inside a locked call (a deposit).
    function test_flashReentrancyReverts() public {
        ReentrantToken rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        rt.arm(address(vault), _flash(_path(b, a), 1e18, bob, block.timestamp));
        _fundWallet(alice, MockERC20(address(rt)), 1e18);
        vm.prank(alice);
        vault.deposit(address(rt), 1e18);
        assertTrue(rt.reentered());
        assertFalse(rt.reentrySucceeded());
        assertEq(rt.reentryError(), abi.encodeWithSelector(VaultLedger.Reentrancy.selector));
    }

    function test_flashInvalidPathReverts() public {
        address[] memory one = new address[](1);
        one[0] = address(a);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.flashSwapThenPay(one, 1e18, MAX, bob, "", block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.flashSwapThenPay(new address[](0), 1e18, MAX, bob, "", block.timestamp);
    }

    function test_flashInvalidReceiverReverts() public {
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        callee.run(_path(b, a), 1e18, MAX, address(vault), "");
    }

    function test_flashZeroOutputReverts() public {
        vm.expectRevert(HuffSwapVault.InsufficientOutputAmount.selector);
        callee.run(_path(b, a), 0, MAX, bob, "");
    }

    function test_flashNoPoolReverts() public {
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        callee.run(_path(a, c), 1e18, MAX, bob, "");
    }

    function test_flashMaxInReverts() public {
        (uint256 rb, uint256 ra) = _reserves(b, a);
        uint256 quote = _in(1e18, rb, ra);
        deal(address(b), address(callee), 10e18);
        vm.expectRevert(HuffSwapVault.ExcessiveInputAmount.selector);
        callee.run(_path(b, a), 1e18, quote - 1, bob, "");
        assertEq(callee.run(_path(b, a), 1e18, quote, bob, ""), quote);
    }

    function _seedFailingPush() internal returns (MockERC20 o) {
        FailingPushToken f = new FailingPushToken();
        f.initialize("O", "O", 18);
        o = MockERC20(address(f));
        _seed(b, o, 100e18, 50e18);
        f.setFailPush(true);
    }

    function test_flashOutputPushFails() public {
        MockERC20 o = _seedFailingPush();
        deal(address(b), address(callee), 10e18);
        vm.expectRevert(TRANSFER_FAILED);
        callee.run(_path(b, o), 1e18, MAX, bob, "");
        assertEq(callee.calls(), 0);
    }

    /// The pull's first balance read fails: BalanceReadFailed(), after the callback ran.
    function test_flashBalanceReadFails() public {
        FlakyBalanceToken flaky = new FlakyBalanceToken();
        MockERC20 fl = MockERC20(address(flaky));
        flaky.mint(bob, 100e18);
        _deposit(bob, b, 50e18);
        vm.prank(bob);
        vault.deposit(address(flaky), 100e18);
        (MockERC20 t0, MockERC20 t1) = _sorted(fl, b);
        (uint256 s0, uint256 s1) = t0 == fl ? (100e18, 50e18) : (50e18, 100e18);
        vm.prank(bob);
        vault.addLiquidityInternal(address(t0), address(t1), s0, s1, 0, 0, block.timestamp);
        flaky.mint(address(callee), 10e18);
        flaky.arm(); // balanceOf reverts until the next transferFrom

        vm.expectRevert(VaultLedger.BalanceReadFailed.selector);
        callee.run(_path(fl, b), 1e18, MAX, bob, "");
    }

    // ------------------------------------------------------------ revert order, two failing checks

    function test_flashExpiredBeatsInvalidPath() public {
        address[] memory one = new address[](1);
        one[0] = address(a);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.flashSwapThenPay(one, 1e18, MAX, bob, "", block.timestamp - 1);
    }

    function test_flashInvalidPathBeatsInvalidReceiver() public {
        address[] memory one = new address[](1);
        one[0] = address(a);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.flashSwapThenPay(one, 1e18, MAX, address(vault), "", block.timestamp);
    }

    /// The max is checked before any token moves, so a reverting callee is never reached.
    function test_flashMaxInBeatsCalleeRevert() public {
        callee.arm(FlashCallee.Mode.RevertCustom, abi.encodeWithSelector(CalleeError.selector, 1));
        vm.expectRevert(HuffSwapVault.ExcessiveInputAmount.selector);
        callee.run(_path(b, a), 1e18, 1, bob, "");
    }

    /// The push comes before the callback, so a failing push beats a caller with no code.
    function test_flashOutputPushBeatsEoaCaller() public {
        MockERC20 o = _seedFailingPush();
        _expectRevertFrom(
            alice, address(vault), _flash(_path(b, o), 1e18, bob, block.timestamp), abi.encodePacked(TRANSFER_FAILED)
        );
    }

    /// The callback runs before the pull: its revert beats a callee that holds and approved nothing.
    function test_flashCalleeRevertBeatsMissingApproval() public {
        bytes memory custom = abi.encodeWithSelector(CalleeError.selector, 2);
        callee.arm(FlashCallee.Mode.RevertCustom, custom);
        assertEq(b.balanceOf(address(callee)), 0);
        vm.expectRevert(custom);
        callee.run(_path(b, a), 1e18, MAX, bob, "");
    }
}

/// The whole FlashSwap suite on the Huff port.
contract FlashSwapTestHuff is FlashSwapTest {
    function _deployVault() internal override returns (HuffSwapVault) {
        return HuffSwapVault(deployVault(vm));
    }
}

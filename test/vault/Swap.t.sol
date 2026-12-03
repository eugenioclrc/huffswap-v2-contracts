// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {
    FeeOnTransferToken,
    FullFeeToken,
    ReentrantToken,
    ExtraInflowToken,
    FailingPushToken,
    etchWETH
} from "./mocks.sol";

contract SwapTest is Test {
    HuffSwapVault vault;
    MockERC20 a;
    MockERC20 b;
    MockERC20 c;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    event Swap(
        bytes32 indexed poolId,
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out
    );

    /// The implementation under test: the Solidity reference here, the Huff port in the *Huff subclass.
    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        a = _token("A");
        b = _token("B");
        c = _token("C");
    }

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

    function _reserves(MockERC20 x, MockERC20 y) internal view returns (uint256 rx, uint256 ry) {
        (MockERC20 t0, MockERC20 t1) = _sorted(x, y);
        (uint112 r0, uint112 r1,) = vault.pools(vault.poolId(address(t0), address(t1)));
        (rx, ry) = t0 == x ? (r0, r1) : (r1, r0);
    }

    function _path(MockERC20 x, MockERC20 y) internal pure returns (address[] memory p) {
        p = new address[](2);
        p[0] = address(x);
        p[1] = address(y);
    }

    function _id(MockERC20 t) internal pure returns (uint256) {
        return uint256(uint160(address(t)));
    }

    function _out(uint256 amountIn, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        return amountIn * 997 * rOut / (rIn * 1000 + amountIn * 997);
    }

    function test_swapInternalMatchesV2Formula() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 3e18);
        uint256 expected = _out(3e18, 100e18, 50e18);

        vm.recordLogs();
        vm.prank(alice);
        uint256 out = vault.swapInternal(_path(a, b), 3e18, 0, block.timestamp);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(out, expected);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(alice, _id(b)), expected);
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, 103e18);
        assertEq(rb, 50e18 - expected);
        // only Swap + Sync: no ERC-6909 or ERC-20 Transfer
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], HuffSwapVault.Sync.selector);
        assertEq(logs[1].topics[0], HuffSwapVault.Swap.selector);
    }

    function test_swapEmitsSwapEvent() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 1e18);
        (MockERC20 t0,) = _sorted(a, b);
        uint256 expected = _out(1e18, 100e18, 50e18);
        bytes32 pid = vault.poolId(address(_min(a, b)), address(_max(a, b)));
        vm.expectEmit(true, true, false, true);
        if (t0 == a) emit Swap(pid, alice, 1e18, 0, 0, expected);
        else emit Swap(pid, alice, 0, 1e18, expected, 0);
        vm.prank(alice);
        vault.swapInternal(_path(a, b), 1e18, 0, block.timestamp);
    }

    function test_swapEmitsSwapEventReverseDirection() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, b, 1e18);
        (MockERC20 t0,) = _sorted(a, b);
        uint256 expected = _out(1e18, 50e18, 100e18);
        bytes32 pid = vault.poolId(address(_min(a, b)), address(_max(a, b)));
        vm.expectEmit(true, true, false, true);
        if (t0 == b) emit Swap(pid, alice, 1e18, 0, 0, expected);
        else emit Swap(pid, alice, 0, 1e18, expected, 0);
        vm.prank(alice);
        vault.swapInternal(_path(b, a), 1e18, 0, block.timestamp);
    }

    function test_swapZeroAmountReverts() public {
        _seed(a, b, 100e18, 50e18);
        vm.prank(alice);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapInternal(_path(a, b), 0, 0, block.timestamp);
    }

    function test_swapAmountAboveUint112Reverts() public {
        _seed(a, b, 100e18, 50e18);
        uint256 big = uint256(type(uint112).max) + 1;
        _deposit(alice, a, big);
        vm.prank(alice);
        vm.expectRevert(HuffSwapVault.Overflow.selector);
        vault.swapInternal(_path(a, b), big, 0, block.timestamp);
    }

    function test_swapExactInFullFeeTokenReverts() public {
        FullFeeToken f = new FullFeeToken();
        f.initialize("F", "F", 18);
        deal(address(f), alice, 1e18);
        vm.startPrank(alice);
        f.approve(address(vault), 1e18);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapExactIn(_path(MockERC20(address(f)), b), 1e18, 0, alice, block.timestamp);
        vm.stopPrank();
    }

    function test_swapExactInToVaultReverts() public {
        _seed(a, b, 100e18, 50e18);
        deal(address(a), alice, 1e18);
        vm.startPrank(alice);
        a.approve(address(vault), 1e18);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.swapExactIn(_path(a, b), 1e18, 0, address(vault), block.timestamp);
        vm.stopPrank();
    }

    function _min(MockERC20 x, MockERC20 y) internal pure returns (MockERC20 r) {
        (r,) = _sorted(x, y);
    }

    function _max(MockERC20 x, MockERC20 y) internal pure returns (MockERC20 r) {
        (, r) = _sorted(x, y);
    }

    function test_multiHopInternal() public {
        _seed(a, b, 100e18, 100e18);
        _seed(b, c, 100e18, 100e18);
        _deposit(alice, a, 1e18);
        uint256 mid = _out(1e18, 100e18, 100e18);
        uint256 expected = _out(mid, 100e18, 100e18);
        address[] memory p = new address[](3);
        p[0] = address(a);
        p[1] = address(b);
        p[2] = address(c);
        vm.prank(alice);
        uint256 out = vault.swapInternal(p, 1e18, 0, block.timestamp);
        assertEq(out, expected);
        assertEq(vault.balanceOf(alice, _id(c)), expected);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
    }

    function test_roundTripSamePool() public {
        _seed(a, b, 100e18, 100e18);
        _deposit(alice, a, 1e18);
        uint256 mid = _out(1e18, 100e18, 100e18);
        uint256 expected = _out(mid, 100e18 - mid, 101e18);
        address[] memory p = new address[](3);
        p[0] = address(a);
        p[1] = address(b);
        p[2] = address(a);
        vm.prank(alice);
        uint256 out = vault.swapInternal(p, 1e18, 0, block.timestamp);
        assertEq(out, expected);
        assertLt(out, 1e18);
    }

    function test_invalidPathReverts() public {
        address[] memory p = new address[](1);
        p[0] = address(a);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapInternal(p, 1, 0, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactIn(p, 1, 0, alice, block.timestamp);
    }

    function test_minOutReverts() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 1e18);
        uint256 expected = _out(1e18, 100e18, 50e18);
        vm.prank(alice);
        vm.expectRevert(HuffSwapVault.InsufficientOutputAmount.selector);
        vault.swapInternal(_path(a, b), 1e18, expected + 1, block.timestamp);
    }

    function test_expiredReverts() public {
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapInternal(_path(a, b), 1, 0, block.timestamp - 1);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapExactIn(_path(a, b), 1, 0, alice, block.timestamp - 1);
    }

    function test_noPoolReverts() public {
        _deposit(alice, a, 1e18);
        vm.prank(alice);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapInternal(_path(a, b), 1e18, 0, block.timestamp);
    }

    function test_swapInternalWithoutBalanceReverts() public {
        _seed(a, b, 100e18, 50e18);
        vm.prank(alice);
        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.swapInternal(_path(a, b), 1e18, 0, block.timestamp);
    }

    function test_swapExactInPullsAndPushes() public {
        _seed(a, b, 100e18, 50e18);
        deal(address(a), alice, 2e18);
        vm.startPrank(alice);
        a.approve(address(vault), 2e18);
        uint256 out = vault.swapExactIn(_path(a, b), 2e18, 0, bob, block.timestamp);
        vm.stopPrank();
        assertEq(out, _out(2e18, 100e18, 50e18));
        assertEq(b.balanceOf(bob), out);
        assertEq(a.balanceOf(alice), 0);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
        assertEq(a.balanceOf(address(vault)), 102e18);
    }

    function test_swapExactInFeeOnTransferUsesReceived() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        // the seeding deposit loses 1%: only 99e18 is credited and pooled
        _deposit(bob, MockERC20(address(fot)), 100e18);
        _deposit(bob, b, 50e18);
        (address t0, address t1) = address(fot) < address(b) ? (address(fot), address(b)) : (address(b), address(fot));
        (uint256 a0, uint256 a1) = t0 == address(fot) ? (99e18, 50e18) : (50e18, 99e18);
        vm.prank(bob);
        vault.addLiquidityInternal(t0, t1, a0, a1, 0, 0, block.timestamp);
        (uint256 rf, uint256 rb) = _reserves(MockERC20(address(fot)), b);
        assertEq(rf, 99e18);
        deal(address(fot), alice, 10e18);
        vm.startPrank(alice);
        fot.approve(address(vault), 10e18);
        uint256 out = vault.swapExactIn(_path(MockERC20(address(fot)), b), 10e18, 0, alice, block.timestamp);
        vm.stopPrank();
        assertEq(out, _out(9.9e18, rf, rb));
        assertEq(b.balanceOf(alice), out);
    }

    function test_reentrantSwapExactInBlocked() public {
        ReentrantToken rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        _seed(MockERC20(address(rt)), b, 100e18, 50e18);
        deal(address(rt), alice, 1e18);
        rt.arm(
            address(vault),
            abi.encodeCall(vault.swapExactIn, (_path(MockERC20(address(rt)), b), 1, 0, alice, block.timestamp))
        );
        vm.startPrank(alice);
        rt.approve(address(vault), 1e18);
        vault.swapExactIn(_path(MockERC20(address(rt)), b), 1e18, 0, alice, block.timestamp);
        vm.stopPrank();
        assertTrue(rt.reentered());
        assertFalse(rt.reentrySucceeded());
        assertEq(bytes4(rt.reentryError()), VaultLedger.Reentrancy.selector);
    }
    // ------------------------------------------------------------ mixed variants

    function _fundWallet(address who, MockERC20 t, uint256 amount) internal {
        deal(address(t), who, amount);
        vm.prank(who);
        t.approve(address(vault), amount);
    }

    function test_swapToInternalPullsWalletCreditsInternal() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 3e18);
        uint256 expected = _out(3e18, 100e18, 50e18);
        vm.recordLogs();
        vm.prank(alice);
        uint256 out = vault.swapToInternal(_path(a, b), 3e18, 0, block.timestamp);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(out, expected);
        assertEq(a.balanceOf(alice), 0);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(alice, _id(b)), expected);
        assertEq(b.balanceOf(alice), 0);
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, 103e18);
        assertEq(rb, 50e18 - expected);
        // the ERC-20 Transfer of the pull comes from the token, the vault emits only Swap + Sync
        uint256 vaultLogs;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(vault)) vaultLogs++;
        }
        assertEq(vaultLogs, 2);
    }

    function test_swapToInternalFeeOnTransferUsesReceived() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        MockERC20 f = MockERC20(address(fot));
        // the seeding deposit loses 1%: 99e18 is credited and pooled
        _deposit(bob, f, 100e18);
        _deposit(bob, b, 50e18);
        (address t0, address t1) = address(f) < address(b) ? (address(f), address(b)) : (address(b), address(f));
        (uint256 s0, uint256 s1) = t0 == address(f) ? (99e18, 50e18) : (50e18, 99e18);
        vm.prank(bob);
        vault.addLiquidityInternal(t0, t1, s0, s1, 0, 0, block.timestamp);
        (uint256 rf, uint256 rb) = _reserves(f, b);
        assertEq(rf, 99e18);
        _fundWallet(alice, f, 10e18);
        vm.prank(alice);
        uint256 out = vault.swapToInternal(_path(f, b), 10e18, 0, block.timestamp);
        assertEq(out, _out(9.9e18, rf, rb));
        assertEq(vault.balanceOf(alice, _id(b)), out);
    }

    function test_swapToInternalErrors() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 1e18);
        uint256 expected = _out(1e18, 100e18, 50e18);
        vm.startPrank(alice);
        vm.expectRevert(HuffSwapVault.InsufficientOutputAmount.selector);
        vault.swapToInternal(_path(a, b), 1e18, expected + 1, block.timestamp);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapToInternal(_path(a, b), 1e18, 0, block.timestamp - 1);
        address[] memory p = new address[](1);
        p[0] = address(a);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapToInternal(p, 1e18, 0, block.timestamp);
        vm.stopPrank();
        FullFeeToken f = new FullFeeToken();
        f.initialize("X", "X", 18);
        deal(address(f), alice, 1e18);
        vm.startPrank(alice);
        f.approve(address(vault), 1e18);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapToInternal(_path(MockERC20(address(f)), b), 1e18, 0, block.timestamp);
        vm.stopPrank();
    }

    function test_swapFromInternalDebitsInternalPushesToWallet() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 2e18);
        vm.prank(alice);
        uint256 out = vault.swapFromInternal(_path(a, b), 2e18, 0, bob, block.timestamp);
        assertEq(out, _out(2e18, 100e18, 50e18));
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
        assertEq(vault.balanceOf(bob, _id(b)), 0);
        assertEq(b.balanceOf(bob), out);
        assertEq(a.balanceOf(address(vault)), 102e18);
    }

    function test_swapFromInternalErrors() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 1e18);
        uint256 expected = _out(1e18, 100e18, 50e18);
        vm.startPrank(alice);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.swapFromInternal(_path(a, b), 1e18, 0, address(vault), block.timestamp);
        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.swapFromInternal(_path(a, b), 1e18 + 1, 0, alice, block.timestamp);
        vm.expectRevert(HuffSwapVault.InsufficientOutputAmount.selector);
        vault.swapFromInternal(_path(a, b), 1e18, expected + 1, alice, block.timestamp);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapFromInternal(_path(a, b), 1e18, 0, alice, block.timestamp - 1);
        address[] memory p = new address[](1);
        p[0] = address(a);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapFromInternal(p, 1e18, 0, alice, block.timestamp);
        vm.stopPrank();
    }

    function test_multiHopToAndFromInternal() public {
        _seed(a, b, 100e18, 100e18);
        _seed(b, c, 100e18, 100e18);
        address[] memory p = new address[](3);
        p[0] = address(a);
        p[1] = address(b);
        p[2] = address(c);
        uint256 mid = _out(1e18, 100e18, 100e18);
        uint256 expected = _out(mid, 100e18, 100e18);

        _fundWallet(alice, a, 1e18);
        vm.prank(alice);
        uint256 out = vault.swapToInternal(p, 1e18, 0, block.timestamp);
        assertEq(out, expected);
        assertEq(vault.balanceOf(alice, _id(c)), expected);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
        assertEq(a.balanceOf(alice), 0);

        // back through the pools from the internal balance, out to the wallet
        address[] memory q = new address[](3);
        q[0] = address(c);
        q[1] = address(b);
        q[2] = address(a);
        vm.prank(alice);
        uint256 back = vault.swapFromInternal(q, expected, 0, alice, block.timestamp);
        assertEq(vault.balanceOf(alice, _id(c)), 0);
        assertEq(a.balanceOf(alice), back);
        // reserves after the forward trip: a/b = (101, 100 - mid), b/c = (100 + mid, 100 - expected)
        uint256 mid2 = _out(expected, 100e18 - expected, 100e18 + mid);
        assertEq(back, _out(mid2, 100e18 - mid, 101e18));
    }

    // ------------------------------------------------------------ exact output

    /// V2 getAmountIn.
    function _in(uint256 amountOut, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        return rIn * amountOut * 1000 / ((rOut - amountOut) * 997) + 1;
    }

    /// Sequential model over one A/B pool: hops from the last to the first, updating a copy of the reserves.
    function _modelAB(address[] memory path, uint256 amountOut, uint256 rA, uint256 rB)
        internal
        view
        returns (uint256 amountIn, uint256 finalA, uint256 finalB)
    {
        amountIn = amountOut;
        for (uint256 i = path.length - 1; i != 0; --i) {
            if (path[i - 1] == address(a)) {
                uint256 inn = _in(amountIn, rA, rB);
                rA += inn;
                rB -= amountIn;
                amountIn = inn;
            } else {
                uint256 inn = _in(amountIn, rB, rA);
                rB += inn;
                rA -= amountIn;
                amountIn = inn;
            }
        }
        (finalA, finalB) = (rA, rB);
    }

    function _path3(MockERC20 x, MockERC20 y, MockERC20 z) internal pure returns (address[] memory p) {
        p = new address[](3);
        (p[0], p[1], p[2]) = (address(x), address(y), address(z));
    }

    function test_swapExactOutInternalMatchesV2Formula() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 10e18);
        uint256 expected = _in(1e18, 100e18, 50e18);

        _expectOutEvents(a, b, 100e18, 50e18, expected, 1e18);
        vm.recordLogs();
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutInternal(_path(a, b), 1e18, type(uint256).max, block.timestamp);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(amountIn, expected);
        assertEq(vault.balanceOf(alice, _id(a)), 10e18 - expected);
        assertEq(vault.balanceOf(alice, _id(b)), 1e18);
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, 100e18 + expected);
        assertEq(rb, 49e18);
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], HuffSwapVault.Sync.selector);
        assertEq(logs[1].topics[0], HuffSwapVault.Swap.selector);
    }

    function test_swapExactOutInternalEventsReverseDirection() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, b, 10e18);
        uint256 expected = _in(1e18, 50e18, 100e18);
        _expectOutEvents(b, a, 50e18, 100e18, expected, 1e18);
        vm.prank(alice);
        vault.swapExactOutInternal(_path(b, a), 1e18, type(uint256).max, block.timestamp);
    }

    /// Sync (new sorted reserves) then Swap (sender alice) of a hop that sells x for y.
    function _expectOutEvents(MockERC20 x, MockERC20 y, uint256 rx, uint256 ry, uint256 amountIn, uint256 amountOut)
        internal
    {
        bytes32 pid = vault.poolId(address(_min(x, y)), address(_max(x, y)));
        bool xIs0 = address(x) < address(y);
        (uint256 r0, uint256 r1) = xIs0 ? (rx + amountIn, ry - amountOut) : (ry - amountOut, rx + amountIn);
        vm.expectEmit(true, false, false, true);
        emit HuffSwapVault.Sync(pid, uint112(r0), uint112(r1));
        vm.expectEmit(true, true, false, true);
        if (xIs0) emit Swap(pid, alice, amountIn, 0, 0, amountOut);
        else emit Swap(pid, alice, 0, amountIn, amountOut, 0);
    }

    function _assertSwapLog(Vm.Log memory l, MockERC20 x, MockERC20 y, uint256 amountIn, uint256 amountOut) internal {
        assertEq(l.topics[0], HuffSwapVault.Swap.selector);
        assertEq(l.topics[2], bytes32(uint256(uint160(alice))));
        (uint256 a0In, uint256 a1In, uint256 a0Out, uint256 a1Out) =
            abi.decode(l.data, (uint256, uint256, uint256, uint256));
        if (address(x) < address(y)) {
            assertEq(a0In, amountIn);
            assertEq(a1In, 0);
            assertEq(a0Out, 0);
            assertEq(a1Out, amountOut);
        } else {
            assertEq(a0In, 0);
            assertEq(a1In, amountIn);
            assertEq(a0Out, amountOut);
            assertEq(a1Out, 0);
        }
    }

    function test_exactOutMultiHop() public {
        _seed(a, b, 100e18, 100e18);
        _seed(b, c, 100e18, 100e18);
        _deposit(alice, a, 10e18);
        uint256 mid = _in(1e18, 100e18, 100e18);
        uint256 expected = _in(mid, 100e18, 100e18);

        vm.recordLogs();
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutInternal(_path3(a, b, c), 1e18, type(uint256).max, block.timestamp);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(amountIn, expected);
        assertEq(vault.balanceOf(alice, _id(a)), 10e18 - expected);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
        assertEq(vault.balanceOf(alice, _id(c)), 1e18);
        // the last pool is written first
        assertEq(logs.length, 4);
        assertEq(logs[0].topics[1], vault.poolId(address(_min(b, c)), address(_max(b, c))));
        assertEq(logs[1].topics[1], vault.poolId(address(_min(b, c)), address(_max(b, c))));
        assertEq(logs[2].topics[1], vault.poolId(address(_min(a, b)), address(_max(a, b))));
        assertEq(logs[3].topics[1], vault.poolId(address(_min(a, b)), address(_max(a, b))));
        _assertSwapLog(logs[1], b, c, mid, 1e18);
        _assertSwapLog(logs[3], a, b, expected, mid);
    }

    function test_exactOutRoundTripSamePool() public {
        _seed(a, b, 100e18, 100e18);
        _deposit(alice, a, 10e18);
        (uint256 expected, uint256 fa, uint256 fb) = _modelAB(_path3(a, b, a), 1e18, 100e18, 100e18);
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutInternal(_path3(a, b, a), 1e18, type(uint256).max, block.timestamp);
        assertEq(amountIn, expected);
        assertEq(vault.balanceOf(alice, _id(a)), 10e18 - expected + 1e18);
        assertGt(amountIn, 1e18);
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, fa);
        assertEq(rb, fb);
        // the vault holds exactly the pool plus the internal balances
        assertEq(a.balanceOf(address(vault)), ra + vault.balanceOf(alice, _id(a)));
        assertEq(b.balanceOf(address(vault)), rb + vault.balanceOf(alice, _id(b)));
    }

    function test_exactOutSamePoolSameDirectionTwice() public {
        _seed(a, b, 100e18, 100e18);
        _deposit(alice, a, 10e18);
        address[] memory p = new address[](4);
        (p[0], p[1], p[2], p[3]) = (address(a), address(b), address(a), address(b));
        (uint256 expected, uint256 fa, uint256 fb) = _modelAB(p, 1e18, 100e18, 100e18);
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutInternal(p, 1e18, type(uint256).max, block.timestamp);
        assertEq(amountIn, expected);
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, fa);
        assertEq(rb, fb);
        assertEq(a.balanceOf(address(vault)), ra + vault.balanceOf(alice, _id(a)));
        assertEq(b.balanceOf(address(vault)), rb + vault.balanceOf(alice, _id(b)));
    }

    /// Three pools, a/b, b/c and c/a. A path of three hops through them is the only one on which a hop starts from
    /// what the previous _HOP_NEXT / _HOP_OUT_NEXT left on the stack.
    function _seedTriangle() internal returns (address[] memory p) {
        _seed(a, b, 100e18, 50e18);
        _seed(b, c, 80e18, 120e18);
        _seed(c, a, 60e18, 90e18);
        _deposit(alice, a, 10e18);
        p = new address[](4);
    }

    function test_threeHopsExactIn() public {
        address[] memory p = _seedTriangle();
        (p[0], p[1], p[2], p[3]) = (address(a), address(b), address(c), address(a));
        uint256 expected = _out(_out(_out(1e18, 100e18, 50e18), 80e18, 120e18), 60e18, 90e18);
        vm.prank(alice);
        assertEq(vault.swapInternal(p, 1e18, 0, block.timestamp), expected);
    }

    function test_threeHopsExactOut() public {
        address[] memory p = _seedTriangle();
        (p[0], p[1], p[2], p[3]) = (address(a), address(c), address(b), address(a));
        uint256 expected = _in(_in(_in(1e17, 50e18, 100e18), 120e18, 80e18), 90e18, 60e18);
        vm.prank(alice);
        assertEq(vault.swapExactOutInternal(p, 1e17, type(uint256).max, block.timestamp), expected);
    }

    function test_exactOutAmountEdges() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, type(uint112).max);
        vm.startPrank(alice);
        uint256 max = type(uint256).max;
        vm.expectRevert(HuffSwapVault.InsufficientOutputAmount.selector);
        vault.swapExactOutInternal(_path(a, b), 0, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapExactOutInternal(_path(a, b), 50e18, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapExactOutInternal(_path(a, b), 50e18 + 1, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapExactOutInternal(_path(a, b), 2 ** 112, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapExactOutInternal(_path(a, b), max, max, block.timestamp);
        // the input of the last pool passes uint112
        vm.expectRevert(HuffSwapVault.Overflow.selector);
        vault.swapExactOutInternal(_path(a, b), 50e18 - 1, max, block.timestamp);
        // no pool
        vm.expectRevert(HuffSwapVault.InsufficientLiquidity.selector);
        vault.swapExactOutInternal(_path(a, c), 1e18, max, block.timestamp);
        vm.stopPrank();
    }

    function test_exactOutEarlierPoolOverflow() public {
        // the input of the first pool passes uint112 although the last pool is fine
        _seed(a, b, 4e33, 1000e18);
        _seed(b, c, 1000e18, 1000e18);
        _deposit(alice, a, type(uint112).max);
        vm.prank(alice);
        vm.expectRevert(HuffSwapVault.Overflow.selector);
        vault.swapExactOutInternal(_path3(a, b, c), 300e18, type(uint256).max, block.timestamp);
    }

    function test_exactOutMaxIn() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 10e18);
        uint256 amountIn = _in(1e18, 100e18, 50e18);
        vm.startPrank(alice);
        vm.expectRevert(HuffSwapVault.ExcessiveInputAmount.selector);
        vault.swapExactOutInternal(_path(a, b), 1e18, amountIn - 1, block.timestamp);
        vm.expectRevert(HuffSwapVault.ExcessiveInputAmount.selector);
        vault.swapExactOutInternal(_path(a, b), 1e18, 0, block.timestamp);
        assertEq(vault.swapExactOutInternal(_path(a, b), 1e18, amountIn, block.timestamp), amountIn);
        vm.stopPrank();
    }

    function test_exactOutChecks() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 10e18);
        uint256 max = type(uint256).max;
        address[] memory empty = new address[](0);
        address[] memory one = new address[](1);
        one[0] = address(a);
        vm.startPrank(alice);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapExactOut(_path(a, b), 1e18, max, alice, block.timestamp - 1);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapExactOutInternal(_path(a, b), 1e18, max, block.timestamp - 1);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapExactOutToInternal(_path(a, b), 1e18, max, block.timestamp - 1);
        vm.expectRevert(HuffSwapVault.Expired.selector);
        vault.swapExactOutFromInternal(_path(a, b), 1e18, max, alice, block.timestamp - 1);

        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOut(empty, 1e18, max, alice, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOut(one, 1e18, max, alice, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutInternal(empty, 1e18, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutToInternal(empty, 1e18, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutFromInternal(empty, 1e18, max, alice, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutInternal(one, 1e18, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutToInternal(one, 1e18, max, block.timestamp);
        vm.expectRevert(HuffSwapVault.InvalidPath.selector);
        vault.swapExactOutFromInternal(one, 1e18, max, alice, block.timestamp);

        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.swapExactOut(_path(a, b), 1e18, max, address(vault), block.timestamp);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.swapExactOutFromInternal(_path(a, b), 1e18, max, address(vault), block.timestamp);

        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.swapExactOutInternal(_path(a, b), 1e18, max, block.timestamp);
        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.swapExactOutFromInternal(_path(a, b), 1e18, max, alice, block.timestamp);
        vm.stopPrank();
    }

    /// 0 swapExactOut, 1 swapExactOutInternal, 2 swapExactOutToInternal, 3 swapExactOutFromInternal (0 and 3 have `to`).
    function _outCall(uint256 v, address[] memory p, uint256 out, uint256 maxIn, address to, uint256 dl) internal {
        if (v == 0) vault.swapExactOut(p, out, maxIn, to, dl);
        else if (v == 1) vault.swapExactOutInternal(p, out, maxIn, dl);
        else if (v == 2) vault.swapExactOutToInternal(p, out, maxIn, dl);
        else vault.swapExactOutFromInternal(p, out, maxIn, to, dl);
    }

    /// Every variant (only those with a `to` when `needsTo`) must revert with `sel`.
    function _expectAllOut(
        bytes4 sel,
        bool needsTo,
        address[] memory p,
        uint256 out,
        uint256 maxIn,
        address to,
        uint256 dl
    ) internal {
        for (uint256 v; v < 4; v++) {
            if (needsTo && (v == 1 || v == 2)) continue;
            vm.expectRevert(sel);
            _outCall(v, p, out, maxIn, to, dl);
        }
    }

    /// Two faults at once: the check order is Expired, InvalidPath, InvalidReceiver, then the hops (zero amount,
    /// liquidity, overflow), then the max, and only then the payment.
    function test_exactOutCheckOrder() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 10e18);
        uint256 max = type(uint256).max;
        uint256 now_ = block.timestamp;
        address[] memory one = new address[](1);
        one[0] = address(a);
        address vlt = address(vault);
        vm.startPrank(alice);
        _expectAllOut(HuffSwapVault.Expired.selector, false, one, 1e18, max, alice, now_ - 1);
        _expectAllOut(HuffSwapVault.InvalidPath.selector, true, one, 1e18, max, vlt, now_);
        _expectAllOut(VaultLedger.InvalidReceiver.selector, true, _path(a, b), 0, max, vlt, now_);
        _expectAllOut(HuffSwapVault.InsufficientOutputAmount.selector, false, _path(a, c), 0, max, alice, now_);
        _expectAllOut(HuffSwapVault.Overflow.selector, false, _path(a, b), 50e18 - 1, 0, alice, now_);
        // no pool and no internal balance: the hops come before the payment
        _expectAllOut(HuffSwapVault.InsufficientLiquidity.selector, false, _path(a, c), 1e18, max, alice, now_);
        vm.stopPrank();
        // the max comes before the payment: carol has neither allowance nor internal balance
        vm.startPrank(makeAddr("carol"));
        _expectAllOut(HuffSwapVault.ExcessiveInputAmount.selector, false, _path(a, b), 1e18, 1, alice, now_);
        vm.stopPrank();
    }

    /// The output push fails (step 8): the whole call reverts and nothing moves.
    function test_exactOutOutputPushFails() public {
        FailingPushToken f = new FailingPushToken();
        f.initialize("F", "F", 18);
        MockERC20 o = MockERC20(address(f));
        _seed(a, o, 100e18, 50e18);
        _deposit(alice, a, 10e18);
        _fundWallet(alice, a, 5e18);
        f.setFailPush(true);
        (uint256 ra, uint256 ro) = _reserves(a, o);
        vm.startPrank(alice);
        vm.expectRevert(bytes4(0x90b8ec18)); // TransferFailed()
        vault.swapExactOut(_path(a, o), 1e18, type(uint256).max, alice, block.timestamp);
        vm.expectRevert(bytes4(0x90b8ec18));
        vault.swapExactOutFromInternal(_path(a, o), 1e18, type(uint256).max, alice, block.timestamp);
        vm.stopPrank();
        (uint256 ra2, uint256 ro2) = _reserves(a, o);
        assertEq(ra2, ra);
        assertEq(ro2, ro);
        assertEq(a.balanceOf(alice), 5e18);
        assertEq(vault.balanceOf(alice, _id(a)), 10e18);
        assertEq(vault.balanceOf(alice, _id(o)), 0);
        assertEq(o.balanceOf(alice), 0);
        assertEq(a.balanceOf(address(vault)), 100e18 + 10e18);
        assertEq(o.balanceOf(address(vault)), 50e18);
    }

    /// The late pull fails (no allowance, or too little balance): the whole call reverts, the pools stay.
    function test_swapExactOutFailingPullReverts() public {
        _seed(a, b, 100e18, 50e18);
        deal(address(a), alice, 10e18); // no approval
        _expectFailingPulls(10e18);
        deal(address(a), alice, 1); // max approval, but one wei
        vm.prank(alice);
        a.approve(address(vault), type(uint256).max);
        _expectFailingPulls(1);
    }

    function _expectFailingPulls(uint256 walletA) internal {
        uint256 vaultA = a.balanceOf(address(vault));
        uint256 vaultB = b.balanceOf(address(vault));
        vm.startPrank(alice);
        vm.expectRevert(bytes4(0x7939f424)); // TransferFromFailed()
        vault.swapExactOut(_path(a, b), 1e18, type(uint256).max, alice, block.timestamp);
        vm.expectRevert(bytes4(0x7939f424));
        vault.swapExactOutToInternal(_path(a, b), 1e18, type(uint256).max, block.timestamp);
        vm.stopPrank();
        (uint256 ra, uint256 rb) = _reserves(a, b);
        assertEq(ra, 100e18);
        assertEq(rb, 50e18);
        assertEq(a.balanceOf(alice), walletA);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(alice, _id(b)), 0);
        assertEq(a.balanceOf(address(vault)), vaultA);
        assertEq(b.balanceOf(address(vault)), vaultB);
    }

    function test_swapExactOutPullsExactAndPushes() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 10e18);
        uint256 expected = _in(1e18, 100e18, 50e18);
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOut(_path(a, b), 1e18, type(uint256).max, bob, block.timestamp);
        assertEq(amountIn, expected);
        assertEq(a.balanceOf(alice), 10e18 - expected);
        assertEq(b.balanceOf(bob), 1e18);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(vault.balanceOf(bob, _id(b)), 0);
        assertEq(a.balanceOf(address(vault)), 100e18 + expected);
        assertEq(b.balanceOf(address(vault)), 49e18);
    }

    function test_swapExactOutToInternalPullsExact() public {
        _seed(a, b, 100e18, 50e18);
        _fundWallet(alice, a, 10e18);
        uint256 expected = _in(1e18, 100e18, 50e18);
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutToInternal(_path(a, b), 1e18, type(uint256).max, block.timestamp);
        assertEq(amountIn, expected);
        assertEq(a.balanceOf(alice), 10e18 - expected);
        assertEq(vault.balanceOf(alice, _id(b)), 1e18);
        assertEq(vault.balanceOf(alice, _id(a)), 0);
        assertEq(b.balanceOf(alice), 0);
    }

    function test_swapExactOutFromInternalDebitsAndPushes() public {
        _seed(a, b, 100e18, 50e18);
        _deposit(alice, a, 10e18);
        uint256 expected = _in(1e18, 100e18, 50e18);
        vm.prank(alice);
        uint256 amountIn = vault.swapExactOutFromInternal(_path(a, b), 1e18, type(uint256).max, bob, block.timestamp);
        assertEq(amountIn, expected);
        assertEq(vault.balanceOf(alice, _id(a)), 10e18 - expected);
        assertEq(b.balanceOf(bob), 1e18);
        assertEq(vault.balanceOf(bob, _id(b)), 0);
    }

    function _seedFeeToken() internal returns (MockERC20 f, uint256 rf, uint256 rb) {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        f = MockERC20(address(fot));
        _deposit(bob, f, 100e18); // loses 1%: 99e18 is credited
        _deposit(bob, b, 50e18);
        (address t0, address t1) = address(f) < address(b) ? (address(f), address(b)) : (address(b), address(f));
        (uint256 s0, uint256 s1) = t0 == address(f) ? (99e18, 50e18) : (50e18, 99e18);
        vm.prank(bob);
        vault.addLiquidityInternal(t0, t1, s0, s1, 0, 0, block.timestamp);
        (rf, rb) = _reserves(f, b);
    }

    function test_swapExactOutFeeOnTransferInputReverts() public {
        (MockERC20 f, uint256 rf, uint256 rb) = _seedFeeToken();
        _fundWallet(alice, f, 50e18);
        vm.startPrank(alice);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapExactOut(_path(f, b), 1e18, type(uint256).max, alice, block.timestamp);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapExactOutToInternal(_path(f, b), 1e18, type(uint256).max, block.timestamp);
        vm.stopPrank();
        (uint256 rf2, uint256 rb2) = _reserves(f, b);
        assertEq(rf2, rf);
        assertEq(rb2, rb);
    }

    /// A token that delivers more than asked (a hook-driven third-party inflow) would leave the excess stuck in the
    /// vault: the exact-output pulls revert, and the pools stay as they were.
    function test_swapExactOutOverDeliveringInputReverts() public {
        ExtraInflowToken x = new ExtraInflowToken();
        x.initialize("X", "X", 18);
        MockERC20 t = MockERC20(address(x));
        _seed(t, b, 100e18, 50e18);
        _fundWallet(alice, t, 50e18);
        x.setExtra(1);
        vm.startPrank(alice);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapExactOut(_path(t, b), 1e18, type(uint256).max, alice, block.timestamp);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.swapExactOutToInternal(_path(t, b), 1e18, type(uint256).max, block.timestamp);
        vm.stopPrank();
        (uint256 rt, uint256 rb) = _reserves(t, b);
        assertEq(rt, 100e18);
        assertEq(rb, 50e18);
        assertEq(t.balanceOf(address(vault)), 100e18);
    }

    function _armedPool() internal returns (ReentrantToken rt) {
        rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        _seed(MockERC20(address(rt)), b, 100e18, 50e18);
        _fundWallet(alice, MockERC20(address(rt)), 10e18);
    }

    function _swapExactOutAsAlice(ReentrantToken rt, bool toInternal) internal returns (uint256) {
        address[] memory p = _path(MockERC20(address(rt)), b);
        vm.prank(alice);
        if (toInternal) return vault.swapExactOutToInternal(p, 1e18, type(uint256).max, block.timestamp);
        return vault.swapExactOut(p, 1e18, type(uint256).max, alice, block.timestamp);
    }

    /// Re-entry during the late pull of both pulling variants, through every function that keeps the lock.
    function test_reentrantSwapExactOutBlocked() public {
        ReentrantToken rt = _armedPool();
        MockERC20 t = MockERC20(address(rt));
        uint256 max = type(uint256).max;
        bytes[] memory calls = new bytes[](7);
        calls[0] = abi.encodeCall(vault.swapInternal, (_path(t, b), 1, 0, block.timestamp));
        calls[1] = abi.encodeCall(vault.swapExactOutInternal, (_path(t, b), 1, max, block.timestamp));
        calls[2] = abi.encodeCall(vault.withdraw, (address(b), 1));
        calls[3] = abi.encodeCall(vault.deposit, (address(b), 1));
        calls[4] = abi.encodeCall(vault.swapExactOut, (_path(t, b), 1, max, alice, block.timestamp));
        calls[5] = abi.encodeCall(vault.swapExactOutToInternal, (_path(t, b), 1, max, block.timestamp));
        calls[6] = abi.encodeCall(vault.swapExactOutFromInternal, (_path(t, b), 1, max, alice, block.timestamp));
        uint256 snap = vm.snapshot();
        for (uint256 outer; outer < 2; outer++) {
            for (uint256 i; i < calls.length + 1; i++) {
                // the last case is an expired swapExactOutInternal: the deadline is checked before the lock
                bytes memory data =
                    i < calls.length ? calls[i] : abi.encodeCall(vault.swapExactOutInternal, (_path(t, b), 1, max, 0));
                rt.arm(address(vault), data);
                _swapExactOutAsAlice(rt, outer == 1);
                assertTrue(rt.reentered());
                assertFalse(rt.reentrySucceeded());
                bytes4 want = i < calls.length ? VaultLedger.Reentrancy.selector : HuffSwapVault.Expired.selector;
                assertEq(bytes4(rt.reentryError()), want);
                vm.revertTo(snap);
                snap = vm.snapshot();
            }
        }
    }

    /// A ledger-only function has no lock: from the token hook during the late pull it succeeds, and the vault
    /// stays solvent for every token.
    function test_exactOutLedgerOnlyDuringPullKeepsVaultSolvent() public {
        ReentrantToken rt = _armedPool();
        MockERC20 t = MockERC20(address(rt));
        // the token holds an internal balance of b, which its hook moves to bob during the pull
        deal(address(b), address(rt), 1e18);
        vm.startPrank(address(rt));
        b.approve(address(vault), 1e18);
        vault.deposit(address(b), 1e18);
        vm.stopPrank();
        rt.arm(address(vault), abi.encodeCall(vault.transfer, (bob, _id(b), 1e18)));

        uint256 amountIn = _swapExactOutAsAlice(rt, false);

        assertTrue(rt.reentered());
        assertTrue(rt.reentrySucceeded());
        assertEq(amountIn, _in(1e18, 100e18, 50e18));
        assertEq(vault.balanceOf(bob, _id(b)), 1e18);
        assertEq(vault.balanceOf(address(rt), _id(b)), 0);
        (uint256 rr, uint256 rb) = _reserves(t, b);
        assertEq(rr, 100e18 + amountIn);
        assertEq(rb, 49e18);
        assertEq(t.balanceOf(address(vault)), rr);
        assertEq(b.balanceOf(address(vault)), rb + vault.balanceOf(bob, _id(b)));
        assertEq(b.balanceOf(alice), 1e18);
    }

    function test_exactOutApproveDuringPullSucceeds() public {
        ReentrantToken rt = _armedPool();
        rt.arm(address(vault), abi.encodeCall(vault.approve, (bob, _id(b), 5)));
        _swapExactOutAsAlice(rt, false);
        assertTrue(rt.reentrySucceeded());
        assertEq(vault.allowance(address(rt), bob, _id(b)), 5);
        (uint256 rr,) = _reserves(MockERC20(address(rt)), b);
        assertEq(MockERC20(address(rt)).balanceOf(address(vault)), rr);
    }

    /// Reserves anywhere in [1001, uint112.max], either direction, amountOut from several regions around the
    /// reserve: it either matches V2 and keeps K, or reverts with the named error, never a Panic.
    function testFuzz_exactOutKeepsK(uint256 rIn, uint256 rOut, uint256 amountOut, uint256 mode, bool dir) public {
        rIn = bound(rIn, 1001, type(uint112).max);
        rOut = bound(rOut, 1001, type(uint112).max);
        mode = mode % 4;
        if (mode == 0) amountOut = bound(amountOut, 0, rOut + 2);
        else if (mode == 1) amountOut = rOut - bound(amountOut, 0, rOut < 2 ** 40 ? rOut : 2 ** 40);
        else if (mode == 2) amountOut = bound(amountOut, rOut / 2, rOut);
        (MockERC20 x, MockERC20 y) = dir ? (a, b) : (b, a);
        _seed(x, y, rIn, rOut);
        _deposit(alice, x, type(uint112).max);
        _checkOut(x, y, rIn, rOut, amountOut);
    }

    function _checkOut(MockERC20 x, MockERC20 y, uint256 rIn, uint256 rOut, uint256 amountOut) internal {
        vm.prank(alice);
        try vault.swapExactOutInternal(_path(x, y), amountOut, type(uint256).max, block.timestamp) returns (
            uint256 amountIn
        ) {
            assertEq(amountIn, _in(amountOut, rIn, rOut));
            (uint256 ra, uint256 rb) = _reserves(x, y);
            assertEq(ra, rIn + amountIn);
            assertEq(rb, rOut - amountOut);
            assertGe((ra * 1000 - amountIn * 3) * (rb * 1000), rIn * rOut * 1000 ** 2);
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(sel != 0x4e487b71, "Panic");
            if (amountOut == 0) {
                assertEq(sel, HuffSwapVault.InsufficientOutputAmount.selector);
            } else if (amountOut >= rOut) {
                assertEq(sel, HuffSwapVault.InsufficientLiquidity.selector);
            } else {
                assertEq(sel, HuffSwapVault.Overflow.selector);
                assertGt(rIn + _in(amountOut, rIn, rOut), type(uint112).max);
            }
        }
    }
}

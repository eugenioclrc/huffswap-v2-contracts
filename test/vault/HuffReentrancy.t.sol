// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {IVault} from "./IVault.sol";
import {VaultEquivalence} from "./HuffVault.t.sol";
import {FlashCallee, PushReentrantToken, ReentrantToken, ReentrantWETH, WETH9} from "./mocks.sol";
import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";

// The reference's non-view functions: the list HuffReentrancyTest walks (HuffDispatchTest checks it).
uint256 constant REENTRANCY_FUNCTIONS = 20;

/// Calls an arbitrary target from huffSwapFlashCallback and records the outcome of that call, as ReentrantToken does
/// from transferFrom; then approves amountIn of tokenIn to the vault (msg.sender), so the flash swap completes
/// whatever the call did.
contract ReentrantFlashCallee is IHuffSwapFlashCallee {
    address public target;
    bytes public data;
    address public tokenIn;
    bool public reentered;
    bool public reentrySucceeded;
    bytes public reentryError;

    function arm(address target_, bytes calldata data_, address tokenIn_) external {
        (target, data, tokenIn) = (target_, data_, tokenIn_);
    }

    function huffSwapFlashCallback(uint256 amountIn, bytes calldata) external {
        reentered = true;
        (reentrySucceeded, reentryError) = target.call(data);
        MockERC20(tokenIn).approve(msg.sender, amountIn);
    }
}

/// Every mutating function (depositETH included) except the four ledger-only ones, called from a hook while the vault is
/// mid-call, reverts with Reentrancy() on the Huff port exactly as on the reference. transfer, transferFrom,
/// approve and setOperator have no guard: from the hook they run as usual, with the same outcome on both. The hook
/// runs during a pull (ReentrantToken.transferFrom), during a push (PushReentrantToken.transfer) or in a flash
/// swap's callback (ReentrantFlashCallee), reached by the outer call of each Via. A swap the ABI decoder rejects
/// reverts with empty data even then: the decoder runs before the lock.
contract HuffReentrancyTest is VaultEquivalence {
    uint256 constant FUNCTIONS = REENTRANCY_FUNCTIONS;
    /// Functions 0..3 (transfer, transferFrom, approve, setOperator) are not guarded.
    uint256 constant LEDGER_ONLY = 4;
    /// Functions 10..18 are the nine swaps.
    uint256 constant FIRST_SWAP = 10;
    uint256 constant AFTER_LAST_SWAP = 19;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address other = makeAddr("other");

    /// The outer call and the call its hook runs in: deposit's pull, withdraw's push, the late pull of
    /// swapExactOut and swapExactOutToInternal, the push of swapExactOut and swapExactOutFromInternal, the
    /// deposit() call of depositETH to WETH, and flashSwapThenPay's callback, push and late pull.
    enum Via {
        DepositPull,
        WithdrawPush,
        ExactOutPull,
        ExactOutToInternalPull,
        ExactOutPush,
        ExactOutFromInternalPush,
        DepositETHWrap,
        FlashCallback,
        FlashPush,
        FlashPull
    }

    function setUp() public {
        _setUpVaults();
    }

    function _name(uint256 i) internal pure returns (string memory) {
        string[FUNCTIONS] memory n = [
            "transfer",
            "transferFrom",
            "approve",
            "setOperator",
            "deposit",
            "withdraw",
            "addLiquidity",
            "addLiquidityInternal",
            "removeLiquidity",
            "removeLiquidityInternal",
            "swapInternal",
            "swapExactIn",
            "swapToInternal",
            "swapFromInternal",
            "swapExactOut",
            "swapExactOutInternal",
            "swapExactOutToInternal",
            "swapExactOutFromInternal",
            "flashSwapThenPay",
            "depositETH"
        ];
        return n[i];
    }

    /// Well-formed calldata for mutating function i, so the lock is the first thing that can fail.
    function _inner(uint256 i, address t) internal view returns (bytes memory) {
        (address lo, address hi) = t < other ? (t, other) : (other, t);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (t, other);
        uint256 id = uint256(uint160(t));
        if (i == 0) return abi.encodeCall(IVault.transfer, (other, id, 1));
        if (i == 1) return abi.encodeCall(IVault.transferFrom, (alice, other, id, 1));
        if (i == 2) return abi.encodeCall(IVault.approve, (other, id, 1));
        if (i == 3) return abi.encodeCall(IVault.setOperator, (other, true));
        if (i == 4) return abi.encodeCall(IVault.deposit, (t, 1));
        if (i == 5) return abi.encodeCall(IVault.withdraw, (t, 1));
        if (i == 6) return abi.encodeCall(IVault.addLiquidity, (lo, hi, 1, 1, 0, 0, block.timestamp));
        if (i == 7) return abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 1, 1, 0, 0, block.timestamp));
        if (i == 8) return abi.encodeCall(IVault.removeLiquidity, (lo, hi, 1, 0, 0, block.timestamp));
        if (i == 9) return abi.encodeCall(IVault.removeLiquidityInternal, (lo, hi, 1, 0, 0, block.timestamp));
        if (i == 10) return abi.encodeCall(IVault.swapInternal, (path, 1, 0, block.timestamp));
        if (i == 11) return abi.encodeCall(IVault.swapExactIn, (path, 1, 0, other, block.timestamp));
        if (i == 12) return abi.encodeCall(IVault.swapToInternal, (path, 1, 0, block.timestamp));
        if (i == 13) return abi.encodeCall(IVault.swapFromInternal, (path, 1, 0, other, block.timestamp));
        uint256 max = type(uint256).max;
        if (i == 14) return abi.encodeCall(IVault.swapExactOut, (path, 1, max, other, block.timestamp));
        if (i == 15) return abi.encodeCall(IVault.swapExactOutInternal, (path, 1, max, block.timestamp));
        if (i == 16) return abi.encodeCall(IVault.swapExactOutToInternal, (path, 1, max, block.timestamp));
        if (i == 17) return abi.encodeCall(IVault.swapExactOutFromInternal, (path, 1, max, other, block.timestamp));
        if (i == 18) return abi.encodeCall(IVault.flashSwapThenPay, (path, 1, max, other, "", block.timestamp));
        return abi.encodeCall(IVault.depositETH, ());
    }

    /// Swap i (FIRST_SWAP and up) as _inner builds it, with one defect only the ABI decoder sees: in the swaps that
    /// take `to` (swapExactIn, swapFromInternal, swapExactOut, swapExactOutFromInternal, flashSwapThenPay) `to` gets
    /// bit 160, and the 4-argument ones keep only the selector and the path offset, short of their 4-word head.
    function _undecodable(uint256 i, address t) internal view returns (bytes memory data) {
        data = _inner(i, t);
        if (i == 11 || i == 13 || i == 14 || i == 17 || i == 18) {
            data[0x6f] = 0x01; // `to` is head word 3, calldata 0x64..0x83: its byte 11 holds bits 160..167
        } else {
            data = bytes.concat(bytes4(data), bytes32(uint256(0x80)));
        }
    }

    /// Runs deposit (hook on the pull) against v with reentrant call i, or with _undecodable's version of it;
    /// returns what the hook saw.
    function _viaPull(HuffSwapVault v, uint256 i, bool undecodable)
        internal
        returns (bool reentered, bool ok, bytes memory err)
    {
        ReentrantToken rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        deal(address(rt), alice, 10);
        vm.prank(alice);
        rt.approve(address(v), type(uint256).max);
        rt.arm(address(v), undecodable ? _undecodable(i, address(rt)) : _inner(i, address(rt)));
        vm.prank(alice);
        v.deposit(address(rt), 10);
        assertEq(v.balanceOf(alice, uint256(uint160(address(rt)))), 10, "outer call completed");
        return (rt.reentered(), rt.reentrySucceeded(), rt.reentryError());
    }

    /// Runs withdraw (hook on the push) against v with reentrant call i.
    function _viaPush(HuffSwapVault v, uint256 i) internal returns (bool reentered, bool ok, bytes memory err) {
        PushReentrantToken pt = new PushReentrantToken();
        pt.initialize("P", "P", 18);
        deal(address(pt), alice, 10);
        vm.startPrank(alice);
        pt.approve(address(v), type(uint256).max);
        v.deposit(address(pt), 10);
        vm.stopPrank();
        pt.arm(address(v), _inner(i, address(pt)));
        vm.prank(alice);
        v.withdraw(address(pt), 10);
        assertEq(v.balanceOf(alice, uint256(uint160(address(pt)))), 0, "outer call completed");
        return (pt.reentered(), pt.reentrySucceeded(), pt.reentryError());
    }

    /// bob's 100e18 / 100e18 pool of x and y in v; alice holds 10e18 of each in her wallet and 10e18 in v's ledger
    function _seedPool(HuffSwapVault v, MockERC20 x, MockERC20 y) internal {
        MockERC20[2] memory ts = [x, y];
        for (uint256 k; k < 2; k++) {
            deal(address(ts[k]), bob, 100e18);
            deal(address(ts[k]), alice, 20e18);
            vm.startPrank(bob);
            ts[k].approve(address(v), type(uint256).max);
            v.deposit(address(ts[k]), 100e18);
            vm.stopPrank();
            vm.startPrank(alice);
            ts[k].approve(address(v), type(uint256).max);
            v.deposit(address(ts[k]), 10e18);
            vm.stopPrank();
        }
        (address lo, address hi) = address(x) < address(y) ? (address(x), address(y)) : (address(y), address(x));
        vm.prank(bob);
        v.addLiquidityInternal(lo, hi, 100e18, 100e18, 0, 0, block.timestamp);
    }

    /// An exact-output swap of 1e18 against v whose token hook runs call i: path[0] a ReentrantToken (hook on the
    /// late pull), or the output a PushReentrantToken (hook on the push), each in a fresh pool with a plain token.
    function _viaExactOut(HuffSwapVault v, uint256 i, Via via)
        internal
        returns (bool reentered, bool ok, bytes memory err)
    {
        bool onPull = via == Via.ExactOutPull || via == Via.ExactOutToInternalPull;
        (MockERC20 hooked, MockERC20 plain) = _hookedPool(v, i, onPull);
        address[] memory path = new address[](2);
        (path[0], path[1]) = onPull ? (address(hooked), address(plain)) : (address(plain), address(hooked));
        uint256 max = type(uint256).max;
        uint256 amountIn;
        vm.prank(alice);
        if (via == Via.ExactOutToInternalPull) {
            amountIn = v.swapExactOutToInternal(path, 1e18, max, block.timestamp);
        } else if (via == Via.ExactOutFromInternalPush) {
            amountIn = v.swapExactOutFromInternal(path, 1e18, max, alice, block.timestamp);
        } else {
            amountIn = v.swapExactOut(path, 1e18, max, alice, block.timestamp);
        }
        assertGt(amountIn, 1e18, "outer call completed");
        return _hookOutcome(hooked, onPull);
    }

    /// A fresh pool in v of a hooked token and a plain one, the hook armed with call i once the pool is seeded: a
    /// ReentrantToken (hook on a pull) if onPull, else a PushReentrantToken (hook on a push).
    function _hookedPool(HuffSwapVault v, uint256 i, bool onPull) internal returns (MockERC20 hooked, MockERC20 plain) {
        hooked = onPull ? MockERC20(address(new ReentrantToken())) : MockERC20(address(new PushReentrantToken()));
        hooked.initialize("H", "H", 18);
        plain = new MockERC20();
        plain.initialize("T", "T", 18);
        _seedPool(v, hooked, plain);
        if (onPull) ReentrantToken(address(hooked)).arm(address(v), _inner(i, address(hooked)));
        else PushReentrantToken(address(hooked)).arm(address(v), _inner(i, address(hooked)));
    }

    /// What the hook of _hookedPool's token saw.
    function _hookOutcome(MockERC20 hooked, bool onPull) internal view returns (bool, bool, bytes memory) {
        if (onPull) {
            ReentrantToken r = ReentrantToken(address(hooked));
            return (r.reentered(), r.reentrySucceeded(), r.reentryError());
        }
        PushReentrantToken p = PushReentrantToken(address(hooked));
        return (p.reentered(), p.reentrySucceeded(), p.reentryError());
    }

    /// A flash swap of 1e18 against v from a FlashCallee paying by approval, whose token hook runs call i: path[0] a
    /// ReentrantToken (hook on the late pull, after the callback), or the output a PushReentrantToken (hook on the
    /// push, before the callback).
    function _viaFlashToken(HuffSwapVault v, uint256 i, Via via)
        internal
        returns (bool reentered, bool ok, bytes memory err)
    {
        bool onPull = via == Via.FlashPull;
        (MockERC20 hooked, MockERC20 plain) = _hookedPool(v, i, onPull);
        address[] memory path = new address[](2);
        (path[0], path[1]) = onPull ? (address(hooked), address(plain)) : (address(plain), address(hooked));
        FlashCallee k = new FlashCallee(address(v));
        k.arm(FlashCallee.Mode.Approve, "");
        deal(path[0], address(k), 10e18);
        assertGt(k.run(path, 1e18, type(uint256).max, alice, ""), 1e18, "outer call completed");
        return _hookOutcome(hooked, onPull);
    }

    /// A flash swap of 1e18 against v, in a fresh pool of plain tokens, from a ReentrantFlashCallee whose callback
    /// runs call i.
    function _viaFlashCallback(HuffSwapVault v, uint256 i)
        internal
        returns (bool reentered, bool ok, bytes memory err)
    {
        MockERC20 x = new MockERC20();
        x.initialize("X", "X", 18);
        MockERC20 y = new MockERC20();
        y.initialize("Y", "Y", 18);
        _seedPool(v, x, y);
        ReentrantFlashCallee k = new ReentrantFlashCallee();
        k.arm(address(v), _inner(i, address(x)), address(x));
        deal(address(x), address(k), 10e18);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (address(x), address(y));
        vm.prank(address(k));
        uint256 amountIn = v.flashSwapThenPay(path, 1e18, type(uint256).max, alice, "", block.timestamp);
        assertGt(amountIn, 1e18, "outer call completed");
        return (k.reentered(), k.reentrySucceeded(), k.reentryError());
    }

    /// depositETH against v with the WETH at WETH9 replaced by one whose deposit() runs call i.
    function _viaDepositETH(HuffSwapVault v, uint256 i) internal returns (bool reentered, bool ok, bytes memory err) {
        vm.etch(WETH9, address(new ReentrantWETH()).code);
        ReentrantWETH weth = ReentrantWETH(payable(WETH9));
        weth.arm(address(v), _inner(i, WETH9));
        uint256 before = v.balanceOf(alice, uint256(uint160(WETH9)));
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        assertEq(v.depositETH{value: 1 ether}(), 1 ether, "outer call completed");
        assertEq(v.balanceOf(alice, uint256(uint160(WETH9))), before + 1 ether, "outer call credited");
        return (weth.reentered(), weth.reentrySucceeded(), weth.reentryError());
    }

    function _via(Via via, HuffSwapVault v, uint256 i) internal returns (bool, bool, bytes memory) {
        if (via == Via.DepositPull) return _viaPull(v, i, false);
        if (via == Via.DepositETHWrap) return _viaDepositETH(v, i);
        if (via == Via.WithdrawPush) return _viaPush(v, i);
        if (via == Via.FlashCallback) return _viaFlashCallback(v, i);
        if (via == Via.FlashPush || via == Via.FlashPull) return _viaFlashToken(v, i, via);
        return _viaExactOut(v, i, via);
    }

    function _viaName(Via via) internal pure returns (string memory) {
        string[10] memory n = [
            "deposit's pull",
            "withdraw's push",
            "swapExactOut's pull",
            "swapExactOutToInternal's pull",
            "swapExactOut's push",
            "swapExactOutFromInternal's push",
            "depositETH's WETH call",
            "flashSwapThenPay's callback",
            "flashSwapThenPay's push",
            "flashSwapThenPay's pull"
        ];
        return n[uint256(via)];
    }

    function _check(Via via, uint256 i) internal {
        (bool rS, bool okS, bytes memory eS) = _via(via, sol, i);
        (bool rH, bool okH, bytes memory eH) = _via(via, huff, i);
        string memory tag = string.concat(_name(i), " via ", _viaName(via));
        assertTrue(rS && rH, string.concat(tag, ": hook ran"));
        if (i < LEDGER_ONLY) {
            assertEq(okH, okS, string.concat(tag, ": success differs"));
            assertEq(eH, eS, string.concat(tag, ": revert data differs"));
            assertNotEq(bytes4(eS), VaultLedger.Reentrancy.selector, string.concat(tag, ": still guarded"));
            return;
        }
        assertFalse(okS, string.concat(tag, ": reference allowed reentry"));
        assertFalse(okH, string.concat(tag, ": huff allowed reentry"));
        assertEq(eH, eS, string.concat(tag, ": revert data differs"));
        assertEq(bytes4(eH), VaultLedger.Reentrancy.selector, string.concat(tag, ": not Reentrancy()"));
    }

    function test_guardedFunctionsBlockedDuringPull() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.DepositPull, i);
        }
    }

    function test_guardedFunctionsBlockedDuringPush() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.WithdrawPush, i);
        }
    }

    /// The decoder runs before nonReentrant: each swap, called from deposit's pull hook with calldata the decoder
    /// rejects, reverts with empty data on both vaults, not Reentrancy().
    function test_decoderBeforeLock() public {
        for (uint256 i = FIRST_SWAP; i < AFTER_LAST_SWAP; i++) {
            (bool rS, bool okS, bytes memory eS) = _viaPull(sol, i, true);
            (bool rH, bool okH, bytes memory eH) = _viaPull(huff, i, true);
            string memory tag = string.concat(_name(i), " undecodable, via deposit's pull");
            assertTrue(rS && rH, string.concat(tag, ": hook ran"));
            assertFalse(okS, string.concat(tag, ": reference decoded it"));
            assertFalse(okH, string.concat(tag, ": huff decoded it"));
            assertEq(eS.length, 0, string.concat(tag, ": reference revert not empty"));
            assertEq(eH, eS, string.concat(tag, ": revert data differs"));
        }
    }

    /// The exact-output swaps as the outer call: the hook runs in their late pull.
    function test_guardedFunctionsBlockedDuringExactOutPull() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.ExactOutPull, i);
            _check(Via.ExactOutToInternalPull, i);
        }
    }

    /// The exact-output swaps as the outer call: the hook runs in their push of the output.
    function test_guardedFunctionsBlockedDuringExactOutPush() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.ExactOutPush, i);
            _check(Via.ExactOutFromInternalPush, i);
        }
    }

    /// depositETH as the outer call: the hook runs in the WETH.deposit() call, with the lock held.
    function test_guardedFunctionsBlockedDuringTheWETHCall() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.DepositETHWrap, i);
        }
    }

    /// flashSwapThenPay as the outer call: its caller runs the call from the callback, with the lock held.
    function test_guardedFunctionsBlockedDuringFlashCallback() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.FlashCallback, i);
        }
    }

    /// flashSwapThenPay as the outer call: the hook runs in its push of the output and in its late pull.
    function test_guardedFunctionsBlockedDuringFlashPushAndPull() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _check(Via.FlashPush, i);
            _check(Via.FlashPull, i);
        }
    }

    /// addLiquidity (wallet) as the outer call, reentered by deposit.
    function test_outerWalletLiquidityAndSwapBlockReentry() public {
        for (uint256 k; k < 2; k++) {
            HuffSwapVault v = k == 0 ? sol : huff;
            ReentrantToken rt = new ReentrantToken();
            rt.initialize("R", "R", 18);
            MockERC20 plain = new MockERC20();
            plain.initialize("T", "T", 18);
            deal(address(rt), alice, 1000e18);
            deal(address(plain), alice, 1000e18);
            vm.startPrank(alice);
            rt.approve(address(v), type(uint256).max);
            plain.approve(address(v), type(uint256).max);
            vm.stopPrank();
            (address lo, address hi) = address(rt) < address(plain) ? (address(rt), address(plain)) : (address(plain), address(rt));
            rt.arm(address(v), abi.encodeCall(IVault.deposit, (address(rt), 1)));
            vm.prank(alice);
            v.addLiquidity(lo, hi, 100e18, 100e18, 0, 0, block.timestamp);
            assertTrue(rt.reentered());
            assertFalse(rt.reentrySucceeded());
            assertEq(bytes4(rt.reentryError()), VaultLedger.Reentrancy.selector);
        }
    }
}

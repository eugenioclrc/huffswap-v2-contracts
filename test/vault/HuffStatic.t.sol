// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {IVault} from "./IVault.sol";
import {VaultEquivalence} from "./HuffVault.t.sol";
import {FlashCallee} from "./mocks.sol";

/// transferFrom that makes a STATICCALL into the vault from inside the vault's pull, so the vault is locked
/// and the call is made in a static frame at once.
contract StaticReentrantToken is MockERC20 {
    address public target;
    bytes public data;
    bool public reentered;
    bool public reentrySucceeded;
    bytes public reentryError;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (target != address(0) && !reentered) {
            reentered = true;
            (reentrySucceeded, reentryError) = target.staticcall{gas: 1_000_000}(data);
        }
        return super.transferFrom(from, to, amount);
    }
}

// The reference's non-view functions: the list HuffStaticTest walks (HuffDispatchTest checks it).
uint256 constant STATIC_FUNCTIONS = 20;

/// The reference's nonReentrant always writes the transient lock (TSTORE) right after reading it, and TSTORE in
/// a STATICCALL frame is an exceptional halt: empty returndata, all forwarded gas consumed. The Huff port has to
/// halt at the same point for every mutating function, including the ones that make no external call.
contract HuffStaticTest is VaultEquivalence {
    uint256 constant FUNCTIONS = STATIC_FUNCTIONS;
    uint256 constant FIRST_EXACT_OUT = 14;
    uint256 constant AFTER_LAST_EXACT_OUT = 19;
    /// Functions 6..18 take a deadline, checked before the lock (the ensure modifier): with bad args (deadline 0)
    /// they revert Expired() before reaching the TSTORE.
    uint256 constant FIRST_DEADLINE = 6;
    uint256 constant AFTER_LAST_DEADLINE = 19;
    /// flashSwapThenPay calls its caller back: sent from `flasher`, which pays.
    uint256 constant FLASH = 18;
    /// Functions 0..3 (transfer, transferFrom, approve, setOperator) have no lock, so no TSTORE: in a static
    /// frame they halt at their SSTORE or LOG, and a check that fails before it reverts with its custom error.
    uint256 constant LEDGER_ONLY = 4;
    uint256 constant STATIC_GAS = 1_000_000;
    address alice = makeAddr("alice");
    address other = makeAddr("other");
    MockERC20 t0;
    MockERC20 t1;
    address lo;
    address hi;
    FlashCallee flasher;

    function setUp() public {
        _setUpVaults();
        t0 = new MockERC20();
        t0.initialize("A", "A", 18);
        t1 = new MockERC20();
        t1.initialize("B", "B", 18);
        (lo, hi) = address(t0) < address(t1) ? (address(t0), address(t1)) : (address(t1), address(t0));
        for (uint256 k; k < 2; k++) {
            HuffSwapVault v = k == 0 ? sol : huff;
            deal(lo, address(this), 1000e18);
            deal(hi, address(this), 1000e18);
            MockERC20(lo).approve(address(v), type(uint256).max);
            MockERC20(hi).approve(address(v), type(uint256).max);
            v.deposit(lo, 500e18);
            v.deposit(hi, 500e18);
            v.addLiquidityInternal(lo, hi, 100e18, 100e18, 0, 0, block.timestamp);
        }
        // pays by approval in the callback of either vault; its own vault is used by run() alone, not called here
        flasher = new FlashCallee(address(sol));
        flasher.arm(FlashCallee.Mode.Approve, "");
        flasher.setTokens(lo, hi, other);
        deal(lo, address(flasher), 10e18);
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

    /// Calldata for mutating function i from _caller(i): `good` would succeed outside a static frame (depositETH: no
    /// value, so InsufficientInputAmount()), the other one reverts with a custom error (or, for approve and
    /// setOperator, with the decoder's empty revert).
    function _calldata(uint256 i, bool good) internal view returns (bytes memory) {
        uint256 id = uint256(uint160(lo));
        uint256 ts = good ? block.timestamp : 0;
        address[] memory path = new address[](2);
        (path[0], path[1]) = (lo, hi);
        if (i == 0) return abi.encodeCall(IVault.transfer, (good ? other : address(0), id, 1e18));
        if (i == 1) return abi.encodeCall(IVault.transferFrom, (good ? address(this) : alice, other, id, 1e18));
        if (i == 2) {
            return good
                ? abi.encodeCall(IVault.approve, (other, id, 1e18))
                : abi.encodePacked(IVault.approve.selector, uint256(1) << 160, id, uint256(1));
        }
        if (i == 3) {
            return good
                ? abi.encodeCall(IVault.setOperator, (other, true))
                : abi.encodePacked(IVault.setOperator.selector, uint256(uint160(other)), uint256(2));
        }
        if (i == 4) return abi.encodeCall(IVault.deposit, (good ? lo : address(0), 1e18));
        if (i == 5) return abi.encodeCall(IVault.withdraw, (lo, good ? 1e18 : type(uint256).max));
        if (i == 6) return abi.encodeCall(IVault.addLiquidity, (lo, hi, 1e18, 1e18, 0, 0, ts));
        if (i == 7) return abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 1e18, 1e18, 0, 0, ts));
        if (i == 8) return abi.encodeCall(IVault.removeLiquidity, (lo, hi, 1e18, 0, 0, ts));
        if (i == 9) return abi.encodeCall(IVault.removeLiquidityInternal, (lo, hi, 1e18, 0, 0, ts));
        if (i == 10) return abi.encodeCall(IVault.swapInternal, (path, 1e18, 0, ts));
        if (i == 11) return abi.encodeCall(IVault.swapExactIn, (path, 1e18, 0, other, ts));
        if (i == 12) return abi.encodeCall(IVault.swapToInternal, (path, 1e18, 0, ts));
        if (i == 13) return abi.encodeCall(IVault.swapFromInternal, (path, 1e18, 0, other, ts));
        uint256 max = type(uint256).max;
        if (i == 14) return abi.encodeCall(IVault.swapExactOut, (path, 1e18, max, other, ts));
        if (i == 15) return abi.encodeCall(IVault.swapExactOutInternal, (path, 1e18, max, ts));
        if (i == 16) return abi.encodeCall(IVault.swapExactOutToInternal, (path, 1e18, max, ts));
        if (i == 17) return abi.encodeCall(IVault.swapExactOutFromInternal, (path, 1e18, max, other, ts));
        if (i == FLASH) return abi.encodeCall(IVault.flashSwapThenPay, (path, 1e18, max, other, "", ts));
        // a static call cannot carry value: the lock's TSTORE halts first, as for every guarded function
        return abi.encodeCall(IVault.depositETH, ());
    }

    function _caller(uint256 i) internal view returns (address) {
        return i == FLASH ? address(flasher) : address(this);
    }

    function _static(HuffSwapVault v, address from, bytes memory data) internal returns (bool ok, bytes memory ret) {
        vm.prank(from);
        return address(v).staticcall{gas: STATIC_GAS}(data);
    }

    /// The calls below run with the lock clear, in a static frame.
    function _checkStatic(uint256 i, bool good) internal {
        bytes memory data = _calldata(i, good);
        (bool okS, bytes memory retS) = _static(sol, _caller(i), data);
        (bool okH, bytes memory retH) = _static(huff, _caller(i), data);
        string memory tag = string.concat(_name(i), good ? " (good args)" : " (bad args)");
        assertEq(okH, okS, string.concat(tag, ": success differs"));
        assertEq(retH, retS, string.concat(tag, ": returndata differs"));
        assertFalse(okS, string.concat(tag, ": reference did not halt"));
        if (i < LEDGER_ONLY && !good) return; // InvalidReceiver(), InsufficientPermission() or the decoder's revert
        if (!good && i >= FIRST_DEADLINE && i < AFTER_LAST_DEADLINE) {
            assertEq(
                retS, abi.encodeWithSelector(HuffSwapVault.Expired.selector), string.concat(tag, ": not Expired()")
            );
            return;
        }
        assertEq(retS.length, 0, string.concat(tag, ": reference returned data"));
    }

    function test_staticcallHaltsLikeTheReference_goodArgs() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _checkStatic(i, true);
        }
    }

    function test_staticcallHaltsLikeTheReference_badArgs() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            _checkStatic(i, false);
        }
    }

    /// The same calls outside a static frame still work: the lock write must not break the normal path.
    function test_sameCallsOutsideStaticFrameStillMatch() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            bytes memory ret = _same(_caller(i), _calldata(i, true));
            // the exact-output swaps' good calls succeed here, so their halt above is not an earlier failure
            if (i >= FIRST_EXACT_OUT && i < AFTER_LAST_EXACT_OUT) assertEq(ret.length, 32, string.concat(_name(i), ": good args did not succeed"));
            _same(_caller(i), _calldata(i, false));
        }
    }

    /// Lock held (inside a token hook of deposit) and the hook calls in a static frame: the guarded functions
    /// revert Reentrancy() before reaching the TSTORE, not with a halt. The ledger-only ones are not guarded and
    /// fail the same way on both (the hook, as msg.sender, has no balance or permission, or the SSTORE halts).
    function _viaPull(HuffSwapVault v, uint256 i, bool good)
        internal
        returns (bool reentered, bool ok, bytes memory err)
    {
        StaticReentrantToken rt = new StaticReentrantToken();
        rt.initialize("R", "R", 18);
        deal(address(rt), address(this), 10);
        rt.approve(address(v), type(uint256).max);
        rt.arm(address(v), _calldata(i, good));
        v.deposit(address(rt), 10);
        return (rt.reentered(), rt.reentrySucceeded(), rt.reentryError());
    }

    function test_staticcallFromHookWhileLocked() public {
        for (uint256 i; i < FUNCTIONS; i++) {
            (bool rS, bool okS, bytes memory eS) = _viaPull(sol, i, true);
            (bool rH, bool okH, bytes memory eH) = _viaPull(huff, i, true);
            string memory tag = _name(i);
            assertTrue(rS && rH, string.concat(tag, ": hook ran"));
            assertFalse(okS, string.concat(tag, ": reference succeeded in a static frame"));
            assertFalse(okH, string.concat(tag, ": huff succeeded in a static frame"));
            assertEq(eH, eS, string.concat(tag, ": revert data differs"));
            if (i < LEDGER_ONLY) {
                assertNotEq(bytes4(eH), VaultLedger.Reentrancy.selector, string.concat(tag, ": still guarded"));
            } else {
                assertEq(bytes4(eH), VaultLedger.Reentrancy.selector, string.concat(tag, ": not Reentrancy()"));
            }
        }
    }

    /// Lock held and the call expired: the deadline is checked before the lock, so Expired(), not Reentrancy().
    function test_expiredFromHookWhileLocked() public {
        for (uint256 i = FIRST_DEADLINE; i < AFTER_LAST_DEADLINE; i++) {
            (, bool okS, bytes memory eS) = _viaPull(sol, i, false);
            (, bool okH, bytes memory eH) = _viaPull(huff, i, false);
            string memory tag = _name(i);
            assertFalse(okS || okH, string.concat(tag, ": succeeded"));
            assertEq(eH, eS, string.concat(tag, ": revert data differs"));
            assertEq(eS, abi.encodeWithSelector(HuffSwapVault.Expired.selector), string.concat(tag, ": not Expired()"));
        }
    }

    /// Valid deadline and a check after the lock that fails (unsorted tokens, a one-element path): the lock's
    /// TSTORE comes first, so in a static frame both vaults halt with no data; outside one, both revert with
    /// that check's error.
    function test_staticcallHaltsBeforeTheChecksAfterTheLock() public {
        address[] memory one = new address[](1);
        one[0] = lo;
        uint256 ts = block.timestamp;
        uint256 max = type(uint256).max;
        bytes[] memory c = new bytes[](13);
        c[0] = abi.encodeCall(IVault.addLiquidity, (hi, lo, 1e18, 1e18, 0, 0, ts));
        c[1] = abi.encodeCall(IVault.addLiquidityInternal, (hi, lo, 1e18, 1e18, 0, 0, ts));
        c[2] = abi.encodeCall(IVault.removeLiquidity, (hi, lo, 1e18, 0, 0, ts));
        c[3] = abi.encodeCall(IVault.removeLiquidityInternal, (hi, lo, 1e18, 0, 0, ts));
        c[4] = abi.encodeCall(IVault.swapInternal, (one, 1e18, 0, ts));
        c[5] = abi.encodeCall(IVault.swapExactIn, (one, 1e18, 0, other, ts));
        c[6] = abi.encodeCall(IVault.swapToInternal, (one, 1e18, 0, ts));
        c[7] = abi.encodeCall(IVault.swapFromInternal, (one, 1e18, 0, other, ts));
        c[8] = abi.encodeCall(IVault.swapExactOut, (one, 1e18, max, other, ts));
        c[9] = abi.encodeCall(IVault.swapExactOutInternal, (one, 1e18, max, ts));
        c[10] = abi.encodeCall(IVault.swapExactOutToInternal, (one, 1e18, max, ts));
        c[11] = abi.encodeCall(IVault.swapExactOutFromInternal, (one, 1e18, max, other, ts));
        c[12] = abi.encodeCall(IVault.flashSwapThenPay, (one, 1e18, max, other, "", ts));
        for (uint256 i; i < c.length; i++) {
            string memory tag = _name(i + FIRST_DEADLINE);
            (bool okS, bytes memory retS) = _static(sol, address(this), c[i]);
            (bool okH, bytes memory retH) = _static(huff, address(this), c[i]);
            assertFalse(okS || okH, string.concat(tag, ": did not halt"));
            assertEq(retS.length + retH.length, 0, string.concat(tag, ": returned data in a static frame"));
            bytes4 want = i < 4 ? HuffSwapVault.UnsortedTokens.selector : HuffSwapVault.InvalidPath.selector;
            assertEq(bytes4(_same(address(this), c[i])), want, string.concat(tag, ": wrong error outside"));
        }
    }
}

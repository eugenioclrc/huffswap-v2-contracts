// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {VaultLedger} from "src/vault/VaultLedger.sol";
import {IVault} from "./IVault.sol";
import {VaultEquivalence} from "./HuffVault.t.sol";
import {RevertingWETH} from "./Ledger.t.sol";
import {ReentrantWETH, WETH9} from "./mocks.sol";

/// Calls depositETH twice inside one external call, so both run in the same transaction.
contract ETHDoubleCaller {
    function depositETHTwice(HuffSwapVault v) external payable {
        v.depositETH{value: msg.value / 2}();
        v.depositETH{value: msg.value - msg.value / 2}();
    }
}

/// depositETH() and WETH() on both implementations: same return or revert data, same logs, same ledger afterwards.
/// WETH is the one at WETH9 for both (the reference gets it as a constructor argument, the port as a constant).
contract HuffDepositETHTest is VaultEquivalence {
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 wethId = uint256(uint160(WETH9));

    function setUp() public {
        _setUpVaults();
    }

    function _depositETH(address who, uint256 value) internal returns (bytes memory) {
        return _sameValue(who, value, abi.encodeCall(IVault.depositETH, ()));
    }

    function test_creditsAndLogsMatch() public {
        uint256[6] memory values = [uint256(1), 2, 1 ether, 1e30, type(uint112).max, type(uint128).max];
        uint256 total;
        for (uint256 i; i < values.length; i++) {
            assertEq(abi.decode(_depositETH(alice, values[i]), (uint256)), values[i]);
            total += values[i];
            assertEq(huff.balanceOf(alice, wethId), total);
            assertEq(sol.balanceOf(alice, wethId), total);
        }
        assertEq(MockERC20(WETH9).balanceOf(address(huff)), total);
        assertEq(MockERC20(WETH9).balanceOf(address(sol)), total);
        assertEq(address(huff).balance, 0);
        assertEq(address(sol).balance, 0);
        // another caller starts from zero
        _depositETH(bob, 7);
        assertEq(huff.balanceOf(bob, wethId), 7);
        assertEq(huff.totalSupply(wethId), 0);
    }

    function test_zeroValueReverts() public {
        bytes memory ret = _depositETH(alice, 0);
        assertEq(bytes4(ret), VaultLedger.InsufficientInputAmount.selector);
        assertEq(ret.length, 4);
    }

    /// Trailing calldata is ignored, as the reference's decoder ignores it.
    function test_trailingCalldataIgnored() public {
        bytes memory ret = _sameValue(alice, 3, abi.encodePacked(IVault.depositETH.selector, hex"deadbeef", new bytes(40)));
        assertEq(abi.decode(ret, (uint256)), 3);
    }

    /// A WETH with no code: empty revert, nothing credited.
    function test_wethWithoutCodeRevertsEmpty() public {
        vm.etch(WETH9, "");
        bytes memory ret = _depositETH(alice, 1 ether);
        assertEq(ret.length, 0);
        assertEq(huff.balanceOf(alice, wethId), 0);
    }

    /// Order of the checks: no value wins over a WETH without code.
    function test_zeroValueBeforeMissingWETHCode() public {
        vm.etch(WETH9, "");
        bytes memory ret = _depositETH(alice, 0);
        assertEq(ret, abi.encodeWithSelector(VaultLedger.InsufficientInputAmount.selector));
    }

    /// The credit is checked: a balance at uint256 max plus 1 wei is Panic(0x11), same data and logs on both.
    function test_creditOverflowPanics() public {
        vm.etch(WETH9, address(new ReentrantWETH()).code); // unarmed: takes the ETH, mints nothing
        for (uint256 k; k < 2; k++) {
            HuffSwapVault v = k == 0 ? sol : huff;
            (bool ok,,) = _callValue(v, alice, type(uint256).max, abi.encodeCall(IVault.depositETH, ()));
            assertTrue(ok, "max deposit");
            vm.deal(WETH9, 0);
        }
        (bool okS, bytes memory retS, Vm.Log[] memory logsS) = _callValue(sol, alice, 1, abi.encodeCall(IVault.depositETH, ()));
        vm.deal(WETH9, 0);
        (bool okH, bytes memory retH, Vm.Log[] memory logsH) = _callValue(huff, alice, 1, abi.encodeCall(IVault.depositETH, ()));
        _assertSame(okS, retS, logsS, okH, retH, logsH);
        assertFalse(okS);
        assertEq(retS, abi.encodeWithSignature("Panic(uint256)", 0x11));
    }

    /// depositETH releases the lock: two calls in one frame both succeed, on both vaults.
    function test_lockReleasedAfterDepositETH() public {
        ETHDoubleCaller dc = new ETHDoubleCaller();
        dc.depositETHTwice{value: 2}(sol);
        dc.depositETHTwice{value: 2}(huff);
        assertEq(sol.balanceOf(address(dc), wethId), 2);
        assertEq(huff.balanceOf(address(dc), wethId), 2);
    }

    /// A WETH that reverts: its revert data comes through whole.
    function test_wethRevertDataBubbles() public {
        vm.etch(WETH9, address(new RevertingWETH()).code);
        bytes memory ret = _depositETH(alice, 1 ether);
        assertEq(ret, abi.encodeWithSelector(RevertingWETH.Nope.selector, 42, hex"deadbeef"));
        assertEq(huff.balanceOf(alice, wethId), 0);
        assertEq(address(huff).balance, 0);
    }

    function test_WETHView() public {
        assertEq(abi.decode(_same(alice, abi.encodeCall(IVault.WETH, ())), (address)), WETH9);
        assertEq(huff.WETH(), WETH9);
        // trailing calldata is ignored here too
        _same(alice, abi.encodePacked(IVault.WETH.selector, hex"01"));
    }

    /// depositETH credits WETH balances that the other functions then use like any token's.
    function test_depositedWETHMovesAndWithdraws() public {
        _depositETH(alice, 5 ether);
        _same(alice, abi.encodeCall(IVault.transfer, (bob, wethId, 2 ether)));
        _same(alice, abi.encodeCall(IVault.withdraw, (WETH9, 1 ether)));
        _same(bob, abi.encodeCall(IVault.withdraw, (WETH9, 3 ether))); // InsufficientBalance
        assertEq(huff.balanceOf(alice, wethId), 2 ether);
        assertEq(huff.balanceOf(bob, wethId), 2 ether);
        assertEq(MockERC20(WETH9).balanceOf(alice), 2 ether); // 1 ether back from each vault
    }

    // ---- WETH that calls back into the vault while it deposits (the lock is held)

    /// The hook runs as WETH, once, inside deposit(); returns what it saw.
    function _hooked(HuffSwapVault v, address who, uint256 value, bytes memory hook)
        internal
        returns (bool ok, bytes memory ret, bool hookOk, bytes memory hookErr)
    {
        vm.etch(WETH9, address(new ReentrantWETH()).code);
        ReentrantWETH(payable(WETH9)).arm(address(v), hook);
        vm.deal(who, value);
        vm.prank(who);
        (ok, ret) = address(v).call{value: value}(abi.encodeCall(IVault.depositETH, ()));
        require(ReentrantWETH(payable(WETH9)).reentered(), "hook did not run");
        return (ok, ret, ReentrantWETH(payable(WETH9)).reentrySucceeded(), ReentrantWETH(payable(WETH9)).reentryError());
    }

    /// Reentering a guarded function from WETH.deposit() reverts Reentrancy() on both and the deposit completes.
    function test_guardedFunctionsBlockedDuringTheWETHCall() public {
        bytes[3] memory hooks = [
            abi.encodeCall(IVault.deposit, (WETH9, 1)),
            abi.encodeCall(IVault.depositETH, ()),
            abi.encodeCall(IVault.withdraw, (WETH9, 0))
        ];
        for (uint256 i; i < hooks.length; i++) {
            (bool okS, bytes memory retS, bool hS, bytes memory eS) = _hooked(sol, alice, 1 ether, hooks[i]);
            (bool okH, bytes memory retH, bool hH, bytes memory eH) = _hooked(huff, alice, 1 ether, hooks[i]);
            assertTrue(okS && okH, "outer deposit completed");
            assertEq(retH, retS);
            assertFalse(hS || hH, "reentry allowed");
            assertEq(bytes4(eS), VaultLedger.Reentrancy.selector);
            assertEq(eH, eS);
        }
        assertEq(huff.balanceOf(alice, wethId), sol.balanceOf(alice, wethId));
    }

    /// The hook, an operator of alice, moves alice's whole WETH balance away in the middle of her deposit
    /// (transferFrom is ledger-only: no lock). The credit lands on what is there after the call, not on a
    /// balance read before it, so both vaults end with the value alone for alice and the rest with bob.
    function test_ledgerOnlyHookDuringTheWETHCallIsNotOverwritten() public {
        for (uint256 k; k < 2; k++) {
            HuffSwapVault v = k == 0 ? sol : huff;
            vm.etch(WETH9, address(new ReentrantWETH()).code);
            vm.deal(alice, 5 ether);
            vm.prank(alice);
            v.depositETH{value: 5 ether}();
            vm.prank(alice);
            v.setOperator(WETH9, true);
            bytes memory hook = abi.encodeCall(IVault.transferFrom, (alice, bob, wethId, 5 ether));
            (bool ok,, bool hookOk, bytes memory hookErr) = _hooked(v, alice, 1 ether, hook);
            assertTrue(ok, "outer deposit completed");
            assertTrue(hookOk, string(hookErr));
            assertEq(v.balanceOf(alice, wethId), 1 ether, "alice");
            assertEq(v.balanceOf(bob, wethId), 5 ether, "bob");
        }
    }
}

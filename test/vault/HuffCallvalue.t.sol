// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {WETH9} from "./mocks.sol";
import {IVault} from "./IVault.sol";
import {VaultEquivalence} from "./HuffVault.t.sol";

// Every function of the reference: the selectors HuffCallvalueTest sends value with (HuffDispatchTest checks it).
uint256 constant CALLVALUE_SELECTORS = 30;

/// Of the reference's 30 functions only depositETH is payable: the reference reverts with empty data when ETH is
/// attached to any of the other 29 selectors (or to empty calldata). The Huff dispatcher folds `callvalue` into
/// the selector check of each jump table target but depositETH's (and of swapInternal, which is checked before
/// the table), so a target that dropped it would accept ETH silently. This sends value with all 29 selectors,
/// once with zero-padded arguments and once with a realistic set, and checks that depositETH takes it.
contract HuffCallvalueTest is VaultEquivalence {
    uint256 constant SELECTORS = CALLVALUE_SELECTORS;
    /// the last selector, depositETH, is the only one that takes value
    uint256 constant DEPOSIT_ETH = 29;
    uint256 constant LARGE_VALUE = 1e30;
    address alice = makeAddr("alice");
    address other = makeAddr("other");
    address lo;
    address hi;

    function setUp() public {
        _setUpVaults();
        MockERC20 a = new MockERC20();
        MockERC20 b = new MockERC20();
        a.initialize("A", "A", 18);
        b.initialize("B", "B", 18);
        (lo, hi) = address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));
    }

    function _name(uint256 i) internal pure returns (string memory) {
        string[SELECTORS] memory n = [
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
            "balanceOf",
            "allowance",
            "isOperator",
            "totalSupply",
            "pools",
            "oracles",
            "poolId",
            "supportsInterface",
            "MINIMUM_LIQUIDITY",
            "WETH",
            "flashSwapThenPay",
            "depositETH"
        ];
        return n[i];
    }

    function _selector(uint256 i) internal pure returns (bytes4) {
        if (i == 0) return IVault.transfer.selector;
        if (i == 1) return IVault.transferFrom.selector;
        if (i == 2) return IVault.approve.selector;
        if (i == 3) return IVault.setOperator.selector;
        if (i == 4) return IVault.deposit.selector;
        if (i == 5) return IVault.withdraw.selector;
        if (i == 6) return IVault.addLiquidity.selector;
        if (i == 7) return IVault.addLiquidityInternal.selector;
        if (i == 8) return IVault.removeLiquidity.selector;
        if (i == 9) return IVault.removeLiquidityInternal.selector;
        if (i == 10) return IVault.swapInternal.selector;
        if (i == 11) return IVault.swapExactIn.selector;
        if (i == 12) return IVault.swapToInternal.selector;
        if (i == 13) return IVault.swapFromInternal.selector;
        if (i == 14) return IVault.swapExactOut.selector;
        if (i == 15) return IVault.swapExactOutInternal.selector;
        if (i == 16) return IVault.swapExactOutToInternal.selector;
        if (i == 17) return IVault.swapExactOutFromInternal.selector;
        if (i == 18) return IVault.balanceOf.selector;
        if (i == 19) return IVault.allowance.selector;
        if (i == 20) return IVault.isOperator.selector;
        if (i == 21) return IVault.totalSupply.selector;
        if (i == 22) return IVault.pools.selector;
        if (i == 23) return IVault.oracles.selector;
        if (i == 24) return IVault.poolId.selector;
        if (i == 25) return IVault.supportsInterface.selector;
        if (i == 26) return IVault.MINIMUM_LIQUIDITY.selector;
        if (i == 27) return IVault.WETH.selector;
        if (i == 28) return IVault.flashSwapThenPay.selector;
        return IVault.depositETH.selector;
    }

    /// Well-formed arguments: without the value, most of these would run to completion or fail on state.
    function _realistic(uint256 i) internal view returns (bytes memory) {
        uint256 id = uint256(uint160(lo));
        address[] memory path = new address[](2);
        (path[0], path[1]) = (lo, hi);
        bytes32 pid = bytes32(uint256(1));
        if (i == 0) return abi.encodeCall(IVault.transfer, (other, id, 1));
        if (i == 1) return abi.encodeCall(IVault.transferFrom, (alice, other, id, 1));
        if (i == 2) return abi.encodeCall(IVault.approve, (other, id, 1));
        if (i == 3) return abi.encodeCall(IVault.setOperator, (other, true));
        if (i == 4) return abi.encodeCall(IVault.deposit, (lo, 1));
        if (i == 5) return abi.encodeCall(IVault.withdraw, (lo, 1));
        if (i == 6) return abi.encodeCall(IVault.addLiquidity, (lo, hi, 1e18, 1e18, 0, 0, block.timestamp));
        if (i == 7) return abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 1e18, 1e18, 0, 0, block.timestamp));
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
        if (i == 18) return abi.encodeCall(IVault.balanceOf, (alice, id));
        if (i == 19) return abi.encodeCall(IVault.allowance, (alice, other, id));
        if (i == 20) return abi.encodeCall(IVault.isOperator, (alice, other));
        if (i == 21) return abi.encodeCall(IVault.totalSupply, (id));
        if (i == 22) return abi.encodeCall(IVault.pools, (pid));
        if (i == 23) return abi.encodeCall(IVault.oracles, (pid));
        if (i == 24) return abi.encodeCall(IVault.poolId, (lo, hi));
        if (i == 25) return abi.encodeCall(IVault.supportsInterface, (bytes4(0x0f632fb3)));
        if (i == 26) return abi.encodeCall(IVault.MINIMUM_LIQUIDITY, ());
        if (i == 27) return abi.encodeCall(IVault.WETH, ());
        if (i == 28) return abi.encodeCall(IVault.flashSwapThenPay, (path, 1, max, other, "", block.timestamp));
        return abi.encodeCall(IVault.depositETH, ());
    }

    function _zeroPadded(uint256 i) internal pure returns (bytes memory) {
        return abi.encodePacked(_selector(i), new bytes(0x100));
    }

    function _send(HuffSwapVault v, bytes memory data, uint256 value) internal returns (bool ok, bytes memory ret) {
        vm.deal(alice, value);
        vm.prank(alice);
        (ok, ret) = address(v).call{value: value}(data);
    }

    function _check(uint256 i, bytes memory data, uint256 value, string memory kind) internal {
        string memory tag = string.concat(_name(i), " ", kind, " value ", vm.toString(value));
        (bool okS, bytes memory retS) = _send(sol, data, value);
        (bool okH, bytes memory retH) = _send(huff, data, value);
        assertFalse(okS, string.concat(tag, ": reference accepted ETH"));
        assertFalse(okH, string.concat(tag, ": huff accepted ETH"));
        assertEq(retS.length, 0, string.concat(tag, ": reference revert data"));
        assertEq(retH, retS, string.concat(tag, ": revert data differs"));
        assertEq(address(sol).balance, 0, string.concat(tag, ": reference kept ETH"));
        assertEq(address(huff).balance, 0, string.concat(tag, ": huff kept ETH"));
    }

    function _sweep(uint256 value) internal {
        for (uint256 i; i < DEPOSIT_ETH; i++) {
            _check(i, _zeroPadded(i), value, "zero-padded");
            _check(i, _realistic(i), value, "realistic");
        }
    }

    function test_oneWeiRejectedOnEverySelector() public {
        _sweep(1);
    }

    function test_largeValueRejectedOnEverySelector() public {
        _sweep(LARGE_VALUE);
    }

    /// The same calls without value succeed or fail identically, so the sweeps above fail on the value alone.
    function test_sameCallsWithoutValueMatch() public {
        for (uint256 i; i < SELECTORS; i++) {
            _same(alice, _zeroPadded(i));
            _same(alice, _realistic(i));
        }
    }

    /// depositETH takes value on both, whatever follows the selector, and credits it as WETH.
    function test_depositETHAcceptsValue() public {
        uint256[3] memory values = [uint256(1), 1 ether, LARGE_VALUE];
        for (uint256 v; v < values.length; v++) {
            for (uint256 k; k < 2; k++) {
                bytes memory data = k == 0 ? _zeroPadded(DEPOSIT_ETH) : _realistic(DEPOSIT_ETH);
                bytes memory ret = _sameValue(alice, values[v], data);
                assertEq(abi.decode(ret, (uint256)), values[v], "depositETH return");
            }
        }
        assertEq(address(sol).balance, 0);
        assertEq(address(huff).balance, 0);
        assertEq(huff.balanceOf(alice, uint256(uint160(WETH9))), 2 * (1 + 1 ether + LARGE_VALUE));
    }

    /// Value with no selector, or with a selector cut short, is rejected with empty data on both: no fallback, no
    /// receive.
    function test_valueWithoutAFullSelectorReverts() public {
        bytes[4] memory calls = [bytes(""), hex"f6", hex"f6326f", hex"deadbeef"];
        for (uint256 i; i < calls.length; i++) {
            bytes memory ret = _sameValue(alice, 1, calls[i]);
            assertEq(ret.length, 0);
            assertEq(address(huff).balance, 0);
        }
    }
}

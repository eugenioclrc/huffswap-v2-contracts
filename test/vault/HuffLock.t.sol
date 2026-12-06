// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {IVault} from "./IVault.sol";
import {HuffSwapFixture} from "./HuffSwap.t.sol";
import {WETH9} from "./mocks.sol";
import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";

// The functions that hold or check the lock: the list HuffLockTest runs (HuffDispatchTest checks it).
uint256 constant LOCKED_FUNCTIONS = 16;

/// Makes all its calls to one vault inside a single external call, so they run in one transaction, like the calls of
/// a wallet's atomic batch. calls[i] goes with values[i] wei; the first call that fails reverts the batch with its
/// revert data. It answers flashSwapThenPay's callback with nothing: its standing approval of the vault pays the pull.
contract BatchCaller is IHuffSwapFlashCallee {
    function run(address vault, bytes[] calldata calls, uint256[] calldata values) external payable {
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory ret) = vault.call{value: values[i]}(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }

    function huffSwapFlashCallback(uint256, bytes calldata) external {}
}

/// Every function that holds or checks the lock releases it. Each one runs twice in a row in one batch, on both
/// vaults: a call that left the lock set makes the next one revert Reentrancy(). The calls must share a transaction:
/// forge runs each top-level call of a test as its own transaction (isolate = true), and the lock lives in transient
/// storage, which is cleared between transactions.
contract HuffLockTest is HuffSwapFixture {
    /// Each function that holds or checks the lock, once. In this order they all succeed for a caller funded as in
    /// the test: the deposit pays for the internal swaps, the swaps that end in the vault for the b that
    /// addLiquidityInternal takes, and the liquidity added for the shares the removals burn.
    function _lockedCalls() internal view returns (bytes[] memory c) {
        (address lo, address hi) = _sortedAB();
        address[] memory ab = new address[](2);
        (ab[0], ab[1]) = (address(a), address(b));
        uint256 t = block.timestamp;
        uint256 max = type(uint256).max;
        c = new bytes[](LOCKED_FUNCTIONS);
        c[0] = abi.encodeCall(IVault.deposit, (address(a), 100e18));
        c[1] = abi.encodeCall(IVault.withdraw, (address(a), 1e18));
        c[2] = abi.encodeCall(IVault.depositETH, ());
        c[3] = abi.encodeCall(IVault.swapInternal, (ab, 1e18, 0, t));
        c[4] = abi.encodeCall(IVault.swapExactIn, (ab, 1e18, 0, carol, t));
        c[5] = abi.encodeCall(IVault.swapToInternal, (ab, 1e18, 0, t));
        c[6] = abi.encodeCall(IVault.swapFromInternal, (ab, 1e18, 0, carol, t));
        c[7] = abi.encodeCall(IVault.swapExactOutInternal, (ab, 1e18, max, t));
        c[8] = abi.encodeCall(IVault.swapExactOut, (ab, 1e18, max, carol, t));
        c[9] = abi.encodeCall(IVault.swapExactOutToInternal, (ab, 1e18, max, t));
        c[10] = abi.encodeCall(IVault.swapExactOutFromInternal, (ab, 1e18, max, carol, t));
        c[11] = abi.encodeCall(IVault.flashSwapThenPay, (ab, 1e18, max, carol, "", t));
        c[12] = abi.encodeCall(IVault.addLiquidity, (lo, hi, 10e18, 10e18, 0, 0, t));
        c[13] = abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 1e18, 1e18, 0, 0, t));
        c[14] = abi.encodeCall(IVault.removeLiquidity, (lo, hi, 1e18, 0, 0, t));
        c[15] = abi.encodeCall(IVault.removeLiquidityInternal, (lo, hi, 1e18, 0, 0, t));
    }

    function _sortedAB() internal view returns (address, address) {
        return address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));
    }

    function _id(address token) internal pure returns (uint256) {
        return uint256(uint160(token));
    }

    function test_lockReleasedWithinOneTransaction() public {
        bytes[] memory once = _lockedCalls();
        bytes[] memory calls = new bytes[](2 * once.length);
        uint256[] memory values = new uint256[](2 * once.length);
        for (uint256 i; i < once.length; i++) {
            calls[2 * i] = calls[2 * i + 1] = once[i];
            if (bytes4(once[i]) == IVault.depositETH.selector) values[2 * i] = values[2 * i + 1] = 1;
        }
        BatchCaller bc = new BatchCaller();
        _fund(address(a), address(bc), 250e18);
        _fund(address(b), address(bc), 50e18);
        bc.run{value: 2}(address(sol), calls, values);
        bc.run{value: 2}(address(huff), calls, values);

        // both batches did the same
        _agree();
        _agreeToken(MockERC20(WETH9));
        (address lo, address hi) = _sortedAB();
        uint256[4] memory ids = [_id(address(a)), _id(address(b)), _id(WETH9), uint256(sol.poolId(lo, hi))];
        for (uint256 k; k < ids.length; k++) {
            assertEq(huff.balanceOf(address(bc), ids[k]), sol.balanceOf(address(bc), ids[k]), "batch caller balance");
        }
        assertEq(huff.balanceOf(address(bc), _id(WETH9)), 2, "both depositETH calls credited");
    }
}

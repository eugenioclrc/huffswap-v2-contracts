// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {FlashCalleeBase} from "src/examples/FlashCalleeBase.sol";
import {NoReturnToken, etchWETH} from "../vault/mocks.sol";
import {deployVault} from "../Deploy.sol";

/// The smallest FlashCalleeBase: run() starts a flash swap, _onFlash records what it got and, once armed, reverts.
contract RecordingFlashCallee is FlashCalleeBase {
    error OnFlashFailed(uint256 code);

    uint256 public seenAmountIn;
    bytes public seenUserData;
    uint256 public revertCode; // non-zero: _onFlash reverts OnFlashFailed(revertCode)

    constructor(address vault_) FlashCalleeBase(vault_) {}

    function setRevertCode(uint256 code) external {
        revertCode = code;
    }

    function run(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to, bytes calldata userData)
        external
        returns (uint256)
    {
        return _flashSwap(path, amountOut, amountInMax, to, userData);
    }

    function _onFlash(uint256 amountIn, bytes memory userData) internal override {
        if (revertCode != 0) revert OnFlashFailed(revertCode);
        seenAmountIn = amountIn;
        seenUserData = userData;
    }
}

/// FlashCalleeBase on the Solidity vault; a Huff subclass runs the same tests on the port.
contract FlashCalleeBaseTest is Test {
    uint256 constant FUND = 100e18;
    uint256 constant OUT = 10e18;

    HuffSwapVault vault;
    MockERC20 a;
    MockERC20 b;
    RecordingFlashCallee callee;
    address alice = makeAddr("alice");
    address receiver = makeAddr("receiver");

    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        a = _token("A");
        b = _token("B");
        _seedPool(address(a), address(b));
        callee = new RecordingFlashCallee(address(vault));
    }

    function _token(string memory n) internal returns (MockERC20 t) {
        t = new MockERC20();
        t.initialize(n, n, 18);
    }

    /// Alice deposits FUND of each token and adds it all as liquidity.
    function _seedPool(address x, address y) internal {
        (x, y) = x < y ? (x, y) : (y, x);
        deal(x, alice, FUND);
        deal(y, alice, FUND);
        vm.startPrank(alice);
        SafeTransferLib.safeApprove(x, address(vault), FUND);
        SafeTransferLib.safeApprove(y, address(vault), FUND);
        vault.deposit(x, FUND);
        vault.deposit(y, FUND);
        vault.addLiquidityInternal(x, y, FUND, FUND, 0, 0, block.timestamp);
        vm.stopPrank();
    }

    function _path(address tokenIn, address tokenOut) internal pure returns (address[] memory path) {
        path = new address[](2);
        path[0] = tokenIn;
        path[1] = tokenOut;
    }

    function test_callbackFromNonVaultReverts(address caller) public {
        vm.assume(caller != address(vault));
        vm.prank(caller);
        vm.expectRevert(FlashCalleeBase.NotVault.selector);
        callee.huffSwapFlashCallback(1e18, abi.encode(address(b), bytes("")));
    }

    function test_approvesExactlyAmountIn() public {
        deal(address(b), address(callee), FUND);
        uint256 vaultB = b.balanceOf(address(vault));
        bytes memory userData = abi.encode("liquidate", uint256(42));

        uint256 amountIn = callee.run(_path(address(b), address(a)), OUT, type(uint256).max, receiver, userData);

        assertGt(amountIn, 0);
        assertEq(b.balanceOf(address(vault)), vaultB + amountIn, "the vault got exactly amountIn");
        assertEq(b.balanceOf(address(callee)), FUND - amountIn);
        assertEq(b.allowance(address(callee), address(vault)), 0, "the allowance is back to zero");
        assertEq(a.balanceOf(receiver), OUT);
        assertEq(callee.seenAmountIn(), amountIn);
        assertEq(callee.seenUserData(), userData);
    }

    /// Two flash swaps in a row: the second approve would revert if the first had left an allowance.
    function test_noBoolToken() public {
        NoReturnToken n = new NoReturnToken();
        _seedPool(address(n), address(a));
        deal(address(n), address(callee), FUND);
        address[] memory path = _path(address(n), address(a));

        uint256 in1 = callee.run(path, OUT, type(uint256).max, receiver, "");
        assertEq(n.allowance(address(callee), address(vault)), 0);
        uint256 in2 = callee.run(path, OUT, type(uint256).max, receiver, "");
        assertEq(n.allowance(address(callee), address(vault)), 0);

        assertEq(n.balanceOf(address(callee)), FUND - in1 - in2);
        assertEq(a.balanceOf(receiver), 2 * OUT);
    }

    function test_onFlashRevertBubbles() public {
        deal(address(b), address(callee), FUND);
        callee.setRevertCode(7);
        vm.expectRevert(abi.encodeWithSelector(RecordingFlashCallee.OnFlashFailed.selector, 7));
        callee.run(_path(address(b), address(a)), OUT, type(uint256).max, receiver, "");
    }
}

/// FlashCalleeBase on the Huff port.
contract FlashCalleeBaseTestHuff is FlashCalleeBaseTest {
    function _deployVault() internal override returns (HuffSwapVault) {
        return HuffSwapVault(deployVault(vm));
    }
}

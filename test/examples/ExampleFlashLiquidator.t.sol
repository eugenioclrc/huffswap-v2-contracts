// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {ExampleFlashLiquidator} from "src/examples/ExampleFlashLiquidator.sol";
import {etchWETH} from "../vault/mocks.sol";
import {deployVault} from "../Deploy.sol";

/// A lender with a fixed 1:1 price: it pulls `repay` of the debt token and pays repay * (1 + bonusBps) of collateral.
contract MockLender {
    MockERC20 public immutable debtToken;
    MockERC20 public immutable collateral;
    uint256 public immutable bonusBps;

    constructor(MockERC20 debtToken_, MockERC20 collateral_, uint256 bonusBps_) {
        debtToken = debtToken_;
        collateral = collateral_;
        bonusBps = bonusBps_;
    }

    function liquidate(address, uint256 repay) external {
        debtToken.transferFrom(msg.sender, address(this), repay);
        collateral.transfer(msg.sender, repay * (10_000 + bonusBps) / 10_000);
    }
}

/// The example liquidator on the Solidity vault; a Huff subclass runs the same tests on the port.
contract ExampleFlashLiquidatorTest is Test {
    HuffSwapVault vault;
    MockERC20 a; // debt token
    MockERC20 b; // collateral
    address alice = makeAddr("alice");
    address owner = makeAddr("owner");
    address borrower = makeAddr("borrower");

    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        MockERC20 x = _token("A");
        MockERC20 y = _token("B");
        (a, b) = address(x) < address(y) ? (x, y) : (y, x); // the pool's token order
        _deposit(a, 1000e18);
        _deposit(b, 1000e18);
        vm.prank(alice);
        vault.addLiquidityInternal(address(a), address(b), 100e18, 100e18, 0, 0, block.timestamp);
    }

    function _token(string memory n) internal returns (MockERC20 t) {
        t = new MockERC20();
        t.initialize(n, n, 18);
    }

    function _deposit(MockERC20 t, uint256 amount) internal {
        deal(address(t), alice, amount);
        vm.startPrank(alice);
        t.approve(address(vault), amount);
        vault.deposit(address(t), amount);
        vm.stopPrank();
    }

    function _setup(uint256 bonusBps) internal returns (ExampleFlashLiquidator liq, MockLender lender) {
        lender = new MockLender(a, b, bonusBps);
        deal(address(b), address(lender), 100e18);
        vm.prank(owner);
        liq = new ExampleFlashLiquidator(address(vault));
    }

    function _path() internal view returns (address[] memory path) {
        path = new address[](2);
        path[0] = address(b);
        path[1] = address(a);
    }

    function test_profitableLiquidation() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000); // 20% bonus
        uint256 vaultA = a.balanceOf(address(vault));
        uint256 vaultB = b.balanceOf(address(vault));
        (uint112 r0, uint112 r1,) = vault.pools(vault.poolId(address(a), address(b)));

        vm.prank(owner);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);

        assertGt(b.balanceOf(owner), 0, "profit in B");
        assertEq(a.balanceOf(owner), 0);
        assertEq(a.balanceOf(address(liq)), 0);
        assertEq(b.balanceOf(address(liq)), 0);
        assertEq(a.balanceOf(address(lender)), 10e18, "lender got the debt");
        // the vault paid out the debt in A and took the input in B, and its pool reserves moved by the same amounts
        (uint112 n0, uint112 n1,) = vault.pools(vault.poolId(address(a), address(b)));
        (uint256 dA, uint256 dB) =
            address(a) < address(b) ? (uint256(r0) - n0, uint256(n1) - r1) : (uint256(r1) - n1, uint256(n0) - r0);
        assertEq(dA, 10e18);
        assertEq(a.balanceOf(address(vault)), vaultA - dA);
        assertEq(b.balanceOf(address(vault)), vaultB + dB);
    }

    function test_unprofitableLiquidationReverts() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(500); // 5% bonus does not cover the pool's fee and slippage
        vm.prank(owner);
        vm.expectRevert(ExampleFlashLiquidator.NoProfit.selector);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);
    }

    function test_minProfitIsEnforced() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000);
        vm.prank(owner);
        vm.expectRevert(ExampleFlashLiquidator.NoProfit.selector);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 10e18);
    }

    function test_onlyOwner() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000);
        vm.expectRevert(ExampleFlashLiquidator.NotOwner.selector);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);
    }

    function test_callbackOnlyFromVault() public {
        (ExampleFlashLiquidator liq,) = _setup(2000);
        vm.expectRevert(ExampleFlashLiquidator.NotVault.selector);
        liq.huffSwapFlashCallback(1e18, "");
    }

    function test_callbackOnlyWhileInProgress() public {
        (ExampleFlashLiquidator liq,) = _setup(2000);
        vm.prank(address(vault));
        vm.expectRevert(ExampleFlashLiquidator.NotInProgress.selector);
        liq.huffSwapFlashCallback(1e18, "");
    }
}

/// The example liquidator on the Huff port.
contract ExampleFlashLiquidatorTestHuff is ExampleFlashLiquidatorTest {
    function _deployVault() internal override returns (HuffSwapVault) {
        return HuffSwapVault(deployVault(vm));
    }
}

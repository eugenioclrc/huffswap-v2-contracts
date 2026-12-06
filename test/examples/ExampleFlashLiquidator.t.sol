// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {ExampleFlashLiquidator} from "src/examples/ExampleFlashLiquidator.sol";
import {FlashCalleeBase} from "src/examples/FlashCalleeBase.sol";
import {etchWETH} from "../vault/mocks.sol";
import {deployVault} from "../Deploy.sol";

/// A lender with a fixed 1:1 price: it pulls fillBps of `repay` of the debt token (all of it by default) and pays
/// what it pulled * (1 + bonusBps) of collateral.
contract MockLender {
    MockERC20 public immutable debtToken;
    MockERC20 public immutable collateral;
    uint256 public immutable bonusBps;
    uint256 public fillBps = 10_000;

    constructor(MockERC20 debtToken_, MockERC20 collateral_, uint256 bonusBps_) {
        debtToken = debtToken_;
        collateral = collateral_;
        bonusBps = bonusBps_;
    }

    function setFillBps(uint256 fillBps_) external {
        fillBps = fillBps_;
    }

    function liquidate(address, uint256 repay) external {
        uint256 used = repay * fillBps / 10_000;
        debtToken.transferFrom(msg.sender, address(this), used);
        collateral.transfer(msg.sender, used * (10_000 + bonusBps) / 10_000);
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

    /// V2 getAmountIn of the pool's B for `out` of A, at its current reserves.
    function _amountIn(uint256 out) internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = vault.pools(vault.poolId(address(a), address(b)));
        (uint256 reserveA, uint256 reserveB) = address(a) < address(b) ? (r0, r1) : (r1, r0);
        return reserveB * out * 1000 / ((reserveA - out) * 997) + 1;
    }

    function test_profitableLiquidation() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000); // 20% bonus
        uint256 vaultA = a.balanceOf(address(vault));
        uint256 vaultB = b.balanceOf(address(vault));
        (uint112 r0, uint112 r1,) = vault.pools(vault.poolId(address(a), address(b)));
        uint256 profit = 12e18 - _amountIn(10e18); // the lender pays 10e18 * 1.2 of B

        vm.prank(owner);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);

        assertEq(b.balanceOf(owner), profit, "profit in B");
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

    function test_minProfitBoundary() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000);
        uint256 profit = 12e18 - _amountIn(10e18);

        vm.prank(owner);
        vm.expectRevert(ExampleFlashLiquidator.NoProfit.selector);
        liq.liquidate(address(lender), borrower, _path(), 10e18, profit + 1);

        vm.prank(owner);
        liq.liquidate(address(lender), borrower, _path(), 10e18, profit);
        assertEq(b.balanceOf(owner), profit);
    }

    /// The lender takes half the debt: the unused A goes to the owner with the profit, and no allowance stays live.
    function test_partialFillSweepsDebtToken() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(15_000); // 150% bonus covers the half fill
        lender.setFillBps(5000);
        uint256 profit = 12.5e18 - _amountIn(10e18); // the lender pays 5e18 * 2.5 of B

        vm.prank(owner);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);

        assertEq(a.balanceOf(address(lender)), 5e18);
        assertEq(a.balanceOf(owner), 5e18, "unused debt token swept");
        assertEq(b.balanceOf(owner), profit, "profit in B");
        assertEq(a.balanceOf(address(liq)), 0);
        assertEq(b.balanceOf(address(liq)), 0);
        assertEq(a.allowance(address(liq), address(lender)), 0, "no live allowance to the lender");
        assertEq(b.allowance(address(liq), address(vault)), 0);
    }

    function test_onlyOwner() public {
        (ExampleFlashLiquidator liq, MockLender lender) = _setup(2000);
        vm.expectRevert(ExampleFlashLiquidator.NotOwner.selector);
        liq.liquidate(address(lender), borrower, _path(), 10e18, 0);
    }

    function test_callbackOnlyFromVault(address caller) public {
        vm.assume(caller != address(vault));
        (ExampleFlashLiquidator liq,) = _setup(2000);
        vm.prank(caller);
        vm.expectRevert(FlashCalleeBase.NotVault.selector);
        liq.huffSwapFlashCallback(1e18, abi.encode(address(b), bytes("")));
    }
}

/// The example liquidator on the Huff port.
contract ExampleFlashLiquidatorTestHuff is ExampleFlashLiquidatorTest {
    function _deployVault() internal override returns (HuffSwapVault) {
        return HuffSwapVault(deployVault(vm));
    }
}

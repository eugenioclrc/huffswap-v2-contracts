// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {ExampleVaultTwap} from "src/examples/ExampleVaultTwap.sol";
import {IVaultOracleSource, VaultOracleLibrary} from "src/examples/VaultOracleLibrary.sol";
import {deployVault} from "../Deploy.sol";
import {etchWETH} from "../vault/mocks.sol";

/// The example TWAP on the Solidity vault; ExampleVaultTwapTestHuff runs the same tests on the Huff port.
contract ExampleVaultTwapTest is Test {
    HuffSwapVault vault;
    MockERC20 t0;
    MockERC20 t1;
    address alice = makeAddr("alice");

    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        MockERC20 x = _token("X");
        MockERC20 y = _token("Y");
        (t0, t1) = address(x) < address(y) ? (x, y) : (y, x);
        _deposit(t0, 1000e18);
        _deposit(t1, 1000e18);
        vm.prank(alice);
        vault.addLiquidityInternal(address(t0), address(t1), 100e18, 50e18, 0, 0, block.timestamp);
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

    /// UQ112x112 price of token0 in token1 at the pool's current reserves.
    function _price0() internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = vault.pools(VaultOracleLibrary.poolId(address(t0), address(t1)));
        return (uint256(r1) << 112) / r0;
    }

    function _oracle() internal returns (ExampleVaultTwap) {
        return new ExampleVaultTwap(IVaultOracleSource(address(vault)), address(t1), address(t0));
    }

    function test_idIsTheVaultsPoolId() public {
        assertEq(_oracle().id(), vault.poolId(address(t0), address(t1)));
    }

    /// Nobody touches the pool for a whole window: the average comes from the library's extrapolation alone.
    function test_constantPriceWithoutTrades() public {
        ExampleVaultTwap oracle = _oracle();
        uint256 p = _price0();
        vm.warp(block.timestamp + oracle.PERIOD());
        oracle.update();
        assertEq(oracle.price0Average(), p);
        assertEq(oracle.consult(address(t0), 1e18), (p * 1e18) >> 112);
    }

    /// A swap halfway through the window: the average weighs both prices by the time each one held.
    function test_averagesAcrossASwap() public {
        ExampleVaultTwap oracle = _oracle();
        uint256 half = oracle.PERIOD() / 2;
        uint256 before = _price0();
        vm.warp(block.timestamp + half);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (address(t0), address(t1));
        vm.prank(alice);
        vault.swapInternal(path, 50e18, 0, block.timestamp);
        uint256 after_ = _price0();
        assertLt(after_, before);
        // the swap wrote the accumulators, so the library adds nothing in that block
        (uint256 c0,,) = VaultOracleLibrary.currentCumulativePrices(IVaultOracleSource(address(vault)), oracle.id());
        (uint256 stored0,) = vault.oracles(oracle.id());
        assertEq(c0, stored0);
        vm.warp(block.timestamp + half);
        oracle.update();
        assertEq(oracle.price0Average(), (before * half + after_ * half) / (2 * half));
    }

    function test_updateBeforeThePeriodReverts() public {
        ExampleVaultTwap oracle = _oracle();
        vm.warp(block.timestamp + oracle.PERIOD() - 1);
        vm.expectRevert(ExampleVaultTwap.PeriodNotElapsed.selector);
        oracle.update();
    }

    function test_poolWithoutLiquidityReverts() public {
        MockERC20 z = _token("Z");
        vm.expectRevert(ExampleVaultTwap.NoReserves.selector);
        new ExampleVaultTwap(IVaultOracleSource(address(vault)), address(t0), address(z));
    }

    function test_unknownTokenReverts() public {
        ExampleVaultTwap oracle = _oracle();
        vm.expectRevert(ExampleVaultTwap.InvalidToken.selector);
        oracle.consult(address(0xdead), 1e18);
    }
}

contract ExampleVaultTwapTestHuff is ExampleVaultTwapTest {
    function _deployVault() internal override returns (HuffSwapVault) {
        return HuffSwapVault(deployVault(vm));
    }
}

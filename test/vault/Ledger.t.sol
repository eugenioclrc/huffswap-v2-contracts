// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";

import {VaultLedger} from "src/vault/VaultLedger.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {
    ExtraInflowToken,
    FeeOnTransferToken,
    FlakyBalanceToken,
    FullFeeToken,
    ReentrantToken,
    etchWETH,
    WETH9
} from "./mocks.sol";

/// A WETH whose deposit always reverts with custom error data.
contract RevertingWETH {
    error Nope(uint256 code, bytes data);

    fallback() external payable {
        revert Nope(42, hex"deadbeef");
    }
}

/// Calls the vault twice inside one external call, so both run in the same transaction.
contract DoubleCaller {
    function depositTwice(HuffSwapVault vault, address token) external {
        MockERC20(token).approve(address(vault), type(uint256).max);
        vault.deposit(token, 1);
        vault.deposit(token, 1);
    }
}

contract LedgerTest is Test {
    HuffSwapVault vault;
    MockERC20 token;
    address user = makeAddr("user");
    address other = makeAddr("other");
    uint256 id;

    event Transfer(
        address caller, address indexed sender, address indexed receiver, uint256 indexed id, uint256 amount
    );

    /// The implementation under test: the Solidity reference here, the Huff port in the *Huff subclass.
    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        vault = _deployVault();
        token = new MockERC20();
        token.initialize("T", "T", 18);
        id = uint256(uint160(address(token)));
    }

    function _fund(MockERC20 t, address who, uint256 amount) internal {
        deal(address(t), who, amount);
        vm.prank(who);
        t.approve(address(vault), type(uint256).max);
    }

    function _deposit(address who, uint256 amount) internal {
        _fund(token, who, amount);
        vm.prank(who);
        vault.deposit(address(token), amount);
    }

    function test_depositCreditsReceived() public {
        _fund(token, user, 100e18);
        vm.expectEmit(true, true, true, true);
        emit Transfer(user, address(0), user, id, 100e18);
        vm.prank(user);
        vault.deposit(address(token), 100e18);
        assertEq(vault.balanceOf(user, id), 100e18);
        assertEq(token.balanceOf(address(vault)), 100e18);
    }

    function test_depositFeeOnTransferCreditsNet() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.initialize("F", "F", 18);
        _fund(fot, user, 100e18);
        vm.prank(user);
        vault.deposit(address(fot), 100e18);
        assertEq(vault.balanceOf(user, uint256(uint160(address(fot)))), 99e18);
        assertEq(fot.balanceOf(address(vault)), 99e18);
    }

    /// Tokens a third party delivers during transferFrom belong to nobody: the credit never exceeds the request.
    function test_depositCreditCappedAtRequestedAmount() public {
        ExtraInflowToken eit = new ExtraInflowToken();
        eit.initialize("E", "E", 18);
        eit.setExtra(50e18);
        _fund(eit, user, 100e18);
        vm.expectEmit(true, true, true, true);
        emit Transfer(user, address(0), user, uint256(uint160(address(eit))), 100e18);
        vm.prank(user);
        uint256 received = vault.deposit(address(eit), 100e18);
        assertEq(received, 100e18);
        assertEq(vault.balanceOf(user, uint256(uint160(address(eit)))), 100e18);
        assertEq(eit.balanceOf(address(vault)), 150e18);
    }

    /// A failed balanceOf before the pull must not read as zero, or the depositor gets the whole vault balance.
    function test_depositFailedBalanceReadReverts() public {
        FlakyBalanceToken flaky = new FlakyBalanceToken();
        flaky.mint(other, 100e18);
        flaky.mint(user, 1);
        vm.prank(other);
        vault.deposit(address(flaky), 100e18);
        flaky.arm();
        vm.prank(user);
        vm.expectRevert(VaultLedger.BalanceReadFailed.selector);
        vault.deposit(address(flaky), 1);
    }

    function test_depositFullFeeTokenReverts() public {
        FullFeeToken t = new FullFeeToken();
        t.initialize("F", "F", 18);
        _fund(t, user, 1e18);
        vm.prank(user);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.deposit(address(t), 1e18);
    }

    function test_transferToZeroOrVaultReverts() public {
        _deposit(user, 10);
        vm.startPrank(user);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.transfer(address(0), id, 1);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.transfer(address(vault), id, 1);
        vm.stopPrank();
    }

    function test_transferFromToZeroOrVaultReverts() public {
        _deposit(user, 10);
        vm.startPrank(user);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.transferFrom(user, address(0), id, 1);
        vm.expectRevert(VaultLedger.InvalidReceiver.selector);
        vault.transferFrom(user, address(vault), id, 1);
        vm.stopPrank();
    }

    /// a token address with no code fails the strict balance read before anything moves
    function test_depositNonTokenReverts() public {
        vm.prank(user);
        vm.expectRevert(VaultLedger.BalanceReadFailed.selector);
        vault.deposit(makeAddr("eoa"), 1);
    }

    function test_withdrawDebitsAndTransfers() public {
        _deposit(user, 100e18);
        vm.expectEmit(true, true, true, true);
        emit Transfer(user, user, address(0), id, 40e18);
        vm.prank(user);
        vault.withdraw(address(token), 40e18);
        assertEq(vault.balanceOf(user, id), 60e18);
        assertEq(token.balanceOf(user), 40e18);
        assertEq(token.balanceOf(address(vault)), 60e18);
    }

    function test_withdrawMoreThanBalanceReverts() public {
        _deposit(user, 1e18);
        vm.prank(user);
        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.withdraw(address(token), 1e18 + 1);
    }

    function test_transferMovesBalance() public {
        _deposit(user, 10e18);
        vm.expectEmit(true, true, true, true);
        emit Transfer(user, user, other, id, 4e18);
        vm.prank(user);
        assertTrue(vault.transfer(other, id, 4e18));
        assertEq(vault.balanceOf(user, id), 6e18);
        assertEq(vault.balanceOf(other, id), 4e18);
    }

    function test_transferFromNeedsAllowance() public {
        _deposit(user, 10e18);
        vm.prank(other);
        vm.expectRevert(VaultLedger.InsufficientPermission.selector);
        vault.transferFrom(user, other, id, 1e18);

        vm.prank(user);
        vault.approve(other, id, 3e18);
        vm.prank(other);
        vault.transferFrom(user, other, id, 2e18);
        assertEq(vault.allowance(user, other, id), 1e18);
        assertEq(vault.balanceOf(other, id), 2e18);

        vm.prank(other);
        vm.expectRevert(VaultLedger.InsufficientPermission.selector);
        vault.transferFrom(user, other, id, 2e18);
    }

    function test_maxAllowanceNotSpent() public {
        _deposit(user, 10e18);
        vm.prank(user);
        vault.approve(other, id, type(uint256).max);
        vm.prank(other);
        vault.transferFrom(user, other, id, 5e18);
        assertEq(vault.allowance(user, other, id), type(uint256).max);
    }

    function test_operatorSkipsAllowance() public {
        _deposit(user, 10e18);
        vm.prank(user);
        vault.setOperator(other, true);
        assertTrue(vault.isOperator(user, other));
        vm.prank(other);
        vault.transferFrom(user, other, id, 10e18);
        assertEq(vault.balanceOf(other, id), 10e18);
        assertEq(vault.allowance(user, other, id), 0);
    }

    function test_transferFromInsufficientBalanceReverts() public {
        vm.prank(user);
        vm.expectRevert(VaultLedger.InsufficientBalance.selector);
        vault.transferFrom(user, other, id, 1);
    }

    function test_supportsInterface() public view {
        assertTrue(vault.supportsInterface(0x0f632fb3));
        assertTrue(vault.supportsInterface(0x01ffc9a7));
        assertFalse(vault.supportsInterface(0xffffffff));
    }

    function test_reentrantDepositBlocked() public {
        ReentrantToken rt = new ReentrantToken();
        rt.initialize("R", "R", 18);
        _fund(rt, user, 10);
        rt.arm(address(vault), abi.encodeCall(VaultLedger.deposit, (address(rt), 1)));
        vm.prank(user);
        vault.deposit(address(rt), 10);
        assertTrue(rt.reentered());
        assertFalse(rt.reentrySucceeded());
        assertEq(bytes4(rt.reentryError()), VaultLedger.Reentrancy.selector);
        assertEq(vault.balanceOf(user, uint256(uint160(address(rt)))), 10);
    }

    function test_depositETHWrapsAndCredits() public virtual {
        vm.deal(user, 1 ether);
        vm.expectEmit(true, true, true, true);
        emit Transfer(user, address(0), user, uint256(uint160(WETH9)), 1 ether);
        vm.prank(user);
        assertEq(vault.depositETH{value: 1 ether}(), 1 ether);
        assertEq(vault.balanceOf(user, uint256(uint160(WETH9))), 1 ether);
        assertEq(MockERC20(WETH9).balanceOf(address(vault)), 1 ether);
        assertEq(address(vault).balance, 0);
        assertEq(user.balance, 0);
    }

    function test_depositETHZeroReverts() public virtual {
        vm.prank(user);
        vm.expectRevert(VaultLedger.InsufficientInputAmount.selector);
        vault.depositETH();
    }

    /// A WETH with no code makes depositETH revert empty.
    function test_depositETHWithoutWETHCodeReverts() public virtual {
        vm.etch(WETH9, "");
        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert(bytes(""));
        vault.depositETH{value: 1 ether}();
        assertEq(vault.balanceOf(user, uint256(uint160(WETH9))), 0);
    }

    function test_depositETHBubblesWETHRevert() public virtual {
        vm.etch(WETH9, address(new RevertingWETH()).code);
        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(RevertingWETH.Nope.selector, 42, hex"deadbeef"));
        vault.depositETH{value: 1 ether}();
    }

    function test_depositETHThenSwapAndWithdrawWETH() public virtual {
        address weth = WETH9;
        vm.deal(user, 10 ether);
        _fund(token, user, 10e18);
        vm.startPrank(user);
        vault.depositETH{value: 10 ether}();
        vault.deposit(address(token), 10e18);
        (address t0, address t1) = weth < address(token) ? (weth, address(token)) : (address(token), weth);
        vault.addLiquidityInternal(t0, t1, 5 ether, 5 ether, 0, 0, block.timestamp);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (weth, address(token));
        uint256 out = vault.swapFromInternal(path, 1 ether, 0, user, block.timestamp);
        assertGt(out, 0);
        assertEq(token.balanceOf(user), out);
        assertEq(vault.balanceOf(user, uint256(uint160(weth))), 4 ether);
        vault.withdraw(weth, 1 ether);
        assertEq(MockERC20(weth).balanceOf(user), 1 ether);
        vm.stopPrank();
    }

    function test_ethOnlyThroughDepositETH() public virtual {
        vm.deal(user, 10 ether);
        vm.startPrank(user);
        // The nonpayable check reverts with empty data; any other failure returns a 4-byte error.
        (bool ok, bytes memory ret) = address(vault).call{value: 1}("");
        assertFalse(ok, "empty calldata with value");
        assertEq(ret.length, 0, "empty calldata: not the nonpayable revert");
        (ok, ret) = address(vault).call{value: 1}(abi.encodeCall(VaultLedger.deposit, (address(token), 1)));
        assertFalse(ok, "deposit with value");
        assertEq(ret.length, 0, "deposit: not the nonpayable revert");
        (ok, ret) = address(vault).call{value: 1}(abi.encodeCall(VaultLedger.withdraw, (address(token), 0)));
        assertFalse(ok, "withdraw with value");
        assertEq(ret.length, 0, "withdraw: not the nonpayable revert");
        address[] memory path = new address[](2);
        (ok, ret) =
            address(vault).call{value: 1}(abi.encodeCall(HuffSwapVault.swapInternal, (path, 1, 0, block.timestamp)));
        assertFalse(ok, "swap with value");
        assertEq(ret.length, 0, "swap: not the nonpayable revert");
        vm.stopPrank();
        assertEq(address(vault).balance, 0);
    }

    function test_WETHGetter() public virtual {
        assertEq(vault.WETH(), WETH9);
    }

    function test_lockReleasedAfterCall() public {
        DoubleCaller dc = new DoubleCaller();
        deal(address(token), address(dc), 2);
        dc.depositTwice(vault, address(token));
        assertEq(vault.balanceOf(address(dc), id), 2);
    }
}

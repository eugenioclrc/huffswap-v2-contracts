// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {NRET, NBAL, RET_TRUE, BAL_OK} from "./EquivToken.sol";

/// Equivalence of deposit(token, amount) and withdraw(token, amount), Huff vs reference, one slice per check.
/// Slices with a non-standard token use T0 as the token argument (T1/T2 differ only in address; the *_std checks
/// cover T0, T1, T2, X and a dirty word with standard tokens). Every check picks the caller over M_CALLERS
/// (A, B, T0, T1, T2, SELF) unless its name says otherwise.
/// check_witness_* are not equivalence slices: they force one named branch (vm.assume on the pre-state) and
/// assert the reference outcome _equiv returns, to show the branch is reached and both sides agree on it.
contract EquivDepositWithdrawTest is VaultEquivBase {
    bytes4 private constant DEPOSIT = IVault.deposit.selector;
    bytes4 private constant WITHDRAW = IVault.withdraw.selector;

    function _t0Call(bytes4 sel, uint256 amount) private pure returns (bytes memory) {
        return abi.encodeWithSelector(sel, uint256(uint160(T0)), amount);
    }

    function _stdStep(bytes4 sel, uint256 amount) private {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory token = _pickAddr("token", M_TOKENS, true);
        _equiv(
            caller,
            abi.encodeWithSelector(sel, _w(token, false), amount),
            abi.encodeWithSelector(sel, _w(token, true), amount)
        );
    }

    // ================================================================ deposit

    /// Standard tokens: any caller, token T0/T1/T2/X or a dirty word, any amount (X: BalanceReadFailed;
    /// allowance/balance short: TransferFromFailed; credit overflow: Panic(0x11)).
    function check_equiv_deposit_std(uint256 amount) public {
        _stdStep(DEPOSIT, amount);
    }

    /// T0's transferFrom in every RET_* mode (true, nothing, any word, revert, 31 bytes, 64 bytes).
    function check_equiv_deposit_tfModes(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        _setTokenModes(U_T0, _choice("transferFromMode", NRET), RET_TRUE, BAL_OK);
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(caller, data, data);
    }

    /// T0's transferFrom credits the vault amount + extra - fee (any fee, any extra): fee on transfer, everything
    /// withheld (InsufficientInputAmount), extra inflow capped at amount, a balance that drops (Panic(0x11)), a
    /// token-side overflow/underflow (TransferFromFailed).
    function check_equiv_deposit_flows(uint256 amount, uint256 fee, uint256 extra) public {
        _initState();
        uint256 caller = _pickCaller();
        _setTokenFlows(U_T0, fee, extra);
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(caller, data, data);
    }

    /// T0's balanceOf in every BAL_* mode (ok, revert, 31 bytes, empty, 64 bytes, revert above a threshold, so the
    /// read after the pull can fail alone), any threshold and second word.
    function check_equiv_deposit_balModes(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        _setTokenModes(U_T0, RET_TRUE, RET_TRUE, _choice("balanceOfMode", NBAL));
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        _setTokenThreshold(U_T0, svm.createUint256("balanceThreshold"));
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(caller, data, data);
    }

    /// Pairwise knob combinations for caller A (the all-knob check below exhausts the 16 GB cap):
    /// balanceOf modes x flows (a read after a pull that moved the balance by amount + extra - fee)
    function check_equiv_deposit_balModesFlows_A(uint256 amount, uint256 fee, uint256 extra) public {
        _initState();
        _setTokenModes(U_T0, RET_TRUE, RET_TRUE, _choice("balanceOfMode", NBAL));
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        _setTokenThreshold(U_T0, svm.createUint256("balanceThreshold"));
        _setTokenFlows(U_T0, fee, extra);
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(U_A, data, data);
    }

    /// transferFrom modes x flows (a pull that returns false / nothing / garbage after moving tokens)
    function check_equiv_deposit_tfModesFlows_A(uint256 amount, uint256 fee, uint256 extra) public {
        _initState();
        _setTokenModes(U_T0, _choice("transferFromMode", NRET), RET_TRUE, BAL_OK);
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        _setTokenFlows(U_T0, fee, extra);
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(U_A, data, data);
    }

    /// Every knob of T0 symbolic at once (all modes, fee, extra, word, threshold), one caller per check.
    function _depositSymToken(uint256 caller, uint256 amount) private {
        _initState();
        _symbolicToken(U_T0);
        bytes memory data = _t0Call(DEPOSIT, amount);
        _equiv(caller, data, data);
    }

    function check_equiv_deposit_symToken_A(uint256 amount) public {
        _depositSymToken(U_A, amount);
    }

    /// the token deposits itself: transferFrom(T0, vault, amount) called by T0's own vault call
    function check_equiv_deposit_symToken_T0(uint256 amount) public {
        _depositSymToken(U_T0, amount);
    }

    /// the vault as caller: transferFrom(vault, vault, amount)
    function check_equiv_deposit_symToken_SELF(uint256 amount) public {
        _depositSymToken(U_SELF, amount);
    }

    // ================================================================ withdraw

    /// Standard tokens: any caller, token T0/T1/T2/X or a dirty word, any amount (InsufficientBalance; the
    /// vault's token balance short: TransferFailed; X: succeeds only for amount 0, nobody holds id(X)).
    function check_equiv_withdraw_std(uint256 amount) public {
        _stdStep(WITHDRAW, amount);
    }

    /// Every knob of T0 symbolic; withdraw only calls transfer, so this is T0's transfer in every RET_* mode with
    /// any word (fee/extra/balanceOf knobs are unused by withdraw).
    function check_equiv_withdraw_symToken(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        _symbolicToken(U_T0);
        bytes memory data = _t0Call(WITHDRAW, amount);
        _equiv(caller, data, data);
    }

    // ================================================================ malformed calls (both functions)

    /// Nonzero msg.value: both are nonpayable, both must revert with empty data.
    function check_equiv_depositWithdraw_value(uint256 amount, uint256 value) public {
        vm.assume(value != 0);
        _initState();
        uint256 caller = _pickCaller();
        bytes4 sel = _choice("selector", 2) == 0 ? DEPOSIT : WITHDRAW;
        Addr memory token = _pickAddr("token", M_TOKENS, false);
        _equivValue(
            caller,
            value,
            abi.encodeWithSelector(sel, _w(token, false), amount),
            abi.encodeWithSelector(sel, _w(token, true), amount)
        );
    }

    /// Short calldata (4, 0x24 or 0x43 bytes): both must revert with empty data.
    function check_equiv_depositWithdraw_short(uint256 amount) public {
        _initState();
        bytes4 sel = _choice("selector", 2) == 0 ? DEPOSIT : WITHDRAW;
        uint256 c = _choice("length", 3);
        uint256 len = c == 0 ? 4 : (c == 1 ? 0x24 : 0x43);
        bytes memory data = _t0Call(sel, amount);
        assembly {
            mstore(data, len)
        }
        _equiv(U_A, data, data);
    }

    // ================================================================ witnesses (forced branches, caller A, T0)

    bytes32 private constant PANIC_11_HASH = keccak256(hex"4e487b710000000000000000000000000000000000000000000000000000000000000011");

    /// A can pay amount to the vault through T0's transferFrom (allowance and balance enough).
    function _assumeCanPull(uint256 amount) private view {
        bytes32 allowSlot = _tokAllowSlot(A, refVault);
        vm.assume(uint256(vm.load(T0, allowSlot)) >= amount);
        vm.assume(_tokenBalance(U_T0, U_A) >= amount);
    }

    /// The vault's T0 balance drops during transferFrom (fee > amount): Panic(0x11) on both.
    function check_witness_deposit_balanceDrop(uint256 amount, uint256 fee) public {
        _initState();
        _assumeCanPull(amount);
        uint256 vaultBal = _tokenBalance(U_T0, U_SELF);
        vm.assume(fee > amount);
        vm.assume(vaultBal <= type(uint256).max - amount);
        vm.assume(vaultBal + amount >= fee);
        _setTokenFlows(U_T0, fee, 0);
        bytes memory data = _t0Call(DEPOSIT, amount);
        (bool ok, bytes memory ret) = _equiv(U_A, data, data);
        assert(!ok && keccak256(ret) == PANIC_11_HASH);
    }

    /// The internal credit overflows: Panic(0x11) on both.
    function check_witness_deposit_creditOverflow(uint256 amount) public {
        _initState();
        _assumeCanPull(amount);
        vm.assume(amount != 0);
        vm.assume(_tokenBalance(U_T0, U_SELF) <= type(uint256).max - amount);
        vm.assume(_refBalance(U_A, ID_T0) > type(uint256).max - amount);
        bytes memory data = _t0Call(DEPOSIT, amount);
        (bool ok, bytes memory ret) = _equiv(U_A, data, data);
        assert(!ok && keccak256(ret) == PANIC_11_HASH);
    }

    /// An extra inflow during the pull: both credit and return exactly amount.
    function check_witness_deposit_extraCapped(uint256 amount, uint256 extra) public {
        _initState();
        _assumeCanPull(amount);
        vm.assume(amount != 0 && extra != 0 && extra <= type(uint128).max && amount <= type(uint128).max);
        vm.assume(_tokenBalance(U_T0, U_SELF) <= type(uint128).max);
        vm.assume(_refBalance(U_A, ID_T0) <= type(uint128).max);
        _setTokenFlows(U_T0, 0, extra);
        bytes memory data = _t0Call(DEPOSIT, amount);
        (bool ok, bytes memory ret) = _equiv(U_A, data, data);
        assert(ok && abi.decode(ret, (uint256)) == amount);
    }

    /// Fee on transfer (0 < fee < amount): both credit and return amount - fee.
    function check_witness_deposit_feeOnTransfer(uint256 amount, uint256 fee) public {
        _initState();
        _assumeCanPull(amount);
        vm.assume(fee != 0 && fee < amount && amount <= type(uint128).max);
        vm.assume(_tokenBalance(U_T0, U_SELF) <= type(uint128).max);
        vm.assume(_refBalance(U_A, ID_T0) <= type(uint128).max);
        _setTokenFlows(U_T0, fee, 0);
        bytes memory data = _t0Call(DEPOSIT, amount);
        (bool ok, bytes memory ret) = _equiv(U_A, data, data);
        assert(ok && abi.decode(ret, (uint256)) == amount - fee);
    }

    /// Withdraw above the internal balance: InsufficientBalance() on both.
    function check_witness_withdraw_insufficient(uint256 amount) public {
        _initState();
        vm.assume(_refBalance(U_A, ID_T0) < amount);
        bytes memory data = _t0Call(WITHDRAW, amount);
        (bool ok, bytes memory ret) = _equiv(U_A, data, data);
        assert(!ok && keccak256(ret) == keccak256(abi.encodeWithSelector(bytes4(0xf4d678b8))));
    }
}

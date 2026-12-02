// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Equivalence of transfer and transferFrom (EIP-6909 ledger moves) between the reference and the Huff vault.
/// Every check is one relational step (_equiv) from the symbolic R and I state with standard tokens (neither
/// function calls a token). amount is fully symbolic (256 bits) everywhere. The checks split the argument
/// product by caller and by authorization branch so each one finishes; the narrowings are stated per check.
contract EquivTransferTest is VaultEquivBase {
    /// valid receivers: A, B, T0, T1, T2 (address(0) and SELF revert InvalidReceiver, see the guard checks)
    uint256 internal constant M_RECV = 0x3B;

    /// authorization branch of transferFrom when caller != sender, fixed by vm.assume on the pre-state
    uint256 internal constant AUTH_OPERATOR = 0; // isOperator[sender][caller] == 1
    uint256 internal constant AUTH_MAX = 1; // not an operator, allowance == type(uint256).max (not spent)
    uint256 internal constant AUTH_FINITE = 2; // not an operator, allowance finite (spent, or too low)

    // ================================================================ helpers

    /// A receiver the guard rejects: address(0), SELF (each vault's own address), or A with dirty high bits.
    function _pickBadReceiver() internal returns (Addr memory a) {
        uint256 k = _choice("badReceiver", 3);
        if (k == 0) {
            a.u = U_ZERO;
        } else if (k == 1) {
            a.u = U_SELF;
        } else {
            a.u = U_A;
            a.hi = _dirtyHigh("receiverHigh");
        }
    }

    function _transferData(Addr memory to, uint256 id, uint256 amount, bool huffSide)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeWithSelector(IVault.transfer.selector, _w(to, huffSide), id, amount);
    }

    function _transferFromData(Addr memory from, Addr memory to, uint256 id, uint256 amount, bool huffSide)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeWithSelector(IVault.transferFrom.selector, _w(from, huffSide), _w(to, huffSide), id, amount);
    }

    function _transferStep(uint256 caller, Addr memory to, uint256 id, uint256 amount) internal {
        _equiv(caller, _transferData(to, id, amount, false), _transferData(to, id, amount, true));
    }

    function _transferFromStep(uint256 caller, Addr memory from, Addr memory to, uint256 id, uint256 amount)
        internal
    {
        _equiv(caller, _transferFromData(from, to, id, amount, false), _transferFromData(from, to, id, amount, true));
    }

    /// Fixes the authorization branch of (sender s, caller c) on the pre-state (reference words; Huff equal by R).
    function _assumeAuth(uint256 s, uint256 c, uint256 idIndex, uint256 auth) internal view {
        uint256 op = _refLoad(_refOpSlot(_addr(s, false), _addr(c, false)));
        uint256 allowed = _refLoad(_refAllowSlot(_addr(s, false), _addr(c, false), _id(idIndex)));
        if (auth == AUTH_OPERATOR) {
            vm.assume(op == 1);
        } else if (auth == AUTH_MAX) {
            vm.assume(op == 0);
            vm.assume(allowed == type(uint256).max);
        } else {
            vm.assume(op == 0);
            vm.assume(allowed != type(uint256).max);
        }
    }


    /// Solver hints for the LP pool of id index i (none for other ids). They are consequences of I2, so they do
    /// not narrow the state: I2 says the partial sums of the holders' shares (M_HOLDERS order) never overflow
    /// and end at supply, so for holders h < k, prefix(h) + balance(k) <= prefix(k) <= supply, without
    /// overflow. Without them the I2 query after a move from a later holder to an earlier one (every prefix
    /// in between grows by amount) timed out at 120 s with yices.
    function _hintLpSums(uint256 i) internal view {
        if (MI_LP & (1 << i) == 0) return;
        uint256 p = i - ID_P01;
        uint256 supply = _refSupply(p);
        uint256 prefix;
        for (uint256 h; h < NU; h++) {
            if (M_HOLDERS & (1 << h) == 0) continue;
            unchecked {
                prefix += _refBalance(h, i);
            }
            for (uint256 k = h + 1; k < NU; k++) {
                if (M_HOLDERS & (1 << k) == 0) continue;
                uint256 s;
                unchecked {
                    s = prefix + _refBalance(k, i);
                }
                vm.assume(s >= prefix);
                vm.assume(s <= supply);
            }
        }
    }

    /// transfer from caller to every valid receiver, every universe id
    function _transferMain(uint256 caller, uint256 amount) internal {
        _initState();
        Addr memory to = Addr(_pick("receiver", M_RECV), 0);
        uint256 idIndex = _pickIdIndex("id", MI_ALL);
        _hintLpSums(idIndex);
        _transferStep(caller, to, _id(idIndex), amount);
    }

    /// transferFrom with sender == caller, every valid receiver, every universe id
    function _transferFromSelf(uint256 caller, uint256 amount) internal {
        _initState();
        Addr memory to = Addr(_pick("receiver", M_RECV), 0);
        uint256 idIndex = _pickIdIndex("id", MI_ALL);
        _hintLpSums(idIndex);
        _transferFromStep(caller, Addr(caller, 0), to, _id(idIndex), amount);
    }

    /// transferFrom with sender != caller on one authorization branch: senders in senderMask minus the caller,
    /// receivers in recvMask, ids in idMask
    function _transferFromOther(
        uint256 caller,
        uint256 senderMask,
        uint256 recvMask,
        uint256 idMask,
        uint256 auth,
        uint256 amount
    ) internal {
        _initState();
        uint256 s = _pick("sender", senderMask & ~(1 << caller));
        Addr memory to = Addr(_pick("receiver", recvMask), 0);
        uint256 idIndex = _pickIdIndex("id", idMask);
        _assumeAuth(s, caller, idIndex, auth);
        _hintLpSums(idIndex);
        _transferFromStep(caller, Addr(s, 0), to, _id(idIndex), amount);
    }

    // ================================================================ transfer

    /// Receiver guard: any caller, receiver address(0) / SELF / dirty word, any id, any amount.
    function check_equiv_transfer_guard(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory to = _pickBadReceiver();
        uint256 id = _pickId("id", MI_ALL);
        _transferStep(caller, to, id, amount);
    }

    function check_equiv_transfer_A(uint256 amount) public {
        _transferMain(U_A, amount);
    }

    function check_equiv_transfer_B(uint256 amount) public {
        _transferMain(U_B, amount);
    }

    function check_equiv_transfer_T0(uint256 amount) public {
        _transferMain(U_T0, amount);
    }

    function check_equiv_transfer_T1(uint256 amount) public {
        _transferMain(U_T1, amount);
    }

    function check_equiv_transfer_T2(uint256 amount) public {
        _transferMain(U_T2, amount);
    }

    function check_equiv_transfer_SELF(uint256 amount) public {
        _transferMain(U_SELF, amount);
    }

    // ================================================================ transferFrom: guards

    /// Receiver guard: any caller, any sender (or a dirty sender word), receiver address(0) / SELF / dirty,
    /// any id, any amount.
    function check_equiv_transferFrom_guard(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory from = _pickAddr("sender", M_HOLDERS, true);
        Addr memory to = _pickBadReceiver();
        uint256 id = _pickId("id", MI_ALL);
        _transferFromStep(caller, from, to, id, amount);
    }

    /// Dirty sender word (A with high bits) with every valid receiver: the decoder rejects it.
    function check_equiv_transferFrom_dirtySender(uint256 amount) public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory from = Addr(U_A, _dirtyHigh("senderHigh"));
        Addr memory to = Addr(_pick("receiver", M_RECV), 0);
        uint256 id = _pickId("id", MI_ALL);
        _transferFromStep(caller, from, to, id, amount);
    }

    // ================================================================ transferFrom: sender == caller

    function check_equiv_transferFrom_self_A(uint256 amount) public {
        _transferFromSelf(U_A, amount);
    }

    function check_equiv_transferFrom_self_B(uint256 amount) public {
        _transferFromSelf(U_B, amount);
    }

    function check_equiv_transferFrom_self_T0(uint256 amount) public {
        _transferFromSelf(U_T0, amount);
    }

    function check_equiv_transferFrom_self_T1(uint256 amount) public {
        _transferFromSelf(U_T1, amount);
    }

    function check_equiv_transferFrom_self_T2(uint256 amount) public {
        _transferFromSelf(U_T2, amount);
    }

    function check_equiv_transferFrom_self_SELF(uint256 amount) public {
        _transferFromSelf(U_SELF, amount);
    }

    // ================================================================ transferFrom: sender != caller
    // Narrowed universe (cost: about 3 write paths per (caller, sender, receiver, id), 20 s each): callers A
    // (EOA), T0 (a token address as spender, whose value equals the id T0) and SELF (each vault as spender);
    // senders every holder but the caller; receivers every valid one; ids T0 (token id) and P01 (LP id).

    /// ids of the sender != caller checks: the token id T0 and the LP id P01
    uint256 internal constant MI_TF = 0x11;
    /// address(0) never has an operator or an allowance (I4): no sender on the operator / max branches
    uint256 internal constant M_SENDERS_AUTH = 0xBB;

    function check_equiv_transferFrom_operator_A(uint256 amount) public {
        _transferFromOther(U_A, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_OPERATOR, amount);
    }

    function check_equiv_transferFrom_operator_T0(uint256 amount) public {
        _transferFromOther(U_T0, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_OPERATOR, amount);
    }

    function check_equiv_transferFrom_operator_SELF(uint256 amount) public {
        _transferFromOther(U_SELF, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_OPERATOR, amount);
    }

    function check_equiv_transferFrom_max_A(uint256 amount) public {
        _transferFromOther(U_A, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_MAX, amount);
    }

    function check_equiv_transferFrom_max_T0(uint256 amount) public {
        _transferFromOther(U_T0, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_MAX, amount);
    }

    function check_equiv_transferFrom_max_SELF(uint256 amount) public {
        _transferFromOther(U_SELF, M_SENDERS_AUTH, M_RECV, MI_TF, AUTH_MAX, amount);
    }

    /// finite allowance: insufficient permission, spent (exact or partial), then insufficient balance or the
    /// move; address(0) is a sender here (allowance 0: only amount 0 passes)
    function check_equiv_transferFrom_finite_A(uint256 amount) public {
        _transferFromOther(U_A, M_HOLDERS, M_RECV, MI_TF, AUTH_FINITE, amount);
    }

    function check_equiv_transferFrom_finite_T0(uint256 amount) public {
        _transferFromOther(U_T0, M_HOLDERS, M_RECV, MI_TF, AUTH_FINITE, amount);
    }

    function check_equiv_transferFrom_finite_SELF(uint256 amount) public {
        _transferFromOther(U_SELF, M_HOLDERS, M_RECV, MI_TF, AUTH_FINITE, amount);
    }
}

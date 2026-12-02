// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";

/// Equivalence of approve(spender, id, amount) and setOperator(spender, approved) between the reference and
/// the Huff vault (one relational step each, see README.md).
/// approve is split by caller: each write path runs the full R pass (about 20 s), and one check with every
/// caller would need about 340 write paths. Every check keeps the spender (M_HOLDERS plus a dirty word: A, B,
/// address(0), T0, T1, T2, SELF) and the id (MI_ALL) free; amount and approved are symbolic words.
contract EquivApproveOperatorTest is VaultEquivBase {
    // ---------------------------------------------------------------- approve, one check per caller

    function check_equiv_approve_A(uint256 amount) public {
        _approveStep(U_A, amount);
    }

    function check_equiv_approve_B(uint256 amount) public {
        _approveStep(U_B, amount);
    }

    function check_equiv_approve_T0(uint256 amount) public {
        _approveStep(U_T0, amount);
    }

    function check_equiv_approve_T1(uint256 amount) public {
        _approveStep(U_T1, amount);
    }

    function check_equiv_approve_T2(uint256 amount) public {
        _approveStep(U_T2, amount);
    }

    function check_equiv_approve_SELF(uint256 amount) public {
        _approveStep(U_SELF, amount);
    }

    // ---------------------------------------------------------------- setOperator, every caller

    /// approved is any word: halmos splits it into a valid bool (0 or 1, one path that writes) and a word
    /// above 1 (the decoder's empty revert)
    function check_equiv_setOperator(uint256 approved) public {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory spender = _pickAddr("spender", M_HOLDERS, true);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.setOperator.selector, _w(spender, false), approved),
            abi.encodeWithSelector(IVault.setOperator.selector, _w(spender, true), approved)
        );
    }

    // ---------------------------------------------------------------- decoder and callvalue reverts

    /// Every calldata length from the bare selector up to one byte short of the full arguments
    /// (approve: 4..0x63, setOperator: 4..0x43): both vaults revert with empty data.
    function check_equiv_approve_shortCalldata(uint256 spender, uint256 id, uint256 amount) public {
        _initState();
        bytes memory full = abi.encodeWithSelector(IVault.approve.selector, spender, id, amount);
        bytes memory data = _truncate(full, _pickLength("length", 4, 0x64));
        _equiv(U_A, data, data);
    }

    function check_equiv_setOperator_shortCalldata(uint256 spender, uint256 approved) public {
        _initState();
        bytes memory full = abi.encodeWithSelector(IVault.setOperator.selector, spender, approved);
        bytes memory data = _truncate(full, _pickLength("length", 4, 0x44));
        _equiv(U_A, data, data);
    }

    /// Both functions are nonpayable: any nonzero value reverts with empty data on both sides, before any
    /// argument is read, so the argument words are free (any spender word, id, amount, approved).
    function check_equiv_approveOperator_callValue(
        uint256 value,
        uint256 spender,
        uint256 id,
        uint256 amount,
        uint256 approved
    ) public {
        _initState();
        vm.assume(value != 0);
        uint256 caller = _pickCaller();
        bytes memory data = _choice("function", 2) == 0
            ? abi.encodeWithSelector(IVault.approve.selector, spender, id, amount)
            : abi.encodeWithSelector(IVault.setOperator.selector, spender, approved);
        _equivValue(caller, value, data, data);
    }

    // ---------------------------------------------------------------- helpers (local, the base is untouched)

    function _approveStep(uint256 caller, uint256 amount) internal {
        _initState();
        Addr memory spender = _pickAddr("spender", M_HOLDERS, true);
        uint256 id = _pickId("id", MI_ALL);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.approve.selector, _w(spender, false), id, amount),
            abi.encodeWithSelector(IVault.approve.selector, _w(spender, true), id, amount)
        );
    }

    /// A concrete length in [lo, hi), one path each (a symbolic length cannot size memory).
    function _pickLength(string memory name, uint256 lo, uint256 hi) internal returns (uint256) {
        uint256 i = _choice(name, hi - lo);
        for (uint256 k; k < hi - lo; k++) {
            if (i == k) return lo + k;
        }
        revert("length out of range");
    }

    /// The first len bytes of data (a copy).
    function _truncate(bytes memory data, uint256 len) internal pure returns (bytes memory out) {
        require(len <= data.length, "truncate");
        out = new bytes(len);
        for (uint256 k; k < len; k++) {
            out[k] = data[k];
        }
    }
}

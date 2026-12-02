// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVault} from "../../vault/IVault.sol";
import {VAULT_INITCODE} from "./VaultBytecode.sol";
import {VaultEquivBase} from "./VaultEquivBase.sol";
import {NRET, RET_TRUE, BAL_OK} from "./EquivToken.sol";

/// The harness's own smoke steps, shared by the proofs and by the mutant below.
abstract contract EquivSmokeSteps is VaultEquivBase {
    /// balanceOf(owner, id) from any universe caller, for any universe owner (or a dirty word) and id
    function _balanceOfStep() internal {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory owner = _pickAddr("owner", M_HOLDERS, true);
        uint256 id = _pickId("id", MI_ALL);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.balanceOf.selector, _w(owner, false), id),
            abi.encodeWithSelector(IVault.balanceOf.selector, _w(owner, true), id)
        );
    }

    /// deposit(token, amount) with standard tokens: any universe caller, any token argument (or a dirty
    /// word), any amount
    function _depositStep(uint256 amount) internal {
        _initState();
        uint256 caller = _pickCaller();
        Addr memory token = _pickAddr("token", M_TOKENS, true);
        _equiv(
            caller,
            abi.encodeWithSelector(IVault.deposit.selector, _w(token, false), amount),
            abi.encodeWithSelector(IVault.deposit.selector, _w(token, true), amount)
        );
    }
}

/// Smoke proofs of the harness: both must PASS.
contract VaultEquivSmokeTest is EquivSmokeSteps {
    function check_equiv_balanceOf() public {
        _balanceOfStep();
    }

    function check_equiv_deposit(uint256 amount) public {
        _depositStep(amount);
    }

    /// The token knobs under halmos: A deposits T0 whose transferFrom result is symbolic (every RET_* mode,
    /// any returned word); balanceOf and transfer stay standard.
    function check_equiv_deposit_transferFromModes(uint256 amount) public {
        _initState();
        _setTokenModes(U_T0, _choice("transferFromMode", NRET), RET_TRUE, BAL_OK);
        _setTokenWord(U_T0, svm.createUint256("returnWord"));
        bytes memory data = abi.encodeWithSelector(IVault.deposit.selector, uint256(uint160(T0)), amount);
        _equiv(U_A, data, data);
    }
}

/// Mutation sanity (run with --function mut_; every mut_ must FAIL with a counterexample):
///   mut_deposit:   the Huff vault's TransferFromFailed() selector 0x7939f424 patched to 0x7939f425
///   mut_stateFlip: one Huff balance word off by one before an approve that does not touch it: R after the
///                  call must catch it (the pre-state breaks R on purpose)
contract VaultEquivMutantTest is EquivSmokeSteps {
    function _huffInitcode() internal pure override returns (bytes memory) {
        return _patchPush4(VAULT_INITCODE, 0x7939f424, 0x7939f425);
    }

    function mut_deposit(uint256 amount) public {
        _depositStep(amount);
    }

    function mut_stateFlip() public {
        _initState();
        bytes32 slot = _huffBalSlot(B, _id(ID_T1));
        unchecked {
            vm.store(huffVault, slot, bytes32(uint256(vm.load(huffVault, slot)) + 1));
        }
        bytes memory approve = abi.encodeWithSelector(IVault.approve.selector, uint256(uint160(B)), _id(ID_T0), 7);
        _equiv(U_A, approve, approve);
    }
}

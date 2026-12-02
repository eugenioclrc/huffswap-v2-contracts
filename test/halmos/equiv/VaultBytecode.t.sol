// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {compile} from "../../Deploy.sol";
import {VAULT_INITCODE, VAULT_SOURCE_COMMIT} from "./VaultBytecode.sol";

/// The equivalence proofs run against the initcode pinned in VaultBytecode.sol (halmos does not compile Huff):
/// this fails as soon as it differs from what src/Vault.huff compiles to.
contract VaultBytecodeTest is Test {
    function test_pinnedInitcodeMatchesHuffSource() public {
        assertEq(
            keccak256(VAULT_INITCODE),
            keccak256(compile(vm, "src/Vault.huff")),
            "test/halmos/equiv/VaultBytecode.sol is stale: run test/halmos/equiv/gen-bytecode.sh"
        );
        assertGt(bytes(VAULT_SOURCE_COMMIT).length, 0);
    }
}

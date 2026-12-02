// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";

/// Deploys the Huff vault (src/Vault.huff, no constructor arguments).
function deployVault(Vm vm) returns (address vault) {
    bytes memory initcode = compile(vm, "src/Vault.huff");
    assembly {
        vault := create(0, add(initcode, 0x20), mload(initcode))
    }
    require(vault != address(0), "vault deploy failed");
}

function compile(Vm vm, string memory _file) returns (bytes memory) {
    string[] memory cmd = new string[](5);
    cmd[0] = "hnc";
    cmd[1] = "-e";
    cmd[2] = "cancun";
    cmd[3] = "--bytecode";
    cmd[4] = _file;

    return vm.ffi(cmd);
}

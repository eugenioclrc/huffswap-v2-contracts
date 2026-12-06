// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {IVault} from "./IVault.sol";
import {VaultEquivalence} from "./HuffVault.t.sol";
import {CALLVALUE_SELECTORS} from "./HuffCallvalue.t.sol";
import {STATIC_FUNCTIONS} from "./HuffStatic.t.sol";
import {REENTRANCY_FUNCTIONS} from "./HuffReentrancy.t.sol";
import {LOCKED_FUNCTIONS} from "./HuffLock.t.sol";

/// Dispatcher and calldata-decoding equivalence between the Solidity reference and the Huff port.
contract HuffDispatchTest is VaultEquivalence {
    uint256 constant FUNCTIONS = 30;
    /// The reference's forge artifact, read for its ABI.
    string constant ARTIFACT = "out/HuffSwapVault.sol/HuffSwapVault.json";
    address alice = makeAddr("alice");
    address a = makeAddr("a");
    address b = makeAddr("b");

    /// forge inspect src/vault/HuffSwapVault.sol:HuffSwapVault methodIdentifiers
    function _signatures() internal pure returns (string[FUNCTIONS] memory s) {
        s[0] = "MINIMUM_LIQUIDITY()";
        s[1] = "addLiquidity(address,address,uint256,uint256,uint256,uint256,uint256)";
        s[2] = "addLiquidityInternal(address,address,uint256,uint256,uint256,uint256,uint256)";
        s[3] = "allowance(address,address,uint256)";
        s[4] = "approve(address,uint256,uint256)";
        s[5] = "balanceOf(address,uint256)";
        s[6] = "deposit(address,uint256)";
        s[7] = "isOperator(address,address)";
        s[8] = "oracles(bytes32)";
        s[9] = "poolId(address,address)";
        s[10] = "pools(bytes32)";
        s[11] = "removeLiquidity(address,address,uint256,uint256,uint256,uint256)";
        s[12] = "removeLiquidityInternal(address,address,uint256,uint256,uint256,uint256)";
        s[13] = "setOperator(address,bool)";
        s[14] = "supportsInterface(bytes4)";
        s[15] = "swapExactIn(address[],uint256,uint256,address,uint256)";
        s[16] = "swapExactOut(address[],uint256,uint256,address,uint256)";
        s[17] = "swapExactOutFromInternal(address[],uint256,uint256,address,uint256)";
        s[18] = "swapExactOutInternal(address[],uint256,uint256,uint256)";
        s[19] = "swapExactOutToInternal(address[],uint256,uint256,uint256)";
        s[20] = "swapFromInternal(address[],uint256,uint256,address,uint256)";
        s[21] = "swapInternal(address[],uint256,uint256,uint256)";
        s[22] = "swapToInternal(address[],uint256,uint256,uint256)";
        s[23] = "totalSupply(uint256)";
        s[24] = "transfer(address,uint256,uint256)";
        s[25] = "transferFrom(address,address,uint256,uint256)";
        s[26] = "withdraw(address,uint256)";
        s[27] = "depositETH()";
        s[28] = "WETH()";
        s[29] = "flashSwapThenPay(address[],uint256,uint256,address,bytes,uint256)";
    }

    function setUp() public {
        _setUpVaults();
    }

    /// Zero arguments reach the body of every function and give what the reference gives.
    function test_everySelectorReachesItsBody() public {
        string[FUNCTIONS] memory s = _signatures();
        for (uint256 i; i < s.length; i++) {
            bytes4 sel = bytes4(keccak256(bytes(s[i])));
            _same(alice, bytes.concat(sel, new bytes(0xa0)));
            // well-formed arguments for the functions that take only static ones
            _same(alice, bytes.concat(sel, new bytes(0x120)));
        }
    }

    /// A selector outside the 30 reverts with empty data on both, wherever it lands in the hash table.
    function testFuzz_unknownSelectorRevertsEmpty(bytes4 sel, bytes memory args) public {
        string[FUNCTIONS] memory s = _signatures();
        for (uint256 i; i < s.length; i++) {
            vm.assume(sel != bytes4(keccak256(bytes(s[i]))));
        }
        bytes memory ret = _same(alice, bytes.concat(sel, args));
        assertEq(ret.length, 0);
        (bool ok, bytes memory data) = address(huff).call(bytes.concat(sel, args));
        assertFalse(ok);
        assertEq(data.length, 0);
    }

    /// The function lists of these suites, counted from the reference's ABI: every function, the ones that are not
    /// view or pure, and of those the ones that hold the lock (all but the four ledger-only ones). A function added to
    /// the reference and missing from a list fails here.
    function test_listsMatchTheAbi() public view {
        (uint256 all, uint256 mutating, uint256 ledgerOnly) = _countAbi();
        assertEq(ledgerOnly, 4, "ledger-only functions in the ABI");
        // this suite's lists are filled by index: an entry left out is empty, not short
        string[FUNCTIONS] memory s = _signatures();
        bytes[] memory calls = _valid();
        for (uint256 i; i < FUNCTIONS; i++) {
            assertGt(bytes(s[i]).length, 0, "HuffDispatchTest: _signatures() entry missing");
            assertGt(calls[i].length, 0, "HuffDispatchTest: _valid() entry missing");
        }
        assertEq(FUNCTIONS, all, "HuffDispatchTest: every function");
        assertEq(CALLVALUE_SELECTORS, all, "HuffCallvalueTest: every function");
        assertEq(STATIC_FUNCTIONS, mutating, "HuffStaticTest: the non-view functions");
        assertEq(REENTRANCY_FUNCTIONS, mutating, "HuffReentrancyTest: the non-view functions");
        assertEq(LOCKED_FUNCTIONS, mutating - ledgerOnly, "HuffLockTest: the lock-holding functions");
    }

    function _countAbi() internal view returns (uint256 all, uint256 mutating, uint256 ledgerOnly) {
        string memory json = vm.readFile(ARTIFACT);
        for (uint256 i; vm.keyExistsJson(json, _abiKey(i, "")); i++) {
            if (!_eq(vm.parseJsonString(json, _abiKey(i, ".type")), "function")) continue;
            all++;
            string memory mutability = vm.parseJsonString(json, _abiKey(i, ".stateMutability"));
            if (_eq(mutability, "view") || _eq(mutability, "pure")) continue;
            mutating++;
            if (_isLedgerOnly(vm.parseJsonString(json, _abiKey(i, ".name")))) ledgerOnly++;
        }
    }

    function _isLedgerOnly(string memory name) internal pure returns (bool) {
        return _eq(name, "transfer") || _eq(name, "transferFrom") || _eq(name, "approve") || _eq(name, "setOperator");
    }

    function _abiKey(uint256 i, string memory field) internal pure returns (string memory) {
        return string.concat(".abi[", vm.toString(i), "]", field);
    }

    function _eq(string memory x, string memory y) internal pure returns (bool) {
        return keccak256(bytes(x)) == keccak256(bytes(y));
    }

    function test_selectorWithTrailingGarbageStillRoutes() public {
        _same(alice, bytes.concat(IVault.MINIMUM_LIQUIDITY.selector, hex"deadbeef"));
        _same(alice, bytes.concat(IVault.totalSupply.selector, new bytes(0x20), hex"01"));
    }

    function test_shortSelectorRevertsEmpty() public {
        _same(alice, "");
        _same(alice, hex"a241de");
    }

    // ---- calldata one byte short of the static head

    function _valid() internal view returns (bytes[] memory c) {
        address[] memory path = new address[](2);
        path[0] = a;
        path[1] = b;
        c = new bytes[](FUNCTIONS);
        c[0] = abi.encodeCall(IVault.deposit, (a, 1));
        c[1] = abi.encodeCall(IVault.withdraw, (a, 1));
        c[2] = abi.encodeCall(IVault.transfer, (b, 1, 1));
        c[3] = abi.encodeCall(IVault.transferFrom, (alice, b, 1, 1));
        c[4] = abi.encodeCall(IVault.approve, (b, 1, 1));
        c[5] = abi.encodeCall(IVault.setOperator, (b, true));
        c[6] = abi.encodeCall(IVault.balanceOf, (alice, 1));
        c[7] = abi.encodeCall(IVault.allowance, (alice, b, 1));
        c[8] = abi.encodeCall(IVault.isOperator, (alice, b));
        c[9] = abi.encodeCall(IVault.totalSupply, (1));
        c[10] = abi.encodeCall(IVault.pools, (bytes32(uint256(1))));
        c[11] = abi.encodeCall(IVault.oracles, (bytes32(uint256(1))));
        c[12] = abi.encodeCall(IVault.poolId, (a, b));
        c[13] = abi.encodeCall(IVault.supportsInterface, (0x01ffc9a7));
        c[14] = abi.encodeCall(IVault.addLiquidity, (a, b, 1, 1, 0, 0, block.timestamp));
        c[15] = abi.encodeCall(IVault.addLiquidityInternal, (a, b, 1, 1, 0, 0, block.timestamp));
        c[16] = abi.encodeCall(IVault.removeLiquidity, (a, b, 1, 0, 0, block.timestamp));
        c[17] = abi.encodeCall(IVault.removeLiquidityInternal, (a, b, 1, 0, 0, block.timestamp));
        c[18] = abi.encodeCall(IVault.swapInternal, (path, 1, 0, block.timestamp));
        c[19] = abi.encodeCall(IVault.swapExactIn, (path, 1, 0, b, block.timestamp));
        c[20] = abi.encodeCall(IVault.swapToInternal, (path, 1, 0, block.timestamp));
        c[21] = abi.encodeCall(IVault.swapFromInternal, (path, 1, 0, b, block.timestamp));
        c[22] = abi.encodeCall(IVault.swapExactOut, (path, 1, type(uint256).max, b, block.timestamp));
        c[23] = abi.encodeCall(IVault.swapExactOutInternal, (path, 1, type(uint256).max, block.timestamp));
        c[24] = abi.encodeCall(IVault.swapExactOutToInternal, (path, 1, type(uint256).max, block.timestamp));
        c[25] = abi.encodeCall(IVault.swapExactOutFromInternal, (path, 1, type(uint256).max, b, block.timestamp));
        // empty data: its length word is the last word, so dropping a byte cuts it, not padding
        c[26] = abi.encodeCall(IVault.flashSwapThenPay, (path, 1, type(uint256).max, b, "", block.timestamp));
        // the last three have no arguments: test_oneByteShortRevertsEmptyOnEveryFunction skips them
        c[27] = abi.encodeCall(IVault.MINIMUM_LIQUIDITY, ());
        c[28] = abi.encodeCall(IVault.depositETH, ());
        c[29] = abi.encodeCall(IVault.WETH, ());
    }

    function _dropLastByte(bytes memory d) internal pure returns (bytes memory out) {
        out = new bytes(d.length - 1);
        for (uint256 i; i < out.length; i++) {
            out[i] = d[i];
        }
    }

    /// Solidity's decoder reverts with empty data when calldatasize < 4 + 32 * static arguments; so must Huff.
    function test_oneByteShortRevertsEmptyOnEveryFunction() public {
        bytes[] memory calls = _valid();
        for (uint256 i; i < calls.length - 3; i++) {
            bytes memory shortened = _dropLastByte(calls[i]);
            bytes memory ret = _same(alice, shortened);
            assertEq(ret.length, 0, "reference should revert empty");
            (bool ok, bytes memory data) = address(huff).call(shortened);
            assertFalse(ok, "short call succeeded");
            assertEq(data.length, 0, "short call returned data");
        }
    }

    /// The same valid calls still agree when complete.
    function test_validCallsAgree() public {
        bytes[] memory calls = _valid();
        for (uint256 i; i < calls.length; i++) {
            _same(alice, calls[i]);
        }
    }
}

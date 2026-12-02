// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {RemoveLemmas} from "./remove.t.sol";

/// Fuzzes the facts of EVM arithmetic that remove.t.sol assumes (RemoveLemmas). Each must hold for every input,
/// so that assuming it in a halmos check excludes no state; a failure here means a check assumes a false formula.
contract RemoveLemmasFuzzTest is Test, RemoveLemmas {
    function testFuzz_mulDiv(uint256 x, uint256 y, uint256 s) public pure {
        assertTrue(_mulDivLemmas(x, y, s));
    }

    /// k steers the inputs to the edges: x * y just below or just above 2^256, s right above x, a small x
    function testFuzz_mulDivEdges(uint256 x, uint112 y, uint256 s, uint8 k) public pure {
        uint256 yy = y;
        unchecked {
            if (yy != 0 && k % 3 == 0) x = type(uint256).max / yy + (k % 2);
            if (k % 5 == 0) s = x + (k % 7);
            if (k % 11 == 0) x = x % 1e30;
        }
        assertTrue(_mulDivLemmas(x, yy, s));
    }

    function testFuzz_twap(uint112 r0, uint112 r1, uint32 e) public pure {
        assertTrue(_twapLemmas(r0, r1, e));
    }

    function testFuzz_twapAny(uint256 r0, uint256 r1, uint256 e) public pure {
        assertTrue(_twapLemmas(r0, r1, e));
    }

    function test_mulDivZero() public pure {
        assertTrue(_mulDivLemmas(0, 0, 0));
        assertTrue(_mulDivLemmas(0, 5, 0));
        assertTrue(_mulDivLemmas(5, 0, 7));
        assertTrue(_mulDivLemmas(1 << 200, 1 << 56, 1 << 201));
        assertTrue(_mulDivLemmas(1 << 200, 1 << 55, (1 << 200) + 1));
        assertTrue(_twapLemmas(0, 0, 0));
        assertTrue(_twapLemmas(1, 0, 3));
    }
}

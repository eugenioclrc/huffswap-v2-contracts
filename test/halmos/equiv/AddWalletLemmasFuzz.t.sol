// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {AddWalletLemmas} from "./add-wallet.t.sol";

/// Fuzzes the facts of EVM arithmetic that add-wallet.t.sol assumes (AddWalletLemmas). Each must hold for every
/// input, so that assuming it in a halmos check excludes no state; a failure here means a check assumes a false
/// formula.
contract AddWalletLemmasFuzzTest is Test, AddWalletLemmas {
    uint256 internal constant M = (1 << 112) - 1; // type(uint112).max

    function testFuzz_flag(uint256 c, uint256 v) public pure {
        assertTrue(_lFlag(c, v));
    }

    function testFuzz_flag01(bool b, uint256 v) public pure {
        assertTrue(_lFlag(b ? 1 : 0, v));
    }

    function testFuzz_smallMulAny(uint256 x, uint256 y) public pure {
        assertTrue(_lSmallMul(x, y));
    }

    function testFuzz_smallMul(uint256 x, uint256 y) public pure {
        assertTrue(_lSmallMul(bound(x, 0, M), bound(y, 0, M)));
    }

    function testFuzz_smallMulEdges(uint8 i, uint8 j) public pure {
        uint256[6] memory v = [uint256(0), 1, 2, M - 1, M, M + 1];
        assertTrue(_lSmallMul(v[i % 6], v[j % 6]));
    }

    function testFuzz_pairAny(uint256 a, uint256 b, uint256 x, uint256 y) public pure {
        assertTrue(_lPair(a, b, x, y));
    }

    function testFuzz_pair(uint256 a, uint256 b, uint256 x, uint256 y) public pure {
        assertTrue(_lPair(bound(a, 0, M), bound(b, 0, M), bound(x, 0, M), bound(y, 0, M)));
    }

    function testFuzz_pairSmall(uint256 a, uint256 b, uint256 x, uint256 y) public pure {
        assertTrue(_lPair(bound(a, 0, 1000), bound(b, 0, 1000), bound(x, 0, 1000), bound(y, 0, 1000)));
    }

    /// b next to the q1 > b boundary of the lemma: q1 - 1, q1 and q1 + 1 (0, 0 and 1 when q1 is 0)
    function testFuzz_pairNear(uint256 a, uint256 y, uint256 x) public pure {
        a = bound(a, 0, M);
        x = bound(x, 1, M);
        y = bound(y, 1, M);
        uint256 q1 = a * y / x;
        for (uint256 k; k < 3; k++) {
            uint256 b = q1 + k;
            if (b >= 1) b -= 1;
            if (b > M) continue;
            assertTrue(_lPair(a, b, x, y));
        }
    }

    function testFuzz_mulCheckedAny(uint256 x, uint256 y) public pure {
        assertTrue(_lMulChecked(x, y));
    }

    function testFuzz_mulCheckedMid(uint256 x, uint256 y) public pure {
        assertTrue(_lMulChecked(bound(x, 0, 1 << 130), bound(y, 0, 1 << 135)));
    }

    function testFuzz_mulCheckedEdges(uint8 i, uint8 j) public pure {
        uint256[7] memory v = [uint256(0), 1, 2, 1 << 128, (1 << 128) - 1, type(uint256).max, 1 << 255];
        assertTrue(_lMulChecked(v[i % 7], v[j % 7]));
    }

    function testFuzz_twap(uint256 r0, uint256 r1, uint256 e) public pure {
        assertTrue(_lTwap(r0, r1, e));
    }

    function testFuzz_sqrt(uint256 x) public pure {
        assertTrue(_lSqrt(x));
    }

    function testFuzz_sel(bool b, uint256 a, uint256 c) public pure {
        assertEq(_sel(b ? 1 : 0, a, c), b ? a : c);
    }
}

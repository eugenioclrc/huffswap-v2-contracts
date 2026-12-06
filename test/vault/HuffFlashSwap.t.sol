// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {Vm} from "forge-std/Test.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";
import {IVault} from "./IVault.sol";
import {HuffSwapFixture} from "./HuffSwap.t.sol";
import {ConstructorFlashCaller, FlashCallee} from "./mocks.sol";

/// Records, per vault (msg.sender), what the callback sees: keccak256 of its calldata, pools() and oracles() of every
/// pool on the path, the vault's balances of path[0] and path[last], and to's balance of path[last]. Then approves
/// amountIn of path[0], so the call succeeds. One instance serves both vaults: the Swap logs carry the caller.
contract RecordingCallee is IHuffSwapFlashCallee {
    struct Record {
        bytes32 dataHash;
        /// abi.encode(reserve0, reserve1, blockTimestampLast, price0CumulativeLast, price1CumulativeLast) of each
        /// pool, first pool of the path first
        bytes pools;
        uint256 vaultIn;
        uint256 vaultOut;
        uint256 toOut;
    }

    address[] path;
    address to;
    mapping(address vault => Record) records;

    function setRoute(address[] calldata path_, address to_) external {
        path = path_;
        to = to_;
    }

    function record(address vault) external view returns (Record memory) {
        return records[vault];
    }

    function huffSwapFlashCallback(uint256 amountIn, bytes calldata) external {
        MockERC20 tokenIn = MockERC20(path[0]);
        MockERC20 tokenOut = MockERC20(path[path.length - 1]);
        records[msg.sender] = Record({
            dataHash: keccak256(msg.data),
            pools: _pools(IVault(msg.sender)),
            vaultIn: tokenIn.balanceOf(msg.sender),
            vaultOut: tokenOut.balanceOf(msg.sender),
            toOut: tokenOut.balanceOf(to)
        });
        tokenIn.approve(msg.sender, amountIn);
    }

    function _pools(IVault v) internal view returns (bytes memory out) {
        for (uint256 i; i + 1 < path.length; i++) {
            (address x, address y) = path[i] < path[i + 1] ? (path[i], path[i + 1]) : (path[i + 1], path[i]);
            bytes32 id = v.poolId(x, y);
            (uint112 r0, uint112 r1, uint32 t) = v.pools(id);
            (uint256 p0, uint256 p1) = v.oracles(id);
            out = bytes.concat(out, abi.encode(r0, r1, t, p0, p1));
        }
    }
}

/// A callee whose callback burns all the gas it gets (INVALID): no gasleft() branch.
contract GasBurningCallee is IHuffSwapFlashCallee {
    function huffSwapFlashCallback(uint256, bytes calldata) external pure {
        assembly {
            invalid()
        }
    }
}

/// flashSwapThenPay on both implementations: same success, return or revert data and vault logs (_same), and the same
/// state seen from inside the callback. Each call also asserts the outcome it should have, so two vaults that fail
/// the same way early never pass for coverage of the path behind that failure.
/// A callee whose callback returns n bytes (first word 1) and pays by the approval _fund gave it.
contract ReturningCallee {
    uint256 public n;

    function set(uint256 n_) external {
        n = n_;
    }

    fallback() external {
        uint256 len = n;
        assembly {
            for { let i := 0 } lt(i, len) { i := add(i, 0x20) } { mstore(i, not(0)) }
            mstore(0, 1)
            return(0, len)
        }
    }
}

contract HuffFlashSwapTest is HuffSwapFixture {
    error CalleeError(uint256 code);

    uint256 constant MAX = type(uint256).max;
    uint256 constant FUND = 100e18;
    uint256 constant STATIC_GAS = 1_000_000;
    uint256 constant OOG_GAS = 10_000_000;
    uint256 constant MID_OUT = 10e18;
    /// argument offsets (after the selector) in flashSwapThenPay's head
    uint256 constant TO_WORD = 0x60;
    uint256 constant DATA_OFFSET_WORD = 0x80;
    bytes4 constant TRANSFER_FROM_FAILED = 0x7939f424; // solady SafeTransferLib.TransferFromFailed()

    // ---- expected outcomes (of the reference; _same has checked that Huff matches it)

    function _ok(bytes memory ret) internal pure returns (uint256) {
        assertEq(ret.length, 32, "expected success");
        return abi.decode(ret, (uint256));
    }

    function _empty(bytes memory ret) internal pure {
        assertEq(ret.length, 0, "expected an empty revert");
    }

    // ---- helpers

    function _path(MockERC20 x, MockERC20 y) internal pure returns (address[] memory p) {
        p = new address[](2);
        (p[0], p[1]) = (address(x), address(y));
    }

    function _path(MockERC20 x, MockERC20 y, MockERC20 z) internal pure returns (address[] memory p) {
        p = new address[](3);
        (p[0], p[1], p[2]) = (address(x), address(y), address(z));
    }

    function _flash(address[] memory path, uint256 amountOut, address to, bytes memory data)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(IVault.flashSwapThenPay, (path, amountOut, MAX, to, data, block.timestamp));
    }

    /// A FlashCallee armed with mode and payload, paying from FUND of tokenIn (enough for both vaults). Its vault is
    /// used by run() alone, which this suite does not call: _same sends the call from the callee to each vault.
    function _callee(FlashCallee.Mode mode, bytes memory payload, MockERC20 tokenIn, MockERC20 tokenOut)
        internal
        returns (FlashCallee k)
    {
        k = new FlashCallee(address(sol));
        k.arm(mode, payload);
        k.setTokens(address(tokenIn), address(tokenOut), carol);
        deal(address(tokenIn), address(k), FUND);
    }

    function _recorder(address[] memory path) internal returns (RecordingCallee r) {
        r = new RecordingCallee();
        r.setRoute(path, carol);
        deal(path[0], address(r), FUND);
    }

    /// A copy of cd with the head or tail word at argument offset `at` set to value.
    function _withWord(bytes memory cd, uint256 at, uint256 value) internal pure returns (bytes memory out) {
        out = bytes.concat(cd);
        assembly ("memory-safe") {
            mstore(add(add(out, 0x24), at), value)
        }
    }

    function _word(bytes memory cd, uint256 at) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(cd, 0x24), at))
        }
    }

    function _prefix(bytes memory cd, uint256 n) internal pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; i++) {
            out[i] = cd[i];
        }
    }

    function _pattern(uint256 n) internal pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; i++) {
            out[i] = bytes1(uint8(i * 7 + 1));
        }
    }

    /// V2 getAmountIn.
    function _getIn(uint256 amountOut, uint256 rIn, uint256 rOut) internal pure returns (uint256) {
        return rIn * amountOut * 1000 / ((rOut - amountOut) * 997) + 1;
    }

    function _pid(MockERC20 x, MockERC20 y) internal view returns (bytes32) {
        return address(x) < address(y) ? sol.poolId(address(x), address(y)) : sol.poolId(address(y), address(x));
    }

    /// The reserves of the pool of x and y, x's first.
    function _reserves(MockERC20 x, MockERC20 y) internal view returns (uint256 rx, uint256 ry) {
        (uint112 r0, uint112 r1,) = sol.pools(_pid(x, y));
        (rx, ry) = address(x) < address(y) ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// The record of the pool of x and y after a hop of amountIn x for amountOut y in this block, written from its
    /// state now: reserves moved, accumulators advanced at the reserves before the hop.
    function _poolAfterHop(MockERC20 x, MockERC20 y, uint256 amountIn, uint256 amountOut)
        internal
        view
        returns (bytes memory)
    {
        bytes32 id = _pid(x, y);
        (uint112 r0, uint112 r1, uint32 t) = sol.pools(id);
        (uint256 p0, uint256 p1) = sol.oracles(id);
        uint256 elapsed = uint32(block.timestamp) - t;
        assertEq(elapsed, 1, "one second since the pool's last write");
        p0 += (uint256(r1) << 112) / r0 * elapsed;
        p1 += (uint256(r0) << 112) / r1 * elapsed;
        (uint256 n0, uint256 n1) = address(x) < address(y)
            ? (uint256(r0) + amountIn, uint256(r1) - amountOut)
            : (uint256(r0) - amountOut, uint256(r1) + amountIn);
        return abi.encode(uint112(n0), uint112(n1), uint32(block.timestamp), p0, p1);
    }

    // ---- the decoder

    /// The ABI decoder's checks of `bytes data`, offsets into the head, truncation and trailing bytes. The base
    /// call's data is 32 bytes, so its calldata ends where data ends.
    function test_sameMalformedBytes() public {
        FlashCallee k = _callee(FlashCallee.Mode.Approve, "", b, a);
        bytes memory base = _flash(_path(b, a), 1e18, carol, _pattern(32));
        _ok(_same(address(k), base));

        uint256[3] memory huge = [uint256(type(uint64).max), uint256(1) << 64, MAX];
        uint256 dataPos = _word(base, DATA_OFFSET_WORD);
        for (uint256 i; i < 3; i++) {
            _empty(_same(address(k), _withWord(base, DATA_OFFSET_WORD, huge[i])));
            _empty(_same(address(k), _withWord(base, dataPos, huge[i]))); // the length
        }
        _empty(_same(address(k), _withWord(base, dataPos, 33))); // ends 1 byte past calldatasize
        // an offset that wraps the sum: off + 0x24 is 0 when off = MAX - 0x23, so only the 2^64 bound rejects it
        _empty(_same(address(k), _withWord(base, DATA_OFFSET_WORD, MAX - 0x23)));

        // offsets into the head: the length is the word there
        _ok(_same(address(k), _withWord(base, DATA_OFFSET_WORD, 0x00))); // 0xc0, the path offset: ends in the path
        _empty(_same(address(k), _withWord(base, DATA_OFFSET_WORD, 0x20))); // amountOut, 1e18: past the end
        _ok(_same(address(k), _withWord(base, DATA_OFFSET_WORD, _word(base, 0x00)))); // the path's length, 2

        // truncated at every word boundary: the selector alone, the head, the head complete (0xc4), the tails
        for (uint256 n = 4; n < base.length; n += 32) {
            _empty(_same(address(k), _prefix(base, n)));
        }

        _ok(_same(address(k), bytes.concat(base, hex"ff")));
        _ok(_same(address(k), bytes.concat(base, bytes32(MAX))));
        _agree();
    }

    /// Non-zero padding after a 33-byte data and non-zero bytes after it: the callback still gets the canonical
    /// encoding, padding zeroed.
    function test_sameDirtyPaddingAndTrailingBytes() public {
        address[] memory path = _path(b, a);
        RecordingCallee r = _recorder(path);
        bytes memory data = _pattern(33);
        bytes memory cd = _flash(path, 1e18, carol, data);
        uint256 padStart = 4 + _word(cd, DATA_OFFSET_WORD) + 0x20 + 33;
        for (uint256 i = padStart; i < cd.length; i++) {
            cd[i] = 0xff;
        }
        uint256 amountIn = _ok(_same(address(r), bytes.concat(cd, bytes32(MAX))));
        bytes32 want = keccak256(abi.encodeCall(IHuffSwapFlashCallee.huffSwapFlashCallback, (amountIn, data)));
        assertEq(r.record(address(sol)).dataHash, want);
        assertEq(r.record(address(huff)).dataHash, want);
    }

    function test_sameCallValue() public {
        FlashCallee k = _callee(FlashCallee.Mode.Approve, "", b, a);
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        _empty(_sameValue(address(k), 1, cd));
        _ok(_same(address(k), cd));
    }

    /// A static call reaches the lock (the same call succeeds as a call) and halts there on both vaults.
    function test_sameStaticCall() public {
        FlashCallee k = _callee(FlashCallee.Mode.Approve, "", b, a);
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        vm.prank(address(k));
        (bool okS, bytes memory retS) = address(sol).staticcall{gas: STATIC_GAS}(cd);
        vm.prank(address(k));
        (bool okH, bytes memory retH) = address(huff).staticcall{gas: STATIC_GAS}(cd);
        assertFalse(okS);
        assertFalse(okH);
        assertEq(retS, "");
        assertEq(retH, "");
        _ok(_same(address(k), cd));
    }

    function test_sameDirtyTo() public {
        FlashCallee k = _callee(FlashCallee.Mode.Approve, "", b, a);
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        _empty(_same(address(k), _withWord(cd, TO_WORD, uint256(1) << 160 | uint160(carol))));
        _empty(_same(address(k), _withWord(cd, TO_WORD, MAX << 160 | uint160(carol))));
        _ok(_same(address(k), cd));
    }

    // ---- the callback

    /// The callback's calldata, byte for byte, for data lengths around the word size.
    function test_sameCallbackCalldata() public {
        address[] memory path = _path(b, a);
        RecordingCallee r = _recorder(path);
        uint256[7] memory lengths = [uint256(0), 1, 31, 32, 33, 100, 1000];
        for (uint256 i; i < lengths.length; i++) {
            bytes memory data = _pattern(lengths[i]);
            uint256 amountIn = _ok(_same(address(r), _flash(path, 1e18, carol, data)));
            bytes32 want = keccak256(abi.encodeCall(IHuffSwapFlashCallee.huffSwapFlashCallback, (amountIn, data)));
            assertEq(r.record(address(sol)).dataHash, want);
            assertEq(r.record(address(huff)).dataHash, want);
        }
        _agree();
    }

    /// Inside the callback of a 2-hop flash swap: both pools written, their accumulators advanced at the reserves
    /// before the swap, the output already at `to`, path[0] not yet paid. A port that calls back too early fails here.
    function test_sameMidCallbackState() public {
        // skew both pools so the two prices differ, then one second before the flash swap
        _ok(_same(alice, abi.encodeCall(IVault.swapInternal, (_path(a, b, c), 100e18, 0, block.timestamp))));
        vm.warp(block.timestamp + 1);

        address[] memory path = _path(a, b, c);
        (uint256 amountIn, bytes memory wantPools) = _wantTwoHops(MID_OUT);
        uint256 vaultA = a.balanceOf(address(sol));
        uint256 vaultC = c.balanceOf(address(sol));
        assertEq(a.balanceOf(address(huff)), vaultA);
        assertEq(c.balanceOf(address(huff)), vaultC);

        RecordingCallee r = _recorder(path);
        (uint256 toBefore, uint256 got) = _sameRecorded(r, c, _flash(path, MID_OUT, carol, ""));
        assertEq(got, amountIn);

        RecordingCallee.Record memory s = r.record(address(sol));
        assertEq(s.pools, wantPools, "pools written, accumulators at the pre-swap reserves");
        assertEq(s.toOut, toBefore + MID_OUT, "output already at to");
        assertEq(s.vaultOut, vaultC - MID_OUT, "output already left the vault");
        assertEq(s.vaultIn, vaultA, "path[0] not paid yet");
        _agree();
    }

    /// The amountIn and the expected pool records of a flash swap of amountOut c along [a, b, c], from the pools now.
    function _wantTwoHops(uint256 amountOut) internal view returns (uint256 amountIn, bytes memory pools) {
        (uint256 rbBC, uint256 rcBC) = _reserves(b, c);
        uint256 midB = _getIn(amountOut, rbBC, rcBC);
        (uint256 raAB, uint256 rbAB) = _reserves(a, b);
        amountIn = _getIn(midB, raAB, rbAB);
        pools = bytes.concat(_poolAfterHop(a, b, amountIn, midB), _poolAfterHop(b, c, midB, amountOut));
    }

    /// _same from the recording callee, then its two records agree. `to` (carol) is shared, so each vault's call starts
    /// from what the call before it left: its balance of tokenOut is compared as the change in each call. Returns that
    /// balance before the reference's call and the amountIn returned.
    function _sameRecorded(RecordingCallee r, MockERC20 tokenOut, bytes memory cd)
        internal
        returns (uint256 toBeforeS, uint256 amountIn)
    {
        toBeforeS = tokenOut.balanceOf(carol);
        (bool okS, bytes memory retS, Vm.Log[] memory logsS) = _call(sol, address(r), cd);
        uint256 toBeforeH = tokenOut.balanceOf(carol);
        (bool okH, bytes memory retH, Vm.Log[] memory logsH) = _call(huff, address(r), cd);
        _assertSame(okS, retS, logsS, okH, retH, logsH);
        amountIn = _ok(retS);

        RecordingCallee.Record memory s = r.record(address(sol));
        RecordingCallee.Record memory h = r.record(address(huff));
        assertEq(h.dataHash, s.dataHash, "callback calldata");
        assertEq(h.pools, s.pools, "pools and oracles");
        assertEq(h.vaultIn, s.vaultIn, "vault's path[0]");
        assertEq(h.vaultOut, s.vaultOut, "vault's path[last]");
        assertEq(h.toOut - toBeforeH, s.toOut - toBeforeS, "to's path[last]");
    }

    /// The callee's revert data reaches the caller whole: custom error, Error(string), empty, Panic(0x01), and a
    /// 1,001-byte payload.
    function test_sameRevertBubbling() public {
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        bytes memory custom = abi.encodeWithSelector(CalleeError.selector, 42);
        bytes memory long = _pattern(1001);

        FlashCallee k = _callee(FlashCallee.Mode.RevertCustom, custom, b, a);
        assertEq(_same(address(k), cd), custom);
        k.arm(FlashCallee.Mode.RevertString, "");
        assertEq(_same(address(k), cd), abi.encodeWithSignature("Error(string)", "FlashCallee"));
        k.arm(FlashCallee.Mode.RevertEmpty, "");
        _empty(_same(address(k), cd));
        k.arm(FlashCallee.Mode.Panic, "");
        assertEq(_same(address(k), cd), abi.encodeWithSignature("Panic(uint256)", 0x01));
        k.arm(FlashCallee.Mode.RevertCustom, long);
        assertEq(_same(address(k), cd), long);
        _agree();
    }

    /// A caller with no code, and one under construction, cannot be called back: an empty revert on both vaults.
    function test_sameEoaAndConstructorCaller() public {
        _empty(_same(alice, _flash(_path(b, a), 1e18, carol, "")));

        ConstructorFlashCaller ks = new ConstructorFlashCaller(address(sol), _path(b, a), 1e18, carol);
        ConstructorFlashCaller kh = new ConstructorFlashCaller(address(huff), _path(b, a), 1e18, carol);
        assertFalse(ks.ok());
        assertFalse(kh.ok());
        assertEq(ks.ret(), "");
        assertEq(kh.ret(), "");
        _agree();
    }

    /// Payment is the pull alone: a transfer is not a payment, an approval one short fails, a transfer plus an
    /// approval pays twice (the transfer is a donation), and a third party's wei sent during the callback is one too.
    function test_samePaymentFailures() public {
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        FlashCallee k = _callee(FlashCallee.Mode.TransferOnly, "", b, a);
        assertEq(_same(address(k), cd), abi.encodePacked(TRANSFER_FROM_FAILED));
        k.arm(FlashCallee.Mode.Underpay, "");
        assertEq(_same(address(k), cd), abi.encodePacked(TRANSFER_FROM_FAILED));

        uint256 vaultB = b.balanceOf(address(sol));
        k.arm(FlashCallee.Mode.TransferAndApprove, "");
        uint256 amountIn = _ok(_same(address(k), cd));
        assertEq(b.balanceOf(address(sol)), vaultB + 2 * amountIn);
        assertEq(b.balanceOf(address(huff)), vaultB + 2 * amountIn);

        k.arm(FlashCallee.Mode.ThirdPartyWei, "");
        _ok(_same(address(k), cd));
        _agree();
    }

    /// A callback that returns n bytes, from none to 100,000, then pays: the return data is ignored, on both vaults.
    function test_calleeReturnsDataThenPays() public {
        ReturningCallee k = new ReturningCallee();
        _fund(address(b), address(k), FUND);
        uint256[9] memory sizes = [uint256(0), 1, 4, 31, 32, 33, 64, 1000, 100000];
        for (uint256 i; i < sizes.length; i++) {
            k.set(sizes[i]);
            _ok(_same(address(k), _flash(_path(b, a), 1e18, carol, _pattern(i * 13))));
        }
        _agree();
    }

    /// A path element with bit 160 set reverts empty, even when amountOut is 0 (the element is read before the amount
    /// is checked); then the revert order after the decoder: Overflow, InsufficientLiquidity, Expired, and a bad data
    /// offset beating Expired.
    function test_dirtyPathElementsAndOverflow() public {
        FlashCallee k = _callee(FlashCallee.Mode.Approve, "", a, c);
        address[] memory p3 = _path(a, b, c);
        bytes memory good = _flash(p3, 1e18, carol, hex"aabb");
        _ok(_same(address(k), good));
        uint256 pathPos = _word(good, 0x00);
        for (uint256 i; i < 3; i++) {
            bytes memory cd = bytes.concat(good);
            cd[4 + pathPos + 0x20 + 0x20 * i + 11] = 0x01; // bit 160 of element i
            _empty(_same(address(k), cd));
        }
        bytes memory zero = _flash(p3, 0, carol, "");
        bytes memory dirtyZero = bytes.concat(zero);
        dirtyZero[4 + _word(zero, 0x00) + 0x20 + 0x40 + 11] = 0x01;
        _empty(_same(address(k), dirtyZero));
        assertEq(bytes4(_same(address(k), zero)), bytes4(keccak256("InsufficientOutputAmount()")));

        (, uint256 rc) = _reserves(b, c);
        assertEq(bytes4(_same(address(k), _flash(p3, rc - 1, carol, ""))), bytes4(keccak256("Overflow()")));
        assertEq(bytes4(_same(address(k), _flash(p3, rc, carol, ""))), bytes4(keccak256("InsufficientLiquidity()")));

        bytes memory expired =
            abi.encodeCall(IVault.flashSwapThenPay, (p3, 1e18, MAX, address(sol), "", block.timestamp - 1));
        assertEq(bytes4(_same(address(k), expired)), bytes4(keccak256("Expired()")));
        expired = _withWord(expired, DATA_OFFSET_WORD, uint256(1) << 64);
        _empty(_same(address(k), expired));
        _agree();
    }

    // ---- out of gas, a unit test: the gas left after the callback differs between the vaults

    /// A callee that burns all its gas: the call reverts with empty data on both vaults, after the callback (most
    /// of the gas is gone, so no check before it failed).
    function test_outOfGasCalleeRevertsEmpty() public {
        GasBurningCallee burner = new GasBurningCallee();
        bytes memory cd = _flash(_path(b, a), 1e18, carol, "");
        for (uint256 i; i < 2; i++) {
            HuffSwapVault v = i == 0 ? sol : huff;
            uint256 before = gasleft();
            vm.prank(address(burner));
            (bool ok, bytes memory ret) = address(v).call{gas: OOG_GAS}(cd);
            uint256 used = before - gasleft();
            assertFalse(ok);
            assertEq(ret, "");
            assertGt(used, OOG_GAS * 9 / 10, "the callback burned the gas");
        }
    }
}

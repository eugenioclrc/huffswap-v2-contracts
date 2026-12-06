// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {IVault} from "../vault/IVault.sol";
import {FeeOnTransferToken, FlashCallee, HookToken, WETH9, etchWETH} from "../vault/mocks.sol";
import {deployVault} from "../Deploy.sol";
import {HookScript} from "./HookScript.sol";

/// Performs the SAME random action on the Solidity reference and on the Huff port and records the first
/// difference in success, return or revert data, or vault logs (the handler never reverts: a mismatch
/// is only visible through `failure`). Both vaults share the tokens, so every wallet pull is funded twice.
/// Four tokens: a hook token that, while armed, calls back into the vault each time a vault moves it (HookScript
/// scripts the call), a plain one, the WETH both vaults wrap into (so depositETH feeds the same ledger and pools as
/// any token) and a fee-on-transfer one; pools exist for every pair of them. A contract actor, `flash`, calls
/// flashSwapThenPay and answers the vaults' callback as its script says.
contract EquivalenceHandler is HookScript {
    HuffSwapVault public sol;
    HuffSwapVault public huff;
    MockERC20[4] public tokens;
    address[3] public actors = [makeAddr("A"), makeAddr("B"), makeAddr("C")];
    /// The flash swap caller: one contract for both vaults, so that both name the same sender in their logs and
    /// ledger. The handler pranks it and calls each vault itself (run() is not used). It holds no standing ERC-20
    /// approval: its script approves inside the callback, so paying by transfer alone fails as it should.
    FlashCallee public flash = new FlashCallee(address(0));
    uint256[6] internal pairLo;
    uint256[6] internal pairHi;

    string public failure;
    mapping(bytes32 => uint256) public calls;
    /// tokens sent straight to a vault belong to nobody, and are the same for both
    mapping(address => uint256) public donated;

    constructor(HuffSwapVault sol_, HuffSwapVault huff_) {
        (sol, huff) = (sol_, huff_);
        for (uint256 i; i < 4; i++) {
            if (i == 2) {
                tokens[i] = MockERC20(WETH9); // already etched, no initialize
                continue;
            }
            MockERC20 t = i == 0
                ? MockERC20(address(new HookToken()))
                : i == 3 ? MockERC20(address(new FeeOnTransferToken())) : new MockERC20();
            t.initialize("T", "T", 18);
            tokens[i] = t;
        }
        hook = HookToken(address(tokens[0]));
        hook.register(address(sol), address(huff));
        vm.deal(address(hook), 100 ether); // a scripted depositETH sends up to 1 ether
        uint256 k;
        for (uint256 i; i < 4; i++) {
            for (uint256 j = i + 1; j < 4; j++) {
                (pairLo[k], pairHi[k]) = address(tokens[i]) < address(tokens[j]) ? (i, j) : (j, i);
                k++;
            }
        }
        for (uint256 a; a < 4; a++) {
            vm.startPrank(a < 3 ? actors[a] : address(hook)); // a scripted deposit or wallet swap pulls from the hook
            for (uint256 i; i < 4; i++) {
                tokens[i].approve(address(sol), type(uint256).max);
                tokens[i].approve(address(huff), type(uint256).max);
            }
            vm.stopPrank();
        }
        _seed();
    }

    /// Every actor starts with internal balances and the first two actors with shares of every pool, so
    /// the campaign reaches the successful paths of liquidity and swaps instead of reverting on empty pools.
    function _seed() internal {
        for (uint256 a; a < 3; a++) {
            for (uint256 i; i < 4; i++) {
                _fund(actors[a], tokens[i], 1e25);
                _both("seed", actors[a], abi.encodeCall(IVault.deposit, (address(tokens[i]), 1e25)));
            }
        }
        for (uint256 k; k < 6; k++) {
            (address lo, address hi) = (address(tokens[pairLo[k]]), address(tokens[pairHi[k]]));
            _both("seed", actors[0], abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 3e23, 3e23, 0, 0, block.timestamp)));
            _both("seed", actors[1], abi.encodeCall(IVault.addLiquidityInternal, (lo, hi, 1e23, 1e23, 0, 0, block.timestamp)));
        }
        // the hook token: a wallet, internal balances of every id, C's operator approval and B's finite allowance of
        // every id (tokens and LP shares), so that its transfer and transferFrom have something to move
        for (uint256 i; i < 4; i++) {
            _fund(address(hook), tokens[i], 1e24);
        }
        for (uint256 i; i < 10; i++) {
            _both("seed", actors[1], abi.encodeCall(IVault.approve, (address(hook), _anyId(i), 1e24)));
            _both("seed", actors[0], abi.encodeCall(IVault.transfer, (address(hook), _anyId(i), i < 4 ? 1e24 : 3e22)));
        }
        _both("seed", actors[2], abi.encodeCall(IVault.setOperator, (address(hook), true)));
        // the flash actor: internal balances of every token, which its ledger-call script spends
        for (uint256 i; i < 4; i++) {
            _both("seed", actors[0], abi.encodeCall(IVault.transfer, (address(flash), _tid(i), 1e24)));
        }
    }

    // ------------------------------------------------------------ views for the invariants

    function poolIdAt(uint256 k) public view returns (bytes32) {
        return sol.poolId(address(tokens[pairLo[k]]), address(tokens[pairHi[k]]));
    }

    /// the 4 token ids followed by the 6 pool (LP) ids
    function ids() external view returns (uint256[] memory out) {
        out = new uint256[](10);
        for (uint256 i; i < 4; i++) {
            out[i] = uint256(uint160(address(tokens[i])));
        }
        for (uint256 k; k < 6; k++) {
            out[4 + k] = uint256(poolIdAt(k));
        }
    }

    function poolTokens(uint256 k) external view returns (address, address) {
        return (address(tokens[pairLo[k]]), address(tokens[pairHi[k]]));
    }

    // ------------------------------------------------------------ comparison

    function _fail(string memory op, string memory why) internal override {
        if (bytes(failure).length == 0) failure = string.concat(op, ": ", why);
    }

    function _call(HuffSwapVault v, address from, uint256 value, bytes memory data)
        private
        returns (bool ok, bytes memory ret, Vm.Log[] memory logs)
    {
        vm.deal(from, value);
        vm.recordLogs();
        vm.prank(from);
        (ok, ret) = address(v).call{value: value}(data);
        logs = vm.getRecordedLogs();
    }

    /// The same call on both vaults; records success, return data and vault logs differences.
    function _both(string memory op, address from, bytes memory data) internal {
        _bothValue(op, from, 0, 0, data);
    }

    /// _both for an action that moves `from`'s internal balance of id `moved` around its token calls
    function _both(string memory op, address from, uint256 moved, bytes memory data) internal {
        _bothValue(op, from, 0, moved, data);
    }

    /// _both with ETH attached: `from` holds exactly `value` before each call.
    /// The hook token is armed once, before both calls, with the call its script makes for this action.
    /// Returns the reference's outcome.
    function _bothValue(string memory op, address from, uint256 value, uint256 moved, bytes memory data)
        internal
        returns (bool okS, bytes memory retS)
    {
        _record();
        bool aims = _hookArm(from, moved);
        Vm.Log[] memory logsS;
        (okS, retS, logsS) = _call(sol, from, value, data);
        (bool okH, bytes memory retH, Vm.Log[] memory logsH) = _call(huff, from, value, data);
        calls[keccak256(abi.encode(op, okS))]++;
        _hookSettle(op, aims);
        _compare(op, okS, retS, logsS, okH, retH, logsH);
    }

    function _compare(
        string memory op,
        bool okS,
        bytes memory retS,
        Vm.Log[] memory logsS,
        bool okH,
        bytes memory retH,
        Vm.Log[] memory logsH
    ) internal {
        if (okS != okH) return _fail(op, "success differs");
        if (keccak256(retS) != keccak256(retH)) return _fail(op, "return or revert data differs");
        if (logsS.length != logsH.length) return _fail(op, "log count differs");
        for (uint256 i; i < logsS.length; i++) {
            if (logsS[i].emitter != address(sol)) continue;
            if (logsH[i].emitter != address(huff)) return _fail(op, "log emitter differs");
            if (keccak256(abi.encode(logsS[i].topics, logsS[i].data)) != keccak256(abi.encode(logsH[i].topics, logsH[i].data))) {
                return _fail(op, "log differs");
            }
        }
    }

    // ------------------------------------------------------------ helpers

    function _reference() internal view override returns (HuffSwapVault) {
        return sol;
    }

    function _port() internal view override returns (HuffSwapVault) {
        return huff;
    }

    function _actor(uint8 i) internal view override returns (address) {
        return actors[i % 3];
    }

    /// an actor or, one time in four, the hook token: the spender of approve and setOperator
    function _spender(uint8 i) internal view returns (address) {
        return i % 4 == 3 ? address(hook) : _actor(i);
    }

    function _tid(uint256 i) internal view returns (uint256) {
        return uint256(uint160(address(tokens[i % 4])));
    }

    /// any id the vault knows: a token or a pool
    function _anyId(uint256 i) internal view override returns (uint256) {
        i %= 10;
        return i < 4 ? _tid(i) : uint256(poolIdAt(i - 4));
    }

    /// wallet funds for both vaults: every pull runs twice
    function _fund(address who, MockERC20 t, uint256 amount) internal {
        deal(address(t), who, t.balanceOf(who) + 2 * amount);
    }

    /// an amount to spend from the owner's internal balance of id: a round number, a share of the balance
    /// (up to 120%, so some calls overdraw), or any bounded number (dust and edge values included)
    function _amount(uint256 raw, address owner, uint256 id) internal view override returns (uint256) {
        uint256 kind = raw % 4;
        if (kind == 0) return _round(raw);
        if (kind == 3) return bound(raw >> 8, 0, 1e24);
        return sol.balanceOf(owner, id) * ((raw >> 8) % (kind == 1 ? 101 : 121)) / 100;
    }

    /// an amount to pull from a wallet
    function _pull(uint256 raw) internal pure returns (uint256) {
        return raw % 4 == 3 ? bound(raw >> 8, 0, 1e24) : _round(raw);
    }

    /// 1 to 1e6 whole tokens
    function _round(uint256 raw) internal pure returns (uint256) {
        return ((raw >> 8) % 1e6 + 1) * 1e18;
    }

    /// no limit most of the time, otherwise a limit that the trade may or may not meet
    function _min(uint256 raw) internal pure returns (uint256) {
        return raw % 4 == 0 ? ((raw >> 8) % 1e6) * 1e17 : 0;
    }

    function _deadline(uint256 raw) internal view returns (uint256) {
        return raw % 16 == 7 ? block.timestamp - 1 : block.timestamp;
    }

    /// a path of 2 to 4 elements: hops between different tokens, except one path in eight, which is drawn
    /// freely (repeated tokens, so hops without a pool)
    function _path(uint256 seed) internal view returns (address[] memory path) {
        path = new address[](2 + seed % 3);
        bool free = (seed >> 4) % 8 == 0;
        uint256 at = (seed >> 8) % 4;
        for (uint256 i; i < path.length; i++) {
            path[i] = address(tokens[at]);
            at = free ? (seed >> (16 + 8 * i)) % 4 : (at + 1 + (seed >> (16 + 8 * i)) % 3) % 4;
        }
    }

    // ------------------------------------------------------------ ledger actions

    function deposit(uint8 who, uint8 tok, uint256 raw) external {
        address a = _actor(who);
        uint256 amount = _pull(raw);
        _fund(a, tokens[tok % 4], amount);
        _both("deposit", a, _tid(tok), abi.encodeCall(IVault.deposit, (address(tokens[tok % 4]), amount)));
    }

    function withdraw(uint8 who, uint256 id, uint256 raw) external {
        address a = _actor(who);
        bytes memory data = abi.encodeCall(IVault.withdraw, (address(tokens[id % 4]), _amount(raw, a, _tid(id))));
        _both("withdraw", a, _tid(id), data);
    }

    function transfer(uint8 from, uint8 to, uint256 idSeed, uint256 raw) external {
        address f = _actor(from);
        uint256 id = _anyId(idSeed);
        uint8 k = to % 5; // an actor, address(0) (InvalidReceiver) or the hook token
        address r = k == 3 ? address(0) : k == 4 ? address(hook) : _actor(k);
        _both("transfer", f, abi.encodeCall(IVault.transfer, (r, id, _amount(raw, f, id))));
    }

    function transferFrom(uint8 caller, uint8 owner, uint8 to, uint256 idSeed, uint256 raw) external {
        address o = _actor(owner);
        uint256 id = _anyId(idSeed);
        _both(
            "transferFrom",
            _actor(caller),
            abi.encodeCall(IVault.transferFrom, (o, to % 4 == 3 ? address(0) : _actor(to), id, _amount(raw, o, id)))
        );
    }

    function approve(uint8 owner, uint8 spender, uint256 idSeed, uint256 raw) external {
        uint256 amount = raw % 5 == 0 ? type(uint256).max : bound(raw >> 8, 0, 1e24);
        _both("approve", _actor(owner), abi.encodeCall(IVault.approve, (_spender(spender), _anyId(idSeed), amount)));
    }

    function setOperator(uint8 owner, uint8 spender, bool approved) external {
        _both("setOperator", _actor(owner), abi.encodeCall(IVault.setOperator, (_spender(spender), approved)));
    }

    // ------------------------------------------------------------ liquidity

    function addLiquidity(uint8 who, uint8 pair, uint256 raw0, uint256 raw1, uint256 minRaw, bool wallet, uint8 flip)
        external
    {
        address a = _actor(who);
        (MockERC20 t0, MockERC20 t1) = _pair(pair, flip);
        uint256 d0 = _amount(raw0, a, uint256(uint160(address(t0))));
        uint256 d1 = _amount(raw1, a, uint256(uint160(address(t1))));
        if (wallet) {
            _fund(a, t0, d0);
            _fund(a, t1, d1);
        }
        bytes memory data = _addData(wallet, t0, t1, d0, d1, minRaw);
        _both(wallet ? "addLiquidity" : "addLiquidityInternal", a, uint256(sol.poolId(address(t0), address(t1))), data);
    }

    function _addData(bool wallet, MockERC20 t0, MockERC20 t1, uint256 d0, uint256 d1, uint256 minRaw)
        internal
        view
        returns (bytes memory)
    {
        uint256 m0 = minRaw % 4 == 0 ? d0 * ((minRaw >> 8) % 60) / 100 : 0;
        uint256 m1 = minRaw % 4 == 1 ? d1 * ((minRaw >> 8) % 60) / 100 : 0;
        uint256 dl = _deadline(minRaw >> 16);
        return wallet
            ? abi.encodeCall(IVault.addLiquidity, (address(t0), address(t1), d0, d1, m0, m1, dl))
            : abi.encodeCall(IVault.addLiquidityInternal, (address(t0), address(t1), d0, d1, m0, m1, dl));
    }

    function removeLiquidity(uint8 who, uint8 pair, uint256 raw, bool wallet, uint8 flip) external {
        address a = _actor(who);
        (MockERC20 t0, MockERC20 t1) = _pair(pair, flip);
        uint256 lp = uint256(sol.poolId(address(t0), address(t1)));
        bytes memory data = _removeData(wallet, t0, t1, _amount(raw, a, lp), raw);
        _both(wallet ? "removeLiquidity" : "removeLiquidityInternal", a, lp, data);
    }

    function _removeData(bool wallet, MockERC20 t0, MockERC20 t1, uint256 shares, uint256 raw)
        internal
        view
        returns (bytes memory)
    {
        uint256 m = _min(raw >> 16);
        uint256 dl = _deadline(raw >> 32);
        return wallet
            ? abi.encodeCall(IVault.removeLiquidity, (address(t0), address(t1), shares, m, 0, dl))
            : abi.encodeCall(IVault.removeLiquidityInternal, (address(t0), address(t1), shares, m, 0, dl));
    }

    /// the pair in sorted order, or flipped one time in eight (the reference then reverts, and so must Huff)
    function _pair(uint8 pair, uint8 flip) internal view override returns (MockERC20 t0, MockERC20 t1) {
        uint256 k = pair % 6;
        (t0, t1) = (tokens[pairLo[k]], tokens[pairHi[k]]);
        if (flip % 8 == 0) (t0, t1) = (t1, t0);
    }

    // ------------------------------------------------------------ swaps

    function swapInternal(uint8 who, uint256 pathSeed, uint256 raw, uint256 minOut) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        _both(
            "swapInternal",
            a,
            abi.encodeCall(
                IVault.swapInternal,
                (path, _amount(raw, a, uint256(uint160(path[0]))), _min(minOut), _deadline(raw >> 64))
            )
        );
    }

    function swapExactIn(uint8 who, uint8 to, uint256 pathSeed, uint256 raw, uint256 minOut) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        uint256 amount = _pull(raw);
        _fund(a, MockERC20(path[0]), amount);
        _both(
            "swapExactIn",
            a,
            abi.encodeCall(
                IVault.swapExactIn,
                (path, amount, _min(minOut), to % 4 == 3 ? address(0) : _actor(to), _deadline(raw >> 64))
            )
        );
    }

    function swapToInternal(uint8 who, uint256 pathSeed, uint256 raw, uint256 minOut) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        uint256 amount = _pull(raw);
        _fund(a, MockERC20(path[0]), amount);
        _both(
            "swapToInternal",
            a,
            uint256(uint160(path[path.length - 1])),
            abi.encodeCall(
                IVault.swapToInternal, (path, amount, _min(minOut), _deadline(raw >> 64))
            )
        );
    }

    function swapFromInternal(uint8 who, uint8 to, uint256 pathSeed, uint256 raw, uint256 minOut) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        _both(
            "swapFromInternal",
            a,
            uint256(uint160(path[0])),
            abi.encodeCall(
                IVault.swapFromInternal,
                (
                    path,
                    _amount(raw, a, uint256(uint160(path[0]))),
                    _min(minOut),
                    to % 4 == 3 ? address(0) : _actor(to),
                    _deadline(raw >> 64)
                )
            )
        );
    }

    // ------------------------------------------------------------ exact-output swaps

    /// a small amount to receive: whole tokens up to 1000, dust, or any amount up to 1e21 (zero included)
    function _amountOut(uint256 raw) internal pure returns (uint256) {
        uint256 kind = raw % 4;
        if (kind == 0) return ((raw >> 8) % 1000 + 1) * 1e18;
        if (kind == 1) return (raw >> 8) % 1000;
        return bound(raw >> 8, 0, 1e21);
    }

    /// What the reference charges for amountOut along path: its _routeOut on a copy of the pools, from the last
    /// hop to the first, a pool that comes back seeing the later hop's write; 0 when a hop would revert.
    function _quoteIn(address[] memory path, uint256 amountOut) internal view returns (uint256 amountIn) {
        uint256 hops = path.length - 1;
        bytes32[] memory pid = new bytes32[](hops);
        uint256[] memory r0 = new uint256[](hops);
        uint256[] memory r1 = new uint256[](hops);
        amountIn = amountOut;
        for (uint256 h = hops; h != 0; --h) {
            (address x, address y) = (path[h - 1], path[h]);
            bool zeroForOne = x < y;
            uint256 k = h - 1;
            pid[k] = zeroForOne ? sol.poolId(x, y) : sol.poolId(y, x);
            (uint112 s0, uint112 s1,) = sol.pools(pid[k]);
            (r0[k], r1[k]) = (s0, s1);
            for (uint256 j = h; j < hops; j++) {
                if (pid[j] == pid[k]) {
                    (r0[k], r1[k]) = (r0[j], r1[j]);
                    break;
                }
            }
            (uint256 rIn, uint256 rOut) = zeroForOne ? (r0[k], r1[k]) : (r1[k], r0[k]);
            if (amountIn == 0 || rIn == 0 || amountIn >= rOut) return 0;
            uint256 needed = rIn * amountIn * 1000 / ((rOut - amountIn) * 997) + 1;
            if (rIn + needed > type(uint112).max) return 0;
            (r0[k], r1[k]) = zeroForOne ? (rIn + needed, rOut - amountIn) : (rOut - amountIn, rIn + needed);
            amountIn = needed;
        }
    }

    /// the input limit: no limit, exactly the quote, one below it, or a random one
    function _maxIn(uint256 raw, uint256 quote) internal pure returns (uint256) {
        uint256 kind = raw % 4;
        if (kind == 0) return type(uint256).max;
        if (kind == 1) return quote;
        if (kind == 2) return quote == 0 ? 0 : quote - 1;
        return bound(raw >> 8, 0, 1e22);
    }

    function swapExactOutInternal(uint8 who, uint256 pathSeed, uint256 raw, uint256 maxRaw) external {
        address[] memory path = _path(pathSeed);
        uint256 out = _amountOut(raw);
        uint256 maxIn = _maxIn(maxRaw, _quoteIn(path, out));
        _both(
            "swapExactOutInternal",
            _actor(who),
            abi.encodeCall(IVault.swapExactOutInternal, (path, out, maxIn, _deadline(raw >> 64)))
        );
    }

    function swapExactOut(uint8 who, uint8 to, uint256 pathSeed, uint256 raw, uint256 maxRaw) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        uint256 out = _amountOut(raw);
        uint256 quote = _quoteIn(path, out);
        _fund(a, MockERC20(path[0]), quote);
        address r = to % 4 == 3 ? address(0) : _actor(to);
        _both(
            "swapExactOut",
            a,
            abi.encodeCall(IVault.swapExactOut, (path, out, _maxIn(maxRaw, quote), r, _deadline(raw >> 64)))
        );
    }

    function swapExactOutToInternal(uint8 who, uint256 pathSeed, uint256 raw, uint256 maxRaw) external {
        address[] memory path = _path(pathSeed);
        address a = _actor(who);
        uint256 out = _amountOut(raw);
        uint256 quote = _quoteIn(path, out);
        _fund(a, MockERC20(path[0]), quote);
        _both(
            "swapExactOutToInternal",
            a,
            uint256(uint160(path[path.length - 1])),
            abi.encodeCall(IVault.swapExactOutToInternal, (path, out, _maxIn(maxRaw, quote), _deadline(raw >> 64)))
        );
    }

    function swapExactOutFromInternal(uint8 who, uint8 to, uint256 pathSeed, uint256 raw, uint256 maxRaw) external {
        address[] memory path = _path(pathSeed);
        uint256 out = _amountOut(raw);
        uint256 maxIn = _maxIn(maxRaw, _quoteIn(path, out));
        address r = to % 4 == 3 ? address(0) : _actor(to);
        _both(
            "swapExactOutFromInternal",
            _actor(who),
            uint256(uint160(path[0])),
            abi.encodeCall(IVault.swapExactOutFromInternal, (path, out, maxIn, r, _deadline(raw >> 64)))
        );
    }

    // ------------------------------------------------------------ flash swap

    /// flashSwapThenPay from the flash actor, with its script armed once before both calls. Its wallet holds twice the
    /// quote, for the script that pays twice. That script's second payment, sent straight to the vault, is a donation.
    function flashSwapThenPay(uint8 to, uint256 pathSeed, uint256 raw, uint256 maxRaw, uint256 script) external {
        address[] memory path = _path(pathSeed);
        address r = to % 4 == 3 ? address(0) : _actor(to);
        string memory name = _flashArm(script, path, r);
        (bool ok, bytes memory ret) =
            _bothValue("flashSwapThenPay", address(flash), 0, 0, _flashCall(path, r, raw, maxRaw));
        calls[keccak256(abi.encode(name, ok))]++;
        if (ok && flash.mode() == FlashCallee.Mode.TransferAndApprove) donated[path[0]] += abi.decode(ret, (uint256));
    }

    /// funds the flash actor's wallet and returns the call: callback data of 0 to 63 zero bytes (only its length matters)
    function _flashCall(address[] memory path, address to, uint256 raw, uint256 maxRaw)
        internal
        returns (bytes memory)
    {
        uint256 out = _amountOut(raw);
        uint256 quote = _quoteIn(path, out);
        _fund(address(flash), MockERC20(path[0]), 2 * quote);
        bytes memory cb = new bytes((maxRaw >> 128) % 64);
        return abi.encodeCall(IVault.flashSwapThenPay, (path, out, _maxIn(maxRaw, quote), to, cb, _deadline(raw >> 64)));
    }

    /// Arms the flash actor with a script drawn from a hashed seed (as setHook does) and returns its counter name. Paying
    /// is drawn 2 times in 8 and each other script once: underpay, pay by transfer, transfer and approve, re-enter (a
    /// lock-holding call, the one a locked hook script would make), ledger calls, and revert (custom data, a string,
    /// empty or a panic).
    function _flashArm(uint256 seed, address[] memory path, address to) internal returns (string memory) {
        uint256 s = uint256(keccak256(abi.encode(seed)));
        uint256 k = s % 8;
        flash.setTokens(path[0], path[path.length - 1], to);
        if (k < 2) return _flashScript(FlashCallee.Mode.Approve, "", "flash pay");
        if (k == 2) return _flashScript(FlashCallee.Mode.Underpay, "", "flash underpay");
        if (k == 3) return _flashScript(FlashCallee.Mode.TransferOnly, "", "flash pay by transfer");
        if (k == 4) return _flashScript(FlashCallee.Mode.TransferAndApprove, "", "flash transfer and approve");
        if (k == 6) return _flashScript(FlashCallee.Mode.LedgerCall, "", "flash ledger call");
        if (k == 5) {
            (bytes memory locked,) = _lockedCall(s >> 8);
            return _flashScript(FlashCallee.Mode.Reenter, locked, "flash re-enter");
        }
        FlashCallee.Mode[4] memory reverts = [
            FlashCallee.Mode.RevertCustom,
            FlashCallee.Mode.RevertString,
            FlashCallee.Mode.RevertEmpty,
            FlashCallee.Mode.Panic
        ];
        return
            _flashScript(
                reverts[(s >> 8) % 4], abi.encodeWithSelector(bytes4(uint32(s >> 16)), s >> 48), "flash revert"
            );
    }

    function _flashScript(FlashCallee.Mode mode, bytes memory payload, string memory name)
        internal
        returns (string memory)
    {
        flash.arm(mode, payload);
        return name;
    }

    // ------------------------------------------------------------ ETH

    /// wraps ETH into the WETH balance: nothing one time in eight (InsufficientInputAmount()), otherwise a round
    /// amount or any bounded one
    function depositETH(uint8 who, uint256 raw) external {
        uint256 value = raw % 8 == 0 ? 0 : _pull(raw);
        _bothValue("depositETH", _actor(who), value, 0, abi.encodeCall(IVault.depositETH, ()));
    }

    // ------------------------------------------------------------ environment

    /// tokens sent straight to both vaults: nobody owns them
    function donate(uint8 tok, uint256 raw) external {
        _record();
        MockERC20 t = tokens[tok % 4];
        uint256 amount = bound(raw, 0, 1e24);
        deal(address(t), address(sol), t.balanceOf(address(sol)) + amount);
        deal(address(t), address(huff), t.balanceOf(address(huff)) + amount);
        donated[address(t)] += amount;
    }

    function warp(uint256 dt) external {
        _record();
        vm.warp(block.timestamp + bound(dt, 0, 3 days));
    }
}

/// Every action runs on the reference and the Huff port; every view of both stays identical.
/// forge test --mc VaultEquivalenceInvariant
contract VaultEquivalenceInvariant is Test {
    EquivalenceHandler h;
    HuffSwapVault sol;
    HuffSwapVault huff;

    /// The campaign totals (abi-encoded) and the digest of the last run added to them, kept in the process
    /// environment, which outlives the runs: forge resets the EVM state every run.
    string internal constant TOTALS = "VAULT_EQUIVALENCE_TOTALS";
    string internal constant COUNTED = "VAULT_EQUIVALENCE_COUNTED";
    /// runs counted, 20 actions x (ok, reverted), 5 hook script kinds x 4 outcomes, 8 actions x (fires, hits), 7 flash
    /// scripts x (ok, reverted)
    uint256 internal constant COUNTS = 91;

    function setUp() public {
        sol = new HuffSwapVault(etchWETH(vm));
        huff = HuffSwapVault(deployVault(vm));
        h = new EquivalenceHandler(sol, huff);
        targetContract(address(h));
        // forge runs setUp once per campaign: the runs and the replay after them start from the state it leaves
        vm.setEnv(TOTALS, vm.toString(abi.encode(new uint256[](COUNTS))));
        vm.setEnv(COUNTED, vm.toString(bytes32(0)));
    }

    /// Prints campaign totals, to see that the campaign reaches every path: how often each action succeeded and
    /// reverted; per hook script kind, how the hook token's calls into the reference went on pulls and pushes;
    /// per action that moves the caller's balance of an id around a token call, the hook's fires and hits (see
    /// HookScript.hookReach); and how often each flash actor script succeeded and reverted. The handler's counts reset
    /// every run, so each run adds its own to the environment.
    /// After the runs, forge replays the last one to show these logs; its digest is the last one counted, so it only
    /// prints. The totals are exact with one invariant worker, which is what forge 1.10.1's default ("auto") runs this
    /// campaign with; several workers (--invariant-workers) race on the environment, and the totals undercount.
    function afterInvariant() public {
        (string[] memory names, uint256[] memory counts) = _runCounts();
        uint256[] memory totals = abi.decode(vm.envBytes(TOTALS), (uint256[]));
        bytes32 run = h.runDigest();
        if (run != vm.envBytes32(COUNTED)) {
            totals = _sum(totals, counts);
            vm.setEnv(TOTALS, vm.toString(abi.encode(totals)));
            vm.setEnv(COUNTED, vm.toString(run));
        }
        for (uint256 i; i < COUNTS; i++) {
            emit log_named_uint(names[i], totals[i]);
        }
    }

    /// this run's counts, under the names afterInvariant prints them with
    function _runCounts() internal view returns (string[] memory names, uint256[] memory counts) {
        string[20] memory ops = [
            "deposit",
            "withdraw",
            "transfer",
            "transferFrom",
            "approve",
            "setOperator",
            "addLiquidity",
            "addLiquidityInternal",
            "removeLiquidity",
            "removeLiquidityInternal",
            "swapInternal",
            "swapExactIn",
            "swapToInternal",
            "swapFromInternal",
            "swapExactOutInternal",
            "swapExactOut",
            "swapExactOutToInternal",
            "swapExactOutFromInternal",
            "depositETH",
            "flashSwapThenPay"
        ];
        string[5] memory kinds = ["transfer", "transferFrom", "approve", "setOperator", "locked"];
        string[4] memory outcomes = [" pull ok", " pull reverted", " push ok", " push reverted"];
        string[8] memory moving = [
            "deposit",
            "withdraw",
            "addLiquidity",
            "removeLiquidity",
            "swapToInternal",
            "swapFromInternal",
            "swapExactOutToInternal",
            "swapExactOutFromInternal"
        ];
        (names, counts) = (new string[](COUNTS), new uint256[](COUNTS));
        (names[0], counts[0]) = ("runs counted", 1);
        uint256 n = 1;
        for (uint256 i; i < 20; i++) {
            (names[n], counts[n]) = (string.concat(ops[i], " ok"), h.calls(keccak256(abi.encode(ops[i], true))));
            (names[n + 1], counts[n + 1]) =
                (string.concat(ops[i], " reverted"), h.calls(keccak256(abi.encode(ops[i], false))));
            n += 2;
        }
        for (uint256 k; k < 5; k++) {
            for (uint256 c; c < 4; c++) {
                (names[n], counts[n]) = (string.concat("hook ", kinds[k], outcomes[c]), h.hookFires(k + 1, c));
                n++;
            }
        }
        for (uint256 i; i < 8; i++) {
            bytes32 key = keccak256(bytes(moving[i]));
            (names[n], counts[n]) = (string.concat("hook fires in ", moving[i]), h.hookReach(key, 0));
            (names[n + 1], counts[n + 1]) = (string.concat("hook hits in ", moving[i]), h.hookReach(key, 1));
            n += 2;
        }
        string[7] memory scripts = [
            "flash pay",
            "flash underpay",
            "flash pay by transfer",
            "flash transfer and approve",
            "flash re-enter",
            "flash ledger call",
            "flash revert"
        ];
        for (uint256 i; i < 7; i++) {
            (names[n], counts[n]) = (string.concat(scripts[i], " ok"), h.calls(keccak256(abi.encode(scripts[i], true))));
            (names[n + 1], counts[n + 1]) =
                (string.concat(scripts[i], " reverted"), h.calls(keccak256(abi.encode(scripts[i], false))));
            n += 2;
        }
    }

    function _sum(uint256[] memory a, uint256[] memory b) internal pure returns (uint256[] memory s) {
        s = new uint256[](a.length);
        for (uint256 i; i < a.length; i++) {
            s[i] = a[i] + b[i];
        }
    }

    /// same success, return or revert data and vault logs for every action
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 100
    /// forge-config: deep.invariant.runs = 2000
    /// forge-config: deep.invariant.depth = 200
    function invariant_everyActionAgrees() public view {
        assertEq(h.failure(), "");
    }

    /// balances (actors, the hook token, the flash actor, its ledger peer and address(0)), allowances and operators
    /// (address(0) a spender too), pools, oracles and supplies agree
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 100
    /// forge-config: deep.invariant.runs = 2000
    /// forge-config: deep.invariant.depth = 200
    function invariant_everyViewAgrees() public view {
        uint256[] memory ids = h.ids();
        address[7] memory holders = _holders();
        for (uint256 i; i < ids.length; i++) {
            assertEq(huff.totalSupply(ids[i]), sol.totalSupply(ids[i]), "totalSupply");
            for (uint256 x; x < 7; x++) {
                assertEq(huff.balanceOf(holders[x], ids[i]), sol.balanceOf(holders[x], ids[i]), "balanceOf");
            }
            for (uint256 x; x < 6; x++) {
                for (uint256 y; y < 7; y++) {
                    assertEq(
                        huff.allowance(holders[x], holders[y], ids[i]),
                        sol.allowance(holders[x], holders[y], ids[i]),
                        "allowance"
                    );
                }
            }
        }
        for (uint256 x; x < 6; x++) {
            for (uint256 y; y < 7; y++) {
                assertEq(huff.isOperator(holders[x], holders[y]), sol.isOperator(holders[x], holders[y]), "isOperator");
            }
        }
        for (uint256 k; k < 6; k++) {
            bytes32 pid = h.poolIdAt(k);
            (uint112 s0, uint112 s1, uint32 st) = sol.pools(pid);
            (uint112 h0, uint112 h1, uint32 ht) = huff.pools(pid);
            assertEq(h0, s0, "reserve0");
            assertEq(h1, s1, "reserve1");
            assertEq(ht, st, "timestamp");
            (uint256 sp0, uint256 sp1) = sol.oracles(pid);
            (uint256 hp0, uint256 hp1) = huff.oracles(pid);
            assertEq(hp0, sp0, "price0");
            assertEq(hp1, sp1, "price1");
        }
    }

    /// each vault holds exactly what it owes: internal balances (the hook token's and the flash actor's too),
    /// reserves, plus what was donated to it
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 100
    /// forge-config: deep.invariant.runs = 2000
    /// forge-config: deep.invariant.depth = 200
    function invariant_bothVaultsExactlySolvent() public view {
        _solvent(sol);
        _solvent(huff);
    }

    function _solvent(HuffSwapVault v) internal view {
        address[7] memory holders = _holders();
        for (uint256 i; i < 4; i++) {
            MockERC20 t = h.tokens(i);
            uint256 owed = h.donated(address(t));
            for (uint256 a; a < 6; a++) {
                owed += v.balanceOf(holders[a], uint256(uint160(address(t))));
            }
            for (uint256 k; k < 6; k++) {
                (address lo, address hi) = h.poolTokens(k);
                (uint112 r0, uint112 r1,) = v.pools(h.poolIdAt(k));
                if (lo == address(t)) owed += r0;
                if (hi == address(t)) owed += r1;
            }
            assertEq(t.balanceOf(address(v)), owed, "vault balance != owed");
        }
    }

    /// every address that can hold a balance, address(0) last (a spender and a receiver, never an owner)
    function _holders() internal view returns (address[7] memory) {
        FlashCallee flash = h.flash();
        return
            [h.actors(0), h.actors(1), h.actors(2), address(h.hook()), address(flash), flash.LEDGER_PEER(), address(0)];
    }
}

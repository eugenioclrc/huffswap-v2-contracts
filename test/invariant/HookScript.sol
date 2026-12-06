// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {IVault} from "../vault/IVault.sol";
import {HookToken} from "../vault/mocks.sol";

/// What the hook token calls back into a vault that moves it with: nothing, one of the four ledger-only functions,
/// or a function that keeps the lock.
enum HookKind {
    Off,
    Transfer,
    TransferFrom,
    Approve,
    SetOperator,
    Locked
}

/// The hook part of the equivalence handler. setHook draws the script; before each action _hookArm builds the call
/// from it against the reference and arms the token once, so both vaults receive the same bytes; after both calls
/// _hookSettle counts the reference's fires and checks them.
abstract contract HookScript is Test {
    HookToken public hook;
    HookKind public hookKind;
    /// the script's other choices, as bit fields of one hashed draw
    uint256 internal hookSeed;
    /// the reference's fires in this run (the state resets every run), per kind: pull ok, pull reverted, push ok,
    /// push reverted
    uint256[4][6] public hookFires;
    /// per outer operation (keccak256 of its name), in this run: the reference's fires, and the hits, the fires that
    /// succeeded with a call that moves the outer caller's balance of the id the operation moves around its token calls
    mapping(bytes32 op => uint256[2]) public hookReach;
    /// a hash of every call made to the handler in this run, by which afterInvariant recognizes forge's replay of the
    /// last run
    bytes32 public runDigest;
    /// the token's counters for the reference already added to hookFires
    uint256[4] internal firesSeen;
    uint256 internal lockedSeen;

    function _reference() internal view virtual returns (HuffSwapVault);
    function _port() internal view virtual returns (HuffSwapVault);
    function _actor(uint8 i) internal view virtual returns (address);
    function _anyId(uint256 i) internal view virtual returns (uint256);
    function _amount(uint256 raw, address owner, uint256 id) internal view virtual returns (uint256);
    function _pair(uint8 pair, uint8 flip) internal view virtual returns (MockERC20, MockERC20);
    function _fail(string memory op, string memory why) internal virtual;

    /// A new script, or, one draw in eight, none. Each ledger-only kind is drawn 7 times in 32 and the locked kind 4
    /// times. The seed is hashed: the fuzzer's dictionary feeds round numbers, whose low bits are all zero.
    function setHook(uint256 seed) external {
        _record();
        uint256 s = uint256(keccak256(abi.encode(seed)));
        hookSeed = s >> 8;
        uint256 k = (s >> 3) % 32;
        if (s % 8 == 0) hookKind = HookKind.Off;
        else hookKind = k < 28 ? HookKind(1 + k / 7) : HookKind.Locked;
    }

    /// adds this call to the handler to the run's digest
    function _record() internal {
        runDigest = keccak256(abi.encode(runDigest, msg.data));
    }

    /// Arms the hook token with this action's call; disarms it when the script is off. `moved` is the id whose
    /// balance the action moves for `from` around its token calls, 0 for none. Returns whether the call, if it
    /// succeeds, moves `from`'s balance of that id.
    function _hookArm(address from, uint256 moved) internal returns (bool aims) {
        bytes memory data;
        uint256 value;
        (data, value, aims) = _hookCall(from, moved);
        hook.arm(data, value);
    }

    /// After both calls: adds the reference's new fires to the script kind's counts and to the operation's reach
    /// (`aims` from _hookArm), then checks the reference's own lock (a locked function the hook calls must revert
    /// exactly Reentrancy()) and that the hook got the same from both vaults, which covers Huff. A vault call that
    /// reverted took its fires with it.
    function _hookSettle(string memory op, bool aims) internal {
        address ref = address(_reference());
        uint256[4] memory fires = hook.fires(ref);
        uint256 fired;
        uint256 succeeded;
        for (uint256 c; c < 4; c++) {
            uint256 n = fires[c] - firesSeen[c];
            fired += n;
            if (c % 2 == 0) succeeded += n; // pull ok, push ok
            hookFires[uint256(hookKind)][c] += n;
        }
        firesSeen = fires;
        bytes32 key = keccak256(bytes(op));
        hookReach[key][0] += fired;
        if (aims) hookReach[key][1] += succeeded;
        uint256 locked = hook.lockedReverts(ref) - lockedSeen;
        lockedSeen += locked;
        if (hookKind == HookKind.Locked && locked != fired) _fail(op, "a locked function ran inside the hook");
        if (hook.trace(ref) != hook.trace(address(_port()))) _fail(op, "hook outcome differs");
    }

    /// The call for this action, its ETH value and whether it aims at `from`'s balance of `moved`. The id is, half
    /// the time, `moved`, or the hook token's own (the token that is moving) for an action that moves none; otherwise
    /// any id. So a hook that moves the outer caller's balance of the id the outer call is moving is a common draw
    /// for every action that moves one, not only for deposit and withdraw.
    function _hookCall(address from, uint256 moved) internal view returns (bytes memory, uint256, bool) {
        HookKind kind = hookKind;
        uint256 s = hookSeed;
        if (kind == HookKind.Off) return ("", 0, false);
        if (kind == HookKind.Locked) {
            (bytes memory locked, uint256 value) = _lockedCall(s);
            return (locked, value, false);
        }
        uint256 id = (s >> 8) % 2 == 0 ? (moved != 0 ? moved : uint256(uint160(address(hook)))) : _anyId(s >> 9);
        (bytes memory data, bool movesFrom) = _ledgerCall(kind, s, from, id);
        return (data, 0, movesFrom && id == moved);
    }

    /// One of the four ledger-only calls on id: the outer caller `from` is one of its parties half the time, and
    /// amounts are drawn against the reference's state now. `movesFrom`: if it succeeds, it debits or credits `from`
    /// a non-zero amount.
    function _ledgerCall(HookKind kind, uint256 s, address from, uint256 id)
        internal
        view
        returns (bytes memory, bool movesFrom)
    {
        address owner = _party(s, from);
        address other = _party(s >> 4, from);
        uint256 raw = s >> 32;
        address me = address(hook);
        if (kind == HookKind.Transfer) {
            uint256 amount = _amount(raw, me, id);
            return (abi.encodeCall(IVault.transfer, (other, id, amount)), other == from && amount != 0);
        }
        if (kind == HookKind.TransferFrom) {
            uint256 amount = _amount(raw, owner, id);
            movesFrom = (owner == from) != (other == from) && amount != 0;
            return (abi.encodeCall(IVault.transferFrom, (owner, other, id, amount)), movesFrom);
        }
        if (kind == HookKind.Approve) return (abi.encodeCall(IVault.approve, (other, id, _amount(raw, me, id))), false);
        return (abi.encodeCall(IVault.setOperator, (other, (s >> 16) % 2 == 0)), false);
    }

    /// an owner, receiver or spender: the outer caller half the time (6 draws in 16, plus its share of the 6 actor
    /// draws), another actor, the hook token (3 in 16) or address(0) (1 in 16, InvalidReceiver as a receiver)
    function _party(uint256 r, address from) internal view returns (address) {
        uint256 k = r % 16;
        if (k < 6) return from;
        if (k < 12) return _actor(uint8(k));
        return k < 15 ? address(hook) : address(0);
    }

    /// A function that keeps the lock, with arguments that would succeed for the hook token without it: 1% to 100% of
    /// what it holds in the ledger or in its wallet (approved to both vaults), 1 to 100 whole tokens out of a pool, or
    /// 0.01 to 1 ether for depositETH, the only call sent with value. The exception is flashSwapThenPay, well formed
    /// (so it reaches the lock) but bound to fail without it: the hook token has no callback.
    function _lockedCall(uint256 s) internal view returns (bytes memory, uint256) {
        (MockERC20 lo, MockERC20 hi) = _pair(uint8(s >> 8), 1);
        (address a, address b) = (address(lo), address(hi));
        (address x, address y) = (s >> 16) % 2 == 0 ? (a, b) : (b, a);
        uint256 pct = (s >> 24) % 100 + 1;
        uint256 f = s % 9;
        uint256 t = block.timestamp;
        address[] memory path = new address[](2);
        (path[0], path[1]) = (x, y);
        if (f == 0) return (abi.encodeCall(IVault.withdraw, (x, _held(uint160(x), pct))), 0);
        if (f == 1) return (abi.encodeCall(IVault.swapInternal, (path, _held(uint160(x), pct), 0, t)), 0);
        if (f == 2) return (abi.encodeCall(IVault.swapExactOutInternal, (path, pct * 1e18, type(uint256).max, t)), 0);
        if (f == 8) {
            bytes memory call = abi.encodeCall(IVault.flashSwapThenPay, (path, pct * 1e18, type(uint256).max, x, "", t));
            return (call, 0);
        }
        if (f == 3) {
            (uint256 inA, uint256 inB) = (_held(uint160(a), pct), _held(uint160(b), pct));
            return (abi.encodeCall(IVault.addLiquidityInternal, (a, b, inA, inB, 0, 0, t)), 0);
        }
        if (f == 4) {
            uint256 shares = _held(uint256(_reference().poolId(a, b)), pct);
            return (abi.encodeCall(IVault.removeLiquidityInternal, (a, b, shares, 0, 0, t)), 0);
        }
        if (f == 6) return (abi.encodeCall(IVault.depositETH, ()), pct * 1e16);
        uint256 wallet = MockERC20(x).balanceOf(address(hook)) * pct / 100;
        if (f == 5) return (abi.encodeCall(IVault.deposit, (x, wallet)), 0);
        return (abi.encodeCall(IVault.swapExactIn, (path, wallet, 0, address(hook), t)), 0);
    }

    /// pct% of the hook token's internal balance of id on the reference
    function _held(uint256 id, uint256 pct) internal view returns (uint256) {
        return _reference().balanceOf(address(hook), id) * pct / 100;
    }
}

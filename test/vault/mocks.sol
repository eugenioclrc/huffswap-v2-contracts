// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {WETH} from "solady/tokens/WETH.sol";
import {IERC20} from "src/interfaces/IERC20.sol";
import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";
import {IVault} from "./IVault.sol";

address constant WETH9 = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

/// Etches solady's WETH at the mainnet WETH9 address, the Huff vault's default, so both vaults see the same WETH.
function etchWETH(Vm vm) returns (address) {
    vm.etch(WETH9, address(new WETH()).code);
    return WETH9;
}

/// 1% of every transferFrom stays burned, so the receiver gets 99%.
contract FeeOnTransferToken is MockERC20 {
    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 fee = amount / 100;
        super.transferFrom(from, to, amount);
        _balanceOf[to] -= fee;
        return true;
    }
}

/// transferFrom also delivers `extra` freshly minted tokens to the receiver, as a hook-driven third-party
/// transfer into the vault would during the pull.
contract ExtraInflowToken is MockERC20 {
    uint256 public extra;

    function setExtra(uint256 extra_) external {
        extra = extra_;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        super.transferFrom(from, to, amount);
        _balanceOf[to] += extra;
        return true;
    }
}

/// transferFrom succeeds but delivers nothing: a 100% fee.
contract FullFeeToken is MockERC20 {
    function transferFrom(address from, address, uint256 amount) public override returns (bool) {
        _balanceOf[from] -= amount;
        return true;
    }
}

/// Once armed, balanceOf reverts until the next transferFrom: the read before a pull fails and
/// the read after it succeeds. Standalone because MockERC20.balanceOf is not virtual.
contract FlakyBalanceToken {
    mapping(address => uint256) internal _balances;
    bool public armed;

    function arm() external {
        armed = true;
    }

    function mint(address to, uint256 amount) external {
        _balances[to] += amount;
    }

    function balanceOf(address owner) external view returns (uint256) {
        require(!armed, "flaky");
        return _balances[owner];
    }

    /// Accepts any approval: transferFrom checks none. Lets a flash-swap callee approve it as it approves any input.
    function approve(address, uint256) external pure returns (bool) {
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        armed = false;
        _balances[from] -= amount;
        _balances[to] += amount;
        return true;
    }
}

/// transfer (the vault's push side) fails while armed: a revert from the token.
contract FailingPushToken is MockERC20 {
    bool public failPush;

    function setFailPush(bool on) external {
        failPush = on;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!failPush, "push failed");
        return super.transfer(to, amount);
    }
}

/// A token whose reported balance is scripted: balanceOf returns `reported`, and every transferFrom
/// succeeds and sets it to `next`. Lets a test make the vault see a balance that drops during a pull,
/// or one that jumps to 2^256 - 1.
contract ScriptedBalanceToken {
    uint256 public reported;
    uint256 public next;

    function script(uint256 reported_, uint256 next_) external {
        (reported, next) = (reported_, next_);
    }

    function balanceOf(address) external view returns (uint256) {
        return reported;
    }

    function transferFrom(address, address, uint256) external returns (bool) {
        reported = next;
        return true;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// Calls an arbitrary target inside transfer (the vault's push side) and records the outcome.
contract PushReentrantToken is MockERC20 {
    address public target;
    bytes public data;
    bool public reentered;
    bool public reentrySucceeded;
    bytes public reentryError;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (target != address(0) && !reentered) {
            reentered = true;
            (reentrySucceeded, reentryError) = target.call(data);
        }
        return super.transfer(to, amount);
    }
}

/// Etched at WETH9: deposit() (the fallback) calls an arbitrary target as WETH, once per arm(), records the
/// outcome and then accepts the ETH like a WETH. The state lives at the etched address, so arm() after etching.
contract ReentrantWETH {
    address public target;
    bytes public data;
    bool public reentered;
    bool public reentrySucceeded;
    bytes public reentryError;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
        reentered = false;
    }

    receive() external payable {}

    fallback() external payable {
        if (target != address(0) && !reentered) {
            reentered = true;
            (reentrySucceeded, reentryError) = target.call(data);
        }
    }
}

/// Calls an arbitrary target inside transferFrom and records the outcome of that call.
contract ReentrantToken is MockERC20 {
    address public target;
    bytes public data;
    bool public reentered;
    bool public reentrySucceeded;
    bytes public reentryError;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (target != address(0) && !reentered) {
            reentered = true;
            (reentrySucceeded, reentryError) = target.call(data);
        }
        return super.transferFrom(from, to, amount);
    }
}

/// A MockERC20 that calls back into the vault moving it. register() names the two vaults once; while armed, every
/// transfer (a push) and transferFrom (a pull) one of them makes first sends the armed calldata back to that vault, with
/// `value` wei of this token's ETH, swallows the outcome and records it per vault, then moves the balance. A movement
/// made while the hook runs does not fire again. Disarmed (arm("", 0)), or moved by anyone else, it is a MockERC20.
contract HookToken is MockERC20 {
    bytes32 internal constant REENTRANCY = keccak256(abi.encodeWithSignature("Reentrancy()"));

    address public vault0;
    address public vault1;
    bytes public script;
    uint256 public scriptValue;
    bool internal firing;

    /// per vault: a hash chain of every fire's (push, success, return or revert data)
    mapping(address vault => bytes32) public trace;
    /// per vault: the fires by outcome, [pull ok, pull reverted, push ok, push reverted]
    mapping(address vault => uint256[4]) internal _fires;
    /// per vault: the fires that reverted with exactly Reentrancy()
    mapping(address vault => uint256) public lockedReverts;

    function register(address vault0_, address vault1_) external {
        require(vault0 == address(0), "registered");
        (vault0, vault1) = (vault0_, vault1_);
    }

    function arm(bytes calldata data, uint256 value) external {
        (script, scriptValue) = (data, value);
    }

    function fires(address vault) external view returns (uint256[4] memory) {
        return _fires[vault];
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _fire(true);
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _fire(false);
        return super.transferFrom(from, to, amount);
    }

    function _fire(bool push) internal {
        if (firing || script.length == 0 || (msg.sender != vault0 && msg.sender != vault1)) return;
        firing = true;
        (bool ok, bytes memory ret) = msg.sender.call{value: scriptValue}(script);
        firing = false;
        trace[msg.sender] = keccak256(abi.encode(trace[msg.sender], push, ok, ret));
        _fires[msg.sender][(push ? 2 : 0) + (ok ? 0 : 1)]++;
        if (!ok && keccak256(ret) == REENTRANCY) lockedReverts[msg.sender]++;
    }
}

/// Calls flashSwapThenPay through run() and answers the callback as `mode` says. In the callback msg.sender is taken
/// as the vault (the approval, the transfers and the re-entry go to it), so one callee serves both vaults. The callee
/// never catches a revert of its own: the callback's revert data reaches the vault as it is. It records what it saw
/// during the callback, and never branches on gasleft().
contract FlashCallee is IHuffSwapFlashCallee {
    enum Mode {
        Approve, // approves exactly amountIn
        TransferOnly, // transfers amountIn to the vault, approves nothing
        TransferAndApprove, // transfers amountIn and approves amountIn: pays twice
        Underpay, // approves amountIn - 1
        Reenter, // sends `payload` to the vault, bubbles its revert data, then approves amountIn
        LedgerCall, // transfer, approve, setOperator, transferFrom on its internal tokenIn balance, then approves amountIn
        RevertCustom, // reverts with `payload` as raw revert data
        RevertString, // reverts Error("FlashCallee")
        RevertEmpty, // reverts with no data
        Panic, // assert(false): Panic(0x01)
        ThirdPartyWei // sends 1 wei of tokenIn to the vault (any third party could), then approves amountIn
    }

    /// Receiver of the LedgerCall mode's ledger calls.
    address public constant LEDGER_PEER = address(0xBEEF);

    address public immutable vault;
    Mode public mode;
    /// Reenter: the calldata sent to the vault. RevertCustom: the revert data.
    bytes public payload;
    /// path[0], path[last] and `to` of the last run(), or set by setTokens for a call that does not go through run()
    address public tokenIn;
    address public tokenOut;
    address public to;

    uint256 public calls;
    uint256 public seenAmountIn;
    bytes public seenData;
    /// tokenOut.balanceOf(to) and tokenIn.balanceOf(vault) during the callback (2^256 - 1 if the read reverted)
    uint256 public seenOutAtTo;
    uint256 public seenVaultIn;

    constructor(address vault_) {
        vault = vault_;
    }

    function arm(Mode mode_, bytes calldata payload_) external {
        mode = mode_;
        payload = payload_;
    }

    function setTokens(address tokenIn_, address tokenOut_, address to_) external {
        (tokenIn, tokenOut, to) = (tokenIn_, tokenOut_, to_);
    }

    function run(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to_, bytes calldata data)
        external
        returns (uint256)
    {
        (tokenIn, tokenOut, to) = (path[0], path[path.length - 1], to_);
        return IVault(vault).flashSwapThenPay(path, amountOut, amountInMax, to_, data, block.timestamp);
    }

    function huffSwapFlashCallback(uint256 amountIn, bytes calldata data) external {
        calls++;
        seenAmountIn = amountIn;
        seenData = data;
        seenOutAtTo = _balance(tokenOut, to);
        seenVaultIn = _balance(tokenIn, msg.sender);
        Mode m = mode;
        if (m == Mode.RevertCustom) _revertWith(payload);
        if (m == Mode.RevertString) revert("FlashCallee");
        if (m == Mode.RevertEmpty) revert();
        if (m == Mode.Panic) assert(false);
        if (m == Mode.Reenter) {
            (bool ok, bytes memory ret) = msg.sender.call(payload);
            if (!ok) _revertWith(ret);
        }
        if (m == Mode.LedgerCall) _ledgerCalls();
        if (m == Mode.TransferOnly || m == Mode.TransferAndApprove) IERC20(tokenIn).transfer(msg.sender, amountIn);
        if (m == Mode.ThirdPartyWei) IERC20(tokenIn).transfer(msg.sender, 1);
        if (m != Mode.TransferOnly) IERC20(tokenIn).approve(msg.sender, m == Mode.Underpay ? amountIn - 1 : amountIn);
    }

    /// Needs an internal tokenIn balance of at least 2: moves 2 to LEDGER_PEER, leaves an allowance of 1 and an operator.
    function _ledgerCalls() internal {
        uint256 id = uint256(uint160(tokenIn));
        IVault v = IVault(msg.sender);
        v.transfer(LEDGER_PEER, id, 1);
        v.approve(LEDGER_PEER, id, 1);
        v.setOperator(LEDGER_PEER, true);
        v.transferFrom(address(this), LEDGER_PEER, id, 1);
    }

    /// A read for the record only: a token whose balanceOf reverts (FlakyBalanceToken) must not fail the callback.
    function _balance(address token, address owner) internal view returns (uint256) {
        try IERC20(token).balanceOf(owner) returns (uint256 amount) {
            return amount;
        } catch {
            return type(uint256).max;
        }
    }

    function _revertWith(bytes memory data) internal pure {
        assembly ("memory-safe") {
            revert(add(data, 0x20), mload(data))
        }
    }
}

/// Calls flashSwapThenPay from its constructor, when it has no code yet, and records the outcome.
contract ConstructorFlashCaller {
    bool public ok;
    bytes public ret;

    constructor(address vault, address[] memory path, uint256 amountOut, address to) {
        (ok, ret) = vault.call(
            abi.encodeCall(IVault.flashSwapThenPay, (path, amountOut, type(uint256).max, to, "", block.timestamp))
        );
    }
}

/// USDT-style: approve, transfer and transferFrom return nothing, and approve reverts when it changes a non-zero
/// allowance to another non-zero value.
contract NoReturnToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function approve(address spender, uint256 amount) external {
        require(amount == 0 || allowance[msg.sender][spender] == 0, "non-zero to non-zero");
        allowance[msg.sender][spender] = amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

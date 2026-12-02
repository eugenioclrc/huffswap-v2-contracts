// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

// Return modes of transfer / transferFrom (EquivToken slots 2 and 3)
uint256 constant RET_TRUE = 0; // 32 bytes: 1
uint256 constant RET_NOTHING = 1; // no returndata (USDT-style)
uint256 constant RET_WORD = 2; // 32 bytes: the scripted word (0 = false, 1 = true, anything else)
uint256 constant RET_REVERT = 3; // reverts with empty data, moves nothing
uint256 constant RET_SHORT = 4; // 31 bytes: the scripted word truncated
uint256 constant RET_LONG = 5; // 64 bytes: the scripted word, then its complement
uint256 constant NRET = 6;

// Return modes of balanceOf (EquivToken slot 4)
uint256 constant BAL_OK = 0; // 32 bytes: the balance
uint256 constant BAL_REVERT = 1; // reverts with empty data
uint256 constant BAL_SHORT = 2; // 31 bytes of the balance
uint256 constant BAL_EMPTY = 3; // succeeds with no returndata
uint256 constant BAL_LONG = 4; // 64 bytes: the balance, then the scripted word
uint256 constant BAL_REVERT_ABOVE = 5; // reverts when the balance is above the threshold (slot 8), else BAL_OK
uint256 constant NBAL = 6;

/// ERC20 whose behaviour the equivalence checks bend. The behaviour lives in storage, written by the harness
/// (vm.store) and never by a token call, so a token behaves the same for both vaults as long as its balances
/// and allowances are the same. All defaults (0) are a standard token.
///   slot 0 balanceOf[account]          slot 1 allowance[owner][spender]
///   slot 2 transferFrom mode (RET_*)   slot 3 transfer mode (RET_*)      slot 4 balanceOf mode (BAL_*)
///   slot 5 fee: withheld from what the receiver of a transferFrom gets
///   slot 6 extra: added to what the receiver of a transferFrom gets (a third-party inflow during the pull)
///   slot 7 word: returned by RET_WORD / RET_SHORT / RET_LONG, second word of BAL_LONG
///   slot 8 threshold of BAL_REVERT_ABOVE
/// transferFrom spends the allowance (unless max), then moves amount and credits the receiver
/// amount + extra - fee with checked arithmetic: a receiver overflow or a fee above what it holds reverts.
contract EquivToken {
    mapping(address => uint256) internal _bal;
    mapping(address => mapping(address => uint256)) internal _allow;
    uint256 internal _transferFromMode;
    uint256 internal _transferMode;
    uint256 internal _balanceOfMode;
    uint256 internal _fee;
    uint256 internal _extra;
    uint256 internal _word;
    uint256 internal _threshold;

    function balanceOf(address account) external view {
        uint256 v = _bal[account];
        uint256 mode = _balanceOfMode;
        assembly {
            mstore(0x00, v)
            switch mode
            case 0 { return(0x00, 0x20) }
            case 1 { revert(0x00, 0x00) }
            case 2 { return(0x00, 0x1f) }
            case 3 { return(0x00, 0x00) }
            case 4 {
                mstore(0x20, sload(_word.slot))
                return(0x00, 0x40)
            }
            default {
                if gt(v, sload(_threshold.slot)) { revert(0x00, 0x00) }
                return(0x00, 0x20)
            }
        }
    }

    function transferFrom(address from, address to, uint256 amount) external {
        uint256 mode = _transferFromMode;
        if (mode == RET_REVERT) _revertEmpty();
        uint256 allowed = _allow[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) _revertEmpty();
            _allow[from][msg.sender] = allowed - amount;
        }
        uint256 fromBalance = _bal[from];
        if (fromBalance < amount) _revertEmpty();
        _bal[from] = fromBalance - amount;
        _bal[to] = _bal[to] + amount + _extra - _fee;
        _return(mode);
    }

    function transfer(address to, uint256 amount) external {
        uint256 mode = _transferMode;
        if (mode == RET_REVERT) _revertEmpty();
        uint256 fromBalance = _bal[msg.sender];
        if (fromBalance < amount) _revertEmpty();
        _bal[msg.sender] = fromBalance - amount;
        _bal[to] += amount;
        _return(mode);
    }

    function _return(uint256 mode) private view {
        assembly {
            switch mode
            case 0 {
                mstore(0x00, 1)
                return(0x00, 0x20)
            }
            case 1 { return(0x00, 0x00) }
            case 2 {
                mstore(0x00, sload(_word.slot))
                return(0x00, 0x20)
            }
            case 4 {
                mstore(0x00, sload(_word.slot))
                return(0x00, 0x1f)
            }
            default {
                let w := sload(_word.slot)
                mstore(0x00, w)
                mstore(0x20, not(w))
                return(0x00, 0x40)
            }
        }
    }

    function _revertEmpty() private pure {
        assembly {
            revert(0x00, 0x00)
        }
    }
}

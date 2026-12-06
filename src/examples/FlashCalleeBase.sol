// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";

interface IFlashVault {
    function flashSwapThenPay(
        address[] calldata path,
        uint256 amountOut,
        uint256 amountInMax,
        address to,
        bytes calldata data,
        uint256 deadline
    ) external returns (uint256 amountIn);
}

/// @title FlashCalleeBase
/// @notice A base for contracts that start `flashSwapThenPay` and take its callback. Example code: not audited.
///
///         Start a flash swap with `_flashSwap`, do the work in `_onFlash`, and leave in this contract, by the time
///         `_onFlash` returns, at least amountIn of path[0]. The base checks that the callback comes from the vault,
///         then approves the vault exactly amountIn of path[0], which the vault pulls right after the callback.
///
///         Pay only by that approval. Never also transfer path[0] to the vault: it would pay twice, and the surplus
///         belongs to nobody.
///
///         The approval is exactly amountIn, so the vault's pull brings the allowance back to zero: the next approve
///         starts from zero, which tokens that refuse a non-zero to non-zero approve require. safeApprove also works
///         with tokens that return no bool (USDT-style).
///
///         There is no "in progress" flag: the vault calls back only the caller of flashSwapThenPay, so a callback
///         from the vault belongs to a flash swap this contract started. Gate the function that calls `_flashSwap`
///         (to an owner, say): that is the inheriting contract's job. Anyone who can start a flash swap here can make
///         this contract pay amountIn from its own balance.
abstract contract FlashCalleeBase is IHuffSwapFlashCallee {
    address public immutable vault;

    error NotVault();

    constructor(address vault_) {
        vault = vault_;
    }

    /// @dev `data` is abi.encode(path[0], userData), as `_flashSwap` builds it.
    function huffSwapFlashCallback(uint256 amountIn, bytes calldata data) external {
        if (msg.sender != vault) revert NotVault();
        (address tokenIn, bytes memory userData) = abi.decode(data, (address, bytes));
        _onFlash(amountIn, userData);
        SafeTransferLib.safeApprove(tokenIn, vault, amountIn);
    }

    /// @param amountIn The amount of path[0] the vault pulls from this contract once this returns.
    /// @param userData The `userData` given to `_flashSwap`.
    function _onFlash(uint256 amountIn, bytes memory userData) internal virtual;

    /// @notice Starts a flash swap with this contract as the callee, with a deadline of this block.
    function _flashSwap(
        address[] memory path,
        uint256 amountOut,
        uint256 amountInMax,
        address to,
        bytes memory userData
    ) internal returns (uint256 amountIn) {
        return IFlashVault(vault)
            .flashSwapThenPay(path, amountOut, amountInMax, to, abi.encode(path[0], userData), block.timestamp);
    }
}

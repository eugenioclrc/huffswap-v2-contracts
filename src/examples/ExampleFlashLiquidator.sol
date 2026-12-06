// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {FlashCalleeBase} from "src/examples/FlashCalleeBase.sol";

interface ILender {
    function liquidate(address borrower, uint256 repay) external;
}

/// Flash liquidation with no capital: the vault pays the debt token A to this contract, the lender takes A and hands
/// out collateral B at a bonus, and the vault is paid back in B right after the callback. The profit is the B left
/// over. Works the same on the Solidity vault and on the BALLS/Huff port. Example code: not audited. It assumes a
/// lender shaped like ILender and standard ERC-20 tokens.
///
/// Built on FlashCalleeBase, which checks the callback's sender and pays the vault by approval. The lender is approved
/// exactly the debt, and the approval is reset to zero after the liquidation. On a partial fill the lender takes less
/// than the debt: liquidate() sends the unused debt token to the owner with the profit, so nothing stays in this
/// contract and no allowance stays live.
contract ExampleFlashLiquidator is FlashCalleeBase {
    address public immutable owner;

    error NotOwner();
    error NoProfit();

    constructor(address vault_) FlashCalleeBase(vault_) {
        owner = msg.sender;
    }

    /// @param path [B, ..., A]: B is the collateral, A the debt token. The vault pays out `debt` of A.
    /// @param minProfit The least B this contract must keep after the vault is paid.
    function liquidate(address lender, address borrower, address[] calldata path, uint256 debt, uint256 minProfit)
        external
    {
        if (msg.sender != owner) revert NotOwner();
        address collateral = path[0];
        address debtToken = path[path.length - 1];
        bytes memory data = abi.encode(lender, borrower, collateral, debtToken, debt, minProfit);
        _flashSwap(path, debt, type(uint256).max, address(this), data);
        _sweep(collateral);
        _sweep(debtToken);
    }

    function _onFlash(uint256 amountIn, bytes memory data) internal override {
        (address lender, address borrower, address collateral, address debtToken, uint256 debt, uint256 minProfit) =
            abi.decode(data, (address, address, address, address, uint256, uint256));
        // flashSwapThenPay pays path[0] only by approval, and the callback gets no balance snapshot: take it here
        uint256 balanceIn = SafeTransferLib.balanceOf(collateral, address(this));
        SafeTransferLib.safeApprove(debtToken, lender, debt);
        ILender(lender).liquidate(borrower, debt);
        SafeTransferLib.safeApprove(debtToken, lender, 0);
        if (SafeTransferLib.balanceOf(collateral, address(this)) < balanceIn + amountIn + minProfit) revert NoProfit();
    }

    /// Sends this contract's whole balance of `token` to the owner.
    function _sweep(address token) private {
        uint256 amount = SafeTransferLib.balanceOf(token, address(this));
        if (amount != 0) SafeTransferLib.safeTransfer(token, owner, amount);
    }
}

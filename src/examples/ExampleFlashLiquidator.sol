// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IHuffSwapFlashCallee} from "src/interfaces/IHuffSwapFlashCallee.sol";

interface IERC20Like {
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface ILender {
    function liquidate(address borrower, uint256 repay) external;
}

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

/// Flash liquidation with no capital: the vault pays the debt token A to this contract, the lender takes A and hands
/// out collateral B at a bonus, and the vault is paid back in B right after the callback. The profit is the B left
/// over. Works the same on the Solidity vault and on the BALLS/Huff port. Example code: not audited. It assumes a
/// lender shaped like ILender and standard ERC-20 tokens.
contract ExampleFlashLiquidator is IHuffSwapFlashCallee {
    // transient slot of the in-progress flag (a literal: inline assembly cannot read a computed constant)
    bytes32 private constant IN_PROGRESS = 0x6c1f0f4b1d8a2e0a3b6c4f6d0f3a5c1e8b7d9a2f4e6c8a0b1d3f5e7a9c2b4d60;

    address public immutable vault;
    address public immutable owner;

    error NotOwner();
    error NotVault();
    error NotInProgress();
    error NoProfit();
    error TransferFailed();

    constructor(address vault_) {
        vault = vault_;
        owner = msg.sender;
    }

    /// @param path [B, ..., A]: B is the collateral, A the debt token. The vault pays out `debt` of A.
    /// @param minProfit The least B this contract must keep after the vault is paid.
    function liquidate(address lender, address borrower, address[] calldata path, uint256 debt, uint256 minProfit)
        external
    {
        if (msg.sender != owner) revert NotOwner();
        bytes memory data = abi.encode(lender, borrower, path[0], path[path.length - 1], debt, minProfit);
        _setInProgress(1);
        IFlashVault(vault).flashSwapThenPay(path, debt, type(uint256).max, address(this), data, block.timestamp);
        _setInProgress(0);
        uint256 profit = IERC20Like(path[0]).balanceOf(address(this));
        if (profit != 0 && !IERC20Like(path[0]).transfer(owner, profit)) revert TransferFailed();
    }

    function huffSwapFlashCallback(uint256 amountIn, bytes calldata data) external {
        if (msg.sender != vault) revert NotVault();
        bool active;
        assembly {
            active := tload(IN_PROGRESS)
        }
        if (!active) revert NotInProgress();

        (address lender, address borrower, address tokenIn, address tokenOut, uint256 debt, uint256 minProfit) =
            abi.decode(data, (address, address, address, address, uint256, uint256));
        // flashSwapThenPay pays path[0] only by approval, and the callback gets no balance snapshot: take it here
        uint256 balanceIn = IERC20Like(tokenIn).balanceOf(address(this));
        IERC20Like(tokenOut).approve(lender, debt);
        ILender(lender).liquidate(borrower, debt);
        if (IERC20Like(tokenIn).balanceOf(address(this)) < balanceIn + amountIn + minProfit) revert NoProfit();
        IERC20Like(tokenIn).approve(vault, amountIn);
    }

    function _setInProgress(uint256 v) private {
        assembly {
            tstore(IN_PROGRESS, v)
        }
    }
}

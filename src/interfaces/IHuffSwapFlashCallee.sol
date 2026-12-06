// SPDX-License-Identifier: MIT
pragma solidity ^0.8.4;

/// @title IHuffSwapFlashCallee
/// @notice Pay by approval only. A callee that transfers path[0] to the vault and also approves succeeds silently and
///         pays twice; the surplus belongs to nobody. Approve exactly amountIn of path[0] to the vault inside the
///         callback: tokens transferred to the vault are not payment, they are lost.
///
///         The callback of `HuffSwapVault.flashSwapThenPay`. The vault writes every pool on the path, sends amountOut
///         of path[last] to `to`, calls this function on msg.sender, then pulls exactly amountIn of path[0] from
///         msg.sender with transferFrom.
///
///         During the callback the vault's pools on the path already hold their post-swap reserves, and its balance of
///         path[0] is short by amountIn: never price anything from the vault's spot reserves while a flash swap runs.
///         No view tells whether one runs. Anyone can open this window for free, with no capital, so never price from
///         the vault's spot reserves.
///
///         Check `msg.sender == vault` here, and gate the function that starts the flash swap to its owner. The
///         callback gets only amountIn and `data`: put the tokens and the outside route in `data`. amountInMax bounds
///         only the vault's slippage; check the profit here, as a balance delta.
///
///         `src/examples/FlashCalleeBase.sol` is a base that does the sender check and the exact approval (example
///         code, not audited).
///
///         The vault holds its lock for the whole call: from the callback only `transfer`, `transferFrom`,
///         `approve`, `setOperator` and the views run; every other vault function reverts `Reentrancy()`.
///
///         A fee-on-transfer token cannot be path[0] (the vault must receive exactly amountIn), as in
///         `swapExactOut`. There is no magic return value: a caller whose fallback accepts any call passes the
///         callback, and pays as any caller does.
///
///         Liquidation: path = [B, ..., A], amountOut = the debt in A. Liquidate in the callback, approve amountIn of
///         the collateral B; the profit stays in B. A partial fill leaves unused A that cannot go back.
///         Arbitrage: choose the path so the vault hands out the token sold outside; a cyclic [A, ..., A] path pays
///         out amountOut - amountIn.
interface IHuffSwapFlashCallee {
    /// @param amountIn The amount of path[0] the vault pulls from msg.sender right after this call returns.
    /// @param data The `data` passed to flashSwapThenPay, unchanged.
    function huffSwapFlashCallback(uint256 amountIn, bytes calldata data) external;
}

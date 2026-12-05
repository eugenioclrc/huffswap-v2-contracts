// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// The vault ABI, for abi.encodeCall in tests (public getters and inherited functions are not reachable
/// through the contract type).
interface IVault {
    function MINIMUM_LIQUIDITY() external view returns (uint256);
    function WETH() external view returns (address);
    function addLiquidity(address token0, address token1, uint256 amount0Desired, uint256 amount1Desired, uint256 amount0Min, uint256 amount1Min, uint256 deadline) external returns (uint256 amount0, uint256 amount1, uint256 shares);
    function addLiquidityInternal(address token0, address token1, uint256 amount0Desired, uint256 amount1Desired, uint256 amount0Min, uint256 amount1Min, uint256 deadline) external returns (uint256 amount0, uint256 amount1, uint256 shares);
    function allowance(address owner, address spender, uint256 id) external view returns (uint256);
    function approve(address spender, uint256 id, uint256 amount) external returns (bool);
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function deposit(address token, uint256 amount) external returns (uint256 received);
    function depositETH() external payable returns (uint256);
    function flashSwapThenPay(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to, bytes calldata data, uint256 deadline) external returns (uint256 amountIn);
    function isOperator(address owner, address spender) external view returns (bool);
    function oracles(bytes32 id) external view returns (uint256 price0CumulativeLast, uint256 price1CumulativeLast);
    function poolId(address token0, address token1) external pure returns (bytes32 id);
    function pools(bytes32 id) external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function removeLiquidity(address token0, address token1, uint256 shares, uint256 amount0Min, uint256 amount1Min, uint256 deadline) external returns (uint256 amount0, uint256 amount1);
    function removeLiquidityInternal(address token0, address token1, uint256 shares, uint256 amount0Min, uint256 amount1Min, uint256 deadline) external returns (uint256 amount0, uint256 amount1);
    function setOperator(address spender, bool approved) external returns (bool);
    function supportsInterface(bytes4 interfaceId) external pure returns (bool);
    function swapExactIn(address[] calldata path, uint256 amountIn, uint256 amountOutMin, address to, uint256 deadline) external returns (uint256 amountOut);
    function swapExactOut(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to, uint256 deadline) external returns (uint256 amountIn);
    function swapExactOutFromInternal(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to, uint256 deadline) external returns (uint256 amountIn);
    function swapExactOutInternal(address[] calldata path, uint256 amountOut, uint256 amountInMax, uint256 deadline) external returns (uint256 amountIn);
    function swapExactOutToInternal(address[] calldata path, uint256 amountOut, uint256 amountInMax, uint256 deadline) external returns (uint256 amountIn);
    function swapFromInternal(address[] calldata path, uint256 amountIn, uint256 amountOutMin, address to, uint256 deadline) external returns (uint256 amountOut);
    function swapInternal(address[] calldata path, uint256 amountIn, uint256 amountOutMin, uint256 deadline) external returns (uint256 amountOut);
    function swapToInternal(address[] calldata path, uint256 amountIn, uint256 amountOutMin, uint256 deadline) external returns (uint256 amountOut);
    function totalSupply(uint256 id) external view returns (uint256);
    function transfer(address receiver, uint256 id, uint256 amount) external returns (bool);
    function transferFrom(address sender, address receiver, uint256 id, uint256 amount) external returns (bool);
    function withdraw(address token, uint256 amount) external;
}

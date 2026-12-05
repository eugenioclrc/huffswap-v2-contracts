// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IVaultOracleSource, VaultOracleLibrary} from "./VaultOracleLibrary.sol";

/// Uniswap V2's ExampleOracleSimple on a vault pool: a fixed-window TWAP that anyone can refresh once per PERIOD.
/// The average covers at least PERIOD, longer when nobody called update() on time. It works the same on the
/// Solidity vault and on the BALLS/Huff port. Example code: not audited, and a TWAP over a short window is cheap
/// to move, so pick PERIOD for the value it protects.
contract ExampleVaultTwap {
    uint256 public constant PERIOD = 24 hours;

    IVaultOracleSource public immutable vault;
    address public immutable token0;
    address public immutable token1;
    bytes32 public immutable id;

    uint256 public price0CumulativeLast;
    uint256 public price1CumulativeLast;
    uint32 public blockTimestampLast;
    /// UQ112x112 averages over the last window: token1 per token0, and token0 per token1. Zero until the first update().
    uint224 public price0Average;
    uint224 public price1Average;

    error NoReserves();
    error PeriodNotElapsed();
    error InvalidToken();

    constructor(IVaultOracleSource vault_, address tokenA, address tokenB) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        vault = vault_;
        token0 = t0;
        token1 = t1;
        id = VaultOracleLibrary.poolId(t0, t1);
        (uint112 reserve0, uint112 reserve1, uint32 last) = vault_.pools(id);
        if (reserve0 == 0 || reserve1 == 0) revert NoReserves(); // the pool must exist and hold liquidity
        (price0CumulativeLast, price1CumulativeLast) = vault_.oracles(id);
        blockTimestampLast = last;
    }

    function update() external {
        (uint256 price0Cumulative, uint256 price1Cumulative, uint32 blockTimestamp) =
            VaultOracleLibrary.currentCumulativePrices(vault, id);
        unchecked {
            uint32 timeElapsed = blockTimestamp - blockTimestampLast; // overflow is desired
            if (timeElapsed < PERIOD) revert PeriodNotElapsed();
            // cumulative differences wrap; each average is below 2^224 because a reserve ratio is below 2^112
            price0Average = uint224((price0Cumulative - price0CumulativeLast) / timeElapsed);
            price1Average = uint224((price1Cumulative - price1CumulativeLast) / timeElapsed);
        }
        price0CumulativeLast = price0Cumulative;
        price1CumulativeLast = price1Cumulative;
        blockTimestampLast = blockTimestamp;
    }

    /// amountIn of token at the window's average price, in the other token. Returns 0 before the first update().
    // ponytail: price * amountIn reverts above 2^256 (amountIn up to 2^32 is always safe); use a full mulDiv if larger amounts matter
    function consult(address token, uint256 amountIn) external view returns (uint256 amountOut) {
        if (token == token0) return (uint256(price0Average) * amountIn) >> 112;
        if (token == token1) return (uint256(price1Average) * amountIn) >> 112;
        revert InvalidToken();
    }
}

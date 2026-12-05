// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// The two views a TWAP consumer reads. Both vaults (Solidity and BALLS/Huff) answer them the same way for any
/// id that comes from poolId(token0, token1); the Huff port reads raw slots, so never pass an id from elsewhere.
interface IVaultOracleSource {
    function pools(bytes32 id) external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function oracles(bytes32 id) external view returns (uint256 price0CumulativeLast, uint256 price1CumulativeLast);
}

/// The vault's counterpart of UniswapV2OracleLibrary: the pool's cumulative prices as of this block, without
/// writing to the pool. A pool's accumulators only move when someone swaps or changes its liquidity (the vault
/// has no sync), so when the pool was last written in an earlier block this adds the time since then at the
/// current reserves, exactly as the vault's _update would.
library VaultOracleLibrary {
    function poolId(address token0, address token1) internal pure returns (bytes32) {
        return keccak256(abi.encode(token0, token1)); // the vault's poolId: token0 < token1
    }

    /// Cumulative prices as UQ112x112 times seconds. They wrap like Uniswap V2's: subtract two readings unchecked.
    function currentCumulativePrices(IVaultOracleSource vault, bytes32 id)
        internal
        view
        returns (uint256 price0Cumulative, uint256 price1Cumulative, uint32 blockTimestamp)
    {
        blockTimestamp = uint32(block.timestamp);
        (price0Cumulative, price1Cumulative) = vault.oracles(id);
        (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast) = vault.pools(id);
        unchecked {
            uint32 timeElapsed = blockTimestamp - blockTimestampLast; // overflow is desired
            if (timeElapsed > 0 && reserve0 != 0 && reserve1 != 0) {
                price0Cumulative += (uint256(reserve1) << 112) / reserve0 * timeElapsed;
                price1Cumulative += (uint256(reserve0) << 112) / reserve1 * timeElapsed;
            }
        }
    }
}

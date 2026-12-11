// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {VaultLedger} from "./VaultLedger.sol";
import {IHuffSwapFlashCallee} from "../interfaces/IHuffSwapFlashCallee.sol";

interface IWETH {
    function deposit() external payable;
}

/// @title HuffSwapVault
/// @notice Singleton: ERC-6909 internal balances (VaultLedger) plus Uniswap V2 pools as internal records.
///         LP shares are ERC-6909 tokens with `id = uint256(poolId)`.
contract HuffSwapVault is VaultLedger {
    error Expired();
    error UnsortedTokens();
    error InsufficientLiquidityMinted();
    error InsufficientLiquidityBurned();
    error InsufficientAmount0();
    error InsufficientAmount1();
    error Overflow();
    error PoolIdCollision();
    error InvalidPath();
    error InsufficientLiquidity();
    error InsufficientOutputAmount();
    error ExcessiveInputAmount();

    event Mint(bytes32 indexed poolId, address indexed sender, uint256 amount0, uint256 amount1, uint256 shares);
    event Burn(bytes32 indexed poolId, address indexed sender, uint256 amount0, uint256 amount1, uint256 shares);
    event Sync(bytes32 indexed poolId, uint112 reserve0, uint112 reserve1);
    event Swap(
        bytes32 indexed poolId,
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out
    );

    struct Pool {
        uint112 reserve0;
        uint112 reserve1;
        uint32 blockTimestampLast;
    }

    struct Oracle {
        uint256 price0CumulativeLast;
        uint256 price1CumulativeLast;
    }

    uint256 public constant MINIMUM_LIQUIDITY = 1000;

    /// @notice The wrapped-ether token `depositETH` wraps into. Fixed at deployment.
    address public immutable WETH;

    constructor(address weth) {
        WETH = weth;
    }

    /// @dev Listed before nonReentrant: an expired call reverts Expired() before the lock is read or written, so it
    ///      also reverts Expired() inside a locked call or a static call.
    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    mapping(bytes32 poolId => Pool) public pools;
    mapping(bytes32 poolId => Oracle) public oracles;

    /// @notice Wraps `msg.value` into WETH and credits it to the caller's internal balance. The only payable function.
    /// @dev WETH is trusted, so the credit is `msg.value` and the balance is not measured as in `_pull`.
    function depositETH() external payable nonReentrant returns (uint256) {
        if (msg.value == 0) revert InsufficientInputAmount();
        IWETH(WETH).deposit{value: msg.value}();
        uint256 id = _tokenId(WETH);
        _credit(msg.sender, id, msg.value);
        emit Transfer(msg.sender, address(0), msg.sender, id, msg.value);
        return msg.value;
    }

    /// @notice Pool key for a token pair. Tokens must be sorted (token0 < token1), otherwise the id matches no pool.
    function poolId(address token0, address token1) public pure returns (bytes32 id) {
        assembly ("memory-safe") {
            mstore(0x00, token0)
            mstore(0x20, token1)
            id := keccak256(0x00, 0x40)
        }
    }

    /// @notice Adds liquidity paid from the caller's wallet (needs token approvals). Shares go to the caller's ledger.
    function addLiquidity(
        address token0,
        address token1,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256, uint256, uint256) {
        return _add(token0, token1, amount0Desired, amount1Desired, amount0Min, amount1Min, true);
    }

    /// @notice Adds liquidity paid from the caller's internal balances.
    function addLiquidityInternal(
        address token0,
        address token1,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256, uint256, uint256) {
        return _add(token0, token1, amount0Desired, amount1Desired, amount0Min, amount1Min, false);
    }

    /// @dev The mins apply to the optimal amounts. From the wallet, they apply again to what was actually paired
    ///      after the pull (see _pullPaired), so a fee-on-transfer token gives fewer shares, the pool never owes
    ///      more than it holds and no one donates the unpaired side.
    function _add(
        address token0,
        address token1,
        uint256 desired0,
        uint256 desired1,
        uint256 min0,
        uint256 min1,
        bool fromWallet
    ) private returns (uint256 amount0, uint256 amount1, uint256 shares) {
        if (desired0 > type(uint112).max || desired1 > type(uint112).max) revert Overflow();
        bytes32 id = _sortedPoolId(token0, token1);
        Pool memory p = pools[id];
        // read once: the lock is held across the token calls, and the ledger-only functions a token hook can run do
        // not change a supply
        uint256 supply = totalSupply[uint256(id)];
        (amount0, amount1) = _optimalAmounts(supply, p, desired0, desired1);
        if (amount0 < min0) revert InsufficientAmount0();
        if (amount1 < min1) revert InsufficientAmount1();
        if (fromWallet) {
            (amount0, amount1) = _pullPaired(supply, p, token0, token1, amount0, amount1, min0, min1);
        } else {
            _debit(msg.sender, _tokenId(token0), amount0);
            _debit(msg.sender, _tokenId(token1), amount1);
        }
        shares = _mintShares(id, p, supply, amount0, amount1);
        _update(id, p, uint256(p.reserve0) + amount0, uint256(p.reserve1) + amount1);
        emit Mint(id, msg.sender, amount0, amount1, shares);
    }

    /// @dev Pulls both tokens, then pairs what was received (a fee-on-transfer side shrinks) and credits the
    ///      unpaired rest of the other side to the caller's internal balance. The mins apply to the paired amounts.
    function _pullPaired(
        uint256 supply,
        Pool memory p,
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        uint256 min0,
        uint256 min1
    ) private returns (uint256 paired0, uint256 paired1) {
        uint256 received0 = _pull(token0, amount0);
        uint256 received1 = _pull(token1, amount1);
        // nothing lost to a fee: the amounts are already paired. A first mint that lost some goes on: the pairing keeps
        // what arrived (any ratio), the mins apply to it and there is no excess
        if (received0 == amount0 && received1 == amount1) {
            return (received0, received1);
        }
        (paired0, paired1) = _optimalAmounts(supply, p, received0, received1);
        if (paired0 < min0) revert InsufficientAmount0();
        if (paired1 < min1) revert InsufficientAmount1();
        _creditExcess(token0, received0 - paired0);
        _creditExcess(token1, received1 - paired1);
    }

    function _creditExcess(address token, uint256 excess) private {
        if (excess == 0) return;
        uint256 tokenId = _tokenId(token);
        _credit(msg.sender, tokenId, excess);
        emit Transfer(msg.sender, address(0), msg.sender, tokenId, excess);
    }

    /// @dev Router V2 `_addLiquidity`: optimal amounts, rounded down. Unchecked: the desired amounts are uint112
    ///      (checked in _add, and _pull returns no more than asked), and so are the reserves, so each product is
    ///      below 2^224; a supply != 0 means both reserves are != 0.
    function _optimalAmounts(uint256 supply, Pool memory p, uint256 desired0, uint256 desired1)
        private
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (supply == 0) return (desired0, desired1);
        unchecked {
            uint256 amount1Optimal = desired0 * p.reserve1 / p.reserve0;
            if (amount1Optimal <= desired1) return (desired0, amount1Optimal);
            return (desired1 * p.reserve0 / p.reserve1, desired1);
        }
    }

    /// @dev V2 share formula for the amounts the pool is about to hold. The first mint also locks
    ///      MINIMUM_LIQUIDITY on address(0). Credits the shares to msg.sender.
    function _mintShares(bytes32 id, Pool memory p, uint256 supply, uint256 amount0, uint256 amount1)
        private
        returns (uint256 shares)
    {
        if (supply == 0) {
            if (uint256(id) <= type(uint160).max) revert PoolIdCollision();
            // both amounts are uint112 (see _optimalAmounts): the product is below 2^224
            unchecked {
                shares = FixedPointMathLib.sqrt(amount0 * amount1);
            }
            if (shares <= MINIMUM_LIQUIDITY) revert InsufficientLiquidityMinted();
            shares -= MINIMUM_LIQUIDITY;
            // the supply the shares add to: one write below, MINIMUM_LIQUIDITY + shares
            supply = MINIMUM_LIQUIDITY;
            _credit(address(0), uint256(id), MINIMUM_LIQUIDITY);
            emit Transfer(msg.sender, address(0), address(0), uint256(id), MINIMUM_LIQUIDITY);
        } else {
            shares = FixedPointMathLib.min(amount0 * supply / p.reserve0, amount1 * supply / p.reserve1);
            if (shares == 0) revert InsufficientLiquidityMinted();
        }
        totalSupply[uint256(id)] = supply + shares;
        _credit(msg.sender, uint256(id), shares);
        emit Transfer(msg.sender, address(0), msg.sender, uint256(id), shares);
    }

    /// @notice Burns shares and sends both tokens to the caller's wallet.
    function removeLiquidity(
        address token0,
        address token1,
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = _remove(token0, token1, shares, amount0Min, amount1Min);
        SafeTransferLib.safeTransfer(token0, msg.sender, amount0);
        SafeTransferLib.safeTransfer(token1, msg.sender, amount1);
    }

    /// @notice Burns shares and credits both tokens to the caller's internal balances.
    function removeLiquidityInternal(
        address token0,
        address token1,
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = _remove(token0, token1, shares, amount0Min, amount1Min);
        _credit(msg.sender, _tokenId(token0), amount0);
        _credit(msg.sender, _tokenId(token1), amount1);
    }

    /// @dev All state is final when this returns; the caller only delivers the tokens (CEI).
    function _remove(address token0, address token1, uint256 shares, uint256 min0, uint256 min1)
        private
        returns (uint256 amount0, uint256 amount1)
    {
        bytes32 id = _sortedPoolId(token0, token1);
        Pool memory p = pools[id];
        uint256 supply = totalSupply[uint256(id)];
        if (supply == 0) revert InsufficientLiquidityBurned();

        amount0 = shares * p.reserve0 / supply;
        amount1 = shares * p.reserve1 / supply;
        if (amount0 == 0 || amount1 == 0) revert InsufficientLiquidityBurned();
        if (amount0 < min0) revert InsufficientAmount0();
        if (amount1 < min1) revert InsufficientAmount1();

        _debit(msg.sender, uint256(id), shares);
        totalSupply[uint256(id)] = supply - shares;
        emit Transfer(msg.sender, msg.sender, address(0), uint256(id), shares);
        _update(id, p, p.reserve0 - amount0, p.reserve1 - amount1);
        emit Burn(id, msg.sender, amount0, amount1, shares);
    }

    /// @notice Multi-hop exact-in swap paid from and credited to the caller's internal balances.
    function swapInternal(address[] calldata path, uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountOut)
    {
        if (path.length < 2) revert InvalidPath();
        _debit(msg.sender, _tokenId(path[0]), amountIn);
        amountOut = _route(path, amountIn, amountOutMin);
        _credit(msg.sender, _tokenId(path[path.length - 1]), amountOut);
    }

    /// @notice Multi-hop exact-in swap: pulls path[0] (the received amount is what is swapped), pushes the output to `to`.
    function swapExactIn(address[] calldata path, uint256 amountIn, uint256 amountOutMin, address to, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountOut)
    {
        if (path.length < 2) revert InvalidPath();
        if (to == address(this)) revert InvalidReceiver();
        amountOut = _route(path, _pull(path[0], amountIn), amountOutMin);
        SafeTransferLib.safeTransfer(path[path.length - 1], to, amountOut);
    }

    /// @notice Multi-hop exact-in swap: pulls path[0] from the wallet, credits the output to the caller's internal balance.
    function swapToInternal(address[] calldata path, uint256 amountIn, uint256 amountOutMin, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountOut)
    {
        if (path.length < 2) revert InvalidPath();
        amountOut = _route(path, _pull(path[0], amountIn), amountOutMin);
        _credit(msg.sender, _tokenId(path[path.length - 1]), amountOut);
    }

    /// @notice Multi-hop exact-in swap: debits path[0] from the caller's internal balance, pushes the output to `to`.
    function swapFromInternal(
        address[] calldata path,
        uint256 amountIn,
        uint256 amountOutMin,
        address to,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256 amountOut) {
        if (path.length < 2) revert InvalidPath();
        if (to == address(this)) revert InvalidReceiver();
        _debit(msg.sender, _tokenId(path[0]), amountIn);
        amountOut = _route(path, amountIn, amountOutMin);
        SafeTransferLib.safeTransfer(path[path.length - 1], to, amountOut);
    }

    function _route(address[] calldata path, uint256 amountIn, uint256 amountOutMin)
        private
        returns (uint256 amountOut)
    {
        amountOut = amountIn;
        address tokenIn = path[0];
        for (uint256 i = 1; i < path.length; ++i) {
            address tokenOut = path[i];
            amountOut = _swap(tokenIn, tokenOut, amountOut);
            tokenIn = tokenOut;
        }
        if (amountOut < amountOutMin) revert InsufficientOutputAmount();
    }

    /// @dev V2 formula (0.3% fee). The K check is implied: amountOut is computed here, not chosen by the caller.
    function _swap(address tokenIn, address tokenOut, uint256 amountIn) private returns (uint256 amountOut) {
        if (amountIn == 0) revert InsufficientInputAmount();
        if (amountIn > type(uint112).max) revert Overflow();
        bool zeroForOne = tokenIn < tokenOut;
        bytes32 id = zeroForOne ? poolId(tokenIn, tokenOut) : poolId(tokenOut, tokenIn);
        Pool memory p = pools[id];
        (uint256 reserveIn, uint256 reserveOut) =
            zeroForOne ? (uint256(p.reserve0), uint256(p.reserve1)) : (uint256(p.reserve1), uint256(p.reserve0));
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();

        // unchecked: amountIn and both reserves are uint112, so the numerator is below 2^234; the denominator is
        // != 0 (reserveIn != 0) and above amountInWithFee * reserveOut / reserveOut, so amountOut < reserveOut
        unchecked {
            uint256 amountInWithFee = amountIn * 997;
            amountOut = amountInWithFee * reserveOut / (reserveIn * 1000 + amountInWithFee);
            if (amountOut == 0) revert InsufficientOutputAmount();

            if (zeroForOne) {
                _update(id, p, reserveIn + amountIn, reserveOut - amountOut);
                emit Swap(id, msg.sender, amountIn, 0, 0, amountOut);
            } else {
                _update(id, p, reserveOut - amountOut, reserveIn + amountIn);
                emit Swap(id, msg.sender, 0, amountIn, amountOut, 0);
            }
        }
    }

    /// @notice Multi-hop exact-out swap: pulls exactly the needed amount of path[0] from the wallet (the vault must
    ///         receive exactly that, so fee-on-transfer and over-delivering tokens revert `InsufficientInputAmount()`)
    ///         and pushes `amountOut` of the last token to `to`. Pools are written from the last to the first, so the
    ///         Sync/Swap logs come in reverse path order. The pull comes after the pools are written: the amount is only
    ///         known then. Returns the amount pulled.
    function swapExactOut(address[] calldata path, uint256 amountOut, uint256 amountInMax, address to, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountIn)
    {
        if (path.length < 2) revert InvalidPath();
        if (to == address(this)) revert InvalidReceiver();
        amountIn = _routeOut(path, amountOut, amountInMax);
        _pullExact(path[0], amountIn);
        SafeTransferLib.safeTransfer(path[path.length - 1], to, amountOut);
    }

    /// @notice Multi-hop exact-out swap paid from and credited to the caller's internal balances. Logs come in
    ///         reverse path order. Returns the amount debited.
    function swapExactOutInternal(address[] calldata path, uint256 amountOut, uint256 amountInMax, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountIn)
    {
        if (path.length < 2) revert InvalidPath();
        amountIn = _routeOut(path, amountOut, amountInMax);
        _debit(msg.sender, _tokenId(path[0]), amountIn);
        _credit(msg.sender, _tokenId(path[path.length - 1]), amountOut);
    }

    /// @notice Multi-hop exact-out swap: pulls exactly the needed path[0] from the wallet (as in swapExactOut) and
    ///         credits `amountOut` to the caller's internal balance. Logs come in reverse path order. Returns the
    ///         amount pulled.
    function swapExactOutToInternal(address[] calldata path, uint256 amountOut, uint256 amountInMax, uint256 deadline)
        external
        ensure(deadline)
        nonReentrant
        returns (uint256 amountIn)
    {
        if (path.length < 2) revert InvalidPath();
        amountIn = _routeOut(path, amountOut, amountInMax);
        _pullExact(path[0], amountIn);
        _credit(msg.sender, _tokenId(path[path.length - 1]), amountOut);
    }

    /// @notice Multi-hop exact-out swap: debits the needed path[0] from the caller's internal balance and pushes
    ///         `amountOut` to `to`. Logs come in reverse path order. Returns the amount debited.
    function swapExactOutFromInternal(
        address[] calldata path,
        uint256 amountOut,
        uint256 amountInMax,
        address to,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256 amountIn) {
        if (path.length < 2) revert InvalidPath();
        if (to == address(this)) revert InvalidReceiver();
        amountIn = _routeOut(path, amountOut, amountInMax);
        _debit(msg.sender, _tokenId(path[0]), amountIn);
        SafeTransferLib.safeTransfer(path[path.length - 1], to, amountOut);
    }

    /// @notice Exact-output swap whose input is paid after a callback: writes every pool on the path, sends amountOut of
    ///         path[last] to `to`, calls huffSwapFlashCallback(amountIn, data) on msg.sender, then pulls exactly amountIn
    ///         of path[0] from msg.sender (approval). Returns amountIn.
    /// @dev Payment is the pull alone, as in swapExactOut: tokens sent to the vault during the callback are a donation,
    ///      and fee-on-transfer and over-delivering inputs revert `InsufficientInputAmount()`. The lock is held across
    ///      the callback, so it reaches only the four lock-free ledger functions and the views. Logs come in reverse
    ///      path order. See IHuffSwapFlashCallee for what integrators must do.
    function flashSwapThenPay(
        address[] calldata path,
        uint256 amountOut,
        uint256 amountInMax,
        address to,
        bytes calldata data,
        uint256 deadline
    ) external ensure(deadline) nonReentrant returns (uint256 amountIn) {
        if (path.length < 2) revert InvalidPath();
        if (to == address(this)) revert InvalidReceiver();
        amountIn = _routeOut(path, amountOut, amountInMax);
        SafeTransferLib.safeTransfer(path[path.length - 1], to, amountOut);
        IHuffSwapFlashCallee(msg.sender).huffSwapFlashCallback(amountIn, data);
        _pullExact(path[0], amountIn);
    }

    /// @dev Walks the path from the last pool to the first: each hop quotes on the pool as the hop after it left it
    ///      and writes it, so a path that repeats a pool stays consistent.
    function _routeOut(address[] calldata path, uint256 amountOut, uint256 amountInMax)
        private
        returns (uint256 amountIn)
    {
        amountIn = amountOut;
        uint256 i = path.length - 1;
        address tokenOut = path[i];
        while (i != 0) {
            unchecked {
                --i;
            }
            address tokenIn = path[i];
            amountIn = _swapOut(tokenIn, tokenOut, amountIn);
            tokenOut = tokenIn;
        }
        if (amountIn > amountInMax) revert ExcessiveInputAmount();
    }

    /// @dev V2 getAmountIn. The checks before any arithmetic keep it Panic-free: reserveIn < 2^112 and
    ///      amountOut < reserveOut < 2^112.
    function _swapOut(address tokenIn, address tokenOut, uint256 amountOut) private returns (uint256 amountIn) {
        if (amountOut == 0) revert InsufficientOutputAmount();
        bool zeroForOne = tokenIn < tokenOut;
        bytes32 id = zeroForOne ? poolId(tokenIn, tokenOut) : poolId(tokenOut, tokenIn);
        Pool memory p = pools[id];
        (uint256 reserveIn, uint256 reserveOut) =
            zeroForOne ? (uint256(p.reserve0), uint256(p.reserve1)) : (uint256(p.reserve1), uint256(p.reserve0));
        if (reserveIn == 0 || amountOut >= reserveOut) revert InsufficientLiquidity();

        // unchecked: the numerator is below 2^234 and the denominator >= 997, so amountIn < 2^234 and
        // reserveIn + amountIn < 2^235 (_update then reverts Overflow() above uint112)
        unchecked {
            amountIn = reserveIn * amountOut * 1000 / ((reserveOut - amountOut) * 997) + 1;

            if (zeroForOne) {
                _update(id, p, reserveIn + amountIn, reserveOut - amountOut);
                emit Swap(id, msg.sender, amountIn, 0, 0, amountOut);
            } else {
                _update(id, p, reserveOut - amountOut, reserveIn + amountIn);
                emit Swap(id, msg.sender, 0, amountIn, amountOut, 0);
            }
        }
    }

    /// @dev The vault must receive exactly `amount`: less (fee on transfer) or more (an over-delivering token)
    ///      reverts, so nothing is left stuck in the vault.
    function _pullExact(address token, uint256 amount) private {
        if (_pullUncapped(token, amount) != amount) revert InsufficientInputAmount();
    }

    function _sortedPoolId(address token0, address token1) private pure returns (bytes32) {
        if (token0 >= token1 || token0 == address(0)) revert UnsortedTokens();
        return poolId(token0, token1);
    }

    /// @dev Same as UniswapV2Pair._update: uint112 bounds, TWAP accumulators, packed reserves, Sync.
    ///      `p` is the pool as it was before this operation.
    function _update(bytes32 id, Pool memory p, uint256 balance0, uint256 balance1) internal {
        if (balance0 > type(uint112).max || balance1 > type(uint112).max) revert Overflow();
        uint32 blockTimestamp = uint32(block.timestamp);
        unchecked {
            uint32 timeElapsed = blockTimestamp - p.blockTimestampLast; // overflow is desired
            if (timeElapsed > 0 && p.reserve0 != 0 && p.reserve1 != 0) {
                Oracle storage o = oracles[id];
                o.price0CumulativeLast += (uint256(p.reserve1) << 112) / p.reserve0 * timeElapsed;
                o.price1CumulativeLast += (uint256(p.reserve0) << 112) / p.reserve1 * timeElapsed;
            }
        }
        pools[id] = Pool(uint112(balance0), uint112(balance1), blockTimestamp);
        emit Sync(id, uint112(balance0), uint112(balance1));
    }
}

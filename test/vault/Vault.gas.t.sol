// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "forge-std/mocks/MockERC20.sol";
import {WETH} from "solady/tokens/WETH.sol";
import {ILPToken} from "src/interfaces/ILPToken.sol";
import {IERC20} from "src/interfaces/IERC20.sol";
import {HuffSwapVault} from "src/vault/HuffSwapVault.sol";
import {IVault} from "./IVault.sol";
import {etchWETH} from "./mocks.sol";

// Gas of the HuffSwap vault against Uniswap V2, on the same tokens, reserves and amounts. Four arms:
//
// 1. Uniswap V2 core: the official UniswapV2Pair called the cheapest way, as MEV bots do. The bot pushes tokenIn to
//    the first pair and calls swap on each pair with amounts computed off-chain. Includes the token transfer and the
//    swap calls; excludes the quote (no router, no getReserves in the measured call).
// 2. Uniswap V2 + Router02: the official UniswapV2Router02, called by a token holder (the bot) whose approvals to
//    the router (tokens and LP tokens) are already set: swapExactTokensForTokens, swapTokensForExactTokens, addLiquidity, removeLiquidity.
//    Includes everything the router does on-chain (quotes from getReserves, pairFor, getPair on addLiquidity,
//    transferFrom of the tokens or LP tokens) and decoding the amounts it returns; excludes the approvals.
// 3. HuffSwap vault in Solidity (VaultGasTest).
// 4. HuffSwap vault in BALLS/Huff (VaultGasTestHuff in HuffSwap.t.sol, through the _deployVault seam).
//
// Uniswap V2 runs from the official build artifacts in test/artifacts/ (@uniswap/v2-core 1.0.1, solc 0.5.16;
// @uniswap/v2-periphery 1.1.0-beta.0, solc 0.6.6), with solady's WETH as Router02's WETH. The pairs come from
// UniswapV2Factory.createPair, at the address Router02 derives from INIT_CODE_HASH. feeTo is never set: no protocol
// fee, like the vault.
//
// Every arm is measured the same way: gasleft() inside VaultBot (FlashBot for test_gasFlashSwap) around the calls of one action, so each includes
// the bot's Solidity call overhead (ABI encoding, the CALL, return decoding) and none includes the 21,000 base cost
// or the transaction calldata. Each measured call is the first access to the router, the factory, the pairs, the
// vault, the tokens and their slots in its transaction: every row replays a snapshot taken before the test reads any
// of them, so the figures are the same with forge's isolate on (the default) or off. Gas refunds are settled at the
// end of the transaction, so gasleft() shows none, for any arm; test_gasComparison, test_gasExactOut and test_gasFlashSwap print them on a
// second line for the rows that earn one. Uniswap V2 earns them (its storage lock, and in removeLiquidity the pair's own LP balance,
// are restored within the transaction), so its rows overstate what it costs; the vault locks with transient storage
// and earns none, except the zero-fee loan baseline of test_gasFlashSwap (5,600); flashSwapThenPay prints no refund.

/// Cheatcodes that forge-std 1.8.2's Vm lacks: snapshotState/revertToState (the deprecated snapshot/revertTo warn)
/// and lastFrameGas (the deprecated lastCallGas warns).
interface VmState {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
    function lastFrameGas() external view returns (Vm.Gas memory);
}

/// The UniswapV2Factory function the bench calls.
interface IUniswapV2Factory {
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

/// The UniswapV2Router02 functions the bench calls.
interface IUniswapV2Router02 {
    function factory() external view returns (address);

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function swapTokensForExactTokens(
        uint256 amountOut,
        uint256 amountInMax,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);

    function removeLiquidity(
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB);
}

/// Trader contract. Gas is measured inside it so all arms pay the same call overhead.
contract VaultBot {
    HuffSwapVault immutable vault;
    IUniswapV2Router02 immutable router;

    constructor(HuffSwapVault _vault, IUniswapV2Router02 _router) {
        vault = _vault;
        router = _router;
    }

    function approve(address token, address spender) external {
        IERC20(token).approve(spender, type(uint256).max);
    }

    /// Uniswap V2 core: push tokenIn to the first pair, then pair -> pair -> bot.
    function v2Swap(address tokenIn, uint256 amountIn, address[] calldata pairs, uint256[2][] calldata outs)
        external
        returns (uint256 gasUsed)
    {
        uint256 g = gasleft();
        IERC20(tokenIn).transfer(pairs[0], amountIn);
        for (uint256 i; i < pairs.length; ++i) {
            address to = i + 1 < pairs.length ? pairs[i + 1] : address(this);
            ILPToken(pairs[i]).swap(outs[i][0], outs[i][1], to, "");
        }
        gasUsed = g - gasleft();
    }

    /// Uniswap V2 + Router02: quote every hop, pull tokenIn into the first pair, then pair -> pair -> bot.
    function routerSwap(address[] calldata path, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 amountOut)
    {
        uint256 g = gasleft();
        uint256[] memory amounts = router.swapExactTokensForTokens(amountIn, 0, path, address(this), block.timestamp);
        gasUsed = g - gasleft();
        amountOut = amounts[amounts.length - 1];
    }

    /// Router02 swapTokensForExactTokens: quote every hop backwards, pull the input into the first pair, then
    /// pair -> pair -> bot.
    function routerSwapExactOut(address[] calldata path, uint256 amountOut)
        external
        returns (uint256 gasUsed, uint256 amountIn)
    {
        uint256 g = gasleft();
        uint256[] memory amounts =
            router.swapTokensForExactTokens(amountOut, type(uint256).max, path, address(this), block.timestamp);
        gasUsed = g - gasleft();
        amountIn = amounts[0];
    }

    /// Router02 addLiquidity: optimal amounts from the reserves, both tokens pulled into the pair, LP tokens minted
    /// to the bot.
    function routerAddLiquidity(address t0, address t1, uint256 amount) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        router.addLiquidity(t0, t1, amount, amount, 0, 0, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    /// Router02 removeLiquidity: LP tokens pulled into the pair and burned, both tokens sent to the bot.
    function routerRemoveLiquidity(address t0, address t1, uint256 liquidity) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        router.removeLiquidity(t0, t1, liquidity, 0, 0, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapInternal(address[] calldata path, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 amountOut)
    {
        uint256 g = gasleft();
        amountOut = vault.swapInternal(path, amountIn, 0, block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapExactIn(address[] calldata path, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 amountOut)
    {
        uint256 g = gasleft();
        amountOut = vault.swapExactIn(path, amountIn, 0, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapToInternal(address[] calldata path, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 amountOut)
    {
        uint256 g = gasleft();
        amountOut = vault.swapToInternal(path, amountIn, 0, block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapFromInternal(address[] calldata path, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 amountOut)
    {
        uint256 g = gasleft();
        amountOut = vault.swapFromInternal(path, amountIn, 0, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapExactOutInternal(address[] calldata path, uint256 amountOut)
        external
        returns (uint256 gasUsed, uint256 amountIn)
    {
        uint256 g = gasleft();
        amountIn = vault.swapExactOutInternal(path, amountOut, type(uint256).max, block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapExactOut(address[] calldata path, uint256 amountOut)
        external
        returns (uint256 gasUsed, uint256 amountIn)
    {
        uint256 g = gasleft();
        amountIn = vault.swapExactOut(path, amountOut, type(uint256).max, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapExactOutToInternal(address[] calldata path, uint256 amountOut)
        external
        returns (uint256 gasUsed, uint256 amountIn)
    {
        uint256 g = gasleft();
        amountIn = vault.swapExactOutToInternal(path, amountOut, type(uint256).max, block.timestamp);
        gasUsed = g - gasleft();
    }

    function vaultSwapExactOutFromInternal(address[] calldata path, uint256 amountOut)
        external
        returns (uint256 gasUsed, uint256 amountIn)
    {
        uint256 g = gasleft();
        amountIn = vault.swapExactOutFromInternal(path, amountOut, type(uint256).max, address(this), block.timestamp);
        gasUsed = g - gasleft();
    }

    function addLiquidity(address t0, address t1, uint256 amount, bool fromWallet) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        if (fromWallet) vault.addLiquidity(t0, t1, amount, amount, 0, 0, block.timestamp);
        else vault.addLiquidityInternal(t0, t1, amount, amount, 0, 0, block.timestamp);
        gasUsed = g - gasleft();
    }

    function removeLiquidity(address t0, address t1, uint256 shares, bool toWallet) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        if (toWallet) vault.removeLiquidity(t0, t1, shares, 0, 0, block.timestamp);
        else vault.removeLiquidityInternal(t0, t1, shares, 0, 0, block.timestamp);
        gasUsed = g - gasleft();
    }

    function deposit(address token, uint256 amount) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        vault.deposit(token, amount);
        gasUsed = g - gasleft();
    }

    function withdraw(address token, uint256 amount) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        vault.withdraw(token, amount);
        gasUsed = g - gasleft();
    }

    /// Gas of one vault call, measured around the CALL alone: both implementations get the same calldata and
    /// pay the same overhead. A revert is bubbled up.
    function exec(bytes calldata data) external returns (uint256 gasUsed) {
        return _exec(data, 0);
    }

    /// exec with ETH sent from the bot's own balance (depositETH).
    function execValue(bytes calldata data, uint256 value) external returns (uint256 gasUsed) {
        return _exec(data, value);
    }

    function _exec(bytes calldata data, uint256 value) private returns (uint256 gasUsed) {
        address target = address(vault);
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, data.offset, data.length)
            let g := gas()
            let ok := call(gas(), target, value, ptr, data.length, 0, 0)
            gasUsed := sub(g, gas())
            if iszero(ok) {
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
        }
    }
}

/// Zero-fee lender stub for the baseline row: sends the bot `amount` of `token`, calls it back, pulls the same amount.
contract FlashLender {
    function lend(address token, uint256 amount, bytes calldata data) external {
        IERC20(token).transfer(msg.sender, amount);
        FlashBot(msg.sender).lendCallback(amount, data);
        IERC20(token).transferFrom(msg.sender, address(this), amount);
    }
}

/// Trader for the flash rows (the callback target of flashSwapThenPay and of FlashLender), apart from VaultBot so
/// that its rows do not move. Every path starts at `tokenIn`.
contract FlashBot {
    HuffSwapVault immutable vault;
    FlashLender immutable lender;
    address immutable tokenIn;

    constructor(HuffSwapVault _vault, FlashLender _lender, address _tokenIn) {
        (vault, lender, tokenIn) = (_vault, _lender, _tokenIn);
    }

    function approve(address token, address spender) external {
        IERC20(token).approve(spender, type(uint256).max);
    }

    /// flashSwapThenPay with an empty `data`: the output comes to the bot, the callback does nothing, and the vault
    /// pulls the input on the bot's standing approval.
    function flash(address[] calldata path, uint256 amountOut) external returns (uint256 gasUsed, uint256 amountIn) {
        uint256 g = gasleft();
        amountIn = vault.flashSwapThenPay(path, amountOut, type(uint256).max, address(this), "", block.timestamp);
        gasUsed = g - gasleft();
    }

    /// Empty: the standing approval to the vault (set in setUp, like every row's) covers the pull.
    function huffSwapFlashCallback(uint256, bytes calldata) external {}

    /// Baseline: borrow the input for nothing, swapExactOut from the wallet, repay. The route travels in the loan's
    /// `data`, as a lender's callback gets it.
    function loanThenSwap(address[] calldata path, uint256 amountOut, uint256 amountIn)
        external
        returns (uint256 gasUsed, uint256 spent)
    {
        // the input swapExactOut charged, kept in transient storage (100 gas) and read after the clock stops
        uint256 g = gasleft();
        lender.lend(tokenIn, amountIn, abi.encode(path, amountOut));
        gasUsed = g - gasleft();
        assembly ("memory-safe") {
            spent := tload(0)
        }
    }

    function lendCallback(uint256 amount, bytes calldata data) external {
        (address[] memory path, uint256 amountOut) = abi.decode(data, (address[], uint256));
        uint256 spent = vault.swapExactOut(path, amountOut, type(uint256).max, address(this), block.timestamp);
        require(spent == amount, "loan size");
        assembly ("memory-safe") {
            tstore(0, spent)
        }
    }
}

contract VaultGasTest is Test {
    uint256 constant LIQ = 1000 ether;
    uint256 constant AMOUNT_IN = 1 ether;
    uint256 constant BOT_FUNDS = 100 ether;
    uint256 constant WARMUP_IN = 0.1 ether;
    /// What Router02's UniswapV2Library.pairFor hardcodes: keccak256 of UniswapV2Pair's creation code.
    bytes32 constant INIT_CODE_HASH = 0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f;

    HuffSwapVault vault;
    VaultBot bot;
    FlashBot flashBot; // standing approval to the vault, like the bot
    FlashBot loanBot; // standing approvals to the vault and the lender
    address A;
    address B;
    address C; // A < B < C
    address factory; // UniswapV2Factory
    IUniswapV2Router02 router;
    address[] uniPairs; // A/B, B/C, created by the factory
    // test inputs, read in setUp: without isolate, reading them in the test would warm the pools and pairs
    uint256 quarterShares; // a quarter of the bot's A/B shares in the vault
    uint256 quarterLp; // a quarter of the bot's A/B LP tokens (equal to quarterShares, see _assertSamePools)
    uint256[2][] outsUni1;
    uint256[2][] outsUni2;

    /// The implementation under test: the Solidity reference here, the Huff port in the *Huff subclass.
    function _deployVault() internal virtual returns (HuffSwapVault) {
        return new HuffSwapVault(etchWETH(vm));
    }

    function setUp() public {
        address[3] memory t = [address(new MockERC20()), address(new MockERC20()), address(new MockERC20())];
        _sort(t);
        (A, B, C) = (t[0], t[1], t[2]);
        for (uint256 i; i < 3; ++i) {
            MockERC20(t[i]).initialize("T", "T", 18);
        }

        vault = _deployVault();
        // feeToSetter is this contract; feeTo stays unset
        factory = _deployArtifact("test/artifacts/UniswapV2Factory.json", abi.encode(address(this)));
        router = IUniswapV2Router02(
            _deployArtifact("test/artifacts/UniswapV2Router02.json", abi.encode(factory, address(new WETH())))
        );
        bot = new VaultBot(vault, router);
        uniPairs.push(_uniPair(A, B));
        uniPairs.push(_uniPair(B, C));

        // Steady state: the bot holds every token, outside and inside the vault, with approvals set.
        for (uint256 i; i < 3; ++i) {
            deal(t[i], address(this), 10 * LIQ);
            IERC20(t[i]).approve(address(vault), type(uint256).max);
            deal(t[i], address(bot), BOT_FUNDS);
            bot.approve(t[i], address(vault));
            bot.approve(t[i], address(router));
        }
        bot.approve(uniPairs[0], address(router)); // A/B LP tokens, for removeLiquidity
        vault.deposit(A, LIQ);
        vault.deposit(B, 2 * LIQ);
        vault.deposit(C, LIQ);
        vault.addLiquidityInternal(A, B, LIQ, LIQ, 0, 0, block.timestamp);
        vault.addLiquidityInternal(B, C, LIQ, LIQ, 0, 0, block.timestamp);
        bot.deposit(A, BOT_FUNDS / 2);
        bot.deposit(B, BOT_FUNDS / 2);
        bot.deposit(C, BOT_FUNDS / 2);
        // the bot also holds an internal WETH balance, so the depositETH row writes no balance for the first time
        vm.deal(address(bot), 10 ether);
        bot.execValue(abi.encodeCall(IVault.depositETH, ()), 1 ether);

        // Warm-up so reserves, TWAP slots and balances are all non-zero: one swap through each vault swap
        // function, and as many on the pairs (core and router), so pairs and vault pools keep the same reserves.
        vm.warp(block.timestamp + 12);
        address[] memory path = _path(A, B, C);
        bot.vaultSwapInternal(path, WARMUP_IN);
        bot.vaultSwapExactIn(path, WARMUP_IN);
        bot.vaultSwapToInternal(path, WARMUP_IN);
        bot.vaultSwapFromInternal(path, WARMUP_IN);
        for (uint256 i; i < 2; ++i) {
            bot.v2Swap(A, WARMUP_IN, uniPairs, _v2Outs(path, uniPairs, WARMUP_IN));
            bot.routerSwap(path, WARMUP_IN);
        }
        // warm the bot's share slot and both vault liquidity paths on A/B; the bot's LP balance the same way
        bot.addLiquidity(A, B, 1 ether, true);
        bot.addLiquidity(A, B, 1 ether, false);
        bot.routerAddLiquidity(A, B, 1 ether);
        bot.routerAddLiquidity(A, B, 1 ether);
        _assertSamePools();

        // test_gasEveryFunction: this contract holds an internal A balance and lets the bot spend part of it
        vault.deposit(A, 10 ether);
        vault.approve(address(bot), uint256(uint160(A)), 10 ether);
        quarterShares = vault.balanceOf(address(bot), uint256(_poolId(A, B))) / 4;
        quarterLp = IERC20(uniPairs[0]).balanceOf(address(bot)) / 4;
        address[] memory oneHop = _path(A, B);
        outsUni1 = _v2Outs(oneHop, _slice(uniPairs, 1), AMOUNT_IN);
        outsUni2 = _v2Outs(path, uniPairs, AMOUNT_IN);

        // test_gasFlashSwap: two traders with wallet funds, and a lender holding the input token
        FlashLender lender = new FlashLender();
        flashBot = new FlashBot(vault, lender, A);
        loanBot = new FlashBot(vault, lender, A);
        deal(A, address(lender), LIQ);
        for (uint256 i; i < 3; ++i) {
            deal(t[i], address(flashBot), BOT_FUNDS);
            deal(t[i], address(loanBot), BOT_FUNDS);
            flashBot.approve(t[i], address(vault));
            loanBot.approve(t[i], address(vault));
        }
        loanBot.approve(A, address(lender));
    }

    /// The Uniswap V2 artifacts are the official build: test/artifacts/UniswapV2Pair.json (the pair
    /// VaultDifferential runs against) hashes to Router02's INIT_CODE_HASH, and Router02 runs on the factory
    /// deployed here. setUp checks that the factory's pairs sit at the address Router02 derives.
    function test_uniswapArtifacts() public view {
        assertEq(
            keccak256(vm.getCode("test/artifacts/UniswapV2Pair.json")), INIT_CODE_HASH, "UniswapV2Pair creation code"
        );
        assertEq(router.factory(), factory, "Router02 factory");
    }

    /// One row per external function of the implementation under test (forge test --mt test_gasEveryFunction
    /// -vv; the same rows on VaultGasTest and VaultGasTestHuff). Plain rows measure the CALL into the vault
    /// alone; "bot:" rows go through the bot's Solidity helpers like the UniswapV2 rows, so only
    /// those compare with the pairs. Every row replays the post-setUp state from a snapshot and starts cold:
    /// first access to the vault, the tokens, the pairs and every slot in the transaction. Swaps and liquidity
    /// run 12 s after the last update (they pay the TWAP write) unless the row says "same block". Same caller
    /// (the bot) for every row.
    function test_gasEveryFunction() public {
        uint256 idA = uint256(uint160(A));
        bytes32 idAB = _poolId(A, B);
        address[] memory oneHop = _path(A, B);
        address[] memory twoHops = _path(A, B, C);
        address me = address(this);
        address b = address(bot);

        // setUp's last swaps ran in this block: no TWAP write
        uint256 t = block.timestamp;
        _row("swapInternal 1 hop, same block", abi.encodeCall(IVault.swapInternal, (oneHop, AMOUNT_IN, 0, t)));
        _row("swapInternal 2 hops, same block", abi.encodeCall(IVault.swapInternal, (twoHops, AMOUNT_IN, 0, t)));

        vm.warp(block.timestamp + 12);
        t = block.timestamp;
        _row("swapInternal 1 hop", abi.encodeCall(IVault.swapInternal, (oneHop, AMOUNT_IN, 0, t)));
        _row("swapInternal 2 hops", abi.encodeCall(IVault.swapInternal, (twoHops, AMOUNT_IN, 0, t)));
        _row("swapInternal 1 hop, B to A", abi.encodeCall(IVault.swapInternal, (_path(B, A), AMOUNT_IN, 0, t)));
        _row("swapInternal 2 hops, C to A", abi.encodeCall(IVault.swapInternal, (_path(C, B, A), AMOUNT_IN, 0, t)));
        _row("swapExactIn 1 hop", abi.encodeCall(IVault.swapExactIn, (oneHop, AMOUNT_IN, 0, b, t)));
        _row("swapExactIn 2 hops", abi.encodeCall(IVault.swapExactIn, (twoHops, AMOUNT_IN, 0, b, t)));
        _row("swapToInternal 1 hop", abi.encodeCall(IVault.swapToInternal, (oneHop, AMOUNT_IN, 0, t)));
        _row("swapToInternal 2 hops", abi.encodeCall(IVault.swapToInternal, (twoHops, AMOUNT_IN, 0, t)));
        _row("swapFromInternal 1 hop", abi.encodeCall(IVault.swapFromInternal, (oneHop, AMOUNT_IN, 0, b, t)));
        _row("swapFromInternal 2 hops", abi.encodeCall(IVault.swapFromInternal, (twoHops, AMOUNT_IN, 0, b, t)));
        // exact output: the amountOut that AMOUNT_IN buys on exact input (outsUni*), amountInMax unbounded
        uint256 out1 = outsUni1[0][1];
        uint256 out2 = outsUni2[1][1];
        uint256 max = type(uint256).max;
        _row("swapExactOut 1 hop", abi.encodeCall(IVault.swapExactOut, (oneHop, out1, max, b, t)));
        _row("swapExactOut 2 hops", abi.encodeCall(IVault.swapExactOut, (twoHops, out2, max, b, t)));
        _row("swapExactOutInternal 1 hop", abi.encodeCall(IVault.swapExactOutInternal, (oneHop, out1, max, t)));
        _row("swapExactOutInternal 2 hops", abi.encodeCall(IVault.swapExactOutInternal, (twoHops, out2, max, t)));
        _row("swapExactOutToInternal 1 hop", abi.encodeCall(IVault.swapExactOutToInternal, (oneHop, out1, max, t)));
        _row("swapExactOutToInternal 2 hops", abi.encodeCall(IVault.swapExactOutToInternal, (twoHops, out2, max, t)));
        _row(
            "swapExactOutFromInternal 1 hop", abi.encodeCall(IVault.swapExactOutFromInternal, (oneHop, out1, max, b, t))
        );
        _row(
            "swapExactOutFromInternal 2 hops",
            abi.encodeCall(IVault.swapExactOutFromInternal, (twoHops, out2, max, b, t))
        );
        // through the bot's Solidity helpers, like the pair rows: these two columns compare with each other
        _botRow("bot: swapInternal 1 hop", oneHop, false);
        _botRow("bot: swapInternal 2 hops", twoHops, false);
        _botRow("bot: swapExactIn 1 hop", oneHop, true);
        _botRow("bot: swapExactIn 2 hops", twoHops, true);
        _pairRow("bot: pair UniV2 1 hop", _slice(uniPairs, 1), outsUni1);
        _pairRow("bot: pair UniV2 2 hops", uniPairs, outsUni2);

        _row("addLiquidity", abi.encodeCall(IVault.addLiquidity, (A, B, AMOUNT_IN, AMOUNT_IN, 0, 0, t)));
        _row("addLiquidityInternal", abi.encodeCall(IVault.addLiquidityInternal, (A, B, AMOUNT_IN, AMOUNT_IN, 0, 0, t)));
        _row("removeLiquidity", abi.encodeCall(IVault.removeLiquidity, (A, B, quarterShares, 0, 0, t)));
        _row("removeLiquidityInternal", abi.encodeCall(IVault.removeLiquidityInternal, (A, B, quarterShares, 0, 0, t)));

        _row("deposit", abi.encodeCall(IVault.deposit, (A, AMOUNT_IN)));
        _row("withdraw", abi.encodeCall(IVault.withdraw, (C, AMOUNT_IN)));
        _rowValue("depositETH", abi.encodeCall(IVault.depositETH, ()), AMOUNT_IN);
        _row("transfer", abi.encodeCall(IVault.transfer, (me, idA, AMOUNT_IN))); // both balances non-zero
        _row("transferFrom", abi.encodeCall(IVault.transferFrom, (me, b, idA, AMOUNT_IN))); // spends an allowance
        _row("approve", abi.encodeCall(IVault.approve, (me, idA, AMOUNT_IN))); // zero to non-zero
        _row("setOperator", abi.encodeCall(IVault.setOperator, (me, true))); // zero to non-zero

        _row("balanceOf", abi.encodeCall(IVault.balanceOf, (b, idA)));
        _row("allowance", abi.encodeCall(IVault.allowance, (me, b, idA)));
        _row("isOperator", abi.encodeCall(IVault.isOperator, (b, me)));
        _row("totalSupply", abi.encodeCall(IVault.totalSupply, (uint256(idAB))));
        _row("pools", abi.encodeCall(IVault.pools, (idAB)));
        _row("oracles", abi.encodeCall(IVault.oracles, (idAB)));
        _row("poolId", abi.encodeCall(IVault.poolId, (A, B)));
        _row("supportsInterface", abi.encodeCall(IVault.supportsInterface, (bytes4(0x0f632fb3))));
        _row("MINIMUM_LIQUIDITY", abi.encodeCall(IVault.MINIMUM_LIQUIDITY, ()));
        _row("WETH", abi.encodeCall(IVault.WETH, ()));

        emit log_named_uint("runtime size (bytes)", address(vault).code.length);
    }

    /// The four arms side by side (forge test --mt test_gasComparison -vv): the Uniswap V2 rows print the same on
    /// VaultGasTest and VaultGasTestHuff, the vault rows are the implementation under test. Every row replays the
    /// post-setUp state from a snapshot 12 s later, so every arm pays the TWAP write, starts cold and trades on
    /// pools with the same reserves: each swap row must return the same amount out.
    function test_gasComparison() public {
        vm.warp(block.timestamp + 12);
        _swapRows("swap 1 hop      | ", _path(A, B), _slice(uniPairs, 1), outsUni1);
        _swapRows("swap 2 hops     | ", _path(A, B, C), uniPairs, outsUni2);

        _gasRow(
            "addLiquidity    | UniV2 Router02 addLiquidity", abi.encodeCall(bot.routerAddLiquidity, (A, B, AMOUNT_IN))
        );
        _gasRow(
            "addLiquidity    | vault addLiquidity (wallet)", abi.encodeCall(bot.addLiquidity, (A, B, AMOUNT_IN, true))
        );
        _gasRow(
            "addLiquidity    | vault addLiquidityInternal", abi.encodeCall(bot.addLiquidity, (A, B, AMOUNT_IN, false))
        );
        _gasRow(
            "removeLiquidity | UniV2 Router02 removeLiquidity",
            abi.encodeCall(bot.routerRemoveLiquidity, (A, B, quarterLp))
        );
        _gasRow(
            "removeLiquidity | vault removeLiquidity (wallet)",
            abi.encodeCall(bot.removeLiquidity, (A, B, quarterShares, true))
        );
        _gasRow(
            "removeLiquidity | vault removeLiquidityInternal",
            abi.encodeCall(bot.removeLiquidity, (A, B, quarterShares, false))
        );
        _gasRow("deposit         | vault deposit", abi.encodeCall(bot.deposit, (A, AMOUNT_IN)));
        _gasRow("withdraw        | vault withdraw", abi.encodeCall(bot.withdraw, (C, AMOUNT_IN)));
    }

    /// The vault's mixed swaps (wallet in, internal out and the reverse), measured like test_gasComparison.
    function test_gasMixedSwaps() public {
        vm.warp(block.timestamp + 12);
        address[] memory oneHop = _path(A, B);
        address[] memory twoHops = _path(A, B, C);
        uint256 out1 = outsUni1[0][1];
        uint256 out2 = outsUni2[1][1];
        _swapRow(
            "1 hop  | vault swapToInternal (pull)", abi.encodeCall(bot.vaultSwapToInternal, (oneHop, AMOUNT_IN)), out1
        );
        _swapRow(
            "1 hop  | vault swapFromInternal (push)",
            abi.encodeCall(bot.vaultSwapFromInternal, (oneHop, AMOUNT_IN)),
            out1
        );
        _swapRow(
            "2 hops | vault swapToInternal (pull)", abi.encodeCall(bot.vaultSwapToInternal, (twoHops, AMOUNT_IN)), out2
        );
        _swapRow(
            "2 hops | vault swapFromInternal (push)",
            abi.encodeCall(bot.vaultSwapFromInternal, (twoHops, AMOUNT_IN)),
            out2
        );
    }

    /// Router02's swapTokensForExactTokens and the four exact-output swaps, 1 and 2 hops, for the amountOut that
    /// AMOUNT_IN buys on exact input (forge test --mt test_gasExactOut -vv). Each must pull or debit at most
    /// AMOUNT_IN, and every vault row must charge what Router02 does. V2 core has no row: a bot's direct pair swap
    /// is the same for exact input and exact output (the amounts are computed off-chain).
    function test_gasExactOut() public {
        vm.warp(block.timestamp + 12);
        address[] memory oneHop = _path(A, B);
        address[] memory twoHops = _path(A, B, C);
        _exactOutRows("1 hop  | ", oneHop, outsUni1[0][1]);
        _exactOutRows("2 hops | ", twoHops, outsUni2[1][1]);
    }

    /// flashSwapThenPay against the same trade done as a zero-fee loan of the input followed by swapExactOut, for the
    /// amountOut that AMOUNT_IN buys on exact input (forge test --mt test_gasFlashSwap -vv). The flash row is the call
    /// on the vault, callback included (empty: the bot's standing approval pays the pull). The loan row is the
    /// call on the lender: transfer of the input to the bot, the callback that runs swapExactOut from the bot's
    /// wallet (its approvals to the vault are standing) and the repayment pulled back. Both must charge what
    /// Router02 does.
    function test_gasFlashSwap() public {
        vm.warp(block.timestamp + 12);
        _flashRows("1 hop  | ", _path(A, B), outsUni1[0][1]);
        _flashRows("2 hops | ", _path(A, B, C), outsUni2[1][1]);
    }

    function _flashRows(string memory label, address[] memory path, uint256 amountOut) internal {
        (, uint256 uniIn,) = _measureOn(address(bot), abi.encodeCall(bot.routerSwapExactOut, (path, amountOut)));
        (uint256 gasUsed, uint256 amountIn, int64 refund) =
            _measureOn(address(flashBot), abi.encodeCall(flashBot.flash, (path, amountOut)));
        assertEq(amountIn, uniIn, "flash must price like UniswapV2");
        _logRow(string.concat(label, "vault flashSwapThenPay"), gasUsed, refund);
        (gasUsed, amountIn, refund) =
            _measureOn(address(loanBot), abi.encodeCall(loanBot.loanThenSwap, (path, amountOut, uniIn)));
        assertEq(amountIn, uniIn, "loan then swapExactOut must price like UniswapV2");
        _logRow(string.concat(label, "zero-fee loan + vault swapExactOut"), gasUsed, refund);
    }

    function _exactOutRows(string memory label, address[] memory path, uint256 amountOut) internal {
        (uint256 gasUsed, uint256 uniIn, int64 refund) =
            _measure(abi.encodeCall(bot.routerSwapExactOut, (path, amountOut)));
        assertGt(uniIn, 0, "exact out must charge something");
        assertLe(uniIn, AMOUNT_IN, "exact out cannot cost more than the exact-in amount that buys the same");
        _logRow(string.concat(label, "UniV2 Router02 swapTokensForExactTokens"), gasUsed, refund);
        _exactOutRow(
            string.concat(label, "vault swapExactOutInternal"),
            abi.encodeCall(bot.vaultSwapExactOutInternal, (path, amountOut)),
            uniIn
        );
        _exactOutRow(
            string.concat(label, "vault swapExactOut (wallet to wallet)"),
            abi.encodeCall(bot.vaultSwapExactOut, (path, amountOut)),
            uniIn
        );
        _exactOutRow(
            string.concat(label, "vault swapExactOutToInternal (pull)"),
            abi.encodeCall(bot.vaultSwapExactOutToInternal, (path, amountOut)),
            uniIn
        );
        _exactOutRow(
            string.concat(label, "vault swapExactOutFromInternal (push)"),
            abi.encodeCall(bot.vaultSwapExactOutFromInternal, (path, amountOut)),
            uniIn
        );
    }

    function _exactOutRow(string memory name, bytes memory botCall, uint256 expectedIn) internal {
        (uint256 gasUsed, uint256 amountIn, int64 refund) = _measure(botCall);
        assertEq(amountIn, expectedIn, "every arm must price like UniswapV2");
        _logRow(name, gasUsed, refund);
    }

    // ---- helpers ----

    function _row(string memory name, bytes memory data) internal {
        uint256 snap = VmState(address(vm)).snapshotState();
        uint256 gasUsed = bot.exec(data);
        VmState(address(vm)).revertToState(snap);
        emit log_named_uint(name, gasUsed);
    }

    /// _row for a call that sends ETH from the bot.
    function _rowValue(string memory name, bytes memory data, uint256 value) internal {
        uint256 snap = VmState(address(vm)).snapshotState();
        uint256 gasUsed = bot.execValue(data, value);
        VmState(address(vm)).revertToState(snap);
        emit log_named_uint(name, gasUsed);
    }

    function _botRow(string memory name, address[] memory path, bool exactIn) internal {
        uint256 snap = VmState(address(vm)).snapshotState();
        (uint256 gasUsed,) = exactIn ? bot.vaultSwapExactIn(path, AMOUNT_IN) : bot.vaultSwapInternal(path, AMOUNT_IN);
        VmState(address(vm)).revertToState(snap);
        emit log_named_uint(name, gasUsed);
    }

    function _pairRow(string memory name, address[] memory pairs, uint256[2][] memory outs) internal {
        uint256 snap = VmState(address(vm)).snapshotState();
        uint256 gasUsed = bot.v2Swap(A, AMOUNT_IN, pairs, outs);
        VmState(address(vm)).revertToState(snap);
        emit log_named_uint(name, gasUsed);
    }

    /// The same swap on every arm; all of them must return the amount the pairs quote (outs).
    function _swapRows(string memory label, address[] memory path, address[] memory pairs, uint256[2][] memory outs)
        internal
    {
        uint256 last = outs.length - 1;
        uint256 expected = path[last] < path[last + 1] ? outs[last][1] : outs[last][0];
        _gasRow(
            string.concat(label, "UniV2 core: transfer + pair.swap"),
            abi.encodeCall(bot.v2Swap, (path[0], AMOUNT_IN, pairs, outs))
        );
        _swapRow(
            string.concat(label, "UniV2 Router02 swapExactTokensForTokens"),
            abi.encodeCall(bot.routerSwap, (path, AMOUNT_IN)),
            expected
        );
        _swapRow(
            string.concat(label, "vault swapExactIn (wallet to wallet)"),
            abi.encodeCall(bot.vaultSwapExactIn, (path, AMOUNT_IN)),
            expected
        );
        _swapRow(
            string.concat(label, "vault swapInternal (internal balances)"),
            abi.encodeCall(bot.vaultSwapInternal, (path, AMOUNT_IN)),
            expected
        );
    }

    function _gasRow(string memory name, bytes memory botCall) internal {
        (uint256 gasUsed,, int64 refund) = _measure(botCall);
        _logRow(name, gasUsed, refund);
    }

    function _swapRow(string memory name, bytes memory botCall, uint256 expectedOut) internal {
        (uint256 gasUsed, uint256 amountOut, int64 refund) = _measure(botCall);
        assertEq(amountOut, expectedOut, "every arm must price like UniswapV2");
        _logRow(name, gasUsed, refund);
    }

    function _logRow(string memory name, uint256 gasUsed, int64 refund) internal {
        emit log_named_uint(name, gasUsed);
        if (refund != 0) emit log_named_int(string.concat(name, " | refund at the end of the tx"), refund);
    }

    /// One bot call from the current state, rolled back afterwards: its gas, the amount out (swaps) and the gas
    /// its transaction gets refunded.
    function _measure(bytes memory botCall) internal returns (uint256 gasUsed, uint256 amountOut, int64 refund) {
        return _measureOn(address(bot), botCall);
    }

    /// _measure for a call on another trader contract (the flash bots).
    function _measureOn(address trader, bytes memory botCall)
        internal
        returns (uint256 gasUsed, uint256 amountOut, int64 refund)
    {
        uint256 snap = VmState(address(vm)).snapshotState();
        (bool ok, bytes memory ret) = trader.call(botCall);
        refund = VmState(address(vm)).lastFrameGas().gasRefunded;
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        _assertSolvent();
        VmState(address(vm)).revertToState(snap);
        gasUsed = abi.decode(ret, (uint256));
        if (ret.length == 64) (, amountOut) = abi.decode(ret, (uint256, uint256));
    }

    function _poolId(address token0, address token1) internal pure returns (bytes32) {
        return keccak256(abi.encode(token0, token1));
    }

    function _amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 withFee = amountIn * 997;
        return withFee * reserveOut / (reserveIn * 1000 + withFee);
    }

    function _v2Outs(address[] memory path, address[] memory pairs, uint256 amountIn)
        internal
        view
        returns (uint256[2][] memory outs)
    {
        outs = new uint256[2][](pairs.length);
        uint256 amount = amountIn;
        for (uint256 i; i < pairs.length; ++i) {
            (uint112 r0, uint112 r1,) = ILPToken(pairs[i]).getReserves();
            bool zeroForOne = path[i] < path[i + 1];
            amount = zeroForOne ? _amountOut(amount, r0, r1) : _amountOut(amount, r1, r0);
            outs[i] = zeroForOne ? [uint256(0), amount] : [amount, uint256(0)];
        }
    }

    /// The vault must hold exactly reserves + internal balances of every token.
    function _assertSolvent() internal view {
        (uint112 ab0, uint112 ab1,) = vault.pools(vault.poolId(A, B));
        (uint112 bc0, uint112 bc1,) = vault.pools(vault.poolId(B, C));
        uint256[3] memory reserves = [uint256(ab0), uint256(ab1) + bc0, uint256(bc1)];
        address[3] memory t = [A, B, C];
        for (uint256 i; i < 3; ++i) {
            uint256 owed = reserves[i] + vault.balanceOf(address(bot), uint256(uint160(t[i])))
                + vault.balanceOf(address(this), uint256(uint160(t[i])));
            assertEq(IERC20(t[i]).balanceOf(address(vault)), owed, "vault insolvent");
        }
    }

    /// Pairs and vault pools hold the same reserves and LP supply, and the bot the same A/B LP balance in both.
    function _assertSamePools() internal view {
        for (uint256 i; i < uniPairs.length; ++i) {
            ILPToken pair = ILPToken(uniPairs[i]);
            bytes32 id = vault.poolId(pair.token0(), pair.token1());
            (uint112 r0, uint112 r1,) = pair.getReserves();
            (uint112 v0, uint112 v1,) = vault.pools(id);
            assertEq(r0, v0, "reserve0: pair vs vault");
            assertEq(r1, v1, "reserve1: pair vs vault");
            assertEq(pair.totalSupply(), vault.totalSupply(uint256(id)), "LP supply: pair vs vault");
        }
        assertEq(
            IERC20(uniPairs[0]).balanceOf(address(bot)),
            vault.balanceOf(address(bot), uint256(vault.poolId(A, B))),
            "bot LP: pair vs vault"
        );
    }

    /// A pair created by the factory, at the address Router02 derives (UniswapV2Library.pairFor), seeded like the
    /// vault pools.
    function _uniPair(address token0, address token1) internal returns (address pair) {
        pair = IUniswapV2Factory(factory).createPair(token0, token1);
        bytes32 salt = keccak256(abi.encodePacked(token0, token1));
        bytes32 create2Hash = keccak256(abi.encodePacked(hex"ff", factory, salt, INIT_CODE_HASH));
        assertEq(pair, address(uint160(uint256(create2Hash))), "Router02 must find the pair");
        _seed(pair, token0, token1);
    }

    function _seed(address pair, address token0, address token1) internal {
        deal(token0, pair, LIQ);
        deal(token1, pair, LIQ);
        ILPToken(pair).mint(makeAddr("LP"));
    }

    /// Deploys UniswapV2Factory.json or UniswapV2Router02.json of test/artifacts/, kept verbatim from npm. deployCode
    /// and vm.getCode reject these two files (they hold the creation code twice, as "bytecode" and "evm.bytecode"),
    /// so it is read from evm.bytecode.object.
    function _deployArtifact(string memory path, bytes memory args) internal returns (address deployed) {
        bytes memory initcode = bytes.concat(vm.parseJsonBytes(vm.readFile(path), ".evm.bytecode.object"), args);
        assembly ("memory-safe") {
            deployed := create(0, add(initcode, 0x20), mload(initcode))
        }
        require(deployed != address(0), "artifact deploy failed");
    }

    function _path(address a) internal pure returns (address[] memory p) {
        p = new address[](1);
        p[0] = a;
    }

    function _path(address a, address b) internal pure returns (address[] memory p) {
        p = new address[](2);
        (p[0], p[1]) = (a, b);
    }

    function _path(address a, address b, address c) internal pure returns (address[] memory p) {
        p = new address[](3);
        (p[0], p[1], p[2]) = (a, b, c);
    }

    function _slice(address[] storage arr, uint256 n) internal view returns (address[] memory out) {
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = arr[i];
        }
    }

    function _sort(address[3] memory t) internal pure {
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (t[j] < t[i]) (t[i], t[j]) = (t[j], t[i]);
            }
        }
    }
}

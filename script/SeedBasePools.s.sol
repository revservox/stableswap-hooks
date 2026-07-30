// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {StableSwapHooks} from "src/StableSwapHooks.sol";
import {ChainlinkOracleAdapter} from "src/oracles/ChainlinkOracleAdapter.sol";

/// @notice Minimal Uniswap v3 SwapRouter02 interface (no deadline field, unlike the original SwapRouter).
interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @notice Acquires the counter-tokens and seeds the initial liquidity of the deployed Base pools.
/// @dev The first deposit cannot go through StableSwapZapIn: on an empty pool the zap performs no swaps and
/// forwards straight to addLiquidity, and a single-sided first deposit reverts because the initial share count
/// is the geometric mean of the scaled amounts. So both tokens must be supplied.
///
/// Run these one at a time, in order. Each reads fresh on-chain state, so the seed steps see the real swap
/// output rather than a simulated estimate:
///
///   1. --sig "checkBalances()"                        (read-only)
///   2. --sig "swapUsdcForUsdt(uint256)"  50000000     (50 USDC -> USDT)
///   3. --sig "seedUsdcUsdt()"
///   4. --sig "swapWethForCbeth(uint256)" 50000000000000000   (0.05 WETH -> cbETH)
///   5. --sig "seedCbethWeth()"
contract SeedBasePools is Script {
    using SafeERC20 for IERC20;

    address public constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address public constant USDT = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;
    address public constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address public constant WETH = 0x4200000000000000000000000000000000000006;

    address public constant USDC_USDT_HOOK = 0x37cA10C307fA8caA772f3583B3fd1e923DeE2aa8;
    address public constant CBETH_WETH_HOOK = 0x90A40A2A62044e7AF9163E2F36d3AC65eA08AAA8;
    address public constant CBETH_ORACLE = 0xb9CfC2A6746896cadb34D6CDe407432f8B604614;

    /// @dev Uniswap v3 SwapRouter02 on Base.
    ISwapRouter02 public constant ROUTER = ISwapRouter02(0x2626664c2603336E57B271c5C0b26F421741e481);

    /// @dev 0.01% tier, the deepest USDC/USDT market on Base.
    uint24 public constant USDC_USDT_FEE = 100;

    /// @dev 0.05% tier, the deepest cbETH/WETH market on Base.
    uint24 public constant CBETH_WETH_FEE = 500;

    uint256 public constant BASE_CHAIN_ID = 8453;

    /// @notice Read-only pre-flight.
    function checkBalances() external view {
        address who = msg.sender;
        uint256 rate = ChainlinkOracleAdapter(CBETH_ORACLE).getRate();

        console2.log("account:", who);
        console2.log("USDC  (6dp): ", IERC20(USDC).balanceOf(who));
        console2.log("USDT  (6dp): ", IERC20(USDT).balanceOf(who));
        console2.log("cbETH (18dp):", IERC20(CBETH).balanceOf(who));
        console2.log("WETH  (18dp):", IERC20(WETH).balanceOf(who));
        console2.log("ETH (gas):   ", who.balance);
        console2.log("");
        console2.log("cbETH/ETH oracle rate:", rate);
        console2.log("USDC/USDT  totalSupply:", StableSwapHooks(USDC_USDT_HOOK).totalSupply());
        console2.log("cbETH/WETH totalSupply:", StableSwapHooks(CBETH_WETH_HOOK).totalSupply());
    }

    /// @notice Swaps USDC into USDT so the stable pool can be seeded two-sided.
    /// @param _usdcIn USDC to sell, in 6dp units (50 USDC == 50_000000).
    function swapUsdcForUsdt(uint256 _usdcIn) external {
        require(block.chainid == BASE_CHAIN_ID, "Base only");
        require(_usdcIn > 0, "amount required");
        require(IERC20(USDC).balanceOf(msg.sender) >= _usdcIn, "insufficient USDC");

        // Both are 6dp and trade near parity; allow 1% of adverse movement.
        uint256 minOut = (_usdcIn * 99) / 100;

        vm.startBroadcast();

        IERC20(USDC).forceApprove(address(ROUTER), _usdcIn);
        uint256 out = ROUTER.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: USDC,
                tokenOut: USDT,
                fee: USDC_USDT_FEE,
                recipient: msg.sender,
                amountIn: _usdcIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );

        vm.stopBroadcast();

        console2.log("USDC sold: ", _usdcIn);
        console2.log("USDT recvd:", out);
    }

    /// @notice Swaps WETH into cbETH so the LST pool can be seeded two-sided.
    /// @param _wethIn WETH to sell, in wei.
    function swapWethForCbeth(uint256 _wethIn) external {
        require(block.chainid == BASE_CHAIN_ID, "Base only");
        require(_wethIn > 0, "amount required");
        require(IERC20(WETH).balanceOf(msg.sender) >= _wethIn, "insufficient WETH");

        // Expected cbETH at the oracle rate, less 3% for pool fee and slippage.
        uint256 rate = ChainlinkOracleAdapter(CBETH_ORACLE).getRate();
        uint256 minOut = (((_wethIn * 1e18) / rate) * 97) / 100;

        vm.startBroadcast();

        IERC20(WETH).forceApprove(address(ROUTER), _wethIn);
        uint256 out = ROUTER.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: WETH,
                tokenOut: CBETH,
                fee: CBETH_WETH_FEE,
                recipient: msg.sender,
                amountIn: _wethIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );

        vm.stopBroadcast();

        console2.log("WETH sold:  ", _wethIn);
        console2.log("cbETH recvd:", out);
        console2.log("min accepted:", minOut);
    }

    /// @notice Seeds USDC/USDT using the whole current balance of both tokens.
    /// @dev Both legs are 6dp and near parity, so the balances are supplied as-is. On the initial deposit every
    /// supplied amount is consumed exactly, which sets the pool's starting ratio.
    function seedUsdcUsdt() external {
        require(block.chainid == BASE_CHAIN_ID, "Base only");

        StableSwapHooks hooks = StableSwapHooks(USDC_USDT_HOOK);

        uint256 usdc = IERC20(USDC).balanceOf(msg.sender);
        uint256 usdt = IERC20(USDT).balanceOf(msg.sender);
        require(usdc > 0 && usdt > 0, "need both USDC and USDT: run swapUsdcForUsdt first");

        // currencies(0) = USDC, currencies(1) = USDT
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = usdc;
        amounts[1] = usdt;

        (uint256 expectedShares,) = hooks.quoteAddLiquidity(amounts);
        require(expectedShares > 0, "quote returned zero shares");

        console2.log("USDC in:        ", usdc);
        console2.log("USDT in:        ", usdt);
        console2.log("expected shares:", expectedShares);

        uint256 lpBefore = hooks.balanceOf(msg.sender);

        vm.startBroadcast();

        IERC20(USDC).forceApprove(address(hooks), usdc);
        IERC20(USDT).forceApprove(address(hooks), usdt);
        hooks.addLiquidity(amounts, new uint256[](2), expectedShares);

        vm.stopBroadcast();

        console2.log("LP shares minted:", hooks.balanceOf(msg.sender) - lpBefore);
        console2.log("reserve USDC:    ", hooks.reserves(0));
        console2.log("reserve USDT:    ", hooks.reserves(1));
    }

    /// @notice Seeds cbETH/WETH value-balanced at the live oracle rate, using as much of the balances as fit.
    /// @dev Equal scaled value means cbETH * rate / 1e18 == WETH. Whichever side is scarcer sets the size.
    function seedCbethWeth() external {
        require(block.chainid == BASE_CHAIN_ID, "Base only");

        StableSwapHooks hooks = StableSwapHooks(CBETH_WETH_HOOK);

        uint256 rate = ChainlinkOracleAdapter(CBETH_ORACLE).getRate();
        uint256 cbethBal = IERC20(CBETH).balanceOf(msg.sender);
        uint256 wethBal = IERC20(WETH).balanceOf(msg.sender);
        require(cbethBal > 0 && wethBal > 0, "need both cbETH and WETH: run swapWethForCbeth first");

        // WETH that would pair with the full cbETH balance.
        uint256 wethForAllCbeth = (cbethBal * rate) / 1e18;

        uint256 cbeth;
        uint256 weth;
        if (wethForAllCbeth <= wethBal) {
            cbeth = cbethBal;
            weth = wethForAllCbeth;
        } else {
            weth = wethBal;
            cbeth = (wethBal * 1e18) / rate;
        }
        require(cbeth > 0 && weth > 0, "computed zero amount");

        // currencies(0) = cbETH, currencies(1) = WETH
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = cbeth;
        amounts[1] = weth;

        (uint256 expectedShares,) = hooks.quoteAddLiquidity(amounts);
        require(expectedShares > 0, "quote returned zero shares");

        console2.log("oracle rate:    ", rate);
        console2.log("cbETH in:       ", cbeth);
        console2.log("WETH in:        ", weth);
        console2.log("expected shares:", expectedShares);

        uint256 lpBefore = hooks.balanceOf(msg.sender);

        vm.startBroadcast();

        IERC20(CBETH).forceApprove(address(hooks), cbeth);
        IERC20(WETH).forceApprove(address(hooks), weth);
        hooks.addLiquidity(amounts, new uint256[](2), expectedShares);

        vm.stopBroadcast();

        console2.log("LP shares minted:", hooks.balanceOf(msg.sender) - lpBefore);
        console2.log("reserve cbETH:   ", hooks.reserves(0));
        console2.log("reserve WETH:    ", hooks.reserves(1));
    }
}

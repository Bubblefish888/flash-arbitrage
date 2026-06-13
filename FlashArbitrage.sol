// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * 闪电贷套利合约
 *
 * 原理：
 * 1. 从一个 DeFi 平台借入大量代币（闪电贷，无需抵押）
 * 2. 在 DEX A 用借来的代币买另一种代币（价格低）
 * 3. 在 DEX B 卖出，换回原代币（价格高）
 * 4. 归还借款+手续费
 * 5. 剩下的就是利润——全部在同一笔交易中完成
 *
 * 如果任何一步失败，整个交易回滚，不会损失任何资金
 *
 * 部署：Remix IDE (免费) 或 Hardhat
 * 网络：Ethereum / Polygon / Arbitrum（Gas 低）
 * 初始资金：0（闪电贷提供全部资金）
 * 需要：少量 ETH/MATIC 支付 Gas 费（约 $1-5/次）
 */

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn, uint256 amountOutMin,
        address[] calldata path, address to, uint256 deadline
    ) external returns (uint256[] memory amounts);
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

interface IFlashLoanProvider {
    function flashLoan(
        address receiver,
        address token,
        uint256 amount,
        bytes calldata data
    ) external;
}

contract FlashArbitrage {
    address public owner;

    // DEX 路由器地址（不同链不同）
    address public constant UNISWAP_V2_ROUTER = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;  // Ethereum
    address public constant SUSHISWAP_ROUTER = 0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F;  // Ethereum
    address public constant QUICKSWAP_ROUTER = 0xa5E0829CaCEd8fFDD4De3c43696c57F7D7A678ff;  // Polygon

    // Aave V3 闪电贷（免费，只有 0.05% 手续费）
    address public constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

    event ArbitrageExecuted(address token, uint256 borrowAmount, uint256 profit);
    event ProfitWithdrawn(address token, uint256 amount);

    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner");
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    /**
     * 执行闪电贷套利
     * @param flashLoanProvider 闪电贷提供商（Aave）
     * @param token 借款代币地址
     * @param amount 借款数量
     * @param buyRouter 买入的 DEX 路由器
     * @param sellRouter 卖出的 DEX 路由器
     * @param pathBuy 买入路径 [token, otherToken]
     * @param pathSell 卖出路径 [otherToken, token]
     */
    function executeArbitrage(
        address flashLoanProvider,
        address token,
        uint256 amount,
        address buyRouter,
        address sellRouter,
        address[] calldata pathBuy,
        address[] calldata pathSell
    ) external onlyOwner {
        bytes memory data = abi.encode(buyRouter, sellRouter, pathBuy, pathSell);
        IFlashLoanProvider(flashLoanProvider).flashLoan(
            address(this),
            token,
            amount,
            data
        );
    }

    /**
     * 闪电贷回调函数（Aave 调用）
     */
    function executeOperation(
        address token,
        uint256 amount,
        uint256 premium,
        address, /* initiator */
        bytes calldata params
    ) external returns (bool) {
        // 解码参数
        (address buyRouter, address sellRouter, address[] memory pathBuy, address[] memory pathSell) =
            abi.decode(params, (address, address, address[], address[]));

        // Step 1: 在买入 DEX 用 token 换 otherToken
        IERC20(token).approve(buyRouter, amount);
        uint256[] memory bought = IUniswapV2Router(buyRouter).swapExactTokensForTokens(
            amount,
            0,  // 接受任何数量（后续验证）
            pathBuy,
            address(this),
            block.timestamp + 300
        );

        // Step 2: 在卖出 DEX 用 otherToken 换回 token
        uint256 otherTokenAmount = bought[bought.length - 1];
        IERC20(pathBuy[pathBuy.length - 1]).approve(sellRouter, otherTokenAmount);
        uint256[] memory sold = IUniswapV2Router(sellRouter).swapExactTokensForTokens(
            otherTokenAmount,
            0,
            pathSell,
            address(this),
            block.timestamp + 300
        );

        // Step 3: 验证利润
        uint256 amountOwed = amount + premium;
        uint256 finalBalance = sold[sold.length - 1];

        require(finalBalance > amountOwed, "No profit after fees");

        // Step 4: 归还闪电贷
        IERC20(token).approve(msg.sender, amountOwed);

        uint256 profit = finalBalance - amountOwed;
        emit ArbitrageExecuted(token, amount, profit);

        return true;
    }

    /**
     * 提取利润
     */
    function withdrawProfit(address token) external onlyOwner {
        uint256 balance = IERC20(token).balanceOf(address(this));
        require(balance > 0, "No profit to withdraw");
        IERC20(token).transfer(owner, balance);
        emit ProfitWithdrawn(token, balance);
    }

    /**
     * 提取 ETH
     */
    function withdrawETH() external onlyOwner {
        uint256 balance = address(this).balance;
        require(balance > 0, "No ETH");
        payable(owner).transfer(balance);
    }

    /**
     * 检查套利机会（链下调用）
     * @param dex1Price DEX1 价格
     * @param dex2Price DEX2 价格
     * @param borrowFee 闪电贷手续费（基点，如 5 = 0.05%）
     * @return profitable 是否有利润
     * @return expectedProfit 预期利润（基点）
     */
    function checkArbitrage(
        uint256 dex1Price,
        uint256 dex2Price,
        uint256 borrowFee
    ) external pure returns (bool profitable, uint256 expectedProfit) {
        // 如果 DEX1 价格 < DEX2 价格，在 DEX1 买、DEX2 卖
        if (dex1Price < dex2Price) {
            uint256 spread = (dex2Price - dex1Price) * 10000 / dex1Price;  // 基点
            if (spread > borrowFee) {
                return (true, spread - borrowFee);
            }
        }
        return (false, 0);
    }

    receive() external payable {}
}


/**
 * ==================== 部署和使用指南 ====================
 *
 * 1. 安装 MetaMask 钱包（免费）
 * 2. 在 Remix IDE (remix.ethereum.org) 中打开此文件
 * 3. 编译合约（Solidity Compiler）
 * 4. 部署到 Polygon 网络（Gas 费低，约 $0.01/笔）
 * 5. 向合约地址转入少量 MATIC（约 $5）用于 Gas 费
 *
 * 运行套利扫描器（Python）：
 * ```python
 * # 监控 Uniswap vs SushiSwap 价格差
 * # 发现 >0.5% 价差 → 调用 executeArbitrage()
 * # 全部利润留在合约中，随时提取
 * ```
 *
 * 风险提示：
 * - 套利竞争激烈，需在发现机会的几秒内执行
 * - MEV 机器人可能抢跑你的交易
 * - 只使用你能承受损失的资金支付 Gas 费
 * - 建议先在 Polygon 测试网练习
 *
 * 预期收益：
 * - 成功交易：0.3-2% 利润
 * - 闪电贷 100 ETH → 利润 0.3-2 ETH（$600-4000）
 * - 但机会稀少，需持续扫描
 */

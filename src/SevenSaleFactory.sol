// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./SevenSaleToken.sol";
import "./SevenSaleBondingCurve.sol";
import "./SevenSalePresale.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import "./LPLocker.sol";

interface IPancakeRouterV2 {
    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amountToken, uint256 amountETH, uint256 liquidity);
}

interface IPancakeFactoryV2 {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

interface IUniswapV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function balanceOf(address owner) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
}

contract SevenSaleFactory {
    struct Launch {
        address token;
        address curve;
        address creator;
        uint256 createdAt;
    }

    function _collectGraduationBNB(address token) internal returns (uint256) {
        address presale = presaleByToken[token];
        if (presale != address(0)) {
            SevenSalePresale(payable(presale)).finalize();
            SevenSalePresale pres = SevenSalePresale(payable(presale));
            if (pres.state() == SevenSalePresale.SaleState.SUCCESS && !pres.settled()) {
                pres.releaseGraduationFunds(payable(address(this)));
            }
        }
        uint256 balStart = address(this).balance;
        SevenSaleBondingCurve(payable(curveByToken[token])).withdrawGraduationReserve(address(this));
        return address(this).balance - balStart;
    }

    function _computeLpAmounts(address token) internal view returns (uint256 lpTokenAmount, uint256 lpBnbAmount) {
        lpTokenAmount = reservedTokensByToken[token];
        lpBnbAmount = (SevenSaleBondingCurve(payable(curveByToken[token])).GRADUATION_TARGET() * lpTokenAmount) / (400_000_000 * 1e18);
    }

    function _addLiquidityAndRegister(
        address token,
        uint256 lpTokenAmount,
        uint256 lpBnbAmount,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        uint256 deadline
    ) internal returns (address pair, uint256 lpBalance) {
        SevenSaleToken(token).approve(router, lpTokenAmount);
        IPancakeRouterV2(router).addLiquidityETH{value: lpBnbAmount}(
            token,
            lpTokenAmount,
            amountTokenMin,
            amountETHMin,
            address(this),
            deadline
        );
        pair = IPancakeFactoryV2(dexFactory).getPair(token, wbnb);
        lpBalance = IUniswapV2Pair(pair).balanceOf(address(this));
        require(pair != address(0), "pair missing");
        require(lpBalance > 0, "no lp minted");
        require(IUniswapV2Pair(pair).transfer(lpLocker, lpBalance), "lp transfer failed");
        LPLocker(lpLocker).registerDeposit(pair, lpBalance, block.timestamp + lockDuration, lockerBeneficiary);
    }

    function _finalizeGraduation(
        address token,
        address pair,
        uint256 lpTokenAmount,
        uint256 lpBnbAmount,
        uint256 presaleUsed,
        uint256 curveUsed,
        uint256 leftover,
        uint256 lpBalance
    ) internal {
        uint256 prev = graduationTreasuryByToken[token];
        graduationTreasuryByToken[token] = prev + leftover;
        totalGraduationTreasury += leftover;

        pairByToken[token] = pair;
        dexGraduated[token] = true;

        // mark the graduation as processed now that liquidity was added and LP locked
        graduationProcessed[token] = true;

        SevenSaleToken(token).enableTransfers();

        emit DEXGraduated(token, pair, lpTokenAmount, lpBnbAmount, presaleUsed, curveUsed, leftover, lpBalance, lpLocker);
    }

    // helper to approve token, call router, and return pair+lp balance
    function _doAddLiquidity(
        address token,
        uint256 lpTokenAmount,
        uint256 lpBnbAmount,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        uint256 deadline
    ) internal returns (address pair, uint256 lpBalance) {
        SevenSaleToken(token).approve(router, lpTokenAmount);
        IPancakeRouterV2(router).addLiquidityETH{value: lpBnbAmount}(
            token,
            lpTokenAmount,
            amountTokenMin,
            amountETHMin,
            address(this),
            deadline
        );
        pair = IPancakeFactoryV2(dexFactory).getPair(token, wbnb);
        lpBalance = IUniswapV2Pair(pair).balanceOf(address(this));
    }

    struct PresaleConfig {
        bool enabled;
        uint256 allocation;
        uint256 priceWeiPerToken;
        uint256 minContributionWei;
        uint256 maxContributionWei;
        uint256 startTime;
        uint256 endTime;
    }

    mapping(address => Launch) public launchByToken;
    mapping(address => address) public curveByToken;
    mapping(address => address) public presaleByToken;
    mapping(address => PresaleConfig) public presaleConfigByToken;
    mapping(address => uint256) public reservedTokensByToken;
    mapping(address => bool) public graduationProcessed;
    mapping(address => uint256) public graduationBNBByToken;
    mapping(address => address[]) internal creatorTokens;
    address[] public allTokens;
    // graduation state
    mapping(address => address) public pairByToken;
    mapping(address => bool) public dexGraduated;
    mapping(address => uint256) public graduationTreasuryByToken;
    uint256 public totalGraduationTreasury;
    // reentrancy
    bool private _entered;

    address public immutable platformFeeRecipient;
    address public immutable tokenImplementation;
    address public immutable curveImplementation;
    address public owner;
    address public authorizedRelayer;
    address public airdropFactory;
    // DEX config
    address public router;
    address public dexFactory;
    address public wbnb;
    address public lpLocker;
    address public lockerBeneficiary;
    uint256 public lockDuration = 7 days;

    event TokenLaunched(address indexed creator, address indexed token, address indexed curve, string name, string symbol);
    event PresaleConfigured(address indexed token, address indexed presale, uint256 allocation, uint256 priceWeiPerToken, uint256 startTime, uint256 endTime);
    event GraduationReady(address indexed token, address indexed curve, uint256 reservedTokenAmount, uint256 bnbReserve);
    event DEXGraduated(
        address indexed token,
        address indexed pair,
        uint256 lpTokenAmount,
        uint256 lpBnbAmount,
        uint256 presaleUsed,
        uint256 curveUsed,
        uint256 treasuryAmount,
        uint256 liquidity,
        address lpLockerAddr
    );
    event AuthorizedRelayerUpdated(address indexed previousRelayer, address indexed newRelayer);
    event AirdropFactoryConfigured(address indexed airdropFactory);
    event DexConfigured(address router, address dexFactory, address wbnb, address lpLocker, address lockerBeneficiary);

    error NotOwner();
    error NotAuthorizedRelayer();
    error ZeroCreator();
    error ZeroRelayer();
    error InvalidPresaleConfig();
    error PresaleNotEnabled();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyRelayer() {
        if (msg.sender != authorizedRelayer) revert NotAuthorizedRelayer();
        _;
    }

    modifier nonReentrant() {
        require(!_entered, "reentrant");
        _entered = true;
        _;
        _entered = false;
    }

    constructor(address _platformFeeRecipient) {
        require(_platformFeeRecipient != address(0), "zero platform");
        platformFeeRecipient = _platformFeeRecipient;
        owner = msg.sender;

        tokenImplementation = address(new SevenSaleToken());
        curveImplementation = address(new SevenSaleBondingCurve());
    }

    receive() external payable {}

    function setAuthorizedRelayer(address newRelayer) external onlyOwner {
        if (newRelayer == address(0)) revert ZeroRelayer();
        address previousRelayer = authorizedRelayer;
        authorizedRelayer = newRelayer;
        emit AuthorizedRelayerUpdated(previousRelayer, newRelayer);
    }

    function setAirdropFactory(address newAirdropFactory) external onlyOwner {
        if (newAirdropFactory == address(0)) revert ZeroCreator();
        require(airdropFactory == address(0), "already configured");
        airdropFactory = newAirdropFactory;
        emit AirdropFactoryConfigured(newAirdropFactory);
    }

    function setDexConfig(address _router, address _dexFactory, address _wbnb, address _lpLocker, address _lockerBeneficiary) external onlyOwner {
        require(_router != address(0) && _dexFactory != address(0) && _wbnb != address(0) && _lpLocker != address(0) && _lockerBeneficiary != address(0), "zero dex param");
        require(router == address(0), "dex configured");
        router = _router;
        dexFactory = _dexFactory;
        wbnb = _wbnb;
        lpLocker = _lpLocker;
        lockerBeneficiary = _lockerBeneficiary;
        emit DexConfigured(_router, _dexFactory, _wbnb, _lpLocker, _lockerBeneficiary);
    }

    function launchToken(string calldata name, string calldata symbol) external returns (address tokenAddr, address curveAddr) {
        return _launchToken(msg.sender, name, symbol, PresaleConfig(false, 0, 0, 0, 0, 0, 0));
    }

    function launchTokenFor(
        address creator,
        string calldata name,
        string calldata symbol
    ) external onlyRelayer returns (address tokenAddr, address curveAddr) {
        if (creator == address(0)) revert ZeroCreator();
        return _launchToken(creator, name, symbol, PresaleConfig(false, 0, 0, 0, 0, 0, 0));
    }

    function launchTokenWithPresale(
        string calldata name,
        string calldata symbol,
        PresaleConfig calldata config
    ) external returns (address tokenAddr, address curveAddr) {
        return _launchToken(msg.sender, name, symbol, config);
    }

    function launchTokenForWithPresale(
        address creator,
        string calldata name,
        string calldata symbol,
        PresaleConfig calldata config
    ) external onlyRelayer returns (address tokenAddr, address curveAddr) {
        if (creator == address(0)) revert ZeroCreator();
        return _launchToken(creator, name, symbol, config);
    }

    function _validatePresaleConfig(PresaleConfig memory config) internal pure {
        if (!config.enabled) return;
        if (config.allocation == 0 || config.allocation > 100_000_000 * 1e18) revert InvalidPresaleConfig();
        if (config.priceWeiPerToken == 0) revert InvalidPresaleConfig();
        if (config.minContributionWei == 0 || config.maxContributionWei < config.minContributionWei) revert InvalidPresaleConfig();
        if (config.maxContributionWei > 100_000_000 * 1e18 * config.priceWeiPerToken / 1e18) revert InvalidPresaleConfig();
        if (config.endTime <= config.startTime) revert InvalidPresaleConfig();
    }

    function _launchToken(
        address creator,
        string calldata name,
        string calldata symbol,
        PresaleConfig memory config
    ) internal returns (address tokenAddr, address curveAddr) {
        require(bytes(name).length > 0 && bytes(name).length <= 64, "name invalid");
        require(bytes(symbol).length > 0 && bytes(symbol).length <= 16, "symbol invalid");

        _validatePresaleConfig(config);

        tokenAddr = Clones.clone(tokenImplementation);
        SevenSaleToken(tokenAddr).initialize(name, symbol, address(this));

        // auto-register canonical airdropFactory for future tokens when configured
        if (airdropFactory != address(0)) {
            SevenSaleToken(tokenAddr).setAirdropFactory(airdropFactory);
        }

        curveAddr = Clones.clone(curveImplementation);
        SevenSaleBondingCurve(payable(curveAddr)).initialize(tokenAddr, creator, platformFeeRecipient, address(this));

        // register curve on token
        SevenSaleToken(tokenAddr).setCurve(curveAddr);

        uint256 toCurve = 600_000_000 * 1e18;
        bool ok = SevenSaleToken(tokenAddr).transfer(curveAddr, toCurve);
        require(ok, "token transfer failed");

        if (config.enabled) {
            address presaleAddr = address(new SevenSalePresale(
                tokenAddr,
                creator,
                address(this),
                config.allocation * 1e18,
                config.priceWeiPerToken,
                config.minContributionWei,
                config.maxContributionWei,
                config.startTime,
                config.endTime
            ));

            bool presaleTransfer = SevenSaleToken(tokenAddr).transfer(presaleAddr, config.allocation * 1e18);
            require(presaleTransfer, "presale transfer failed");
            // register presale on token
            SevenSaleToken(tokenAddr).setPresale(presaleAddr);
            presaleByToken[tokenAddr] = presaleAddr;
            presaleConfigByToken[tokenAddr] = config;
            reservedTokensByToken[tokenAddr] = (400_000_000 * 1e18) - (config.allocation * 1e18);
            SevenSaleBondingCurve(payable(curveAddr)).setPresaleGuard(presaleAddr);
            emit PresaleConfigured(tokenAddr, presaleAddr, config.allocation * 1e18, config.priceWeiPerToken, config.startTime, config.endTime);
        } else {
            reservedTokensByToken[tokenAddr] = 400_000_000 * 1e18;
        }

        launchByToken[tokenAddr] = Launch({token: tokenAddr, curve: curveAddr, creator: creator, createdAt: block.timestamp});
        curveByToken[tokenAddr] = curveAddr;
        creatorTokens[creator].push(tokenAddr);
        allTokens.push(tokenAddr);

        // initialize pairByToken default
        pairByToken[tokenAddr] = address(0);

        emit TokenLaunched(creator, tokenAddr, curveAddr, name, symbol);
    }

    function finalizeGraduation(address token) external {
        Launch memory L = launchByToken[token];
        require(L.token != address(0), "unknown token");
        address curveAddr = L.curve;
        SevenSaleBondingCurve curve = SevenSaleBondingCurve(payable(curveAddr));
        require(curve.graduated(), "not graduated");
        require(curve.curveReserve() == curve.GRADUATION_TARGET(), "reserve not at target");
        require(!graduationProcessed[token], "already processed");

        graduationProcessed[token] = true;
        curve.withdrawGraduationReserve(address(this));

        graduationBNBByToken[token] = curve.GRADUATION_TARGET();

        uint256 reserved = reservedTokensByToken[token];
        uint256 bnbReserve = curve.GRADUATION_TARGET();

        emit GraduationReady(token, curveAddr, reserved, bnbReserve);
    }

    function settlePresale(address token) external {
        address presaleAddr = presaleByToken[token];
        if (presaleAddr == address(0)) revert PresaleNotEnabled();

        SevenSalePresale presale = SevenSalePresale(payable(presaleAddr));
        presale.finalize();

        if (presale.state() == SevenSalePresale.SaleState.SUCCESS) {
            presale.settleSuccessTokensToFactory();
            reservedTokensByToken[token] = 400_000_000 * 1e18 - presale.totalTokensSold();
            presale.setSettled();
        } else {
            presale.settleFailedTokensToFactory();
            reservedTokensByToken[token] = 400_000_000 * 1e18;
            presale.setSettled();
        }
    }

    function releasePresaleGraduationFunds(address token, address payable target) external onlyOwner {
        address presaleAddr = presaleByToken[token];
        if (presaleAddr == address(0)) revert PresaleNotEnabled();
        SevenSalePresale(payable(presaleAddr)).releaseGraduationFunds(target);
    }

    function totalLaunches() external view returns (uint256) {
        return allTokens.length;
    }

    function getCreatorTokens(address creator) external view returns (address[] memory) {
        return creatorTokens[creator];
    }

    function getLaunch(address token) external view returns (Launch memory) {
        return launchByToken[token];
    }

    // Owner-only one-time graduation function
    function graduateDex(
        address token,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        uint256 deadline
    ) external onlyOwner nonReentrant {
        require(token != address(0), "zero token");
        require(router != address(0), "dex not configured");

        require(launchByToken[token].token != address(0), "unknown token");
        require(!dexGraduated[token], "already graduated");

        // finalize presale (scoped) and pull funds where applicable
        {
            address _presale = presaleByToken[token];
            if (_presale != address(0)) {
                SevenSalePresale presale = SevenSalePresale(payable(_presale));
                presale.finalize();
                if (presale.state() == SevenSalePresale.SaleState.SUCCESS && !presale.settled()) {
                    presale.releaseGraduationFunds(payable(address(this)));
                }
            }
        }

        uint256 totalBNB = _collectGraduationBNB(token);

        // compute token amounts
        (uint256 lpTokenAmount, uint256 lpBnbAmount) = _computeLpAmounts(token);

        require(totalBNB >= lpBnbAmount, "insufficient graduation BNB");


        // compute presale vs curve usage estimate for event only
        address _presale2 = presaleByToken[token];
        uint256 presaleRaised = 0;
        if (_presale2 != address(0)) {
            presaleRaised = SevenSalePresale(payable(_presale2)).totalBnbRaised();
        }
        uint256 presaleUsed = presaleRaised >= lpBnbAmount ? lpBnbAmount : presaleRaised;
        uint256 curveUsed = lpBnbAmount - presaleUsed;

        (address pair, uint256 lpBalance) = _addLiquidityAndRegister(token, lpTokenAmount, lpBnbAmount, amountTokenMin, amountETHMin, deadline);
        // only clear the reserved token accounting after successful liquidity addition and LP lock
        reservedTokensByToken[token] = 0;
        uint256 leftover = address(this).balance;
        _finalizeGraduation(token, pair, lpTokenAmount, lpBnbAmount, presaleUsed, curveUsed, leftover, lpBalance);
    }
}

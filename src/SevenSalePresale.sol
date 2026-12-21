// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IERC20Like {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
}

contract SevenSalePresale {
    enum SaleState {
        PENDING,
        LIVE,
        SUCCESS,
        FAILED
    }

    error ZeroAddress();
    error InvalidAllocation();
    error InvalidPrice();
    error InvalidRange();
    error InvalidContribution();
    error NotLive();
    error NotFactory();
    error SaleAlreadyFinalized();
    error SaleNotSuccess();
    error SaleNotFailed();
    error SettlementAlreadyMarked();
    error ZeroContribution();
    error ZeroPurchase();
    error ContributionTooLow();
    error ContributionTooHigh();
    error AlreadyClaimed();
    error AlreadyRefunded();
    error NoTokensToClaim();
    error NoRefundAvailable();
    error InvalidTarget();
    error InvalidStateTransition();

    event PresaleContribution(address indexed buyer, uint256 contributionWei, uint256 tokensPurchased);
    event TokensClaimed(address indexed buyer, uint256 amount);
    event RefundIssued(address indexed buyer, uint256 amount);
    event SaleFinalized(SaleState state, uint256 totalTokensSold, uint256 finalReserveTokens);
    event GraduationFundsReleased(address indexed target, uint256 amount);

    uint256 public constant TOKEN_DECIMALS = 1e18;
    uint256 public constant SOFT_CAP_BPS = 5_000;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    address public immutable token;
    address public immutable creator;
    address public immutable factory;
    uint256 public immutable presaleAllocation;
    uint256 public immutable priceWeiPerToken;
    uint256 public immutable minContributionWei;
    uint256 public immutable maxContributionWei;
    uint256 public immutable startTime;
    uint256 public immutable endTime;
    uint256 public immutable softCapBase;

    uint256 public totalTokensSold;
    uint256 public totalBnbRaised;
    SaleState public state;
    bool public settled;

    mapping(address => uint256) public contributedWei;
    mapping(address => uint256) public purchasedTokens;
    mapping(address => bool) public hasClaimed;
    mapping(address => bool) public hasRefunded;

    uint256 private _locked = 1;

    modifier nonReentrant() {
        require(_locked == 1, "reentrant");
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    constructor(
        address _token,
        address _creator,
        address _factory,
        uint256 _presaleAllocation,
        uint256 _priceWeiPerToken,
        uint256 _minContributionWei,
        uint256 _maxContributionWei,
        uint256 _startTime,
        uint256 _endTime
    ) {
        if (_token == address(0) || _creator == address(0) || _factory == address(0)) revert ZeroAddress();
        if (_presaleAllocation == 0 || _presaleAllocation > 100_000_000 * TOKEN_DECIMALS) revert InvalidAllocation();
        if (_priceWeiPerToken == 0) revert InvalidPrice();
        if (_minContributionWei == 0 || _maxContributionWei < _minContributionWei) revert InvalidRange();
        if (_endTime <= _startTime) revert InvalidRange();

        token = _token;
        creator = _creator;
        factory = _factory;
        presaleAllocation = _presaleAllocation;
        priceWeiPerToken = _priceWeiPerToken;
        minContributionWei = _minContributionWei;
        maxContributionWei = _maxContributionWei;
        startTime = _startTime;
        endTime = _endTime;
        softCapBase = (_presaleAllocation * SOFT_CAP_BPS) / BPS_DENOMINATOR;
        state = SaleState.PENDING;
    }

    function currentState() public view returns (SaleState current) {
        if (state == SaleState.SUCCESS || state == SaleState.FAILED) return state;
        if (block.timestamp < startTime) return SaleState.PENDING;
        if (totalTokensSold >= presaleAllocation) return SaleState.SUCCESS;
        if (block.timestamp >= endTime) {
            return totalTokensSold >= softCapBase ? SaleState.SUCCESS : SaleState.FAILED;
        }
        return SaleState.LIVE;
    }

    function _syncState() internal returns (SaleState) {
        if (state == SaleState.SUCCESS || state == SaleState.FAILED) return state;

        SaleState next = currentState();
        if (next != state && next != SaleState.PENDING) {
            state = next;
        }
        return state;
    }

    function _setState(SaleState next) internal {
        if (state == SaleState.SUCCESS || state == SaleState.FAILED) revert SaleAlreadyFinalized();
        if (next == SaleState.SUCCESS || next == SaleState.FAILED) {
            state = next;
            emit SaleFinalized(next, totalTokensSold, presaleAllocation - totalTokensSold);
            return;
        }
        state = next;
    }

    function contribute() external payable nonReentrant returns (uint256 acceptedWei, uint256 tokensPurchased) {
        SaleState current = _syncState();
        if (current != SaleState.LIVE) revert NotLive();
        if (msg.value == 0) revert ZeroContribution();

        uint256 remainingTokens = presaleAllocation - totalTokensSold;
        if (remainingTokens == 0) {
            _setState(SaleState.SUCCESS);
            revert ZeroPurchase();
        }

        uint256 newContribution = contributedWei[msg.sender] + msg.value;
        if (newContribution > maxContributionWei) revert ContributionTooHigh();

        uint256 rawPurchase = (msg.value * 1e18) / priceWeiPerToken;
        if (rawPurchase == 0) revert ZeroPurchase();

        uint256 tokensFromContribution = rawPurchase > remainingTokens ? remainingTokens : rawPurchase;
        if (tokensFromContribution == 0) revert ZeroPurchase();

        uint256 requiredWei = (tokensFromContribution * priceWeiPerToken) / 1e18;
        if (requiredWei < minContributionWei) revert ContributionTooLow();
        if (contributedWei[msg.sender] + requiredWei > maxContributionWei) revert ContributionTooHigh();

        uint256 refundWei = msg.value > requiredWei ? msg.value - requiredWei : 0;
        if (refundWei > 0) {
            (bool okRefund, ) = payable(msg.sender).call{value: refundWei}("");
            require(okRefund, "refund failed");
        }

        contributedWei[msg.sender] += requiredWei;
        totalBnbRaised += requiredWei;
        purchasedTokens[msg.sender] += tokensFromContribution;
        totalTokensSold += tokensFromContribution;

        emit PresaleContribution(msg.sender, requiredWei, tokensFromContribution);

        if (totalTokensSold >= presaleAllocation) {
            _setState(SaleState.SUCCESS);
        } else if (block.timestamp >= endTime) {
            if (totalTokensSold >= softCapBase) {
                _setState(SaleState.SUCCESS);
            } else {
                _setState(SaleState.FAILED);
            }
        }

        return (requiredWei, tokensFromContribution);
    }

    function finalize() external nonReentrant {
        SaleState current = _syncState();
        if (current == SaleState.SUCCESS || current == SaleState.FAILED) {
            return;
        }

        if (totalTokensSold >= presaleAllocation) {
            _setState(SaleState.SUCCESS);
            return;
        }

        if (block.timestamp < endTime) {
            revert InvalidStateTransition();
        }

        if (totalTokensSold >= softCapBase) {
            _setState(SaleState.SUCCESS);
        } else {
            _setState(SaleState.FAILED);
        }
    }

    function claimTokens() external nonReentrant {
        SaleState current = _syncState();
        if (current != SaleState.SUCCESS) revert SaleNotSuccess();
        if (hasClaimed[msg.sender]) revert AlreadyClaimed();
        uint256 amount = purchasedTokens[msg.sender];
        if (amount == 0) revert NoTokensToClaim();

        hasClaimed[msg.sender] = true;
        bool ok = IERC20Like(token).transfer(msg.sender, amount);
        require(ok, "token transfer failed");
        emit TokensClaimed(msg.sender, amount);
    }

    function refund() external nonReentrant {
        SaleState current = _syncState();
        if (current != SaleState.FAILED) revert SaleNotFailed();
        if (hasRefunded[msg.sender]) revert AlreadyRefunded();

        uint256 refundWei = contributedWei[msg.sender];
        if (refundWei == 0) revert NoRefundAvailable();

        hasRefunded[msg.sender] = true;
        contributedWei[msg.sender] = 0;
        (bool ok, ) = payable(msg.sender).call{value: refundWei}("");
        require(ok, "refund failed");
        emit RefundIssued(msg.sender, refundWei);
    }

    function releaseGraduationFunds(address payable target) external nonReentrant onlyFactory {
        if (target == address(0)) revert InvalidTarget();
        if (state != SaleState.SUCCESS) revert SaleNotSuccess();

        uint256 amount = address(this).balance;
        if (amount == 0) return;

        (bool ok, ) = target.call{value: amount}("");
        require(ok, "graduation release failed");
        emit GraduationFundsReleased(target, amount);
    }

    function setSettled() external onlyFactory {
        if (state != SaleState.SUCCESS && state != SaleState.FAILED) revert InvalidStateTransition();
        if (settled) revert SettlementAlreadyMarked();
        settled = true;
    }

    function settleSuccessTokensToFactory() external onlyFactory {
        if (state != SaleState.SUCCESS) revert SaleNotSuccess();
        if (settled) revert SettlementAlreadyMarked();
        uint256 unsold = presaleAllocation - totalTokensSold;
        if (unsold > 0) {
            bool ok = IERC20Like(token).transfer(factory, unsold);
            require(ok, "failed to return unsold presale tokens");
        }
    }

    function settleFailedTokensToFactory() external onlyFactory {
        if (state != SaleState.FAILED) revert SaleNotFailed();
        if (settled) revert SettlementAlreadyMarked();
        bool ok = IERC20Like(token).transfer(factory, presaleAllocation);
        require(ok, "failed to return presale tokens");
    }

    receive() external payable {}
}

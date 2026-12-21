// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./SevenSaleCurveMath.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
}

interface ISevenSalePresale {
    function currentState() external view returns (uint8);
    function settled() external view returns (bool);
}

contract SevenSaleBondingCurve {
    using SevenSaleCurveMath for *;

    // Events
    event Buy(address indexed buyer, uint256 grossSubmitted, uint256 executedGross, uint256 netReserve, uint256 tokensOut, uint256 refund, address indexed referrer);
    event Sell(address indexed seller, uint256 tokenAmount, uint256 grossBnbOut, uint256 netBnbOut, address indexed referrer);
    event RewardsAccrued(address indexed to, uint256 amount);
    event RewardsClaimed(address indexed by, uint256 amount);
    event Graduated(uint256 finalReserve);

    // Constants from math
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant TOTAL_FEE_BPS = 90;
    uint256 public constant PLATFORM_FEE_BPS_NO_REF = 70;
    uint256 public constant PLATFORM_FEE_BPS_WITH_REF = 65;
    uint256 public constant CREATOR_FEE_BPS = 20;
    uint256 public constant REFERRAL_FEE_BPS = 5;

    uint256 public constant CURVE_SUPPLY = SevenSaleCurveMath.Q_TOKENS * SevenSaleCurveMath.T_DECIMALS;
    uint256 public constant GRADUATION_TARGET = SevenSaleCurveMath.R_WEI;
    uint256 public constant EARLY_MAX_NET_BUY = 25 * 10**16;
    uint256 public constant NORMAL_MAX_NET_BUY = 1 * 1e18;
    uint256 public constant EARLY_MAX_RESERVE_THRESH = 2 * 1e18;

    // State
    uint256 public tokensSold;
    uint256 public curveReserve;
    bool public graduated;

    address public token;
    address public creator;
    address public platformFeeRecipient;
    address public graduationManager;
    address public presaleGuard;
    bool private _initialized;

    bool public graduationReserveWithdrawn;

    mapping(address => uint256) public pendingRewards;
    uint256 public totalPendingRewards;

    struct SellVars {
        uint256 q0;
        uint256 q1;
        uint256 grossWei;
        uint256 totalFee;
        uint256 referralFee;
        uint256 creatorFee;
        uint256 platformFee;
        uint256 netOut;
    }

    function _reconcileBuyAccounting(
        uint256 executedGross,
        uint256 provisionalNetReserve,
        uint256 bnbConsumed,
        uint256 feeBpsReferral,
        uint256 feeBpsCreator
    ) internal pure returns (BuyFinalAccounting memory) {
        BuyFinalAccounting memory out;

        uint256 unspentNet = provisionalNetReserve > bnbConsumed ? provisionalNetReserve - bnbConsumed : 0;
        uint256 refundAdj = 0;
        if (unspentNet > 0) {
            refundAdj = SevenSaleCurveMath.mulDiv(unspentNet, BPS_DENOMINATOR, (BPS_DENOMINATOR - TOTAL_FEE_BPS));
            executedGross -= refundAdj;
        }

        uint256 totalFee = SevenSaleCurveMath.mulDiv(executedGross, TOTAL_FEE_BPS, BPS_DENOMINATOR);
        uint256 referralFee = SevenSaleCurveMath.mulDiv(executedGross, feeBpsReferral, BPS_DENOMINATOR);
        uint256 creatorFee = SevenSaleCurveMath.mulDiv(executedGross, feeBpsCreator, BPS_DENOMINATOR);
        uint256 platformFee = totalFee > creatorFee + referralFee ? totalFee - creatorFee - referralFee : 0;

        // final invariant
        require(executedGross == bnbConsumed + totalFee, "accounting mismatch");

        out.executedGross = executedGross;
        out.totalFee = totalFee;
        out.platformFee = platformFee;
        out.creatorFee = creatorFee;
        out.referralFee = referralFee;
        out.refundAdjustment = refundAdj;

        return out;
    }

    function _prepareFinalBuyExecution(PrepareBuyInput memory input) internal pure returns (FinalBuyExecution memory f) {
        // quote
        (uint256 tokensOut, uint256 bnbConsumed) = _quoteBuy(input.provisionalNetReserve, input.tokensSoldBefore);

        // ZeroExecution guard
        if (tokensOut == 0 || bnbConsumed == 0) revert ZeroExecution();

        // slippage check: ensure we meet buyer's minTokensOut before proceeding
        if (tokensOut < input.minTokensOut) revert SlippageExceeded();

        // Determine exact executed gross that corresponds to the quoted net (bnbConsumed).
        uint256 executedGross = _findGrossForNet(bnbConsumed);

        // executedGross must be <= provisionalExecutedGross (we never execute more than the provisional cap)
        if (executedGross > input.provisionalExecutedGross) executedGross = input.provisionalExecutedGross;

        // refund is the remainder of the originally-submitted msg.value
        uint256 refund = input.msgValue > executedGross ? input.msgValue - executedGross : 0;

        // totalFee is exact difference between executedGross and the net actually consumed by the curve
        uint256 totalFee = executedGross > bnbConsumed ? executedGross - bnbConsumed : 0;

        // sanity check: totalFee must match floor(executedGross * TOTAL_FEE_BPS / BPS_DENOMINATOR)
        require(totalFee == SevenSaleCurveMath.mulDiv(executedGross, TOTAL_FEE_BPS, BPS_DENOMINATOR), "accounting mismatch");

        uint256 referralFee = SevenSaleCurveMath.mulDiv(executedGross, input.feeBpsReferral, BPS_DENOMINATOR);
        uint256 creatorFee = SevenSaleCurveMath.mulDiv(executedGross, input.feeBpsCreator, BPS_DENOMINATOR);
        uint256 platformFee = totalFee > creatorFee + referralFee ? totalFee - creatorFee - referralFee : 0;

        // assemble final execution result
        f.tokensOut = tokensOut;
        f.bnbConsumed = bnbConsumed;
        f.executedGross = executedGross;
        f.totalFee = totalFee;
        f.platformFee = platformFee;
        f.creatorFee = creatorFee;
        f.referralFee = referralFee;
        f.refund = refund;
        return f;
    }

    struct BuyVars {
        uint256 executedGross;
        uint256 refund;
        uint256 totalFee;
        uint256 referralFee;
        uint256 creatorFee;
        uint256 platformFee;
        uint256 netReserve;
    }

    struct BuyFinalAccounting {
        uint256 executedGross;
        uint256 totalFee;
        uint256 platformFee;
        uint256 creatorFee;
        uint256 referralFee;
        uint256 refundAdjustment;
    }

    struct FinalBuyExecution {
        uint256 tokensOut;
        uint256 bnbConsumed;
        uint256 executedGross;
        uint256 totalFee;
        uint256 platformFee;
        uint256 creatorFee;
        uint256 referralFee;
        uint256 refund;
    }

    struct PrepareBuyInput {
        uint256 tokensSoldBefore;
        uint256 provisionalExecutedGross;
        uint256 provisionalNetReserve;
        uint256 msgValue;
        uint256 feeBpsReferral;
        uint256 feeBpsCreator;
        uint256 minTokensOut;
    }

    // External quote result structs
    struct BuyQuote {
        uint256 grossSubmitted;
        uint256 executedGross;
        uint256 netReserve;
        uint256 tokensOut;
        uint256 refund;
        uint256 totalFee;
        uint256 platformFee;
        uint256 creatorFee;
        uint256 referralFee;
        uint256 reserveAfter;
        uint256 tokensSoldAfter;
        bool graduationTriggered;
    }

    struct SellQuote {
        uint256 tokenAmount;
        uint256 grossBnbOut;
        uint256 totalFee;
        uint256 platformFee;
        uint256 creatorFee;
        uint256 referralFee;
        uint256 netBnbOut;
        uint256 reserveAfter;
        uint256 tokensSoldAfter;
    }

    

    // reentrancy
    uint256 private _locked = 1;
    modifier nonReentrant() {
        require(_locked == 1, "reentrant");
        _locked = 2;
        _;
        _locked = 1;
    }

    error SelfReferral();
    error AlreadyGraduated();
    error ZeroValue();
    error Slippage();
    error SlippageExceeded();
    error InsufficientTokens();
    error NativeTransferFailed();
    error NotGraduationManager();
    error GraduationReserveAlreadyWithdrawn();
    error GraduationNotReady();
    error ZeroRecipient();
    error ZeroExecution();
    error PendingRewardsInvariant();
    error PresaleTradingBlocked();

    constructor() {
        _initialized = true;
    }

    function initialize(address _token, address _creator, address _platform, address _graduationManager) external {
        require(!_initialized, "already initialized");
        require(_token != address(0) && _creator != address(0) && _platform != address(0) && _graduationManager != address(0), "zero addr");
        _initialized = true;
        token = _token;
        creator = _creator;
        platformFeeRecipient = _platform;
        graduationManager = _graduationManager;
        graduationReserveWithdrawn = false;
        _locked = 1;
    }

    function setPresaleGuard(address _presale) external {
        if (msg.sender != graduationManager) revert NotGraduationManager();
        presaleGuard = _presale;
    }

    function _requireNoPresaleOverlap() internal view {
        if (presaleGuard == address(0)) return;
        if (!ISevenSalePresale(presaleGuard).settled()) revert PresaleTradingBlocked();
    }

    receive() external payable {}

    // NOTE: `totalPendingRewards` is tracked as a state variable with an automatic getter.

    function _safeTransferBNB(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }

    event GraduationReserveWithdrawn(address indexed recipient, uint256 amount);

    function withdrawGraduationReserve(address recipient) external nonReentrant {
        if (msg.sender != graduationManager) revert NotGraduationManager();
        if (graduationReserveWithdrawn) revert GraduationReserveAlreadyWithdrawn();
        if (!graduated || curveReserve != GRADUATION_TARGET) revert GraduationNotReady();
        if (recipient == address(0)) revert ZeroRecipient();

        uint256 amount = curveReserve;
        graduationReserveWithdrawn = true;
        curveReserve = 0;

        _safeTransferBNB(recipient, amount);

        emit GraduationReserveWithdrawn(recipient, amount);
    }

    // Token transfer helpers to centralize checks and reduce repeated code
    function _safeTransferToken(address to, uint256 amount) internal {
        if (amount == 0) return;
        bool ok = IERC20(token).transfer(to, amount);
        if (!ok) revert InsufficientTokens();
    }

    function _safeTransferFrom(address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        bool ok = IERC20(token).transferFrom(from, to, amount);
        if (!ok) revert InsufficientTokens();
    }

    // Helper sqrt (integer)
    function sqrt(uint256 x) internal pure returns (uint256 y) {
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    // Find the maximum gross `g` such that:
    // g - floor(g * TOTAL_FEE_BPS / BPS_DENOMINATOR) == netAmount
    // Uses a bounded binary search around the algebraic estimate to be
    // exact with integer rounding. Deterministic and pure.
    function _findGrossForNet(uint256 netAmount) internal pure returns (uint256) {
        if (netAmount == 0) return 0;

        uint256 denom = (BPS_DENOMINATOR - TOTAL_FEE_BPS);

        // algebraic floor estimate: g ~= floor(net * BPS / denom)
        uint256 gLow = SevenSaleCurveMath.mulDiv(netAmount, BPS_DENOMINATOR, denom);

        // upper bound: floor((net+1) * BPS / denom) gives start of next net bucket
        uint256 gHigh = SevenSaleCurveMath.mulDiv(netAmount + 1, BPS_DENOMINATOR, denom);

        // ensure sensible bounds
        if (gHigh < gLow) gHigh = gLow;

        // binary search for maximum g in [gLow, gHigh] where netAtG <= netAmount
        uint256 low = gLow;
        uint256 high = gHigh + 1; // make high exclusive upper
        while (low < high) {
            uint256 mid = low + (high - low + 1) / 2;
            uint256 feeAtMid = SevenSaleCurveMath.mulDiv(mid, TOTAL_FEE_BPS, BPS_DENOMINATOR);
            uint256 netAtMid = mid > feeAtMid ? mid - feeAtMid : 0;
            if (netAtMid > netAmount) {
                // mid yields too large net, decrease
                high = mid - 1;
            } else {
                // mid yields net <= target, keep it
                low = mid;
            }
        }

        // verify we found an exact matching gross
        uint256 feeAtLow = SevenSaleCurveMath.mulDiv(low, TOTAL_FEE_BPS, BPS_DENOMINATOR);
        require(low > feeAtLow && low - feeAtLow == netAmount, "no gross for net");
        return low;
    }

    // Accrue rewards helper to reduce stack usage
    function _accrueRewards(address referrer, uint256 creatorFee, uint256 platformFee, uint256 referralFee) internal {
        uint256 added = 0;
        if (creatorFee > 0) {
            pendingRewards[creator] += creatorFee;
            added += creatorFee;
            emit RewardsAccrued(creator, creatorFee);
        }
        if (platformFee > 0) {
            pendingRewards[platformFeeRecipient] += platformFee;
            added += platformFee;
            emit RewardsAccrued(platformFeeRecipient, platformFee);
        }
        if (referralFee > 0 && referrer != address(0)) {
            pendingRewards[referrer] += referralFee;
            added += referralFee;
            emit RewardsAccrued(referrer, referralFee);
        }
        if (added > 0) totalPendingRewards += added;
    }

    // Quote helper: computes tokensOut and bnbConsumed for a given netReserve and tokensSold snapshot
    function _quoteBuy(uint256 netReserve, uint256 tokensSoldLocal) internal pure returns (uint256 tokensOut, uint256 bnbConsumed) {
        tokensOut = 0;
        if (netReserve > 0) {
            uint256 Pq0 = SevenSaleCurveMath.priceAtSupply(tokensSoldLocal);
            uint256 m_numer = 2 * SevenSaleCurveMath.R_WEI * (SevenSaleCurveMath.Q_TOKENS - SevenSaleCurveMath.L_TOKENS);
            uint256 m_denom = SevenSaleCurveMath.L_TOKENS * SevenSaleCurveMath.Q_TOKENS * SevenSaleCurveMath.Q_TOKENS;
            uint256 term1 = Pq0 * Pq0;
            uint256 term2 = SevenSaleCurveMath.mulDiv(2 * m_numer, netReserve, m_denom);
            uint256 disc = term1 + term2;
            uint256 root = sqrt(disc);
            if (root > Pq0) {
                uint256 numer = root - Pq0;
                tokensOut = SevenSaleCurveMath.mulDiv(numer, SevenSaleCurveMath.T_DECIMALS * m_denom, m_numer);
            } else {
                tokensOut = 0;
            }
        }

        // cap by remaining supply
        uint256 remaining = CURVE_SUPPLY > tokensSoldLocal ? CURVE_SUPPLY - tokensSoldLocal : 0;
        if (tokensOut > remaining) tokensOut = remaining;

        // compute cost
        bnbConsumed = SevenSaleCurveMath.costBetweenSupplyPoints(tokensSoldLocal, tokensSoldLocal + tokensOut);

        // If initial estimate affordable but not maximal, search upward (binary) within bounds
        if (remaining > 0) {
            uint256 costRemaining = SevenSaleCurveMath.costBetweenSupplyPoints(tokensSoldLocal, CURVE_SUPPLY);
            if (costRemaining <= netReserve) {
                tokensOut = remaining;
                bnbConsumed = costRemaining;
            } else if (bnbConsumed <= netReserve) {
                // compute approx high bound
                uint256 priceAtCurrent = SevenSaleCurveMath.priceAtSupply(tokensSoldLocal);
                uint256 approxAtoms = 0;
                if (priceAtCurrent > 0) approxAtoms = SevenSaleCurveMath.mulDiv(netReserve, SevenSaleCurveMath.T_DECIMALS, priceAtCurrent);
                uint256 highBound = tokensOut + approxAtoms + 1;
                if (highBound > remaining) highBound = remaining;
                if (highBound > tokensOut) {
                    uint256 low = tokensOut;
                    uint256 high = highBound;
                    while (low < high) {
                        uint256 mid = low + (high - low + 1) / 2;
                        uint256 costMid = SevenSaleCurveMath.costBetweenSupplyPoints(tokensSoldLocal, tokensSoldLocal + mid);
                        if (costMid <= netReserve) {
                            low = mid;
                            bnbConsumed = costMid;
                        } else {
                            high = mid - 1;
                        }
                    }
                    tokensOut = low;
                }
            } else {
                // search down
                uint256 low = 0;
                uint256 high = tokensOut;
                uint256 lastAccept = 0;
                while (low < high) {
                    uint256 mid = low + (high - low + 1) / 2;
                    uint256 costMid = SevenSaleCurveMath.costBetweenSupplyPoints(tokensSoldLocal, tokensSoldLocal + mid);
                    if (costMid <= netReserve) {
                        low = mid;
                        lastAccept = costMid;
                    } else {
                        high = mid - 1;
                    }
                }
                tokensOut = low;
                if (lastAccept != 0) bnbConsumed = lastAccept;
                else bnbConsumed = SevenSaleCurveMath.costBetweenSupplyPoints(tokensSoldLocal, tokensSoldLocal + tokensOut);
            }
        } else {
            tokensOut = 0;
            bnbConsumed = 0;
        }
    }

    // Buy: payable
    function buy(uint256 minTokensOut, address referrer) external payable nonReentrant {
        _requireNoPresaleOverlap();
        _executeBuy(minTokensOut, referrer);
    }

    struct BuyExecutionContext {
        PrepareBuyInput prepare;
        address referrer;
    }

    function _buildBuyExecutionContext(uint256 minTokensOut, address referrer) internal view returns (BuyExecutionContext memory ctx) {
        if (graduated) revert AlreadyGraduated();
        if (msg.value == 0) revert ZeroValue();
        if (referrer == msg.sender) revert SelfReferral();

        uint256 feeBpsPlatform = referrer == address(0) ? PLATFORM_FEE_BPS_NO_REF : PLATFORM_FEE_BPS_WITH_REF;
        uint256 feeBpsCreator = CREATOR_FEE_BPS;
        uint256 feeBpsReferral = referrer == address(0) ? 0 : REFERRAL_FEE_BPS;
        require(feeBpsPlatform + feeBpsCreator + feeBpsReferral == TOTAL_FEE_BPS, "fee split bug");

        // compute provisional executed gross and net reserve using shared helper
        (uint256 provisionalExecutedGross, uint256 provisionalNetReserve) = _computeProvisionalBuy(msg.value);

        ctx.prepare.tokensSoldBefore = tokensSold;
        ctx.prepare.provisionalExecutedGross = provisionalExecutedGross;
        ctx.prepare.provisionalNetReserve = provisionalNetReserve;
        ctx.prepare.msgValue = msg.value;
        ctx.prepare.feeBpsReferral = feeBpsReferral;
        ctx.prepare.feeBpsCreator = feeBpsCreator;
        ctx.prepare.minTokensOut = minTokensOut;
        ctx.referrer = referrer;
        return ctx;
    }

    function _executeBuy(uint256 minTokensOut, address referrer) internal {
        BuyExecutionContext memory ctx = _buildBuyExecutionContext(minTokensOut, referrer);
        FinalBuyExecution memory f = _prepareFinalBuyExecution(ctx.prepare);
        _finalizeBuy(f, ctx.referrer);
    }

    // Shared helper to compute provisionalExecutedGross and provisionalNetReserve
    // from a user-submitted gross value. Keeps the same economic rules as
    // `_buildBuyExecutionContext` to ensure quote/execution parity.
    function _computeProvisionalBuy(uint256 grossSubmitted) internal view returns (uint256 provisionalExecutedGross, uint256 provisionalNetReserve) {
        uint256 maxNetToGraduation = GRADUATION_TARGET > curveReserve ? GRADUATION_TARGET - curveReserve : 0;
        uint256 denom = (BPS_DENOMINATOR - TOTAL_FEE_BPS);
        uint256 grossNeededForMaxNet = SevenSaleCurveMath.mulDiv(maxNetToGraduation, BPS_DENOMINATOR, denom);
        if (mulmod(maxNetToGraduation, BPS_DENOMINATOR, denom) > 0) grossNeededForMaxNet += 1;

        uint256 netLimit = curveReserve < EARLY_MAX_RESERVE_THRESH ? EARLY_MAX_NET_BUY : NORMAL_MAX_NET_BUY;
        uint256 grossCapForNetLimit = SevenSaleCurveMath.mulDiv(netLimit, BPS_DENOMINATOR, (BPS_DENOMINATOR - TOTAL_FEE_BPS));

        provisionalExecutedGross = grossSubmitted;
        if (provisionalExecutedGross > grossNeededForMaxNet && grossNeededForMaxNet > 0) provisionalExecutedGross = grossNeededForMaxNet;
        if (provisionalExecutedGross > grossCapForNetLimit) provisionalExecutedGross = grossCapForNetLimit;

        uint256 provisionalTotalFee = SevenSaleCurveMath.mulDiv(provisionalExecutedGross, TOTAL_FEE_BPS, BPS_DENOMINATOR);
        provisionalNetReserve = provisionalExecutedGross > provisionalTotalFee ? provisionalExecutedGross - provisionalTotalFee : 0;
    }

    // Apply final state updates and external transfers for a completed buy
    function _finalizeBuy(FinalBuyExecution memory f, address referrer) internal {
        // capture pre-finalization graduation state
        bool wasGraduated = graduated;

        // state updates
        tokensSold += f.tokensOut;
        curveReserve += f.bnbConsumed;

        // accrue fees
        _accrueRewards(referrer, f.creatorFee, f.platformFee, f.referralFee);

        // token transfer (safe)
        if (f.tokensOut > 0) {
            _safeTransferToken(msg.sender, f.tokensOut);
        }

        // refund any gross remainder not executed
        if (f.refund > 0) {
            _safeTransferBNB(msg.sender, f.refund);
        }

        // check graduation
        if (!wasGraduated && curveReserve >= GRADUATION_TARGET) {
            graduated = true;
            emit Graduated(curveReserve);
        }

        // emit final Buy event with canonical final values
        emit Buy(msg.sender, msg.value, f.executedGross, f.bnbConsumed, f.tokensOut, f.refund, referrer);
    }

    // Canonical public view for buy quoting. Accepts user-level input `grossSubmitted`
    // and reproduces the exact execution path (validation, provisional caps,
    // net -> tokens quoting, gross-for-net rounding, fee splits) without
    // mutating state. Reverts use the same validation errors as execution.
    function quoteBuy(uint256 grossSubmitted, address referrer) external view returns (BuyQuote memory q) {
        if (graduated) revert AlreadyGraduated();
        if (grossSubmitted == 0) revert ZeroValue();
        if (referrer == msg.sender) revert SelfReferral();
        _requireNoPresaleOverlap();

        uint256 feeBpsCreator = CREATOR_FEE_BPS;
        uint256 feeBpsReferral = referrer == address(0) ? 0 : REFERRAL_FEE_BPS;

        (uint256 provisionalExecutedGross, uint256 provisionalNetReserve) = _computeProvisionalBuy(grossSubmitted);

        PrepareBuyInput memory input = PrepareBuyInput({
            tokensSoldBefore: tokensSold,
            provisionalExecutedGross: provisionalExecutedGross,
            provisionalNetReserve: provisionalNetReserve,
            msgValue: grossSubmitted,
            feeBpsReferral: feeBpsReferral,
            feeBpsCreator: feeBpsCreator,
            minTokensOut: 0
        });

        FinalBuyExecution memory f = _prepareFinalBuyExecution(input);

        q.grossSubmitted = grossSubmitted;
        q.executedGross = f.executedGross;
        q.netReserve = f.bnbConsumed;
        q.tokensOut = f.tokensOut;
        q.refund = f.refund;
        q.totalFee = f.totalFee;
        q.platformFee = f.platformFee;
        q.creatorFee = f.creatorFee;
        q.referralFee = f.referralFee;
        q.reserveAfter = curveReserve + f.bnbConsumed;
        q.tokensSoldAfter = tokensSold + f.tokensOut;
        q.graduationTriggered = (!graduated && q.reserveAfter >= GRADUATION_TARGET);
        return q;
    }

    // Canonical public view for sell quoting. Mirrors the execution path and
    // validation used by `sell(...)` without performing transfers or state updates.
    function quoteSell(uint256 tokenAmount, address referrer) external view returns (SellQuote memory q) {
        _requireNoPresaleOverlap();
        // reuse shared helper to guarantee single-source-of-truth for sell math
        SellVars memory v = _computeSellVars(tokenAmount, referrer);

        q.tokenAmount = tokenAmount;
        q.grossBnbOut = v.grossWei;
        q.totalFee = v.totalFee;
        q.platformFee = v.platformFee;
        q.creatorFee = v.creatorFee;
        q.referralFee = v.referralFee;
        q.netBnbOut = v.netOut;
        q.reserveAfter = curveReserve >= v.grossWei ? curveReserve - v.grossWei : 0;
        q.tokensSoldAfter = tokensSold - tokenAmount;
        return q;
    }

    // Shared helper for sell computation used by both `sell` and `quoteSell`.
    function _computeSellVars(uint256 tokenAmount, address referrer) internal view returns (SellVars memory v) {
        if (graduated) revert AlreadyGraduated();
        if (tokenAmount == 0) revert ZeroValue();
        if (referrer == msg.sender) revert SelfReferral();
        require(tokenAmount <= tokensSold, "sell more than sold");

        v.q0 = tokensSold;
        v.q1 = tokensSold - tokenAmount;
        v.grossWei = SevenSaleCurveMath.costBetweenSupplyPoints(v.q1, v.q0);

        v.totalFee = SevenSaleCurveMath.mulDiv(v.grossWei, TOTAL_FEE_BPS, BPS_DENOMINATOR);
        v.referralFee = referrer == address(0) ? 0 : SevenSaleCurveMath.mulDiv(v.grossWei, REFERRAL_FEE_BPS, BPS_DENOMINATOR);
        v.creatorFee = SevenSaleCurveMath.mulDiv(v.grossWei, CREATOR_FEE_BPS, BPS_DENOMINATOR);
        v.platformFee = v.totalFee > v.creatorFee + v.referralFee ? v.totalFee - v.creatorFee - v.referralFee : 0;
        v.netOut = v.grossWei > v.totalFee ? v.grossWei - v.totalFee : 0;
        return v;
    }

    // Sell: tokenAmount in atoms
    function sell(uint256 tokenAmount, uint256 minBnbOut, address referrer) external nonReentrant {
        _requireNoPresaleOverlap();
        if (graduated) revert AlreadyGraduated();
        if (tokenAmount == 0) revert ZeroValue();
        if (referrer == msg.sender) revert SelfReferral();

        // transfer tokens from seller
        _safeTransferFrom(msg.sender, address(this), tokenAmount);

        // compute sell economics via shared helper to ensure parity with quote
        SellVars memory v = _computeSellVars(tokenAmount, referrer);

        // update state
        tokensSold = v.q1;
        require(curveReserve >= v.grossWei, "reserve underflow");
        curveReserve -= v.grossWei;

        // accrue fees
        _accrueRewards(referrer, v.creatorFee, v.platformFee, v.referralFee);

        // check minBnbOut
        if (v.netOut < minBnbOut) revert Slippage();

        // send netOut to seller
        _safeTransferBNB(msg.sender, v.netOut);

        emit Sell(msg.sender, tokenAmount, v.grossWei, v.netOut, referrer);
    }

    function claimRewards() external nonReentrant {
        uint256 amt = pendingRewards[msg.sender];
        if (amt == 0) revert ZeroValue();
        if (totalPendingRewards < amt) revert PendingRewardsInvariant();

        pendingRewards[msg.sender] = 0;
        totalPendingRewards -= amt;
        _safeTransferBNB(msg.sender, amt);
        emit RewardsClaimed(msg.sender, amt);
    }
}

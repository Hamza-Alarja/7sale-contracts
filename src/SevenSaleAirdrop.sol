// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

contract SevenSaleAirdrop is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum CampaignStatus {
        Created,
        Active,
        Expired,
        Cancelled,
        Finalized
    }

    uint256 public immutable campaignId;
    address public immutable token;
    address public immutable creator;
    bytes32 public immutable merkleRoot;
    uint256 public immutable totalAllocation;
    uint256 public immutable startTime;
    uint256 public immutable endTime;

    uint256 public claimedAmount;
    bool public cancelled;
    bool public finalized;
    mapping(uint256 => bool) public claimed;

    event Claimed(uint256 indexed index, address indexed account, uint256 amount);
    event Cancelled(uint256 returnedAmount);
    event Finalized(uint256 returnedAmount);

    constructor(
        uint256 _campaignId,
        address _token,
        address _creator,
        bytes32 _merkleRoot,
        uint256 _totalAllocation,
        uint256 _startTime,
        uint256 _endTime
    ) {
        require(_token != address(0), "zero token");
        require(_creator != address(0), "zero creator");
        require(_merkleRoot != bytes32(0), "zero root");
        require(_totalAllocation > 0, "zero allocation");
        require(_startTime > block.timestamp, "start in past");
        require(_endTime > _startTime, "invalid range");

        campaignId = _campaignId;
        token = _token;
        creator = _creator;
        merkleRoot = _merkleRoot;
        totalAllocation = _totalAllocation;
        startTime = _startTime;
        endTime = _endTime;
    }

    function status() external view returns (CampaignStatus) {
        if (cancelled) return CampaignStatus.Cancelled;
        if (finalized) return CampaignStatus.Finalized;
        if (block.timestamp > endTime) return CampaignStatus.Expired;
        if (block.timestamp >= startTime) return CampaignStatus.Active;
        return CampaignStatus.Created;
    }

    function isClaimed(uint256 index) external view returns (bool) {
        return claimed[index];
    }

    function claim(
        uint256 index,
        address account,
        uint256 amount,
        bytes32[] calldata proof
    ) external nonReentrant {
        require(block.timestamp >= startTime, "not started");
        require(block.timestamp <= endTime, "ended");
        require(!cancelled, "cancelled");
        require(!finalized, "finalized");
        require(!claimed[index], "claimed");
        require(account == msg.sender, "wrong account");
        require(amount > 0, "zero amount");

        bytes32 leaf = keccak256(abi.encode(campaignId, index, account, amount));
        require(MerkleProof.verify(proof, merkleRoot, leaf), "invalid proof");

        uint256 nextClaimedAmount = claimedAmount + amount;
        require(nextClaimedAmount <= totalAllocation, "allocation exceeded");

        claimed[index] = true;
        claimedAmount = nextClaimedAmount;

        emit Claimed(index, account, amount);
        IERC20(token).safeTransfer(account, amount);
    }

    function cancel() external nonReentrant {
        require(msg.sender == creator, "not creator");
        require(block.timestamp < startTime, "started");
        require(!cancelled, "already cancelled");
        require(!finalized, "already finalized");

        cancelled = true;
        uint256 balance = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(creator, balance);

        emit Cancelled(balance);
    }

    function withdrawUnclaimed() external nonReentrant {
        require(msg.sender == creator, "not creator");
        require(block.timestamp > endTime, "not ended");
        require(!cancelled, "cancelled");
        require(!finalized, "already finalized");

        finalized = true;
        uint256 balance = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(creator, balance);

        emit Finalized(balance);
    }
}

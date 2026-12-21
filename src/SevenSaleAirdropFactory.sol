// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./SevenSaleAirdrop.sol";
import "./interfaces/ISevenSaleFactory.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract SevenSaleAirdropFactory {
    using SafeERC20 for IERC20;

    uint256 public nextCampaignId;
    address public immutable sevenSaleFactory;

    mapping(address => address[]) public campaignsByToken;
    mapping(address => uint256[]) public campaignIdsByToken;
    mapping(uint256 => address) public campaignById;

    event CampaignCreated(
        uint256 indexed campaignId,
        address indexed token,
        address indexed creator,
        address campaign,
        uint256 totalAllocation,
        uint256 startTime,
        uint256 endTime
    );

    constructor(address _sevenSaleFactory) {
        require(_sevenSaleFactory != address(0), "zero factory");
        sevenSaleFactory = _sevenSaleFactory;
    }

    function createCampaign(
        address token,
        bytes32 merkleRoot,
        uint256 totalAllocation,
        uint256 startTime,
        uint256 endTime
    ) external returns (address campaign) {
        require(token != address(0), "zero token");
        require(merkleRoot != bytes32(0), "zero root");
        require(totalAllocation > 0, "zero allocation");
        require(startTime > block.timestamp, "start in past");
        require(endTime > startTime, "invalid range");

        (
            address registeredToken,
            address curve,
            address recordedCreator,
            uint256 createdAt
        ) = ISevenSaleFactory(sevenSaleFactory).launchByToken(token);

        require(registeredToken == token, "unknown token");
        require(curve != address(0), "unknown curve");
        require(recordedCreator == msg.sender, "not creator");
        require(createdAt > 0, "not launched");

        uint256 campaignId_ = nextCampaignId;
        campaign = address(
            new SevenSaleAirdrop(
                campaignId_,
                token,
                msg.sender,
                merkleRoot,
                totalAllocation,
                startTime,
                endTime
            )
        );

        IERC20(token).safeTransferFrom(msg.sender, campaign, totalAllocation);
        require(IERC20(token).balanceOf(campaign) >= totalAllocation, "escrow failed");

        campaignsByToken[token].push(campaign);
        campaignIdsByToken[token].push(campaignId_);
        campaignById[campaignId_] = campaign;

        emit CampaignCreated(
            campaignId_,
            token,
            msg.sender,
            campaign,
            totalAllocation,
            startTime,
            endTime
        );

        nextCampaignId = campaignId_ + 1;
    }
}

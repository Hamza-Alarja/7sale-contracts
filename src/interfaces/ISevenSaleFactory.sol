// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface ISevenSaleFactory {
    function launchByToken(address token)
        external
        view
        returns (
            address tokenAddr,
            address curve,
            address creator,
            uint256 createdAt
        );

    function curveByToken(address token) external view returns (address curve);
}

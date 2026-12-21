// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

contract LPLocker {
    address public factory;
    address public beneficiary;

    struct Deposit {
        address pair;
        uint256 amount;
        uint256 unlockAt;
        address beneficiary;
        bool released;
    }

    Deposit[] public deposits;

    event Deposited(uint256 indexed id, address pair, uint256 amount, uint256 unlockAt, address beneficiary);
    event Released(uint256 indexed id, address to, uint256 amount);

    constructor(address _factory, address _beneficiary) {
        require(_factory != address(0), "zero factory");
        require(_beneficiary != address(0), "zero beneficiary");
        factory = _factory;
        beneficiary = _beneficiary;
    }

    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    function registerDeposit(address pair, uint256 amount, uint256 unlockAt, address _beneficiary) external onlyFactory returns (uint256) {
        require(pair != address(0), "zero pair");
        require(amount > 0, "zero amount");
        require(_beneficiary != address(0), "zero beneficiary");
        deposits.push(Deposit({pair: pair, amount: amount, unlockAt: unlockAt, beneficiary: _beneficiary, released: false}));
        uint256 id = deposits.length - 1;
        emit Deposited(id, pair, amount, unlockAt, _beneficiary);
        return id;
    }

    function release(uint256 id) external {
        Deposit storage d = deposits[id];
        require(!d.released, "already released");
        require(block.timestamp >= d.unlockAt, "locked");
        d.released = true;
        // transfer LP tokens to beneficiary
        // minimal: call pair.transfer(beneficiary, amount)
        (bool ok, ) = d.pair.call(abi.encodeWithSignature("transfer(address,uint256)", d.beneficiary, d.amount));
        require(ok, "transfer failed");
        emit Released(id, d.beneficiary, d.amount);
    }

    function depositsCount() external view returns (uint256) {
        return deposits.length;
    }
}

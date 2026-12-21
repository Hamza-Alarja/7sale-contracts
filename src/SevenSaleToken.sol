// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

contract SevenSaleToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    uint256 public totalSupply;
    bool private _initialized;
    
    // System addresses and flags
    address public factory;
    address public curve;
    address public presale;
    address public airdropFactory;
    bool public transfersEnabled;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event TransfersEnabled();
    event CurveRegistered(address indexed curve);
    event PresaleRegistered(address indexed presale);
    event AirdropFactoryRegistered(address indexed airdropFactory);

    constructor() {
        _initialized = true;
    }

    function initialize(string calldata _name, string calldata _symbol, address initialRecipient) external {
        require(!_initialized, "already initialized");
        require(initialRecipient != address(0), "zero recipient");
        _initialized = true;
        name = _name;
        symbol = _symbol;
        uint256 supply = 1_000_000_000 * 1e18;
        totalSupply = supply;
        balanceOf[initialRecipient] = supply;
        // record factory as the initial recipient (factory deploys and receives supply)
        factory = initialRecipient;
        transfersEnabled = false;
        emit Transfer(address(0), initialRecipient, supply);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (!transfersEnabled) {
            // allow only system-originated outgoing transfers before graduation
            require(
                msg.sender == factory || msg.sender == curve || (presale != address(0) && msg.sender == presale),
                "transfers locked"
            );
        }

        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (!transfersEnabled) {
            require(
                msg.sender == curve || msg.sender == airdropFactory || from == factory,
                "transferFrom locked"
            );
        }

        require(balanceOf[from] >= amount, "insufficient");
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }

    /* ==== Registry / control setters (one-time, factory-only) ==== */

    function setCurve(address curveAddr) external {
        require(msg.sender == factory, "only factory");
        require(curve == address(0), "curve set");
        require(curveAddr != address(0), "zero curve");
        curve = curveAddr;
        emit CurveRegistered(curveAddr);
    }

    function setPresale(address presaleAddr) external {
        require(msg.sender == factory, "only factory");
        require(presale == address(0), "presale set");
        require(presaleAddr != address(0), "zero presale");
        presale = presaleAddr;
        emit PresaleRegistered(presaleAddr);
    }

    function setAirdropFactory(address airdropFactoryAddr) external {
        require(msg.sender == factory, "only factory");
        require(airdropFactory == address(0), "airdrop set");
        require(airdropFactoryAddr != address(0), "zero airdrop");
        airdropFactory = airdropFactoryAddr;
        emit AirdropFactoryRegistered(airdropFactoryAddr);
    }

    function enableTransfers() external {
        require(msg.sender == factory, "only factory");
        require(!transfersEnabled, "already enabled");
        transfersEnabled = true;
        emit TransfersEnabled();
    }
}

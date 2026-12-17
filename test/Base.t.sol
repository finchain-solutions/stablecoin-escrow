// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {StablecoinEscrow} from "../src/StablecoinEscrow.sol";

contract MockUSDC is ERC20Permit {
    mapping(address => bool) public blocked;

    constructor() ERC20("Mock USDC", "USDC") ERC20Permit("Mock USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address who, bool value) external {
        blocked[who] = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[from] && !blocked[to], "blocked");
        super._update(from, to, value);
    }
}

abstract contract Base is Test {
    StablecoinEscrow internal escrow;
    MockUSDC internal usdc;

    address internal owner = makeAddr("owner");
    address internal feeTo = makeAddr("feeTo");
    address internal payee = makeAddr("payee");
    address internal arbiter = makeAddr("arbiter");
    address internal stranger = makeAddr("stranger");
    address internal payer;
    uint256 internal payerKey;

    uint96 internal constant AMOUNT = 1_000e6;
    uint16 internal constant FEE = 100; // 1%

    function setUp() public virtual {
        (payer, payerKey) = makeAddrAndKey("payer");
        usdc = new MockUSDC();
        escrow = new StablecoinEscrow(owner, feeTo, FEE);
        vm.prank(owner);
        escrow.setToken(address(usdc), true);
        usdc.mint(payer, 1_000_000e6);
        vm.prank(payer);
        usdc.approve(address(escrow), type(uint256).max);
    }

    function terms() internal view returns (StablecoinEscrow.Terms memory) {
        return StablecoinEscrow.Terms({
            payee: payee,
            arbiter: arbiter,
            token: address(usdc),
            amount: AMOUNT,
            maxFeeBps: FEE,
            deliveryWindow: 7 days,
            reviewWindow: 3 days,
            ref: "order-1"
        });
    }

    function open() internal returns (uint256) {
        vm.prank(payer);
        return escrow.create(terms());
    }

    function delivered() internal returns (uint256 id) {
        id = open();
        vm.prank(payee);
        escrow.markDelivered(id);
    }

    function bal(address who) internal view returns (uint256) {
        return escrow.balanceOf(address(usdc), who);
    }

    function state(uint256 id) internal view returns (StablecoinEscrow.State) {
        return escrow.getDeal(id).state;
    }
}

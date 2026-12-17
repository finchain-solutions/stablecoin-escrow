// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {StablecoinEscrow} from "../src/StablecoinEscrow.sol";
import {Base, MockUSDC} from "./Base.t.sol";

/// Drives random but valid sequences of actions by all parties.
contract Handler is Test {
    StablecoinEscrow internal immutable escrow;
    MockUSDC internal immutable usdc;
    address[4] public actors;
    uint256 public open; // money still inside open deals
    uint256 public deposited;
    uint256 public withdrawn;

    constructor(StablecoinEscrow escrow_, MockUSDC usdc_, address feeTo) {
        escrow = escrow_;
        usdc = usdc_;
        actors = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol"), feeTo];
        for (uint256 i; i < 3; ++i) {
            usdc.mint(actors[i], 1_000_000_000e6);
            vm.prank(actors[i]);
            usdc.approve(address(escrow), type(uint256).max);
        }
    }

    function create(uint256 who, uint96 amount) external {
        amount = uint96(bound(amount, 1, 100_000e6));
        uint256 i = who % 3;
        vm.prank(actors[i]);
        escrow.create(
            StablecoinEscrow.Terms(
                actors[(i + 1) % 3], actors[(i + 2) % 3], address(usdc), amount, 500, 1 days, 1 days, 0
            )
        );
        open += amount;
        deposited += amount;
    }

    function act(uint256 pick, uint256 action, uint16 bps) external {
        uint256 count = escrow.dealCount();
        if (count == 0) return;
        uint256 id = pick % count + 1;
        StablecoinEscrow.Deal memory d = escrow.getDeal(id);
        if (d.state == StablecoinEscrow.State.Closed) return;
        action %= 7;
        bool funded = d.state == StablecoinEscrow.State.Funded;
        bool inTime = block.timestamp <= d.deadline;

        if (action == 0 && funded && inTime) {
            vm.prank(d.payee);
            escrow.markDelivered(id);
        } else if (action == 1) {
            vm.prank(d.payer);
            escrow.release(id);
            open -= d.amount;
        } else if (action == 2) {
            vm.prank(d.payee);
            escrow.refund(id);
            open -= d.amount;
        } else if (action == 3 && d.state != StablecoinEscrow.State.Disputed && inTime) {
            vm.prank(funded ? d.payee : d.payer);
            escrow.dispute(id);
        } else if (action == 4 && d.state == StablecoinEscrow.State.Disputed) {
            vm.prank(d.arbiter);
            escrow.resolve(id, uint16(bound(bps, 0, 10_000)));
            open -= d.amount;
        } else if (action >= 5 && !inTime) {
            if (funded) {
                vm.prank(d.payer);
                escrow.reclaim(id);
            } else if (d.state == StablecoinEscrow.State.Delivered) {
                escrow.claim(id);
            } else {
                escrow.expireDispute(id);
            }
            open -= d.amount;
        }
    }

    function withdraw(uint256 who) external {
        address account = actors[who % 4];
        uint256 amount = escrow.balanceOf(address(usdc), account);
        if (amount == 0) return;
        escrow.withdraw(address(usdc), account);
        withdrawn += amount;
    }

    function warp(uint32 secondsForward) external {
        skip(bound(secondsForward, 1, 10 days));
    }

    function credits() external view returns (uint256 sum) {
        for (uint256 i; i < 4; ++i) {
            sum += escrow.balanceOf(address(usdc), actors[i]);
        }
    }
}

contract InvariantsTest is Base {
    Handler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new Handler(escrow, usdc, feeTo);
        targetContract(address(handler));
    }

    /// The contract always holds exactly what it owes: open deals plus unwithdrawn balances.
    function invariant_solvency() public view {
        assertEq(usdc.balanceOf(address(escrow)), handler.open() + handler.credits());
    }

    /// Nothing is created or destroyed between deposits and withdrawals.
    function invariant_conservation() public view {
        assertEq(handler.deposited() - handler.withdrawn(), usdc.balanceOf(address(escrow)));
    }
}

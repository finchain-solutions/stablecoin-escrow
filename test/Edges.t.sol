// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {StablecoinEscrow} from "../src/StablecoinEscrow.sol";
import {Base} from "./Base.t.sol";

/// Regressions from the internal review, and every rejected state transition.
contract EdgesTest is Base {
    /// Finding H-01: a payer must not be able to block delivery and then win by arbiter silence.
    function test_regression_payerCannotDisputeBeforeDelivery() public {
        uint256 id = open();
        vm.prank(payer);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.dispute(id);
        vm.prank(payee);
        escrow.markDelivered(id); // still possible
        vm.prank(payer);
        escrow.dispute(id);
        assertEq(uint8(state(id)), uint8(StablecoinEscrow.State.Disputed));
    }

    function test_wrongStateTransitionsRevert() public {
        uint256 id = open();
        bytes4 wrong = StablecoinEscrow.WrongState.selector;
        vm.expectRevert(wrong);
        escrow.claim(id);
        vm.expectRevert(wrong);
        escrow.expireDispute(id);
        vm.prank(arbiter);
        vm.expectRevert(wrong);
        escrow.resolve(id, 0);

        vm.prank(payee);
        escrow.markDelivered(id);
        vm.prank(payee);
        vm.expectRevert(wrong);
        escrow.markDelivered(id);
        vm.prank(payer);
        vm.expectRevert(wrong);
        escrow.reclaim(id);

        vm.prank(payer);
        escrow.release(id);
        vm.prank(payer);
        vm.expectRevert(wrong);
        escrow.release(id);
        vm.prank(payee);
        vm.expectRevert(wrong);
        escrow.refund(id);
        vm.prank(payee);
        vm.expectRevert(wrong);
        escrow.dispute(id);
    }

    function test_unknownDealCannotBeReleased() public {
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.release(99);
        vm.expectRevert(StablecoinEscrow.BadSignature.selector);
        escrow.releaseBySig(99, block.timestamp, new bytes(65));
    }

    function test_reclaimIsForThePayerOnly() public {
        uint256 id = open();
        skip(8 days);
        vm.prank(payee);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.reclaim(id);
    }

    function test_releaseSignatureExpires() public {
        uint256 id = open();
        uint256 deadline = block.timestamp - 1;
        vm.expectRevert(StablecoinEscrow.Expired.selector);
        escrow.releaseBySig(id, deadline, new bytes(65));
    }

    function test_remainingTermBounds() public {
        StablecoinEscrow.Terms memory t = terms();
        t.arbiter = payer;
        _rejected(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.payee = address(escrow);
        _rejected(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.payee = address(0);
        _rejected(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.arbiter = address(0);
        _rejected(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.deliveryWindow = 1 minutes;
        _rejected(t, StablecoinEscrow.InvalidWindow.selector);
        t.deliveryWindow = 366 days;
        _rejected(t, StablecoinEscrow.InvalidWindow.selector);
        t = terms();
        t.reviewWindow = 91 days;
        _rejected(t, StablecoinEscrow.InvalidWindow.selector);
    }

    function _rejected(StablecoinEscrow.Terms memory t, bytes4 selector) internal {
        vm.prank(payer);
        vm.expectRevert(selector);
        escrow.create(t);
    }

    function test_adminValidation() public {
        vm.prank(owner);
        vm.expectRevert(StablecoinEscrow.InvalidParties.selector);
        escrow.setFee(0, address(0));
        vm.startPrank(owner);
        escrow.pause();
        escrow.unpause();
        vm.stopPrank();
        open();
    }

    function test_zeroFeeDeal() public {
        vm.prank(owner);
        escrow.setFee(0, feeTo);
        uint256 id = open();
        vm.prank(payer);
        escrow.release(id);
        assertEq(bal(payee), AMOUNT);
        assertEq(bal(feeTo), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {StablecoinEscrow} from "../src/StablecoinEscrow.sol";
import {Base} from "./Base.t.sol";

contract FeeOnTransferToken is ERC20("Fee", "FEE") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            super._update(from, address(0), value / 100);
            value -= value / 100;
        }
        super._update(from, to, value);
    }
}

/// Calls back into the escrow while tokens move.
contract ReentrantToken is ERC20("Evil", "EVIL") {
    address public target;
    bytes public payload;
    bool public reentryFailed;

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (target != address(0) && from == target) {
            (bool ok,) = target.call(payload);
            reentryFailed = !ok;
        }
    }
}

/// Minimal ERC-1271 smart wallet (what a multisig or an ERC-4337 account looks like to the escrow).
contract Wallet {
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        (bytes32 r, bytes32 s) = abi.decode(sig[0:64], (bytes32, bytes32));
        return ecrecover(hash, uint8(sig[64]), r, s) == signer ? bytes4(0x1626ba7e) : bytes4(0);
    }

    function approve(ERC20 token, address spender) external {
        token.approve(spender, type(uint256).max);
    }
}

contract StablecoinEscrowTest is Base {
    // ------------------------------------------------------------ happy paths

    function test_createHoldsTheFunds() public {
        uint256 id = open();
        assertEq(usdc.balanceOf(address(escrow)), AMOUNT);
        assertEq(uint8(state(id)), uint8(StablecoinEscrow.State.Funded));
        assertEq(escrow.getDeal(id).payer, payer);
    }

    function test_releaseSplitsFeeAndPayeeWithdraws() public {
        uint256 id = delivered();
        vm.prank(payer);
        escrow.release(id);
        assertEq(bal(payee), 990e6);
        assertEq(bal(feeTo), 10e6);
        vm.prank(stranger); // a relayer pays the gas, the money still goes to the payee
        escrow.withdraw(address(usdc), payee);
        assertEq(usdc.balanceOf(payee), 990e6);
        vm.expectRevert(StablecoinEscrow.NothingToWithdraw.selector);
        escrow.withdraw(address(usdc), payee);
    }

    function test_claimOnlyAfterReviewWindow() public {
        uint256 id = delivered();
        vm.expectRevert(StablecoinEscrow.TooEarly.selector);
        escrow.claim(id);
        skip(3 days + 1);
        escrow.claim(id);
        assertEq(bal(payee), 990e6);
        vm.expectRevert(StablecoinEscrow.WrongState.selector);
        escrow.claim(id);
    }

    function test_reclaimOnlyWhenNothingDelivered() public {
        uint256 id = open();
        vm.prank(payer);
        vm.expectRevert(StablecoinEscrow.TooEarly.selector);
        escrow.reclaim(id);
        skip(7 days + 1);
        vm.prank(payee);
        vm.expectRevert(StablecoinEscrow.TooLate.selector);
        escrow.markDelivered(id);
        vm.prank(payee);
        vm.expectRevert(StablecoinEscrow.TooLate.selector);
        escrow.dispute(id); // a payee who missed the deadline cannot block the refund with a dispute
        vm.prank(payer);
        escrow.reclaim(id);
        assertEq(bal(payer), AMOUNT);
        assertEq(bal(feeTo), 0);
    }

    function test_payeeRefundsInFull() public {
        uint256 id = delivered();
        vm.prank(payee);
        escrow.refund(id);
        assertEq(bal(payer), AMOUNT);
    }

    // ------------------------------------------------------------ disputes

    function test_arbiterSplits() public {
        uint256 id = delivered();
        vm.prank(payer);
        escrow.dispute(id);
        skip(10 days);
        vm.expectRevert(StablecoinEscrow.WrongState.selector);
        escrow.claim(id);
        vm.prank(arbiter);
        escrow.resolve(id, 6_000);
        assertEq(bal(payee), 594e6);
        assertEq(bal(payer), 400e6);
        assertEq(bal(feeTo), 6e6);
    }

    function test_onlyArbiterResolves() public {
        uint256 id = delivered();
        vm.prank(payer);
        escrow.dispute(id);
        vm.prank(payee);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.resolve(id, 10_000);
        vm.prank(arbiter);
        vm.expectRevert(StablecoinEscrow.InvalidAmount.selector);
        escrow.resolve(id, 10_001);
    }

    function test_silentArbiterDeliveredIsSplit() public {
        uint256 id = delivered();
        vm.prank(payer);
        escrow.dispute(id);
        vm.expectRevert(StablecoinEscrow.TooEarly.selector);
        escrow.expireDispute(id);
        skip(30 days + 1);
        escrow.expireDispute(id);
        assertEq(bal(payer), 500e6);
        assertEq(bal(payee), 495e6);
    }

    function test_silentArbiterUndeliveredRefunds() public {
        uint256 id = open();
        vm.prank(payee);
        escrow.dispute(id);
        skip(30 days + 1);
        escrow.expireDispute(id);
        assertEq(bal(payer), AMOUNT);
    }

    function test_disputeClosesWithTheReviewWindow() public {
        uint256 id = delivered();
        skip(3 days + 1);
        vm.prank(payer);
        vm.expectRevert(StablecoinEscrow.TooLate.selector);
        escrow.dispute(id);
    }

    // ------------------------------------------------------------ access and validation

    function test_strangersCannotActOnADeal() public {
        uint256 id = open();
        vm.startPrank(stranger);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.release(id);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.markDelivered(id);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.refund(id);
        vm.expectRevert(StablecoinEscrow.NotAllowed.selector);
        escrow.dispute(id);
        vm.stopPrank();
    }

    function test_invalidTerms() public {
        StablecoinEscrow.Terms memory t = terms();
        t.payee = payer;
        _expectCreateRevert(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.arbiter = payee;
        _expectCreateRevert(t, StablecoinEscrow.InvalidParties.selector);
        t = terms();
        t.amount = 0;
        _expectCreateRevert(t, StablecoinEscrow.InvalidAmount.selector);
        t = terms();
        t.reviewWindow = 1 hours;
        _expectCreateRevert(t, StablecoinEscrow.InvalidWindow.selector);
        t = terms();
        t.token = makeAddr("unlisted");
        _expectCreateRevert(t, StablecoinEscrow.TokenNotAllowed.selector);
        t = terms();
        t.maxFeeBps = FEE - 1;
        _expectCreateRevert(t, StablecoinEscrow.FeeTooHigh.selector);
    }

    function _expectCreateRevert(StablecoinEscrow.Terms memory t, bytes4 selector) internal {
        vm.prank(payer);
        vm.expectRevert(selector);
        escrow.create(t);
    }

    function test_ownerPowersAreLimited() public {
        uint256 id = delivered();
        vm.startPrank(owner);
        vm.expectRevert(StablecoinEscrow.FeeTooHigh.selector);
        escrow.setFee(501, feeTo);
        escrow.setFee(500, feeTo); // does not touch existing deals
        escrow.setToken(address(usdc), false); // nor does delisting
        escrow.pause(); // and pausing never traps funds
        vm.stopPrank();

        vm.prank(payer);
        escrow.release(id);
        assertEq(bal(feeTo), 10e6);
        escrow.withdraw(address(usdc), payee);

        vm.prank(payer);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        escrow.create(terms());
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        escrow.unpause();
    }

    // ------------------------------------------------------------ hostile tokens and recipients

    function test_blockedPayeeDoesNotStopTheOthers() public {
        uint256 id = delivered();
        usdc.setBlocked(payee, true);
        vm.prank(payer);
        escrow.release(id); // settlement only credits balances
        escrow.withdraw(address(usdc), feeTo);
        vm.expectRevert("blocked");
        escrow.withdraw(address(usdc), payee);
        assertEq(bal(payee), 990e6);
    }

    function test_feeOnTransferTokenIsRejected() public {
        FeeOnTransferToken bad = new FeeOnTransferToken();
        vm.prank(owner);
        escrow.setToken(address(bad), true);
        bad.mint(payer, AMOUNT);
        StablecoinEscrow.Terms memory t = terms();
        t.token = address(bad);
        vm.startPrank(payer);
        bad.approve(address(escrow), AMOUNT);
        vm.expectRevert(StablecoinEscrow.UnsupportedToken.selector);
        escrow.create(t);
        vm.stopPrank();
    }

    function test_reentrantWithdrawFails() public {
        ReentrantToken evil = new ReentrantToken();
        vm.prank(owner);
        escrow.setToken(address(evil), true);
        evil.mint(payer, AMOUNT);
        StablecoinEscrow.Terms memory t = terms();
        t.token = address(evil);
        vm.startPrank(payer);
        evil.approve(address(escrow), AMOUNT);
        uint256 id = escrow.create(t);
        escrow.release(id);
        vm.stopPrank();
        evil.arm(address(escrow), abi.encodeCall(escrow.withdraw, (address(evil), payee)));
        escrow.withdraw(address(evil), payee);
        assertTrue(evil.reentryFailed());
        assertEq(evil.balanceOf(payee), 990e6);
    }

    // ------------------------------------------------------------ permit and signatures

    function _permit(uint256 amount) internal view returns (StablecoinEscrow.PermitData memory p) {
        p.deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                payer,
                address(escrow),
                amount,
                usdc.nonces(payer),
                p.deadline
            )
        );
        (p.v, p.r, p.s) = vm.sign(payerKey, MessageHashUtils.toTypedDataHash(usdc.DOMAIN_SEPARATOR(), structHash));
    }

    function _signCreate(address from, uint256 key, uint256 deadline) internal view returns (bytes memory) {
        StablecoinEscrow.Terms memory t = terms();
        bytes memory head = abi.encode(
            keccak256(
                "Create(address payer,address payee,address arbiter,address token,uint96 amount,uint16 maxFeeBps,uint32 deliveryWindow,uint32 reviewWindow,bytes32 ref,uint256 nonce,uint256 deadline)"
            ),
            from,
            t.payee,
            t.arbiter,
            t.token,
            t.amount
        );
        bytes memory tail =
            abi.encode(t.maxFeeBps, t.deliveryWindow, t.reviewWindow, t.ref, escrow.nonces(from), deadline);
        return _sign(key, keccak256(bytes.concat(head, tail)));
    }

    function _sign(uint256 key, bytes32 structHash) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, MessageHashUtils.toTypedDataHash(escrow.domainSeparator(), structHash));
        return abi.encodePacked(r, s, v);
    }

    function test_createWithPermitSurvivesFrontRunning() public {
        vm.prank(payer);
        usdc.approve(address(escrow), 0);
        StablecoinEscrow.PermitData memory p = _permit(AMOUNT);
        vm.prank(stranger); // someone consumes the permit first
        usdc.permit(payer, address(escrow), AMOUNT, p.deadline, p.v, p.r, p.s);
        vm.prank(payer);
        escrow.createWithPermit(terms(), p);
        assertEq(usdc.balanceOf(address(escrow)), AMOUNT);
    }

    function test_gaslessCreateAndRelease() public {
        vm.prank(payer);
        usdc.approve(address(escrow), 0);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _signCreate(payer, payerKey, deadline);
        StablecoinEscrow.PermitData memory p = _permit(AMOUNT);

        vm.prank(stranger);
        uint256 id = escrow.createBySig(payer, terms(), deadline, sig, p);
        assertEq(escrow.getDeal(id).payer, payer);

        vm.expectRevert(StablecoinEscrow.BadSignature.selector); // replay: the nonce moved on
        escrow.createBySig(payer, terms(), deadline, sig, p);

        bytes32 release = keccak256(
            abi.encode(
                keccak256("Release(uint256 id,uint256 nonce,uint256 deadline)"), id, escrow.nonces(payer), deadline
            )
        );
        bytes memory releaseSig = _sign(payerKey, release);
        vm.prank(stranger);
        escrow.releaseBySig(id, deadline, releaseSig);
        assertEq(bal(payee), 990e6);
    }

    function test_signatureChecks() public {
        uint256 deadline = block.timestamp + 1 hours;
        (, uint256 otherKey) = makeAddrAndKey("other");
        StablecoinEscrow.PermitData memory none;
        bytes memory forged = _signCreate(payer, otherKey, deadline);
        vm.expectRevert(StablecoinEscrow.BadSignature.selector);
        escrow.createBySig(payer, terms(), deadline, forged, none);
        bytes memory late = _signCreate(payer, payerKey, deadline);
        skip(2 hours);
        vm.expectRevert(StablecoinEscrow.Expired.selector);
        escrow.createBySig(payer, terms(), deadline, late, none);
    }

    function test_smartWalletPayer() public {
        Wallet wallet = new Wallet(payer);
        usdc.mint(address(wallet), AMOUNT);
        wallet.approve(usdc, address(escrow));
        uint256 deadline = block.timestamp + 1 hours;
        StablecoinEscrow.PermitData memory none;
        uint256 id = escrow.createBySig(
            address(wallet), terms(), deadline, _signCreate(address(wallet), payerKey, deadline), none
        );
        assertEq(escrow.getDeal(id).payer, address(wallet));
    }

    // ------------------------------------------------------------ fuzz

    function testFuzz_resolveNeverCreatesOrLosesAUnit(uint96 amount, uint16 payeeBps, uint16 fee) public {
        amount = uint96(bound(amount, 1, 1_000_000e6));
        payeeBps = uint16(bound(payeeBps, 0, 10_000));
        fee = uint16(bound(fee, 0, 500));
        vm.prank(owner);
        escrow.setFee(fee, feeTo);
        StablecoinEscrow.Terms memory t = terms();
        t.amount = amount;
        t.maxFeeBps = fee;
        vm.prank(payer);
        uint256 id = escrow.create(t);
        vm.prank(payee);
        escrow.markDelivered(id);
        vm.prank(payer);
        escrow.dispute(id);
        vm.prank(arbiter);
        escrow.resolve(id, payeeBps);
        assertEq(bal(payee) + bal(payer) + bal(feeTo), amount);
        assertLe(bal(feeTo), uint256(amount) * fee / 10_000);
    }
}

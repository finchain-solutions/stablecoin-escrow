// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {Nonces} from "@openzeppelin/contracts/utils/Nonces.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @title StablecoinEscrow
/// @author FinChain Solutions
/// @notice Escrow for stablecoin payments between a payer and a payee, with an arbiter for disputes.
///
///         Funded --markDelivered--> Delivered --release / claim--> Closed
///           |  \                        |
///           |   `--------dispute--------+--> Disputed --resolve / expireDispute--> Closed
///           `-- reclaim (late) / refund --> Closed
///
/// @dev Design rules:
///      - The owner can add tokens, set the fee for future deals and pause new deals. The owner can never
///        move, freeze or redirect money already in escrow.
///      - Outcomes only credit balances; recipients withdraw (pull payments), so one blocked recipient
///        cannot stop anybody else.
///      - Every deal can be closed without the arbiter eventually.
contract StablecoinEscrow is Ownable2Step, Pausable, ReentrancyGuardTransient, EIP712, Nonces {
    using SafeERC20 for IERC20;

    enum State {
        None,
        Funded,
        Delivered,
        Disputed,
        Closed
    }

    struct Terms {
        address payee;
        address arbiter;
        address token;
        uint96 amount;
        uint16 maxFeeBps; // the payer's ceiling: protects against a fee change just before the deal
        uint32 deliveryWindow; // seconds the payee has to deliver
        uint32 reviewWindow; // seconds the payer has to object after delivery
        bytes32 ref; // your order id
    }

    struct Deal {
        address payer;
        uint64 deadline; // meaning depends on the state: delivery, review or arbitration deadline
        uint16 feeBps;
        State state;
        bool delivered;
        address payee;
        uint96 amount;
        address arbiter;
        uint32 reviewWindow;
        address token;
    }

    struct PermitData {
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    uint16 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 500;
    uint32 public constant MIN_DELIVERY_WINDOW = 1 hours;
    uint32 public constant MAX_DELIVERY_WINDOW = 365 days;
    uint32 public constant MIN_REVIEW_WINDOW = 1 days;
    uint32 public constant MAX_REVIEW_WINDOW = 90 days;
    uint32 public constant ARBITRATION_WINDOW = 30 days;

    bytes32 private constant CREATE_TYPEHASH = keccak256(
        "Create(address payer,address payee,address arbiter,address token,uint96 amount,uint16 maxFeeBps,uint32 deliveryWindow,uint32 reviewWindow,bytes32 ref,uint256 nonce,uint256 deadline)"
    );
    bytes32 private constant RELEASE_TYPEHASH = keccak256("Release(uint256 id,uint256 nonce,uint256 deadline)");

    uint16 public feeBps;
    address public feeRecipient;
    uint256 public dealCount;
    mapping(uint256 id => Deal) private _deals;
    mapping(address token => bool) public allowedToken;
    mapping(address token => mapping(address account => uint256)) public balanceOf;

    event Created(
        uint256 indexed id, address indexed payer, address indexed payee, address token, uint256 amount, bytes32 ref
    );
    event Delivered(uint256 indexed id, uint256 reviewDeadline);
    event Disputed(uint256 indexed id, address indexed by, uint256 arbitrationDeadline);
    event Settled(uint256 indexed id, uint256 toPayee, uint256 toPayer, uint256 fee);
    event Withdrawn(address indexed token, address indexed account, uint256 amount);
    event TokenAllowed(address indexed token, bool allowed);
    event FeeChanged(uint16 feeBps, address indexed feeRecipient);

    error InvalidParties();
    error InvalidAmount();
    error InvalidWindow();
    error TokenNotAllowed();
    error FeeTooHigh();
    error UnsupportedToken();
    error WrongState();
    error NotAllowed();
    error TooEarly();
    error TooLate();
    error BadSignature();
    error Expired();
    error NothingToWithdraw();

    constructor(address owner_, address feeRecipient_, uint16 feeBps_)
        Ownable(owner_)
        EIP712("FinChain StablecoinEscrow", "1")
    {
        _setFee(feeBps_, feeRecipient_);
    }

    // ------------------------------------------------------------------ creating

    /// @notice Open and fund a deal. The caller is the payer and must have approved `amount`.
    function create(Terms calldata terms) external nonReentrant returns (uint256 id) {
        return _create(msg.sender, terms);
    }

    /// @notice Approve with an EIP-2612 permit and open the deal in one transaction.
    function createWithPermit(Terms calldata terms, PermitData calldata permit)
        external
        nonReentrant
        returns (uint256 id)
    {
        _tryPermit(terms.token, msg.sender, terms.amount, permit);
        return _create(msg.sender, terms);
    }

    /// @notice Gasless for the payer: a relayer submits terms the payer signed (EIP-712, ERC-1271 supported).
    /// @param permit optional allowance; pass `deadline = 0` if the payer already approved.
    function createBySig(
        address payer,
        Terms calldata terms,
        uint256 deadline,
        bytes calldata signature,
        PermitData calldata permit
    ) external nonReentrant returns (uint256 id) {
        if (block.timestamp > deadline) revert Expired();
        bytes32 structHash = keccak256(
            abi.encode(
                CREATE_TYPEHASH,
                payer,
                terms.payee,
                terms.arbiter,
                terms.token,
                terms.amount,
                terms.maxFeeBps,
                terms.deliveryWindow,
                terms.reviewWindow,
                terms.ref,
                _useNonce(payer),
                deadline
            )
        );
        _checkSignature(payer, structHash, signature);
        if (permit.deadline != 0) _tryPermit(terms.token, payer, terms.amount, permit);
        return _create(payer, terms);
    }

    // ------------------------------------------------------------------ lifecycle

    /// @notice Payee states that the work or goods were delivered; the payer's review window starts.
    function markDelivered(uint256 id) external {
        Deal storage d = _deals[id];
        if (d.state != State.Funded) revert WrongState();
        if (msg.sender != d.payee) revert NotAllowed();
        if (block.timestamp > d.deadline) revert TooLate();
        d.state = State.Delivered;
        d.delivered = true;
        d.deadline = uint64(block.timestamp) + d.reviewWindow;
        emit Delivered(id, d.deadline);
    }

    /// @notice Payer accepts: everything goes to the payee (less the fee). Allowed during a dispute too.
    function release(uint256 id) external {
        if (msg.sender != _deals[id].payer) revert NotAllowed();
        _release(id);
    }

    /// @notice Gasless release: anyone may submit the payer's signature.
    function releaseBySig(uint256 id, uint256 deadline, bytes calldata signature) external {
        if (block.timestamp > deadline) revert Expired();
        address payer = _deals[id].payer;
        bytes32 structHash = keccak256(abi.encode(RELEASE_TYPEHASH, id, _useNonce(payer), deadline));
        _checkSignature(payer, structHash, signature);
        _release(id);
    }

    /// @notice After the review window passes without objection, anyone can settle in favour of the payee.
    function claim(uint256 id) external {
        Deal storage d = _deals[id];
        if (d.state != State.Delivered) revert WrongState();
        if (block.timestamp <= d.deadline) revert TooEarly();
        _settle(id, d, d.amount);
    }

    /// @notice Payee gives the money back.
    function refund(uint256 id) external {
        Deal storage d = _deals[id];
        _requireOpen(d);
        if (msg.sender != d.payee) revert NotAllowed();
        _settle(id, d, 0);
    }

    /// @notice Payer takes the money back when nothing was delivered in time.
    function reclaim(uint256 id) external {
        Deal storage d = _deals[id];
        if (d.state != State.Funded) revert WrongState();
        if (msg.sender != d.payer) revert NotAllowed();
        if (block.timestamp <= d.deadline) revert TooEarly();
        _settle(id, d, 0);
    }

    /// @notice Calls in the arbiter before the current deadline passes. After delivery either side may do it;
    ///         before delivery only the payee may, so a payer cannot front-run `markDelivered` with a dispute
    ///         and collect a full refund if the arbiter stays silent. An unhappy payer uses `reclaim`.
    function dispute(uint256 id) external {
        Deal storage d = _deals[id];
        if (d.state != State.Funded && d.state != State.Delivered) revert WrongState();
        if (msg.sender != d.payee && !(msg.sender == d.payer && d.state == State.Delivered)) revert NotAllowed();
        if (block.timestamp > d.deadline) revert TooLate();
        d.state = State.Disputed;
        d.deadline = uint64(block.timestamp) + ARBITRATION_WINDOW;
        emit Disputed(id, msg.sender, d.deadline);
    }

    /// @notice The arbiter splits the deal. `payeeBps` = 10000 pays the payee in full, 0 refunds the payer.
    function resolve(uint256 id, uint16 payeeBps) external {
        Deal storage d = _deals[id];
        if (d.state != State.Disputed) revert WrongState();
        if (msg.sender != d.arbiter) revert NotAllowed();
        if (payeeBps > BPS) revert InvalidAmount();
        _settle(id, d, uint256(d.amount) * payeeBps / BPS);
    }

    /// @notice If the arbiter never acts, money is not locked forever: a dispute about delivered work is
    ///         split in half, one opened before any delivery refunds the payer.
    function expireDispute(uint256 id) external {
        Deal storage d = _deals[id];
        if (d.state != State.Disputed) revert WrongState();
        if (block.timestamp <= d.deadline) revert TooEarly();
        _settle(id, d, d.delivered ? d.amount / 2 : 0);
    }

    // ------------------------------------------------------------------ withdrawing

    /// @notice Send `account` its balance. Callable by anyone (so a relayer can pay the gas); funds only
    ///         ever go to `account` itself.
    function withdraw(address token, address account) external nonReentrant {
        uint256 amount = balanceOf[token][account];
        if (amount == 0) revert NothingToWithdraw();
        balanceOf[token][account] = 0;
        emit Withdrawn(token, account, amount);
        IERC20(token).safeTransfer(account, amount);
    }

    // ------------------------------------------------------------------ administration

    function setToken(address token, bool allowed) external onlyOwner {
        allowedToken[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    function setFee(uint16 feeBps_, address feeRecipient_) external onlyOwner {
        _setFee(feeBps_, feeRecipient_);
    }

    /// @notice Stops new deals only. Existing deals and withdrawals can never be paused.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ------------------------------------------------------------------ views

    function getDeal(uint256 id) external view returns (Deal memory) {
        return _deals[id];
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    // ------------------------------------------------------------------ internal

    function _create(address payer, Terms calldata t) private whenNotPaused returns (uint256 id) {
        if (
            t.payee == address(0) || t.arbiter == address(0) || t.payee == payer || t.arbiter == payer
                || t.arbiter == t.payee || t.payee == address(this)
        ) revert InvalidParties();
        if (t.amount == 0) revert InvalidAmount();
        if (!allowedToken[t.token]) revert TokenNotAllowed();
        if (
            t.deliveryWindow < MIN_DELIVERY_WINDOW || t.deliveryWindow > MAX_DELIVERY_WINDOW
                || t.reviewWindow < MIN_REVIEW_WINDOW || t.reviewWindow > MAX_REVIEW_WINDOW
        ) revert InvalidWindow();
        uint16 fee = feeBps;
        if (fee > t.maxFeeBps) revert FeeTooHigh();

        id = ++dealCount;
        _deals[id] = Deal({
            payer: payer,
            deadline: uint64(block.timestamp) + t.deliveryWindow,
            feeBps: fee,
            state: State.Funded,
            delivered: false,
            payee: t.payee,
            amount: t.amount,
            arbiter: t.arbiter,
            reviewWindow: t.reviewWindow,
            token: t.token
        });
        emit Created(id, payer, t.payee, t.token, t.amount, t.ref);

        // Fee-on-transfer and rebasing tokens would leave the escrow short, so the exact amount is required.
        IERC20 token = IERC20(t.token);
        uint256 before = token.balanceOf(address(this));
        // `payer` is msg.sender, or the signer whose EIP-712 signature createBySig has just verified (see audit I-01).
        // slither-disable-next-line arbitrary-send-erc20
        token.safeTransferFrom(payer, address(this), t.amount);
        if (token.balanceOf(address(this)) - before != t.amount) revert UnsupportedToken();
    }

    function _release(uint256 id) private {
        Deal storage d = _deals[id];
        _requireOpen(d);
        _settle(id, d, d.amount);
    }

    function _requireOpen(Deal storage d) private view {
        if (d.state == State.None || d.state == State.Closed) revert WrongState();
    }

    /// @dev The single place where a deal closes. toPayee + toPayer + fee always equals the deal amount.
    function _settle(uint256 id, Deal storage d, uint256 payeeGross) private {
        d.state = State.Closed;
        address token = d.token;
        uint256 toPayer = d.amount - payeeGross;
        uint256 fee = payeeGross * d.feeBps / BPS; // charged only on what the payee earns
        uint256 toPayee = payeeGross - fee;
        if (toPayee != 0) balanceOf[token][d.payee] += toPayee;
        if (toPayer != 0) balanceOf[token][d.payer] += toPayer;
        if (fee != 0) balanceOf[token][feeRecipient] += fee;
        emit Settled(id, toPayee, toPayer, fee);
    }

    /// @dev A permit can be front-run and consumed by someone else; the allowance is what matters.
    function _tryPermit(address token, address owner_, uint256 amount, PermitData calldata p) private {
        try IERC20Permit(token).permit(owner_, address(this), amount, p.deadline, p.v, p.r, p.s) {} catch {}
    }

    function _checkSignature(address signer, bytes32 structHash, bytes calldata signature) private view {
        if (!SignatureChecker.isValidSignatureNow(signer, _hashTypedDataV4(structHash), signature)) {
            revert BadSignature();
        }
    }

    function _setFee(uint16 feeBps_, address feeRecipient_) private {
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        if (feeRecipient_ == address(0)) revert InvalidParties();
        feeBps = feeBps_;
        feeRecipient = feeRecipient_;
        emit FeeChanged(feeBps_, feeRecipient_);
    }
}

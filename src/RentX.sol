// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface ILoanCredit {
    function creditScore(address user) external view returns (uint256);
}

interface IWotsVerifier {
    // Generic verifier interface (WOTS+ verifier). Implementations may differ;
    // this keeps RentX able to require a PQC proof for actions.
    function verify(bytes32 messageHash, bytes calldata signature, bytes32 publicKeyHash) external view returns (bool);
}

/// @title RentX - Decentralized rental escrow on Arbitrum One
/// @notice OBS-denominated rentals with on-chain AI credit screening (OBS Loan),
///         PQC WOTS+ action verification, and decentralized juror dispute resolution.
/// @dev Lockbox codes are stored on-chain (PUBLIC). Use a disposable/rotating code.
contract RentX {
    // ---------------------------------------------------------------------
    // Constants / wiring (Arbitrum One)
    // ---------------------------------------------------------------------
    IERC20 public constant OBS = IERC20(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c);
    IWotsVerifier public constant WOTS_VERIFIER = IWotsVerifier(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A);
    ILoanCredit public constant LOAN = ILoanCredit(0x546bEE1B2F384a1968f9928c47c13e56457F54Af);

    uint256 public constant BPS = 10_000;
    uint256 public constant MIN_JURORS = 3;
    uint256 public constant MAX_JURORS = 11;
    uint256 public constant DISPUTE_WINDOW = 7 days;
    uint256 public constant VOTE_WINDOW = 3 days;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------
    enum Status { None, Listed, Active, Completed, Disputed, Resolved, Cancelled }

    struct Listing {
        address landlord;
        uint256 rentPerPeriod;     // OBS wei
        uint256 deposit;           // OBS wei
        uint256 periodSeconds;     // e.g. 30 days
        uint256 minCreditScore;    // 0 = no minimum
        bool active;
        string metadataURI;        // off-chain listing details (IPFS/https)
    }

    struct Rental {
        uint256 listingId;
        address landlord;
        address tenant;
        uint256 rentPerPeriod;
        uint256 deposit;
        uint256 startTime;
        uint256 endTime;
        uint256 periodsPaid;
        Status status;
        bool landlordRelease;
        bool tenantRelease;
        bool disputeOpened;
        uint256 disputeDeadline;
    }

    struct Dispute {
        uint256 rentalId;
        address openedBy;
        uint256 openedAt;
        uint256 voteDeadline;
        uint256 votesForTenant;    // release deposit to tenant
        uint256 votesForLandlord;  // release deposit to landlord
        bool resolved;
        address[] jurors;
    }

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------
    uint256 public listingCount;
    uint256 public rentalCount;

    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Rental) public rentals;
    mapping(uint256 => Dispute) public disputes;
    mapping(uint256 => mapping(address => bool)) public isJuror;
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    mapping(uint256 => mapping(address => bool)) public jurorVoteForTenant; // true=tenant, false=landlord

    // Lockbox code is PUBLIC on-chain. Landlord can rotate it.
    mapping(uint256 => string) public lockboxCode; // listingId => code
    mapping(uint256 => bool) public lockboxEnabled;

    // Optional PQC key hash registration per user (for action proofs)
    mapping(address => bytes32) public pqcKeyHash;
    mapping(address => uint256) public pqcNonce;

    // Simple juror pool (decentralized opt-in)
    mapping(address => bool) public jurorActive;
    address[] public jurorPool;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------
    event PqcKeyRegistered(address indexed user, bytes32 keyHash);
    event JurorJoined(address indexed juror);
    event JurorLeft(address indexed juror);

    event ListingCreated(uint256 indexed listingId, address indexed landlord, uint256 rentPerPeriod, uint256 deposit, uint256 minCreditScore);
    event ListingUpdated(uint256 indexed listingId, bool active, uint256 rentPerPeriod, uint256 deposit, uint256 minCreditScore);
    event LockboxSet(uint256 indexed listingId, bool enabled);

    event RentalStarted(uint256 indexed rentalId, uint256 indexed listingId, address indexed tenant, uint256 startTime, uint256 endTime, uint256 deposit);
    event RentPaid(uint256 indexed rentalId, address indexed tenant, uint256 amount, uint256 periodsPaid);
    event ReleaseApproved(uint256 indexed rentalId, address indexed by, bool landlordRelease, bool tenantRelease);
    event DepositReleased(uint256 indexed rentalId, address indexed to, uint256 amount);

    event DisputeOpened(uint256 indexed rentalId, uint256 indexed disputeId, address indexed by, uint256 voteDeadline);
    event JurorAssigned(uint256 indexed rentalId, address indexed juror);
    event JurorVoted(uint256 indexed rentalId, address indexed juror, bool forTenant);
    event DisputeResolved(uint256 indexed rentalId, bool tenantWon, uint256 toTenant, uint256 toLandlord);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------
    error NotLandlord();
    error NotTenant();
    error NotParty();
    error InvalidState();
    error InvalidAmount();
    error CreditScoreTooLow(uint256 score, uint256 required);
    error AlreadySet();
    error NotJuror();
    error AlreadyVoted();
    error DisputeWindowPassed();
    error DisputeWindowActive();
    error VoteNotEnded();
    error TransferFailed();
    error BadJurorCount();
    error NotFound();

    // ---------------------------------------------------------------------
    // PQC helpers
    // ---------------------------------------------------------------------
    function registerPqcKey(bytes32 keyHash) external {
        require(keyHash != bytes32(0), "keyHash=0");
        pqcKeyHash[msg.sender] = keyHash;
        emit PqcKeyRegistered(msg.sender, keyHash);
    }

    /// @notice Optional PQC action check. If user has no pqcKeyHash, this is a no-op.
    /// @dev Message binds action + user + nonce + contract/chain to prevent replay.
    function _verifyPqcAction(address user, string memory action, bytes calldata pqcSignature) internal {
        bytes32 keyHash = pqcKeyHash[user];
        if (keyHash == bytes32(0) || pqcSignature.length == 0) return; // optional
        uint256 nonce = pqcNonce[user]++;
        bytes32 msgHash = keccak256(abi.encodePacked("RentX", action, user, nonce, address(this), block.chainid));
        // If verifier reverts/returns false, action is rejected.
        bool ok = false;
        try WOTS_VERIFIER.verify(msgHash, pqcSignature, keyHash) returns (bool v) { ok = v; } catch { ok = false; }
        require(ok, "PQC verify failed");
    }

    // ---------------------------------------------------------------------
    // Juror pool
    // ---------------------------------------------------------------------
    function joinJurorPool() external {
        if (jurorActive[msg.sender]) revert AlreadySet();
        jurorActive[msg.sender] = true;
        jurorPool.push(msg.sender);
        emit JurorJoined(msg.sender);
    }

    function leaveJurorPool() external {
        if (!jurorActive[msg.sender]) revert NotJuror();
        jurorActive[msg.sender] = false; // lazy leave (kept in array)
        emit JurorLeft(msg.sender);
    }

    function jurorPoolLength() external view returns (uint256) { return jurorPool.length; }

    // ---------------------------------------------------------------------
    // Listings
    // ---------------------------------------------------------------------
    function createListing(
        uint256 rentPerPeriod,
        uint256 deposit,
        uint256 periodSeconds,
        uint256 minCreditScore,
        string calldata metadataURI,
        bool enableLockbox,
        string calldata initialLockboxCode
    ) external returns (uint256 listingId) {
        if (rentPerPeriod == 0 || deposit == 0 || periodSeconds == 0) revert InvalidAmount();
        listingId = ++listingCount;
        listings[listingId] = Listing({
            landlord: msg.sender,
            rentPerPeriod: rentPerPeriod,
            deposit: deposit,
            periodSeconds: periodSeconds,
            minCreditScore: minCreditScore,
            active: true,
            metadataURI: metadataURI
        });
        if (enableLockbox) {
            lockboxEnabled[listingId] = true;
            lockboxCode[listingId] = initialLockboxCode; // PUBLIC on-chain
            emit LockboxSet(listingId, true);
        }
        emit ListingCreated(listingId, msg.sender, rentPerPeriod, deposit, minCreditScore);
    }

    function setListingActive(uint256 listingId, bool active) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        l.active = active;
        emit ListingUpdated(listingId, active, l.rentPerPeriod, l.deposit, l.minCreditScore);
    }

    function updateListingTerms(uint256 listingId, uint256 rentPerPeriod, uint256 deposit, uint256 minCreditScore) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        if (rentPerPeriod == 0 || deposit == 0) revert InvalidAmount();
        l.rentPerPeriod = rentPerPeriod;
        l.deposit = deposit;
        l.minCreditScore = minCreditScore;
        emit ListingUpdated(listingId, l.active, rentPerPeriod, deposit, minCreditScore);
    }

    /// @notice Landlord sets/rotates lockbox code. WARNING: on-chain data is public.
    function setLockboxCode(uint256 listingId, bool enabled, string calldata code) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        lockboxEnabled[listingId] = enabled;
        lockboxCode[listingId] = code;
        emit LockboxSet(listingId, enabled);
    }

    // ---------------------------------------------------------------------
    // Tenant screening (live on-chain AI credit score from OBS Loan)
    // ---------------------------------------------------------------------
    function tenantCreditScore(address tenant) public view returns (uint256) {
        return LOAN.creditScore(tenant);
    }

    function isTenantEligible(uint256 listingId, address tenant) public view returns (bool eligible, uint256 score, uint256 required) {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        score = tenantCreditScore(tenant);
        required = l.minCreditScore;
        eligible = score >= required;
    }

    // ---------------------------------------------------------------------
    // Rentals / escrow
    // ---------------------------------------------------------------------
    function startRental(uint256 listingId, uint256 periods, bytes calldata pqcSignature) external returns (uint256 rentalId) {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (!l.active) revert InvalidState();
        if (periods == 0) revert InvalidAmount();
        if (msg.sender == l.landlord) revert InvalidState();

        uint256 score = tenantCreditScore(msg.sender);
        if (score < l.minCreditScore) revert CreditScoreTooLow(score, l.minCreditScore);

        _verifyPqcAction(msg.sender, "startRental", pqcSignature);

        uint256 totalRent = l.rentPerPeriod * periods;
        uint256 total = totalRent + l.deposit;

        rentalId = ++rentalCount;
        rentals[rentalId] = Rental({
            listingId: listingId,
            landlord: l.landlord,
            tenant: msg.sender,
            rentPerPeriod: l.rentPerPeriod,
            deposit: l.deposit,
            startTime: block.timestamp,
            endTime: block.timestamp + (l.periodSeconds * periods),
            periodsPaid: periods,
            status: Status.Active,
            landlordRelease: false,
            tenantRelease: false,
            disputeOpened: false,
            disputeDeadline: block.timestamp + (l.periodSeconds * periods) + DISPUTE_WINDOW
        });

        _pullOBS(msg.sender, total);
        emit RentalStarted(rentalId, listingId, msg.sender, block.timestamp, rentals[rentalId].endTime, l.deposit);
        emit RentPaid(rentalId, msg.sender, totalRent, periods);
    }

    function payRent(uint256 rentalId, uint256 periods, bytes calldata pqcSignature) external {
        Rental storage r = rentals[rentalId];
        if (r.status != Status.Active) revert InvalidState();
        if (msg.sender != r.tenant) revert NotTenant();
        if (periods == 0) revert InvalidAmount();
        _verifyPqcAction(msg.sender, "payRent", pqcSignature);
        uint256 amount = r.rentPerPeriod * periods;
        r.periodsPaid += periods;
        r.endTime += (listings[r.listingId].periodSeconds * periods);
        r.disputeDeadline = r.endTime + DISPUTE_WINDOW;
        _pullOBS(msg.sender, amount);
        _pushOBS(r.landlord, amount);
        emit RentPaid(rentalId, msg.sender, amount, r.periodsPaid);
    }

    /// @notice Either party can approve deposit release. If both approve and no dispute, deposit returns to tenant.
    function approveDepositRelease(uint256 rentalId, bytes calldata pqcSignature) public {
        Rental storage r = rentals[rentalId];
        if (r.status != Status.Active && r.status != Status.Completed) revert InvalidState();
        if (r.disputeOpened) revert InvalidState();
        if (msg.sender != r.landlord && msg.sender != r.tenant) revert NotParty();

        _verifyPqcAction(msg.sender, "approveDepositRelease", pqcSignature);

        if (msg.sender == r.landlord) r.landlordRelease = true;
        if (msg.sender == r.tenant) r.tenantRelease = true;
        emit ReleaseApproved(rentalId, msg.sender, r.landlordRelease, r.tenantRelease);

        // No dispute: both can release deposit to tenant.
        if (r.landlordRelease && r.tenantRelease) {
            r.status = Status.Resolved;
            _pushOBS(r.tenant, r.deposit);
            emit DepositReleased(rentalId, r.tenant, r.deposit);
        }
    }

    /// @notice Landlord can release deposit to tenant unilaterally (no dispute).
    function landlordReleaseDeposit(uint256 rentalId, bytes calldata pqcSignature) external {
        Rental storage r = rentals[rentalId];
        if (r.status != Status.Active && r.status != Status.Completed) revert InvalidState();
        if (r.disputeOpened) revert InvalidState();
        if (msg.sender != r.landlord) revert NotLandlord();
        _verifyPqcAction(msg.sender, "landlordReleaseDeposit", pqcSignature);
        r.landlordRelease = true;
        r.tenantRelease = true;
        r.status = Status.Resolved;
        _pushOBS(r.tenant, r.deposit);
        emit ReleaseApproved(rentalId, msg.sender, true, true);
        emit DepositReleased(rentalId, r.tenant, r.deposit);
    }

    /// @notice Tenant can confirm release (same as approve) - no jurors when no dispute.
    function tenantConfirmRelease(uint256 rentalId, bytes calldata pqcSignature) external {
        approveDepositRelease(rentalId, pqcSignature);
    }

    // ---------------------------------------------------------------------
    // Disputes / decentralized jurors
    // ---------------------------------------------------------------------
    function openDispute(uint256 rentalId, bytes calldata pqcSignature) external {
        Rental storage r = rentals[rentalId];
        if (r.status != Status.Active && r.status != Status.Completed) revert InvalidState();
        if (msg.sender != r.landlord && msg.sender != r.tenant) revert NotParty();
        if (r.disputeOpened) revert InvalidState();
        if (block.timestamp > r.disputeDeadline) revert DisputeWindowPassed();
        _verifyPqcAction(msg.sender, "openDispute", pqcSignature);

        r.disputeOpened = true;
        r.status = Status.Disputed;

        Dispute storage d = disputes[rentalId];
        d.rentalId = rentalId;
        d.openedBy = msg.sender;
        d.openedAt = block.timestamp;
        d.voteDeadline = block.timestamp + VOTE_WINDOW;
        d.resolved = false;

        emit DisputeOpened(rentalId, rentalId, msg.sender, d.voteDeadline);
    }

    /// @notice Active juror self-assigns to a dispute (decentralized, opt-in).
    function joinDisputeAsJuror(uint256 rentalId) external {
        Rental storage r = rentals[rentalId];
        Dispute storage d = disputes[rentalId];
        if (r.status != Status.Disputed) revert InvalidState();
        if (!jurorActive[msg.sender]) revert NotJuror();
        if (msg.sender == r.landlord || msg.sender == r.tenant) revert NotJuror();
        if (isJuror[rentalId][msg.sender]) revert AlreadySet();
        if (block.timestamp > d.voteDeadline) revert InvalidState();
        if (d.jurors.length >= MAX_JURORS) revert BadJurorCount();

        isJuror[rentalId][msg.sender] = true;
        d.jurors.push(msg.sender);
        emit JurorAssigned(rentalId, msg.sender);
    }

    /// @notice Juror votes: forTenant=true => return deposit to tenant; false => award to landlord.
    function voteOnDispute(uint256 rentalId, bool forTenant, bytes calldata pqcSignature) external {
        Rental storage r = rentals[rentalId];
        Dispute storage d = disputes[rentalId];
        if (r.status != Status.Disputed) revert InvalidState();
        if (!isJuror[rentalId][msg.sender]) revert NotJuror();
        if (hasVoted[rentalId][msg.sender]) revert AlreadyVoted();
        if (block.timestamp > d.voteDeadline) revert InvalidState();
        _verifyPqcAction(msg.sender, "voteOnDispute", pqcSignature);

        hasVoted[rentalId][msg.sender] = true;
        jurorVoteForTenant[rentalId][msg.sender] = forTenant;
        if (forTenant) d.votesForTenant += 1;
        else d.votesForLandlord += 1;
        emit JurorVoted(rentalId, msg.sender, forTenant);
    }

    /// @notice Finalize dispute after vote deadline. Majority wins. Tie splits deposit.
    function resolveDispute(uint256 rentalId) external {
        Rental storage r = rentals[rentalId];
        Dispute storage d = disputes[rentalId];
        if (r.status != Status.Disputed) revert InvalidState();
        if (d.resolved) revert InvalidState();
        if (block.timestamp <= d.voteDeadline) revert VoteNotEnded();
        if (d.jurors.length < MIN_JURORS) revert BadJurorCount();

        d.resolved = true;
        r.status = Status.Resolved;

        uint256 deposit = r.deposit;
        uint256 toTenant;
        uint256 toLandlord;
        bool tenantWon = false;

        if (d.votesForTenant > d.votesForLandlord) {
            tenantWon = true;
            toTenant = deposit;
        } else if (d.votesForLandlord > d.votesForTenant) {
            toLandlord = deposit;
        } else {
            // tie: split
            toTenant = deposit / 2;
            toLandlord = deposit - toTenant;
        }

        if (toTenant > 0) _pushOBS(r.tenant, toTenant);
        if (toLandlord > 0) _pushOBS(r.landlord, toLandlord);

        emit DisputeResolved(rentalId, tenantWon, toTenant, toLandlord);
    }

    function getDisputeJurors(uint256 rentalId) external view returns (address[] memory) {
        return disputes[rentalId].jurors;
    }

    // ---------------------------------------------------------------------
    // Token helpers
    // ---------------------------------------------------------------------
    function _pullOBS(address from, uint256 amount) internal {
        bool ok = OBS.transferFrom(from, address(this), amount);
        if (!ok) revert TransferFailed();
    }

    function _pushOBS(address to, uint256 amount) internal {
        bool ok = OBS.transfer(to, amount);
        if (!ok) revert TransferFailed();
    }
}

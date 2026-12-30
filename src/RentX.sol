// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./ObscuraPQC.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface ILoanCredit {
    function creditScore(address user) external view returns (uint256);
}

interface IWotsVerifier {
    function verify(bytes32 messageHash, bytes calldata signature, bytes32 publicKeyHash) external view returns (bool);
}

/// @title RentX - Decentralized rental escrow on Arbitrum One
/// @notice OBS-denominated rentals with on-chain AI credit screening (OBS Loan),
///         PQC WOTS+ action verification, and decentralized juror dispute resolution.
/// @dev Lockbox codes are stored on-chain (PUBLIC). Use a disposable/rotating code.
contract RentX {
    uint256 private _locked = 1;
    modifier nonReentrant() {
        require(_locked == 1, "REENTRANCY");
        _locked = 2;
        _;
        _locked = 1;
    }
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
    uint256 public constant MONTH_SECONDS = 30 days; // month-to-month only
    uint256 public constant FEE_BPS = 200; // 2% monthly rent fee
    uint256 public constant JUROR_REWARD_PER_VOTE = 1e18; // 1 OBS per juror vote (from fee pool)
    uint256 public constant MIN_JUROR_STAKE = 100e18; // 100 OBS minimum to stake/be juror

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
        string country;            // "US" only
        string stateCode;          // e.g. "CA"
        string city;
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

    struct Evidence {
        address submitter;
        string ipfsCid;
        uint256 timestamp;
    }

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------
    uint256 public listingCount;
    uint256 public rentalCount;

    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Rental) public rentals;
    mapping(uint256 => Dispute) public disputes;
    mapping(uint256 => string[]) private _listingPhotos; // listingId => IPFS CIDs
    mapping(uint256 => mapping(address => bool)) public isJuror;
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    mapping(uint256 => mapping(address => bool)) public jurorVoteForTenant; // true=tenant, false=landlord
    mapping(uint256 => Evidence[]) private _evidence; // rentalId => evidence

    // Lockbox code is PUBLIC on-chain. Landlord can rotate it.
    mapping(uint256 => string) public lockboxCode; // listingId => code
    mapping(uint256 => bool) public lockboxEnabled;

    // Optional PQC key hash registration per user (for action proofs)
    mapping(address => bytes32) public pqcKeyHash;
    mapping(address => uint256) public pqcNonce;

    // Simple juror pool (decentralized opt-in)
    mapping(address => bool) public jurorActive;
    address[] public jurorPool;

    // Staking (OBS) to qualify as juror and back the juror pot
    uint256 public totalStaked;
    mapping(address => uint256) public stakedBalance;
    uint256 public jurorRewardPool; // OBS available for juror rewards (2% rent fees)
    uint256 public totalFeesCollected;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------
    event PqcKeyRegistered(address indexed user, bytes32 keyHash);
    event JurorJoined(address indexed juror);
    event JurorLeft(address indexed juror);

    event ListingCreated(uint256 indexed listingId, address indexed landlord, uint256 rentPerPeriod, uint256 deposit, uint256 minCreditScore);
    event ListingUpdated(uint256 indexed listingId, bool active, uint256 rentPerPeriod, uint256 deposit, uint256 minCreditScore);
    event LockboxSet(uint256 indexed listingId, bool enabled);
    event ListingPhotoAdded(uint256 indexed listingId, string ipfsCid);

    event RentalStarted(uint256 indexed rentalId, uint256 indexed listingId, address indexed tenant, uint256 startTime, uint256 endTime, uint256 deposit);
    event RentPaid(uint256 indexed rentalId, address indexed tenant, uint256 amount, uint256 periodsPaid);
    event ReleaseApproved(uint256 indexed rentalId, address indexed by, bool landlordRelease, bool tenantRelease);
    event DepositReleased(uint256 indexed rentalId, address indexed to, uint256 amount);

    event DisputeOpened(uint256 indexed rentalId, uint256 indexed disputeId, address indexed by, uint256 voteDeadline);
    event JurorAssigned(uint256 indexed rentalId, address indexed juror);
    event JurorVoted(uint256 indexed rentalId, address indexed juror, bool forTenant);
    event DisputeResolved(uint256 indexed rentalId, bool tenantWon, uint256 toTenant, uint256 toLandlord);
    event EvidenceSubmitted(uint256 indexed rentalId, address indexed submitter, string ipfsCid);
    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount);
    event FeeCollected(uint256 indexed rentalId, uint256 amount, uint256 jurorPoolAmount, uint256 stakerAmount);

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
        pqcKeyHash[msg.sender] = keyHash; // bytes32(0) clears key
        emit PqcKeyRegistered(msg.sender, keyHash);
    }

    /// @notice Optional PQC action check. If user has no pqcKeyHash, this is a no-op.
    /// @dev Message binds action + user + nonce + contract/chain to prevent replay.
    ///      Supports: generic verifier verify(bytes32,bytes,bytes32)->bool,
    ///      deployed Pqchots selector 0x524575e3 status-code verifier, and native ObscuraPQC.
    function _verifyPqcAction(address user, string memory action, bytes calldata pqcSignature) internal {
        bytes32 keyHash = pqcKeyHash[user];
        if (keyHash == bytes32(0) || pqcSignature.length == 0) return; // optional
        uint256 nonce = pqcNonce[user]++;
        bytes32 msgHash = keccak256(abi.encodePacked("RentX", action, user, nonce, address(this), block.chainid));
        bool ok = _verifyPqcSig(msgHash, pqcSignature, keyHash);
        require(ok, "PQC verify failed");
    }

    function _verifyPqcSig(bytes32 msgHash, bytes calldata pqcSignature, bytes32 keyHash) internal view returns (bool) {
        // 1) Native ObscuraPQC: abi.encode(bytes32[67] sig, bytes32 seed)
        if (pqcSignature.length == 67 * 32 + 32) {
            (bytes32[67] memory sig, bytes32 seed) = abi.decode(pqcSignature, (bytes32[67], bytes32));
            if (ObscuraPQC.verify(msgHash, sig, seed, keyHash)) return true;
        }
        // 2) Native ObscuraPQC: abi.encode(bytes32[67] sig) with deterministic seed bound to keyHash
        if (pqcSignature.length == 67 * 32) {
            bytes32[67] memory sig = abi.decode(pqcSignature, (bytes32[67]));
            bytes32 seed = keccak256(abi.encodePacked("RentX-seed", keyHash));
            if (ObscuraPQC.verify(msgHash, sig, seed, keyHash)) return true;
        }

        // 3) Generic external verifier: verify(bytes32,bytes,bytes32)->bool
        (bool ok, bytes memory ret) = address(WOTS_VERIFIER).staticcall(
            abi.encodeWithSignature("verify(bytes32,bytes,bytes32)", msgHash, pqcSignature, keyHash)
        );
        if (ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 1) return true;

        // 4) Deployed Pqchots-style verifier 0x524575e3(uint256[],uint256,uint256[]) -> status code (0=OK)
        // pqcSignature = abi.encode(uint256[] sigArr, uint256[] pkArr)
        try this._decodeAndVerifyPqchots(msgHash, pqcSignature, keyHash) returns (bool v2) {
            if (v2) return true;
        } catch {}

        return false;
    }

    /// @dev External self-call helper to safely attempt decode+verify.
    function _decodeAndVerifyPqchots(bytes32 msgHash, bytes calldata pqcSignature, bytes32 keyHash) external view returns (bool) {
        require(msg.sender == address(this), "self");
        // Try (uint256[],uint256[])
        try this.__decodeUintArrays(pqcSignature) returns (uint256[] memory sigArr, uint256[] memory pkArr) {
            bytes memory pkBytes = _uint256ArrayToBytes(pkArr);
            if (keccak256(pkBytes) == keyHash || keccak256(abi.encodePacked(pkArr)) == keyHash || keccak256(abi.encode(pkArr)) == keyHash) {
                if (_callPqchots(sigArr, msgHash, pkArr)) return true;
                if (_callPqchots(pkArr, msgHash, sigArr)) return true;
            }
        } catch {}
        // Try (bytes,bytes)
        try this.__decodeBytes2(pqcSignature) returns (bytes memory sigB, bytes memory pkB) {
            if (pkB.length > 0 && (keccak256(pkB) == keyHash || keccak256(abi.encode(pkB)) == keyHash)) {
                (bool s1, bytes memory r1) = address(WOTS_VERIFIER).staticcall(abi.encodeWithSelector(bytes4(0x524575e3), sigB, msgHash, pkB));
                if (_isOkStatus(s1, r1)) return true;
                (s1, r1) = address(WOTS_VERIFIER).staticcall(abi.encodeWithSelector(bytes4(0x524575e3), pkB, msgHash, sigB));
                if (_isOkStatus(s1, r1)) return true;
            }
        } catch {}
        return false;
    }

    function __decodeUintArrays(bytes calldata data) external pure returns (uint256[] memory a, uint256[] memory b) {
        (a,b) = abi.decode(data, (uint256[], uint256[]));
    }
    function __decodeBytes2(bytes calldata data) external pure returns (bytes memory a, bytes memory b) {
        (a,b) = abi.decode(data, (bytes, bytes));
    }

    function _callPqchots(uint256[] memory a, bytes32 msgHash, uint256[] memory b) internal view returns (bool) {
        (bool success, bytes memory ret) = address(WOTS_VERIFIER).staticcall(
            abi.encodeWithSelector(bytes4(0x524575e3), a, uint256(msgHash), b)
        );
        return _isOkStatus(success, ret);
    }

    function _isOkStatus(bool ok, bytes memory ret) internal pure returns (bool) {
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 0;
    }

    function _uint256ArrayToBytes(uint256[] memory arr) internal pure returns (bytes memory out) {
        out = new bytes(arr.length * 32);
        for (uint256 i = 0; i < arr.length; i++) {
            uint256 v = arr[i];
            assembly ("memory-safe") {
                mstore(add(add(out, 0x20), mul(i, 0x20)), v)
            }
        }
    }

    // ---------------------------------------------------------------------
    // Juror pool
    // ---------------------------------------------------------------------
    function joinJurorPool() external {
        if (stakedBalance[msg.sender] < MIN_JUROR_STAKE) revert NotJuror(); // must stake >=100 OBS to be a juror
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
    // Staking / fees / juror rewards
    // ---------------------------------------------------------------------
    /// @notice Variable APR proxy (bps): total fees collected per total staked. Not time-windowed.
    function stakingAprBps() external view returns (uint256) {
        if (totalStaked == 0) return 0;
        return (totalFeesCollected * BPS) / totalStaked;
    }

    function stakeOBS(uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();
        if (stakedBalance[msg.sender] == 0 && amount < MIN_JUROR_STAKE) revert InvalidAmount(); // min 100 OBS first stake
        _pullOBS(msg.sender, amount);
        stakedBalance[msg.sender] += amount;
        totalStaked += amount;
        // auto-activate as juror when staked enough
        if (!jurorActive[msg.sender] && stakedBalance[msg.sender] >= MIN_JUROR_STAKE) {
            jurorActive[msg.sender] = true;
            jurorPool.push(msg.sender);
            emit JurorJoined(msg.sender);
        }
        emit Staked(msg.sender, amount);
    }

    function unstakeOBS(uint256 amount) external nonReentrant {
        if (amount == 0 || amount > stakedBalance[msg.sender]) revert InvalidAmount();
        stakedBalance[msg.sender] -= amount;
        totalStaked -= amount;
        // if below minimum, deactivate juror status (cannot join/vote disputes)
        if (stakedBalance[msg.sender] < MIN_JUROR_STAKE && jurorActive[msg.sender]) {
            jurorActive[msg.sender] = false;
            emit JurorLeft(msg.sender);
        }
        _pushOBS(msg.sender, amount);
        emit Unstaked(msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Listings
    // ---------------------------------------------------------------------
    function createListing(
        uint256 rentPerPeriod,
        uint256 deposit,
        uint256 minCreditScore,
        string calldata metadataURI,
        string[] calldata photoCids,
        string calldata stateCode,
        string calldata city,
        bool enableLockbox,
        string calldata initialLockboxCode
    ) external returns (uint256 listingId) {
        if (rentPerPeriod == 0 || deposit == 0) revert InvalidAmount();
        _validateUSLocation(stateCode, city);
        listingId = ++listingCount;
        listings[listingId] = Listing({
            landlord: msg.sender,
            rentPerPeriod: rentPerPeriod,
            deposit: deposit,
            periodSeconds: MONTH_SECONDS, // month-to-month only
            minCreditScore: minCreditScore,
            active: true,
            metadataURI: metadataURI,
            country: "US",
            stateCode: stateCode,
            city: city
        });
        for (uint256 i = 0; i < photoCids.length; i++) {
            if (bytes(photoCids[i]).length == 0 || bytes(photoCids[i]).length > 128) revert InvalidAmount();
            _listingPhotos[listingId].push(photoCids[i]);
            emit ListingPhotoAdded(listingId, photoCids[i]);
        }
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
        l.periodSeconds = MONTH_SECONDS; // month-to-month only
        emit ListingUpdated(listingId, l.active, rentPerPeriod, deposit, minCreditScore);
    }

    /// @notice Landlord sets monthly rent amount in OBS (month-to-month).
    function setMonthlyRentOBS(uint256 listingId, uint256 rentPerPeriodObs) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        if (rentPerPeriodObs == 0) revert InvalidAmount();
        l.rentPerPeriod = rentPerPeriodObs;
        l.periodSeconds = MONTH_SECONDS;
        emit ListingUpdated(listingId, l.active, rentPerPeriodObs, l.deposit, l.minCreditScore);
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

    /// @notice Landlord adds IPFS CID photo for a property listing (live on-chain).
    function addListingPhoto(uint256 listingId, string calldata ipfsCid) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        if (bytes(ipfsCid).length == 0 || bytes(ipfsCid).length > 128) revert InvalidAmount();
        _listingPhotos[listingId].push(ipfsCid);
        emit ListingPhotoAdded(listingId, ipfsCid);
    }

    /// @notice Landlord updates listing location (USA only).
    function setListingLocation(uint256 listingId, string calldata stateCode, string calldata city) external {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (msg.sender != l.landlord) revert NotLandlord();
        _validateUSLocation(stateCode, city);
        l.country = "US";
        l.stateCode = stateCode;
        l.city = city;
    }

    function _validateUSLocation(string calldata stateCode, string calldata city) internal pure {
        bytes memory s = bytes(stateCode);
        bytes memory c = bytes(city);
        if (s.length != 2) revert InvalidAmount();
        if (c.length == 0 || c.length > 64) revert InvalidAmount();
        // uppercase A-Z check
        for (uint256 i=0;i<2;i++){
            bytes1 ch = s[i];
            if (ch < 0x41 || ch > 0x5A) revert InvalidAmount();
        }
        // basic printable check for city (letters, space, hyphen, period, apostrophe)
        for (uint256 i=0;i<c.length;i++){
            bytes1 ch = c[i];
            bool ok = (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A) || (ch >= 0x30 && ch <= 0x39) || ch == 0x20 || ch == 0x2D || ch == 0x2E || ch == 0x27;
            if (!ok) revert InvalidAmount();
        }
    }

    function listingPhotoCount(uint256 listingId) external view returns (uint256) {
        return _listingPhotos[listingId].length;
    }

    function getListingPhoto(uint256 listingId, uint256 index) external view returns (string memory) {
        return _listingPhotos[listingId][index];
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
    function startRental(uint256 listingId, uint256 periods, bytes calldata pqcSignature) external nonReentrant returns (uint256 rentalId) {
        Listing storage l = listings[listingId];
        if (l.landlord == address(0)) revert NotFound();
        if (!l.active) revert InvalidState();
        if (periods == 0) revert InvalidAmount();
        if (msg.sender == l.landlord) revert InvalidState();

        uint256 score = tenantCreditScore(msg.sender);
        if (score < l.minCreditScore) revert CreditScoreTooLow(score, l.minCreditScore);

        _verifyPqcAction(msg.sender, "startRental", pqcSignature);

        uint256 totalRent = l.rentPerPeriod * periods;
        uint256 fee = (totalRent * FEE_BPS) / BPS; // 2% platform fee
        uint256 total = totalRent + l.deposit + fee;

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
        // 2% fee goes to juror pot for stakers (staker-jurors)
        totalFeesCollected += fee;
        jurorRewardPool += fee;
        _pushOBS(l.landlord, totalRent);
        emit RentalStarted(rentalId, listingId, msg.sender, block.timestamp, rentals[rentalId].endTime, l.deposit);
        emit RentPaid(rentalId, msg.sender, totalRent, periods);
        emit FeeCollected(rentalId, fee, fee, 0);
    }

    function payRent(uint256 rentalId, uint256 periods, bytes calldata pqcSignature) external nonReentrant {
        Rental storage r = rentals[rentalId];
        if (r.status != Status.Active) revert InvalidState();
        if (msg.sender != r.tenant) revert NotTenant();
        if (periods == 0) revert InvalidAmount();
        _verifyPqcAction(msg.sender, "payRent", pqcSignature);
        uint256 amount = r.rentPerPeriod * periods;
        uint256 fee = (amount * FEE_BPS) / BPS;
        r.periodsPaid += periods;
        r.endTime += (listings[r.listingId].periodSeconds * periods);
        r.disputeDeadline = r.endTime + DISPUTE_WINDOW;
        _pullOBS(msg.sender, amount + fee);
        // 2% fee goes to juror pot for stakers (staker-jurors)
        totalFeesCollected += fee;
        jurorRewardPool += fee;
        _pushOBS(r.landlord, amount);
        emit RentPaid(rentalId, msg.sender, amount, r.periodsPaid);
        emit FeeCollected(rentalId, fee, fee, 0);
    }

    /// @notice Either party can approve deposit release. If both approve and no dispute, deposit returns to tenant.
    function approveDepositRelease(uint256 rentalId, bytes calldata pqcSignature) public nonReentrant {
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
    function landlordReleaseDeposit(uint256 rentalId, bytes calldata pqcSignature) external nonReentrant {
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
    function openDispute(uint256 rentalId, bytes calldata pqcSignature) external nonReentrant {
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
        if (stakedBalance[msg.sender] < MIN_JUROR_STAKE) revert NotJuror(); // only >=100 OBS stakers can be jurors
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
        if (stakedBalance[msg.sender] < MIN_JUROR_STAKE) revert NotJuror(); // only >=100 OBS stakers can vote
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
    /// If not enough jurors/votes, default is tenant refund (prevents landlord inaction deadlock).
    function resolveDispute(uint256 rentalId) external nonReentrant {
        Rental storage r = rentals[rentalId];
        Dispute storage d = disputes[rentalId];
        if (r.status != Status.Disputed) revert InvalidState();
        if (d.resolved) revert InvalidState();
        if (block.timestamp <= d.voteDeadline) revert VoteNotEnded();

        d.resolved = true;
        r.status = Status.Resolved;

        uint256 deposit = r.deposit;
        uint256 toTenant;
        uint256 toLandlord;
        bool tenantWon = false;
        uint256 voterCount = d.votesForTenant + d.votesForLandlord;

        if (d.jurors.length < MIN_JURORS || voterCount == 0) {
            // No quorum / no votes: default refund tenant to avoid stuck funds.
            tenantWon = true;
            toTenant = deposit;
        } else if (d.votesForTenant > d.votesForLandlord) {
            tenantWon = true;
            toTenant = deposit;
        } else if (d.votesForLandlord > d.votesForTenant) {
            toLandlord = deposit;
        } else {
            // tie: split
            toTenant = deposit / 2;
            toLandlord = deposit - toTenant;
        }

        // pay jurors who voted (fixed 1 OBS per vote, capped by pool)
        if (voterCount > 0 && jurorRewardPool > 0) {
            uint256 rewardPerJuror = JUROR_REWARD_PER_VOTE;
            uint256 maxPerJuror = jurorRewardPool / voterCount;
            if (rewardPerJuror > maxPerJuror) rewardPerJuror = maxPerJuror;
            if (rewardPerJuror > 0) {
                for (uint256 i = 0; i < d.jurors.length; i++) {
                    address j = d.jurors[i];
                    if (hasVoted[rentalId][j] && jurorRewardPool >= rewardPerJuror) {
                        jurorRewardPool -= rewardPerJuror;
                        _pushOBS(j, rewardPerJuror);
                    }
                }
            }
        }

        if (toTenant > 0) _pushOBS(r.tenant, toTenant);
        if (toLandlord > 0) _pushOBS(r.landlord, toLandlord);

        emit DisputeResolved(rentalId, tenantWon, toTenant, toLandlord);
    }

    /// @notice Tenant can claim deposit after dispute window if no dispute was opened.
    function claimDepositAfterTimeout(uint256 rentalId) external nonReentrant {
        Rental storage r = rentals[rentalId];
        if (msg.sender != r.tenant) revert NotTenant();
        if (r.status != Status.Active && r.status != Status.Completed) revert InvalidState();
        if (r.disputeOpened) revert InvalidState();
        if (block.timestamp <= r.disputeDeadline) revert DisputeWindowActive();
        r.status = Status.Resolved;
        r.tenantRelease = true;
        _pushOBS(r.tenant, r.deposit);
        emit DepositReleased(rentalId, r.tenant, r.deposit);
    }

    function getDisputeJurors(uint256 rentalId) external view returns (address[] memory) {
        return disputes[rentalId].jurors;
    }

    /// @notice Tenant or landlord submits IPFS CID evidence (photos/docs) for a dispute.
    function submitEvidence(uint256 rentalId, string calldata ipfsCid) external {
        Rental storage r = rentals[rentalId];
        if (r.listingId == 0) revert NotFound();
        if (msg.sender != r.landlord && msg.sender != r.tenant) revert NotParty();
        if (bytes(ipfsCid).length == 0 || bytes(ipfsCid).length > 128) revert InvalidAmount();
        _evidence[rentalId].push(Evidence({ submitter: msg.sender, ipfsCid: ipfsCid, timestamp: block.timestamp }));
        emit EvidenceSubmitted(rentalId, msg.sender, ipfsCid);
    }

    function evidenceCount(uint256 rentalId) external view returns (uint256) {
        return _evidence[rentalId].length;
    }

    function getEvidence(uint256 rentalId, uint256 index) external view returns (address submitter, string memory ipfsCid, uint256 timestamp) {
        Evidence storage e = _evidence[rentalId][index];
        return (e.submitter, e.ipfsCid, e.timestamp);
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

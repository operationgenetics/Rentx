// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/RentX.sol";

contract MockOBS is IERC20 {
    string public name = "OBS";
    string public symbol = "OBS";
    uint8 public decimals = 18;
    mapping(address=>uint256) public override balanceOf;
    mapping(address=>mapping(address=>uint256)) public allowance;
    function mint(address to, uint256 amt) external { balanceOf[to]+=amt; }
    function approve(address spender, uint256 amt) external returns(bool){ allowance[msg.sender][spender]=amt; return true; }
    function transfer(address to, uint256 amt) external override returns(bool){ require(balanceOf[msg.sender]>=amt,"bal"); balanceOf[msg.sender]-=amt; balanceOf[to]+=amt; return true; }
    function transferFrom(address from,address to,uint256 amt) external override returns(bool){ require(balanceOf[from]>=amt,"bal"); uint256 a=allowance[from][msg.sender]; require(a>=amt,"allow"); allowance[from][msg.sender]=a-amt; balanceOf[from]-=amt; balanceOf[to]+=amt; return true; }
}

contract MockLoan is ILoanCredit {
    mapping(address=>uint256) public scores;
    function setScore(address u,uint256 s) external { scores[u]=s; }
    function creditScore(address user) external view override returns(uint256){ return scores[user]; }
}

contract MockWots is IWotsVerifier {
    bool public ok = true;
    function setOk(bool v) external { ok = v; }
    function verify(bytes32, bytes calldata, bytes32) external view override returns (bool) { return ok; }
}

contract RentXTest is Test {
    RentX rx;
    MockOBS obs;
    MockLoan loan;
    MockWots wots;

    address landlord = address(0xA11CE);
    address tenant = address(0xB0B);
    address juror1 = address(0xB1);
    address juror2 = address(0xB2);
    address juror3 = address(0xB3);

    function setUp() public {
        obs = new MockOBS();
        loan = new MockLoan();
        wots = new MockWots();
        // Deploy RentX at a fresh address but it has hardcoded addresses; so we etch mocks at those addresses.
        vm.etch(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c, address(obs).code);
        vm.etch(0x546bEE1B2F384a1968f9928c47c13e56457F54Af, address(loan).code);
        vm.etch(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A, address(wots).code);
        // set storage via calls on etched addresses using their own logic? easier: use vm.store / or just interact through constants.
        // But constants point to addresses; the code at those addresses is ours. Storage lives at those addresses.
        // We'll use the mock instances by calling through the address cast.
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(tenant, 1_000_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(juror1, 1_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(juror2, 1_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(juror3, 1_000e18);
        MockLoan(0x546bEE1B2F384a1968f9928c47c13e56457F54Af).setScore(tenant, 700);

        rx = new RentX();

        vm.prank(tenant); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(juror1); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(juror2); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(juror3); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
    }

    function _createListing() internal returns(uint256) {
        string[] memory photos = new string[](1);
        photos[0] = "ipfs://photo1";
        vm.prank(landlord);
        return rx.createListing(100e18, 200e18, 500, "ipfs://meta", photos, "CA", "Los Angeles", true, "1234");
    }

    function test_createListing_monthToMonth() public {
        uint256 id = _createListing();
        (address ll,uint256 rent,uint256 dep,uint256 period,uint256 minScore,bool active,,,,) = rx.listings(id);
        assertEq(ll, landlord);
        assertEq(rent, 100e18);
        assertEq(dep, 200e18);
        assertEq(period, 30 days);
        assertEq(minScore, 500);
        assertTrue(active);
        assertEq(rx.listingPhotoCount(id), 1);
    }

    function test_startRental_collectsFeeAndDeposit() public {
        uint256 id = _createListing();
        vm.prank(tenant);
        uint256 rid = rx.startRental(id, 1, "");
        (,,address t,,uint256 deposit,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(t, tenant);
        assertEq(uint(status), uint(RentX.Status.Active));
        // rent 100 + deposit 200 + fee 2 = 302 pulled from tenant
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(tenant), 1_000_000e18 - 302e18);
        // landlord got rent
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(landlord), 100e18);
        // fee in juror pot
        assertEq(rx.jurorRewardPool(), 2e18);
    }

    function test_releaseNoDispute() public {
        uint256 id = _createListing();
        vm.prank(tenant); uint256 rid = rx.startRental(id, 1, "");
        vm.prank(landlord); rx.approveDepositRelease(rid, "");
        vm.prank(tenant); rx.approveDepositRelease(rid, "");
        (,,,,,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(uint(status), uint(RentX.Status.Resolved));
        // tenant got deposit back
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(tenant), 1_000_000e18 - 302e18 + 200e18);
    }

    function test_dispute_jurorsVoteTenantWins() public {
        uint256 id = _createListing();
        vm.prank(tenant); uint256 rid = rx.startRental(id, 1, "");
        // stake jurors
        vm.prank(juror1); rx.stakeOBS(100e18);
        vm.prank(juror2); rx.stakeOBS(100e18);
        vm.prank(juror3); rx.stakeOBS(100e18);
        // dispute
        vm.prank(tenant); rx.openDispute(rid, "");
        vm.prank(juror1); rx.joinDisputeAsJuror(rid);
        vm.prank(juror2); rx.joinDisputeAsJuror(rid);
        vm.prank(juror3); rx.joinDisputeAsJuror(rid);
        vm.prank(juror1); rx.voteOnDispute(rid, true, "");
        vm.prank(juror2); rx.voteOnDispute(rid, true, "");
        vm.prank(juror3); rx.voteOnDispute(rid, false, "");
        vm.warp(block.timestamp + 3 days + 1);
        vm.prank(tenant); rx.resolveDispute(rid);
        (,,,,,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(uint(status), uint(RentX.Status.Resolved));
        // tenant got deposit back
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(tenant), 1_000_000e18 - 302e18 + 200e18);
        // jurors got paid from pot (pot was 2 OBS fee, 3 voters => 0.666.. each)
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(juror1), 900666666666666666666); // 1000-100+0.666...
    }

    function test_claimAfterTimeout_noDispute() public {
        uint256 id = _createListing();
        vm.prank(tenant); uint256 rid = rx.startRental(id, 1, "");
        // after end + dispute window
        vm.warp(block.timestamp + 30 days + 7 days + 1);
        vm.prank(tenant); rx.claimDepositAfterTimeout(rid);
        (,,,,,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(uint(status), uint(RentX.Status.Resolved));
    }
}

contract MockPqchots {
    // returns status 0 (OK) for any call to selector 0x524575e3
    fallback(bytes calldata) external returns (bytes memory) {
        if (msg.sig == bytes4(0x524575e3)) {
            return abi.encode(uint256(0));
        }
        if (msg.sig == bytes4(0xdb8f57b3)) {
            return abi.encode(true);
        }
        return abi.encode(uint256(1));
    }
}

contract RentXPQCTest is Test {
    RentX rx;
    MockOBS obs;
    MockLoan loan;
    MockWots wots;
    address landlord = address(0xA11CE);
    address tenant = address(0xB0B);

    function setUp() public {
        obs = new MockOBS();
        loan = new MockLoan();
        wots = new MockWots();
        vm.etch(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c, address(obs).code);
        vm.etch(0x546bEE1B2F384a1968f9928c47c13e56457F54Af, address(loan).code);
        vm.etch(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A, address(wots).code);
        MockWots(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A).setOk(true);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(tenant, 1_000_000e18);
        MockLoan(0x546bEE1B2F384a1968f9928c47c13e56457F54Af).setScore(tenant, 700);
        rx = new RentX();
        vm.prank(tenant); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
    }

    function _createListing() internal returns(uint256) {
        string[] memory photos = new string[](0);
        vm.prank(landlord);
        return rx.createListing(100e18, 200e18, 0, "ipfs://meta", photos, "TX", "Austin", false, "");
    }

    function test_pqc_genericVerify_passes() public {
        uint256 id = _createListing();
        vm.prank(tenant); rx.registerPqcKey(bytes32(uint256(123)));
        vm.prank(tenant);
        rx.startRental(id, 1, hex"deadbeef"); // MockWots returns true
    }

    function test_pqc_genericVerify_failsWhenVerifierRejects() public {
        uint256 id = _createListing();
        vm.prank(tenant); rx.registerPqcKey(bytes32(uint256(123)));
        MockWots(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A).setOk(false);
        vm.prank(tenant);
        vm.expectRevert(bytes("PQC verify failed"));
        rx.startRental(id, 1, hex"deadbeef");
    }

    function test_pqc_pqchotsSelectorFallback_passes() public {
        // replace verifier with Pqchots-style mock
        MockPqchots p = new MockPqchots();
        vm.etch(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A, address(p).code);
        uint256 id = _createListing();
        vm.prank(tenant); rx.registerPqcKey(bytes32(uint256(123)));
        // build pqcSignature as abi.encode(uint256[] sigArr, uint256[] pkArr) with pk hash matching
        uint256[] memory sigArr = new uint256[](2);
        sigArr[0]=1; sigArr[1]=2;
        uint256[] memory pkArr = new uint256[](2);
        pkArr[0]=3; pkArr[1]=4;
        // register key hash as keccak256 of raw bytes of pkArr (matches our binding)
        bytes32 keyHash = keccak256(abi.encodePacked(pkArr));
        vm.prank(tenant); rx.registerPqcKey(keyHash);
        bytes memory sig = abi.encode(sigArr, pkArr);
        vm.prank(tenant);
        rx.startRental(id, 1, sig);
    }
}

contract RentXJurorDepositTest is Test {
    RentX rx;
    MockOBS obs;
    MockLoan loan;
    MockWots wots;

    address landlord = address(0xA11CE);
    address tenant = address(0xB0B);
    address j1 = address(0xB1);
    address j2 = address(0xB2);
    address j3 = address(0xB3);

    function setUp() public {
        obs = new MockOBS();
        loan = new MockLoan();
        wots = new MockWots();
        vm.etch(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c, address(obs).code);
        vm.etch(0x546bEE1B2F384a1968f9928c47c13e56457F54Af, address(loan).code);
        vm.etch(0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A, address(wots).code);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(tenant, 1_000_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(j1, 1_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(j2, 1_000e18);
        MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).mint(j3, 1_000e18);
        MockLoan(0x546bEE1B2F384a1968f9928c47c13e56457F54Af).setScore(tenant, 700);
        rx = new RentX();
        vm.prank(tenant); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(j1); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(j2); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
        vm.prank(j3); MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).approve(address(rx), type(uint256).max);
    }

    function _createListing() internal returns(uint256) {
        string[] memory photos = new string[](0);
        vm.prank(landlord);
        return rx.createListing(100e18, 200e18, 0, "ipfs://meta", photos, "TX", "Austin", false, "");
    }

    function test_landlordCanSetMonthlyRentOBS() public {
        uint256 id = _createListing();
        vm.prank(landlord);
        rx.setMonthlyRentOBS(id, 150e18);
        (,uint256 rent,,uint256 period,,,,,,) = rx.listings(id);
        assertEq(rent, 150e18);
        assertEq(period, 30 days);
    }

    function test_depositEscrowAndRelease() public {
        uint256 id = _createListing();
        vm.prank(tenant); uint256 rid = rx.startRental(id, 1, "");
        // deposit held by contract (rent+fee sent out, deposit stays)
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(address(rx)), 200e18 + 2e18); // deposit + fee in pot
        vm.prank(landlord); rx.landlordReleaseDeposit(rid, "");
        (,,,,,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(uint(status), uint(RentX.Status.Resolved));
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(tenant), 1_000_000e18 - 302e18 + 200e18);
    }

    function test_jurorsMustStake100AndCanVote() public {
        uint256 id = _createListing();
        vm.prank(tenant); uint256 rid = rx.startRental(id, 1, "");
        vm.prank(j1); vm.expectRevert(); rx.joinJurorPool(); // no stake
        vm.prank(j1); rx.stakeOBS(100e18);
        vm.prank(j2); rx.stakeOBS(100e18);
        vm.prank(j3); rx.stakeOBS(100e18);
        assertTrue(rx.jurorActive(j1));
        vm.prank(tenant); rx.openDispute(rid, "");
        vm.prank(j1); rx.joinDisputeAsJuror(rid);
        vm.prank(j2); rx.joinDisputeAsJuror(rid);
        vm.prank(j3); rx.joinDisputeAsJuror(rid);
        vm.prank(j1); rx.voteOnDispute(rid, false, ""); // landlord wins
        vm.prank(j2); rx.voteOnDispute(rid, false, "");
        vm.prank(j3); rx.voteOnDispute(rid, true, "");
        vm.warp(block.timestamp + 3 days + 1);
        rx.resolveDispute(rid);
        (,,,,,,,,RentX.Status status,,,,) = rx.rentals(rid);
        assertEq(uint(status), uint(RentX.Status.Resolved));
        // landlord got deposit
        assertEq(MockOBS(0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c).balanceOf(landlord), 100e18 + 200e18);
    }

    function test_locationUSAOnlyAndSettable() public {
        uint256 id = _createListing();
        (,,,,,,, string memory country, string memory stateCode, string memory city) = rx.listings(id);
        assertEq(country, "US");
        assertEq(stateCode, "TX");
        assertEq(city, "Austin");
        vm.prank(landlord);
        rx.setListingLocation(id, "NY", "New York");
        (,,,,,,, country, stateCode, city) = rx.listings(id);
        assertEq(stateCode, "NY");
        assertEq(city, "New York");
        string[] memory photos = new string[](0);
        vm.prank(landlord);
        vm.expectRevert();
        rx.createListing(100e18, 200e18, 0, "ipfs://meta", photos, "U1", "Austin", false, "");
    }
}

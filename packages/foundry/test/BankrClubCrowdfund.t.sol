// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// Minimal interfaces for testing
interface IERC721 {
    function balanceOf(address owner) external view returns (uint256);
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

// ============ Mock Contracts ============

contract MockBankrClubNFT {
    mapping(address => uint256) public balanceOf;
    
    function setBalance(address account, uint256 balance) external {
        balanceOf[account] = balance;
    }
}

contract MockClawdiaToken {
    mapping(address => uint256) public balanceOf;
    bool public shouldReturnFalse;
    
    function transfer(address to, uint256 amount) external returns (bool) {
        if (shouldReturnFalse) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
    
    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }
    
    function setShouldReturnFalse(bool _should) external {
        shouldReturnFalse = _should;
    }
}

contract MockSwapper {
    MockClawdiaToken public clawdiaToken;
    address public targetContract;
    uint256 public rate; // CLAWDIA per ETH (scaled by 1e18)
    
    constructor(address _clawdia, uint256 _rate) {
        clawdiaToken = MockClawdiaToken(_clawdia);
        rate = _rate;
    }
    
    function swap() external payable {
        uint256 clawdiaAmount = (msg.value * rate) / 1e18;
        clawdiaToken.mint(msg.sender, clawdiaAmount);
    }
    
    // Malicious function that steals ETH
    function steal() external payable {
        // Just keeps the ETH, doesn't send tokens
    }
}

contract MaliciousSwapper {
    receive() external payable {
        // Steals ETH
    }
}

contract ReentrantAttacker {
    address public target;
    uint256 public attackCount;
    
    constructor(address _target) {
        target = _target;
    }
    
    function attack() external payable {
        // Attempt reentrant call
        (bool success, ) = target.call{value: msg.value}(
            abi.encodeWithSignature("contribute()")
        );
        require(success, "Initial call failed");
    }
    
    receive() external payable {
        if (attackCount < 3) {
            attackCount++;
            (bool success, ) = target.call{value: 0.01 ether}(
                abi.encodeWithSignature("contribute()")
            );
            // Silently fail is fine for test
        }
    }
}

// ============ Test Contract (Patched Version) ============

// Inline the patched contract for testing
contract BankrClubCrowdfundPatched {
    // Using mock addresses for testing
    address public BANKR_CLUB_NFT;
    address public CLAWDIA_TOKEN;
    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant TARGET_AMOUNT = 0.35 ether;
    uint256 public constant MAX_CONTRIBUTION = 0.1 ether;
    uint256 public constant HARD_CAP = 0.7 ether;
    
    // Whitelisted routers (set in constructor for testing)
    address public WHITELISTED_ROUTER_1;
    address public WHITELISTED_ROUTER_2;
    
    uint256 public totalContributed;
    mapping(address => uint256) public contributions;
    address[] public contributors;
    bool public targetReached;
    bool public isActive;
    address public admin;
    address public pendingAdmin;
    uint256 public deadline;
    
    bool private _locked;
    
    event Contributed(address indexed contributor, uint256 amount, uint256 totalContributed);
    event TargetReached(uint256 totalAmount);
    event FundsWithdrawn(address indexed admin, uint256 amount);
    event OverageBurned(uint256 clawdiaAmount);
    event Refunded(address indexed contributor, uint256 amount);
    event CrowdfundClosed();
    event AdminTransferInitiated(address indexed currentAdmin, address indexed pendingAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    
    error NotBankrClubMember();
    error CrowdfundNotActive();
    error TargetAlreadyReached();
    error TargetNotReached();
    error DeadlinePassed();
    error OnlyAdmin();
    error NothingToRefund();
    error TransferFailed();
    error ExceedsMaxContribution();
    error HardCapReached();
    error InvalidSwapper();
    error NotPendingAdmin();
    error DirectDepositsDisabled();
    error ReentrancyGuardReentrantCall();
    
    modifier nonReentrant() {
        if (_locked) revert ReentrancyGuardReentrantCall();
        _locked = true;
        _;
        _locked = false;
    }
    
    modifier onlyBankrClubMember() {
        if (IERC721(BANKR_CLUB_NFT).balanceOf(msg.sender) == 0) revert NotBankrClubMember();
        _;
    }
    
    modifier onlyActive() {
        if (!isActive) revert CrowdfundNotActive();
        if (deadline > 0 && block.timestamp > deadline) revert DeadlinePassed();
        _;
    }
    
    modifier onlyAdmin() {
        if (msg.sender != admin) revert OnlyAdmin();
        _;
    }
    
    constructor(
        uint256 _deadline,
        address _nft,
        address _clawdia,
        address _router1,
        address _router2
    ) {
        admin = msg.sender;
        isActive = true;
        deadline = _deadline;
        BANKR_CLUB_NFT = _nft;
        CLAWDIA_TOKEN = _clawdia;
        WHITELISTED_ROUTER_1 = _router1;
        WHITELISTED_ROUTER_2 = _router2;
    }
    
    function contribute() external payable onlyBankrClubMember onlyActive nonReentrant {
        if (targetReached) revert TargetAlreadyReached();
        
        uint256 amount = msg.value;
        uint256 currentContribution = contributions[msg.sender];
        
        // Enforce per-user cap
        if (currentContribution + amount > MAX_CONTRIBUTION) {
            uint256 allowed = MAX_CONTRIBUTION - currentContribution;
            uint256 refundAmount = amount - allowed;
            amount = allowed;
            
            if (refundAmount > 0) {
                (bool refundSuccess, ) = msg.sender.call{value: refundAmount}("");
                if (!refundSuccess) revert TransferFailed();
            }
        }
        
        // Enforce hard cap
        if (totalContributed + amount > HARD_CAP) {
            uint256 allowed = HARD_CAP - totalContributed;
            uint256 refundAmount = amount - allowed;
            amount = allowed;
            
            if (refundAmount > 0) {
                (bool refundSuccess, ) = msg.sender.call{value: refundAmount}("");
                if (!refundSuccess) revert TransferFailed();
            }
        }
        
        if (amount == 0) revert HardCapReached();
        
        if (contributions[msg.sender] == 0) {
            contributors.push(msg.sender);
        }
        
        contributions[msg.sender] += amount;
        totalContributed += amount;
        
        emit Contributed(msg.sender, amount, totalContributed);
        
        if (totalContributed >= TARGET_AMOUNT) {
            targetReached = true;
            emit TargetReached(totalContributed);
        }
    }
    
    function withdrawForPurchase() external onlyAdmin nonReentrant {
        if (!targetReached) revert TargetNotReached();
        
        uint256 amountToWithdraw = TARGET_AMOUNT;
        isActive = false;
        
        (bool success, ) = admin.call{value: amountToWithdraw}("");
        if (!success) revert TransferFailed();
        
        emit FundsWithdrawn(admin, amountToWithdraw);
        emit CrowdfundClosed();
    }
    
    function burnOverage(address swapper, bytes calldata swapData) external onlyAdmin nonReentrant {
        if (swapper != WHITELISTED_ROUTER_1 && swapper != WHITELISTED_ROUTER_2) {
            revert InvalidSwapper();
        }
        
        uint256 overage = address(this).balance;
        if (overage == 0) return;
        
        (bool swapSuccess, ) = swapper.call{value: overage}(swapData);
        if (!swapSuccess) revert TransferFailed();
        
        uint256 clawdiaBalance = IERC20(CLAWDIA_TOKEN).balanceOf(address(this));
        if (clawdiaBalance > 0) {
            bool transferSuccess = IERC20(CLAWDIA_TOKEN).transfer(BURN_ADDRESS, clawdiaBalance);
            require(transferSuccess, "SafeERC20: transfer failed");
            emit OverageBurned(clawdiaBalance);
        }
    }
    
    function refund() external nonReentrant {
        if (isActive) revert CrowdfundNotActive();
        if (targetReached) revert TargetAlreadyReached();
        
        uint256 amount = contributions[msg.sender];
        if (amount == 0) revert NothingToRefund();
        
        contributions[msg.sender] = 0;
        
        (bool success, ) = msg.sender.call{value: amount}("");
        if (!success) revert TransferFailed();
        
        emit Refunded(msg.sender, amount);
    }
    
    function cancel() external onlyAdmin {
        isActive = false;
        emit CrowdfundClosed();
    }
    
    function transferAdmin(address newAdmin) external onlyAdmin {
        require(newAdmin != address(0), "Invalid address");
        pendingAdmin = newAdmin;
        emit AdminTransferInitiated(admin, newAdmin);
    }
    
    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        emit AdminTransferred(admin, pendingAdmin);
        admin = pendingAdmin;
        pendingAdmin = address(0);
    }
    
    function getContributorCount() external view returns (uint256) {
        return contributors.length;
    }
    
    receive() external payable {
        if (msg.sender != WHITELISTED_ROUTER_1 && msg.sender != WHITELISTED_ROUTER_2) {
            revert DirectDepositsDisabled();
        }
    }
}

// ============ Test Suite ============

contract BankrClubCrowdfundTest is Test {
    BankrClubCrowdfundPatched public crowdfund;
    MockBankrClubNFT public nft;
    MockClawdiaToken public clawdia;
    MockSwapper public swapper;
    
    address public admin = address(1);
    address public alice = address(2);
    address public bob = address(3);
    address public charlie = address(4);
    address public mallory = address(5);
    
    function setUp() public {
        // Deploy mocks
        nft = new MockBankrClubNFT();
        clawdia = new MockClawdiaToken();
        swapper = new MockSwapper(address(clawdia), 1000e18); // 1000 CLAWDIA per ETH
        
        // Deploy crowdfund
        vm.prank(admin);
        crowdfund = new BankrClubCrowdfundPatched(
            0, // no deadline
            address(nft),
            address(clawdia),
            address(swapper),
            address(0xdead) // second router (unused in most tests)
        );
        
        // Give NFTs to test users
        nft.setBalance(alice, 1);
        nft.setBalance(bob, 1);
        nft.setBalance(charlie, 1);
        // mallory has no NFT
        
        // Fund test accounts
        vm.deal(alice, 10 ether);
        vm.deal(bob, 10 ether);
        vm.deal(charlie, 10 ether);
        vm.deal(mallory, 10 ether);
        vm.deal(admin, 10 ether);
    }
    
    // ============ Contribution Cap Tests ============
    
    function test_PerUserCapEnforced() public {
        vm.prank(alice);
        crowdfund.contribute{value: 0.15 ether}();
        
        // Should only accept 0.1 ETH (MAX_CONTRIBUTION)
        assertEq(crowdfund.contributions(alice), 0.1 ether);
        assertEq(crowdfund.totalContributed(), 0.1 ether);
        
        // Alice should have been refunded 0.05 ETH
        assertEq(alice.balance, 9.9 ether);
    }
    
    function test_PerUserCapMultipleContributions() public {
        vm.startPrank(alice);
        
        crowdfund.contribute{value: 0.06 ether}();
        assertEq(crowdfund.contributions(alice), 0.06 ether);
        
        // Second contribution should be capped
        crowdfund.contribute{value: 0.06 ether}();
        assertEq(crowdfund.contributions(alice), 0.1 ether); // MAX
        
        // Third contribution should fail entirely
        vm.expectRevert(BankrClubCrowdfundPatched.HardCapReached.selector);
        crowdfund.contribute{value: 0.01 ether}();
        
        vm.stopPrank();
    }
    
    function test_HardCapEnforced() public {
        // Need 8 users to hit 0.7 ETH hard cap (0.1 each = 0.8, capped at 0.7)
        address[] memory users = new address[](8);
        for (uint i = 0; i < 8; i++) {
            users[i] = address(uint160(100 + i));
            nft.setBalance(users[i], 1);
            vm.deal(users[i], 1 ether);
        }
        
        // First 7 users contribute 0.1 each = 0.7 ETH (hits hard cap)
        for (uint i = 0; i < 7; i++) {
            vm.prank(users[i]);
            crowdfund.contribute{value: 0.1 ether}();
        }
        
        assertEq(crowdfund.totalContributed(), 0.7 ether);
        
        // 8th user should get refunded entirely
        vm.prank(users[7]);
        vm.expectRevert(BankrClubCrowdfundPatched.HardCapReached.selector);
        crowdfund.contribute{value: 0.1 ether}();
    }
    
    function test_HardCapPartialRefund() public {
        // Get to 0.65 ETH contributed
        address[] memory users = new address[](7);
        for (uint i = 0; i < 7; i++) {
            users[i] = address(uint160(100 + i));
            nft.setBalance(users[i], 1);
            vm.deal(users[i], 1 ether);
        }
        
        // 6 users at 0.1 each + 1 user at 0.05 = 0.65 ETH
        for (uint i = 0; i < 6; i++) {
            vm.prank(users[i]);
            crowdfund.contribute{value: 0.1 ether}();
        }
        vm.prank(users[6]);
        crowdfund.contribute{value: 0.05 ether}();
        
        assertEq(crowdfund.totalContributed(), 0.65 ether);
        
        // New user tries to add 0.1, should only accept 0.05
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        
        assertEq(crowdfund.totalContributed(), 0.7 ether);
        assertEq(crowdfund.contributions(alice), 0.05 ether);
        assertEq(alice.balance, 9.95 ether); // Refunded 0.05
    }
    
    // ============ Whitelist Tests ============
    
    function test_BurnOverageOnlyWhitelistedRouter() public {
        // Setup: reach target and withdraw
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        // Add more to have overage
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(admin);
        crowdfund.withdrawForPurchase();
        
        // Should have 0.05 ETH overage (0.4 - 0.35)
        assertEq(address(crowdfund).balance, 0.05 ether);
        
        // Try with non-whitelisted address
        MaliciousSwapper malicious = new MaliciousSwapper();
        vm.prank(admin);
        vm.expectRevert(BankrClubCrowdfundPatched.InvalidSwapper.selector);
        crowdfund.burnOverage(address(malicious), "");
    }
    
    function test_BurnOverageWithWhitelistedRouter() public {
        // Setup: reach target with overage
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(admin);
        crowdfund.withdrawForPurchase();
        
        uint256 overage = address(crowdfund).balance;
        assertEq(overage, 0.05 ether);
        
        // Burn with whitelisted swapper
        vm.prank(admin);
        crowdfund.burnOverage(
            address(swapper),
            abi.encodeWithSignature("swap()")
        );
        
        // Check CLAWDIA was burned
        uint256 burnedAmount = clawdia.balanceOf(crowdfund.BURN_ADDRESS());
        assertEq(burnedAmount, 50e18); // 0.05 ETH * 1000 CLAWDIA/ETH
        assertEq(address(crowdfund).balance, 0);
    }
    
    // ============ Admin Transfer Tests ============
    
    function test_TwoStepAdminTransfer() public {
        address newAdmin = address(999);
        
        // Step 1: Current admin initiates transfer
        vm.prank(admin);
        crowdfund.transferAdmin(newAdmin);
        
        assertEq(crowdfund.pendingAdmin(), newAdmin);
        assertEq(crowdfund.admin(), admin); // Still old admin
        
        // Random person can't accept
        vm.prank(mallory);
        vm.expectRevert(BankrClubCrowdfundPatched.NotPendingAdmin.selector);
        crowdfund.acceptAdmin();
        
        // Step 2: New admin accepts
        vm.prank(newAdmin);
        crowdfund.acceptAdmin();
        
        assertEq(crowdfund.admin(), newAdmin);
        assertEq(crowdfund.pendingAdmin(), address(0));
    }
    
    function test_AdminTransferZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert("Invalid address");
        crowdfund.transferAdmin(address(0));
    }
    
    function test_OnlyAdminCanInitiateTransfer() public {
        vm.prank(mallory);
        vm.expectRevert(BankrClubCrowdfundPatched.OnlyAdmin.selector);
        crowdfund.transferAdmin(mallory);
    }
    
    // ============ Direct Deposit Tests ============
    
    function test_DirectDepositRejected() public {
        vm.prank(alice);
        vm.expectRevert(BankrClubCrowdfundPatched.DirectDepositsDisabled.selector);
        (bool success, ) = address(crowdfund).call{value: 0.1 ether}("");
        // The call itself reverts, so success would be false if we caught it differently
    }
    
    function test_DirectDepositFromRouterAllowed() public {
        // Swapper (whitelisted) can send ETH back
        vm.prank(address(swapper));
        (bool success, ) = address(crowdfund).call{value: 0.01 ether}("");
        assertTrue(success);
    }
    
    // ============ NFT Gating Tests ============
    
    function test_NonMemberCannotContribute() public {
        // mallory has no NFT
        vm.prank(mallory);
        vm.expectRevert(BankrClubCrowdfundPatched.NotBankrClubMember.selector);
        crowdfund.contribute{value: 0.1 ether}();
    }
    
    function test_MemberCanContribute() public {
        vm.prank(alice);
        crowdfund.contribute{value: 0.05 ether}();
        assertEq(crowdfund.contributions(alice), 0.05 ether);
    }
    
    // ============ Refund Tests ============
    
    function test_RefundAfterCancel() public {
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(bob);
        crowdfund.contribute{value: 0.05 ether}();
        
        // Admin cancels
        vm.prank(admin);
        crowdfund.cancel();
        
        // Alice refunds
        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        crowdfund.refund();
        
        assertEq(alice.balance, aliceBalanceBefore + 0.1 ether);
        assertEq(crowdfund.contributions(alice), 0);
    }
    
    function test_CannotRefundWhileActive() public {
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(alice);
        vm.expectRevert(BankrClubCrowdfundPatched.CrowdfundNotActive.selector);
        crowdfund.refund();
    }
    
    function test_CannotRefundAfterSuccess() public {
        // Reach target
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        // Withdraw (closes crowdfund)
        vm.prank(admin);
        crowdfund.withdrawForPurchase();
        
        // Try to refund
        vm.prank(alice);
        vm.expectRevert(BankrClubCrowdfundPatched.TargetAlreadyReached.selector);
        crowdfund.refund();
    }
    
    function test_CannotRefundZeroContribution() public {
        vm.prank(admin);
        crowdfund.cancel();
        
        vm.prank(alice); // Alice never contributed
        vm.expectRevert(BankrClubCrowdfundPatched.NothingToRefund.selector);
        crowdfund.refund();
    }
    
    // ============ Deadline Tests ============
    
    function test_DeadlineEnforced() public {
        // Create new crowdfund with deadline
        vm.prank(admin);
        BankrClubCrowdfundPatched timedCrowdfund = new BankrClubCrowdfundPatched(
            block.timestamp + 1 hours,
            address(nft),
            address(clawdia),
            address(swapper),
            address(0xdead)
        );
        
        // Contribution works before deadline
        vm.prank(alice);
        timedCrowdfund.contribute{value: 0.05 ether}();
        
        // Warp past deadline
        vm.warp(block.timestamp + 2 hours);
        
        // Contribution fails after deadline
        vm.prank(bob);
        vm.expectRevert(BankrClubCrowdfundPatched.DeadlinePassed.selector);
        timedCrowdfund.contribute{value: 0.05 ether}();
    }
    
    // ============ Target Reached Tests ============
    
    function test_TargetReachedPreventsMoreContributions() public {
        // Reach target
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        assertTrue(crowdfund.targetReached());
        
        // New contribution should fail
        address user5 = address(101);
        nft.setBalance(user5, 1);
        vm.deal(user5, 1 ether);
        vm.prank(user5);
        vm.expectRevert(BankrClubCrowdfundPatched.TargetAlreadyReached.selector);
        crowdfund.contribute{value: 0.1 ether}();
    }
    
    // ============ Withdrawal Tests ============
    
    function test_WithdrawOnlyAfterTarget() public {
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(admin);
        vm.expectRevert(BankrClubCrowdfundPatched.TargetNotReached.selector);
        crowdfund.withdrawForPurchase();
    }
    
    function test_OnlyAdminCanWithdraw() public {
        // Reach target
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        vm.prank(mallory);
        vm.expectRevert(BankrClubCrowdfundPatched.OnlyAdmin.selector);
        crowdfund.withdrawForPurchase();
    }
    
    function test_WithdrawSendsTargetAmount() public {
        // Reach target with overage
        vm.prank(alice);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(bob);
        crowdfund.contribute{value: 0.1 ether}();
        vm.prank(charlie);
        crowdfund.contribute{value: 0.1 ether}();
        
        address user4 = address(100);
        nft.setBalance(user4, 1);
        vm.deal(user4, 1 ether);
        vm.prank(user4);
        crowdfund.contribute{value: 0.1 ether}();
        
        uint256 adminBalanceBefore = admin.balance;
        
        vm.prank(admin);
        crowdfund.withdrawForPurchase();
        
        // Admin receives exactly TARGET_AMOUNT
        assertEq(admin.balance, adminBalanceBefore + 0.35 ether);
        
        // Contract keeps overage
        assertEq(address(crowdfund).balance, 0.05 ether);
    }
    
    // ============ Fuzz Tests ============
    
    function testFuzz_ContributionCapped(uint256 amount) public {
        vm.assume(amount > 0 && amount < 100 ether);
        
        vm.prank(alice);
        crowdfund.contribute{value: amount}();
        
        // Contribution should never exceed MAX_CONTRIBUTION
        assertLe(crowdfund.contributions(alice), crowdfund.MAX_CONTRIBUTION());
    }
    
    function testFuzz_TotalNeverExceedsHardCap(uint256 amount1, uint256 amount2) public {
        vm.assume(amount1 > 0 && amount1 < 10 ether);
        vm.assume(amount2 > 0 && amount2 < 10 ether);
        
        vm.prank(alice);
        crowdfund.contribute{value: amount1}();
        
        vm.prank(bob);
        try crowdfund.contribute{value: amount2}() {} catch {}
        
        assertLe(crowdfund.totalContributed(), crowdfund.HARD_CAP());
    }
}

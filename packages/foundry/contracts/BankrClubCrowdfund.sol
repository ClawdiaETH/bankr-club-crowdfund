// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title BankrClubCrowdfund
 * @notice Crowdfund for Bankr Club members to pool ETH and acquire bankrclub.eth
 * @dev Only Bankr Club NFT holders can contribute. Overage buys $CLAWDIA and burns it.
 * 
 * SECURITY AUDIT FIXES (v2):
 * - Added DEX router whitelist for burnOverage
 * - Added SafeERC20 for token transfers
 * - Added per-user and total contribution caps
 * - Added two-step admin transfer
 * - Restricted receive() to whitelisted routers only
 */
contract BankrClubCrowdfund is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ Constants ============
    
    /// @notice Bankr Club NFT contract on Base
    IERC721 public constant BANKR_CLUB_NFT = IERC721(0x9FAb8C51f911f0ba6dab64fD6E979BcF6424Ce82);
    
    /// @notice $CLAWDIA token on Base
    IERC20 public constant CLAWDIA_TOKEN = IERC20(0xbbd9aDe16525acb4B336b6dAd3b9762901522B07);
    
    /// @notice Burn address for $CLAWDIA
    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;
    
    /// @notice Target amount to raise (0.35 ETH for bankrclub.eth - discounted!)
    uint256 public constant TARGET_AMOUNT = 0.35 ether;
    
    /// @notice Maximum contribution per address (prevents excessive overage)
    uint256 public constant MAX_CONTRIBUTION = 0.1 ether;
    
    /// @notice Hard cap on total contributions (2x target)
    uint256 public constant HARD_CAP = 0.7 ether;
    
    /// @notice Uniswap V3 SwapRouter on Base
    address public constant UNISWAP_V3_ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;
    
    /// @notice Aerodrome Router on Base
    address public constant AERODROME_ROUTER = 0xcF77a3Ba9A5CA399B7c97c74d54e5b1Beb874E43;
    
    // ============ State ============
    
    /// @notice Total ETH contributed
    uint256 public totalContributed;
    
    /// @notice Contributions per address
    mapping(address => uint256) public contributions;
    
    /// @notice List of contributors for iteration
    address[] public contributors;
    
    /// @notice Whether target has been reached and funds withdrawn
    bool public targetReached;
    
    /// @notice Whether the crowdfund is active
    bool public isActive;
    
    /// @notice Admin address (for executing ENS purchase)
    address public admin;
    
    /// @notice Pending admin for two-step transfer
    address public pendingAdmin;
    
    /// @notice Deadline for contributions (0 = no deadline, stays open until admin closes)
    uint256 public deadline;
    
    // ============ Events ============
    
    event Contributed(address indexed contributor, uint256 amount, uint256 totalContributed);
    event ContributionRefunded(address indexed contributor, uint256 refundedAmount, string reason);
    event TargetReached(uint256 totalAmount);
    event FundsWithdrawn(address indexed admin, uint256 amount);
    event OverageBurned(uint256 clawdiaAmount);
    event Refunded(address indexed contributor, uint256 amount);
    event CrowdfundClosed();
    event AdminTransferInitiated(address indexed currentAdmin, address indexed newAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    
    // ============ Errors ============
    
    error NotBankrClubMember();
    error CrowdfundNotActive();
    error TargetAlreadyReached();
    error TargetNotReached();
    error DeadlinePassed();
    error OnlyAdmin();
    error NothingToRefund();
    error TransferFailed();
    error HardCapReached();
    error InvalidSwapper();
    error NotPendingAdmin();
    error InvalidAddress();
    error DirectDepositsDisabled();
    
    // ============ Modifiers ============
    
    modifier onlyBankrClubMember() {
        if (BANKR_CLUB_NFT.balanceOf(msg.sender) == 0) revert NotBankrClubMember();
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
    
    // ============ Constructor ============
    
    constructor(uint256 _deadline) {
        admin = msg.sender;
        isActive = true;
        deadline = _deadline;
    }
    
    // ============ External Functions ============
    
    /**
     * @notice Contribute ETH to the crowdfund
     * @dev Only Bankr Club NFT holders can contribute. Excess over caps is refunded.
     */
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
                emit ContributionRefunded(msg.sender, refundAmount, "per-user cap");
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
                emit ContributionRefunded(msg.sender, refundAmount, "hard cap");
            }
        }
        
        if (amount == 0) revert HardCapReached();
        
        // Track new contributor
        if (contributions[msg.sender] == 0) {
            contributors.push(msg.sender);
        }
        
        contributions[msg.sender] += amount;
        totalContributed += amount;
        
        emit Contributed(msg.sender, amount, totalContributed);
        
        // Check if target reached
        if (totalContributed >= TARGET_AMOUNT) {
            targetReached = true;
            emit TargetReached(totalContributed);
        }
    }
    
    /**
     * @notice Withdraw funds after target is reached (admin only)
     * @dev Sends TARGET_AMOUNT to admin for ENS purchase
     */
    function withdrawForPurchase() external onlyAdmin nonReentrant {
        if (!targetReached) revert TargetNotReached();
        
        uint256 amountToWithdraw = TARGET_AMOUNT;
        
        // Close the crowdfund
        isActive = false;
        
        // Send funds to admin for ENS purchase
        (bool success, ) = admin.call{value: amountToWithdraw}("");
        if (!success) revert TransferFailed();
        
        emit FundsWithdrawn(admin, amountToWithdraw);
        emit CrowdfundClosed();
    }
    
    /**
     * @notice Handle overage by buying and burning $CLAWDIA
     * @dev Only allows whitelisted DEX routers (Uniswap V3, Aerodrome)
     * @param swapper Address of DEX router (must be whitelisted)
     * @param swapData Calldata for the swap
     */
    function burnOverage(address swapper, bytes calldata swapData) external onlyAdmin nonReentrant {
        // Only allow whitelisted routers
        if (swapper != UNISWAP_V3_ROUTER && swapper != AERODROME_ROUTER) {
            revert InvalidSwapper();
        }
        
        uint256 overage = address(this).balance;
        if (overage == 0) return;
        
        // Execute swap (overage ETH -> CLAWDIA)
        (bool swapSuccess, ) = swapper.call{value: overage}(swapData);
        if (!swapSuccess) revert TransferFailed();
        
        // Burn all CLAWDIA received (using SafeERC20)
        uint256 clawdiaBalance = CLAWDIA_TOKEN.balanceOf(address(this));
        if (clawdiaBalance > 0) {
            CLAWDIA_TOKEN.safeTransfer(BURN_ADDRESS, clawdiaBalance);
            emit OverageBurned(clawdiaBalance);
        }
    }
    
    /**
     * @notice Refund contributions if crowdfund fails/cancelled
     * @dev Only available if target not reached and crowdfund closed
     */
    function refund() external nonReentrant {
        if (isActive) revert CrowdfundNotActive(); // Must be closed
        if (targetReached) revert TargetAlreadyReached(); // Can't refund if successful
        
        uint256 amount = contributions[msg.sender];
        if (amount == 0) revert NothingToRefund();
        
        contributions[msg.sender] = 0;
        
        (bool success, ) = msg.sender.call{value: amount}("");
        if (!success) revert TransferFailed();
        
        emit Refunded(msg.sender, amount);
    }
    
    /**
     * @notice Cancel the crowdfund (admin only)
     * @dev Allows refunds to be claimed
     */
    function cancel() external onlyAdmin {
        isActive = false;
        emit CrowdfundClosed();
    }
    
    // ============ Admin Transfer (Two-Step) ============
    
    /**
     * @notice Initiate admin transfer (step 1 of 2)
     * @param newAdmin Address of the new admin
     */
    function transferAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert InvalidAddress();
        pendingAdmin = newAdmin;
        emit AdminTransferInitiated(admin, newAdmin);
    }
    
    /**
     * @notice Accept admin transfer (step 2 of 2)
     * @dev Must be called by the pending admin
     */
    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        emit AdminTransferred(admin, pendingAdmin);
        admin = pendingAdmin;
        pendingAdmin = address(0);
    }
    
    // ============ View Functions ============
    
    /**
     * @notice Check if an address is a Bankr Club member
     */
    function isBankrClubMember(address account) external view returns (bool) {
        return BANKR_CLUB_NFT.balanceOf(account) > 0;
    }
    
    /**
     * @notice Get progress as percentage (0-100, can exceed 100 if overfunded)
     */
    function getProgress() external view returns (uint256) {
        return (totalContributed * 100) / TARGET_AMOUNT;
    }
    
    /**
     * @notice Get remaining amount needed to reach target
     */
    function getRemainingAmount() external view returns (uint256) {
        if (totalContributed >= TARGET_AMOUNT) return 0;
        return TARGET_AMOUNT - totalContributed;
    }
    
    /**
     * @notice Get number of contributors
     */
    function getContributorCount() external view returns (uint256) {
        return contributors.length;
    }
    
    /**
     * @notice Get all contributors and their amounts
     * @dev May run out of gas with many contributors - use pagination for large sets
     */
    function getAllContributions() external view returns (address[] memory, uint256[] memory) {
        uint256 length = contributors.length;
        uint256[] memory amounts = new uint256[](length);
        
        for (uint256 i = 0; i < length; i++) {
            amounts[i] = contributions[contributors[i]];
        }
        
        return (contributors, amounts);
    }
    
    /**
     * @notice Check if a router is whitelisted for swaps
     */
    function isWhitelistedRouter(address router) external pure returns (bool) {
        return router == UNISWAP_V3_ROUTER || router == AERODROME_ROUTER;
    }
    
    // ============ Receive ============
    
    /**
     * @notice Only accept ETH from whitelisted routers (for swap refunds)
     * @dev Prevents accounting issues from direct deposits
     */
    receive() external payable {
        if (msg.sender != UNISWAP_V3_ROUTER && msg.sender != AERODROME_ROUTER) {
            revert DirectDepositsDisabled();
        }
    }
}

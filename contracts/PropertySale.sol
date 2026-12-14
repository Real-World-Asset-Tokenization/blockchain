// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./interfaces/IAssetToken.sol";

/**
 * @title PropertySale
 * @dev Full-property sale: a buyer escrows the price, token holders vote, and once the platform
 * confirms the legal transfer the escrowed price is paid out to holders by Merkle claim.
 *
 *   Pending  -> buyer has escrowed the price; the platform has not opened voting yet
 *   Voting   -> holder-to-holder transfers are frozen and votes are counted against a snapshot
 *   Approved -> at least 75% of ALL tokens voted yes (Companies Act No. 7 of 2007, Section 143);
 *               waiting for the legal transfer
 *   Rejected -> the 7-day voting period ended without 75% yes; the buyer can take the escrow back
 *   Settled  -> the platform confirmed the legal transfer and published the payout root
 *   Cancelled-> escrow returned to the buyer
 *
 * Votes can be cast directly or signed off-chain (EIP-712) and submitted in one batch transaction.
 * A passed vote does not move legal ownership; the platform only calls confirmSale after the
 * legal and payment conditions are met.
 */
contract PropertySale is Ownable, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    enum OfferStatus { None, Pending, Voting, Approved, Rejected, Settled, Cancelled }

    struct Offer {
        uint256 offerId;
        uint256 assetId;
        address buyer;
        address paymentToken;
        uint256 price;           // held in escrow in full from the moment the offer exists
        uint256 votingDuration;  // seconds the vote stays open once voting is opened
        uint256 votingEndsAt;
        uint256 snapshotId;
        uint256 yesVotes;
        uint256 noVotes;
        bytes32 merkleRoot;      // payout allocations, published when the sale is settled
        uint256 claimedAmount;
        OfferStatus status;
    }

    uint8 public constant VOTE_YES = 1;
    uint8 public constant VOTE_NO = 2;

    // Selling the whole property is a major decision. Following the special-resolution standard of the
    // Companies Act No. 7 of 2007 (Sri Lanka), Section 143, it needs at least 75% of ALL tokens to vote yes.
    // Tokens that do not vote are never counted as yes.
    uint256 public constant APPROVAL_PERCENT = 75;
    // One token is one vote, and the voting period is fixed by the platform rules (not chosen by the buyer).
    // A vote freezes holder transfers, so it is also bounded.
    uint256 public constant VOTING_PERIOD = 7 days;
    uint256 public constant MAX_VOTING_DURATION = VOTING_PERIOD;
    // After holders approve, the platform has this long to confirm the legal transfer. If it does not,
    // anyone can return the escrow to the buyer and unfreeze trading (no permanent lock-up).
    uint256 public constant SETTLEMENT_DEADLINE = 90 days;
    // offerId => time the offer became Approved
    mapping(uint256 => uint256) public approvedAt;

    bytes32 public constant VOTE_TYPEHASH = keccak256("Vote(uint256 offerId,uint8 support)");

    IAssetToken public immutable assetToken;
    uint256 public nextOfferId = 1;

    mapping(uint256 => Offer) public offers;
    // assetId => offer currently in Voting or Approved (only one sale can be live per asset)
    mapping(uint256 => uint256) public liveOfferOf;
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    event OfferCreated(
        uint256 indexed offerId,
        uint256 indexed assetId,
        address indexed buyer,
        address paymentToken,
        uint256 price,
        uint256 votingDuration
    );
    event VotingOpened(uint256 indexed offerId, uint256 indexed assetId, uint256 snapshotId, uint256 votingEndsAt);
    event VoteCast(uint256 indexed offerId, address indexed voter, uint8 support, uint256 weight);
    event OfferFinalized(uint256 indexed offerId, OfferStatus status, uint256 yesVotes, uint256 noVotes);
    event SaleSettled(uint256 indexed offerId, bytes32 merkleRoot);
    event SaleClaimed(uint256 indexed offerId, address indexed claimant, uint256 amount);
    event OfferCancelled(uint256 indexed offerId, uint256 refunded);
    event StaleApprovalReclaimed(uint256 indexed offerId, address indexed caller);
    event TokensDelivered(uint256 indexed offerId, address indexed holder, uint256 amount);
    event SaleCompleted(uint256 indexed offerId, address indexed buyer);

    // offerId => every token has been delivered to the buyer
    mapping(uint256 => bool) public tokensDelivered;

    constructor(address _assetToken) Ownable(msg.sender) EIP712("PropertySale", "1") {
        require(_assetToken != address(0), "Invalid asset token address");
        assetToken = IAssetToken(_assetToken);
    }

    // ------------------------------------------------------------------ buyer

    /**
     * @dev A buyer offers `price` for the whole property and escrows it immediately.
     * The offer cannot freeze trading by itself: the platform opens voting after vetting it.
     */
    function createOffer(
        uint256 assetId,
        address paymentToken,
        uint256 price,
        uint256 votingDuration
    ) external nonReentrant returns (uint256) {
        require(assetToken.isTokenized(assetId), "Asset not tokenized");
        require(paymentToken != address(0), "Invalid payment token");
        require(price > 0, "Price must be > 0");
        require(votingDuration == VOTING_PERIOD, "Voting period is fixed at 7 days");

        // The escrow must really hold `price`. A fee-on-transfer or malicious token would otherwise record
        // a price larger than what arrived, and later claims would be paid out of other offers' escrow.
        uint256 balanceBefore = IERC20(paymentToken).balanceOf(address(this));
        IERC20(paymentToken).safeTransferFrom(msg.sender, address(this), price);
        require(
            IERC20(paymentToken).balanceOf(address(this)) - balanceBefore == price,
            "Escrow received less than price"
        );

        uint256 offerId = nextOfferId++;
        offers[offerId] = Offer({
            offerId: offerId,
            assetId: assetId,
            buyer: msg.sender,
            paymentToken: paymentToken,
            price: price,
            votingDuration: votingDuration,
            votingEndsAt: 0,
            snapshotId: 0,
            yesVotes: 0,
            noVotes: 0,
            merkleRoot: bytes32(0),
            claimedAmount: 0,
            status: OfferStatus.Pending
        });

        emit OfferCreated(offerId, assetId, msg.sender, paymentToken, price, votingDuration);
        return offerId;
    }

    /**
     * @dev The buyer takes the escrow back while the offer is Pending or after it was Rejected.
     */
    function withdrawOffer(uint256 offerId) external nonReentrant {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Pending || offer.status == OfferStatus.Rejected, "Offer cannot be withdrawn");
        require(msg.sender == offer.buyer, "Only the buyer can withdraw");
        _refund(offer);
    }

    // --------------------------------------------------------------- platform

    /**
     * @dev Platform opens voting: takes the balance snapshot and freezes transfers of the asset so
     * the vote and the payout are computed on the same balances.
     */
    function openVoting(uint256 offerId) external onlyOwner {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Pending, "Offer is not pending");
        require(liveOfferOf[offer.assetId] == 0, "Another sale is already live for this asset");

        offer.snapshotId = assetToken.createSnapshot(offer.assetId);
        assetToken.setTransfersLocked(offer.assetId, true);
        offer.votingEndsAt = block.timestamp + offer.votingDuration;
        offer.status = OfferStatus.Voting;
        liveOfferOf[offer.assetId] = offerId;

        emit VotingOpened(offerId, offer.assetId, offer.snapshotId, offer.votingEndsAt);
    }

    /**
     * @dev Platform confirms the legal transfer and payment conditions are met and publishes the
     * payout allocations (price x snapshot balance / total supply for every holder, who all get
     * paid whether or not they voted yes). Transfers stay frozen because the property is sold.
     */
    function confirmSale(uint256 offerId, bytes32 merkleRoot) external onlyOwner {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Approved, "Offer is not approved");
        require(merkleRoot != bytes32(0), "Invalid Merkle root");

        offer.merkleRoot = merkleRoot;
        offer.status = OfferStatus.Settled;

        emit SaleSettled(offerId, merkleRoot);
    }

    /**
     * @dev Platform cancels an offer (for example when the legal transfer fails) and returns the
     * escrow to the buyer. Trading is unfrozen if voting had been opened.
     */
    function cancelOffer(uint256 offerId) external onlyOwner nonReentrant {
        Offer storage offer = offers[offerId];
        require(
            offer.status == OfferStatus.Pending ||
                offer.status == OfferStatus.Voting ||
                offer.status == OfferStatus.Approved,
            "Offer cannot be cancelled"
        );
        _refund(offer);
    }

    /**
     * @dev Safety exit: if holders approved but the platform never confirmed the sale within
     * SETTLEMENT_DEADLINE, anyone can return the escrow to the buyer and unfreeze trading.
     */
    function reclaimStaleApproval(uint256 offerId) external nonReentrant {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Approved, "Offer is not approved");
        require(block.timestamp > approvedAt[offerId] + SETTLEMENT_DEADLINE, "Settlement deadline not reached");
        _refund(offer);
        emit StaleApprovalReclaimed(offerId, msg.sender);
    }

    // ----------------------------------------------------------------- voting

    // No nonReentrant: the only external call is a `view` (STATICCALL) read of the immutable AssetToken,
    // which cannot change state or call back in, so the guard would only cost gas.
    function castVote(uint256 offerId, uint8 support) external {
        require(_tryVote(offerId, msg.sender, support), "Vote not accepted");
    }

    /**
     * @dev Submits many off-chain signed votes in one transaction. Any account can relay them.
     * An entry that cannot be counted (bad signature, already voted, no balance at the snapshot)
     * is skipped so one bad entry cannot block the rest. Returns how many were counted.
     */
    function castVotesBySig(
        uint256 offerId,
        uint8[] calldata choices,
        bytes[] calldata signatures
    ) external nonReentrant returns (uint256 counted) {
        require(choices.length == signatures.length, "Length mismatch");

        // Gas: the offer's settings are read once, and the yes/no totals are accumulated in memory and
        // written to storage once at the end, instead of once per voter. Counting rules are unchanged.
        Offer storage offer = offers[offerId];
        if (offer.status != OfferStatus.Voting || block.timestamp > offer.votingEndsAt) return 0;
        uint256 assetId = offer.assetId;
        uint256 snapshotId = offer.snapshotId;
        uint256 yes;
        uint256 no;

        for (uint256 i = 0; i < choices.length; ) {
            uint8 support = choices[i];
            uint256 weight = _countSignedVote(offerId, assetId, snapshotId, support, signatures[i]);
            if (weight != 0) {
                if (support == VOTE_YES) yes += weight; else no += weight;
                counted++;
            }
            unchecked { ++i; }
        }

        if (yes != 0) offer.yesVotes += yes;
        if (no != 0) offer.noVotes += no;
    }

    /**
     * @dev Validates one signed vote and records it (one-vote flag + event) but does NOT touch the
     * yes/no totals: the batch adds the returned weight to them once. Returns 0 if it is not counted.
     */
    function _countSignedVote(
        uint256 offerId,
        uint256 assetId,
        uint256 snapshotId,
        uint8 support,
        bytes calldata signature
    ) internal returns (uint256 weight) {
        if (support != VOTE_YES && support != VOTE_NO) return 0;
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(VOTE_TYPEHASH, offerId, support)));
        (address voter, ECDSA.RecoverError err, ) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || hasVoted[offerId][voter]) return 0;
        weight = assetToken.balanceOfAtSnapshot(voter, assetId, snapshotId);
        if (weight == 0) return 0;
        hasVoted[offerId][voter] = true;
        emit VoteCast(offerId, voter, support, weight);
    }

    function _tryVote(uint256 offerId, address voter, uint8 support) internal returns (bool) {
        Offer storage offer = offers[offerId];
        if (offer.status != OfferStatus.Voting || block.timestamp > offer.votingEndsAt) return false;
        if (hasVoted[offerId][voter]) return false;
        if (support != VOTE_YES && support != VOTE_NO) return false;

        uint256 weight = assetToken.balanceOfAtSnapshot(voter, offer.assetId, offer.snapshotId);
        if (weight == 0) return false;

        hasVoted[offerId][voter] = true;
        if (support == VOTE_YES) {
            offer.yesVotes += weight;
        } else {
            offer.noVotes += weight;
        }

        emit VoteCast(offerId, voter, support, weight);
        return true;
    }

    /**
     * @dev Anyone can finalize. Approval needs yes votes of at least APPROVAL_PERCENT (75%) of ALL tokens
     * (not of the votes cast), per Companies Act No. 7 of 2007, Section 143. It can be decided as soon as
     * that is reached, or can no longer be reached (more than 25% of all tokens said no).
     */
    function finalize(uint256 offerId) external nonReentrant returns (OfferStatus) {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Voting, "Offer is not in voting");

        uint256 supply = assetToken.totalShares(offer.assetId);

        if (offer.yesVotes * 100 >= supply * APPROVAL_PERCENT) {
            offer.status = OfferStatus.Approved;
            approvedAt[offerId] = block.timestamp;
        } else if (offer.noVotes * 100 > supply * (100 - APPROVAL_PERCENT) || block.timestamp > offer.votingEndsAt) {
            offer.status = OfferStatus.Rejected;
            liveOfferOf[offer.assetId] = 0;
            assetToken.setTransfersLocked(offer.assetId, false);
        } else {
            revert("Voting still open");
        }

        emit OfferFinalized(offerId, offer.status, offer.yesVotes, offer.noVotes);
        return offer.status;
    }

    // ----------------------------------------------------------------- payout

    function getLeafHash(
        uint256 assetId,
        uint256 offerId,
        address claimant,
        uint256 amount
    ) public view returns (bytes32) {
        return keccak256(
            bytes.concat(keccak256(abi.encode(block.chainid, address(this), assetId, offerId, claimant, amount)))
        );
    }

    /**
     * @dev A holder claims their share of the sale price with a Merkle proof.
     */
    function claim(uint256 offerId, uint256 amount, bytes32[] calldata merkleProof) external nonReentrant {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Settled, "Sale is not settled");
        require(!hasClaimed[offerId][msg.sender], "Already claimed");
        require(amount > 0, "Claim amount must be > 0");
        require(offer.claimedAmount + amount <= offer.price, "Claim exceeds escrowed price");

        bytes32 leaf = getLeafHash(offer.assetId, offerId, msg.sender, amount);
        require(MerkleProof.verify(merkleProof, offer.merkleRoot, leaf), "Invalid Merkle proof");

        hasClaimed[offerId][msg.sender] = true;
        offer.claimedAmount += amount;

        IERC20(offer.paymentToken).safeTransfer(msg.sender, amount);
        emit SaleClaimed(offerId, msg.sender, amount);
    }

    /**
     * @dev Moves the tokens of the given holders to the buyer once the sale is Settled. Holders do NOT
     * have to claim first: the buyer's whole price is already locked in this contract and every holder's
     * payout is fixed by the Merkle root published in confirmSale, which no longer changes and does not
     * depend on who holds the tokens now. So each holder can claim their profit whenever they like, before
     * or after this call. Anyone can call it, in as many batches as needed; holders with no tokens are
     * skipped. When the buyer holds the whole supply the sale is complete and trading is unfrozen so the
     * new owner can resell.
     */
    function transferTokensToBuyer(uint256 offerId, address[] calldata holders) external nonReentrant {
        Offer storage offer = offers[offerId];
        require(offer.status == OfferStatus.Settled, "Sale is not settled");
        require(!tokensDelivered[offerId], "Tokens already delivered");

        for (uint256 i = 0; i < holders.length; i++) {
            if (holders[i] == offer.buyer) continue;
            uint256 moved = assetToken.transferForSale(offer.assetId, holders[i], offer.buyer);
            if (moved != 0) emit TokensDelivered(offerId, holders[i], moved);
        }

        if (assetToken.balanceOf(offer.buyer, offer.assetId) == assetToken.totalShares(offer.assetId)) {
            tokensDelivered[offerId] = true;
            liveOfferOf[offer.assetId] = 0;
            assetToken.setTransfersLocked(offer.assetId, false);
            emit SaleCompleted(offerId, offer.buyer);
        }
    }

    // ------------------------------------------------------------------ views

    function getOffer(uint256 offerId) external view returns (Offer memory) {
        require(offers[offerId].offerId != 0, "Offer does not exist");
        return offers[offerId];
    }

    /**
     * @dev Voting power as a percentage of total supply, in basis points, for an account at the snapshot.
     */
    function votingPowerBps(uint256 offerId, address account) external view returns (uint256) {
        Offer storage offer = offers[offerId];
        require(offer.snapshotId != 0, "Voting not opened");
        uint256 supply = assetToken.totalShares(offer.assetId);
        return (assetToken.balanceOfAtSnapshot(account, offer.assetId, offer.snapshotId) * 10000) / supply;
    }

    // --------------------------------------------------------------- internal

    function _refund(Offer storage offer) internal {
        if (offer.status == OfferStatus.Voting || offer.status == OfferStatus.Approved) {
            liveOfferOf[offer.assetId] = 0;
            assetToken.setTransfersLocked(offer.assetId, false);
        }
        offer.status = OfferStatus.Cancelled;
        IERC20(offer.paymentToken).safeTransfer(offer.buyer, offer.price);
        emit OfferCancelled(offer.offerId, offer.price);
    }
}

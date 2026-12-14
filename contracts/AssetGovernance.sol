// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "./interfaces/IAssetToken.sol";

/**
 * @title AssetGovernance
 * @dev Token-weighted voting on decisions about a property (renovation, new lease and so on).
 * Voting power is the balance when the proposal was created, so tokens cannot vote twice by moving.
 *
 * The contract has no owner: nobody can end a vote early, change a result or swap the token contract.
 * Votes can be cast directly, or signed off-chain (EIP-712) and submitted by anyone in one batch.
 */
contract AssetGovernance is ReentrancyGuard, EIP712 {
    enum ProposalStatus { Active, Passed, Rejected, Executed }

    struct Proposal {
        uint256 proposalId;
        uint256 assetId;
        address proposer;
        string description;
        uint256 snapshotId;
        uint256 startBlock;
        uint256 endBlock;
        uint256 yesVotes;
        uint256 noVotes;
        uint256 abstainVotes;
        uint256 totalWeightVoted;
        bool finalized;
        ProposalStatus status;
    }

    bytes32 public constant VOTE_TYPEHASH = keccak256("Vote(uint256 proposalId,uint8 support)");
    uint256 public constant MAX_VOTING_BLOCKS = 216000; // 30 days of 12-second blocks
    uint256 public constant MAX_DESCRIPTION_BYTES = 600;
    uint256 public constant QUORUM_PERCENT = 20; // share of ALL tokens that must take part

    IAssetToken public immutable assetToken;
    uint256 public nextProposalId = 1;

    // proposalId => Proposal
    mapping(uint256 => Proposal) public proposals;
    // proposalId => voter => hasVoted
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    // proposalId => voter => vote choice (1: YES, 2: NO, 3: ABSTAIN)
    mapping(uint256 => mapping(address => uint8)) public voteChoice;

    event ProposalCreated(
        uint256 indexed proposalId,
        uint256 indexed assetId,
        address indexed proposer,
        string description,
        uint256 snapshotId,
        uint256 startBlock,
        uint256 endBlock
    );

    event VoteCast(
        uint256 indexed proposalId,
        address indexed voter,
        uint8 support,
        uint256 weight
    );

    event ProposalFinalized(uint256 indexed proposalId, ProposalStatus status, uint256 yesVotes, uint256 noVotes);

    constructor(address _assetToken) EIP712("AssetGovernance", "1") {
        require(_assetToken != address(0), "Invalid asset token address");
        assetToken = IAssetToken(_assetToken);
    }

    /**
     * @dev Creates a proposal for an asset. Takes a balance snapshot via AssetToken.
     * @param assetId The asset ID for the proposal.
     * @param description Brief description of proposed action (e.g. lease renegotiation, renovation).
     * @param votingDurationBlocks Number of blocks the vote remains open.
     */
    function createProposal(
        uint256 assetId,
        string calldata description,
        uint256 votingDurationBlocks
    ) external nonReentrant returns (uint256) {
        require(assetToken.isTokenized(assetId), "Asset not tokenized");
        require(bytes(description).length > 0, "Description required");
        require(bytes(description).length <= MAX_DESCRIPTION_BYTES, "Description too long");
        require(votingDurationBlocks > 0, "Duration must be > 0");
        require(votingDurationBlocks <= MAX_VOTING_BLOCKS, "Voting duration too long");

        // The proposer must hold shares in the asset
        require(assetToken.balanceOf(msg.sender, assetId) > 0, "Proposer must hold asset shares");

        // Take snapshot on AssetToken
        uint256 snapId = assetToken.createSnapshot(assetId);

        uint256 proposalId = nextProposalId++;
        proposals[proposalId] = Proposal({
            proposalId: proposalId,
            assetId: assetId,
            proposer: msg.sender,
            description: description,
            snapshotId: snapId,
            startBlock: block.number,
            endBlock: block.number + votingDurationBlocks,
            yesVotes: 0,
            noVotes: 0,
            abstainVotes: 0,
            totalWeightVoted: 0,
            finalized: false,
            status: ProposalStatus.Active
        });

        emit ProposalCreated(
            proposalId,
            assetId,
            msg.sender,
            description,
            snapId,
            block.number,
            block.number + votingDurationBlocks
        );

        return proposalId;
    }

    /**
     * @dev Casts a vote on a proposal and pays the gas.
     * @param support 1 = YES, 2 = NO, 3 = ABSTAIN
     */
    function castVote(uint256 proposalId, uint8 support) external nonReentrant {
        (uint256 weight, string memory problem) = _check(proposalId, msg.sender, support);
        require(bytes(problem).length == 0, problem);
        _record(proposalId, msg.sender, support, weight);
    }

    /**
     * @dev Submits many off-chain signed votes in one transaction. Any account can relay them.
     * An entry that cannot be counted (bad signature, already voted, no balance at the snapshot)
     * is skipped so one bad entry cannot block the rest. Returns how many were counted.
     */
    function castVotesBySig(
        uint256 proposalId,
        uint8[] calldata choices,
        bytes[] calldata signatures
    ) external nonReentrant returns (uint256 counted) {
        require(choices.length == signatures.length, "Length mismatch");
        for (uint256 i = 0; i < choices.length; i++) {
            bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(VOTE_TYPEHASH, proposalId, choices[i])));
            (address voter, ECDSA.RecoverError err, ) = ECDSA.tryRecover(digest, signatures[i]);
            if (err != ECDSA.RecoverError.NoError) continue;
            (uint256 weight, string memory problem) = _check(proposalId, voter, choices[i]);
            if (bytes(problem).length != 0) continue;
            _record(proposalId, voter, choices[i], weight);
            counted++;
        }
    }

    /**
     * @dev Anyone can finalize once voting has ended, or earlier only if the result can no longer change:
     * more than half of ALL tokens said yes, or at least half said no.
     * Passing needs at least QUORUM_PERCENT of all tokens to vote and more yes than no.
     */
    function finalizeProposal(uint256 proposalId) external nonReentrant returns (ProposalStatus) {
        Proposal storage p = proposals[proposalId];
        require(p.proposalId != 0, "Proposal not found");
        require(!p.finalized, "Already finalized");

        uint256 supply = assetToken.totalShares(p.assetId);
        bool decided = p.yesVotes * 2 > supply || p.noVotes * 2 >= supply;
        require(block.number > p.endBlock || decided, "Voting still active");

        p.finalized = true;
        bool quorumMet = p.totalWeightVoted * 100 >= supply * QUORUM_PERCENT;
        p.status = quorumMet && p.yesVotes > p.noVotes ? ProposalStatus.Passed : ProposalStatus.Rejected;

        emit ProposalFinalized(proposalId, p.status, p.yesVotes, p.noVotes);
        return p.status;
    }

    function getProposal(uint256 proposalId) external view returns (Proposal memory) {
        return proposals[proposalId];
    }

    /// @dev The voter's weight, or the reason this vote cannot be counted.
    function _check(uint256 proposalId, address voter, uint8 support)
        private
        view
        returns (uint256 weight, string memory problem)
    {
        Proposal storage p = proposals[proposalId];
        if (p.proposalId == 0) return (0, "Proposal not found");
        if (block.number > p.endBlock) return (0, "Voting period ended");
        if (p.finalized) return (0, "Proposal already finalized");
        if (hasVoted[proposalId][voter]) return (0, "Already voted on this proposal");
        if (support < 1 || support > 3) return (0, "Invalid support choice (1=Yes, 2=No, 3=Abstain)");

        weight = assetToken.balanceOfAtSnapshot(voter, p.assetId, p.snapshotId);
        if (weight == 0) return (0, "No voting weight at proposal snapshot");
    }

    function _record(uint256 proposalId, address voter, uint8 support, uint256 weight) private {
        Proposal storage p = proposals[proposalId];
        hasVoted[proposalId][voter] = true;
        voteChoice[proposalId][voter] = support;
        p.totalWeightVoted += weight;

        if (support == 1) {
            p.yesVotes += weight;
        } else if (support == 2) {
            p.noVotes += weight;
        } else {
            p.abstainVotes += weight;
        }

        emit VoteCast(proposalId, voter, support, weight);
    }
}

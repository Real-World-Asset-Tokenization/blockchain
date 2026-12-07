const { expect } = require("chai");
const { ethers } = require("hardhat");
const { mine } = require("@nomicfoundation/hardhat-network-helpers");

describe("Governance: token holders vote on decisions about a property", function () {
  let assetToken, governance;
  let admin, owner, a, b, stranger, relayer;
  let chainId;

  const YES = 1, NO = 2, ABSTAIN = 3;
  const ACTIVE = 0n, PASSED = 1n, REJECTED = 2n;
  const types = { Vote: [{ name: "proposalId", type: "uint256" }, { name: "support", type: "uint8" }] };

  async function sign(signer, proposalId, support) {
    const domain = { name: "AssetGovernance", version: "1", chainId, verifyingContract: await governance.getAddress() };
    return signer.signTypedData(domain, types, { proposalId, support });
  }
  const move = (from, to, n) => assetToken.connect(from).safeTransferFrom(from.address, to.address, 1, n, "0x");
  const propose = (signer, blocks = 100) => governance.connect(signer).createProposal(1, "Renovate the hotel", blocks);

  beforeEach(async function () {
    [admin, owner, a, b, stranger, relayer] = await ethers.getSigners();
    chainId = (await ethers.provider.getNetwork()).chainId;

    const registry = await (await ethers.getContractFactory("AssetRegistry")).deploy();
    assetToken = await (await ethers.getContractFactory("AssetToken")).deploy(await registry.getAddress());
    await registry.setAssetTokenContract(await assetToken.getAddress());
    governance = await (await ethers.getContractFactory("AssetGovernance")).deploy(await assetToken.getAddress());
    await assetToken.setAuthorizedCaller(await governance.getAddress(), true);

    await registry.connect(owner).registerAsset("Hotel", "HTL", "ipfs://hotel", ethers.keccak256(ethers.toUtf8Bytes("deed")), 10000000n, 1000n);
    await registry.approveAsset(1);
    await assetToken.connect(owner).tokenize(1);
    // owner 500, a 350, b 150
    await move(owner, a, 350n);
    await move(owner, b, 150n);
  });

  it("any token holder can propose, someone without tokens cannot", async function () {
    await expect(propose(b)).to.emit(governance, "ProposalCreated");
    await expect(propose(stranger)).to.be.revertedWith("Proposer must hold asset shares");
    await expect(propose(admin)).to.be.revertedWith("Proposer must hold asset shares");
  });

  it("limits the voting time and the length of the description", async function () {
    await expect(propose(a, 216001)).to.be.revertedWith("Voting duration too long");
    await expect(governance.connect(a).createProposal(1, "x".repeat(601), 100)).to.be.revertedWith("Description too long");
  });

  it("700 yes against 300 no passes", async function () {
    await move(a, owner, 50n); // owner 550, a 300, b 150
    await move(b, owner, 150n); // owner 700, a 300
    await propose(a);
    await governance.connect(owner).castVote(1, YES);
    await governance.connect(a).castVote(1, NO);
    await governance.connect(stranger).finalizeProposal(1); // yes is over half of all tokens
    const p = await governance.getProposal(1);
    expect(p.status).to.equal(PASSED);
    expect(p.yesVotes).to.equal(700n);
    expect(p.noVotes).to.equal(300n);
  });

  it("counts signed votes submitted by anyone in one batch and skips bad ones", async function () {
    await propose(a);
    const choices = [YES, NO, YES, NO];
    const signatures = [
      await sign(owner, 1, YES),
      await sign(b, 1, NO),
      await sign(stranger, 1, YES), // no tokens
      await sign(owner, 1, NO), // owner already voted
    ];
    expect(await governance.castVotesBySig.staticCall(1, choices, signatures)).to.equal(2n);
    await governance.connect(relayer).castVotesBySig(1, choices, signatures);
    const p = await governance.getProposal(1);
    expect(p.yesVotes).to.equal(500n);
    expect(p.noVotes).to.equal(150n);
    expect(await governance.voteChoice(1, owner.address)).to.equal(BigInt(YES));
    await expect(governance.connect(owner).castVote(1, NO)).to.be.revertedWith("Already voted on this proposal");
  });

  it("a relayer cannot change a signed choice", async function () {
    await propose(a);
    // The signature says NO; submitting it as YES recovers some other address, which holds nothing.
    await governance.connect(relayer).castVotesBySig(1, [YES], [await sign(b, 1, NO)]);
    expect((await governance.getProposal(1)).totalWeightVoted).to.equal(0n);
  });

  it("does not count signed votes after the deadline", async function () {
    await propose(a, 5);
    const signature = await sign(owner, 1, YES);
    await mine(10);
    expect(await governance.castVotesBySig.staticCall(1, [YES], [signature])).to.equal(0n);
  });

  it("nobody, including the platform, can end an undecided vote early", async function () {
    await propose(a, 100);
    await governance.connect(a).castVote(1, YES); // 350 of 1000: not decided
    await expect(governance.connect(admin).finalizeProposal(1)).to.be.revertedWith("Voting still active");
    expect((await governance.getProposal(1)).status).to.equal(ACTIVE);
    await mine(101);
    await governance.finalizeProposal(1);
    expect((await governance.getProposal(1)).status).to.equal(PASSED);
    await expect(governance.finalizeProposal(1)).to.be.revertedWith("Already finalized");
  });

  it("is rejected early once at least half of all tokens say no", async function () {
    await propose(a);
    await governance.connect(owner).castVote(1, NO);
    await governance.finalizeProposal(1);
    expect((await governance.getProposal(1)).status).to.equal(REJECTED);
  });

  it("needs 20% of all tokens to take part", async function () {
    await move(b, owner, 1n); // b 149
    await propose(a, 5);
    await governance.connect(b).castVote(1, YES);
    await mine(10);
    await governance.finalizeProposal(1);
    expect((await governance.getProposal(1)).status).to.equal(REJECTED);
  });

  it("abstain counts toward the 20% but not toward yes or no", async function () {
    await move(a, stranger, 200n); // a 150, stranger 200
    await propose(a, 5);
    await governance.connect(stranger).castVote(1, ABSTAIN);
    await governance.connect(b).castVote(1, YES);
    await mine(10);
    await governance.finalizeProposal(1);
    const p = await governance.getProposal(1);
    expect(p.status).to.equal(PASSED);
    expect(p.abstainVotes).to.equal(200n);
  });

  it("uses the balances from when the proposal was made, so moved tokens cannot vote twice", async function () {
    await propose(a);
    await governance.connect(a).castVote(1, YES);
    await move(a, stranger, 350n);
    await expect(governance.connect(stranger).castVote(1, YES)).to.be.revertedWith("No voting weight at proposal snapshot");
    expect((await governance.getProposal(1)).yesVotes).to.equal(350n);
  });
});

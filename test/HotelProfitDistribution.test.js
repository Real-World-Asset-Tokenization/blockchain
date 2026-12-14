const { expect } = require("chai");
const { ethers } = require("hardhat");
const { hashLeaf, MerkleTree } = require("./helpers/merkleHelper");

/**
 * Novelty 03 - Automated Profit Distribution.
 * A hotel generates $10,000 of distributable profit; each investor's share is
 * computed from their on-chain token balance and paid out through the contract.
 */
describe("Novelty 03 - Automated Profit Distribution (hotel example)", function () {
  const ASSET_ID = 1n;
  const TOTAL_SHARES = 1000n;
  const HOLDINGS = [500n, 300n, 200n]; // investor 1..3
  const PROFIT = ethers.parseUnits("10000", 6); // $10,000 in mUSD

  let admin, investors, assetToken, paymentToken, distribution, distributionAddress;

  /** Pro-rata share from on-chain balances; rounding dust goes to the largest holder. */
  async function computePayouts() {
    const supply = await assetToken.totalShares(ASSET_ID);
    const payouts = [];
    for (const inv of investors) {
      const bal = await assetToken.balanceOf(inv.address, ASSET_ID);
      payouts.push((PROFIT * bal) / supply);
    }
    const dust = PROFIT - payouts.reduce((a, b) => a + b, 0n);
    let top = 0;
    for (let i = 1; i < payouts.length; i++) if (payouts[i] > payouts[top]) top = i;
    payouts[top] += dust;
    return payouts;
  }

  beforeEach(async function () {
    const signers = await ethers.getSigners();
    admin = signers[0];
    investors = signers.slice(1, 4);

    const registry = await (await ethers.getContractFactory("AssetRegistry")).deploy();
    assetToken = await (await ethers.getContractFactory("AssetToken")).deploy(await registry.getAddress());
    await registry.setAssetTokenContract(await assetToken.getAddress());
    paymentToken = await (await ethers.getContractFactory("MockPaymentToken")).deploy("Mock USD", "mUSD", 6);
    distribution = await (await ethers.getContractFactory("ProfitDistribution")).deploy(await assetToken.getAddress());
    distributionAddress = await distribution.getAddress();

    await registry.registerAsset(
      "Grand Hotel", "HTL-01", "ipfs://hotel.json",
      ethers.keccak256(ethers.toUtf8Bytes("hotel-deed")), 10000000n, TOTAL_SHARES
    );
    await registry.approveAsset(1);
    await assetToken.tokenizeAsset(1, admin.address);

    for (let i = 0; i < investors.length; i++) {
      await assetToken.safeTransferFrom(admin.address, investors[i].address, ASSET_ID, HOLDINGS[i], "0x");
    }
  });

  it("splits $10,000 by ownership: 50% / 30% / 20% -> $5,000 / $3,000 / $2,000", async function () {
    const payouts = await computePayouts();
    expect(payouts).to.deep.equal([
      ethers.parseUnits("5000", 6),
      ethers.parseUnits("3000", 6),
      ethers.parseUnits("2000", 6),
    ]);
    expect(payouts.reduce((a, b) => a + b, 0n)).to.equal(PROFIT);

    const chainId = (await ethers.provider.getNetwork()).chainId;
    const leaves = investors.map((inv, i) =>
      hashLeaf(chainId, distributionAddress, ASSET_ID, 1n, inv.address, payouts[i])
    );
    const tree = new MerkleTree(leaves);

    await distribution.createDistributionRound(
      ASSET_ID, tree.getRoot(), PROFIT,
      ethers.keccak256(ethers.toUtf8Bytes("hotel-Q1-report")), await paymentToken.getAddress()
    );
    await paymentToken.approve(distributionAddress, PROFIT);
    await distribution.fundDistributionRound(1n, PROFIT);
    await distribution.activateDistributionRound(1n);

    for (let i = 0; i < investors.length; i++) {
      const before = await paymentToken.balanceOf(investors[i].address);
      await distribution.connect(investors[i]).claimProfit(1n, payouts[i], tree.getProof(i));
      expect((await paymentToken.balanceOf(investors[i].address)) - before).to.equal(payouts[i]);
    }

    const round = await distribution.getRound(1n);
    expect(round.claimedAmount).to.equal(PROFIT);
    expect(await paymentToken.balanceOf(distributionAddress)).to.equal(0n);
  });
});

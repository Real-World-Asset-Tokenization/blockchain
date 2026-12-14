const { expect } = require("chai");
const { ethers } = require("hardhat");
const { hashLeaf, MerkleTree } = require("./helpers/merkleHelper");

// Once a whole-property sale is settled the tokens move to the buyer; holders claim their profit separately.
describe("Whole-property sale: token delivery to the buyer", function () {
  let registry, assetToken, mUSD, sale;
  let admin, owner, a, b, c, d, buyer, stranger;
  let chainId, holders, payouts, tree, offerId;

  const ONE = ethers.parseUnits("1", 6);
  const ASSET = 1n;
  const PRICE = 15_000_000n * ONE;
  const DURATION = 7 * 24 * 3600;

  beforeEach(async function () {
    [admin, owner, a, b, c, d, buyer, stranger] = await ethers.getSigners();
    chainId = (await ethers.provider.getNetwork()).chainId;

    registry = await (await ethers.getContractFactory("AssetRegistry")).deploy();
    assetToken = await (await ethers.getContractFactory("AssetToken")).deploy(await registry.getAddress());
    await registry.setAssetTokenContract(await assetToken.getAddress());
    mUSD = await (await ethers.getContractFactory("MockPaymentToken")).deploy("Mock USD", "mUSD", 6);
    sale = await (await ethers.getContractFactory("PropertySale")).deploy(await assetToken.getAddress());
    await assetToken.setAuthorizedCaller(await sale.getAddress(), true);

    await registry.connect(owner).registerAsset("Colombo Land", "CLD", "ipfs://colombo", ethers.keccak256(ethers.toUtf8Bytes("deed")), 10000000n, 1000n);
    await registry.approveAsset(1);
    await assetToken.connect(owner).tokenize(1);

    // owner 400, a 200, b 150, c 150, d 100
    holders = [[owner, 400n], [a, 200n], [b, 150n], [c, 150n], [d, 100n]];
    for (const [h, amt] of holders) {
      if (h !== owner) await assetToken.connect(owner).safeTransferFrom(owner.address, h.address, ASSET, amt, "0x");
    }

    await mUSD.mint(buyer.address, PRICE);
    await mUSD.connect(buyer).approve(await sale.getAddress(), PRICE);
    await sale.connect(buyer).createOffer(ASSET, await mUSD.getAddress(), PRICE, DURATION);
    offerId = 1n;

    await sale.openVoting(offerId);
    await sale.connect(owner).castVote(offerId, 1);
    await sale.connect(a).castVote(offerId, 1);
    await sale.connect(b).castVote(offerId, 1); // 400 + 200 + 150 = 75% of all tokens
    await sale.finalize(offerId);

    payouts = holders.map(([, amt]) => (PRICE * amt) / 1000n);
    const saleAddress = await sale.getAddress();
    tree = new MerkleTree(holders.map(([h], i) => hashLeaf(chainId, saleAddress, ASSET, offerId, h.address, payouts[i])));
    await sale.confirmSale(offerId, tree.getRoot());
  });


  const claim = async (i) => sale.connect(holders[i][0]).claim(offerId, payouts[i], tree.getProof(i));
  const addresses = () => holders.map(([h]) => h.address);

  it("delivers the tokens to the buyer without waiting for any holder to claim", async function () {
    expect((await sale.getOffer(offerId)).claimedAmount).to.equal(0n);
    await sale.transferTokensToBuyer(offerId, addresses());
    expect(await assetToken.balanceOf(buyer.address, ASSET)).to.equal(1000n);
    expect(await sale.tokensDelivered(offerId)).to.equal(true);
  });

  it("lets every holder claim their profit separately, after the tokens already moved", async function () {
    await sale.transferTokensToBuyer(offerId, addresses());
    for (const [h] of holders) expect(await assetToken.balanceOf(h.address, ASSET)).to.equal(0n); // no tokens left

    // each holder claims at a different time; the amount does not depend on tokens they still hold
    const before = await mUSD.balanceOf(d.address);
    await claim(4);
    expect((await mUSD.balanceOf(d.address)) - before).to.equal(payouts[4]);
    await claim(0);
    await claim(1);
    expect((await sale.getOffer(offerId)).claimedAmount).to.equal(payouts[4] + payouts[0] + payouts[1]);
    await expect(claim(4)).to.be.revertedWith("Already claimed");
    // b and c can still claim later
    await claim(2);
    await claim(3);
    expect((await sale.getOffer(offerId)).claimedAmount).to.equal(PRICE);
  });

  it("moves every holder's tokens to the buyer, then unfreezes trading", async function () {
    expect(await assetToken.transfersLocked(ASSET)).to.equal(true);

    await expect(sale.connect(stranger).transferTokensToBuyer(offerId, addresses()))
      .to.emit(sale, "SaleCompleted").withArgs(offerId, buyer.address);

    expect(await assetToken.balanceOf(buyer.address, ASSET)).to.equal(1000n);
    for (const [h] of holders) expect(await assetToken.balanceOf(h.address, ASSET)).to.equal(0n);
    expect(await sale.tokensDelivered(offerId)).to.equal(true);
    expect(await assetToken.transfersLocked(ASSET)).to.equal(false);

    // the new owner can trade again
    await assetToken.connect(buyer).safeTransferFrom(buyer.address, stranger.address, ASSET, 10n, "0x");
    await expect(sale.transferTokensToBuyer(offerId, addresses())).to.be.revertedWith("Tokens already delivered");
  });

  it("can deliver in batches and only completes when the buyer holds everything", async function () {
    await sale.transferTokensToBuyer(offerId, [owner.address, a.address]);
    expect(await assetToken.balanceOf(buyer.address, ASSET)).to.equal(600n);
    expect(await sale.tokensDelivered(offerId)).to.equal(false);
    expect(await assetToken.transfersLocked(ASSET)).to.equal(true);

    await sale.transferTokensToBuyer(offerId, [a.address, b.address, c.address, d.address]); // a already moved: skipped
    expect(await assetToken.balanceOf(buyer.address, ASSET)).to.equal(1000n);
    expect(await sale.tokensDelivered(offerId)).to.equal(true);
  });

  it("cannot be used to take tokens by anyone but the sale contract", async function () {
    await expect(assetToken.connect(stranger).transferForSale(ASSET, a.address, stranger.address))
      .to.be.revertedWith("Caller is not an authorized sale contract");
    await expect(assetToken.connect(admin).transferForSale(ASSET, a.address, admin.address))
      .to.be.revertedWith("Caller is not an authorized sale contract"); // not even the owner
  });
});

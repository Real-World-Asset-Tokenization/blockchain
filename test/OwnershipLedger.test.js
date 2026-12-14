const { expect } = require("chai");
const { ethers } = require("hardhat");
const { pathToFileURL } = require("url");
const path = require("path");

// Drives the backend ledger service against real contracts on the in-process Hardhat chain.
describe("Ownership ledger: tracking and transaction verification", function () {
  let ledger, chain, assetToken, admin, alice, bob, carol, transferTx;

  before(async function () {
    ledger = await import(pathToFileURL(path.join(__dirname, "../../asset-tokenization-backend/src/services/ownershipLedgerService.js")).href);

    [admin, alice, bob, carol] = await ethers.getSigners();
    const registry = await (await ethers.getContractFactory("AssetRegistry")).deploy();
    assetToken = await (await ethers.getContractFactory("AssetToken")).deploy(await registry.getAddress());
    await registry.setAssetTokenContract(await assetToken.getAddress());

    await registry.connect(alice).registerAsset("Test House", "TH-1", "ipfs://x", ethers.id("deed"), 10000000n, 100n);
    await registry.connect(admin).approveAsset(1);
    await assetToken.connect(alice).tokenize(1); // Alice owns 100

    transferTx = await assetToken.connect(alice).safeTransferFrom(alice.address, bob.address, 1, 20, "0x"); // Alice -> Bob 20
    await assetToken.connect(bob).safeTransferFrom(bob.address, carol.address, 1, 5, "0x");

    chain = {
      provider: ethers.provider,
      assetToken,
      addresses: { AssetToken: await assetToken.getAddress() },
      chainId: 31337,
      destroy() {},
    };
  });

  it("rebuilds current owners from chain events and matches the contract", async function () {
    const l = await ledger.getAssetLedger(1, chain);
    const bal = Object.fromEntries(l.holders.map((h) => [h.address, h.balance]));
    expect(bal).to.deep.equal({ [alice.address.toLowerCase()]: "80", [bob.address.toLowerCase()]: "15", [carol.address.toLowerCase()]: "5" });
    expect(l.holders.every((h) => h.verified)).to.equal(true);
    expect(l.transactionCount).to.equal(3); // mint + 2 transfers
    expect(l.checks).to.deep.equal({ balancesMatchChain: true, supplyConserved: true, hashChainValid: true, noOverspend: true });
    expect(l.verified).to.equal(true);
  });

  it("returns a single wallet's history", async function () {
    const h = await ledger.getWalletHistory(1, bob.address, chain);
    expect(h.balance).to.equal("15");
    expect(h.entries.map((e) => e.type)).to.deep.equal(["Transfer", "Transfer"]);
  });

  it("verifies a real transfer transaction and records it in the ledger", async function () {
    const v = await ledger.verifyTransaction(transferTx.hash, chain);
    expect(v.found && v.success && v.verified).to.equal(true);
    expect(v.transfers).to.have.length(1);
    expect(v.transfers[0]).to.include({ type: "Transfer", amount: "20", recorded: true, ledgerSeq: 2 });
  });

  it("does not verify a transaction that moved no property tokens", async function () {
    const tx = await admin.sendTransaction({ to: bob.address, value: 1n });
    const v = await ledger.verifyTransaction(tx.hash, chain);
    expect(v.found).to.equal(true);
    expect(v.touchesAssetToken).to.equal(false);
    expect(v.verified).to.equal(false);
  });

  it("reports an unknown transaction as not found", async function () {
    const v = await ledger.verifyTransaction(ethers.id("nope"), chain);
    expect(v.found).to.equal(false);
  });
});

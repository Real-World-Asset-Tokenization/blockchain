/**
 * Replaces only the PropertySale contract on a running chain, so tokenized properties, balances,
 * trades and governance stay as they are. Use it to apply new sale-vote rules
 * (75% of all tokens, fixed 7-day voting period, Companies Act No. 7 of 2007, Section 143).
 *
 *   npx hardhat run scripts/upgradeSale.js --network sepolia
 *
 * It refuses to run while an offer on the old contract is in Voting or Approved, because the old
 * contract is the only one that can unfreeze that property's transfers. Finish or cancel those
 * offers first. Offers that are still Pending keep their escrow: their buyers can call
 * withdrawOffer on the old contract at any time. The apps only show offers on the new contract.
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const FILE = path.join(__dirname, "../deployments/deployedContracts.json");
const STATUS = ["None", "Pending", "Voting", "Approved", "Rejected", "Settled", "Cancelled"];

async function main() {
  const data = JSON.parse(fs.readFileSync(FILE, "utf8"));
  const { chainId } = await hre.ethers.provider.getNetwork();
  if (Number(chainId) !== Number(data.chainId)) {
    throw new Error(`The deployment file is for chain ${data.chainId}, but this network is ${chainId}`);
  }

  const [signer] = await hre.ethers.getSigners();
  const token = await hre.ethers.getContractAt(data.contracts.AssetToken.abi, data.contracts.AssetToken.address);
  if ((await token.owner()) !== signer.address) throw new Error(`${signer.address} does not own AssetToken`);

  const oldAddress = data.contracts.PropertySale.address;
  const old = await hre.ethers.getContractAt(data.contracts.PropertySale.abi, oldAddress);
  const last = Number(await old.nextOfferId()) - 1;
  const live = [];
  const pending = [];
  for (let id = 1; id <= last; id++) {
    const status = STATUS[Number((await old.getOffer(id)).status)];
    if (status === "Voting" || status === "Approved") live.push(`#${id} (${status})`);
    if (status === "Pending") pending.push(`#${id}`);
  }
  if (live.length) throw new Error(`Old offers still live: ${live.join(", ")}. Finalize/cancel them first.`);
  if (pending.length) console.log(`Note: pending offers ${pending.join(", ")} stay on the old contract; buyers can withdraw their escrow there.`);

  const sale = await (await hre.ethers.getContractFactory("PropertySale")).deploy(data.contracts.AssetToken.address);
  await sale.waitForDeployment();
  const address = await sale.getAddress();
  console.log(`PropertySale deployed: ${address}`);
  await (await token.setAuthorizedCaller(address, true)).wait();

  const abi = JSON.parse(fs.readFileSync(path.join(__dirname, "../artifacts/contracts/PropertySale.sol/PropertySale.json"))).abi;
  data.previousPropertySales = [...(data.previousPropertySales || []), oldAddress];
  data.contracts.PropertySale = { address, abi };
  data.deployedAt = new Date().toISOString();

  const dirs = [
    path.join(__dirname, "../deployments"),
    path.join(__dirname, "../../shared/deployments"),
    path.join(__dirname, "../../asset-tokenization-frontend/src/contracts"),
    path.join(__dirname, "../../asset-tokenization-backend/src/contracts"),
  ];
  for (const dir of dirs) {
    fs.mkdirSync(dir, { recursive: true });
    for (const name of ["deployedContracts.json", `${data.network === "hardhat" ? "localhost" : data.network}.json`]) {
      fs.writeFileSync(path.join(dir, name), JSON.stringify(data, null, 2));
    }
  }
  const abiDir = path.join(__dirname, "../../shared/abi");
  fs.mkdirSync(abiDir, { recursive: true });
  fs.writeFileSync(path.join(abiDir, "PropertySale.json"), JSON.stringify({ contractName: "PropertySale", abi }, null, 2));

  await (await token.setAuthorizedCaller(oldAddress, false)).wait();
  console.log(`Done. Old contract ${oldAddress} can no longer lock transfers. Restart the backend and frontend.`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

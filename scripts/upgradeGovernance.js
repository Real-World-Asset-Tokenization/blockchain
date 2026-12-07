/**
 * Replaces only the AssetGovernance contract on a running chain, so tokenized properties, balances,
 * trades and sales stay as they are.
 *
 *   npx hardhat run scripts/upgradeGovernance.js --network sepolia
 *
 * The new contract is allowed to take balance snapshots and the old one loses that permission.
 * Proposals made on the old contract are no longer shown by the apps.
 */
const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

const FILE = path.join(__dirname, "../deployments/deployedContracts.json");

async function main() {
  const data = JSON.parse(fs.readFileSync(FILE, "utf8"));
  const { chainId } = await hre.ethers.provider.getNetwork();
  if (Number(chainId) !== Number(data.chainId)) {
    throw new Error(`The deployment file is for chain ${data.chainId}, but this network is ${chainId}`);
  }

  const [signer] = await hre.ethers.getSigners();
  const token = await hre.ethers.getContractAt(data.contracts.AssetToken.abi, data.contracts.AssetToken.address);
  if ((await token.owner()) !== signer.address) throw new Error(`${signer.address} does not own AssetToken`);

  const oldAddress = data.contracts.AssetGovernance.address;
  const old = await hre.ethers.getContractAt(data.contracts.AssetGovernance.abi, oldAddress);
  const oldProposals = Number(await old.nextProposalId()) - 1;
  if (oldProposals > 0) console.log(`Note: ${oldProposals} proposal(s) on the old contract will no longer be shown.`);

  const governance = await (await hre.ethers.getContractFactory("AssetGovernance")).deploy(data.contracts.AssetToken.address);
  await governance.waitForDeployment();
  const address = await governance.getAddress();
  console.log(`AssetGovernance deployed: ${address}`);
  await (await token.setAuthorizedCaller(address, true)).wait();

  const abi = JSON.parse(fs.readFileSync(path.join(__dirname, "../artifacts/contracts/AssetGovernance.sol/AssetGovernance.json"))).abi;
  data.contracts.AssetGovernance = { address, abi };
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
  fs.writeFileSync(path.join(abiDir, "AssetGovernance.json"), JSON.stringify({ contractName: "AssetGovernance", abi }, null, 2));

  await (await token.setAuthorizedCaller(oldAddress, false)).wait();
  console.log(`Done. Old contract ${oldAddress} can no longer take snapshots. Restart the backend.`);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

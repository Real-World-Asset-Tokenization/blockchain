// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";

/**
 * @title IAssetToken
 * @dev Shared interface for fractional real-world asset tokens.
 * Used by Marketplace, Governance, and Profit Distribution modules.
 */
interface IAssetToken is IERC1155 {
    event AssetTokenized(
        uint256 indexed assetId,
        address indexed issuer,
        uint256 totalShares,
        string metadataURI
    );

    event SnapshotCreated(
        uint256 indexed assetId,
        uint256 indexed snapshotId,
        uint256 blockNumber
    );

    function tokenizeAsset(uint256 assetId, address recipient) external returns (bool);
    function tokenize(uint256 assetId) external returns (bool);
    function tokenizeAssetByOwner(uint256 assetId) external returns (bool);
    function totalShares(uint256 assetId) external view returns (uint256);
    function isTokenized(uint256 assetId) external view returns (bool);
    function getAssetRegistry() external view returns (address);
    function getInitialReferencePrice(uint256 assetId) external view returns (uint256);

    // Freezes holder-to-holder transfers of an asset while a full-property sale vote runs
    function setTransfersLocked(uint256 assetId, bool locked) external;
    function transfersLocked(uint256 assetId) external view returns (bool);

    // Moves a holder's whole balance to the buyer once a whole-property sale has been paid out
    function transferForSale(uint256 assetId, address from, address to) external returns (uint256 moved);

    // Snapshot mechanism for Governance & Profit Distribution modules
    function createSnapshot(uint256 assetId) external returns (uint256);
    function balanceOfAtSnapshot(
        address account,
        uint256 assetId,
        uint256 snapshotId
    ) external view returns (uint256);
}

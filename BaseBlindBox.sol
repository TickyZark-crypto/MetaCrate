// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title BaseBlindBox
/// @notice ETH-settled blind-box NFT factory, vault, recycle, burn and marketplace contract.
/// @dev This optimized MVP keeps item metadata for the frontend and returns the item URI from tokenURI.
///      Randomness uses block values and is NOT suitable for high-value production use.
contract BaseBlindBox is ERC721, Ownable, ReentrancyGuard {
    uint256 public constant DENOMINATOR = 10_000_000_000;

    uint256 public nextSeriesId = 1;
    uint256 public nextTokenId = 1;

    struct Series {
        address creator;
        string coverURI;
        string title;
        string description;
        uint96 price;
        uint96 recyclePrice;
        uint256 maxSupply;
        bool published;
        bool deleted;
        uint256 totalWeight;
        uint256 liveSupply;
        uint256 createdAt;
    }

    struct Item {
        string imageURI;
        string title;
        string description;
        uint64 weight;
    }

    struct TokenInfo {
        uint256 seriesId;
        uint256 itemIndex;
    }

    struct Listing {
        address seller;
        uint96 price;
        bool active;
    }

    error NotSeriesCreator();
    error SeriesNotFound();
    error SeriesWasDeleted();
    error PriceIsZero();
    error RecyclePriceTooHigh();
    error AmountTooLarge();
    error MaxSupplyIsZero();
    error MaxSupplyReached();
    error AlreadyPublished();
    error WeightTooLow();
    error WeightTooHigh();
    error TotalWeightOverflow();
    error NeedAtLeastTwoItems();
    error ProbabilityTotalNotFull();
    error NftStillExists();
    error NotPublished();
    error WrongEthAmount();
    error NotTokenOwner();
    error VaultInsufficient();
    error AlreadyListed();
    error NotListed();
    error NotSeller();
    error NoEthToWithdraw();
    error EthTransferFailed();
    error NoItemPicked();

    mapping(uint256 => Series) public series;
    mapping(uint256 => Item[]) private seriesItems;
    mapping(uint256 => TokenInfo) public tokenInfo;
    mapping(uint256 => uint256) public vaultBalance;
    mapping(address => uint256) public pendingEth;
    mapping(uint256 => Listing) public listings;

    event SeriesCreated(uint256 indexed seriesId, address indexed creator);
    event ItemAdded(uint256 indexed seriesId, uint256 indexed itemIndex, uint64 weight);
    event SeriesPublished(uint256 indexed seriesId);
    event SeriesDeleted(uint256 indexed seriesId, uint256 remainingVaultToCreator);

    event BoxDrawn(
        address indexed player,
        uint256 indexed seriesId,
        uint256 indexed tokenId,
        uint256 itemIndex,
        uint256 price,
        uint256 recycleBacking
    );

    event Recycled(address indexed user, uint256 indexed tokenId, uint256 amount);

    /// @notice Destroying an NFT does not pay the player. The NFT's recycle backing is moved from vault to creator pending ETH.
    event Destroyed(address indexed user, uint256 indexed tokenId, uint256 creatorClaimedAmount);

    event Listed(uint256 indexed tokenId, address indexed seller, uint256 price);
    event ListingCancelled(uint256 indexed tokenId);
    event Purchased(uint256 indexed tokenId, address indexed buyer, address indexed seller, uint256 price);
    event Withdrawn(address indexed account, uint256 amount);

    constructor() ERC721("MetaCrate", "MCRATE") Ownable(msg.sender) {}

    modifier onlySeriesCreator(uint256 seriesId) {
        if (series[seriesId].creator != msg.sender) revert NotSeriesCreator();
        _;
    }

    modifier seriesExists(uint256 seriesId) {
        if (series[seriesId].creator == address(0)) revert SeriesNotFound();
        if (series[seriesId].deleted) revert SeriesWasDeleted();
        _;
    }

    function createSeries(
        string calldata coverURI,
        string calldata title,
        string calldata description,
        uint256 price,
        uint256 recyclePrice,
        uint256 maxSupply
    ) external returns (uint256 seriesId) {
        if (price == 0) revert PriceIsZero();
        if (recyclePrice > price) revert RecyclePriceTooHigh();
        if (price > type(uint96).max || recyclePrice > type(uint96).max) revert AmountTooLarge();
        if (maxSupply == 0) revert MaxSupplyIsZero();

        seriesId = nextSeriesId++;
        series[seriesId] = Series({
            creator: msg.sender,
            coverURI: coverURI,
            title: title,
            description: description,
            price: uint96(price),
            recyclePrice: uint96(recyclePrice),
            maxSupply: maxSupply,
            published: false,
            deleted: false,
            totalWeight: 0,
            liveSupply: 0,
            createdAt: block.timestamp
        });

        emit SeriesCreated(seriesId, msg.sender);
    }

    function addItem(
        uint256 seriesId,
        string calldata imageURI,
        string calldata title,
        string calldata description,
        uint64 weight
    ) external seriesExists(seriesId) onlySeriesCreator(seriesId) {
        Series storage s = series[seriesId];

        if (s.published) revert AlreadyPublished();
        if (weight == 0) revert WeightTooLow();
        if (weight >= DENOMINATOR) revert WeightTooHigh();
        if (s.totalWeight + weight > DENOMINATOR) revert TotalWeightOverflow();

        seriesItems[seriesId].push(Item({
            imageURI: imageURI,
            title: title,
            description: description,
            weight: weight
        }));

        s.totalWeight += weight;
        emit ItemAdded(seriesId, seriesItems[seriesId].length - 1, weight);
    }

    function publishSeries(uint256 seriesId)
        external
        seriesExists(seriesId)
        onlySeriesCreator(seriesId)
    {
        Series storage s = series[seriesId];

        if (s.published) revert AlreadyPublished();
        if (seriesItems[seriesId].length < 2) revert NeedAtLeastTwoItems();
        if (s.totalWeight != DENOMINATOR) revert ProbabilityTotalNotFull();

        s.published = true;
        emit SeriesPublished(seriesId);
    }

    function deleteSeries(uint256 seriesId)
        external
        seriesExists(seriesId)
        onlySeriesCreator(seriesId)
        nonReentrant
    {
        Series storage s = series[seriesId];
        if (s.liveSupply != 0) revert NftStillExists();

        uint256 remainingVault = vaultBalance[seriesId];
        s.deleted = true;
        s.published = false;
        vaultBalance[seriesId] = 0;

        if (remainingVault != 0) pendingEth[s.creator] += remainingVault;
        emit SeriesDeleted(seriesId, remainingVault);
    }

    function draw(uint256 seriesId)
        external
        payable
        nonReentrant
        seriesExists(seriesId)
        returns (uint256 tokenId, uint256 itemIndex)
    {
        Series storage s = series[seriesId];

        if (!s.published) revert NotPublished();
        if (msg.value != s.price) revert WrongEthAmount();
        if (s.liveSupply >= s.maxSupply) revert MaxSupplyReached();

        tokenId = nextTokenId++;
        itemIndex = _pickItem(seriesId, tokenId);

        uint256 recycleBacking = s.recyclePrice;
        uint256 creatorCut = msg.value - recycleBacking;

        s.liveSupply += 1;
        vaultBalance[seriesId] += recycleBacking;
        if (creatorCut != 0) pendingEth[s.creator] += creatorCut;

        tokenInfo[tokenId] = TokenInfo({seriesId: seriesId, itemIndex: itemIndex});
        _safeMint(msg.sender, tokenId);

        emit BoxDrawn(msg.sender, seriesId, tokenId, itemIndex, msg.value, recycleBacking);
    }

    function recycle(uint256 tokenId) external nonReentrant {
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        TokenInfo memory info = tokenInfo[tokenId];
        Series storage s = series[info.seriesId];
        uint256 amount = s.recyclePrice;

        if (vaultBalance[info.seriesId] < amount) revert VaultInsufficient();

        vaultBalance[info.seriesId] -= amount;
        s.liveSupply -= 1;
        delete tokenInfo[tokenId];
        _burn(tokenId);

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert EthTransferFailed();

        emit Recycled(msg.sender, tokenId, amount);
    }

    /// @notice Destroy an NFT without player refund. The NFT's recycle backing goes to the series creator's withdrawable balance.
    function destroy(uint256 tokenId) external nonReentrant {
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();

        TokenInfo memory info = tokenInfo[tokenId];
        Series storage s = series[info.seriesId];
        uint256 amount = s.recyclePrice;

        if (vaultBalance[info.seriesId] < amount) revert VaultInsufficient();

        vaultBalance[info.seriesId] -= amount;
        s.liveSupply -= 1;
        s.maxSupply -= 1;
        if (amount != 0) pendingEth[s.creator] += amount;

        delete tokenInfo[tokenId];
        _burn(tokenId);

        emit Destroyed(msg.sender, tokenId, amount);
    }

    function listToken(uint256 tokenId, uint256 price) external nonReentrant {
        if (price == 0) revert PriceIsZero();
        if (price > type(uint96).max) revert AmountTooLarge();
        if (ownerOf(tokenId) != msg.sender) revert NotTokenOwner();
        if (listings[tokenId].active) revert AlreadyListed();

        _transfer(msg.sender, address(this), tokenId);
        listings[tokenId] = Listing({seller: msg.sender, price: uint96(price), active: true});
        emit Listed(tokenId, msg.sender, price);
    }

    function cancelListing(uint256 tokenId) external nonReentrant {
        Listing memory l = listings[tokenId];
        if (!l.active) revert NotListed();
        if (l.seller != msg.sender) revert NotSeller();

        delete listings[tokenId];
        _transfer(address(this), msg.sender, tokenId);
        emit ListingCancelled(tokenId);
    }

    function buy(uint256 tokenId) external payable nonReentrant {
        Listing memory l = listings[tokenId];
        if (!l.active) revert NotListed();
        if (msg.value != l.price) revert WrongEthAmount();

        delete listings[tokenId];
        pendingEth[l.seller] += msg.value;
        _transfer(address(this), msg.sender, tokenId);

        emit Purchased(tokenId, msg.sender, l.seller, msg.value);
    }

    function withdrawEth() external nonReentrant {
        uint256 amount = pendingEth[msg.sender];
        if (amount == 0) revert NoEthToWithdraw();

        pendingEth[msg.sender] = 0;
        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert EthTransferFailed();

        emit Withdrawn(msg.sender, amount);
    }

    function getItem(uint256 seriesId, uint256 itemIndex) external view returns (Item memory) {
        return seriesItems[seriesId][itemIndex];
    }

    function getItemsLength(uint256 seriesId) external view returns (uint256) {
        return seriesItems[seriesId].length;
    }

    /// @dev Size-optimized tokenURI: returns the item URI directly. The frontend still reads title/description/image via getItem().
    ///      For marketplace-friendly metadata, upload a JSON metadata file and use that IPFS URI as imageURI/item URI.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        TokenInfo memory info = tokenInfo[tokenId];
        return seriesItems[info.seriesId][info.itemIndex].imageURI;
    }

    function _pickItem(uint256 seriesId, uint256 nonce) internal view returns (uint256) {
        uint256 r = uint256(
            keccak256(
                abi.encodePacked(
                    block.prevrandao,
                    block.timestamp,
                    blockhash(block.number - 1),
                    msg.sender,
                    nonce
                )
            )
        ) % DENOMINATOR;

        uint256 acc;
        Item[] storage items = seriesItems[seriesId];
        uint256 len = items.length;

        for (uint256 i; i < len; ) {
            acc += items[i].weight;
            if (r < acc) return i;
            unchecked { ++i; }
        }

        revert NoItemPicked();
    }
}

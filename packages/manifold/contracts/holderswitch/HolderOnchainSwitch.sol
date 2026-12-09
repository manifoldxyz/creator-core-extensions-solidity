// SPDX-License-Identifier: MIT
pragma solidity 0.8.17;

interface IOwnerOf {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/**
 * @title HolderOnchainSwitch
 * @notice Metadata contract for an ERC-721 Manifold Lazy Claim V8 page (Studio artwork type "Onchain",
 * StorageProtocol.ADDRESS). The claim's tokenURI calls `tokenURI(creatorContract, tokenId,
 * instanceId, mintOrder)` here.
 *
 * - Every token starts on its off-chain metadata (OFFCHAIN_URI, e.g. an Arweave JSON).
 * - The current holder of a token can switch that token to fully on-chain metadata: a JSON whose
 *   image (a small thumbnail) and animation_url (the self-contained HTML piece) are stored in this
 *   contract. One-way, per token, holder pays the gas. The switch stays with the token on transfer.
 * - Both files are pinned at deploy by keccak256 and length. The first switch must send exactly
 *   those bytes; they are stored once (SSTORE2-style code chunks). Later switches send empty bytes
 *   (any bytes sent once the art is stored are ignored). `storeArt` lets anyone store the pinned
 *   bytes ahead of the first switch.
 * - tokenURI reverts for any creator contract other than CREATOR_CONTRACT, so a contract deployed
 *   for the wrong creator contract fails Studio's Check contract.
 * - The on-chain JSON is data:application/json;utf8 with name, description, attributes, image
 *   (base64) and animation_url (base64).
 * - No owner, no admin, no ETH, not upgradeable. The creator can still repoint the claim's
 *   metadata on the claim itself; that is outside this contract.
 *
 * @dev Size limits (measured 2026-12-09 on a mainnet fork with 32,582 bytes of art). Storing costs
 * about 224 gas per byte in one transaction, and mainnet caps a transaction at 16,777,216 gas
 * (EIP-7825), so both files together can be at most about 74 KB. After Glamsterdam (EIP-8037), code
 * costs 1,530 state gas per byte. State gas is outside the 16,777,216 cap, but the whole store must
 * still fit in one block: about 51.5M gas for this art, or at most about 37 KB at a 60M block gas
 * limit. A tokenURI read of a switched token costs about 2.6M gas, mostly base64. That is about
 * 80 gas per byte at this size, rising toward 150 gas per byte at 100 KB as memory cost grows. All of
 * this is well inside the 50M eth_call cap of public RPCs.
 */
contract HolderOnchainSwitch {
    error NotHolder();
    error AlreadyOnchain();
    error ArtNotStored();
    error ArtAlreadyStored();
    error WrongArt();
    error StoreFailed();
    error WrongCreatorContract();

    event ArtStored(address indexed by, uint256 imageLength, uint256 animationLength);
    event SwitchedOnchain(uint256 indexed tokenId, address indexed holder);

    /// EIP-170 code size limit minus the leading STOP byte.
    uint256 private constant CHUNK = 24575;

    address public immutable CREATOR_CONTRACT;
    bytes32 public immutable IMAGE_HASH;
    uint256 public immutable IMAGE_LENGTH;
    bytes32 public immutable ANIMATION_HASH;
    uint256 public immutable ANIMATION_LENGTH;

    string public OFFCHAIN_URI;
    string public NAME;
    string public DESCRIPTION;
    string public IMAGE_MIME_TYPE;

    address[] private _imageChunks;
    address[] private _animationChunks;
    /// One bit per token id, 256 per slot: a later switch flips a bit in an already-written slot.
    mapping(uint256 => uint256) private _onchainBits;

    /**
     * @param creatorContract the ERC-721 creator contract the claim mints on
     * @param offchainUri     full metadata URI every token starts on (e.g. https://arweave.net/<id>)
     * @param imageHash       keccak256 of the thumbnail bytes
     * @param imageLength     length of the thumbnail in bytes
     * @param imageMimeType   e.g. image/png
     * @param animationHash   keccak256 of the HTML piece
     * @param animationLength length of the HTML piece in bytes
     * @param name_           token name
     * @param description_    token description
     * @dev name_ and description_ go into a utf8 data URI unescaped, so quotes, backslashes, control
     * characters, '#' and '%' are refused. imageMimeType must be a lowercase type/subtype.
     * offchainUri must not be empty.
     */
    constructor(
        address creatorContract,
        string memory offchainUri,
        bytes32 imageHash,
        uint256 imageLength,
        string memory imageMimeType,
        bytes32 animationHash,
        uint256 animationLength,
        string memory name_,
        string memory description_
    ) {
        require(creatorContract != address(0) && imageLength != 0 && animationLength != 0, "bad args");
        require(bytes(offchainUri).length != 0, "bad args");
        require(_uriSafe(name_) && _uriSafe(description_), "unsafe text");
        require(_mimeSafe(imageMimeType), "unsafe mime");
        CREATOR_CONTRACT = creatorContract;
        OFFCHAIN_URI = offchainUri;
        IMAGE_HASH = imageHash;
        IMAGE_LENGTH = imageLength;
        IMAGE_MIME_TYPE = imageMimeType;
        ANIMATION_HASH = animationHash;
        ANIMATION_LENGTH = animationLength;
        NAME = name_;
        DESCRIPTION = description_;
    }

    // ------------------------------------------------------------------ writes

    /// Switch `tokenId` to on-chain metadata. The first switch passes the pinned thumbnail and HTML;
    /// later switches pass empty bytes (0x, 0x).
    function goOnchain(uint256 tokenId, bytes calldata image_, bytes calldata animation_) external {
        if (IOwnerOf(CREATOR_CONTRACT).ownerOf(tokenId) != msg.sender) revert NotHolder();
        if (isOnchain(tokenId)) revert AlreadyOnchain();
        // Once the art is stored, passed bytes are ignored: a switch raced by storeArt still succeeds.
        if (_animationChunks.length == 0) _store(image_, animation_);
        _onchainBits[tokenId >> 8] |= 1 << (tokenId & 0xff);
        emit SwitchedOnchain(tokenId, msg.sender);
    }

    /// Store the pinned files without switching a token. Anyone may call it, once.
    function storeArt(bytes calldata image_, bytes calldata animation_) external {
        if (_animationChunks.length != 0) revert ArtAlreadyStored();
        _store(image_, animation_);
    }

    function _store(bytes calldata image_, bytes calldata animation_) private {
        if (image_.length != IMAGE_LENGTH || keccak256(image_) != IMAGE_HASH) revert WrongArt();
        if (animation_.length != ANIMATION_LENGTH || keccak256(animation_) != ANIMATION_HASH) revert WrongArt();
        _writeChunks(_imageChunks, image_);
        _writeChunks(_animationChunks, animation_);
        emit ArtStored(msg.sender, image_.length, animation_.length);
    }

    function _writeChunks(address[] storage dst, bytes calldata data) private {
        uint256 n = (data.length + CHUNK - 1) / CHUNK;
        for (uint256 i; i < n; ++i) {
            uint256 start = i * CHUNK;
            uint256 end = start + CHUNK > data.length ? data.length : start + CHUNK;
            dst.push(_write(data[start:end]));
        }
    }

    /// Deploys `data` as the code of a new contract, behind a STOP byte so it can't be called.
    function _write(bytes calldata data) private returns (address pointer) {
        bytes memory init = abi.encodePacked(hex"61", uint16(data.length + 1), hex"80600a3d393df300", data);
        assembly {
            pointer := create(0, add(init, 32), mload(init))
        }
        if (pointer == address(0)) revert StoreFailed();
    }

    // ------------------------------------------------------------------ reads

    /// True once `tokenId` has been switched on-chain.
    function isOnchain(uint256 tokenId) public view returns (bool) {
        return _onchainBits[tokenId >> 8] & (1 << (tokenId & 0xff)) != 0;
    }

    function artStored() public view returns (bool) {
        return _animationChunks.length != 0;
    }

    function chunks() external view returns (address[] memory imageChunks, address[] memory animationChunks) {
        return (_imageChunks, _animationChunks);
    }

    /// The stored thumbnail bytes.
    function image() public view returns (bytes memory) {
        return _read(_imageChunks, IMAGE_LENGTH);
    }

    /// The stored HTML bytes.
    function animation() public view returns (bytes memory) {
        return _read(_animationChunks, ANIMATION_LENGTH);
    }

    function _read(address[] storage ptrs, uint256 length) private view returns (bytes memory out) {
        if (ptrs.length == 0) revert ArtNotStored();
        out = new bytes(length);
        uint256 offset;
        for (uint256 i; i < ptrs.length; ++i) {
            address p = ptrs[i];
            uint256 size = p.code.length - 1;
            assembly {
                extcodecopy(p, add(add(out, 32), offset), 1, size)
            }
            offset += size;
        }
    }

    /// Called by the Lazy Claim V8 extension (IERC721LazyPayableClaimMetadata).
    function tokenURI(address creatorContract, uint256 tokenId, uint256, uint24) external view returns (string memory) {
        // Reverting for any other creator contract makes Studio's Check contract fail when this was
        // deployed for the wrong one, instead of passing on the off-chain URI.
        if (creatorContract != CREATOR_CONTRACT) revert WrongCreatorContract();
        if (!isOnchain(tokenId)) return OFFCHAIN_URI;
        return onchainURI();
    }

    /// The fully on-chain token URI a switched token returns.
    function onchainURI() public view returns (string memory) {
        return string(
            abi.encodePacked(
                'data:application/json;utf8,{"name":"',
                NAME,
                '","description":"',
                DESCRIPTION,
                '","attributes":[],"image":"data:',
                IMAGE_MIME_TYPE,
                ";base64,",
                _base64(image()),
                '","animation_url":"data:text/html;base64,',
                _base64(animation()),
                '"}'
            )
        );
    }

    /// True if `s` can sit inside a JSON string inside a utf8 data URI without escaping.
    function _uriSafe(string memory s) private pure returns (bool) {
        bytes memory b = bytes(s);
        for (uint256 i; i < b.length; ++i) {
            bytes1 c = b[i];
            if (c < 0x20 || c == 0x7f || c == '"' || c == "\\" || c == "#" || c == "%") return false;
        }
        return true;
    }

    /// True if `s` is type/subtype: one '/' (not first or last), otherwise only [a-z0-9.+-].
    function _mimeSafe(string memory s) private pure returns (bool) {
        bytes memory b = bytes(s);
        uint256 slashes;
        for (uint256 i; i < b.length; ++i) {
            bytes1 c = b[i];
            if (c == "/") {
                if (i == 0 || i == b.length - 1) return false;
                ++slashes;
            } else if (!((c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "." || c == "+" || c == "-")) {
                return false;
            }
        }
        return slashes == 1;
    }

    /// Base64 (RFC 4648, padded). From solady's Base64.encode (MIT), standard alphabet only.
    function _base64(bytes memory data) private pure returns (string memory result) {
        assembly {
            let dataLength := mload(data)
            if dataLength {
                let encodedLength := shl(2, div(add(dataLength, 2), 3))
                result := mload(0x40)
                mstore(0x1f, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef")
                mstore(0x3f, "ghijklmnopqrstuvwxyz0123456789+/")
                let ptr := add(result, 0x20)
                let end := add(ptr, encodedLength)
                let dataEnd := add(add(0x20, data), dataLength)
                let dataEndValue := mload(dataEnd) // cache the word after the data
                mstore(dataEnd, 0x00) // and zero it, so the last group has no dirty bits
                for {} 1 {} {
                    data := add(data, 3)
                    let input := mload(data)
                    mstore8(0, mload(and(shr(18, input), 0x3F)))
                    mstore8(1, mload(and(shr(12, input), 0x3F)))
                    mstore8(2, mload(and(shr(6, input), 0x3F)))
                    mstore8(3, mload(and(input, 0x3F)))
                    mstore(ptr, mload(0x00))
                    ptr := add(ptr, 4)
                    if iszero(lt(ptr, end)) { break }
                }
                mstore(dataEnd, dataEndValue)
                mstore(0x40, add(end, 0x20))
                let o := div(2, mod(dataLength, 3))
                mstore(sub(ptr, o), shl(240, 0x3d3d))
                mstore(result, encodedLength)
                mstore(end, 0)
            }
        }
    }
}

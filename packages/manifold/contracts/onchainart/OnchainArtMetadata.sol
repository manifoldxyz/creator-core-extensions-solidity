// SPDX-License-Identifier: MIT
pragma solidity 0.8.17;

/// The one call this contract makes on Manifold's AdminControl (inlined so the file compiles alone in Remix).
interface ICreatorAdmin {
    function isAdmin(address admin) external view returns (bool);
}

/**
 * @title OnchainArtMetadata
 * @notice Metadata contract for an ERC-721 or ERC-1155 Manifold Lazy Claim V8 page (Studio artwork
 * type "Onchain", StorageProtocol.ADDRESS). The claim's tokenURI calls `tokenURI(creatorContract,
 * tokenId, instanceId, mintOrder)` (ERC-721) or `tokenURI(creatorContract, tokenId, instanceId)`
 * (ERC-1155) here, and every token gets the same fully on-chain metadata from mint.
 *
 * - The constructor stores two files: a thumbnail (`image`) and a self-contained HTML piece
 *   (`animation_url`), as SSTORE2-style code chunks.
 * - An owner or admin of the creator contract can write more chunks (`writeChunk`) and set which
 *   chunks make up a file, in order (`setChunks`): append, replace one chunk, or replace the whole
 *   file. The swap is one transaction, so tokens never show a half-written file.
 * - tokenURI returns data:application/json;utf8 with name, description, attributes, image (base64)
 *   and animation_url (base64).
 * - tokenURI reverts for any creator contract other than CREATOR_CONTRACT, so a contract deployed
 *   for the wrong creator contract fails Studio's Check contract.
 * - No ETH, not upgradeable. Only creator contract admins can change the files.
 */
contract OnchainArtMetadata {
    error WrongCreatorContract();
    error StoreFailed();
    error BadChunk();

    enum File {
        IMAGE,
        ANIMATION
    }

    event ChunkWritten(address indexed pointer, uint256 size);
    event ChunksSet(File indexed file, uint256 chunkCount, uint256 length);

    /// EIP-170 code size limit minus the leading STOP byte.
    uint256 private constant CHUNK = 24575;

    address public immutable CREATOR_CONTRACT;
    uint256 public imageLength;
    uint256 public animationLength;

    string public NAME;
    string public DESCRIPTION;
    string public IMAGE_MIME_TYPE;

    address[] private _imageChunks;
    address[] private _animationChunks;

    /**
     * @param creatorContract the creator contract the claim mints on
     * @param image_          thumbnail bytes
     * @param imageMimeType   e.g. image/png
     * @param animation_      self-contained HTML piece bytes
     * @param name_           token name
     * @param description_    token description
     * @dev name_ and description_ go into a utf8 data URI unescaped, so quotes, backslashes, control
     * characters, '#' and '%' are refused.
     */
    constructor(
        address creatorContract,
        bytes memory image_,
        string memory imageMimeType,
        bytes memory animation_,
        string memory name_,
        string memory description_
    ) {
        require(creatorContract != address(0) && image_.length != 0 && animation_.length != 0, "bad args");
        require(_uriSafe(name_) && _uriSafe(description_), "unsafe text");
        CREATOR_CONTRACT = creatorContract;
        imageLength = image_.length;
        animationLength = animation_.length;
        IMAGE_MIME_TYPE = imageMimeType;
        NAME = name_;
        DESCRIPTION = description_;
        _writeChunks(_imageChunks, image_);
        _writeChunks(_animationChunks, animation_);
    }

    modifier creatorAdminRequired() {
        if (!ICreatorAdmin(CREATOR_CONTRACT).isAdmin(msg.sender)) revert("Must be owner or admin of creator contract");
        _;
    }

    // ------------------------------------------------------------------ admin writes

    /// Store `data` (1 to 24,575 bytes) as a new chunk. It isn't used until `setChunks` lists it.
    function writeChunk(bytes calldata data) external creatorAdminRequired returns (address pointer) {
        if (data.length == 0 || data.length > CHUNK) revert BadChunk();
        pointer = _write(data, 0, data.length);
        emit ChunkWritten(pointer, data.length);
    }

    /// Set the chunks that make up `file`, in order: each a STOP-prefixed data contract (from the
    /// constructor, `writeChunk` or anywhere else). Current addresses come from `chunks()`.
    function setChunks(File file, address[] calldata pointers) external creatorAdminRequired {
        uint256 length;
        for (uint256 i; i < pointers.length; ++i) {
            length += pointers[i].code.length - 1;
        }
        if (file == File.IMAGE) {
            _imageChunks = pointers;
            imageLength = length;
        } else {
            _animationChunks = pointers;
            animationLength = length;
        }
        emit ChunksSet(file, pointers.length, length);
    }

    function _writeChunks(address[] storage dst, bytes memory data) private {
        for (uint256 start; start < data.length; start += CHUNK) {
            uint256 len = data.length - start < CHUNK ? data.length - start : CHUNK;
            dst.push(_write(data, start, len));
        }
    }

    /// Deploys data[start:start+len] as the code of a new contract, behind a STOP byte so it can't be called.
    function _write(bytes memory data, uint256 start, uint256 len) private returns (address pointer) {
        // init code: PUSH2 len+1, DUP1, PUSH1 0x0a, RETURNDATASIZE, CODECOPY, RETURNDATASIZE, RETURN, STOP, data
        bytes memory init = new bytes(len + 11);
        assembly {
            let p := add(init, 32)
            let src := add(add(data, 32), start)
            let dst := add(p, 11)
            // copy whole words; the last one may run past init into free memory, which is unused
            for { let i := 0 } lt(i, len) { i := add(i, 32) } { mstore(add(dst, i), mload(add(src, i))) }
            mstore(p, or(or(shl(248, 0x61), shl(232, add(len, 1))), or(shl(168, 0x80600a3d393df300), and(mload(p), sub(shl(168, 1), 1)))))
            pointer := create(0, p, add(len, 11))
        }
        if (pointer == address(0)) revert StoreFailed();
    }

    // ------------------------------------------------------------------ reads

    function chunks() external view returns (address[] memory imageChunks, address[] memory animationChunks) {
        return (_imageChunks, _animationChunks);
    }

    /// The stored thumbnail bytes.
    function image() public view returns (bytes memory) {
        return _read(_imageChunks, imageLength);
    }

    /// The stored HTML bytes.
    function animation() public view returns (bytes memory) {
        return _read(_animationChunks, animationLength);
    }

    function _read(address[] storage ptrs, uint256 length) private view returns (bytes memory out) {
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

    /// Called by the ERC-721 Lazy Claim V8 extension (IERC721LazyPayableClaimMetadata).
    function tokenURI(address creatorContract, uint256, uint256, uint24) external view returns (string memory) {
        if (creatorContract != CREATOR_CONTRACT) revert WrongCreatorContract();
        return onchainURI();
    }

    /// Called by the ERC-1155 Lazy Claim V8 extension (IERC1155LazyPayableClaimMetadata).
    function tokenURI(address creatorContract, uint256, uint256) external view returns (string memory) {
        if (creatorContract != CREATOR_CONTRACT) revert WrongCreatorContract();
        return onchainURI();
    }

    /// The fully on-chain token URI every token returns.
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

// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "../../contracts/lazyclaim/ERC721LazyPayableClaim.sol";
import "../../contracts/lazyclaim/IERC721LazyPayableClaim.sol";
import "@manifoldxyz/creator-core-solidity/contracts/ERC721Creator.sol";
import "../mocks/delegation-registry/DelegationRegistry.sol";
import "../mocks/delegation-registry/DelegationRegistryV2.sol";
import "../mocks/Mock.sol";
import "../../contracts/onchainart/OnchainArtMetadata.sol";

/// Plain reference encoder (no assembly). OZ 4.8's Base64 reads dirty memory (fixed in OZ 4.9.2), so it can't be the oracle.
library RefB64 {
    bytes constant T = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    function encode(bytes memory d) internal pure returns (string memory) {
        if (d.length == 0) return "";
        bytes memory o = new bytes(4 * ((d.length + 2) / 3));
        uint256 j;
        for (uint256 i; i < d.length; i += 3) {
            uint256 a = uint8(d[i]);
            uint256 b = i + 1 < d.length ? uint8(d[i + 1]) : 0;
            uint256 c = i + 2 < d.length ? uint8(d[i + 2]) : 0;
            uint256 n = (a << 16) | (b << 8) | c;
            o[j++] = T[(n >> 18) & 63];
            o[j++] = T[(n >> 12) & 63];
            o[j++] = i + 1 < d.length ? T[(n >> 6) & 63] : bytes1("=");
            o[j++] = i + 2 < d.length ? T[n & 63] : bytes1("=");
        }
        return string(o);
    }
}

contract OnchainArtMetadataTest is Test {
    ERC721LazyPayableClaim public claim;
    ERC721Creator public creator;
    OnchainArtMetadata public art;

    address owner = address(0xA11CE);
    address alice = address(0xA);
    address bob = address(0xB);

    uint256 constant INSTANCE = 3462;
    string constant NAME = "test piece";
    string constant DESC = unicode"SERIES · a test edition. 25 exist, one for each who finds the way in.";
    bytes img;
    bytes html;

    function _bytes(uint256 len, uint256 seed) internal pure returns (bytes memory b) {
        b = new bytes(len);
        for (uint256 i; i < len; ++i) b[i] = bytes1(uint8(uint256(keccak256(abi.encode(seed, i)))));
    }

    function _deploy(bytes memory i, bytes memory h) internal returns (OnchainArtMetadata) {
        return new OnchainArtMetadata(address(creator), i, "image/png", h, NAME, DESC);
    }

    function _expected(bytes memory i, bytes memory h) internal pure returns (string memory) {
        return string(
            abi.encodePacked(
                'data:application/json;utf8,{"name":"',
                NAME,
                '","description":"',
                DESC,
                '","attributes":[],"image":"data:image/png;base64,',
                RefB64.encode(i),
                '","animation_url":"data:text/html;base64,',
                RefB64.encode(h),
                '"}'
            )
        );
    }

    function setUp() public {
        img = _bytes(5997, 1); // same sizes as the first real use: a 240px PNG thumbnail
        html = _bytes(26585, 2); // and a self-contained HTML piece
        vm.startPrank(owner);
        creator = new ERC721Creator("creator", "CR");
        claim = new ERC721LazyPayableClaim(owner, address(new DelegationRegistry()), address(new DelegationRegistryV2()));
        claim.setMembershipAddress(address(new MockManifoldMembership()));
        creator.registerExtension(address(claim), "override");
        art = _deploy(img, html);
        claim.initializeClaim(
            address(creator),
            INSTANCE,
            IERC721LazyPayableClaim.ClaimParameters({
                merkleRoot: "",
                location: string(abi.encodePacked(address(art))),
                totalMax: 25,
                walletMax: 0,
                startDate: uint48(block.timestamp),
                endDate: 0,
                storageProtocol: ILazyPayableClaimCore.StorageProtocol.ADDRESS,
                identical: true,
                cost: 0,
                paymentReceiver: payable(owner),
                erc20: address(0),
                signingAddress: address(0)
            })
        );
        creator.mintBase(owner); // token 1: not a claim token
        vm.stopPrank();
        uint256 fee = claim.MINT_FEE();
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? alice : bob;
            vm.deal(who, 1 ether);
            vm.prank(who);
            claim.mint{value: fee}(address(creator), INSTANCE, 0, new bytes32[](0), who); // tokens 2, 3
        }
    }

    function testEveryTokenOnchainFromMint() public {
        string memory want = _expected(img, html);
        assertEq(creator.tokenURI(2), want);
        assertEq(creator.tokenURI(3), want);
        assertEq(art.onchainURI(), want);
        vm.prank(alice);
        creator.transferFrom(alice, bob, 2);
        assertEq(creator.tokenURI(2), want); // unchanged on transfer
    }

    function testStoredFilesExactAndChunksInert() public {
        assertEq(art.image(), img);
        assertEq(art.animation(), html);
        (address[] memory ic, address[] memory ac) = art.chunks();
        assertEq(ic.length, 1);
        assertEq(ac.length, 2);
        (bool ok, bytes memory ret) = ac[0].call(abi.encodeWithSignature("selfdestruct()"));
        assertTrue(ok);
        assertEq(ret.length, 0);
        assertEq(ac[0].code.length, 24576);
    }

    function testOutputParsesAsJson() public {
        string memory uri = creator.tokenURI(2);
        string memory json = string(_slice(bytes(uri), bytes("data:application/json;utf8,").length));
        assertEq(vm.parseJsonString(json, ".name"), NAME);
        assertEq(vm.parseJsonString(json, ".description"), DESC);
        assertEq(vm.parseJsonString(json, ".image"), string(abi.encodePacked("data:image/png;base64,", RefB64.encode(img))));
        assertEq(vm.parseJsonString(json, ".animation_url"), string(abi.encodePacked("data:text/html;base64,", RefB64.encode(html))));
    }

    function testMimeTypeIsUsed() public {
        OnchainArtMetadata s = new OnchainArtMetadata(address(creator), img, "image/gif", html, NAME, DESC);
        string memory json = string(_slice(bytes(s.onchainURI()), bytes("data:application/json;utf8,").length));
        assertEq(vm.parseJsonString(json, ".image"), string(abi.encodePacked("data:image/gif;base64,", RefB64.encode(img))));
    }

    // ------------------------------------------------------------------ admin chunk updates

    event ChunksSet(OnchainArtMetadata.File indexed file, uint256 chunkCount, uint256 length);

    function _concat(bytes memory a, bytes memory b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, b);
    }

    function testOnlyCreatorAdminsCanWriteOrSet() public {
        (address[] memory ic,) = art.chunks();
        vm.startPrank(alice); // a holder, not an admin
        vm.expectRevert(bytes("Must be owner or admin of creator contract"));
        art.writeChunk(hex"01");
        vm.expectRevert(bytes("Must be owner or admin of creator contract"));
        art.setChunks(OnchainArtMetadata.File.IMAGE, ic);
        vm.stopPrank();
        address helper = address(0xD);
        vm.prank(owner);
        creator.approveAdmin(helper);
        vm.prank(helper);
        art.writeChunk(hex"01"); // an added admin can
        vm.prank(owner);
        art.writeChunk(hex"02"); // the owner can
    }

    function testAppendChunkToAnimation() public {
        bytes memory extra = _bytes(1000, 9);
        string memory before = creator.tokenURI(2);
        vm.startPrank(owner);
        address p = art.writeChunk(extra);
        assertEq(creator.tokenURI(2), before); // written but not listed: nothing changes
        (, address[] memory ac) = art.chunks();
        address[] memory next = new address[](ac.length + 1);
        for (uint256 i; i < ac.length; ++i) next[i] = ac[i];
        next[ac.length] = p;
        vm.expectEmit(true, false, false, true);
        emit ChunksSet(OnchainArtMetadata.File.ANIMATION, 3, html.length + 1000);
        art.setChunks(OnchainArtMetadata.File.ANIMATION, next);
        vm.stopPrank();
        bytes memory longer = _concat(html, extra);
        assertEq(art.animation(), longer);
        assertEq(art.animationLength(), longer.length);
        assertEq(art.image(), img);
        assertEq(creator.tokenURI(2), _expected(img, longer));
        assertEq(creator.tokenURI(3), _expected(img, longer));
    }

    function testReplaceOneChunkAndWholeImage() public {
        vm.startPrank(owner);
        bytes memory last = _bytes(1585, 7); // replace the 2nd animation chunk (26,585 - 24,575 = 2,010 B) with 1,585 B
        (address[] memory ic, address[] memory ac) = art.chunks();
        ac[1] = art.writeChunk(last);
        art.setChunks(OnchainArtMetadata.File.ANIMATION, ac);
        bytes memory newImg = _bytes(4321, 8);
        address[] memory one = new address[](1);
        one[0] = art.writeChunk(newImg);
        art.setChunks(OnchainArtMetadata.File.IMAGE, one);
        vm.stopPrank();
        bytes memory first = new bytes(24575);
        for (uint256 i; i < 24575; ++i) first[i] = html[i];
        bytes memory newHtml = _concat(first, last);
        assertEq(art.animation(), newHtml);
        assertEq(art.image(), newImg);
        assertEq(art.imageLength(), 4321);
        assertEq(creator.tokenURI(2), _expected(newImg, newHtml));
        // the old image chunk can be listed again: switching back is one call
        vm.prank(owner);
        art.setChunks(OnchainArtMetadata.File.IMAGE, ic);
        assertEq(art.image(), img);
    }

    function testSetChunksRefusesForeignOrEmpty() public {
        vm.startPrank(owner);
        address[] memory none = new address[](0);
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.setChunks(OnchainArtMetadata.File.IMAGE, none);
        address[] memory bad = new address[](1);
        bad[0] = address(creator); // a contract this one didn't write
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.setChunks(OnchainArtMetadata.File.IMAGE, bad);
        bad[0] = alice; // no code
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.setChunks(OnchainArtMetadata.File.IMAGE, bad);
        // a chunk written by ANOTHER OnchainArtMetadata isn't accepted either
        OnchainArtMetadata other = _deploy(_bytes(10, 3), _bytes(10, 4));
        (address[] memory oc,) = other.chunks();
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.setChunks(OnchainArtMetadata.File.IMAGE, oc);
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.writeChunk("");
        vm.expectRevert(OnchainArtMetadata.BadChunk.selector);
        art.writeChunk(new bytes(24576));
        address max = art.writeChunk(new bytes(24575));
        assertEq(max.code.length, 24576);
        vm.stopPrank();
        assertEq(art.image(), img);
    }

    function testWrongCreatorContractReverts() public {
        vm.expectRevert(OnchainArtMetadata.WrongCreatorContract.selector);
        art.tokenURI(address(0xdead), 2, INSTANCE, 1);
        assertEq(art.tokenURI(address(creator), 2, INSTANCE, 1), _expected(img, html));
    }

    function testConstructorRefusesBadArgsAndUnsafeText() public {
        vm.expectRevert(bytes("bad args"));
        new OnchainArtMetadata(address(0), img, "image/png", html, NAME, DESC);
        vm.expectRevert(bytes("bad args"));
        new OnchainArtMetadata(address(creator), "", "image/png", html, NAME, DESC);
        vm.expectRevert(bytes("bad args"));
        new OnchainArtMetadata(address(creator), img, "image/png", "", NAME, DESC);
        string[6] memory bad = ['a"b', "a\\b", "a#b", "a%b", "a\nb", "a\x7fb"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(bytes("unsafe text"));
            new OnchainArtMetadata(address(creator), img, "image/png", html, bad[i], DESC);
            vm.expectRevert(bytes("unsafe text"));
            new OnchainArtMetadata(address(creator), img, "image/png", html, NAME, bad[i]);
        }
    }

    function _checkSize(uint256 len) internal {
        bytes memory h = _bytes(len, len);
        bytes memory i = _bytes(len % 7 + 1, len + 1);
        OnchainArtMetadata s = _deploy(i, h);
        assertEq(s.image(), i);
        assertEq(s.animation(), h);
        assertEq(s.onchainURI(), _expected(i, h));
        (, address[] memory ac) = s.chunks();
        assertEq(ac.length, (len + 24574) / 24575);
        // forge's test EVM doesn't enforce EIP-170: assert every chunk fits mainnet's 24,576-byte limit
        for (uint256 k; k < ac.length; ++k) {
            assertLe(ac[k].code.length, 24576);
            assertEq(uint8(ac[k].code[0]), 0);
        }
    }

    function testSmallSizes() public {
        _checkSize(1);
        _checkSize(2);
        _checkSize(3);
        _checkSize(32);
    }

    function testChunkBoundary24574() public {
        _checkSize(24574);
    }

    function testChunkBoundary24575() public {
        _checkSize(24575);
    }

    function testChunkBoundary24576() public {
        _checkSize(24576);
    }

    function testChunkBoundary49150() public {
        _checkSize(49150);
    }

    function testChunkBoundary49151() public {
        _checkSize(49151);
    }

    function testFuzzEncodingMatchesReference(uint16 a, uint16 b, uint256 seed) public {
        uint256 la = bound(a, 1, 3000);
        uint256 lb = bound(b, 1, 3000);
        bytes memory i = _bytes(la, seed);
        bytes memory h = _bytes(lb, ~seed);
        assertEq(_deploy(i, h).onchainURI(), _expected(i, h));
    }

    function _slice(bytes memory b, uint256 from) internal pure returns (bytes memory o) {
        o = new bytes(b.length - from);
        for (uint256 i; i < o.length; ++i) o[i] = b[from + i];
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "../../contracts/lazyclaim/ERC721LazyPayableClaim.sol";
import "../../contracts/lazyclaim/IERC721LazyPayableClaim.sol";
import "@manifoldxyz/creator-core-solidity/contracts/ERC721Creator.sol";
import "../mocks/delegation-registry/DelegationRegistry.sol";
import "../mocks/delegation-registry/DelegationRegistryV2.sol";
import "../mocks/Mock.sol";
import "../../contracts/holderswitch/HolderOnchainSwitch.sol";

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

contract HolderOnchainSwitchTest is Test {
    ERC721LazyPayableClaim public claim;
    ERC721Creator public creator;
    HolderOnchainSwitch public sw;

    address owner = address(0xA11CE);
    address alice = address(0xA);
    address bob = address(0xB);
    address carol = address(0xC);

    uint256 constant INSTANCE = 3462;
    string constant OFF = "https://arweave.net/offchain-metadata";
    string constant NAME = "test piece";
    string constant DESC = unicode"SERIES · a test edition. 25 exist, one for each who finds the way in.";
    bytes img;
    bytes html;

    function _bytes(uint256 len, uint256 seed) internal pure returns (bytes memory b) {
        b = new bytes(len);
        for (uint256 i; i < len; ++i) b[i] = bytes1(uint8(uint256(keccak256(abi.encode(seed, i)))));
    }

    function _deploy(bytes memory i, bytes memory h) internal returns (HolderOnchainSwitch) {
        return new HolderOnchainSwitch(
            address(creator), OFF, keccak256(i), i.length, "image/png", keccak256(h), h.length, NAME, DESC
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
        sw = _deploy(img, html);
        IERC721LazyPayableClaim.ClaimParameters memory p = IERC721LazyPayableClaim.ClaimParameters({
            merkleRoot: "",
            location: string(abi.encodePacked(address(sw))),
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
        });
        claim.initializeClaim(address(creator), INSTANCE, p);
        creator.mintBase(owner); // token 1: not a claim token
        vm.stopPrank();
        uint256 fee = claim.MINT_FEE();
        for (uint256 i; i < 3; ++i) {
            address who = i == 0 ? alice : i == 1 ? bob : carol;
            vm.deal(who, 1 ether);
            vm.prank(who);
            claim.mint{value: fee}(address(creator), INSTANCE, 0, new bytes32[](0), who); // tokens 2,3,4
        }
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

    function testStartsOffchainThroughRealClaim() public {
        assertEq(creator.tokenURI(2), OFF);
        assertEq(creator.tokenURI(3), OFF);
        assertFalse(sw.artStored());
    }

    function testFirstSwitchStoresBothFilesAndRendersOnchain() public {
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        assertTrue(sw.artStored());
        (address[] memory ic, address[] memory ac) = sw.chunks();
        assertEq(ic.length, 1);
        assertEq(ac.length, 2); // 26,585 B = 2 chunks
        assertEq(sw.image(), img);
        assertEq(sw.animation(), html);
        assertEq(creator.tokenURI(2), _expected(img, html));
        assertEq(creator.tokenURI(3), OFF); // others untouched
        assertEq(creator.tokenURI(4), OFF);
        vm.writeFile("test/holderswitch/out-tokenuri.txt", creator.tokenURI(2));
    }

    function testLaterSwitchSendsNoArt() public {
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        vm.prank(bob);
        sw.goOnchain(3, "", "");
        assertEq(creator.tokenURI(3), _expected(img, html));
    }

    /// Once stored, passed bytes are ignored: a first switch raced by storeArt still succeeds.
    function testSwitchAfterStoreIgnoresPassedBytes() public {
        vm.prank(carol);
        sw.storeArt(img, html); // front-runs alice's first switch
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        bytes memory junk = hex"deadbeef";
        vm.prank(bob);
        sw.goOnchain(3, junk, junk);
        assertEq(sw.image(), img);
        assertEq(sw.animation(), html);
        assertEq(creator.tokenURI(2), _expected(img, html));
        assertEq(creator.tokenURI(3), _expected(img, html));
        vm.expectRevert(HolderOnchainSwitch.ArtAlreadyStored.selector);
        sw.storeArt(img, html);
    }

    /// Bits for neighbouring ids, and ids on both sides of a 256 boundary, are independent.
    function testSwitchBitsAreIndependent() public {
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        assertTrue(sw.isOnchain(2));
        assertFalse(sw.isOnchain(3));
        assertFalse(sw.isOnchain(1));
        assertFalse(sw.isOnchain(2 + 256));
        vm.startPrank(owner);
        for (uint256 i = 5; i <= 300; ++i) creator.mintBase(owner);
        sw.goOnchain(255, "", "");
        sw.goOnchain(256, "", "");
        vm.stopPrank();
        assertTrue(sw.isOnchain(255) && sw.isOnchain(256) && sw.isOnchain(2));
        assertFalse(sw.isOnchain(257) || sw.isOnchain(254) || sw.isOnchain(3) || sw.isOnchain(4));
    }

    function testOnlyCurrentHolder() public {
        vm.prank(bob);
        vm.expectRevert(HolderOnchainSwitch.NotHolder.selector);
        sw.goOnchain(2, img, html);
        vm.prank(owner); // creator contract owner is not the holder either
        vm.expectRevert(HolderOnchainSwitch.NotHolder.selector);
        sw.goOnchain(2, img, html);
        vm.prank(alice);
        creator.transferFrom(alice, bob, 2);
        vm.prank(alice);
        vm.expectRevert(HolderOnchainSwitch.NotHolder.selector);
        sw.goOnchain(2, img, html);
        vm.prank(bob);
        sw.goOnchain(2, img, html);
    }

    function testUnmintedTokenRefused() public {
        vm.prank(alice);
        vm.expectRevert(); // ownerOf reverts for a token that doesn't exist
        sw.goOnchain(99, img, html);
    }

    function testSwitchSurvivesTransferAndIsOneWay() public {
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        vm.prank(alice);
        vm.expectRevert(HolderOnchainSwitch.AlreadyOnchain.selector);
        sw.goOnchain(2, "", "");
        vm.prank(alice);
        creator.transferFrom(alice, bob, 2);
        assertEq(creator.tokenURI(2), _expected(img, html));
        vm.prank(bob);
        vm.expectRevert(HolderOnchainSwitch.AlreadyOnchain.selector);
        sw.goOnchain(2, "", "");
    }

    function testWrongArtRefused() public {
        bytes memory badHtml = bytes.concat(html);
        badHtml[12345] = bytes1(uint8(badHtml[12345]) ^ 1);
        bytes memory badImg = bytes.concat(img);
        badImg[100] = bytes1(uint8(badImg[100]) ^ 1);
        vm.startPrank(alice);
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.goOnchain(2, img, badHtml);
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.goOnchain(2, badImg, html);
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.goOnchain(2, html, img); // swapped
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.goOnchain(2, "", "");
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.goOnchain(2, img, bytes.concat(html, hex"00"));
        vm.stopPrank();
        vm.expectRevert(HolderOnchainSwitch.ArtNotStored.selector);
        sw.animation();
        vm.expectRevert(HolderOnchainSwitch.ArtNotStored.selector);
        sw.image();
    }

    function testAnyoneCanPreStoreOnce() public {
        vm.prank(carol);
        vm.expectRevert(HolderOnchainSwitch.WrongArt.selector);
        sw.storeArt(hex"00", html);
        vm.prank(owner);
        sw.storeArt(img, html);
        vm.expectRevert(HolderOnchainSwitch.ArtAlreadyStored.selector);
        sw.storeArt(img, html);
        assertEq(creator.tokenURI(2), OFF); // storing switches nobody
        vm.prank(alice);
        sw.goOnchain(2, "", "");
        assertEq(creator.tokenURI(2), _expected(img, html));
    }

    function testOtherCreatorContractReverts() public {
        vm.prank(alice);
        sw.goOnchain(2, img, html);
        vm.expectRevert(HolderOnchainSwitch.WrongCreatorContract.selector);
        sw.tokenURI(address(0xdead), 2, INSTANCE, 1);
        vm.expectRevert(HolderOnchainSwitch.WrongCreatorContract.selector);
        sw.tokenURI(address(0xdead), 3, INSTANCE, 1); // unswitched too: Studio's check fails loudly
        assertEq(sw.tokenURI(address(creator), 2, INSTANCE, 1), _expected(img, html));
        assertEq(sw.tokenURI(address(creator), 3, INSTANCE, 1), OFF);
    }

    function testConstructorRefusesUnsafeText() public {
        string[6] memory bad = ['a"b', "a\\b", "a#b", "a%b", "a\nb", "a\x7fb"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(bytes("unsafe text"));
            new HolderOnchainSwitch(address(creator), OFF, keccak256(img), img.length, "image/png", keccak256(html), html.length, bad[i], DESC);
            vm.expectRevert(bytes("unsafe text"));
            new HolderOnchainSwitch(address(creator), OFF, keccak256(img), img.length, "image/png", keccak256(html), html.length, NAME, bad[i]);
        }
        vm.expectRevert(bytes("bad args"));
        new HolderOnchainSwitch(address(creator), OFF, keccak256(img), 0, "image/png", keccak256(html), html.length, NAME, DESC);
        vm.expectRevert(bytes("bad args"));
        new HolderOnchainSwitch(address(creator), OFF, keccak256(img), img.length, "image/png", keccak256(html), 0, NAME, DESC);
        vm.expectRevert(bytes("bad args"));
        new HolderOnchainSwitch(address(0), OFF, keccak256(img), img.length, "image/png", keccak256(html), html.length, NAME, DESC);
        vm.expectRevert(bytes("bad args"));
        new HolderOnchainSwitch(address(creator), "", keccak256(img), img.length, "image/png", keccak256(html), html.length, NAME, DESC);
    }

    function testConstructorRefusesBadMimeType() public {
        string[12] memory bad = ["", "png", "image/", "/png", "image/png ", " image/png", "Image/png", 'image/png"',
            "image/png,", "image/png;x", "image//png", "image/png/x"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(bytes("unsafe mime"));
            new HolderOnchainSwitch(address(creator), OFF, keccak256(img), img.length, bad[i], keccak256(html), html.length, NAME, DESC);
        }
        string[5] memory good = ["image/png", "image/gif", "image/svg+xml", "image/webp", "image/vnd.test-1"];
        for (uint256 i; i < good.length; ++i) {
            new HolderOnchainSwitch(address(creator), OFF, keccak256(img), img.length, good[i], keccak256(html), html.length, NAME, DESC);
        }
    }

    function testFuzzEncodingMatchesReference(uint16 li, uint16 lh, uint256 seed) public {
        li = uint16(bound(li, 1, 2000));
        lh = uint16(bound(lh, 1, 2000));
        bytes memory i = _bytes(li, seed);
        bytes memory h = _bytes(lh, ~seed);
        HolderOnchainSwitch s = _deploy(i, h);
        vm.prank(alice);
        s.goOnchain(2, i, h);
        assertEq(s.tokenURI(address(creator), 2, 0, 0), _expected(i, h));
    }

    function _boundary(uint256 len) internal {
        bytes memory h = _bytes(len, len);
        HolderOnchainSwitch s = _deploy(img, h);
        vm.prank(alice);
        s.goOnchain(2, img, h);
        assertEq(s.animation(), h);
        assertEq(s.image(), img);
        (, address[] memory ac) = s.chunks();
        assertEq(ac.length, (len + 24574) / 24575);
        // forge's test EVM doesn't enforce EIP-170: assert every chunk fits mainnet's 24,576-byte limit
        for (uint256 i; i < ac.length; ++i) {
            assertLe(ac[i].code.length, 24576);
            assertEq(uint8(ac[i].code[0]), 0);
        }
        assertEq(s.tokenURI(address(creator), 2, 0, 0), _expected(img, h));
    }

    function testChunkBoundary24574() public { _boundary(24574); }
    function testChunkBoundary24575() public { _boundary(24575); }
    function testChunkBoundary24576() public { _boundary(24576); }
    function testChunkBoundary49150() public { _boundary(49150); }
    function testChunkBoundary49151() public { _boundary(49151); }
}

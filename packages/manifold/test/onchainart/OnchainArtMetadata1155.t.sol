// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "../../contracts/lazyclaim/ERC1155LazyPayableClaim.sol";
import "../../contracts/lazyclaim/IERC1155LazyPayableClaim.sol";
import "@manifoldxyz/creator-core-solidity/contracts/ERC1155Creator.sol";
import "../mocks/delegation-registry/DelegationRegistry.sol";
import "../mocks/delegation-registry/DelegationRegistryV2.sol";
import "../mocks/Mock.sol";
import "../../contracts/onchainart/OnchainArtMetadata.sol";

/// The same art contract on an ERC-1155 Lazy Claim page: every copy of the token reads it.
contract OnchainArtMetadata1155Test is Test {
    ERC1155LazyPayableClaim public claim;
    ERC1155Creator public creator;
    OnchainArtMetadata public art;

    address owner = address(0xA11CE);
    address alice = address(0xA);
    address bob = address(0xB);

    uint256 constant INSTANCE = 3462;
    string constant NAME = "test piece";
    string constant DESC = "a test edition";

    function _bytes(uint256 len, uint256 seed) internal pure returns (bytes memory b) {
        b = new bytes(len);
        for (uint256 i; i < len; ++i) b[i] = bytes1(uint8(uint256(keccak256(abi.encode(seed, i)))));
    }

    function setUp() public {
        vm.startPrank(owner);
        creator = new ERC1155Creator("creator", "CR");
        claim = new ERC1155LazyPayableClaim(owner, address(new DelegationRegistry()), address(new DelegationRegistryV2()));
        claim.setMembershipAddress(address(new MockManifoldMembership()));
        creator.registerExtension(address(claim), "override");
        art = new OnchainArtMetadata(address(creator), _bytes(5997, 1), "image/png", _bytes(26585, 2), NAME, DESC);
        claim.initializeClaim(
            address(creator),
            INSTANCE,
            IERC1155LazyPayableClaim.ClaimParameters({
                totalMax: 25,
                walletMax: 0,
                startDate: uint48(block.timestamp),
                endDate: 0,
                storageProtocol: ILazyPayableClaimCore.StorageProtocol.ADDRESS,
                merkleRoot: "",
                location: string(abi.encodePacked(address(art))),
                cost: 0,
                paymentReceiver: payable(owner),
                erc20: address(0),
                signingAddress: address(0)
            })
        );
        vm.stopPrank();
    }

    function testEveryCopyReadsTheArtContract() public {
        (, IERC1155LazyPayableClaim.Claim memory c) = claim.getClaimForToken(address(creator), 1);
        uint256 tokenId = c.tokenId;
        uint256 fee = claim.MINT_FEE();
        address[2] memory who = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            vm.deal(who[i], 1 ether);
            vm.prank(who[i]);
            claim.mint{value: fee}(address(creator), INSTANCE, 0, new bytes32[](0), who[i]);
        }
        assertEq(creator.balanceOf(alice, tokenId), 1);
        assertEq(creator.balanceOf(bob, tokenId), 1);
        string memory want = art.onchainURI();
        assertEq(creator.uri(tokenId), want);
        assertEq(art.tokenURI(address(creator), tokenId, INSTANCE), want);
        assertEq(art.tokenURI(address(creator), tokenId, INSTANCE, 1), want); // same output as ERC-721
    }

    function testWrongCreatorContractReverts1155() public {
        vm.expectRevert(OnchainArtMetadata.WrongCreatorContract.selector);
        art.tokenURI(address(0xdead), 1, INSTANCE);
    }
}

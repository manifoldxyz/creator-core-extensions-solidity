// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "../../contracts/lazyclaim/ERC721LazyPayableClaim.sol";
import "@manifoldxyz/creator-core-solidity/contracts/ERC721Creator.sol";
import "../../contracts/onchainart/OnchainArtMetadata.sol";

/// On a mainnet fork, through the DEPLOYED Lazy Claim V8 (ERC-721) extension. Skipped without MAINNET_RPC_URL.
/// Uses real files from test/onchainart/art/ (gitignored) when present, else same-size stand-ins.
contract OnchainArtMetadataForkTest is Test {
    address constant V8_721 = 0xd5455d23d2052e88C084039A495C51808817040e;
    address CREATOR;

    function _file(string memory path, uint256 len, uint256 seed) internal view returns (bytes memory b) {
        try vm.readFileBinary(path) returns (bytes memory got) {
            return got;
        } catch {
            b = new bytes(len);
            for (uint256 i; i < len; ++i) b[i] = bytes1(uint8(uint256(keccak256(abi.encode(seed, i)))));
        }
    }

    function testDeployedV8() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        address admin = address(0xA11CE);
        vm.prank(admin);
        CREATOR = address(new ERC721Creator("t", "T"));
        bytes memory img = _file("test/onchainart/art/thumb.png", 5997, 1);
        bytes memory html = _file("test/onchainart/art/piece.html", 26585, 2);

        OnchainArtMetadata art = new OnchainArtMetadata(CREATOR, img, "image/png", html, "test piece", unicode"SERIES · a test edition.");

        vm.startPrank(admin);
        ERC721Creator(payable(CREATOR)).registerExtension(V8_721, "");
        ERC721LazyPayableClaim(V8_721).initializeClaim(
            CREATOR,
            777,
            IERC721LazyPayableClaim.ClaimParameters({
                merkleRoot: "",
                location: string(abi.encodePacked(address(art))),
                totalMax: 25,
                walletMax: 0,
                startDate: 0,
                endDate: 0,
                storageProtocol: ILazyPayableClaimCore.StorageProtocol.ADDRESS,
                identical: true,
                cost: 0,
                paymentReceiver: payable(admin),
                erc20: address(0),
                signingAddress: address(0)
            })
        );
        vm.stopPrank();

        uint256 a = _mint(address(0xA));
        uint256 b = _mint(address(0xB));
        string memory uri = ERC721Creator(payable(CREATOR)).tokenURI(a);
        assertEq(uri, art.onchainURI());
        assertEq(ERC721Creator(payable(CREATOR)).tokenURI(b), uri);
        assertEq(art.image(), img);
        assertEq(art.animation(), html);
    }

    /// Mints one token through the real claim and returns its id from the Transfer event.
    function _mint(address to) internal returns (uint256) {
        vm.deal(to, 1 ether);
        uint256 fee = ERC721LazyPayableClaim(V8_721).MINT_FEE();
        vm.recordLogs();
        vm.prank(to);
        ERC721LazyPayableClaim(V8_721).mint{value: fee}(CREATOR, 777, 0, new bytes32[](0), to);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == CREATOR && logs[i].topics[0] == keccak256("Transfer(address,address,uint256)")) {
                return uint256(logs[i].topics[3]);
            }
        }
        revert("no Transfer");
    }
}

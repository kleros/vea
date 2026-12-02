// SPDX-License-Identifier: MIT AND Apache-2.0
pragma solidity ^0.8.24;

/*
 * The IMessageTransmitterV2Admin interface below is licensed under the Apache License, Version 2.0. Its declarations
 * are taken from Circle's evm-cctp-contracts (https://github.com/circlefin/evm-cctp-contracts) at commit
 * a92a2b4e7e6ef99bf0b05dca71780f5ec190e729, src/v2/MessageTransmitterV2.sol, src/v2/BaseMessageTransmitter.sol and
 * src/roles/Attestable.sol:
 * Copyright 2024 Circle Internet Group, Inc. All rights reserved.
 * Copyright (c) 2022, Circle Internet Financial Limited.
 * Changes: only the declarations are kept, as the external functions of a Solidity 0.8 interface.
 * The rest of this file is this project's own code, licensed under the MIT License. See NOTICE and LICENSE-APACHE.
 */

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Yaho} from "@hashi/Yaho.sol";
import {Yaru} from "@hashi/Yaru.sol";
import {Hashi} from "@hashi/Hashi.sol";
import {IReporter as IHashiReporter} from "@hashi/interfaces/IReporter.sol";
import {IAdapter as IHashiAdapter} from "@hashi/interfaces/IAdapter.sol";
import {Message} from "@hashi/interfaces/IMessage.sol";
import {CCTPReporter} from "../src/adapters/cctp/CCTPReporter.sol";
import {CCTPAdapter} from "../src/adapters/cctp/CCTPAdapter.sol";
import {IMessageTransmitterV2} from "../src/adapters/cctp/interfaces/IMessageTransmitterV2.sol";
import {GatewayHarness, RecordingReceiver} from "./utils/Mocks.sol";
import {CCTPMessageV2} from "./utils/CCTPMocks.sol";
import {CCTPMessageTransmitterV2Code} from "./utils/CCTPMessageTransmitterV2Code.sol";
import {CCTPInputs} from "../script/cctp/CCTPInputs.sol";

/// @dev The admin part of Circle's MessageTransmitterV2 (MessageTransmitterV2.sol:91-131, Attestable.sol).
interface IMessageTransmitterV2Admin {
    function initialize(
        address owner_,
        address pauser_,
        address rescuer_,
        address attesterManager_,
        address[] calldata attesters_,
        uint256 signatureThreshold_,
        uint256 maxMessageBodySize_
    ) external;

    function signatureThreshold() external view returns (uint256);

    function isEnabledAttester(address attester) external view returns (bool);

    function getNumEnabledAttesters() external view returns (uint256);

    /// @dev Owner only (BaseMessageTransmitter.sol).
    function setMaxMessageBodySize(uint256 newMaxMessageBodySize) external;
}

/// @dev Exposes the CCTP checks that Preflight and the deploy scripts run on each side of a route.
contract CCTPInputsHarness is CCTPInputs {
    function reporterInputs() external view returns (CCTPReporterInputs memory) {
        return _cctpReporterInputs();
    }

    function adapterInputs() external view returns (CCTPAdapterInputs memory) {
        return _cctpAdapterInputs();
    }
}

/// @notice The reporter and the adapter against Circle's REAL MessageTransmitterV2 code, without a fork.
/// The implementations of Arc testnet and Arbitrum Sepolia are etched at their own addresses and initialized with
/// one test attester; as Circle's attestation service does, `CCTPMessageV2.fill` sets each message's nonce and
/// executed finality, and `_attest` signs keccak256(message) with that attester (Attestable.sol:227-263).
contract VACCTPRealTransmitterTest is Test {
    uint256 internal constant ARC = 5042002;
    uint256 internal constant ARBITRUM_SEPOLIA = 421614;
    uint32 internal constant ARC_DOMAIN = 26;
    uint32 internal constant ARBITRUM_SEPOLIA_DOMAIN = 3;
    address internal constant ARC_TRANSMITTER = 0xA849059BC1F6Fff867eF77bed6fA874f77a62466;
    address internal constant ARBITRUM_SEPOLIA_TRANSMITTER = 0x81066282D4eBf50142af2491dAEdb8376DCf420C;
    bytes32 internal constant ARC_CODE_SHA256 = 0xd4330e87e984df3caf1a51e7e86e61917498047cdeefc44bb0e5b8fecfb9eb45;
    bytes32 internal constant ARBITRUM_SEPOLIA_CODE_SHA256 =
        0xbad293319d77ab3eed9877b254f57c176ef942e6f1afc7baf352e5685481a775;

    struct Side {
        uint256 chainId;
        address transmitter;
        Yaho yaho;
        GatewayHarness gateway;
        CCTPReporter reporter;
        CCTPAdapter adapter;
    }

    uint256 internal attesterKey = uint256(keccak256("veashi test attester"));
    address internal governor = makeAddr("governor");
    Side internal arc;
    Side internal arb;

    function setUp() public {
        vm.etch(ARC_TRANSMITTER, CCTPMessageTransmitterV2Code.ARC_TESTNET);
        vm.etch(ARBITRUM_SEPOLIA_TRANSMITTER, CCTPMessageTransmitterV2Code.ARBITRUM_SEPOLIA);
        address[] memory attesters = new address[](1);
        attesters[0] = vm.addr(attesterKey);
        address[2] memory transmitters = [ARC_TRANSMITTER, ARBITRUM_SEPOLIA_TRANSMITTER];
        for (uint256 i = 0; i < transmitters.length; i++) {
            IMessageTransmitterV2Admin(transmitters[i]).initialize(
                makeAddr("owner"),
                makeAddr("pauser"),
                makeAddr("rescuer"),
                makeAddr("attesterManager"),
                attesters,
                1,
                8192
            );
        }

        arc = _deploy(ARC, ARC_TRANSMITTER, ARBITRUM_SEPOLIA, ARBITRUM_SEPOLIA_DOMAIN);
        arb = _deploy(ARBITRUM_SEPOLIA, ARBITRUM_SEPOLIA_TRANSMITTER, ARC, ARC_DOMAIN);
        // Each adapter takes the other chain's reporter, configured on its own chain id.
        vm.chainId(ARBITRUM_SEPOLIA);
        vm.prank(governor);
        arb.adapter.setReporterByChain(ARC, ARC_DOMAIN, address(arc.reporter), 2000);
        vm.chainId(ARC);
        vm.prank(governor);
        arc.adapter.setReporterByChain(ARBITRUM_SEPOLIA, ARBITRUM_SEPOLIA_DOMAIN, address(arb.reporter), 2000);
    }

    /// The etched code is the cited code, and the initialized transmitters read as configured.
    function test_EtchedCodeIsCirclesImplementation() public view {
        assertEq(ARC_TRANSMITTER.code.length, 16882);
        assertEq(ARBITRUM_SEPOLIA_TRANSMITTER.code.length, 16882);
        assertEq(sha256(ARC_TRANSMITTER.code), ARC_CODE_SHA256);
        assertEq(sha256(ARBITRUM_SEPOLIA_TRANSMITTER.code), ARBITRUM_SEPOLIA_CODE_SHA256);
        // The two differ only in the localDomain immutable.
        bytes memory a = ARC_TRANSMITTER.code;
        bytes memory b = ARBITRUM_SEPOLIA_TRANSMITTER.code;
        uint256[4] memory offsets = [uint256(1989), 2416, 6064, 8068];
        uint256 k;
        for (uint256 i = 0; i < a.length; i++) {
            if (a[i] == b[i]) continue;
            assertEq(i, offsets[k++]);
            assertEq(uint8(a[i]), ARC_DOMAIN);
            assertEq(uint8(b[i]), ARBITRUM_SEPOLIA_DOMAIN);
        }
        assertEq(k, 4);

        _assertTransmitter(ARC_TRANSMITTER, ARC_DOMAIN);
        _assertTransmitter(ARBITRUM_SEPOLIA_TRANSMITTER, ARBITRUM_SEPOLIA_DOMAIN);
        assertEq(arc.reporter.LOCAL_DOMAIN(), ARC_DOMAIN);
        assertEq(arc.adapter.LOCAL_DOMAIN(), ARC_DOMAIN);
        assertEq(arb.reporter.LOCAL_DOMAIN(), ARBITRUM_SEPOLIA_DOMAIN);
        assertEq(arb.adapter.LOCAL_DOMAIN(), ARBITRUM_SEPOLIA_DOMAIN);
    }

    /// Arc reporter -> real `sendMessage` -> fill and sign -> real `receiveMessage` on
    /// Arbitrum Sepolia -> adapter -> Yaru -> receiver.
    function test_ArcToArbitrumSepolia() public {
        _roundTrip(arc, arb, keccak256("arc to arbitrum sepolia nonce"));
    }

    /// Arbitrum Sepolia reporter -> real `sendMessage` -> real `receiveMessage` on Arc.
    function test_ArbitrumSepoliaToArc() public {
        _roundTrip(arb, arc, keccak256("arbitrum sepolia to arc nonce"));
    }

    /// The Arbitrum Sepolia reporter asks for 1000 while the Arc adapter requires 2000. Attested
    /// at 1000, Circle's real `receiveMessage` routes it to the unfinalized handler and returns the adapter's own
    /// `FinalityTooLow(1000, 2000)`; its nonce write is rolled back. The same message and nonce re-attested at 2000
    /// is then accepted, and a replay is refused by Circle.
    function test_FinalityRefusalKeepsTheNonceForTheReattestation() public {
        vm.prank(governor);
        arb.reporter.setMinFinalityThreshold(1000);
        (bytes memory sent, Message memory message, bytes32 messageHash, uint256 messageId) = _send(arb, arc, 1000);
        bytes32 nonce = keccak256("re-attested nonce");

        bytes memory early = CCTPMessageV2.fill(sent, nonce, 1000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.FinalityTooLow.selector, 1000, 2000));
        IMessageTransmitterV2(ARC_TRANSMITTER).receiveMessage(early, _attest(early));
        assertEq(IMessageTransmitterV2(ARC_TRANSMITTER).usedNonces(nonce), 0, "nonce burnt by a refused message");
        assertEq(arc.adapter.getHash(ARBITRUM_SEPOLIA, messageId), bytes32(0));

        bytes memory finalized = CCTPMessageV2.fill(sent, nonce, 2000);
        assertTrue(IMessageTransmitterV2(ARC_TRANSMITTER).receiveMessage(finalized, _attest(finalized)));
        assertEq(IMessageTransmitterV2(ARC_TRANSMITTER).usedNonces(nonce), 1);
        assertEq(arc.adapter.getHash(ARBITRUM_SEPOLIA, messageId), messageHash);
        (, , uint32 required) = arc.adapter.sources(ARBITRUM_SEPOLIA_DOMAIN);
        assertEq(required, 2000, "policy unchanged");

        vm.expectRevert(bytes("Nonce already used"));
        IMessageTransmitterV2(ARC_TRANSMITTER).receiveMessage(finalized, _attest(finalized));
        _execute(arc, arb, message, messageId);
    }

    /// A message attested for another sender (here the reporter's address with a dirty high byte) comes
    /// back from Circle's real code with the adapter's own error, nonce unused. Control: the real bytes, same nonce.
    function test_UnauthorizedSenderThroughRealTransmitter() public {
        (bytes memory sent, , bytes32 messageHash, uint256 messageId) = _send(arc, arb);
        bytes32 nonce = keccak256("sender nonce");
        bytes32 dirty = bytes32(uint256(uint160(address(arc.reporter))) | (uint256(1) << 255));
        bytes memory forged = CCTPMessageV2.fill(_withSender(sent, dirty), nonce, 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.UnauthorizedCCTPReceive.selector, ARC_DOMAIN, dirty));
        IMessageTransmitterV2(ARBITRUM_SEPOLIA_TRANSMITTER).receiveMessage(forged, _attest(forged));
        assertEq(IMessageTransmitterV2(ARBITRUM_SEPOLIA_TRANSMITTER).usedNonces(nonce), 0);

        bytes memory real = CCTPMessageV2.fill(sent, nonce, 2000);
        assertTrue(IMessageTransmitterV2(ARBITRUM_SEPOLIA_TRANSMITTER).receiveMessage(real, _attest(real)));
        assertEq(arb.adapter.getHash(ARC, messageId), messageHash);
    }

    /// The mock ignores the attestation; Circle's real code checks it before any handler runs (Attestable.sol
    /// 227-263). A valid message with a wrong attestation (an unknown signer, the attester's signature over other
    /// bytes, none at all) is refused with Circle's own reason. Control: the same message and nonce with the right
    /// attestation is then delivered and stored, which also shows the refusals left the nonce unused.
    function test_WrongAttestationIsRefusedThenTheRightOneDelivers() public {
        (bytes memory sent, Message memory message, bytes32 messageHash, uint256 messageId) = _send(arc, arb);
        bytes32 nonce = keccak256("attestation nonce");
        bytes memory attested = CCTPMessageV2.fill(sent, nonce, 2000);
        IMessageTransmitterV2 transmitter = IMessageTransmitterV2(ARBITRUM_SEPOLIA_TRANSMITTER);

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(uint256(keccak256("not an attester")), keccak256(attested));
        bytes[3] memory wrong = [
            abi.encodePacked(r, s, v),
            _attest(CCTPMessageV2.fill(sent, keccak256("another nonce"), 2000)),
            bytes("")
        ];
        string[3] memory reason = [
            string("Invalid signature: not attester"),
            "Invalid signature: not attester",
            "Invalid attestation length"
        ];
        for (uint256 i = 0; i < wrong.length; i++) {
            vm.expectRevert(bytes(reason[i]));
            transmitter.receiveMessage(attested, wrong[i]);
        }
        // Baselines: these reads follow a revert, which rolls everything back.
        assertEq(transmitter.usedNonces(nonce), 0);
        assertEq(arb.adapter.getHash(ARC, messageId), bytes32(0));

        assertTrue(transmitter.receiveMessage(attested, _attest(attested)));
        assertEq(transmitter.usedNonces(nonce), 1);
        assertEq(arb.adapter.getHash(ARC, messageId), messageHash);
        _execute(arb, arc, message, messageId);
    }

    /// Circle applies `maxMessageBodySize()` when a message is sent, not when one is received. With the Arbitrum
    /// Sepolia transmitter's cap lowered below the reporter's 192-byte body, the route into Arbitrum Sepolia still
    /// delivers and passes the checks of both sides; the route out of it is refused by the real `sendMessage` and by
    /// the reporter side's check. The adapter side still refuses a transmitter that was never initialized, as the
    /// implementation behind Circle's proxy is. vm.setEnv is process-wide: no other test reads the CCTP keys.
    function test_BodySizeCapIsCheckedOnTheSendingSideOnly() public {
        vm.prank(makeAddr("owner"));
        IMessageTransmitterV2Admin(ARBITRUM_SEPOLIA_TRANSMITTER).setMaxMessageBodySize(128);
        assertEq(IMessageTransmitterV2(ARBITRUM_SEPOLIA_TRANSMITTER).maxMessageBodySize(), 128);
        // DeploymentState reads the route's chain ids when it is constructed; the values the other script tests set.
        vm.setEnv("REPORTER_CHAIN_ID", "1");
        vm.setEnv("ADAPTER_CHAIN_ID", "2");
        CCTPInputsHarness inputs = new CCTPInputsHarness();

        // Into Arbitrum Sepolia: the real `receiveMessage` takes the 192-byte body.
        _roundTrip(arc, arb, keccak256("body size nonce"));
        _setRouteEnv(ARC_TRANSMITTER, ARC_DOMAIN, ARBITRUM_SEPOLIA_TRANSMITTER, ARBITRUM_SEPOLIA_DOMAIN);
        inputs.reporterInputs();
        inputs.adapterInputs();

        // The same code never initialized, as the implementation behind Circle's proxy is: localDomain() and
        // version() answer like the proxy's, but nonce 0 is unused, and the adapter side refuses it.
        address uninitialized = makeAddr("uninitialized transmitter");
        vm.etch(uninitialized, CCTPMessageTransmitterV2Code.ARBITRUM_SEPOLIA);
        assertEq(IMessageTransmitterV2(uninitialized).localDomain(), ARBITRUM_SEPOLIA_DOMAIN);
        assertEq(IMessageTransmitterV2(uninitialized).version(), 1);
        assertEq(IMessageTransmitterV2(uninitialized).usedNonces(bytes32(0)), 0);
        _setRouteEnv(ARC_TRANSMITTER, ARC_DOMAIN, uninitialized, ARBITRUM_SEPOLIA_DOMAIN);
        vm.expectRevert(
            bytes(
                string.concat(
                    "CCTP_ADAPTER_TRANSMITTER ",
                    vm.toString(uninitialized),
                    " is not an initialized MessageTransmitterV2 (nonce 0 unused): ",
                    "set the proxy, not the implementation behind it"
                )
            )
        );
        inputs.adapterInputs();

        // Out of Arbitrum Sepolia: the real `sendMessage` refuses the body, and so does the reporter side's check.
        vm.chainId(ARBITRUM_SEPOLIA);
        IHashiReporter[] memory r = new IHashiReporter[](1);
        IHashiAdapter[] memory a = new IHashiAdapter[](1);
        r[0] = IHashiReporter(address(arb.reporter));
        a[0] = IHashiAdapter(address(arc.adapter));
        vm.expectRevert(bytes("Message body exceeds max size"));
        arb.gateway.dispatch(ARC, 1, makeAddr("receiver"), "ping", r, a);
        _setRouteEnv(ARBITRUM_SEPOLIA_TRANSMITTER, ARBITRUM_SEPOLIA_DOMAIN, ARC_TRANSMITTER, ARC_DOMAIN);
        vm.expectRevert(
            bytes(
                string.concat(
                    "CCTP_REPORTER_TRANSMITTER ",
                    vm.toString(ARBITRUM_SEPOLIA_TRANSMITTER),
                    " takes message bodies up to 128 bytes; the reporter sends 192 for one message"
                )
            )
        );
        inputs.reporterInputs();
        inputs.adapterInputs();

        // The boundary on the sending side: a cap one byte below the body is refused, a cap equal to it is enough.
        vm.prank(makeAddr("owner"));
        IMessageTransmitterV2Admin(ARBITRUM_SEPOLIA_TRANSMITTER).setMaxMessageBodySize(191);
        vm.expectRevert(
            bytes(
                string.concat(
                    "CCTP_REPORTER_TRANSMITTER ",
                    vm.toString(ARBITRUM_SEPOLIA_TRANSMITTER),
                    " takes message bodies up to 191 bytes; the reporter sends 192 for one message"
                )
            )
        );
        inputs.reporterInputs();
        vm.prank(makeAddr("owner"));
        IMessageTransmitterV2Admin(ARBITRUM_SEPOLIA_TRANSMITTER).setMaxMessageBodySize(192);
        inputs.reporterInputs();
    }

    // ---------- helpers ----------

    function _deploy(
        uint256 chainId,
        address transmitter,
        uint256 remoteChainId,
        uint32 remoteDomain
    ) internal returns (Side memory side) {
        vm.chainId(chainId);
        side.chainId = chainId;
        side.transmitter = transmitter;
        side.yaho = new Yaho();
        side.gateway = new GatewayHarness(address(side.yaho));
        side.reporter = new CCTPReporter(address(side.yaho), transmitter, 2000, governor, address(0));
        side.adapter = new CCTPAdapter(transmitter, governor);
        vm.startPrank(governor);
        side.reporter.setDomainByChainId(remoteChainId, remoteDomain);
        side.reporter.setDispatcher(address(side.gateway));
        vm.stopPrank();
    }

    function _roundTrip(Side memory from, Side memory to, bytes32 nonce) internal {
        (bytes memory sent, Message memory message, bytes32 messageHash, uint256 messageId) = _send(from, to);
        bytes memory attested = CCTPMessageV2.fill(sent, nonce, 2000);
        assertTrue(IMessageTransmitterV2(to.transmitter).receiveMessage(attested, _attest(attested)));
        assertEq(IMessageTransmitterV2(to.transmitter).usedNonces(nonce), 1);
        assertEq(to.adapter.getHash(from.chainId, messageId), messageHash);
        assertEq(to.adapter.getHash(IMessageTransmitterV2(from.transmitter).localDomain(), messageId), bytes32(0));
        _execute(to, from, message, messageId);
    }

    /// @dev `_send` from a reporter that asks for 2000, as `_deploy` sets it.
    function _send(
        Side memory from,
        Side memory to
    ) internal returns (bytes memory sent, Message memory message, bytes32 messageHash, uint256 messageId) {
        return _send(from, to, 2000);
    }

    /// @dev Dispatches "ping" from `from` to `to` through the gateway and Yaho, and checks the real MessageSent, which
    /// asks for `minFinalityThreshold`.
    function _send(
        Side memory from,
        Side memory to,
        uint32 minFinalityThreshold
    ) internal returns (bytes memory sent, Message memory message, bytes32 messageHash, uint256 messageId) {
        vm.chainId(from.chainId);
        IHashiReporter[] memory r = new IHashiReporter[](1);
        IHashiAdapter[] memory a = new IHashiAdapter[](1);
        r[0] = IHashiReporter(address(from.reporter));
        a[0] = IHashiAdapter(address(to.adapter));
        address target = makeAddr("receiver");
        message = Message(from.yaho.currentNonce(), to.chainId, 1, address(from.gateway), target, "ping", r, a);
        messageHash = from.yaho.calculateMessageHash(message);
        messageId = from.yaho.calculateMessageId(from.chainId, address(from.yaho), messageHash);

        vm.recordLogs();
        from.gateway.dispatch(to.chainId, 1, target, "ping", r, a);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == from.transmitter && logs[i].topics[0] == IMessageTransmitterV2.MessageSent.selector
            ) {
                sent = abi.decode(logs[i].data, (bytes));
                found++;
            }
        }
        assertEq(found, 1, "one MessageSent from the real transmitter");

        (CCTPMessageV2.Header memory h, bytes memory body) = CCTPMessageV2.decode(sent);
        assertEq(h.version, 1);
        assertEq(h.sourceDomain, IMessageTransmitterV2(from.transmitter).localDomain());
        assertEq(h.destinationDomain, IMessageTransmitterV2(to.transmitter).localDomain());
        assertEq(h.nonce, bytes32(0));
        assertEq(h.sender, bytes32(uint256(uint160(address(from.reporter)))));
        assertEq(h.recipient, bytes32(uint256(uint160(address(to.adapter)))));
        assertEq(h.destinationCaller, bytes32(0));
        assertEq(h.minFinalityThreshold, minFinalityThreshold);
        assertEq(h.finalityThresholdExecuted, 0);
        uint256[] memory ids = new uint256[](1);
        bytes32[] memory hashes = new bytes32[](1);
        ids[0] = messageId;
        hashes[0] = messageHash;
        assertEq(body, abi.encode(ids, hashes));
        vm.chainId(to.chainId);
    }

    /// @dev Yaru on the destination executes the message the adapter vouched for.
    function _execute(Side memory to, Side memory from, Message memory message, uint256 messageId) internal {
        vm.chainId(to.chainId);
        Yaru yaru = new Yaru(address(new Hashi()), address(from.yaho), from.chainId);
        RecordingReceiver target = new RecordingReceiver();
        vm.etch(message.receiver, address(target).code);
        Message[] memory messages = new Message[](1);
        messages[0] = message;
        yaru.executeMessages(messages);
        assertEq(RecordingReceiver(message.receiver).lastMessageId(), messageId);
        assertEq(RecordingReceiver(message.receiver).lastSourceChainId(), from.chainId);
        assertEq(RecordingReceiver(message.receiver).lastSender(), address(from.gateway));
    }

    /// @dev One 65-byte signature r | s | v over keccak256(message), no prefix (Attestable.sol:227-263).
    function _attest(bytes memory message) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(attesterKey, keccak256(message));
        return abi.encodePacked(r, s, v);
    }

    function _withSender(bytes memory message, bytes32 sender) internal pure returns (bytes memory copy) {
        (CCTPMessageV2.Header memory h, bytes memory body) = CCTPMessageV2.decode(message);
        h.sender = sender;
        return CCTPMessageV2.format(h, body);
    }

    function _assertTransmitter(address transmitter, uint32 domain) internal view {
        assertEq(IMessageTransmitterV2(transmitter).localDomain(), domain);
        assertEq(IMessageTransmitterV2(transmitter).version(), 1);
        assertEq(IMessageTransmitterV2(transmitter).maxMessageBodySize(), 8192);
        assertEq(IMessageTransmitterV2(transmitter).usedNonces(bytes32(0)), 1);
        assertEq(IMessageTransmitterV2Admin(transmitter).signatureThreshold(), 1);
        assertEq(IMessageTransmitterV2Admin(transmitter).getNumEnabledAttesters(), 1);
        assertTrue(IMessageTransmitterV2Admin(transmitter).isEnabledAttester(vm.addr(attesterKey)));
    }

    /// @dev The CCTP keys of one route, as deploy-route.sh exports them.
    function _setRouteEnv(
        address reporterTransmitter,
        uint32 reporterDomain,
        address adapterTransmitter,
        uint32 adapterDomain
    ) internal {
        vm.setEnv("CCTP_REPORTER_TRANSMITTER", vm.toString(reporterTransmitter));
        vm.setEnv("CCTP_REPORTER_DOMAIN", vm.toString(reporterDomain));
        vm.setEnv("CCTP_ADAPTER_TRANSMITTER", vm.toString(adapterTransmitter));
        vm.setEnv("CCTP_ADAPTER_DOMAIN", vm.toString(adapterDomain));
        vm.setEnv("CCTP_MIN_FINALITY_THRESHOLD", "2000");
    }
}

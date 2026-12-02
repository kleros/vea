// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {Yaru} from "@hashi/Yaru.sol";
import {Hashi} from "@hashi/Hashi.sol";
import {IReporter as IHashiReporter} from "@hashi/interfaces/IReporter.sol";
import {IAdapter as IHashiAdapter} from "@hashi/interfaces/IAdapter.sol";
import {Message} from "@hashi/interfaces/IMessage.sol";
import {Governed} from "../src/governance/Governed.sol";
import {IAdapter} from "../src/interfaces/IAdapter.sol";
import {CCTPAdapter} from "../src/adapters/cctp/CCTPAdapter.sol";
import {IMessageHandlerV2} from "../src/adapters/cctp/interfaces/IMessageHandlerV2.sol";
import {IMessageTransmitterV2} from "../src/adapters/cctp/interfaces/IMessageTransmitterV2.sol";
import {VeashiTestBase} from "./utils/VeashiTestBase.sol";
import {RecordingReceiver} from "./utils/Mocks.sol";
import {CCTPMessageV2, MockMessageTransmitterV2, FalseMessageHandler, NonceObservingHandler, NotATransmitter} from "./utils/CCTPMocks.sol";

/// @notice SPEC A3/A4 TA2, TA4: CCTPAdapter stores a delivery only from its transmitter, from the full bytes32
/// reporter of a mapped domain, at or above that source's finality, with a well-formed body, under the EVM chain id.
/// The adapter lives on Story (domain 40) and takes reports from Arbitrum (chain 42161, domain 3).
contract VACCTPAdapterTest is VeashiTestBase {
    /// @dev The four ways a message reaches a handler: a direct call to each handler, and through the transmitter
    /// at 2000 (finalized handler) or at 1000 with the source set to 1000 (unfinalized handler).
    enum Route {
        DirectFinalized,
        DirectUnfinalized,
        MockFinalized,
        MockUnfinalized
    }

    struct Delivery {
        Route route;
        address via;
        uint32 domain;
        bytes32 sender;
        bytes32 nonce;
        uint32 finality;
        bytes body;
    }

    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant OPTIMISM = 10;
    uint256 internal constant BASE = 8453;
    uint32 internal constant OPTIMISM_CCTP_DOMAIN = 2;
    uint32 internal constant BASE_CCTP_DOMAIN = 6;

    uint256 internal constant ID = 7;
    bytes32 internal constant HASH = keccak256("hash");
    bytes32 internal constant NONCE = keccak256("nonce");

    MockMessageTransmitterV2 internal storyTransmitter;
    CCTPAdapter internal adapter;
    address internal opReporter = makeAddr("opReporter");
    address internal receiver = makeAddr("receiver");

    function setUp() public override {
        super.setUp();
        // Story side, configured on Story's chain id: the setter refuses the local chain (so CCIPAdapter.t.sol:26-31,
        // which configures on Arbitrum, cannot be copied as is). The chain id stays Story's.
        vm.chainId(STORY);
        storyTransmitter = new MockMessageTransmitterV2(STORY_CCTP_DOMAIN);
        adapter = new CCTPAdapter(address(storyTransmitter), governor);
        vm.prank(governor);
        adapter.setReporterByChain(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 2000);
    }

    // ---------- TA4: end to end with the real Yaho, Yaru and Hashi ----------

    /// TA4: gateway -> Yaho -> CCTPReporter -> transmitter (Arbitrum) -> attested bytes -> transmitter (Story) ->
    /// CCTPAdapter -> Yaru.executeMessages -> receiver, threshold 1, one adapter. Stored under 42161, not domain 3.
    function test_EndToEndFinalized() public {
        _endToEnd(2000, 2000);
    }

    /// TA4 at 1000: the reporter and the adapter's source both at 1000, delivered through the unfinalized handler.
    function test_EndToEndConfirmed() public {
        vm.prank(governor);
        adapter.setReporterByChain(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 1000);
        vm.prank(governor);
        cctpReporter.setMinFinalityThreshold(1000);
        _endToEnd(1000, 1000);
    }

    function _endToEnd(uint32 minFinality, uint32 executed) internal {
        RecordingReceiver target = new RecordingReceiver();
        IHashiReporter[] memory r = new IHashiReporter[](1);
        IHashiAdapter[] memory a = new IHashiAdapter[](1);
        r[0] = IHashiReporter(address(cctpReporter));
        a[0] = IHashiAdapter(address(adapter));

        vm.chainId(ARBITRUM);
        (Message memory message, bytes32 messageHash, uint256 messageId) = _next(
            address(gateway),
            STORY,
            1,
            address(target),
            "ping",
            r,
            a
        );
        vm.recordLogs();
        gateway.dispatch(STORY, 1, address(target), "ping", r, a);
        bytes memory sent = _sentMessage(vm.getRecordedLogs(), address(cctpTransmitter));
        (CCTPMessageV2.Header memory h, ) = CCTPMessageV2.decode(sent);
        assertEq(h.minFinalityThreshold, minFinality);

        vm.chainId(STORY);
        bytes memory attested = CCTPMessageV2.fill(sent, NONCE, executed);
        vm.expectEmit(address(adapter));
        emit IAdapter.HashStored(messageId, messageHash);
        assertTrue(storyTransmitter.receiveMessage(attested, ""));
        assertEq(storyTransmitter.usedNonces(NONCE), 1);
        assertEq(adapter.getHash(ARBITRUM, messageId), messageHash);
        assertEq(adapter.getHash(ARBITRUM_CCTP_DOMAIN, messageId), bytes32(0));

        Yaru yaru = new Yaru(address(new Hashi()), address(yaho), ARBITRUM);
        Message[] memory messages = new Message[](1);
        messages[0] = message;
        yaru.executeMessages(messages);
        assertEq(target.lastMessageId(), messageId);
        assertEq(target.lastSourceChainId(), ARBITRUM);
        assertEq(target.lastSender(), address(gateway));
        assertEq(target.lastData(), "ping");

        // A replay of the attested bytes fails at the transmitter.
        vm.expectRevert(bytes("Nonce already used"));
        storyTransmitter.receiveMessage(attested, "");
    }

    // ---------- TA2 negatives: each on the four routes, each with its positive control ----------

    /// TA2 (a), RA10.1: a caller other than the transmitter (a stranger directly, or another transmitter instance
    /// delivering the same bytes) reverts `NotMessageTransmitter(caller)`. Control: the same bytes from the transmitter.
    function test_CallerNotTransmitterIsRefused() public {
        MockMessageTransmitterV2 rogue = new MockMessageTransmitterV2(STORY_CCTP_DOMAIN);
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            d.via = _isDirect(d.route) ? stranger : address(rogue);
            _refuse(d, abi.encodeWithSelector(CCTPAdapter.NotMessageTransmitter.selector, d.via));
            if (_isDirect(d.route)) {
                // The source reporter itself is not the transmitter either.
                d.via = address(cctpReporter);
                _refuse(d, abi.encodeWithSelector(CCTPAdapter.NotMessageTransmitter.selector, d.via));
            }

            d.via = address(storyTransmitter);
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (b), RA10.2: a wrong sender, and the reporter's address with any of its high 12 bytes set, revert
    /// `UnauthorizedCCTPReceive(domain, sender)`. Controls: the same bytes once the governor makes that sender the
    /// reporter; for the dirty sender, which no setter can register, the same nonce with the clean sender.
    function test_WrongSenderIsRefused() public {
        bytes32 good = _pad(address(cctpReporter));
        bytes32[3] memory dirty = [
            good | bytes32(uint256(1) << 255),
            good | bytes32(uint256(1) << 160),
            good | bytes32(type(uint256).max << 160)
        ];
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            d.sender = _pad(stranger);
            _refuse(d, _unauthorized(d));
            _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, stranger, _threshold(d.route));
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);

            snapshot = vm.snapshotState();
            d = _prepare(Route(i));
            for (uint256 j = 0; j < dirty.length; j++) {
                d.sender = dirty[j];
                _refuse(d, _unauthorized(d));
            }
            d.sender = good;
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (c), RA10.2: the reporter's own address from an unmapped domain is refused. Control: the same bytes once
    /// that domain is mapped (to its own chain id, where it is stored).
    function test_UnmappedDomainIsRefused() public {
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            d.domain = BASE_CCTP_DOMAIN;
            _refuse(d, _unauthorized(d));
            _setSource(BASE, BASE_CCTP_DOMAIN, address(cctpReporter), _threshold(d.route));
            _accept(d, BASE);
            assertEq(adapter.getHash(ARBITRUM, ID), bytes32(0));
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (d), RA10.2: an unset entry never matches a zero sender: a never-mapped domain, and a domain mapped then
    /// unset. Control: a zero sender can never be a reporter (`ZeroReporter`), so the same nonce from the reporter
    /// once the domain is mapped.
    function test_UnsetEntryWithZeroSenderIsRefused() public {
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            d.sender = bytes32(0);
            d.domain = BASE_CCTP_DOMAIN;
            _refuse(d, _unauthorized(d));
            vm.prank(governor);
            adapter.unsetReporterByDomain(ARBITRUM_CCTP_DOMAIN);
            d.domain = ARBITRUM_CCTP_DOMAIN;
            _refuse(d, _unauthorized(d));

            _setSource(BASE, BASE_CCTP_DOMAIN, address(cctpReporter), _threshold(d.route));
            d.domain = BASE_CCTP_DOMAIN;
            d.sender = _pad(address(cctpReporter));
            _accept(d, BASE);
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (e): domains X (3, Arbitrum, cctpReporter) and Y (2, Optimism, opReporter). X's reporter arriving from
    /// domain Y is refused; Y's own delivery is stored under Y's chain id and not X's. Control: the same bytes once
    /// the governor makes X's reporter Y's reporter, stored under Y's chain id.
    function test_ReporterOfOneDomainIsRefusedFromAnother() public {
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            _setSource(OPTIMISM, OPTIMISM_CCTP_DOMAIN, opReporter, _threshold(d.route));
            d.domain = OPTIMISM_CCTP_DOMAIN;
            _refuse(d, _unauthorized(d));

            Delivery memory own = _prepare(Route(i));
            own.domain = OPTIMISM_CCTP_DOMAIN;
            own.sender = _pad(opReporter);
            own.nonce = keccak256("own nonce");
            own.body = _body(ID + 1, keccak256("own hash"));
            _send(own, "");
            assertEq(adapter.getHash(OPTIMISM, ID + 1), keccak256("own hash"));
            assertEq(adapter.getHash(ARBITRUM, ID + 1), bytes32(0));
            assertEq(adapter.getHash(OPTIMISM_CCTP_DOMAIN, ID + 1), bytes32(0));

            _setSource(OPTIMISM, OPTIMISM_CCTP_DOMAIN, address(cctpReporter), _threshold(d.route));
            _accept(d, OPTIMISM);
            assertEq(adapter.getHash(ARBITRUM, ID), bytes32(0));
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (e): two sources registered at once and left fixed, X (domain 3, Arbitrum, cctpReporter) and Y (domain
    /// 2, Optimism, opReporter), Y registered last. On each route X's reporter is refused from Y and Y's reporter from
    /// X; then, with no setter call in between, X from X and Y from Y are each stored under their own chain id only.
    /// Each control reuses the refused delivery's nonce with only the domain corrected.
    function test_TwoFixedSourcesEachAcceptOnlyTheirOwnReporter() public {
        bytes32 yHash = keccak256("y hash");
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory x = _prepare(Route(i));
            _setSource(OPTIMISM, OPTIMISM_CCTP_DOMAIN, opReporter, _threshold(x.route));
            Delivery memory y = _default(Route(i));
            y.sender = _pad(opReporter);
            y.nonce = keccak256("y nonce");
            y.body = _body(ID + 1, yHash);

            // X's reporter from Y, then Y's reporter from X.
            x.domain = OPTIMISM_CCTP_DOMAIN;
            _refuse(x, _unauthorized(x));
            y.domain = ARBITRUM_CCTP_DOMAIN;
            _refuse(y, _unauthorized(y));

            // Each from its own domain, same nonce.
            x.domain = ARBITRUM_CCTP_DOMAIN;
            _accept(x, ARBITRUM);
            assertEq(adapter.getHash(OPTIMISM, ID), bytes32(0), "X stored under Y's chain id");
            y.domain = OPTIMISM_CCTP_DOMAIN;
            _send(y, "");
            assertEq(adapter.getHash(OPTIMISM, ID + 1), yHash, "Y not stored under its chain id");
            assertEq(adapter.getHash(ARBITRUM, ID + 1), bytes32(0), "Y stored under X's chain id");
            assertEq(adapter.getHash(OPTIMISM_CCTP_DOMAIN, ID + 1), bytes32(0), "Y stored under its domain");
            _assertSource(ARBITRUM_CCTP_DOMAIN, ARBITRUM, address(cctpReporter), _threshold(x.route));
            _assertSource(OPTIMISM_CCTP_DOMAIN, OPTIMISM, opReporter, _threshold(x.route));
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (f), RA10.3, RA11: finality 1000 (or 1999) into a 2000 source reverts `FinalityTooLow`, by either handler
    /// and through the transmitter; the same nonce is then accepted at 2000 with the policy unchanged, and a replay of
    /// it fails. Separately, the same message at 1000 is accepted once the source is set to 1000.
    function test_FinalityBelowTheSourceIsRefused() public {
        for (uint8 i = 0; i < 4; i++) {
            Delivery memory d = _default(Route(i));
            uint32[2] memory low = [uint32(1000), 1999];
            for (uint256 j = 0; j < low.length; j++) {
                d.finality = low[j];
                _refuse(d, abi.encodeWithSelector(CCTPAdapter.FinalityTooLow.selector, low[j], 2000));
            }
        }

        // Through the transmitter: the refused message re-attested at 2000 goes through, policy unchanged. Only the
        // executed finality changes: the requested threshold stays the 1000 the message was sent with.
        Delivery memory early = _default(Route.MockUnfinalized);
        uint256 snapshot = vm.snapshotState();
        bytes memory finalized = CCTPMessageV2.fill(_message(early), early.nonce, 2000);
        (CCTPMessageV2.Header memory h, ) = CCTPMessageV2.decode(finalized);
        assertEq(h.minFinalityThreshold, 1000, "requested threshold changed");
        assertEq(h.finalityThresholdExecuted, 2000);
        assertTrue(storyTransmitter.receiveMessage(finalized, ""));
        assertEq(adapter.getHash(ARBITRUM, ID), HASH, "not stored under the chain id");
        assertEq(adapter.getHash(ARBITRUM_CCTP_DOMAIN, ID), bytes32(0), "stored under the domain");
        assertEq(storyTransmitter.usedNonces(NONCE), 1);
        (, , uint32 required) = adapter.sources(ARBITRUM_CCTP_DOMAIN);
        assertEq(required, 2000, "policy unchanged");
        vm.expectRevert(bytes("Nonce already used"));
        storyTransmitter.receiveMessage(finalized, "");
        vm.revertToState(snapshot);

        // Separately: the same message at 1000 once the source is set to 1000.
        _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 1000);
        _accept(early, ARBITRUM);
        _send(early, abi.encodeWithSignature("Error(string)", "Nonce already used"));

        // A 1000 source still refuses less than 1000.
        Delivery memory lower = _default(Route.DirectUnfinalized);
        lower.finality = 999;
        lower.body = _body(ID + 1, HASH);
        _send(lower, abi.encodeWithSelector(CCTPAdapter.FinalityTooLow.selector, 999, 1000));
    }

    /// TA2 (f): two sources with different thresholds at once, X (Arbitrum) at 2000 and Y (Optimism) at 1000,
    /// registered in that order and left fixed. At 1000, X is refused `FinalityTooLow(1000, 2000)` on both handlers
    /// and through the transmitter while Y is stored; then X's same nonce is accepted at 2000.
    function test_EachSourceKeepsItsOwnThreshold() public {
        _setSource(OPTIMISM, OPTIMISM_CCTP_DOMAIN, opReporter, 1000);

        Route[3] memory early = [Route.DirectFinalized, Route.DirectUnfinalized, Route.MockUnfinalized];
        for (uint256 i = 0; i < early.length; i++) {
            Delivery memory x = _default(early[i]);
            x.finality = 1000;
            _refuse(x, abi.encodeWithSelector(CCTPAdapter.FinalityTooLow.selector, 1000, 2000));
        }

        Delivery memory y = _default(Route.MockUnfinalized);
        y.domain = OPTIMISM_CCTP_DOMAIN;
        y.sender = _pad(opReporter);
        y.nonce = keccak256("y nonce");
        y.body = _body(ID + 1, keccak256("y hash"));
        _send(y, "");
        assertEq(adapter.getHash(OPTIMISM, ID + 1), keccak256("y hash"));
        assertEq(adapter.getHash(ARBITRUM, ID + 1), bytes32(0));

        // X's message refused through the transmitter, re-attested at 2000: only the executed finality changes.
        Delivery memory refused = _default(Route.MockUnfinalized);
        bytes memory finalized = CCTPMessageV2.fill(_message(refused), refused.nonce, 2000);
        (CCTPMessageV2.Header memory h, ) = CCTPMessageV2.decode(finalized);
        assertEq(h.minFinalityThreshold, 1000, "requested threshold changed");
        assertEq(h.finalityThresholdExecuted, 2000);
        assertTrue(storyTransmitter.receiveMessage(finalized, ""));
        assertEq(adapter.getHash(ARBITRUM, ID), HASH, "not stored under the chain id");
        assertEq(adapter.getHash(ARBITRUM_CCTP_DOMAIN, ID), bytes32(0), "stored under the domain");
        assertEq(storyTransmitter.usedNonces(NONCE), 1);
        _assertSource(ARBITRUM_CCTP_DOMAIN, ARBITRUM, address(cctpReporter), 2000);
        _assertSource(OPTIMISM_CCTP_DOMAIN, OPTIMISM, opReporter, 1000);
    }

    /// TA2 (g), RA8: after `unsetReporterByDomain` the reporter is refused. Control: set again, the same bytes go.
    function test_ReporterIsRefusedAfterUnset() public {
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            vm.expectEmit(address(adapter));
            emit CCTPAdapter.ReporterSet(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(0), 0);
            vm.prank(governor);
            adapter.unsetReporterByDomain(ARBITRUM_CCTP_DOMAIN);
            _refuse(d, _unauthorized(d));

            _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), _threshold(d.route));
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);
        }
    }

    /// RA10: the four checks run in this order. With every fault at once (wrong caller, wrong sender, finality one
    /// below the source's, bad body) the caller check answers; removing one fault at a time brings out the sender,
    /// then the finality, then the body. Control: with all four removed, the same nonce is stored.
    function test_ChecksRunInOrder() public {
        MockMessageTransmitterV2 rogue = new MockMessageTransmitterV2(STORY_CCTP_DOMAIN);
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            uint32 required = _threshold(d.route);
            d.via = _isDirect(d.route) ? stranger : address(rogue);
            d.sender = _pad(stranger);
            d.finality = required - 1;
            d.body = hex"01";
            _refuse(d, abi.encodeWithSelector(CCTPAdapter.NotMessageTransmitter.selector, d.via));

            d.via = address(storyTransmitter);
            _refuse(d, _unauthorized(d));
            d.sender = _pad(address(cctpReporter));
            _refuse(d, abi.encodeWithSelector(CCTPAdapter.FinalityTooLow.selector, required - 1, required));
            d.finality = required;
            _refuse(d, abi.encodeWithSelector(CCTPAdapter.InvalidPayload.selector));
            d.body = _body(ID, HASH);
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);
        }
    }

    /// TA2 (h), RA10.4: a malformed body, empty arrays, and either array longer than the other revert
    /// `InvalidPayload`. Only the exact layout of `abi.encode(ids, hashes)` is accepted. Control: the same nonce with
    /// a well-formed body.
    function test_MalformedPayloadIsRefused() public {
        bytes[] memory bodies = _badBodies();
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _prepare(Route(i));
            for (uint256 j = 0; j < bodies.length; j++) {
                d.body = bodies[j];
                _refuse(d, abi.encodeWithSelector(CCTPAdapter.InvalidPayload.selector));
            }
            d.body = _body(ID, HASH);
            _accept(d, ARBITRUM);
            vm.revertToState(snapshot);
        }
    }

    /// RA10.4: two ids and two hashes in one body are stored under the chain id.
    function test_TwoMessagesInOneBodyAreStored() public {
        uint256[] memory ids = new uint256[](2);
        bytes32[] memory hashes = new bytes32[](2);
        (ids[0], ids[1]) = (ID, ID + 1);
        (hashes[0], hashes[1]) = (HASH, keccak256("second"));
        Delivery memory d = _default(Route.MockFinalized);
        d.body = abi.encode(ids, hashes);
        _send(d, "");
        assertEq(adapter.getHash(ARBITRUM, ID), HASH);
        assertEq(adapter.getHash(ARBITRUM, ID + 1), keccak256("second"));
    }

    // ---------- TA2 positives ----------

    /// TA2, RA9: a source on domain 0 (Ethereum) is refused until mapped, then works; stored under chain id 1.
    function test_SourceOnDomainZeroWorksOnceMapped() public {
        address ethReporter = makeAddr("ethReporter");
        for (uint8 i = 0; i < 4; i++) {
            uint256 snapshot = vm.snapshotState();
            Delivery memory d = _default(Route(i));
            d.domain = 0;
            d.sender = _pad(ethReporter);
            _refuse(d, _unauthorized(d));
            (uint32 domain, bool isSet) = adapter.sourceDomains(ETHEREUM);
            assertFalse(isSet);

            _setSource(ETHEREUM, 0, ethReporter, _threshold(d.route));
            (domain, isSet) = adapter.sourceDomains(ETHEREUM);
            assertEq(domain, 0);
            assertTrue(isSet);
            (uint256 chainId, bytes32 reporter, uint32 threshold) = adapter.sources(0);
            assertEq(chainId, ETHEREUM);
            assertEq(reporter, _pad(ethReporter));
            assertEq(threshold, _threshold(d.route));
            _accept(d, ETHEREUM);
            vm.revertToState(snapshot);
        }
    }

    /// TA2, RA10.5: a direct delivery from the transmitter returns true, emits `HashStored` and is stored under the
    /// EVM chain id only, never under the CCTP domain.
    function test_DeliveryStoredUnderChainIdNotDomain() public {
        bytes memory body = _body(ID, HASH);
        vm.expectEmit(address(adapter));
        emit IAdapter.HashStored(ID, HASH);
        vm.prank(address(storyTransmitter));
        assertTrue(
            adapter.handleReceiveFinalizedMessage(ARBITRUM_CCTP_DOMAIN, _pad(address(cctpReporter)), 2000, body)
        );
        assertEq(adapter.getHash(ARBITRUM, ID), HASH);
        assertEq(adapter.getHash(ARBITRUM_CCTP_DOMAIN, ID), bytes32(0));
        assertEq(adapter.getHash(STORY, ID), bytes32(0));
        assertEq(adapter.getHash(STORY_CCTP_DOMAIN, ID), bytes32(0));
    }

    /// RA12: the handlers make no external call (through the transmitter and directly).
    function test_HandlersMakeNoExternalCall() public {
        vm.startStateDiffRecording();
        _send(_default(Route.MockFinalized), "");
        _assertNoCallFrom(vm.stopAndReturnStateDiff(), address(adapter));

        Delivery memory d = _default(Route.DirectUnfinalized);
        _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 1000);
        d.body = _body(ID + 1, HASH);
        vm.startStateDiffRecording();
        _send(d, "");
        _assertNoCallFrom(vm.stopAndReturnStateDiff(), address(adapter));
        assertEq(adapter.getHash(ARBITRUM, ID + 1), HASH, "control: stored");
    }

    /// RA12, last clause: neither governor setter makes an external call (the adapter's only other one is
    /// `localDomain()` in its constructor). Only the setter call is recorded.
    function test_SettersMakeNoExternalCall() public {
        bytes[2] memory calls = [
            abi.encodeCall(CCTPAdapter.setReporterByChain, (OPTIMISM, OPTIMISM_CCTP_DOMAIN, opReporter, 2000)),
            abi.encodeCall(CCTPAdapter.unsetReporterByDomain, (OPTIMISM_CCTP_DOMAIN))
        ];
        for (uint256 i = 0; i < calls.length; i++) {
            vm.startStateDiffRecording();
            vm.prank(governor);
            (bool success, ) = address(adapter).call(calls[i]);
            VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
            assertTrue(success, "setter failed");
            _assertNoCallFrom(accesses, address(adapter));
        }
        (, bool isSet) = adapter.sourceDomains(OPTIMISM);
        assertFalse(isSet);
    }

    // ---------- setters (RA7-RA9) ----------

    /// RA7: every refusal of `setReporterByChain`; nothing is written.
    function test_SetReporterByChainRefusals() public {
        address reporter = makeAddr("reporter");
        vm.startPrank(governor);
        vm.expectRevert(CCTPAdapter.ZeroReporter.selector);
        adapter.setReporterByChain(OPTIMISM, OPTIMISM_CCTP_DOMAIN, address(0), 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidChainId.selector, 0));
        adapter.setReporterByChain(0, OPTIMISM_CCTP_DOMAIN, reporter, 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidChainId.selector, STORY));
        adapter.setReporterByChain(STORY, OPTIMISM_CCTP_DOMAIN, reporter, 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidDomain.selector, STORY_CCTP_DOMAIN));
        adapter.setReporterByChain(OPTIMISM, STORY_CCTP_DOMAIN, reporter, 2000);
        uint32[6] memory bad = [uint32(0), 999, 1001, 1999, 2001, type(uint32).max];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidFinalityThreshold.selector, bad[i]));
            adapter.setReporterByChain(OPTIMISM, OPTIMISM_CCTP_DOMAIN, reporter, bad[i]);
        }
        (uint256 chainId, , ) = adapter.sources(OPTIMISM_CCTP_DOMAIN);
        assertEq(chainId, 0);
        (, bool isSet) = adapter.sourceDomains(OPTIMISM);
        assertFalse(isSet);

        // Positive controls: 1000 and 2000, with the event and both maps.
        vm.expectEmit(address(adapter));
        emit CCTPAdapter.ReporterSet(OPTIMISM, OPTIMISM_CCTP_DOMAIN, reporter, 1000);
        adapter.setReporterByChain(OPTIMISM, OPTIMISM_CCTP_DOMAIN, reporter, 1000);
        adapter.setReporterByChain(BASE, BASE_CCTP_DOMAIN, reporter, 2000);
        vm.stopPrank();
        _assertSource(OPTIMISM_CCTP_DOMAIN, OPTIMISM, reporter, 1000);
        _assertSource(BASE_CCTP_DOMAIN, BASE, reporter, 2000);
    }

    /// RA7: one chain id has at most one domain and one domain at most one chain id, domain 0 included. The error
    /// names the EXISTING mapping in the way, the domain's when both conflict. Controls: after the unset, both
    /// registrations go through.
    function test_SourceAlreadySet() public {
        address reporter = makeAddr("reporter");
        vm.startPrank(governor);
        // Domain 3 is Arbitrum's: Optimism cannot take it.
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceAlreadySet.selector, ARBITRUM, ARBITRUM_CCTP_DOMAIN));
        adapter.setReporterByChain(OPTIMISM, ARBITRUM_CCTP_DOMAIN, reporter, 2000);
        // Arbitrum is on domain 3: it cannot take domain 2 as well.
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceAlreadySet.selector, ARBITRUM, ARBITRUM_CCTP_DOMAIN));
        adapter.setReporterByChain(ARBITRUM, OPTIMISM_CCTP_DOMAIN, reporter, 2000);

        // The same two cases on domain 0.
        adapter.setReporterByChain(ETHEREUM, 0, reporter, 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceAlreadySet.selector, ETHEREUM, 0));
        adapter.setReporterByChain(OPTIMISM, 0, reporter, 2000);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceAlreadySet.selector, ETHEREUM, 0));
        adapter.setReporterByChain(ETHEREUM, OPTIMISM_CCTP_DOMAIN, reporter, 2000);
        (, bool isSet) = adapter.sourceDomains(OPTIMISM);
        assertFalse(isSet);

        // Both conflicts at once: domain 0 is Ethereum's AND Arbitrum is on domain 3. The domain check answers
        // first, so the error names Ethereum's mapping, not Arbitrum's (ARBITRUM, ARBITRUM_CCTP_DOMAIN).
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceAlreadySet.selector, ETHEREUM, 0));
        adapter.setReporterByChain(ARBITRUM, 0, reporter, 2000);

        // Controls: once unset, the domain and the chain id are free again.
        adapter.unsetReporterByDomain(ARBITRUM_CCTP_DOMAIN);
        adapter.unsetReporterByDomain(0);
        adapter.setReporterByChain(OPTIMISM, ARBITRUM_CCTP_DOMAIN, reporter, 2000);
        adapter.setReporterByChain(ARBITRUM, OPTIMISM_CCTP_DOMAIN, reporter, 2000);
        adapter.setReporterByChain(ETHEREUM, BASE_CCTP_DOMAIN, reporter, 2000);
        vm.stopPrank();
        _assertSource(ARBITRUM_CCTP_DOMAIN, OPTIMISM, reporter, 2000);
        _assertSource(OPTIMISM_CCTP_DOMAIN, ARBITRUM, reporter, 2000);
        _assertSource(BASE_CCTP_DOMAIN, ETHEREUM, reporter, 2000);
    }

    /// RA7: the same (chainId, domain) again updates the reporter and the threshold; the old reporter is refused.
    function test_SetReporterByChainUpdatesInPlace() public {
        address newReporter = makeAddr("newReporter");
        vm.expectEmit(address(adapter));
        emit CCTPAdapter.ReporterSet(ARBITRUM, ARBITRUM_CCTP_DOMAIN, newReporter, 1000);
        vm.prank(governor);
        adapter.setReporterByChain(ARBITRUM, ARBITRUM_CCTP_DOMAIN, newReporter, 1000);
        _assertSource(ARBITRUM_CCTP_DOMAIN, ARBITRUM, newReporter, 1000);

        Delivery memory d = _default(Route.MockUnfinalized);
        _refuse(d, _unauthorized(d));
        d.sender = _pad(newReporter);
        _accept(d, ARBITRUM);
    }

    /// RA8: unset reverts `SourceNotSet` for an unmapped domain (domain 0 included), else clears both entries and
    /// emits `ReporterSet(oldChainId, domain, address(0), 0)`; unset then set works.
    function test_UnsetReporterByDomain() public {
        vm.startPrank(governor);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceNotSet.selector, OPTIMISM_CCTP_DOMAIN));
        adapter.unsetReporterByDomain(OPTIMISM_CCTP_DOMAIN);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceNotSet.selector, 0));
        adapter.unsetReporterByDomain(0);

        vm.expectEmit(address(adapter));
        emit CCTPAdapter.ReporterSet(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(0), 0);
        adapter.unsetReporterByDomain(ARBITRUM_CCTP_DOMAIN);
        (uint256 chainId, bytes32 reporter, uint32 threshold) = adapter.sources(ARBITRUM_CCTP_DOMAIN);
        assertEq(chainId, 0);
        assertEq(reporter, bytes32(0));
        assertEq(threshold, 0);
        (uint32 domain, bool isSet) = adapter.sourceDomains(ARBITRUM);
        assertEq(domain, 0);
        assertFalse(isSet);
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.SourceNotSet.selector, ARBITRUM_CCTP_DOMAIN));
        adapter.unsetReporterByDomain(ARBITRUM_CCTP_DOMAIN);

        // Unset then set.
        adapter.setReporterByChain(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 2000);
        vm.stopPrank();
        _assertSource(ARBITRUM_CCTP_DOMAIN, ARBITRUM, address(cctpReporter), 2000);
        _accept(_default(Route.MockFinalized), ARBITRUM);
    }

    /// TA2: both setters are governor only; the keeper is refused like a stranger.
    function test_SettersAreGovernorOnly() public {
        address reporter = makeAddr("reporter");
        _assertGovernorOnly(
            abi.encodeCall(CCTPAdapter.setReporterByChain, (OPTIMISM, OPTIMISM_CCTP_DOMAIN, reporter, 2000))
        );
        _assertSource(OPTIMISM_CCTP_DOMAIN, OPTIMISM, reporter, 2000);
        _assertGovernorOnly(abi.encodeCall(CCTPAdapter.unsetReporterByDomain, (OPTIMISM_CCTP_DOMAIN)));
        (, bool isSet) = adapter.sourceDomains(OPTIMISM);
        assertFalse(isSet);
    }

    /// RA1/TA2: constructor refusals through an external helper (Roles.t.sol:121). Positive control: a transmitter.
    function test_Constructor() public {
        assertEq(adapter.PROVIDER(), "cctp");
        assertEq(adapter.MESSAGE_TRANSMITTER(), address(storyTransmitter));
        assertEq(adapter.LOCAL_DOMAIN(), STORY_CCTP_DOMAIN);
        assertEq(adapter.governor(), governor);

        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidMessageTransmitter.selector, address(0)));
        this.deployAdapter(address(0), governor);
        address noCode = makeAddr("noCode");
        vm.expectRevert(abi.encodeWithSelector(CCTPAdapter.InvalidMessageTransmitter.selector, noCode));
        this.deployAdapter(noCode, governor);
        // Code without `localDomain()`: the read in the constructor fails and its revert comes back unchanged. The
        // stub's revert names the selector it was called with, so this is the read and not some other revert.
        address stub = address(new NotATransmitter());
        vm.expectRevert(
            abi.encodeWithSelector(
                NotATransmitter.NotATransmitterCall.selector,
                IMessageTransmitterV2.localDomain.selector
            )
        );
        this.deployAdapter(stub, governor);
        // Code with no fallback at all reverts without data (RA1); alone, this line would pass on any empty revert.
        vm.expectRevert(bytes(""));
        this.deployAdapter(address(gateway), governor);
        vm.expectRevert(Governed.ZeroGovernor.selector);
        this.deployAdapter(address(storyTransmitter), address(0));

        CCTPAdapter other = this.deployAdapter(address(cctpTransmitter), governor);
        assertEq(other.LOCAL_DOMAIN(), ARBITRUM_CCTP_DOMAIN);
    }

    function deployAdapter(address transmitter, address governor_) external returns (CCTPAdapter) {
        return new CCTPAdapter(transmitter, governor_);
    }

    /// A2: every error selector and event topic against its literal A2 signature, with the topic count, the indexed
    /// values and the data of real logs, so a changed parameter type or `indexed` flag fails here (the other tests
    /// take selectors and topics from the contract itself).
    function test_ErrorsAndEventsMatchA2() public {
        assertEq(CCTPAdapter.NotMessageTransmitter.selector, bytes4(keccak256("NotMessageTransmitter(address)")));
        assertEq(
            CCTPAdapter.UnauthorizedCCTPReceive.selector,
            bytes4(keccak256("UnauthorizedCCTPReceive(uint32,bytes32)"))
        );
        assertEq(CCTPAdapter.FinalityTooLow.selector, bytes4(keccak256("FinalityTooLow(uint32,uint32)")));
        assertEq(CCTPAdapter.InvalidPayload.selector, bytes4(keccak256("InvalidPayload()")));
        assertEq(CCTPAdapter.InvalidChainId.selector, bytes4(keccak256("InvalidChainId(uint256)")));
        assertEq(CCTPAdapter.InvalidDomain.selector, bytes4(keccak256("InvalidDomain(uint32)")));
        assertEq(CCTPAdapter.InvalidFinalityThreshold.selector, bytes4(keccak256("InvalidFinalityThreshold(uint32)")));
        assertEq(CCTPAdapter.ZeroReporter.selector, bytes4(keccak256("ZeroReporter()")));
        assertEq(CCTPAdapter.SourceAlreadySet.selector, bytes4(keccak256("SourceAlreadySet(uint256,uint32)")));
        assertEq(CCTPAdapter.SourceNotSet.selector, bytes4(keccak256("SourceNotSet(uint32)")));
        assertEq(
            CCTPAdapter.InvalidMessageTransmitter.selector,
            bytes4(keccak256("InvalidMessageTransmitter(address)"))
        );

        vm.recordLogs();
        vm.startPrank(governor);
        adapter.setReporterByChain(OPTIMISM, OPTIMISM_CCTP_DOMAIN, opReporter, 1000);
        adapter.unsetReporterByDomain(OPTIMISM_CCTP_DOMAIN);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        // event ReporterSet(uint256 indexed chainId, uint32 indexed domain, address indexed reporter,
        //     uint32 minFinalityThreshold);
        address[2] memory reporter = [opReporter, address(0)];
        uint32[2] memory threshold = [uint32(1000), 0];
        for (uint256 i = 0; i < logs.length; i++) {
            assertEq(logs[i].emitter, address(adapter));
            assertEq(logs[i].topics.length, 4, "ReporterSet topics");
            assertEq(logs[i].topics[0], keccak256("ReporterSet(uint256,uint32,address,uint32)"));
            assertEq(logs[i].topics[1], bytes32(OPTIMISM));
            assertEq(logs[i].topics[2], bytes32(uint256(OPTIMISM_CCTP_DOMAIN)));
            assertEq(logs[i].topics[3], _pad(reporter[i]));
            assertEq(logs[i].data, abi.encode(threshold[i]));
        }
    }

    // ---------- TA1: the mock's receive side is Circle's ----------

    /// TA1: the mock refuses what Circle's `receiveMessage` refuses (MessageTransmitterV2.sol:271-321), reverts (nonce
    /// unused) when a handler returns false, marks the nonce used before the handler call, and routes by executed
    /// finality.
    function test_MockReceiveChecks() public {
        Delivery memory d = _default(Route.MockFinalized);
        bytes memory good = _message(d);
        _mockRefuses(_withField(good, 8, STORY_CCTP_DOMAIN + 1), "Invalid destination domain");
        _mockRefuses(_withWord(good, 108, _pad(stranger)), "Invalid caller for message");
        _mockRefuses(_withField(good, 0, 2), "Invalid message version");
        _mockRefuses(_withWord(good, 12, bytes32(0)), "Nonce already used");
        _mockRefuses(new bytes(147), "Invalid message: too short");

        FalseMessageHandler handler = new FalseMessageHandler();
        bytes memory toFalse = _withWord(good, 76, _pad(address(handler)));
        _mockRefuses(toFalse, "handleReceiveFinalizedMessage() failed");
        _mockRefuses(_withField(toFalse, 144, 1000), "handleReceiveUnfinalizedMessage() failed");

        // The nonce is already marked used when the handler runs (its own nonce: NONCE stays free for below).
        bytes32 observed = keccak256("observed nonce");
        NonceObservingHandler observer = new NonceObservingHandler(observed);
        assertTrue(
            storyTransmitter.receiveMessage(_withWord(_withWord(good, 76, _pad(address(observer))), 12, observed), "")
        );
        assertEq(observer.calls(), 1);
        assertEq(observer.usedDuringCall(), 1, "nonce not marked used before the handler call");
        // The same on the unfinalized route (executed finality 1000), with a third nonce.
        bytes32 observedEarly = keccak256("observed nonce, unfinalized");
        NonceObservingHandler early = new NonceObservingHandler(observedEarly);
        assertTrue(
            storyTransmitter.receiveMessage(
                _withField(_withWord(_withWord(good, 76, _pad(address(early))), 12, observedEarly), 144, 1000),
                ""
            )
        );
        assertEq(early.calls(), 1);
        assertEq(early.usedDuringCall(), 1, "nonce not marked used before the unfinalized handler call");

        // Routing: below 2000 the unfinalized handler, from 2000 the finalized one.
        uint32[4] memory finality = [uint32(1000), 1999, 2000, 3000];
        for (uint256 i = 0; i < finality.length; i++) {
            uint256 snapshot = vm.snapshotState();
            _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), 1000);
            bytes4 selector = finality[i] < 2000
                ? IMessageHandlerV2.handleReceiveUnfinalizedMessage.selector
                : IMessageHandlerV2.handleReceiveFinalizedMessage.selector;
            vm.expectCall(
                address(adapter),
                abi.encodeWithSelector(
                    selector,
                    ARBITRUM_CCTP_DOMAIN,
                    _pad(address(cctpReporter)),
                    finality[i],
                    d.body
                ),
                1
            );
            assertTrue(storyTransmitter.receiveMessage(_withField(good, 144, finality[i]), ""));
            vm.revertToState(snapshot);
        }

        // A destination caller that is the caller is fine (another body: the expected calls above stay counted).
        address relayer = makeAddr("relayer");
        d.body = _body(ID + 1, HASH);
        vm.prank(relayer);
        assertTrue(storyTransmitter.receiveMessage(_withWord(_message(d), 108, _pad(relayer)), ""));
        assertEq(adapter.getHash(ARBITRUM, ID + 1), HASH);
    }

    // ---------- helpers ----------

    function _default(Route route) internal view returns (Delivery memory d) {
        d.route = route;
        d.via = address(storyTransmitter);
        d.domain = ARBITRUM_CCTP_DOMAIN;
        d.sender = _pad(address(cctpReporter));
        d.nonce = NONCE;
        d.finality = _threshold(route);
        d.body = _body(ID, HASH);
    }

    /// @dev The default delivery, with Arbitrum's source set to the route's threshold (1000 on the unfinalized ones).
    function _prepare(Route route) internal returns (Delivery memory d) {
        d = _default(route);
        if (_threshold(route) != 2000) {
            _setSource(ARBITRUM, ARBITRUM_CCTP_DOMAIN, address(cctpReporter), _threshold(route));
        }
    }

    function _threshold(Route route) internal pure returns (uint32) {
        return route == Route.DirectFinalized || route == Route.MockFinalized ? 2000 : 1000;
    }

    function _isDirect(Route route) internal pure returns (bool) {
        return route == Route.DirectFinalized || route == Route.DirectUnfinalized;
    }

    /// @dev The attested message the transmitter would receive for `d`: Story's adapter as recipient, anyone may relay.
    function _message(Delivery memory d) internal view returns (bytes memory) {
        return
            CCTPMessageV2.format(
                CCTPMessageV2.Header({
                    version: 1,
                    sourceDomain: d.domain,
                    destinationDomain: STORY_CCTP_DOMAIN,
                    nonce: d.nonce,
                    sender: d.sender,
                    recipient: _pad(address(adapter)),
                    destinationCaller: bytes32(0),
                    minFinalityThreshold: d.finality < 2000 ? 1000 : 2000,
                    finalityThresholdExecuted: d.finality
                }),
                d.body
            );
    }

    /// @dev Delivers `d` on its route; with `err` set, expects exactly that revert data, else success and `true`.
    function _send(Delivery memory d, bytes memory err) internal {
        address target;
        bytes memory data;
        if (d.route == Route.DirectFinalized) {
            target = address(adapter);
            data = abi.encodeCall(adapter.handleReceiveFinalizedMessage, (d.domain, d.sender, d.finality, d.body));
            vm.prank(d.via);
        } else if (d.route == Route.DirectUnfinalized) {
            target = address(adapter);
            data = abi.encodeCall(adapter.handleReceiveUnfinalizedMessage, (d.domain, d.sender, d.finality, d.body));
            vm.prank(d.via);
        } else {
            target = d.via;
            data = abi.encodeCall(IMessageTransmitterV2.receiveMessage, (_message(d), ""));
        }
        (bool success, bytes memory ret) = target.call(data);
        if (err.length != 0) {
            assertFalse(success, "delivery succeeded");
            assertEq(ret, err, "wrong revert");
        } else {
            assertTrue(success, "delivery failed");
            assertTrue(abi.decode(ret, (bool)), "returned false");
        }
    }

    /// @dev Expects exactly `err`, then reads that nothing is stored and the nonce is unused. These reads follow a
    /// revert, which rolls everything back, so they are a baseline and cannot fail: RA11 is shown by each test's
    /// positive control, which delivers the same nonce afterwards.
    function _refuse(Delivery memory d, bytes memory err) internal {
        _send(d, err);
        uint256[10] memory domains = [
            ARBITRUM,
            OPTIMISM,
            BASE,
            ETHEREUM,
            STORY,
            ARBITRUM_CCTP_DOMAIN,
            OPTIMISM_CCTP_DOMAIN,
            BASE_CCTP_DOMAIN,
            0,
            STORY_CCTP_DOMAIN
        ];
        for (uint256 i = 0; i < domains.length; i++) {
            assertEq(adapter.getHash(domains[i], ID), bytes32(0), "baseline: stored before the refusal");
        }
        assertEq(storyTransmitter.usedNonces(d.nonce), 0, "baseline: the revert rolls the nonce back");
        if (!_isDirect(d.route)) assertEq(MockMessageTransmitterV2(d.via).usedNonces(d.nonce), 0);
    }

    /// @dev Positive control: the same delivery goes through and is stored under `chainId`, never under the domain.
    function _accept(Delivery memory d, uint256 chainId) internal {
        _send(d, "");
        assertEq(adapter.getHash(chainId, ID), HASH, "not stored under the chain id");
        assertEq(adapter.getHash(d.domain, ID), bytes32(0), "stored under the domain");
        if (!_isDirect(d.route)) assertEq(storyTransmitter.usedNonces(d.nonce), 1);
    }

    function _unauthorized(Delivery memory d) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(CCTPAdapter.UnauthorizedCCTPReceive.selector, d.domain, d.sender);
    }

    function _setSource(uint256 chainId, uint32 domain, address reporter, uint32 threshold) internal {
        vm.prank(governor);
        adapter.setReporterByChain(chainId, domain, reporter, threshold);
    }

    function _assertSource(uint32 domain, uint256 chainId, address reporter, uint32 threshold) internal view {
        (uint256 mappedChainId, bytes32 mappedReporter, uint32 mappedThreshold) = adapter.sources(domain);
        assertEq(mappedChainId, chainId);
        assertEq(mappedReporter, _pad(reporter));
        assertEq(mappedThreshold, threshold);
        (uint32 mappedDomain, bool isSet) = adapter.sourceDomains(chainId);
        assertEq(mappedDomain, domain);
        assertTrue(isSet);
    }

    /// @dev Bodies that are not exactly `abi.encode(ids, hashes)` of two non-empty arrays of equal length.
    function _badBodies() internal pure returns (bytes[] memory bodies) {
        bytes memory good = _body(ID, HASH);
        uint256[] memory one = new uint256[](1);
        uint256[] memory three = new uint256[](3);
        bytes32[] memory oneHash = new bytes32[](1);
        bytes32[] memory twoHashes = new bytes32[](2);
        bytes32[] memory threeHashes = new bytes32[](3);
        uint256[] memory two = new uint256[](2);
        bodies = new bytes[](18);
        bodies[0] = "";
        bodies[1] = hex"01";
        bodies[2] = _truncate(good, 191);
        bodies[3] = abi.encodePacked(good, hex"00");
        bodies[4] = abi.encodePacked(good, bytes32(0));
        bodies[5] = abi.encode(new uint256[](0), new bytes32[](0));
        bodies[6] = abi.encode(two, oneHash); // ids longer
        bodies[7] = abi.encode(one, twoHashes); // hashes longer
        bodies[8] = abi.encode(three, oneHash); // ids longer, right size for two of each
        bodies[9] = abi.encode(one, threeHashes); // hashes longer, right size for two of each
        bodies[10] = _withWord(good, 0x00, bytes32(uint256(0x60))); // first offset
        bodies[11] = _withWord(good, 0x20, bytes32(uint256(0xc0))); // second offset
        bodies[12] = _withWord(good, 0x40, bytes32(uint256(1) << 255)); // huge ids length
        bodies[13] = _withWord(good, 0x80, bytes32(uint256(2))); // hashes length
        bodies[14] = abi.encode(keccak256("a"), keccak256("b"), keccak256("c"), keccak256("d"), HASH, HASH);
        bodies[15] = abi.encode(ID, HASH); // no arrays
        // A length word BELOW n, with the size and both offsets canonical for n = 2 (offsets 0x40 and 0xa0).
        bodies[16] = _withWord(abi.encode(two, twoHashes), 0x40, bytes32(uint256(1))); // ids length 1
        bodies[17] = _withWord(abi.encode(two, twoHashes), 0xa0, bytes32(uint256(1))); // hashes length 1
    }

    function _assertGovernorOnly(bytes memory callData) internal {
        address[2] memory others = [keeper, stranger];
        for (uint256 j = 0; j < others.length; j++) {
            vm.prank(others[j]);
            (bool success, bytes memory ret) = address(adapter).call(callData);
            assertFalse(success, "non-governor call succeeded");
            assertEq(ret, abi.encodeWithSelector(Governed.GovernorOnly.selector));
        }
        vm.prank(governor);
        (bool ok, ) = address(adapter).call(callData);
        assertTrue(ok, "governor call failed");
    }

    /// @dev Expects the mock to refuse `message` with `reason`. Reads the nonce of that message (a message shorter than
    /// the header has none, so nonce 0): 1 for nonce 0, which the mock claims at construction, else 0. The reads after
    /// the call follow a revert, which rolls everything back, so they are a baseline, not the check.
    function _mockRefuses(bytes memory message, string memory reason) internal {
        bytes32 nonce;
        if (message.length >= CCTPMessageV2.HEADER_LENGTH) {
            (CCTPMessageV2.Header memory h, ) = CCTPMessageV2.decode(message);
            nonce = h.nonce;
        }
        uint256 used = storyTransmitter.usedNonces(nonce);
        assertEq(used, nonce == bytes32(0) ? 1 : 0, "nonce state before the call");
        (bool success, bytes memory ret) = address(storyTransmitter).call(
            abi.encodeCall(IMessageTransmitterV2.receiveMessage, (message, ""))
        );
        assertFalse(success, reason);
        assertEq(ret, abi.encodeWithSignature("Error(string)", reason));
        assertEq(storyTransmitter.usedNonces(nonce), used, "baseline: the revert rolls the nonce back");
        assertEq(adapter.getHash(ARBITRUM, ID), bytes32(0));
    }

    function _assertNoCallFrom(VmSafe.AccountAccess[] memory accesses, address caller) internal pure {
        uint256 handled;
        for (uint256 i = 0; i < accesses.length; i++) {
            VmSafe.AccountAccessKind kind = accesses[i].kind;
            bool isCall = kind == VmSafe.AccountAccessKind.Call ||
                kind == VmSafe.AccountAccessKind.StaticCall ||
                kind == VmSafe.AccountAccessKind.DelegateCall ||
                kind == VmSafe.AccountAccessKind.CallCode;
            if (isCall && accesses[i].accessor == caller) revert("made an external call");
            if (isCall && accesses[i].account == caller) handled++;
        }
        assertEq(handled, 1, "called once");
    }

    function _sentMessage(Vm.Log[] memory logs, address emitter) internal pure returns (bytes memory message) {
        uint256 found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == IMessageTransmitterV2.MessageSent.selector) {
                message = abi.decode(logs[i].data, (bytes));
                found++;
            }
        }
        require(found == 1, "one MessageSent");
    }

    function _body(uint256 id, bytes32 hash) internal pure returns (bytes memory) {
        uint256[] memory ids = new uint256[](1);
        bytes32[] memory hashes = new bytes32[](1);
        ids[0] = id;
        hashes[0] = hash;
        return abi.encode(ids, hashes);
    }

    function _pad(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @dev A copy of `b` with the uint32 at `offset` replaced.
    function _withField(bytes memory b, uint256 offset, uint32 value) internal pure returns (bytes memory copy) {
        copy = abi.encodePacked(b);
        for (uint256 i = 0; i < 4; i++) {
            copy[offset + i] = bytes4(value)[i];
        }
    }

    /// @dev A copy of `b` with the 32 bytes at `offset` replaced.
    function _withWord(bytes memory b, uint256 offset, bytes32 value) internal pure returns (bytes memory copy) {
        copy = abi.encodePacked(b);
        for (uint256 i = 0; i < 32; i++) {
            copy[offset + i] = value[i];
        }
    }

    function _truncate(bytes memory b, uint256 length) internal pure returns (bytes memory copy) {
        copy = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            copy[i] = b[i];
        }
    }
}

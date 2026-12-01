// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IReporter as IHashiReporter} from "@hashi/interfaces/IReporter.sol";
import {IAdapter as IHashiAdapter} from "@hashi/interfaces/IAdapter.sol";
import {Governed} from "../src/governance/Governed.sol";
import {IReporter} from "../src/interfaces/IReporter.sol";
import {IAdapter} from "../src/interfaces/IAdapter.sol";
import {IDispatchVoucher} from "../src/interfaces/IDispatchVoucher.sol";
import {VouchedDispatcher} from "../src/VouchedDispatcher.sol";
import {PaidReporter} from "../src/adapters/PaidReporter.sol";
import {CCTPReporter} from "../src/adapters/cctp/CCTPReporter.sol";
import {IMessageTransmitterV2} from "../src/adapters/cctp/interfaces/IMessageTransmitterV2.sol";
import {VeashiTestBase} from "./utils/VeashiTestBase.sol";
import {CCTPMessageV2, MockMessageTransmitterV2, NotATransmitter, ReentrantMessageTransmitter} from "./utils/CCTPMocks.sol";

/// @notice SPEC A3/A4 TA3, TA8: what CCTPReporter hands Circle, its target map, its finality and its roles.
contract VACCTPReporterTest is VeashiTestBase {
    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant OPTIMISM = 10;
    uint32 internal constant OPTIMISM_CCTP_DOMAIN = 2;

    address internal receiver = makeAddr("receiver");

    // ---------- RA5, TA3: the message Circle receives ----------

    /// TA3/RA5: every header field and the body of the MessageSent bytes, and the exact `sendMessage` call (its two
    /// uint32 arguments are easy to swap and Circle accepts the swapped call). Then 1000 after setMinFinalityThreshold.
    function test_DispatchSendsTheExactCircleMessage() public {
        (bytes memory message, bytes memory body) = _dispatchAndCapture(STORY, STORY_CCTP_DOMAIN, 2000, "m");
        assertEq(body.length, 192, "one id and one hash");
        _assertHeader(message, STORY_CCTP_DOMAIN, 2000, body);
        assertEq(cctpTransmitter.sends(), 1);

        vm.expectEmit(address(cctpReporter));
        emit CCTPReporter.MinFinalityThresholdSet(1000);
        vm.prank(governor);
        cctpReporter.setMinFinalityThreshold(1000);
        (message, body) = _dispatchAndCapture(STORY, STORY_CCTP_DOMAIN, 1000, "m2");
        _assertHeader(message, STORY_CCTP_DOMAIN, 1000, body);
        assertEq(cctpTransmitter.sends(), 2);
    }

    /// TA3/RA3/RA4: a chain mapped to domain 0 (Ethereum) is a real target, and every destination carries the
    /// reporter's one threshold.
    function test_DispatchToDomainZeroAndSharedThreshold() public {
        vm.startPrank(governor);
        cctpReporter.setDomainByChainId(ETHEREUM, 0);
        cctpReporter.setDomainByChainId(OPTIMISM, OPTIMISM_CCTP_DOMAIN);
        vm.stopPrank();
        (uint32 domain, bool isSet) = cctpReporter.domains(ETHEREUM);
        assertEq(domain, 0);
        assertTrue(isSet);

        (bytes memory message, bytes memory body) = _dispatchAndCapture(ETHEREUM, 0, 2000, "m");
        _assertHeader(message, 0, 2000, body);
        (message, body) = _dispatchAndCapture(OPTIMISM, OPTIMISM_CCTP_DOMAIN, 2000, "m");
        _assertHeader(message, OPTIMISM_CCTP_DOMAIN, 2000, body);

        vm.prank(governor);
        cctpReporter.setMinFinalityThreshold(1000);
        (message, body) = _dispatchAndCapture(ETHEREUM, 0, 1000, "m2");
        _assertHeader(message, 0, 1000, body);
        (message, body) = _dispatchAndCapture(OPTIMISM, OPTIMISM_CCTP_DOMAIN, 1000, "m2");
        _assertHeader(message, OPTIMISM_CCTP_DOMAIN, 1000, body);
        assertEq(cctpTransmitter.sends(), 4);
    }

    /// RA5/TA3: an unmapped chain, and a chain unset with `unsetDomainByChainId`, revert `ChainIdNotSupported` before
    /// any call to the transmitter. The state diff is the check: it records a call even inside the reverted dispatch,
    /// while the send count TA3 asks for is rolled back by any revert. Positive control: the mapped chain sends.
    function test_UnmappedOrUnsetChainRevertsBeforeAnyCall() public {
        (IHashiReporter[] memory r, IHashiAdapter[] memory a) = _one(5);
        vm.startStateDiffRecording();
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.ChainIdNotSupported.selector, OPTIMISM));
        gateway.dispatch(OPTIMISM, 1, receiver, "m", r, a);
        // The check: no call to the transmitter, not even one the revert rolled back.
        _assertNoCallTo(vm.stopAndReturnStateDiff(), address(cctpTransmitter));
        assertEq(cctpTransmitter.sends(), 0, "baseline: a revert rolls the count back");

        // Positive control: mapped, the same dispatch sends.
        vm.prank(governor);
        cctpReporter.setDomainByChainId(OPTIMISM, OPTIMISM_CCTP_DOMAIN);
        gateway.dispatch(OPTIMISM, 1, receiver, "m", r, a);
        assertEq(cctpTransmitter.sends(), 1);

        vm.expectEmit(address(cctpReporter));
        emit CCTPReporter.DomainSet(OPTIMISM, 0, false);
        vm.prank(governor);
        cctpReporter.unsetDomainByChainId(OPTIMISM);
        (uint32 domain, bool isSet) = cctpReporter.domains(OPTIMISM);
        assertEq(domain, 0);
        assertFalse(isSet);

        vm.startStateDiffRecording();
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.ChainIdNotSupported.selector, OPTIMISM));
        gateway.dispatch(OPTIMISM, 1, receiver, "m2", r, a);
        // The check, as above.
        _assertNoCallTo(vm.stopAndReturnStateDiff(), address(cctpTransmitter));
        assertEq(cctpTransmitter.sends(), 1, "baseline: the control's send only");
    }

    /// RA12: `_dispatch` makes exactly one external call, `sendMessage`, and writes no storage. The only other call
    /// of `dispatchMessages` is the inherited `isDispatching` check.
    function test_DispatchMakesOneCallAndWritesNoStorage() public {
        (IHashiReporter[] memory r, IHashiAdapter[] memory a) = _one(5);
        (, bytes32 messageHash, uint256 messageId) = _next(address(gateway), STORY, 1, receiver, "m", r, a);
        vm.startStateDiffRecording();
        gateway.dispatch(STORY, 1, receiver, "m", r, a);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        uint256 calls;
        uint256 reads;
        for (uint256 i = 0; i < accesses.length; i++) {
            VmSafe.AccountAccess memory access = accesses[i];
            for (uint256 j = 0; j < access.storageAccesses.length; j++) {
                VmSafe.StorageAccess memory slot = access.storageAccesses[j];
                if (slot.account != address(cctpReporter)) continue;
                assertFalse(slot.isWrite, "reporter wrote storage");
                reads++;
            }
            if (access.accessor != address(cctpReporter) || !_isCall(access.kind)) continue;
            calls++;
            if (access.account == address(gateway)) {
                assertEq(uint8(access.kind), uint8(VmSafe.AccountAccessKind.StaticCall));
                assertEq(access.data, abi.encodeCall(IDispatchVoucher.isDispatching, (messageHash)));
            } else {
                assertEq(access.account, address(cctpTransmitter), "call to another contract");
                assertEq(uint8(access.kind), uint8(VmSafe.AccountAccessKind.Call));
                assertEq(
                    access.data,
                    abi.encodeCall(
                        IMessageTransmitterV2.sendMessage,
                        (STORY_CCTP_DOMAIN, _pad(adapters[5]), bytes32(0), 2000, _body(messageId, messageHash))
                    )
                );
            }
        }
        assertEq(calls, 2, "isDispatching and sendMessage only");
        // Not vacuous: the recording sees the reporter's reads (dispatcher, target domain, threshold).
        assertGe(reads, 3, "reporter reads recorded");
    }

    /// RA12, last clause: no governor setter makes an external call (the reporter's only other one is `localDomain()`
    /// in its constructor). Only the setter call is recorded.
    function test_SettersMakeNoExternalCall() public {
        bytes[3] memory calls = [
            abi.encodeCall(CCTPReporter.setDomainByChainId, (OPTIMISM, OPTIMISM_CCTP_DOMAIN)),
            abi.encodeCall(CCTPReporter.setMinFinalityThreshold, (1000)),
            abi.encodeCall(CCTPReporter.unsetDomainByChainId, (OPTIMISM))
        ];
        for (uint256 i = 0; i < calls.length; i++) {
            vm.startStateDiffRecording();
            vm.prank(governor);
            (bool success, ) = address(cctpReporter).call(calls[i]);
            VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
            assertTrue(success, "setter failed");
            _assertNoCallFrom(accesses, address(cctpReporter));
        }
        (, bool isSet) = cctpReporter.domains(OPTIMISM);
        assertFalse(isSet);
        assertEq(cctpReporter.minFinalityThreshold(), 1000);
    }

    // ---------- constructor ----------

    /// RA1/RA2: the constructor reads the local domain and emits the threshold.
    function test_ConstructorReadsLocalDomainAndEmitsThreshold() public {
        assertEq(cctpReporter.PROVIDER(), "cctp");
        assertEq(address(cctpReporter.MESSAGE_TRANSMITTER()), address(cctpTransmitter));
        assertEq(cctpReporter.LOCAL_DOMAIN(), ARBITRUM_CCTP_DOMAIN);
        assertEq(cctpReporter.minFinalityThreshold(), 2000);
        assertEq(cctpReporter.YAHO(), address(yaho));
        assertEq(cctpReporter.governor(), governor);
        assertEq(cctpReporter.keeper(), keeper);

        MockMessageTransmitterV2 other = new MockMessageTransmitterV2(0);
        vm.recordLogs();
        CCTPReporter reporter = this.deployReporter(address(other), 1000, governor);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        uint256 emitted;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(reporter) &&
                logs[i].topics[0] == CCTPReporter.MinFinalityThresholdSet.selector
            ) {
                assertEq(abi.decode(logs[i].data, (uint32)), 1000);
                emitted++;
            }
        }
        assertEq(emitted, 1, "constructor emits MinFinalityThresholdSet");
        assertEq(reporter.LOCAL_DOMAIN(), 0);
        assertEq(reporter.minFinalityThreshold(), 1000);
    }

    /// RA1/RA2/TA3: through an external helper (Roles.t.sol:121). Positive controls: 1000 and 2000 deploy.
    function test_ConstructorRefusals() public {
        uint32[6] memory bad = [uint32(0), 999, 1001, 1999, 2001, type(uint32).max];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidFinalityThreshold.selector, bad[i]));
            this.deployReporter(address(cctpTransmitter), bad[i], governor);
        }
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidMessageTransmitter.selector, address(0)));
        this.deployReporter(address(0), 2000, governor);
        address noCode = makeAddr("noCode");
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidMessageTransmitter.selector, noCode));
        this.deployReporter(noCode, 2000, governor);
        // Code without `localDomain()`: the read in the constructor fails and its revert comes back unchanged. The
        // stub's revert names the selector it was called with, so this is the read and not some other revert.
        address stub = address(new NotATransmitter());
        vm.expectRevert(
            abi.encodeWithSelector(
                NotATransmitter.NotATransmitterCall.selector,
                IMessageTransmitterV2.localDomain.selector
            )
        );
        this.deployReporter(stub, 2000, governor);
        // Code with no fallback at all reverts without data (RA1); alone, this line would pass on any empty revert.
        vm.expectRevert(bytes(""));
        this.deployReporter(address(gateway), 2000, governor);
        vm.expectRevert(Governed.ZeroGovernor.selector);
        this.deployReporter(address(cctpTransmitter), 2000, address(0));

        assertEq(this.deployReporter(address(cctpTransmitter), 1000, governor).minFinalityThreshold(), 1000);
        assertEq(this.deployReporter(address(cctpTransmitter), 2000, governor).minFinalityThreshold(), 2000);
    }

    function deployReporter(address transmitter, uint32 threshold, address governor_) external returns (CCTPReporter) {
        return new CCTPReporter(address(yaho), transmitter, threshold, governor_, keeper);
    }

    // ---------- setters ----------

    /// RA3/TA3: chain id 0, the local chain and the local domain are refused; another chain maps to any other domain.
    function test_SetDomainByChainIdRefusals() public {
        vm.startPrank(governor);
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidChainId.selector, 0));
        cctpReporter.setDomainByChainId(0, OPTIMISM_CCTP_DOMAIN);
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidChainId.selector, ARBITRUM));
        cctpReporter.setDomainByChainId(ARBITRUM, OPTIMISM_CCTP_DOMAIN);
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidDomain.selector, ARBITRUM_CCTP_DOMAIN));
        cctpReporter.setDomainByChainId(OPTIMISM, ARBITRUM_CCTP_DOMAIN);
        (, bool isSet) = cctpReporter.domains(OPTIMISM);
        assertFalse(isSet);

        // Positive controls: a remote chain and a remote domain, then the same chain moved to another domain.
        vm.expectEmit(address(cctpReporter));
        emit CCTPReporter.DomainSet(OPTIMISM, OPTIMISM_CCTP_DOMAIN, true);
        cctpReporter.setDomainByChainId(OPTIMISM, OPTIMISM_CCTP_DOMAIN);
        (uint32 domain, bool set) = cctpReporter.domains(OPTIMISM);
        assertEq(domain, OPTIMISM_CCTP_DOMAIN);
        assertTrue(set);
        cctpReporter.setDomainByChainId(OPTIMISM, 7);
        (domain, set) = cctpReporter.domains(OPTIMISM);
        assertEq(domain, 7);
        assertTrue(set);
        vm.stopPrank();
    }

    /// RA3 (review C-1): `unsetDomainByChainId` refuses chain id 0 and the local chain like the set function, so a
    /// slip does not report a removal while the intended route stays mapped. Control: a remote chain is removed.
    function test_UnsetDomainByChainIdRefusals() public {
        vm.startPrank(governor);
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidChainId.selector, 0));
        cctpReporter.unsetDomainByChainId(0);
        vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidChainId.selector, ARBITRUM));
        cctpReporter.unsetDomainByChainId(ARBITRUM);

        (uint32 domain, bool isSet) = cctpReporter.domains(STORY);
        assertEq(domain, STORY_CCTP_DOMAIN);
        assertTrue(isSet);
        vm.expectEmit(address(cctpReporter));
        emit CCTPReporter.DomainSet(STORY, 0, false);
        cctpReporter.unsetDomainByChainId(STORY);
        vm.stopPrank();
        (domain, isSet) = cctpReporter.domains(STORY);
        assertEq(domain, 0);
        assertFalse(isSet);
    }

    /// RA2/TA3: only 1000 and 2000.
    function test_SetMinFinalityThresholdRefusals() public {
        uint32[6] memory bad = [uint32(0), 999, 1001, 1999, 2001, type(uint32).max];
        vm.startPrank(governor);
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(CCTPReporter.InvalidFinalityThreshold.selector, bad[i]));
            cctpReporter.setMinFinalityThreshold(bad[i]);
            assertEq(cctpReporter.minFinalityThreshold(), 2000);
        }
        cctpReporter.setMinFinalityThreshold(1000);
        assertEq(cctpReporter.minFinalityThreshold(), 1000);
        vm.expectEmit(address(cctpReporter));
        emit CCTPReporter.MinFinalityThresholdSet(2000);
        cctpReporter.setMinFinalityThreshold(2000);
        assertEq(cctpReporter.minFinalityThreshold(), 2000);
        vm.stopPrank();
    }

    /// TA3: the three setters are governor only; the keeper is refused like a stranger.
    function test_SettersAreGovernorOnly() public {
        _assertGovernorOnly(abi.encodeCall(CCTPReporter.setDomainByChainId, (OPTIMISM, OPTIMISM_CCTP_DOMAIN)));
        (uint32 domain, bool isSet) = cctpReporter.domains(OPTIMISM);
        assertEq(domain, OPTIMISM_CCTP_DOMAIN);
        assertTrue(isSet);
        _assertGovernorOnly(abi.encodeCall(CCTPReporter.unsetDomainByChainId, (OPTIMISM)));
        (, isSet) = cctpReporter.domains(OPTIMISM);
        assertFalse(isSet);
        _assertGovernorOnly(abi.encodeCall(CCTPReporter.setMinFinalityThreshold, (1000)));
        assertEq(cctpReporter.minFinalityThreshold(), 1000);
    }

    /// TA3: no fee, so no `receive()`, no withdraw and no quote: native value sent to it reverts.
    function test_NoReceiveNoWithdrawNoQuote() public {
        // A balance, so a withdraw that refuses an empty reporter cannot pass for no withdraw.
        vm.deal(address(cctpReporter), 1 ether);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool success, ) = address(cctpReporter).call{value: 1}("");
        assertFalse(success, "receive() exists");
        vm.prank(stranger);
        (success, ) = payable(address(cctpReporter)).call{value: 1}(abi.encodeWithSignature("anything()"));
        assertFalse(success, "payable fallback exists");

        address[2] memory callers = [governor, keeper];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            (success, ) = address(cctpReporter).call(abi.encodeCall(PaidReporter.withdrawNative, (0)));
            assertFalse(success, "withdrawNative exists");
            (success, ) = address(cctpReporter).call(
                abi.encodeCall(PaidReporter.withdrawToken, (IERC20(address(0)), 0))
            );
            assertFalse(success, "withdrawToken exists");
            vm.stopPrank();
        }
        (success, ) = address(cctpReporter).call(
            abi.encodeCall(
                PaidReporter.quoteDispatch,
                (STORY, IAdapter(adapters[5]), new uint256[](1), new bytes32[](1))
            )
        );
        assertFalse(success, "quoteDispatch exists");
    }

    /// TA1: the mock refuses what Circle's `sendMessage` refuses (MessageTransmitterV2.sol:150-156).
    function test_MockSendRefusals() public {
        bytes32 recipient = _pad(adapters[5]);
        vm.expectRevert(bytes("Domain is local domain"));
        cctpTransmitter.sendMessage(ARBITRUM_CCTP_DOMAIN, recipient, bytes32(0), 2000, "");
        vm.expectRevert(bytes("Recipient must be nonzero"));
        cctpTransmitter.sendMessage(STORY_CCTP_DOMAIN, bytes32(0), bytes32(0), 2000, "");
        vm.expectRevert(bytes("Message body exceeds max size"));
        cctpTransmitter.sendMessage(STORY_CCTP_DOMAIN, recipient, bytes32(0), 2000, new bytes(8193));
        assertEq(cctpTransmitter.sends(), 0);
        // Positive control: 8192 bytes go.
        cctpTransmitter.sendMessage(STORY_CCTP_DOMAIN, recipient, bytes32(0), 2000, new bytes(8192));
        assertEq(cctpTransmitter.sends(), 1);
        assertEq(cctpTransmitter.version(), 1);
        assertEq(cctpTransmitter.maxMessageBodySize(), 8192);
        assertEq(cctpTransmitter.usedNonces(bytes32(0)), 1);
    }

    /// A2: every error selector and event topic against its literal A2 signature, with the topic count, the indexed
    /// values and the data of real logs, so a changed parameter type or `indexed` flag fails here (the other tests
    /// take selectors and topics from the contract itself).
    function test_ErrorsAndEventsMatchA2() public {
        assertEq(CCTPReporter.ChainIdNotSupported.selector, bytes4(keccak256("ChainIdNotSupported(uint256)")));
        assertEq(CCTPReporter.InvalidChainId.selector, bytes4(keccak256("InvalidChainId(uint256)")));
        assertEq(CCTPReporter.InvalidDomain.selector, bytes4(keccak256("InvalidDomain(uint32)")));
        assertEq(CCTPReporter.InvalidFinalityThreshold.selector, bytes4(keccak256("InvalidFinalityThreshold(uint32)")));
        assertEq(
            CCTPReporter.InvalidMessageTransmitter.selector,
            bytes4(keccak256("InvalidMessageTransmitter(address)"))
        );

        vm.recordLogs();
        vm.startPrank(governor);
        cctpReporter.setDomainByChainId(OPTIMISM, OPTIMISM_CCTP_DOMAIN);
        cctpReporter.unsetDomainByChainId(OPTIMISM);
        cctpReporter.setMinFinalityThreshold(1000);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 3);
        for (uint256 i = 0; i < logs.length; i++) {
            assertEq(logs[i].emitter, address(cctpReporter));
        }
        // event DomainSet(uint256 indexed chainId, uint32 indexed domain, bool isSet);
        bool[2] memory isSet = [true, false];
        uint32[2] memory domain = [OPTIMISM_CCTP_DOMAIN, 0];
        for (uint256 i = 0; i < 2; i++) {
            assertEq(logs[i].topics.length, 3, "DomainSet topics");
            assertEq(logs[i].topics[0], keccak256("DomainSet(uint256,uint32,bool)"));
            assertEq(logs[i].topics[1], bytes32(OPTIMISM));
            assertEq(logs[i].topics[2], bytes32(uint256(domain[i])));
            assertEq(logs[i].data, abi.encode(isSet[i]));
        }
        // event MinFinalityThresholdSet(uint32 threshold);
        assertEq(logs[2].topics.length, 1, "MinFinalityThresholdSet topics");
        assertEq(logs[2].topics[0], keccak256("MinFinalityThresholdSet(uint32)"));
        assertEq(logs[2].data, abi.encode(uint32(1000)));
    }

    // ---------- TA8: a transmitter that calls back inside sendMessage ----------

    /// TA8: re-entering the gateway's dispatch from inside `sendMessage` reverts `NestedDispatch`.
    function test_ReentryIntoGatewayRevertsNestedDispatch() public {
        (ReentrantMessageTransmitter transmitter, IHashiReporter[] memory r, IHashiAdapter[] memory a) = _reentrant();
        transmitter.arm(ReentrantMessageTransmitter.Mode.ReenterGateway, address(gateway), address(0));
        vm.expectRevert(VouchedDispatcher.NestedDispatch.selector);
        gateway.dispatch(STORY, 1, receiver, "m", r, a);
        assertEq(transmitter.sends(), 1, "baseline: the control's send; a revert rolls any other back");
    }

    /// TA8: calling the reporter's `dispatchMessages` from inside `sendMessage` reverts `NotYaho`.
    function test_DirectDispatchFromTransmitterRevertsNotYaho() public {
        (ReentrantMessageTransmitter transmitter, IHashiReporter[] memory r, IHashiAdapter[] memory a) = _reentrant();
        transmitter.arm(ReentrantMessageTransmitter.Mode.CallReporter, address(r[0]), address(0));
        vm.expectRevert(abi.encodeWithSelector(IReporter.NotYaho.selector, address(transmitter), address(yaho)));
        gateway.dispatch(STORY, 1, receiver, "m", r, a);
        assertEq(transmitter.sends(), 1, "baseline: the control's send; a revert rolls any other back");
    }

    /// TA8 (DispatchAccess.t.sol:339-361): the transmitter, as the governor, replaces the dispatcher during
    /// `sendMessage`; the dispatch reverts `DispatcherReplaced` and the replacement is rolled back.
    function test_DispatcherReplacedDuringSendReverts() public {
        (ReentrantMessageTransmitter transmitter, IHashiReporter[] memory r, IHashiAdapter[] memory a) = _reentrant();
        CCTPReporter reporter = CCTPReporter(address(r[0]));
        address next = makeAddr("nextGateway");
        transmitter.arm(ReentrantMessageTransmitter.Mode.ReplaceDispatcher, address(reporter), next);
        vm.expectRevert(abi.encodeWithSelector(IReporter.DispatcherReplaced.selector, address(gateway), next));
        gateway.dispatch(STORY, 1, receiver, "m", r, a);
        assertEq(reporter.dispatcher(), address(gateway), "baseline: a revert rolls the replacement back");
        assertEq(transmitter.sends(), 1, "baseline: the control's send; a revert rolls any other back");
    }

    /// @dev A reporter over a reentrant transmitter that is also its governor, plus its positive control: unarmed,
    /// the same dispatch goes through.
    function _reentrant()
        internal
        returns (ReentrantMessageTransmitter transmitter, IHashiReporter[] memory r, IHashiAdapter[] memory a)
    {
        transmitter = new ReentrantMessageTransmitter(ARBITRUM_CCTP_DOMAIN);
        CCTPReporter reporter = new CCTPReporter(
            address(yaho),
            address(transmitter),
            2000,
            address(transmitter),
            keeper
        );
        vm.startPrank(address(transmitter));
        reporter.setDomainByChainId(STORY, STORY_CCTP_DOMAIN);
        reporter.setDispatcher(address(gateway));
        vm.stopPrank();
        r = new IHashiReporter[](1);
        a = new IHashiAdapter[](1);
        r[0] = IHashiReporter(address(reporter));
        a[0] = IHashiAdapter(adapters[5]);

        gateway.dispatch(STORY, 1, receiver, "control", r, a);
        assertEq(transmitter.sends(), 1, "positive control");
    }

    // ---------- helpers ----------

    /// @dev Dispatches `data` through the gateway and the real Yaho with the CCTP reporter alone, expects the exact
    /// `sendMessage` call once and the receipt bytes32(0) (RA5: Circle assigns the nonce off-chain), and returns the
    /// MessageSent bytes and the body they should carry.
    function _dispatchAndCapture(
        uint256 targetChainId,
        uint32 domain,
        uint32 threshold,
        bytes memory data
    ) internal returns (bytes memory message, bytes memory body) {
        (IHashiReporter[] memory r, IHashiAdapter[] memory a) = _one(5);
        (, bytes32 messageHash, uint256 messageId) = _next(address(gateway), targetChainId, 1, receiver, data, r, a);
        body = _body(messageId, messageHash);
        vm.expectCall(
            address(cctpTransmitter),
            abi.encodeCall(IMessageTransmitterV2.sendMessage, (domain, _pad(adapters[5]), bytes32(0), threshold, body)),
            1
        );
        vm.recordLogs();
        (uint256 id, bytes32[] memory receipts) = gateway.dispatch(targetChainId, 1, receiver, data, r, a);
        message = _sentMessage(vm.getRecordedLogs());
        assertEq(id, messageId);
        assertEq(receipts.length, 1);
        assertEq(receipts[0], bytes32(0), "the reporter's receipt");
    }

    /// @dev Every header field, then the whole message byte for byte.
    function _assertHeader(bytes memory message, uint32 domain, uint32 threshold, bytes memory body) internal view {
        (CCTPMessageV2.Header memory h, bytes memory sentBody) = CCTPMessageV2.decode(message);
        assertEq(h.version, 1, "version");
        assertEq(h.sourceDomain, cctpTransmitter.localDomain(), "source domain");
        assertEq(h.destinationDomain, domain, "destination domain");
        assertEq(h.nonce, bytes32(0), "nonce");
        assertEq(h.sender, _pad(address(cctpReporter)), "sender");
        assertEq(h.recipient, _pad(adapters[5]), "recipient");
        assertEq(h.destinationCaller, bytes32(0), "destination caller");
        assertEq(h.minFinalityThreshold, threshold, "min finality");
        assertEq(h.finalityThresholdExecuted, 0, "executed finality");
        assertEq(sentBody, body, "body");
        assertEq(message.length, 148 + body.length);
        assertEq(
            message,
            abi.encodePacked(
                uint32(1),
                ARBITRUM_CCTP_DOMAIN,
                domain,
                bytes32(0),
                _pad(address(cctpReporter)),
                _pad(adapters[5]),
                bytes32(0),
                threshold,
                uint32(0),
                body
            )
        );
    }

    function _sentMessage(Vm.Log[] memory logs) internal view returns (bytes memory message) {
        uint256 found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(cctpTransmitter) &&
                logs[i].topics[0] == IMessageTransmitterV2.MessageSent.selector
            ) {
                message = abi.decode(logs[i].data, (bytes));
                found++;
            }
        }
        assertEq(found, 1, "one MessageSent");
    }

    function _assertNoCallTo(VmSafe.AccountAccess[] memory accesses, address target) internal pure {
        for (uint256 i = 0; i < accesses.length; i++) {
            assertFalse(accesses[i].account == target && _isCall(accesses[i].kind), "called the transmitter");
        }
    }

    /// @dev `caller` was called once and made no call, static call or delegate call of its own.
    function _assertNoCallFrom(VmSafe.AccountAccess[] memory accesses, address caller) internal pure {
        uint256 entered;
        for (uint256 i = 0; i < accesses.length; i++) {
            if (!_isCall(accesses[i].kind)) continue;
            assertFalse(accesses[i].accessor == caller, "made an external call");
            if (accesses[i].account == caller) entered++;
        }
        assertEq(entered, 1, "called once");
    }

    function _isCall(VmSafe.AccountAccessKind kind) internal pure returns (bool) {
        return
            kind == VmSafe.AccountAccessKind.Call ||
            kind == VmSafe.AccountAccessKind.StaticCall ||
            kind == VmSafe.AccountAccessKind.DelegateCall ||
            kind == VmSafe.AccountAccessKind.CallCode;
    }

    /// @dev `keeper` and `stranger` revert with `GovernorOnly()`, then the governor succeeds.
    function _assertGovernorOnly(bytes memory callData) internal {
        address[2] memory others = [keeper, stranger];
        for (uint256 j = 0; j < others.length; j++) {
            vm.prank(others[j]);
            (bool success, bytes memory ret) = address(cctpReporter).call(callData);
            assertFalse(success, "non-governor call succeeded");
            assertEq(ret, abi.encodeWithSelector(Governed.GovernorOnly.selector));
        }
        vm.prank(governor);
        (bool ok, ) = address(cctpReporter).call(callData);
        assertTrue(ok, "governor call failed");
    }

    function _body(uint256 messageId, bytes32 messageHash) internal pure returns (bytes memory) {
        uint256[] memory ids = new uint256[](1);
        bytes32[] memory hashes = new bytes32[](1);
        ids[0] = messageId;
        hashes[0] = messageHash;
        return abi.encode(ids, hashes);
    }

    function _pad(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }
}

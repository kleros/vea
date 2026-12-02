// SPDX-License-Identifier: MIT AND Apache-2.0
pragma solidity ^0.8.24;

/*
 * CCTPMessageV2 and MockMessageTransmitterV2 are licensed under the Apache License, Version 2.0. They are changed
 * from Circle's evm-cctp-contracts (https://github.com/circlefin/evm-cctp-contracts) at commit
 * a92a2b4e7e6ef99bf0b05dca71780f5ec190e729, src/messages/v2/MessageV2.sol, src/messages/v2/AddressUtils.sol,
 * src/v2/MessageTransmitterV2.sol, src/v2/BaseMessageTransmitter.sol and src/v2/FinalityThresholds.sol:
 * Copyright 2024 Circle Internet Group, Inc. All rights reserved.
 * Changes: rewritten in Solidity 0.8 as test mocks, without attestation signatures, pausing, roles, initializer or
 * TypedMemView; the message is read with plain byte copies, and `fill` and a send counter are added.
 * The rest of this file (FalseMessageHandler, NotATransmitter, NonceObservingHandler and ReentrantMessageTransmitter)
 * is this project's own code, licensed under the MIT License. See NOTICE and LICENSE-APACHE.
 */

import {IMessageHandlerV2} from "../../src/adapters/cctp/interfaces/IMessageHandlerV2.sol";
import {IReporter} from "../../src/interfaces/IReporter.sol";
import {IAdapter} from "../../src/interfaces/IAdapter.sol";
import {IReporter as IHashiReporter} from "@hashi/interfaces/IReporter.sol";
import {IAdapter as IHashiAdapter} from "@hashi/interfaces/IAdapter.sol";
import {GatewayHarness} from "./Mocks.sol";

/// @dev The CCTP v2 message layout (Circle MessageV2.sol:31-41): a 148-byte header, then the body.
library CCTPMessageV2 {
    uint256 internal constant HEADER_LENGTH = 148;

    struct Header {
        uint32 version;
        uint32 sourceDomain;
        uint32 destinationDomain;
        bytes32 nonce;
        bytes32 sender;
        bytes32 recipient;
        bytes32 destinationCaller;
        uint32 minFinalityThreshold;
        uint32 finalityThresholdExecuted;
    }

    function format(Header memory h, bytes memory body) internal pure returns (bytes memory) {
        return
            abi.encodePacked(
                h.version,
                h.sourceDomain,
                h.destinationDomain,
                h.nonce,
                h.sender,
                h.recipient,
                h.destinationCaller,
                h.minFinalityThreshold,
                h.finalityThresholdExecuted,
                body
            );
    }

    function decode(bytes memory message) internal pure returns (Header memory h, bytes memory body) {
        require(message.length >= HEADER_LENGTH, "Invalid message: too short");
        h.version = uint32(bytes4(_word(message, 0)));
        h.sourceDomain = uint32(bytes4(_word(message, 4)));
        h.destinationDomain = uint32(bytes4(_word(message, 8)));
        h.nonce = _word(message, 12);
        h.sender = _word(message, 44);
        h.recipient = _word(message, 76);
        h.destinationCaller = _word(message, 108);
        h.minFinalityThreshold = uint32(bytes4(_word(message, 140)));
        h.finalityThresholdExecuted = uint32(bytes4(_word(message, 144)));
        body = new bytes(message.length - HEADER_LENGTH);
        for (uint256 i = 0; i < body.length; i++) {
            body[i] = message[HEADER_LENGTH + i];
        }
    }

    /// @dev What Circle's attestation service does to a sent message: fills the nonce and the executed finality.
    function fill(
        bytes memory sent,
        bytes32 nonce,
        uint32 finalityThresholdExecuted
    ) internal pure returns (bytes memory) {
        (Header memory h, bytes memory body) = decode(sent);
        h.nonce = nonce;
        h.finalityThresholdExecuted = finalityThresholdExecuted;
        return format(h, body);
    }

    function toBytes32(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _word(bytes memory b, uint256 offset) private pure returns (bytes32 w) {
        assembly {
            w := mload(add(add(b, 0x20), offset))
        }
    }
}

/**
 * @dev A faithful MessageTransmitterV2 (Circle src/v2/MessageTransmitterV2.sol) without signatures: one instance per
 * chain, each with its own local domain.
 * - `sendMessage` builds the real 148-byte header (sender = msg.sender, nonce 0, executed finality 0), emits
 *   `MessageSent` and counts sends. It refuses the local domain, a zero recipient and a body over 8192 bytes.
 * - `receiveMessage` ignores the attestation, then checks as Circle does, in Circle's order: length, destination
 *   domain, destination caller, version 1, nonce unused (nonce 0 is used from construction). It marks the nonce used
 *   BEFORE the handler, routes by executed finality (< 2000 unfinalized, else finalized), calls the recipient (low 20
 *   bytes) with the full bytes32 sender through a plain call (no try/catch, so the handler's own error comes back
 *   unchanged) and reverts if the handler returns false (so the nonce write is rolled back).
 */
contract MockMessageTransmitterV2 {
    uint32 public constant version = 1;
    uint32 internal constant FINALITY_THRESHOLD_FINALIZED = 2000;

    uint32 public immutable localDomain;
    uint256 public maxMessageBodySize = 8192;
    mapping(bytes32 => uint256) public usedNonces;
    uint256 public sends;

    event MessageSent(bytes message);
    event MessageReceived(
        address indexed caller,
        uint32 sourceDomain,
        bytes32 indexed nonce,
        bytes32 sender,
        uint32 indexed finalityThresholdExecuted,
        bytes messageBody
    );

    constructor(uint32 localDomain_) {
        localDomain = localDomain_;
        // Circle claims nonce 0 at initialize (MessageTransmitterV2.sol:129-130).
        usedNonces[bytes32(0)] = 1;
    }

    function sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) external virtual {
        _sendMessage(destinationDomain, recipient, destinationCaller, minFinalityThreshold, messageBody);
    }

    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        (CCTPMessageV2.Header memory h, bytes memory body) = CCTPMessageV2.decode(message);
        require(h.destinationDomain == localDomain, "Invalid destination domain");
        if (h.destinationCaller != bytes32(0)) {
            require(h.destinationCaller == CCTPMessageV2.toBytes32(msg.sender), "Invalid caller for message");
        }
        require(h.version == version, "Invalid message version");
        require(usedNonces[h.nonce] == 0, "Nonce already used");

        usedNonces[h.nonce] = 1;

        address recipient = address(uint160(uint256(h.recipient)));
        if (h.finalityThresholdExecuted < FINALITY_THRESHOLD_FINALIZED) {
            require(
                IMessageHandlerV2(recipient).handleReceiveUnfinalizedMessage(
                    h.sourceDomain,
                    h.sender,
                    h.finalityThresholdExecuted,
                    body
                ),
                "handleReceiveUnfinalizedMessage() failed"
            );
        } else {
            require(
                IMessageHandlerV2(recipient).handleReceiveFinalizedMessage(
                    h.sourceDomain,
                    h.sender,
                    h.finalityThresholdExecuted,
                    body
                ),
                "handleReceiveFinalizedMessage() failed"
            );
        }
        emit MessageReceived(msg.sender, h.sourceDomain, h.nonce, h.sender, h.finalityThresholdExecuted, body);
        return true;
    }

    function _sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) internal {
        require(destinationDomain != localDomain, "Domain is local domain");
        require(messageBody.length <= maxMessageBodySize, "Message body exceeds max size");
        require(recipient != bytes32(0), "Recipient must be nonzero");
        bytes memory message = CCTPMessageV2.format(
            CCTPMessageV2.Header({
                version: version,
                sourceDomain: localDomain,
                destinationDomain: destinationDomain,
                nonce: bytes32(0),
                sender: CCTPMessageV2.toBytes32(msg.sender),
                recipient: recipient,
                destinationCaller: destinationCaller,
                minFinalityThreshold: minFinalityThreshold,
                finalityThresholdExecuted: 0
            }),
            messageBody
        );
        sends++;
        emit MessageSent(message);
    }
}

/// @dev A handler that returns false, to show the mock reverts (and keeps the nonce unused) when a handler does.
contract FalseMessageHandler is IMessageHandlerV2 {
    function handleReceiveFinalizedMessage(uint32, bytes32, uint32, bytes calldata) external pure returns (bool) {
        return false;
    }

    function handleReceiveUnfinalizedMessage(uint32, bytes32, uint32, bytes calldata) external pure returns (bool) {
        return false;
    }
}

/// @dev Code that does not answer `localDomain()`: every call reverts `NotATransmitterCall(selector)` with the selector
/// it was called with, so a constructor test can tell the failed `localDomain()` read from any other revert (an empty
/// revert could come from anywhere).
contract NotATransmitter {
    error NotATransmitterCall(bytes4 selector);

    fallback() external {
        revert NotATransmitterCall(msg.sig);
    }
}

/// @dev A handler that records `usedNonces(nonce)` of its caller as seen from inside the handler call, to show the
/// mock marks the nonce used BEFORE it calls the handler (Circle MessageTransmitterV2.sol:220-221, before :224).
/// It returns true, so what it records is kept.
contract NonceObservingHandler is IMessageHandlerV2 {
    bytes32 public immutable nonce;
    uint256 public calls;
    uint256 public usedDuringCall;

    constructor(bytes32 nonce_) {
        nonce = nonce_;
    }

    function handleReceiveFinalizedMessage(uint32, bytes32, uint32, bytes calldata) external returns (bool) {
        return _observe();
    }

    function handleReceiveUnfinalizedMessage(uint32, bytes32, uint32, bytes calldata) external returns (bool) {
        return _observe();
    }

    function _observe() internal returns (bool) {
        usedDuringCall = MockMessageTransmitterV2(msg.sender).usedNonces(nonce);
        calls++;
        return true;
    }
}

/**
 * @dev A transmitter that calls back inside `sendMessage`, once armed: it re-enters the gateway's dispatch, calls the
 * reporter's `dispatchMessages` directly, or (as the reporter's governor) replaces the reporter's dispatcher. The
 * inner revert bubbles up unchanged. Disarmed, it is the plain mock.
 */
contract ReentrantMessageTransmitter is MockMessageTransmitterV2 {
    enum Mode {
        None,
        ReenterGateway,
        CallReporter,
        ReplaceDispatcher
    }

    Mode public mode;
    address public target;
    address public nextDispatcher;

    constructor(uint32 localDomain_) MockMessageTransmitterV2(localDomain_) {}

    function arm(Mode mode_, address target_, address nextDispatcher_) external {
        mode = mode_;
        target = target_;
        nextDispatcher = nextDispatcher_;
    }

    function sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) external override {
        if (mode == Mode.ReenterGateway) {
            IHashiReporter[] memory reporters = new IHashiReporter[](1);
            IHashiAdapter[] memory adapters = new IHashiAdapter[](1);
            adapters[0] = IHashiAdapter(address(0xADA));
            GatewayHarness(target).dispatch(1, 1, address(0xBEEF), "nested", reporters, adapters);
        } else if (mode == Mode.CallReporter) {
            (uint256[] memory ids, bytes32[] memory hashes) = abi.decode(messageBody, (uint256[], bytes32[]));
            IReporter(target).dispatchMessages(1, IAdapter(address(0xADA)), ids, hashes);
        } else if (mode == Mode.ReplaceDispatcher) {
            (bool success, bytes memory ret) = target.call(
                abi.encodeWithSignature("setDispatcher(address)", nextDispatcher)
            );
            if (!success) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        _sendMessage(destinationDomain, recipient, destinationCaller, minFinalityThreshold, messageBody);
    }
}

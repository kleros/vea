// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.0;

/**
 * @title IMessageTransmitterV2
 * @notice The part of Circle's CCTP v2 MessageTransmitterV2 that the Veashi CCTP reporter, adapter and scripts use.
 * @dev A local 0.8 interface: Circle's sources are `pragma solidity 0.7.6` exactly, so 0.8 code cannot import them.
 * Mirrors circlefin/evm-cctp-contracts commit a92a2b4e7e6ef99bf0b05dca71780f5ec190e729 (Apache-2.0,
 * Copyright 2024 Circle Internet Group, Inc.):
 * - `sendMessage`: src/interfaces/v2/IRelayerV2.sol:37-43 (implemented in src/v2/MessageTransmitterV2.sol:143-174);
 * - `receiveMessage`: src/interfaces/IReceiver.sol:30-32 (implemented in src/v2/MessageTransmitterV2.sol:206-257);
 * - `localDomain`, `version`, `maxMessageBodySize`, `usedNonces`: public state of
 *   src/v2/BaseMessageTransmitter.sol:48, 51, 55 and 58;
 * - `MessageSent`: src/v2/MessageTransmitterV2.sol:38.
 */
interface IMessageTransmitterV2 {
    /**
     * @notice Emitted when a new message is dispatched.
     * @dev The nonce (bytes 12-43) and the executed finality (bytes 144-147) are zero here: Circle's attestation
     * service fills them, so a relayer takes the message bytes from Circle's Iris API, not from this event.
     * @param message Raw bytes of the message.
     */
    event MessageSent(bytes message);

    /**
     * @notice Sends an outgoing message from the source domain.
     * @dev Reverts for the local domain, a zero recipient and a body over `maxMessageBodySize()`. The sender is
     * `msg.sender`, left-padded to bytes32. If `destinationCaller` is bytes32(0), anyone may relay the message.
     * @param destinationDomain Domain of the destination chain.
     * @param recipient Address of the message recipient on the destination domain, as bytes32 (left-padded).
     * @param destinationCaller Allowed caller of `receiveMessage` on the destination domain, or bytes32(0) for anyone.
     * @param minFinalityThreshold Minimum finality threshold at which the message must be attested (1000 or 2000).
     * @param messageBody Content of the message, as raw bytes.
     */
    function sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) external;

    /**
     * @notice Receives an attested message and passes its body to the recipient's handler.
     * @dev Marks the nonce used, then calls `handleReceiveUnfinalizedMessage` when the executed finality is below
     * 2000 and `handleReceiveFinalizedMessage` otherwise. A handler that reverts or returns false reverts the call,
     * nonce write included, so the message stays receivable.
     * @param message The message raw bytes.
     * @param attestation Concatenated 65-byte signatures of keccak256(message), in increasing attester order.
     * @return success True, if successful.
     */
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool success);

    /// @notice Domain of the chain on which the transmitter is deployed.
    function localDomain() external view returns (uint32);

    /// @notice Message format version (1).
    function version() external view returns (uint32);

    /// @notice Maximum size of a message body, in bytes.
    function maxMessageBodySize() external view returns (uint256);

    /// @notice 1 if the nonce was used, else 0. Nonce 0 is used from initialization.
    function usedNonces(bytes32 nonce) external view returns (uint256);
}

// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity ^0.8.20;

import {Adapter} from "../Adapter.sol";
import {Governed} from "../../governance/Governed.sol";
import {IMessageHandlerV2} from "./interfaces/IMessageHandlerV2.sol";
import {IMessageTransmitterV2} from "./interfaces/IMessageTransmitterV2.sol";

/**
 * @title CCTPAdapter
 * @notice Stores the Hashi message hashes that a CCTPReporter sends through Circle CCTP v2, under the source EVM
 * chain id that Yaru reads (never under the CCTP domain).
 * @dev Circle's transmitter checks neither the source domain nor the sender, so this adapter does, in this order:
 * the caller is MESSAGE_TRANSMITTER; the source domain is mapped and the full bytes32 sender is its reporter; the
 * executed finality is at least the source's threshold; the body is `abi.encode(uint256[] ids, bytes32[] hashes)`.
 * A refused message reverts, which also reverts Circle's nonce write: the message stays receivable (for example
 * after a re-attestation at 2000). One source chain id has at most one domain, one domain at most one chain id.
 */
contract CCTPAdapter is Adapter, Governed, IMessageHandlerV2 {
    struct Source {
        uint256 chainId;
        bytes32 reporter;
        uint32 minFinalityThreshold;
    }

    struct SourceDomain {
        uint32 domain;
        bool isSet;
    }

    uint32 private constant FINALITY_THRESHOLD_CONFIRMED = 1000;
    uint32 private constant FINALITY_THRESHOLD_FINALIZED = 2000;

    string public constant PROVIDER = "cctp";
    address public immutable MESSAGE_TRANSMITTER;
    /// @dev MESSAGE_TRANSMITTER.localDomain(), read in the constructor.
    uint32 public immutable LOCAL_DOMAIN;

    /// @dev CCTP domain => source; chainId 0 means unset.
    mapping(uint32 => Source) private _sources;
    /// @dev Source EVM chain id => CCTP domain, with an explicit flag so that domain 0 works.
    mapping(uint256 => SourceDomain) private _sourceDomains;

    error NotMessageTransmitter(address caller);
    error UnauthorizedCCTPReceive(uint32 sourceDomain, bytes32 sender);
    error FinalityTooLow(uint32 executed, uint32 required);
    /// @dev The body is not exactly `abi.encode(ids, hashes)` of two non-empty arrays of equal length.
    error InvalidPayload();
    /// @dev 0 or the local chain id.
    error InvalidChainId(uint256 chainId);
    /// @dev The local domain.
    error InvalidDomain(uint32 domain);
    /// @dev Neither 1000 nor 2000.
    error InvalidFinalityThreshold(uint32 threshold);
    error ZeroReporter();
    /// @dev The EXISTING mapping that conflicts: (its chain id, the domain) when the domain is mapped to another chain
    /// id, else (the chain id, its domain) when the chain id is mapped to another domain. Unset that domain first.
    error SourceAlreadySet(uint256 chainId, uint32 domain);
    error SourceNotSet(uint32 domain);
    /// @dev The zero address, or an address without code.
    error InvalidMessageTransmitter(address transmitter);

    /// @dev `reporter` is address(0) and `minFinalityThreshold` 0 when the source is unset.
    event ReporterSet(
        uint256 indexed chainId,
        uint32 indexed domain,
        address indexed reporter,
        uint32 minFinalityThreshold
    );

    /**
     * @param messageTransmitter Circle's MessageTransmitterV2 on this chain (the proxy).
     * @param governor_ The governor.
     */
    constructor(address messageTransmitter, address governor_) Governed(governor_) {
        if (messageTransmitter == address(0) || messageTransmitter.code.length == 0) {
            revert InvalidMessageTransmitter(messageTransmitter);
        }
        MESSAGE_TRANSMITTER = messageTransmitter;
        LOCAL_DOMAIN = IMessageTransmitterV2(messageTransmitter).localDomain();
    }

    /// @notice The source on CCTP `domain`; chainId 0 when unset.
    function sources(
        uint32 domain
    ) external view returns (uint256 chainId, bytes32 reporter, uint32 minFinalityThreshold) {
        Source memory source = _sources[domain];
        return (source.chainId, source.reporter, source.minFinalityThreshold);
    }

    /// @notice The CCTP domain of source `chainId`; `isSet` is false when unset.
    function sourceDomains(uint256 chainId) external view returns (uint32 domain, bool isSet) {
        SourceDomain memory sourceDomain = _sourceDomains[chainId];
        return (sourceDomain.domain, sourceDomain.isSet);
    }

    /**
     * @notice Accepts messages from `reporter` on CCTP `domain`, stored under `chainId`, attested at
     * `minFinalityThreshold_` or above. Called again with the same (chainId, domain), it updates the reporter and the
     * threshold. `minFinalityThreshold_` must equal the reporter's own `minFinalityThreshold`.
     */
    function setReporterByChain(
        uint256 chainId,
        uint32 domain,
        address reporter,
        uint32 minFinalityThreshold_
    ) external onlyByGovernor {
        if (reporter == address(0)) revert ZeroReporter();
        if (chainId == 0 || chainId == block.chainid) revert InvalidChainId(chainId);
        if (domain == LOCAL_DOMAIN) revert InvalidDomain(domain);
        if (
            minFinalityThreshold_ != FINALITY_THRESHOLD_CONFIRMED &&
            minFinalityThreshold_ != FINALITY_THRESHOLD_FINALIZED
        ) {
            revert InvalidFinalityThreshold(minFinalityThreshold_);
        }
        uint256 mappedChainId = _sources[domain].chainId;
        if (mappedChainId != 0 && mappedChainId != chainId) revert SourceAlreadySet(mappedChainId, domain);
        SourceDomain memory mappedDomain = _sourceDomains[chainId];
        if (mappedDomain.isSet && mappedDomain.domain != domain) revert SourceAlreadySet(chainId, mappedDomain.domain);

        _sources[domain] = Source(chainId, bytes32(uint256(uint160(reporter))), minFinalityThreshold_);
        _sourceDomains[chainId] = SourceDomain(domain, true);
        emit ReporterSet(chainId, domain, reporter, minFinalityThreshold_);
    }

    /// @notice Removes the source on `domain` and its reverse entry. Hashes stored before stay readable.
    /// @dev A message in flight from `domain` is refused while the source is unset, and is stored under whichever
    /// chain id the domain has when it is delivered.
    function unsetReporterByDomain(uint32 domain) external onlyByGovernor {
        uint256 chainId = _sources[domain].chainId;
        if (chainId == 0) revert SourceNotSet(domain);
        delete _sources[domain];
        delete _sourceDomains[chainId];
        emit ReporterSet(chainId, domain, address(0), 0);
    }

    /// @inheritdoc IMessageHandlerV2
    function handleReceiveFinalizedMessage(
        uint32 sourceDomain,
        bytes32 sender,
        uint32 finalityThresholdExecuted,
        bytes calldata messageBody
    ) external returns (bool) {
        _receive(sourceDomain, sender, finalityThresholdExecuted, messageBody);
        return true;
    }

    /// @inheritdoc IMessageHandlerV2
    function handleReceiveUnfinalizedMessage(
        uint32 sourceDomain,
        bytes32 sender,
        uint32 finalityThresholdExecuted,
        bytes calldata messageBody
    ) external returns (bool) {
        _receive(sourceDomain, sender, finalityThresholdExecuted, messageBody);
        return true;
    }

    /// @dev Both handlers: no external call; a refusal reverts with this adapter's own error.
    function _receive(
        uint32 sourceDomain,
        bytes32 sender,
        uint32 finalityThresholdExecuted,
        bytes calldata messageBody
    ) internal {
        if (msg.sender != MESSAGE_TRANSMITTER) revert NotMessageTransmitter(msg.sender);
        Source memory source = _sources[sourceDomain];
        // An unset entry has chain id 0, so it never matches, not even a zero sender.
        if (source.chainId == 0 || sender != source.reporter) revert UnauthorizedCCTPReceive(sourceDomain, sender);
        if (finalityThresholdExecuted < source.minFinalityThreshold) {
            revert FinalityTooLow(finalityThresholdExecuted, source.minFinalityThreshold);
        }
        (uint256[] memory ids, bytes32[] memory hashes) = _decodePayload(messageBody);
        _storeHashes(source.chainId, ids, hashes);
    }

    /**
     * @dev Accepts only the exact bytes `abi.encode(ids, hashes)` gives for two arrays of the same length n >= 1:
     * offsets 0x40 and 0x60 + 32n, both lengths n, 0x80 + 64n bytes in all. The reporter sends exactly that.
     * Anything else reverts `InvalidPayload` before `abi.decode`, which then cannot fail.
     */
    function _decodePayload(bytes calldata body) internal pure returns (uint256[] memory ids, bytes32[] memory hashes) {
        uint256 length = body.length;
        if (length < 0xc0 || (length - 0x80) % 0x40 != 0) revert InvalidPayload();
        uint256 n = (length - 0x80) / 0x40;
        uint256 hashesOffset = 0x60 + 0x20 * n;
        if (
            uint256(bytes32(body[0x00:0x20])) != 0x40 ||
            uint256(bytes32(body[0x20:0x40])) != hashesOffset ||
            uint256(bytes32(body[0x40:0x60])) != n ||
            uint256(bytes32(body[hashesOffset:hashesOffset + 0x20])) != n
        ) revert InvalidPayload();
        return abi.decode(body, (uint256[], bytes32[]));
    }
}

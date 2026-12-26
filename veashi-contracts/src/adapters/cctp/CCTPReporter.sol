// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity ^0.8.20;

import {Reporter} from "../Reporter.sol";
import {IMessageTransmitterV2} from "./interfaces/IMessageTransmitterV2.sol";

/**
 * @title CCTPReporter
 * @notice Sends Hashi message ids and hashes as Circle CCTP v2 plain messages (`MessageTransmitterV2.sendMessage`).
 * @dev CCTP charges no fee for a plain message, so this is a plain `Reporter` (no quote, no withdraw, no `receive()`).
 * - Circle assigns the nonce off-chain, so `_dispatch` returns bytes32(0). Nothing relays a plain message: a relayer
 *   takes the attested message from Circle's Iris API and calls `receiveMessage` on the destination transmitter.
 * - `destinationCaller` is always bytes32(0): anyone may relay, as anyone may call `Yaru.executeMessages`.
 * - The target map goes from EVM chain id to CCTP domain. Domain 0 (Ethereum) is a real domain, hence the `isSet` flag.
 * - All destinations of one reporter share its `minFinalityThreshold`. To send to another chain at another finality,
 *   deploy another reporter. The adapter on each destination must require the same threshold for this reporter.
 */
contract CCTPReporter is Reporter {
    struct TargetDomain {
        uint32 domain;
        bool isSet;
    }

    uint32 private constant FINALITY_THRESHOLD_CONFIRMED = 1000;
    uint32 private constant FINALITY_THRESHOLD_FINALIZED = 2000;

    string public constant PROVIDER = "cctp";
    IMessageTransmitterV2 public immutable MESSAGE_TRANSMITTER;
    /// @dev MESSAGE_TRANSMITTER.localDomain(), read in the constructor.
    uint32 public immutable LOCAL_DOMAIN;
    /// @dev The finality every message of this reporter asks for, whatever its destination: 1000 or 2000.
    uint32 public minFinalityThreshold;

    mapping(uint256 => TargetDomain) private _domains;

    /// @dev `_dispatch` to a chain without a domain.
    error ChainIdNotSupported(uint256 chainId);
    /// @dev 0 or the local chain id in a setter.
    error InvalidChainId(uint256 chainId);
    /// @dev The local domain in a setter.
    error InvalidDomain(uint32 domain);
    /// @dev Neither 1000 nor 2000.
    error InvalidFinalityThreshold(uint32 threshold);
    /// @dev The zero address, or an address without code.
    error InvalidMessageTransmitter(address transmitter);

    event DomainSet(uint256 indexed chainId, uint32 indexed domain, bool isSet);
    /// @dev Also emitted by the constructor.
    event MinFinalityThresholdSet(uint32 threshold);

    /**
     * @param yaho The Yaho whose dispatches this reporter sends.
     * @param messageTransmitter Circle's MessageTransmitterV2 on this chain (the proxy).
     * @param minFinalityThreshold_ 1000 (confirmed) or 2000 (finalized), for every destination.
     * @param governor_ The governor.
     * @param keeper_ The keeper (it moves no value of this reporter), or address(0).
     */
    constructor(
        address yaho,
        address messageTransmitter,
        uint32 minFinalityThreshold_,
        address governor_,
        address keeper_
    ) Reporter(yaho, governor_, keeper_) {
        if (messageTransmitter == address(0) || messageTransmitter.code.length == 0) {
            revert InvalidMessageTransmitter(messageTransmitter);
        }
        MESSAGE_TRANSMITTER = IMessageTransmitterV2(messageTransmitter);
        LOCAL_DOMAIN = IMessageTransmitterV2(messageTransmitter).localDomain();
        _setMinFinalityThreshold(minFinalityThreshold_);
    }

    /// @notice The CCTP domain of `chainId`; `isSet` is false for a chain without one.
    function domains(uint256 chainId) external view returns (uint32 domain, bool isSet) {
        TargetDomain memory target = _domains[chainId];
        return (target.domain, target.isSet);
    }

    /// @notice Maps a destination chain id to its CCTP domain (domain 0 is valid).
    function setDomainByChainId(uint256 chainId, uint32 domain) external onlyByGovernor {
        if (chainId == 0 || chainId == block.chainid) revert InvalidChainId(chainId);
        if (domain == LOCAL_DOMAIN) revert InvalidDomain(domain);
        _domains[chainId] = TargetDomain(domain, true);
        emit DomainSet(chainId, domain, true);
    }

    /// @notice Removes the domain of `chainId`; a dispatch to it then reverts `ChainIdNotSupported`.
    function unsetDomainByChainId(uint256 chainId) external onlyByGovernor {
        if (chainId == 0 || chainId == block.chainid) revert InvalidChainId(chainId);
        delete _domains[chainId];
        emit DomainSet(chainId, 0, false);
    }

    /// @notice Sets the finality of every later message, for all destinations. Governor only, never the keeper.
    function setMinFinalityThreshold(uint32 threshold) external onlyByGovernor {
        _setMinFinalityThreshold(threshold);
    }

    function _setMinFinalityThreshold(uint32 threshold) internal {
        if (threshold != FINALITY_THRESHOLD_CONFIRMED && threshold != FINALITY_THRESHOLD_FINALIZED) {
            revert InvalidFinalityThreshold(threshold);
        }
        minFinalityThreshold = threshold;
        emit MinFinalityThresholdSet(threshold);
    }

    /// @dev One external call (`sendMessage`) and no storage write. An unmapped chain reverts before the call.
    function _dispatch(
        uint256 targetChainId,
        address adapter,
        uint256[] memory ids,
        bytes32[] memory hashes
    ) internal override returns (bytes32) {
        TargetDomain memory target = _domains[targetChainId];
        if (!target.isSet) revert ChainIdNotSupported(targetChainId);
        MESSAGE_TRANSMITTER.sendMessage(
            target.domain,
            bytes32(uint256(uint160(adapter))),
            bytes32(0),
            minFinalityThreshold,
            abi.encode(ids, hashes)
        );
        return bytes32(0);
    }
}

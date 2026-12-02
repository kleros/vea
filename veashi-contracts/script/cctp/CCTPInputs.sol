// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IMessageTransmitterV2} from "../../src/adapters/cctp/interfaces/IMessageTransmitterV2.sol";
import {DeploymentState} from "../helpers/DeploymentState.sol";

/// @dev Reads and checks the Circle CCTP v2 route inputs before anything is broadcast. CCTP addresses chains by its own
/// domains (Ethereum is domain 0, Arbitrum 3), so both domains are required, 0 included, and each side's transmitter
/// confirms its own. CCTP charges no fee for a plain message, so there is no funding key (the VeaInputs pattern).
/// CCTP_MIN_FINALITY_THRESHOLD sets both the reporter's threshold and the adapter's minimum for that reporter, so the
/// two sides of a route always agree. The Env functions read only the keys HandOver compares and call no transmitter.
abstract contract CCTPInputs is DeploymentState {
    /// @dev `version()` of Circle's MessageTransmitterV2 (CCTP v2 messages).
    uint32 internal constant CCTP_MESSAGE_VERSION = 1;
    /// @dev The body the reporter sends for one message: abi.encode(ids, hashes) of a dynamic uint256[] and bytes32[]
    /// with one element each (two offsets, two lengths, the id and the hash). n messages take 128 + 64n bytes.
    uint256 internal constant CCTP_MESSAGE_BODY_SIZE = 192;

    struct CCTPReporterInputs {
        /// @dev MessageTransmitterV2 on the reporter chain.
        address transmitter;
        /// @dev CCTP domain of the reporter chain: the transmitter's localDomain().
        uint32 reporterDomain;
        /// @dev CCTP domain of the adapter chain, the reporter's send target.
        uint32 adapterDomain;
        /// @dev 1000 (confirmed) or 2000 (finalized).
        uint32 minFinalityThreshold;
    }

    struct CCTPAdapterInputs {
        /// @dev MessageTransmitterV2 on the adapter chain.
        address transmitter;
        /// @dev CCTP domain of the reporter chain, the source the adapter accepts.
        uint32 reporterDomain;
        /// @dev CCTP domain of the adapter chain: the transmitter's localDomain().
        uint32 adapterDomain;
        /// @dev The adapter's minimum for the reporter: the reporter's own threshold.
        uint32 minFinalityThreshold;
    }

    /// @dev The reporter side's env: the transmitter (code checked), both domains and the threshold.
    function _cctpReporterEnv() internal view returns (CCTPReporterInputs memory inputs) {
        inputs.transmitter = _envAddressRequired("CCTP_REPORTER_TRANSMITTER");
        _requireCode("CCTP_REPORTER_TRANSMITTER", inputs.transmitter);
        (inputs.reporterDomain, inputs.adapterDomain) = _cctpDomains();
        inputs.minFinalityThreshold = _cctpMinFinalityThreshold();
    }

    /// @dev Reporter chain checks: the env against the transmitter, the transmitter's body size cap, plus a syntax
    /// check of the adapter side's transmitter key so a reporter-chain preflight catches it before the first broadcast.
    function _cctpReporterInputs() internal view returns (CCTPReporterInputs memory inputs) {
        inputs = _cctpReporterEnv();
        _cctpRequireTransmitter(
            "CCTP_REPORTER_TRANSMITTER",
            inputs.transmitter,
            "CCTP_REPORTER_DOMAIN",
            inputs.reporterDomain
        );
        _cctpRequireBodySize("CCTP_REPORTER_TRANSMITTER", inputs.transmitter);
        _envAddressRequired("CCTP_ADAPTER_TRANSMITTER");
    }

    /// @dev The adapter side's env: the transmitter (code checked), both domains and the threshold.
    function _cctpAdapterEnv() internal view returns (CCTPAdapterInputs memory inputs) {
        inputs.transmitter = _envAddressRequired("CCTP_ADAPTER_TRANSMITTER");
        _requireCode("CCTP_ADAPTER_TRANSMITTER", inputs.transmitter);
        (inputs.reporterDomain, inputs.adapterDomain) = _cctpDomains();
        inputs.minFinalityThreshold = _cctpMinFinalityThreshold();
    }

    /// @dev Adapter chain checks: the env against the transmitter, and that the transmitter is initialized. Not its body
    /// size cap: Circle applies maxMessageBodySize() when a message is sent, not when one is received, and the adapter
    /// side only receives.
    function _cctpAdapterInputs() internal view returns (CCTPAdapterInputs memory inputs) {
        inputs = _cctpAdapterEnv();
        _cctpRequireTransmitter(
            "CCTP_ADAPTER_TRANSMITTER",
            inputs.transmitter,
            "CCTP_ADAPTER_DOMAIN",
            inputs.adapterDomain
        );
        _cctpRequireInitialized("CCTP_ADAPTER_TRANSMITTER", inputs.transmitter);
    }

    /// @dev CCTP_REPORTER_DOMAIN and CCTP_ADAPTER_DOMAIN: required, 0 allowed, and different.
    function _cctpDomains() private view returns (uint32 reporterDomain, uint32 adapterDomain) {
        reporterDomain = _envUint32Required("CCTP_REPORTER_DOMAIN");
        adapterDomain = _envUint32Required("CCTP_ADAPTER_DOMAIN");
        require(reporterDomain != adapterDomain, "CCTP_REPORTER_DOMAIN and CCTP_ADAPTER_DOMAIN must differ");
    }

    /// @dev CCTP_MIN_FINALITY_THRESHOLD: the only two values the reporter and the adapter accept.
    function _cctpMinFinalityThreshold() private view returns (uint32 threshold) {
        threshold = _envUint32Required("CCTP_MIN_FINALITY_THRESHOLD");
        require(
            threshold == 1000 || threshold == 2000,
            string.concat(
                "CCTP_MIN_FINALITY_THRESHOLD is ",
                vm.toString(threshold),
                ": it must be 1000 (confirmed) or 2000 (finalized)"
            )
        );
    }

    /// @dev `transmitter` is a MessageTransmitterV2 for `domain`: localDomain() is that side's domain key, version() 1.
    function _cctpRequireTransmitter(
        string memory key,
        address transmitter,
        string memory domainKey,
        uint32 domain
    ) private view {
        uint256 local = _cctpView(key, transmitter, IMessageTransmitterV2.localDomain.selector, "localDomain()");
        require(
            local == domain,
            string.concat(
                domainKey,
                " is ",
                vm.toString(domain),
                " but ",
                key,
                " ",
                vm.toString(transmitter),
                " is CCTP domain ",
                vm.toString(local)
            )
        );
        uint256 version = _cctpView(key, transmitter, IMessageTransmitterV2.version.selector, "version()");
        require(
            version == CCTP_MESSAGE_VERSION,
            string.concat(
                key,
                " ",
                vm.toString(transmitter),
                " has message version ",
                vm.toString(version),
                ": these contracts speak CCTP v2 (version 1)"
            )
        );
    }

    /// @dev The sending transmitter's maxMessageBodySize() takes the reporter's body; `sendMessage` reverts above it.
    function _cctpRequireBodySize(string memory key, address transmitter) private view {
        uint256 maxBody = _cctpView(
            key,
            transmitter,
            IMessageTransmitterV2.maxMessageBodySize.selector,
            "maxMessageBodySize()"
        );
        require(
            maxBody >= CCTP_MESSAGE_BODY_SIZE,
            string.concat(
                key,
                " ",
                vm.toString(transmitter),
                " takes message bodies up to ",
                vm.toString(maxBody),
                " bytes; the reporter sends ",
                vm.toString(CCTP_MESSAGE_BODY_SIZE),
                " for one message"
            )
        );
    }

    /// @dev Circle's initialize() marks nonce 0 used. The implementation behind the proxy answers localDomain() and
    /// version() like the proxy but has nonce 0 unused; an adapter bound to it refuses every message the proxy delivers.
    /// On the reporter side the body size check refuses it (its maxMessageBodySize() is 0).
    function _cctpRequireInitialized(string memory key, address transmitter) private view {
        (bool ok, bytes memory ret) = transmitter.staticcall(
            abi.encodeCall(IMessageTransmitterV2.usedNonces, (bytes32(0)))
        );
        require(
            ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1,
            string.concat(
                key,
                " ",
                vm.toString(transmitter),
                " is not an initialized MessageTransmitterV2 (nonce 0 unused): ",
                "set the proxy, not the implementation behind it"
            )
        );
    }

    /// @dev One word from a transmitter getter, with a clear message when the contract is not a transmitter.
    function _cctpView(
        string memory key,
        address transmitter,
        bytes4 selector,
        string memory getter
    ) private view returns (uint256) {
        (bool ok, bytes memory ret) = transmitter.staticcall(abi.encodeWithSelector(selector));
        require(
            ok && ret.length == 32,
            string.concat(
                key,
                " ",
                vm.toString(transmitter),
                " answers no ",
                getter,
                ": not a CCTP MessageTransmitterV2"
            )
        );
        return abi.decode(ret, (uint256));
    }
}

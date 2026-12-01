// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/console.sol";
import {CCTPAdapter} from "../../src/adapters/cctp/CCTPAdapter.sol";
import {CCTPInputs} from "./CCTPInputs.sol";

/// @notice Deploys the CCTPAdapter on the adapter chain and trusts the route's CCTPReporter (deployed first) from the
/// reporter chain's domain, at the reporter's own finality threshold.
contract DeployCCTPAdapter is CCTPInputs {
    function run() external {
        address deployer = _deployer();
        _requireAdapterChain();
        _requireNotDeployed("cctpAdapter");

        CCTPAdapterInputs memory inputs = _cctpAdapterInputs();
        address reporter = _loadAddress(".cctpReporter");
        require(reporter != address(0), ".cctpReporter is zero in deployment state");

        _startDeployerBroadcast();
        CCTPAdapter adapter = new CCTPAdapter(inputs.transmitter, deployer);
        adapter.setReporterByChain(REPORTER_CHAIN_ID, inputs.reporterDomain, reporter, inputs.minFinalityThreshold);
        vm.stopBroadcast();
        console.log("CCTPAdapter deployed at:", address(adapter));

        (uint256 chainId, bytes32 sender, uint32 threshold) = adapter.sources(inputs.reporterDomain);
        (uint32 domain, bool isSet) = adapter.sourceDomains(REPORTER_CHAIN_ID);
        require(adapter.MESSAGE_TRANSMITTER() == inputs.transmitter, "CCTPAdapter MESSAGE_TRANSMITTER mismatch");
        require(adapter.LOCAL_DOMAIN() == inputs.adapterDomain, "CCTPAdapter LOCAL_DOMAIN mismatch");
        require(adapter.governor() == deployer, "CCTPAdapter governor mismatch");
        require(chainId == REPORTER_CHAIN_ID, "CCTPAdapter sources(CCTP_REPORTER_DOMAIN).chainId mismatch");
        require(
            sender == bytes32(uint256(uint160(reporter))),
            "CCTPAdapter sources(CCTP_REPORTER_DOMAIN).reporter is not state cctpReporter"
        );
        require(
            threshold == inputs.minFinalityThreshold,
            "CCTPAdapter sources(CCTP_REPORTER_DOMAIN).minFinalityThreshold mismatch"
        );
        require(
            isSet && domain == inputs.reporterDomain,
            "CCTPAdapter sourceDomains(REPORTER_CHAIN_ID) is not (CCTP_REPORTER_DOMAIN, true)"
        );
        console.log("source chain id / minFinalityThreshold:", chainId, threshold);

        _updateLocal("cctpAdapter", address(adapter));
    }
}

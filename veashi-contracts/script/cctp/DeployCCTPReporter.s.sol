// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console} from "forge-std/console.sol";
import {CCTPReporter} from "../../src/adapters/cctp/CCTPReporter.sol";
import {DispatcherCheck} from "../helpers/DispatcherCheck.sol";
import {CCTPInputs} from "./CCTPInputs.sol";

/// @notice Deploys the CCTPReporter on the reporter chain and maps the adapter chain to its CCTP domain. CCTP charges
/// no fee for a plain message, so the reporter needs no funding (and cannot take any: it has no receive()). The
/// reporter goes first; DeployCCTPAdapter then trusts it.
contract DeployCCTPReporter is CCTPInputs, DispatcherCheck {
    function run() external {
        address deployer = _deployer();
        _requireReporterChain();
        _requireNotDeployed("cctpReporter");

        CCTPReporterInputs memory inputs = _cctpReporterInputs();
        address yaho = _resolveYaho(true);
        address keeper = _resolveKeeper(deployer, false);
        address dispatcher = _optionalDispatcher(yaho);

        _startDeployerBroadcast();
        CCTPReporter reporter = new CCTPReporter(
            yaho,
            inputs.transmitter,
            inputs.minFinalityThreshold,
            deployer, // governor
            keeper
        );
        reporter.setDomainByChainId(ADAPTER_CHAIN_ID, inputs.adapterDomain);
        if (dispatcher != address(0)) reporter.setDispatcher(dispatcher);
        vm.stopBroadcast();
        console.log("CCTPReporter deployed at:", address(reporter));

        (uint32 domain, bool isSet) = reporter.domains(ADAPTER_CHAIN_ID);
        require(reporter.YAHO() == yaho, "CCTPReporter YAHO mismatch");
        require(
            address(reporter.MESSAGE_TRANSMITTER()) == inputs.transmitter,
            "CCTPReporter MESSAGE_TRANSMITTER mismatch"
        );
        require(reporter.LOCAL_DOMAIN() == inputs.reporterDomain, "CCTPReporter LOCAL_DOMAIN mismatch");
        require(
            isSet && domain == inputs.adapterDomain,
            "CCTPReporter domains(ADAPTER_CHAIN_ID) is not (CCTP_ADAPTER_DOMAIN, true)"
        );
        require(
            reporter.minFinalityThreshold() == inputs.minFinalityThreshold,
            "CCTPReporter minFinalityThreshold mismatch"
        );
        require(reporter.governor() == deployer, "CCTPReporter governor mismatch");
        require(reporter.keeper() == keeper, "CCTPReporter keeper mismatch");
        require(reporter.dispatcher() == dispatcher, "CCTPReporter dispatcher mismatch");
        console.log("CCTP domain of ADAPTER_CHAIN_ID:", domain);
        console.log("minFinalityThreshold:", reporter.minFinalityThreshold());

        _updateLocal("cctpReporter", address(reporter));
    }
}

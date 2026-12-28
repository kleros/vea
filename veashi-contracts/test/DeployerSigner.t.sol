// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeploymentState} from "../script/helpers/DeploymentState.sol";

/// @dev Records who called it.
contract SenderProbe {
    address public last;

    function record() external returns (address) {
        last = msg.sender;
        return msg.sender;
    }
}

/// @dev Exposes the deployer helpers every deploy script uses.
contract DeployerSignerHarness is DeploymentState {
    function deployer() external view returns (address) {
        return _deployer();
    }

    function rawKeySigns() external view returns (bool) {
        return _rawKeySigns();
    }

    /// @dev Starts the deployer's broadcast, makes one call and stops: returns the deployer and the call's sender.
    function broadcastSender(SenderProbe probe) external returns (address deployer_, address sender) {
        deployer_ = _startDeployerBroadcast();
        sender = probe.record();
        vm.stopBroadcast();
    }
}

contract DeployerSignerTest is Test {
    string internal constant NO_DEPLOYER =
        "no deployer: set DEPLOYER_KEY (raw key), or set DEPLOYER_ADDRESS and sign with forge --account, --keystore or --unlocked (README, Signing)";
    string internal constant MISMATCH = "DEPLOYER_ADDRESS is not the address of DEPLOYER_KEY";
    string internal constant ZERO = "DEPLOYER_ADDRESS is zero";

    DeployerSignerHarness internal helper;
    SenderProbe internal probe;

    function setUp() public {
        // DeploymentState reads the route's chain ids when it is constructed. vm.setEnv is process-wide, so these are
        // the values LayerZeroConfig.t.sol sets too.
        vm.setEnv("REPORTER_CHAIN_ID", "1");
        vm.setEnv("ADAPTER_CHAIN_ID", "2");
        helper = new DeployerSignerHarness();
        probe = new SenderProbe();
    }

    /// @dev One test function: vm.setEnv is process-wide, so the cases run in order here and no other test reads
    /// DEPLOYER_KEY or DEPLOYER_ADDRESS. A blank value counts as unset, so the test starts and ends with both blank.
    function test_Deployer() public {
        (address keyAddress, uint256 key) = makeAddrAndKey("deployer");
        string memory keyHex = vm.toString(bytes32(key));
        address other = makeAddr("other");
        address deployer;
        address sender;

        // Neither set: refused, naming both ways.
        _signer("", "");
        assertFalse(helper.rawKeySigns(), "neither: no raw key branch");
        vm.expectRevert(bytes(NO_DEPLOYER));
        helper.deployer();
        vm.expectRevert(bytes(NO_DEPLOYER));
        helper.broadcastSender(probe);

        // DEPLOYER_ADDRESS only (keystore, --unlocked, a governor's check()): that address, the address branch, and the
        // broadcast sends as it. Positive control for the refusals below.
        _signer("", vm.toString(other));
        assertFalse(helper.rawKeySigns(), "address only: the address branch");
        assertEq(helper.deployer(), other, "address only");
        (deployer, sender) = helper.broadcastSender(probe);
        assertEq(deployer, other, "address only: deployer");
        assertEq(sender, other, "address only: broadcast sender");
        assertFalse(_hasWallet(other), "address only: no wallet loaded from a key");

        // DEPLOYER_KEY only (the raw path, unchanged): the key's address and the raw key branch. In a test both branches
        // only set the sender, so the sender is checked here, not the signature (a real broadcast shows the key signs).
        // vm.startBroadcast(key) also loads the key as a wallet (vm.getWallets), and vm.startBroadcast(address) does
        // not: this is the first use of the key in the test, so the wallet shows the helper took the key branch.
        _signer(keyHex, "");
        assertTrue(helper.rawKeySigns(), "key only: the raw key branch");
        assertEq(helper.deployer(), keyAddress, "key only");
        assertFalse(_hasWallet(keyAddress), "key only: no wallet before the broadcast");
        (deployer, sender) = helper.broadcastSender(probe);
        assertEq(deployer, keyAddress, "key only: deployer");
        assertEq(sender, keyAddress, "key only: broadcast sender");
        assertTrue(_hasWallet(keyAddress), "key only: the broadcast loaded DEPLOYER_KEY as its wallet");

        // Both set and equal: accepted, the raw key branch (the sender is checked, as above). A second key, not used
        // before, so its wallet shows this case's own branch: the first key's wallet is already loaded.
        (address key2Address, uint256 key2) = makeAddrAndKey("deployer2");
        _signer(vm.toString(bytes32(key2)), vm.toString(key2Address));
        assertTrue(helper.rawKeySigns(), "both equal: the raw key branch");
        assertEq(helper.deployer(), key2Address, "both equal");
        assertFalse(_hasWallet(key2Address), "both equal: no wallet before the broadcast");
        (deployer, sender) = helper.broadcastSender(probe);
        assertEq(deployer, key2Address, "both equal: deployer");
        assertEq(sender, key2Address, "both equal: broadcast sender");
        assertTrue(_hasWallet(key2Address), "both equal: the broadcast loaded DEPLOYER_KEY as its wallet");

        // Both set and different: refused before any broadcast starts.
        _signer(keyHex, vm.toString(other));
        vm.expectRevert(bytes(MISMATCH));
        helper.deployer();
        vm.expectRevert(bytes(MISMATCH));
        helper.broadcastSender(probe);

        // A blank DEPLOYER_KEY counts as unset (deploy-route.sh exports it blank in the keystore and unlocked modes).
        _signer("", vm.toString(other));
        assertFalse(helper.rawKeySigns(), "blank key: the address branch");
        assertEq(helper.deployer(), other, "blank key");

        // A zero DEPLOYER_ADDRESS is refused, with or without a key.
        _signer("", vm.toString(address(0)));
        vm.expectRevert(bytes(ZERO));
        helper.deployer();
        _signer(keyHex, vm.toString(address(0)));
        vm.expectRevert(bytes(ZERO));
        helper.deployer();

        _signer("", "");
        vm.expectRevert(bytes(NO_DEPLOYER));
        helper.deployer();
    }

    /// @dev Whether forge holds a wallet for `account` (vm.startBroadcast(key) adds one; the list only grows).
    function _hasWallet(address account) private view returns (bool) {
        address[] memory wallets = vm.getWallets();
        for (uint256 i = 0; i < wallets.length; i++) {
            if (wallets[i] == account) return true;
        }
        return false;
    }

    function _signer(string memory key, string memory deployerAddress) private {
        vm.setEnv("DEPLOYER_KEY", key);
        vm.setEnv("DEPLOYER_ADDRESS", deployerAddress);
    }
}

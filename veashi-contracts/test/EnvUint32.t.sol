// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeploymentState} from "../script/helpers/DeploymentState.sol";

/// @dev Exposes the required-uint32 env reader the CCTP domain keys use.
contract EnvUint32Harness is DeploymentState {
    function read(string memory key) external view returns (uint32) {
        return _envUint32Required(key);
    }
}

contract EnvUint32Test is Test {
    /// @dev Read by no script and no other test: vm.setEnv is process-wide and test contracts run in parallel.
    string internal constant KEY = "VEASHI_TEST_ENV_UINT32";
    string internal constant UNSET = "VEASHI_TEST_ENV_UINT32 is unset";
    string internal constant MALFORMED = "VEASHI_TEST_ENV_UINT32 must be a decimal uint32 (digits only)";
    string internal constant TOO_BIG = "VEASHI_TEST_ENV_UINT32 is above the uint32 maximum 4294967295";

    EnvUint32Harness internal helper;

    function setUp() public {
        // DeploymentState reads the route's chain ids when it is constructed; the values DeployerSigner.t.sol and
        // LayerZeroConfig.t.sol set too.
        vm.setEnv("REPORTER_CHAIN_ID", "1");
        vm.setEnv("ADAPTER_CHAIN_ID", "2");
        helper = new EnvUint32Harness();
    }

    /// @dev One test function: the cases share one process-wide variable, so they run in order. It ends blank.
    function test_EnvUint32Required() public {
        // Absent: never set in this process (a blank value is the same case, below).
        vm.expectRevert(bytes(UNSET));
        helper.read(KEY);

        // 0 is a value (CCTP domain 0 is Ethereum), not "unset": positive control for the refusals.
        _set("0");
        assertEq(helper.read(KEY), 0, "zero");
        _set("26");
        assertEq(helper.read(KEY), 26, "Arc testnet domain");
        _set("007");
        assertEq(helper.read(KEY), 7, "leading zeros");
        _set("4294967295");
        assertEq(helper.read(KEY), type(uint32).max, "uint32 max");

        // Above uint32, never narrowed: one past the maximum, a 10-digit and a 78-digit value (no uint256 overflow).
        _set("4294967296");
        vm.expectRevert(bytes(TOO_BIG));
        helper.read(KEY);
        _set("9999999999");
        vm.expectRevert(bytes(TOO_BIG));
        helper.read(KEY);
        _set("115792089237316195423570985008687907853269984665640564039457584007913129639936");
        vm.expectRevert(bytes(TOO_BIG));
        helper.read(KEY);

        // Malformed: anything but decimal digits, including forms vm.envUint would take (hex) or that look numeric.
        // (Not a trailing space: forge's env reader drops it before the script sees the value.) ":" and "/" sit just
        // above and below the digits, so they pin the range check; "2:" and "2_6" pin it after the first character.
        string[12] memory malformed = ["abc", "-1", "0x1a", " 3", "1e3", "3.0", "+3", "3,0", ":", "/", "2:", "2_6"];
        for (uint256 i = 0; i < malformed.length; i++) {
            _set(malformed[i]);
            vm.expectRevert(bytes(MALFORMED));
            helper.read(KEY);
        }

        // Blank counts as unset.
        _set("");
        vm.expectRevert(bytes(UNSET));
        helper.read(KEY);
    }

    function _set(string memory value) private {
        vm.setEnv(KEY, value);
    }
}

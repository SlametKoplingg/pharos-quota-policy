// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";

/// @title Deploy — QuotaPolicy + DemoTarget for the Track 1 demo run
/// @notice Deploys the policy + target and applies the DEMO-RUN config:
///         cooldown 5 s, max 10 txs/window, breaker threshold 900_000 gas
///         (armed, but above the planned ~390_000 spend of the full
///         strengthened run — see script/run-scenarios.mjs quota budget).
///         Voucher signer = deployer unless VOUCHER_SIGNER is set.
/// @dev Usage (Anvil fork test):
///      forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 \
///        --private-key <key> --broadcast
///      Usage (Atlantic, after the address pack arrives):
///      forge script script/Deploy.s.sol --rpc-url $ATLANTIC_RPC \
///        --private-key $DEPLOYER_KEY --broadcast
///      NEVER commit a real private key. Keys come from env only.
contract Deploy is Script {
    function run() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_KEY");
        address deployer = vm.addr(deployerKey);
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", deployer);

        vm.startBroadcast(deployerKey);

        QuotaPolicy policy = new QuotaPolicy();
        DemoTarget target = new DemoTarget();
        DemoTarget otherTarget = new DemoTarget(); // for the allowlist scenario

        // Demo-run config (see run-scenarios.mjs for the quota budget).
        policy.setAllowlist(address(target), DemoTarget.submit.selector, true);
        policy.setVoucherSigner(voucherSigner);
        policy.setCooldownSeconds(5);
        policy.setMaxTxPerWindow(10);
        policy.setBreakerThreshold(900_000);
        // LOW demo caps, set EXPLICITLY (the constructor defaults are the
        // higher production values — see GAS-REPORT.md). The proof run is
        // designed around these: daily 200_000 / cap 150_000 / budget
        // 1_000_000, planned spend 390_000 gas.
        policy.setDailyGasQuota(200_000);
        policy.setPerTxGasCap(150_000);
        policy.setGlobalBudget(1_000_000);

        vm.stopBroadcast();

        console.log("QuotaPolicy deployed to:", address(policy));
        console.log("DemoTarget deployed to:", address(target));
        console.log("DemoTarget2 deployed to:", address(otherTarget));
        console.log("Owner / voucher signer:", voucherSigner);
        console.log("dailyGasQuota:", policy.dailyGasQuota());
        console.log("perTxGasCap:", policy.perTxGasCap());
        console.log("globalBudget:", policy.globalBudget());
        console.log("maxTxPerWindow:", policy.maxTxPerWindow());
        console.log("cooldownSeconds:", policy.cooldownSeconds());
        console.log("breakerThreshold:", policy.breakerThreshold());
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";

/// @title Deploy — QuotaPolicy + DemoTarget for the Track 1 demo run
/// @notice Deploys the policy (wired to the SponsorRegistry) + target and
///         applies the DEMO-RUN config. Global budget / breaker threshold
///         are TOTALS split across 16 buckets, so they are pre-scaled x16
///         to keep the effective per-bucket limits (1M budget, 900k
///         breaker) the proof run was designed around. Cooldown is
///         epoch-granular and disabled for the demo (0).
/// @dev Env:
///        DEPLOYER_KEY        deployer/owner/voucher-signer key (required)
///        REGISTRY_ADDRESS    SponsorRegistry (default: Atlantic registry)
///        VOUCHER_SIGNER      optional, defaults to deployer
///        MAX_GAS_PRICE_WEI   registry cap, set BEFORE locking
///                            (default 2 gwei, per Code Cao's recommendation)
///        FUND_WEI            optional PROS to lock via fundAndLock
///                            (default 0 — deploy first, fund after review)
///      Usage (Atlantic):
///        forge script script/Deploy.s.sol --rpc-url $ATLANTIC_RPC \
///          --broadcast --with-gas-price 2000000000
///      NEVER commit a real private key. Keys come from env only.
contract Deploy is Script {
    address internal constant ATLANTIC_REGISTRY = 0x6971878D08a820dCd2ac83a879752788aDE4F6C5;

    function run() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_KEY");
        address deployer = vm.addr(deployerKey);
        address registry = vm.envOr("REGISTRY_ADDRESS", ATLANTIC_REGISTRY);
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", deployer);
        uint256 maxGasPrice = vm.envOr("MAX_GAS_PRICE_WEI", uint256(2 gwei));
        uint256 fundWei = vm.envOr("FUND_WEI", uint256(0));

        vm.startBroadcast(deployerKey);

        QuotaPolicy policy = new QuotaPolicy(registry);
        DemoTarget target = new DemoTarget();
        DemoTarget otherTarget = new DemoTarget(); // for the allowlist scenario

        // Demo-run config (see run-scenarios.mjs for the quota budget):
        // daily 200_000/epoch, per-tx cap 150_000, budget 16M total
        // (1M/bucket), max 10 txs/epoch, cooldown 0 epochs, breaker
        // 14.4M total (900k/bucket, above the planned ~390k spend).
        policy.setAllowlist(address(target), DemoTarget.submit.selector, true);
        if (voucherSigner != deployer) policy.setVoucherSigner(voucherSigner);
        policy.setCooldownEpochs(0);
        policy.setMaxTxPerWindow(10);
        policy.setBreakerThreshold(16 * 900_000);
        policy.setDailyGasQuota(200_000);
        policy.setPerTxGasCap(150_000);
        policy.setGlobalBudget(16 * 1_000_000);

        // Registry wiring: set the cap BEFORE any locking, or the cap
        // stays 0 and locked PROS can never sponsor.
        policy.setVaultMaxGasPrice(maxGasPrice);
        if (fundWei > 0) policy.fundAndLock{value: fundWei}();

        vm.stopBroadcast();

        (uint256 lockedWei, uint256 capWei, , ) = policy.vaultStatus();
        console.log("QuotaPolicy deployed to:", address(policy));
        console.log("DemoTarget deployed to:", address(target));
        console.log("DemoTarget2 deployed to:", address(otherTarget));
        console.log("Registry:", registry);
        console.log("Owner:", deployer);
        console.log("Voucher signer:", voucherSigner);
        console.log("currentEpoch:", policy.currentEpoch());
        console.log("dailyGasQuota:", policy.dailyGasQuota());
        console.log("perTxGasCap:", policy.perTxGasCap());
        console.log("globalBudget (total):", policy.globalBudget());
        console.log("bucketBudget:", policy.bucketBudget());
        console.log("maxTxPerWindow:", policy.maxTxPerWindow());
        console.log("cooldownEpochs:", policy.cooldownEpochs());
        console.log("breakerThreshold (total):", policy.breakerThreshold());
        console.log("vault maxGasPrice (wei):", capWei);
        console.log("vault locked (wei):", lockedWei);
    }
}

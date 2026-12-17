#!/usr/bin/env bash
# Creates a deployment from script/config/<deployment>.json. A deployment is created once; after
# that it is only upgraded (script/reconcile.sh). Run this again only for a fresh deployment.
#
#   script/deploy.sh <deployment> [--broadcast] [--verify] [--resume] [-- <extra forge script args>]
#
#   deployment   anvil | sepolia | sepolia-staging
#   (none)       dry run: simulates every tx against the RPC and writes nothing on chain
#   --broadcast  send the transactions
#   --verify     verify on the block explorer; off by default and NOT used on testnet
#   --resume     continue a previously interrupted broadcast
#
# Signing: DEPLOYER_PRIVATE_KEY from .env.<deployment>.
#
# A broadcast needs a clean tree, so the deployment matches a commit. Afterwards, for a deployment
# with a branch in its config, deployed/<deployment> points at HEAD here and on the remote.
set -euo pipefail
cd "$(dirname "$0")/.."
source script/lib/common.sh

usage() { sed -n '2,16p' "$0"; exit 1; }
[[ $# -ge 1 ]] || usage
use_deployment "$1"; shift

BROADCAST=0 VERIFY=0 RESUME=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --broadcast) BROADCAST=1 ;;
    --verify)    VERIFY=1 ;;
    --resume)    RESUME=1 ;;
    --)          shift; break ;;
    *)           echo "unknown flag $1" >&2; usage ;;
  esac
  shift
done
EXTRA=("$@")

SIGNER=()
[[ -z "$DEPLOYER_PRIVATE_KEY" ]] || SIGNER=(--private-key "$DEPLOYER_PRIVATE_KEY")

[[ $BROADCAST == 0 || "$CHAIN_ID" == "31337" ]] || require_clean_tree

export FOUNDRY_PROFILE=deploy
echo "deployment=$DEPLOYMENT chain=$CHAIN_ID broadcast=$BROADCAST verify=$VERIFY commit=$(git rev-parse HEAD)"

# Fresh build info is required by the upgrade-safety validator; the mock USDC artifacts come
# from the pinned Circle sources under vendor/usdc (its own Foundry project, see its foundry.toml)
# when the config leaves collateralToken zero.
forge clean
forge build
if [[ "$(jq -r .collateralToken "$CONFIG")" == "0x0000000000000000000000000000000000000000" ]]; then
  forge build --root vendor/usdc
fi
# The suite on the via-IR build that ships; test/deploy runs in CI's deploy-check job.
forge test --no-match-path 'test/deploy/*'

ARGS=(script/Deploy.s.sol --rpc-url "$RPC" "${SIGNER[@]}" "${EXTRA[@]}")
[[ $BROADCAST == 1 ]] && ARGS+=(--broadcast --slow)
[[ $VERIFY == 1 ]]    && ARGS+=(--verify)
[[ $RESUME == 1 ]]    && ARGS+=(--resume)
[[ $BROADCAST == 1 ]] || echo "dry run (no --broadcast): nothing will be sent"
forge script "${ARGS[@]}"

[[ $BROADCAST == 1 ]] || exit 0

# The registry's startBlock: the block of the first receipt, which only the broadcast knows.
START_BLOCK=$(cast to-dec "$(jq -r '.receipts[0].blockNumber' "broadcast/Deploy.s.sol/$CHAIN_ID/run-latest.json")")
jq --argjson b "$START_BLOCK" '.startBlock = $b' "$REGISTRY" > "$REGISTRY.tmp" && mv "$REGISTRY.tmp" "$REGISTRY"
echo "startBlock $START_BLOCK written to $REGISTRY"

if [[ -n "$BRANCH" ]]; then
  push_live_tag
  echo "commit $REGISTRY and update deployments/$DEPLOYMENT.md"
fi

#!/usr/bin/env bash
# Prints a deployment's live state as Markdown: the commit it runs (deployed/<deployment>) and each
# contract's proxy and current implementation, read from the chain.
#
#   script/status.sh <deployment>
set -euo pipefail
cd "$(dirname "$0")/.."
source script/lib/common.sh

[[ $# -eq 1 ]] || { sed -n '2,5p' "$0"; exit 1; }
use_deployment "$1"
[[ -f "$REGISTRY" ]] || die "no registry at $REGISTRY"

IMPL_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
echo "### $DEPLOYMENT"
echo
echo "Chain $CHAIN_ID. Live commit \`$(live_commit)\`."
echo
echo "| Contract | Proxy | Implementation |"
echo "| --- | --- | --- |"
for name in MarketRegistry PositionManager AccountManager Margin TradeExecutor LiquidationExecutor AccountExecutor LPEquity; do
  proxy=$(jq -r ".contracts.$name.proxy" "$REGISTRY")
  impl=$(cast parse-bytes32-address "$(cast storage "$proxy" "$IMPL_SLOT" --rpc-url "$RPC")")
  echo "| $name | \`$proxy\` | \`$impl\` |"
done

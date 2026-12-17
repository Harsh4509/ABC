#!/usr/bin/env bash
# Regenerates abi/ from the compiled contracts. CI fails if the committed files are stale.
set -euo pipefail
cd "$(dirname "$0")/.."

CONTRACTS=(TradeExecutor AccountExecutor LiquidationExecutor Margin PositionManager MarketRegistry AccountManager LPEquity)

rm -rf abi && mkdir -p abi
for c in "${CONTRACTS[@]}"; do
  forge inspect "$c" abi --json > "abi/$c.json"
done

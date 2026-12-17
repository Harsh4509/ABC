#!/usr/bin/env bash
# Brings a deployment to this checkout: upgrades the contracts whose bytecode differs from the live
# implementations, runs pending migrations and lists markets appended to the config.
#
#   script/reconcile.sh <deployment>              dry run: simulate everything, send nothing, no keys
#   script/reconcile.sh <deployment> --broadcast  deploy: dry run, send, then move and push the tag
#
#   deployment   sepolia (from main) | sepolia-staging (from stage)
#
# The live commit is the deployed/<deployment> tag. Storage layouts are validated against it, and
# migrations it already contains count as applied. --broadcast runs only from a clean checkout of
# the remote head of the deployment's branch, takes DEPLOYER_PRIVATE_KEY and OPERATOR_PRIVATE_KEY
# from .env.<deployment>, and afterwards points deployed/<deployment> at HEAD and pushes it.
set -euo pipefail
cd "$(dirname "$0")/.."
source script/lib/common.sh
source script/lib/reference-build.sh

usage() { sed -n '2,13p' "$0"; exit 1; }
[[ $# -ge 1 ]] || usage
use_deployment "$1"; shift
MODE=dry-run
case "${1:-}" in
  "")          ;;
  --broadcast) MODE=broadcast ;;
  *)           usage ;;
esac

[[ -f "$REGISTRY" ]] || die "no registry at $REGISTRY; a deployment is created with script/deploy.sh"
if [[ $MODE == broadcast ]]; then
  [[ -n "$DEPLOYER_PRIVATE_KEY" && -n "$OPERATOR_PRIVATE_KEY" ]] \
    || die "--broadcast needs DEPLOYER_PRIVATE_KEY and OPERATOR_PRIVATE_KEY in .env.$DEPLOYMENT"
  require_branch_head
  fetch_live_tag
fi
LIVE=$(live_commit)
echo "deployment=$DEPLOYMENT chain=$CHAIN_ID live=$LIVE head=$(git rev-parse HEAD) mode=$MODE"

# Migrations in this checkout that the live commit does not have, oldest first.
migrations_in() { grep -E '^[0-9]{4}-.*\.s\.sol$' | sort || true; }
PENDING=$(comm -13 \
  <(git ls-tree --name-only "$LIVE" script/migrations/ | sed 's#.*/##' | migrations_in) \
  <(find script/migrations -maxdepth 1 -type f | sed 's#.*/##' | migrations_in) | paste -sd, -)
export MIGRATIONS="$PENDING"

# The reference layout is only needed when some contract can differ from the live commit.
if git diff --quiet "$LIVE" -- src lib foundry.toml foundry.lock remappings.txt; then
  echo "no source change since the live commit; skipping the reference build"
  unset REFERENCE_BUILD_INFO_DIR
else
  build_reference "$LIVE" reference-build-info
  export REFERENCE_BUILD_INFO_DIR=reference-build-info
fi

export FOUNDRY_PROFILE=deploy
forge clean
forge build --quiet
# The suite on the via-IR build that ships; test/deploy runs in CI's deploy-check job.
forge test --no-match-path 'test/deploy/*'

LOG="$(mktemp)"
run() {
  set +e
  forge script script/Reconcile.s.sol --rpc-url "$RPC" "$@" 2>&1 | tee "$LOG"
  local status=${PIPESTATUS[0]}
  set -e
  if [[ $status != 0 ]] && grep -qE "is not upgrade safe|Upgrade safety validation failed|storage layout" "$LOG"; then
    echo "::error::The storage layout check failed against the live commit $LIVE. This change cannot be an upgrade; it needs a fresh deployment of $DEPLOYMENT (script/README.md, Fresh deployments)."
  fi
  if [[ $status != 0 ]] && grep -q "MissingLPEquity" "$LOG"; then
    echo "::error::deployments/$DEPLOYMENT.json has no LPEquity. An upgrade cannot add a proxy; it needs a fresh deployment of $DEPLOYMENT (script/README.md, Fresh deployments)."
  fi
  return "$status"
}

echo "== dry run =="
run

if [[ $MODE == broadcast ]]; then
  echo "== broadcast =="
  run --broadcast --slow --private-keys "$DEPLOYER_PRIVATE_KEY" --private-keys "$OPERATOR_PRIVATE_KEY"
  push_live_tag
  script/status.sh "$DEPLOYMENT"
fi

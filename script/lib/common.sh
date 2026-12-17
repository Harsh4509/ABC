# shellcheck shell=bash
# Shared by the deploy wrappers. Source it from the repo root.

die() { echo "error: $*" >&2; exit 1; }

# The remote whose branches and deployed/<name> tags count. Overridable for tests.
DEPLOY_REMOTE="${DEPLOY_REMOTE:-origin}"

# load_env_file <file> [nokeys]: loads KEY=value lines without overriding variables that are already
# set, so one-off overrides on the command line win over the files. With "nokeys", variables whose
# name ends in PRIVATE_KEY are skipped: keys come only from the deployment's own file.
load_env_file() {
  local file="$1" nokeys="${2:-}" line key
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
    key="${BASH_REMATCH[2]}"
    [[ -z "$nokeys" || ! "$key" =~ PRIVATE_KEY$ ]] || continue
    [[ -z "${!key+x}" ]] || continue
    eval "export ${line#export }"
  done < "$file"
}

# use_deployment <name>: sets DEPLOYMENT, CONFIG, REGISTRY, CHAIN_ID, BRANCH, RPC and the two keys.
#   Keys come from .env.<name> only; .env supplies the shared settings such as RPC URLs.
# shellcheck disable=SC2034 # the globals are read by the scripts that source this file
use_deployment() {
  DEPLOYMENT="$1"
  export DEPLOYMENT
  CONFIG="script/config/$DEPLOYMENT.json"
  REGISTRY="deployments/$DEPLOYMENT.json"
  [[ -f "$CONFIG" ]] || die "no config at $CONFIG"
  load_env_file ".env.$DEPLOYMENT"
  load_env_file .env nokeys
  CHAIN_ID=$(jq -r .chainId "$CONFIG")
  BRANCH=$(jq -r '.branch // empty' "$CONFIG")
  case "$CHAIN_ID" in
    31337)  RPC="${ANVIL_RPC_URL:-http://127.0.0.1:8545}" ;;
    421614) RPC="${ARBITRUM_SEPOLIA_RPC_URL:?set ARBITRUM_SEPOLIA_RPC_URL}" ;;
    *)      die "no RPC known for chain $CHAIN_ID" ;;
  esac
  DEPLOYER_PRIVATE_KEY="${DEPLOYER_PRIVATE_KEY:-}"
  OPERATOR_PRIVATE_KEY="${OPERATOR_PRIVATE_KEY:-}"
}

require_clean_tree() {
  [[ -z "$(git status --porcelain)" ]] || die "the tree has uncommitted or untracked changes; commit or stash them first"
}

# require_branch_head: the deployment may only run what its branch holds, so a broadcast refuses
# unless the tree is clean and HEAD is the remote head of the deployment's branch.
require_branch_head() {
  [[ -n "$BRANCH" ]] || die "$CONFIG has no branch; $DEPLOYMENT is not deployed from a branch"
  require_clean_tree
  git fetch --quiet "$DEPLOY_REMOTE" "$BRANCH" || die "cannot fetch $DEPLOY_REMOTE/$BRANCH"
  local head remote_head
  head=$(git rev-parse HEAD)
  remote_head=$(git rev-parse FETCH_HEAD)
  [[ "$head" == "$remote_head" ]] \
    || die "HEAD $head is not $DEPLOY_REMOTE/$BRANCH ($remote_head); check out $BRANCH and pull"
}

# fetch_live_tag: replaces the local deployed/<name> with the remote one, which is the record.
fetch_live_tag() {
  git fetch --quiet --force "$DEPLOY_REMOTE" "refs/tags/deployed/$DEPLOYMENT:refs/tags/deployed/$DEPLOYMENT" \
    || die "cannot fetch deployed/$DEPLOYMENT from $DEPLOY_REMOTE"
}

# push_live_tag: points deployed/<name> at HEAD here and on the remote.
push_live_tag() {
  git tag -f "deployed/$DEPLOYMENT" HEAD > /dev/null
  git push --quiet -f "$DEPLOY_REMOTE" "refs/tags/deployed/$DEPLOYMENT" \
    || die "the deployment went through but pushing deployed/$DEPLOYMENT failed; push it by hand: git push -f $DEPLOY_REMOTE refs/tags/deployed/$DEPLOYMENT"
  echo "deployed/$DEPLOYMENT -> $(git rev-parse HEAD), pushed to $DEPLOY_REMOTE"
}

# live_commit: the commit the deployment runs, from the deployed/<name> tag.
live_commit() {
  git rev-parse --verify --quiet "refs/tags/deployed/$DEPLOYMENT^{commit}" \
    || die "no deployed/$DEPLOYMENT tag; run git fetch --tags, or tag the live commit"
}

# shellcheck shell=bash
# build_reference <commit> <out-dir>: compiles <commit> in a throwaway worktree and copies its
# build info to <out-dir>, the reference the upgrade validator compares storage layouts against.
# Source it from the repo root.
build_reference() {
  local commit="$1" out="$2" worktree
  worktree="$(mktemp -d)/ref"
  echo "building reference storage layout from $commit"
  git worktree add --quiet --detach "$worktree" "$commit"
  # Each submodule is cloned from this checkout at the commit's pinned revision, not from GitHub:
  # a fresh network clone of the OpenZeppelin repos takes minutes. Plain clones, not
  # `git submodule`, because a linked worktree shares .git/config with this checkout and
  # `submodule init` would rewrite its submodule URLs.
  local path rev
  for path in $(git -C "$worktree" config --file .gitmodules --get-regexp 'submodule\..*\.path' | awk '{print $2}'); do
    rev=$(git -C "$worktree" ls-tree HEAD "$path" | awk '{print $3}')
    rm -rf "${worktree:?}/$path"
    git clone --quiet --shared --no-checkout "$PWD/$path" "$worktree/$path"
    git -C "$worktree/$path" checkout --quiet "$rev"
  done
  # Explicit flags instead of the deploy profile so commits that predate the profile still produce
  # what the validator reads: build info, AST and the storage layout.
  (cd "$worktree" && forge build --quiet --build-info --ast --extra-output storageLayout)
  rm -rf "$out" && cp -R "$worktree/out/build-info" "$out"
  git worktree remove --force "$worktree"
}

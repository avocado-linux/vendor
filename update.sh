#!/bin/bash
# Sync Avocado vendored repositories (AVRs) from their upstreams to their origins.
#
# Usage:
#   ./update.sh                      # update all submodules
#   ./update.sh meta-tegra bitbake   # update specific submodules
#   ./update.sh -f                   # force-push upstream-tracking branches
#   ./update.sh --prune-origin       # also delete mirror branches deleted upstream
#   ./update.sh --no-prune           # keep local branches deleted upstream
#
# For each submodule this mirrors every upstream branch to a local branch, pushes those to
# origin, then rebases any `<base>-avocado` patch branch onto upstream/<base> and force-pushes
# it. Submodule HEAD is restored afterwards so the superproject sees no spurious gitlink churn.

set -uo pipefail

FORCE_PUSH=0
PRUNE_LOCAL=1
PRUNE_ORIGIN=0
REQUESTED=()

for arg in "$@"; do
  case "$arg" in
    -f|--force)     FORCE_PUSH=1 ;;
    --prune-origin) PRUNE_ORIGIN=1 ;;
    --no-prune)     PRUNE_LOCAL=0 ;;
    -h|--help)      sed -n '2,14p' "$0"; exit 0 ;;
    -*)             echo "[ERROR] Unknown flag: $arg"; exit 1 ;;
    *)              REQUESTED+=("$arg") ;;
  esac
done

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

if ! git submodule status >/dev/null 2>&1; then
  echo "[ERROR] Not in a git repository with submodules."
  exit 1
fi

if git submodule status | grep -q '^-'; then
  echo "Initializing submodules..."
  git submodule update --init --recursive
fi

# A branch is safe to delete only when its tip is still reachable from some upstream ref, so
# deleting it drops no commits. Branches carrying unique work (upstream WIP that was deleted,
# or anything Avocado authored) are reported and retained instead.
is_lossless() {
  local sm="$1" ref="$2" tip n
  tip="$(git -C "$sm" rev-parse --verify -q "$ref")" || return 1
  n="$(git -C "$sm" rev-list --count "$tip" --not --remotes=upstream 2>/dev/null)" || return 1
  [ "$n" = "0" ]
}

update_submodule() {
  local sm="$1"
  local orig_head="" restore upstream_branches branch remote_branch
  local -a to_push=() retained=()

  echo "========================================="
  echo "Updating $sm"

  if ! git -C "$sm" remote get-url upstream >/dev/null 2>&1; then
    echo "[WARNING] No 'upstream' remote in '$sm' — run ./setup-submodules.sh $sm. Skipping."
    return 0
  fi

  # Never reset over uncommitted work.
  if [ -n "$(git -C "$sm" status --porcelain 2>/dev/null)" ]; then
    echo "[ERROR] '$sm' has a dirty worktree. Commit or stash first. Skipping."
    return 1
  fi

  # Remember where HEAD was so the superproject gitlink does not drift to whichever branch
  # this loop happens to finish on.
  if orig_head="$(git -C "$sm" symbolic-ref --quiet --short HEAD 2>/dev/null)"; then
    restore="$orig_head"
  else
    restore="$(git -C "$sm" rev-parse HEAD)"
  fi

  if ! git -C "$sm" remote update --prune; then
    echo "[ERROR] Remote update failed in '$sm'."
    return 1
  fi

  upstream_branches="$(git -C "$sm" for-each-ref --format='%(refname:lstrip=3)' \
    refs/remotes/upstream | grep -v '^HEAD$')"
  if [ -z "$upstream_branches" ]; then
    echo "[WARNING] No upstream branches found in '$sm'."
    return 0
  fi

  # Mirror every upstream branch to a local branch of the same name.
  while IFS= read -r branch; do
    [ -z "$branch" ] && continue
    remote_branch="upstream/$branch"
    if git -C "$sm" show-ref --verify --quiet "refs/heads/$branch"; then
      if [ "$branch" = "$orig_head" ]; then
        # `branch -f` refuses to move the checked-out branch; the worktree is known clean.
        git -C "$sm" reset --hard --quiet "$remote_branch" \
          || { echo "[WARNING] Could not reset '$branch' in '$sm'."; continue; }
      else
        git -C "$sm" branch -f "$branch" "$remote_branch" >/dev/null 2>&1 \
          || { echo "[WARNING] Could not reset '$branch' in '$sm'."; continue; }
      fi
    else
      git -C "$sm" branch "$branch" "$remote_branch" >/dev/null 2>&1 \
        || { echo "[WARNING] Could not create '$branch' in '$sm'."; continue; }
    fi
    to_push+=("refs/heads/$branch:refs/heads/$branch")
  done <<< "$upstream_branches"

  # Push only the upstream-tracking branches, so unrelated local branches are never published.
  if [ ${#to_push[@]} -gt 0 ]; then
    local -a push_args=(push origin)
    [ "$FORCE_PUSH" -eq 1 ] && push_args+=(--force)
    if ! git -C "$sm" "${push_args[@]}" "${to_push[@]}"; then
      echo "[ERROR] Failed to push upstream branches for '$sm'."
      [ "$FORCE_PUSH" -eq 0 ] && echo "[HINT] Upstream may have rewritten history; retry with -f."
      git -C "$sm" switch --quiet "$restore" 2>/dev/null || git -C "$sm" checkout --quiet "$restore" 2>/dev/null
      return 1
    fi
  fi

  # Rebase Avocado patch branches onto their refreshed upstream base.
  local avocado_branch base_branch
  while IFS= read -r avocado_branch; do
    [ -z "$avocado_branch" ] && continue
    base_branch="${avocado_branch%-avocado}"
    if ! git -C "$sm" show-ref --verify --quiet "refs/remotes/upstream/$base_branch"; then
      echo "[WARNING] No upstream '$base_branch' for '$avocado_branch' in '$sm', skipping rebase."
      continue
    fi
    echo "Rebasing '$avocado_branch' onto 'upstream/$base_branch'..."
    if git -C "$sm" show-ref --verify --quiet "refs/heads/$avocado_branch"; then
      git -C "$sm" switch --quiet "$avocado_branch" && \
        git -C "$sm" reset --hard --quiet "origin/$avocado_branch"
    else
      git -C "$sm" switch --quiet -c "$avocado_branch" "origin/$avocado_branch"
    fi
    if ! git -C "$sm" rebase "upstream/$base_branch"; then
      echo "[ERROR] Rebase of '$avocado_branch' failed in '$sm'. Resolve, then 'git rebase --continue'."
      echo "[ERROR] Or 'git -C $sm rebase --abort' to cancel."
      return 1
    fi
    if ! git -C "$sm" push origin "$avocado_branch" --force; then
      echo "[ERROR] Failed to push rebased '$avocado_branch' in '$sm'."
      return 1
    fi
  done <<< "$(git -C "$sm" for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin \
    | grep -E -- '-avocado$')"

  # HEAD may have moved to a patch branch during the rebase step; put it back first so the
  # branch we were on is never a deletion target.
  git -C "$sm" switch --quiet "$restore" 2>/dev/null || git -C "$sm" checkout --quiet "$restore" 2>/dev/null

  # Prune branches upstream has deleted. Patch branches are Avocado-owned and never pruned.
  if [ "$PRUNE_LOCAL" -eq 1 ] || [ "$PRUNE_ORIGIN" -eq 1 ]; then
    local b
    while IFS= read -r b; do
      [ -z "$b" ] && continue
      case "$b" in *-avocado) continue ;; esac
      git -C "$sm" show-ref --verify --quiet "refs/remotes/upstream/$b" && continue
      if ! is_lossless "$sm" "refs/heads/$b"; then
        retained+=("$b")
        continue
      fi
      [ "$PRUNE_LOCAL" -eq 1 ] && git -C "$sm" branch -D "$b" >/dev/null 2>&1 \
        && echo "  pruned local: $b"
      if [ "$PRUNE_ORIGIN" -eq 1 ] && git -C "$sm" show-ref --verify --quiet "refs/remotes/origin/$b"; then
        git -C "$sm" push origin --delete "$b" >/dev/null 2>&1 \
          && echo "  pruned origin: $b"
      fi
    done <<< "$(git -C "$sm" for-each-ref --format='%(refname:lstrip=2)' refs/heads)"

    if [ ${#retained[@]} -gt 0 ]; then
      echo "  [NOTE] ${#retained[@]} branch(es) gone upstream but holding unique commits — retained:"
      printf '           %s\n' "${retained[@]}"
    fi
  fi

  echo "Successfully updated '$sm'."
  return 0
}

# Resolve the submodule list.
mapfile -t ALL_SM < <(git submodule --quiet foreach 'echo $sm_path')
if [ ${#REQUESTED[@]} -gt 0 ]; then
  TARGETS=()
  for want in "${REQUESTED[@]}"; do
    found=0
    for sm in "${ALL_SM[@]}"; do
      [ "$sm" = "$want" ] && { TARGETS+=("$want"); found=1; break; }
    done
    [ $found -eq 0 ] && echo "[WARNING] Unknown submodule: $want (skipping)"
  done
  echo "Updating specific submodules: ${TARGETS[*]}"
else
  TARGETS=("${ALL_SM[@]}")
  echo "Updating all ${#TARGETS[@]} submodules..."
fi
[ ${#TARGETS[@]} -eq 0 ] && { echo "[ERROR] Nothing to update."; exit 1; }

[ "$FORCE_PUSH" -eq 1 ]   && echo "Force push enabled."
[ "$PRUNE_ORIGIN" -eq 1 ] && echo "Origin pruning enabled."
[ "$PRUNE_LOCAL" -eq 0 ]  && echo "Pruning disabled."

# Iterate here rather than via `git submodule foreach`, which aborts the whole walk on the
# first non-zero exit and would leave later submodules untouched.
FAILED=()
for sm in "${TARGETS[@]}"; do
  update_submodule "$sm" || FAILED+=("$sm")
done

echo
echo "========================================="
echo "Update Summary:"
echo "  Requested: ${#TARGETS[@]}"
echo "  Succeeded: $(( ${#TARGETS[@]} - ${#FAILED[@]} ))"
echo "  Failed:    ${#FAILED[@]}"
if [ ${#FAILED[@]} -gt 0 ]; then
  printf '    - %s\n' "${FAILED[@]}"
  exit 1
fi

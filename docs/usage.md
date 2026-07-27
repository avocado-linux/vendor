# Usage

## Setup

Idempotently ensure all submodules are initialized and configured.

```bash
# Setup all submodules.
./setup-submodules.sh

# Setup some submodules.
./setup-submodules.sh submodule-one submodule-n
```

## Vendor

Vendor a repository by specifying the upstream URL. The empty remote origin must already have been
created manually.

```bash
./vendor-repo.sh ssh://hostname/owner/repo.git
```

## Update

Update all or some vendored repositories by pulling from upstream and pushing to origin. Note the
pull will update your local submodules and the push will update the origin remote.

```bash
# Update all vendored repositories.
./update.sh

# Update some vendored repositories.
./update.sh submodule-one submodule-n
```

Each submodule is mirrored branch-for-branch from `upstream`, then any `<base>-avocado` patch
branch is rebased onto `upstream/<base>` and force-pushed. Submodule `HEAD` is restored when
done, so updating does not churn the superproject's gitlinks.

### Flags

| Flag | Effect |
| --- | --- |
| `-f`, `--force` | Force-push the upstream-tracking branches. Needed whenever upstream rewrites a branch (`*-next` branches routinely do), otherwise those pushes are rejected. |
| `--prune-origin` | Also delete branches from the origin mirror once upstream deletes them. |
| `--no-prune` | Keep local branches that upstream has deleted. |

Pruning only ever removes a branch whose tip is still reachable from some upstream ref, so no
commits are lost. A branch that upstream deleted but which carries unique commits — upstream WIP,
or anything Avocado authored — is reported as retained and left alone. `<base>-avocado` patch
branches are never pruned.

A dirty submodule worktree is reported and skipped rather than reset, and one failing submodule
no longer aborts the rest of the run.

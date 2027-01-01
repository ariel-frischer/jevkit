#!/usr/bin/env bash
set -euo pipefail

BRANCH="${1:?Usage: worktree-setup.sh <branch-name> [base-branch]}"
BASE="${2:-dev}"
REPO_ROOT="$(dirname "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --path-format=absolute --git-common-dir)")"
WORKTREE_DIR="$REPO_ROOT/.worktrees/$BRANCH"

# Serialize setup for this branch before testing the destination or writing to it.
guard_worktree() {
  local root=$1 branch=$2 path part common key
  local -a parts
  [[ $BASE != -* ]] || { echo "Invalid worktree base" >&2; return 1; }
  git check-ref-format "refs/heads/$branch" >/dev/null || return 1
  git check-ref-format --branch "$branch" >/dev/null || return 1
  root=$(cd "$root" && pwd -P)
  common=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)
  [[ $common == "$root/.git" ]] || { echo "Expected the primary checkout" >&2; return 1; }
  key=$(printf '%s' "$branch" | git hash-object --stdin)
  exec 9>>"$common/worktree-setup-$key.lock"
  flock -w 120 9 || { echo "Worktree setup busy" >&2; return 1; }
  path=$root
  IFS=/ read -ra parts <<< ".worktrees/$branch"
  for part in "${parts[@]}"; do
    path+=/$part
    [[ ! -L $path ]] || { echo "symlink boundary is not allowed: $path" >&2; return 1; }
    if [[ $path != "$root/.worktrees/$branch" && ( -e $path/.git || -L $path/.git ) ]]; then
      echo "Refusing nested checkout: $path" >&2
      return 1
    fi
  done
  [[ -e $path ]] || return 0
  if [[ ! -f $path/.git || -L $path/.git ||
        $(git -C "$path" rev-parse --show-toplevel) != "$path" ||
        $(git -C "$path" rev-parse --path-format=absolute --git-common-dir) != "$common" ||
        $(git -C "$path" symbolic-ref -q HEAD) != "refs/heads/$branch" ]] ||
     ! git -C "$root" worktree list --porcelain -z | grep -zFx "worktree $path" >/dev/null; then
    echo "path is not a registered worktree for this branch: $path" >&2
    return 1
  fi
  if [[ -L $path/.beads && ! $path/.beads -ef $root/.beads ]]; then
    echo "Refusing unrelated Beads link" >&2
    return 1
  fi
}
guard_worktree "$REPO_ROOT" "$BRANCH"

# Paths that live only in the main checkout and must never be copied into a
# worktree (large, local-only media and tooling).
EXCLUDE_DIRS=(video node_modules target .dolt)

sync_agent_context() (
  # Stage complete directories. Never follow links or merge into existing edits.
  set -euo pipefail
  local src=$1 dst=$2 path stage
  cd "$src"
  stage=$(mktemp -d "$dst/.context.XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  for path in skills .agents .opencode .claude; do
    [[ -d $path && ! -L $path && ! -e $dst/$path && ! -L $dst/$path ]] || continue
    find "$path" \( -name .git -o -name .beads -o -name '.env*' -o -name '.dolt' \
      -o -name .codegraph -o -name node_modules -o -name .venv -o -name venv \
      -o -name video -o -name build -o -name dist -o -name target -o -name .next -o -name .cache \
      -o -name .pytest_cache -o -name .ruff_cache -o -name .mypy_cache \
      -o -name .ssh -o -name .aws -o -name .gnupg -o -name 'id_*' -o -name '*.pem' -o -name '*.key' -o -name .npmrc -o -name .netrc \
      -o -iname '*secret*' -o -iname '*credential*' -o -name auth.json -o -name 'settings.local.json' \
      \) -prune -o \( -type d -o -type f \) -print0 |
      tar --null --no-recursion -T - -cf - | tar -xf - -C "$stage"
    mv -nT -- "$stage/$path" "$dst/$path"
  done
)

link_beads_db() {
  local src_root="$1"
  local dst_root="$2"

  [ -e "$src_root/.beads" ] || return 0

  [ -L "$dst_root/.beads" ] && return 0

  if [ -e "$dst_root/.beads" ]; then
    if [ -n "$(git -C "$dst_root" ls-files -- .beads)" ]; then
      echo "worktree .beads is tracked by git; preserving repo choice" >&2
      return 0
    fi
    echo "error: $dst_root/.beads is a separate copy of the beads database." >&2
    echo "inspect it, remove it, and rerun to link $src_root/.beads" >&2
    exit 1
  fi

  echo "linking canonical beads database: .beads" >&2
  ln -s "$src_root/.beads" "$dst_root/.beads"
}

link_codegraph_index() {
  local src_root="$1"
  local dst_root="$2"

  [ -e "$src_root/.codegraph" ] || return 0

  if [ -L "$dst_root/.codegraph" ]; then
    local target
    target="$(readlink "$dst_root/.codegraph")"
    if [ "$target" = "$src_root/.codegraph" ]; then
      return 0
    fi
    echo "codegraph index symlink exists, preserving: $dst_root/.codegraph -> $target" >&2
    return 0
  fi

  if [ -e "$dst_root/.codegraph" ]; then
    echo "codegraph index exists, preserving: $dst_root/.codegraph" >&2
    return 0
  fi

  echo "linking shared CodeGraph index: .codegraph" >&2
  ln -s "$src_root/.codegraph" "$dst_root/.codegraph"
}

exclude_local_worktree_paths() {
  local dst_root="$1"
  local exclude_file

  exclude_file="$(cd "$dst_root" && git rev-parse --git-path info/exclude)"
  mkdir -p "$(dirname "$exclude_file")"

  for d in .beads .codegraph "${EXCLUDE_DIRS[@]}"; do
    grep -qxF "$d" "$exclude_file" 2>/dev/null || printf "%s\n" "$d" >>"$exclude_file"
  done
}

cd "$REPO_ROOT"
mkdir -p "$(dirname "$WORKTREE_DIR")"

if [ -d "$WORKTREE_DIR" ]; then
  echo "worktree already exists: $WORKTREE_DIR" >&2
else
  git worktree add "$WORKTREE_DIR" -b "$BRANCH" "$BASE" 2>/dev/null || \
    git worktree add "$WORKTREE_DIR" "$BRANCH"
fi

link_beads_db "$REPO_ROOT" "$WORKTREE_DIR"
link_codegraph_index "$REPO_ROOT" "$WORKTREE_DIR"
exclude_local_worktree_paths "$WORKTREE_DIR"
sync_agent_context "$REPO_ROOT" "$WORKTREE_DIR"

echo "$WORKTREE_DIR"

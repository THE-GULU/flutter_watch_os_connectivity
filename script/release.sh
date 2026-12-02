#!/usr/bin/env bash
#
# release.sh - bump the plugin version following the git-flow release practice.
#
# Usage:
#   script/release.sh <major|minor|patch|X.Y.Z> [--dry-run] [--no-push] [--yes] [--edit]
#
# Flow (equivalent to `git flow release start/finish`, without needing git-flow):
#   1. Verify: on `develop`, clean working tree, develop in sync with origin,
#      origin/master is already contained in develop, tag does not exist yet.
#   2. Create `release/X.Y.Z` from develop.
#   3. Bump `version:` in pubspec.yaml and `s.version` in the iOS podspec,
#      prepend a CHANGELOG.md section generated from conventional commits
#      since the previous release (last tag, or last commit touching `version:`).
#   4. Commit `chore(release): X.Y.Z`.
#   5. Merge (--no-ff) into `master`, create annotated tag `vX.Y.Z` on master.
#   6. Merge the tag back (--no-ff) into `develop`, delete the release branch.
#   7. Push develop, master and the tag together (atomic) unless --no-push.
#
# Nothing touches master/develop until step 5, so aborting earlier only needs
# `git checkout develop && git branch -D release/X.Y.Z`.
#
# Options:
#   --dry-run  Print the next version and the changelog section, change nothing.
#   --no-push  Do everything locally; push manually afterwards.
#   --yes      Skip the confirmation prompt.
#   --edit     Open CHANGELOG.md in $EDITOR before committing the release.

set -euo pipefail

MAIN_BRANCH="master"
DEV_BRANCH="develop"
REMOTE="origin"
TAG_PREFIX="v"
PUBSPEC="pubspec.yaml"
CHANGELOG="CHANGELOG.md"

info() { echo "[INFO]: $*"; }
warn() { echo "[WARN]: $*" >&2; }
die()  { echo "[ERROR]: $*" >&2; exit 1; }

usage() {
  sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

# ---------------------------------------------------------------- arguments --
BUMP=""
DRY_RUN=false
PUSH=true
ASSUME_YES=false
EDIT=false

for arg in "$@"; do
  case "$arg" in
    -h|--help) usage 0 ;;
    --dry-run) DRY_RUN=true ;;
    --no-push) PUSH=false ;;
    --yes|-y)  ASSUME_YES=true ;;
    --edit)    EDIT=true ;;
    -*)        die "Unknown option: $arg" ;;
    *)
      [ -z "$BUMP" ] || die "Only one version argument allowed"
      BUMP="$arg"
      ;;
  esac
done
[ -n "$BUMP" ] || usage 1

if [[ ! "$BUMP" =~ ^(major|minor|patch)$ && ! "$BUMP" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  die "Version must be major, minor, patch or an explicit X.Y.Z (got: $BUMP)"
fi

# Run from the repo root regardless of where the script was invoked.
cd "$(git rev-parse --show-toplevel)"

PODSPEC=$(ls ios/*.podspec 2>/dev/null | head -n 1 || true)
[ -f "$PUBSPEC" ]  || die "$PUBSPEC not found"
[ -f "$CHANGELOG" ] || die "$CHANGELOG not found"
[ -n "$PODSPEC" ]  || die "No podspec found in ios/"

# ------------------------------------------------------------ version maths --
CURRENT=$(awk '/^version:/ {print $2}' "$PUBSPEC" | cut -d+ -f1)
[[ "$CURRENT" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "Cannot parse current version: '$CURRENT'"
MAJOR=${BASH_REMATCH[1]}
MINOR=${BASH_REMATCH[2]}
PATCH=${BASH_REMATCH[3]}

case "$BUMP" in
  major) NEW="$((MAJOR + 1)).0.0" ;;
  minor) NEW="$MAJOR.$((MINOR + 1)).0" ;;
  patch) NEW="$MAJOR.$MINOR.$((PATCH + 1))" ;;
  *)     NEW="$BUMP" ;;
esac

# Reject explicit versions that are not strictly greater than the current one.
HIGHEST=$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
if [ "$NEW" = "$CURRENT" ] || [ "$HIGHEST" != "$NEW" ]; then
  die "New version $NEW must be greater than current version $CURRENT"
fi

TAG="${TAG_PREFIX}${NEW}"
RELEASE_BRANCH="release/${NEW}"

# ---------------------------------------------------------------- pre-flight --
info "Fetching $REMOTE"
git fetch "$REMOTE" --tags --prune

BRANCH=$(git branch --show-current)
[ "$BRANCH" = "$DEV_BRANCH" ] || die "Run from '$DEV_BRANCH' (currently on '$BRANCH')"

if [ -n "$(git status --porcelain)" ]; then
  die "Working tree is not clean. Commit or stash your changes first."
fi

if git rev-parse --verify --quiet "refs/remotes/$REMOTE/$DEV_BRANCH" >/dev/null; then
  LOCAL=$(git rev-parse "$DEV_BRANCH")
  REMOTE_SHA=$(git rev-parse "$REMOTE/$DEV_BRANCH")
  if [ "$LOCAL" != "$REMOTE_SHA" ]; then
    if git merge-base --is-ancestor "$REMOTE_SHA" "$LOCAL"; then
      warn "$DEV_BRANCH has unpushed commits; they will be pushed with the release."
    else
      die "$DEV_BRANCH is behind or diverged from $REMOTE/$DEV_BRANCH. Pull first."
    fi
  fi
else
  warn "$REMOTE/$DEV_BRANCH does not exist yet; it will be created on push."
fi

git rev-parse --verify --quiet "refs/heads/$MAIN_BRANCH" >/dev/null \
  || die "Local branch '$MAIN_BRANCH' does not exist"

if git rev-parse --verify --quiet "refs/remotes/$REMOTE/$MAIN_BRANCH" >/dev/null; then
  git merge-base --is-ancestor "$REMOTE/$MAIN_BRANCH" "$DEV_BRANCH" \
    || die "$REMOTE/$MAIN_BRANCH has commits not in $DEV_BRANCH (e.g. an unmerged hotfix). Merge it into $DEV_BRANCH first."
  # Make local master match the remote so the release merges onto the right base.
  git merge-base --is-ancestor "$MAIN_BRANCH" "$REMOTE/$MAIN_BRANCH" \
    || die "Local $MAIN_BRANCH has commits not on $REMOTE/$MAIN_BRANCH. Resolve before releasing."
fi

git rev-parse --verify --quiet "refs/tags/$TAG" >/dev/null && die "Tag $TAG already exists"
git rev-parse --verify --quiet "refs/heads/$RELEASE_BRANCH" >/dev/null && die "Branch $RELEASE_BRANCH already exists"

# ----------------------------------------------------------- changelog notes --
# Previous release point: newest v* tag reachable from develop, otherwise the last
# commit that changed the `version:` line in pubspec.yaml.
PREV_REF=$(git describe --tags --abbrev=0 --match "${TAG_PREFIX}*" "$DEV_BRANCH" 2>/dev/null || true)
if [ -z "$PREV_REF" ]; then
  PREV_REF=$(git log -G'^version:' --format=%H -n 1 -- "$PUBSPEC" || true)
  [ -n "$PREV_REF" ] && warn "No ${TAG_PREFIX}* tag found; using last version change $(git rev-parse --short "$PREV_REF") as the baseline."
fi
RANGE="${PREV_REF:+$PREV_REF..}$DEV_BRANCH"

# Regexes live in variables: unquoted parentheses are a syntax error inside [[ ]].
RE_BREAKING='^[a-zA-Z]+(\([^)]*\))?!:'
RE_FEAT='^feat(\([^)]*\))?:'
RE_FIX='^fix(\([^)]*\))?:'

NOTES_FEAT=""; NOTES_FIX=""; NOTES_BREAKING=""; NOTES_OTHER=""
while IFS= read -r subject; do
  [ -n "$subject" ] || continue
  case "$subject" in
    "chore(release)"*|Merge\ *) continue ;;
  esac
  # Strip "type(scope)!: " prefix for display.
  text=$(echo "$subject" | sed -E 's/^[a-zA-Z]+(\([^)]*\))?!?: //')
  line="* ${text}"$'\n'
  if [[ "$subject" =~ $RE_BREAKING ]]; then
    NOTES_BREAKING+="$line"
  elif [[ "$subject" =~ $RE_FEAT ]]; then
    NOTES_FEAT+="$line"
  elif [[ "$subject" =~ $RE_FIX ]]; then
    NOTES_FIX+="$line"
  else
    NOTES_OTHER+="$line"
  fi
done < <(git log "$RANGE" --no-merges --format=%s)

SECTION="## ${NEW}"$'\n\n'
[ -n "$NOTES_BREAKING" ] && SECTION+="### Breaking changes"$'\n\n'"${NOTES_BREAKING}"$'\n'
[ -n "$NOTES_FEAT" ]     && SECTION+="### Features"$'\n\n'"${NOTES_FEAT}"$'\n'
[ -n "$NOTES_FIX" ]      && SECTION+="### Fixes"$'\n\n'"${NOTES_FIX}"$'\n'
[ -n "$NOTES_OTHER" ]    && SECTION+="### Other"$'\n\n'"${NOTES_OTHER}"$'\n'
if [ -z "$NOTES_BREAKING$NOTES_FEAT$NOTES_FIX$NOTES_OTHER" ]; then
  warn "No commits since ${PREV_REF:-the beginning}; nothing to release."
  die "Aborting: $DEV_BRANCH has no new commits to release."
fi

echo
info "Release:   $CURRENT -> $NEW  (tag $TAG)"
info "Commits:   $RANGE"
echo "------------------------------ CHANGELOG ------------------------------"
printf '%s' "$SECTION"
echo "-----------------------------------------------------------------------"

if $DRY_RUN; then
  info "Dry run: no changes made."
  exit 0
fi

if ! $ASSUME_YES; then
  read -r -p "Proceed with release $NEW? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || die "Cancelled."
fi

# ----------------------------------------------------------- release branch --
on_error() {
  echo >&2
  warn "Release failed. Repository state:"
  warn "  current branch: $(git branch --show-current)"
  warn "To abort: git merge --abort 2>/dev/null; git checkout $DEV_BRANCH && git branch -D $RELEASE_BRANCH"
  warn "If the tag/merges were already created locally, reset with: git tag -d $TAG; git checkout $MAIN_BRANCH && git reset --hard $REMOTE/$MAIN_BRANCH; git checkout $DEV_BRANCH && git reset --hard $REMOTE/$DEV_BRANCH"
}
trap on_error ERR

# Portable in-place edit (BSD and GNU sed differ on -i).
replace_in_file() { # file sed-expression
  local tmp
  tmp=$(mktemp)
  sed -E "$2" "$1" > "$tmp" && cat "$tmp" > "$1"
  rm -f "$tmp"
}

info "Creating $RELEASE_BRANCH from $DEV_BRANCH"
git checkout -b "$RELEASE_BRANCH" "$DEV_BRANCH"

replace_in_file "$PUBSPEC" "s/^version:.*/version: ${NEW}/"
replace_in_file "$PODSPEC" "s/^([[:space:]]*s\.version[[:space:]]*=[[:space:]]*)'[^']*'/\1'${NEW}'/"

# Prepend the new section to the changelog.
TMP_CHANGELOG=$(mktemp)
{ printf '%s\n' "$SECTION"; cat "$CHANGELOG"; } > "$TMP_CHANGELOG"
cat "$TMP_CHANGELOG" > "$CHANGELOG"
rm -f "$TMP_CHANGELOG"

# Sanity check that all three files carry the new version.
grep -q "^version: ${NEW}\$" "$PUBSPEC"            || die "Failed to update $PUBSPEC"
grep -q "s.version *= *'${NEW}'" "$PODSPEC"        || die "Failed to update $PODSPEC"
grep -q "^## ${NEW}\$" "$CHANGELOG"                || die "Failed to update $CHANGELOG"

if $EDIT; then
  "${EDITOR:-vi}" "$CHANGELOG"
fi

git add "$PUBSPEC" "$PODSPEC" "$CHANGELOG"
git commit -m "chore(release): ${NEW}"

# -------------------------------------------------------------- finish flow --
info "Merging $RELEASE_BRANCH into $MAIN_BRANCH and tagging $TAG"
git checkout "$MAIN_BRANCH"
git merge --no-ff "$RELEASE_BRANCH" -m "chore(release): merge ${RELEASE_BRANCH} into ${MAIN_BRANCH}"
git tag -a "$TAG" -m "Release ${NEW}"

info "Merging $TAG back into $DEV_BRANCH"
git checkout "$DEV_BRANCH"
git merge --no-ff "$TAG" -m "chore(release): merge ${TAG} back into ${DEV_BRANCH}"

git branch -d "$RELEASE_BRANCH"
trap - ERR

# --------------------------------------------------------------------- push --
if $PUSH; then
  info "Pushing $DEV_BRANCH, $MAIN_BRANCH and $TAG to $REMOTE"
  git push --atomic "$REMOTE" "$DEV_BRANCH" "$MAIN_BRANCH" "refs/tags/$TAG"
else
  info "Skipped push (--no-push). Run:"
  echo "  git push --atomic $REMOTE $DEV_BRANCH $MAIN_BRANCH refs/tags/$TAG"
fi

info "Released $NEW"
info "Consumers can depend on it with:  ref: $TAG"

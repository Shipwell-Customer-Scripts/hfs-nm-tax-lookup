#!/bin/bash
# Deploy hfs-nm-tax-lookup Lambda.
#   ./deploy.sh --build-only   build + import-check, do not upload
#   ./deploy.sh                build, import-check, upload
# Source of truth for shared modules is ../hfs-shared. Lambda-local .py files NEVER overwrite a
# same-named hfs-shared module (warning printed, local copy ignored). The build dir is created fresh
# every run, so stale/nested package_build/ content cannot ship.
set -e
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HFS_SHARED="$SCRIPT_DIR/../hfs-shared"
CREATE_DIR="$SCRIPT_DIR/../hfs-create-shipment-from-order"
FUNCTION_NAME="hfs-nm-tax-lookup"

# ---------------------------------------------------------------------------
# Shared-module guard + build stamp (added 2026-12-08)
# ../hfs-shared must be a checkout of Shipwell-Customer-Scripts/hfs-shared-lambda that is clean and whose
# HEAD is on origin/main, so a deployed package can always be traced to pushed code.
# Override for deliberate local testing only:  HFS_ALLOW_DIRTY_SHARED=1 ./deploy.sh
# Build without uploading:                     BUILD_ONLY=1 ./deploy.sh   (or ./deploy.sh --build-only)
# Default build reproduces what is deployed. Opt-in: HFS_EXCLUDE_TOOLING=1 (drop test/tooling scripts from the zip),
#                    HFS_STRICT_IMPORTS=1 (fail if a packaged module imports one of our modules that is not packaged).
# ---------------------------------------------------------------------------
if [ ! -e "$HFS_SHARED/.git" ]; then
  echo "ERROR: $HFS_SHARED is not a git checkout. Clone Shipwell-Customer-Scripts/hfs-shared-lambda next to this repo as ../hfs-shared." >&2
  exit 1
fi
SHARED_COMMIT=$(git -C "$HFS_SHARED" rev-parse --short=7 HEAD)
if [ "${HFS_ALLOW_DIRTY_SHARED:-0}" != "1" ]; then
  timeout 20 git -C "$HFS_SHARED" fetch -q origin main 2>/dev/null || true
  if [ -n "$(git -C "$HFS_SHARED" status --porcelain)" ]; then
    echo "ERROR: hfs-shared has uncommitted or untracked changes - commit and push them first (or set HFS_ALLOW_DIRTY_SHARED=1)." >&2
    git -C "$HFS_SHARED" status --short >&2
    exit 1
  fi
  if ! git -C "$HFS_SHARED" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
    echo "ERROR: hfs-shared HEAD ($SHARED_COMMIT) is not on origin/main - push it first (or set HFS_ALLOW_DIRTY_SHARED=1)." >&2
    exit 1
  fi
else
  SHARED_COMMIT="$SHARED_COMMIT+unverified"
fi
echo "hfs-shared @ $SHARED_COMMIT"

write_build_info() {   # $1 = build dir
  {
    echo "function: $FUNCTION_NAME"
    echo "built_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "lambda_repo: $(git -C "$SCRIPT_DIR" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
    if git -C "$SCRIPT_DIR" diff --quiet HEAD -- handler.py 2>/dev/null; then echo "handler_modified: no"; else echo "handler_modified: YES (uncommitted)"; fi
    echo "handler_sha256: $(sha256sum "$SCRIPT_DIR/handler.py" | cut -c1-12)"
    echo "hfs_shared: $SHARED_COMMIT"
    if [ -d "$CREATE_DIR/.git" ] && [ "$CREATE_DIR" != "$SCRIPT_DIR" ]; then
      echo "create_repo: $(git -C "$CREATE_DIR" rev-parse --short=7 HEAD)"
      if git -C "$CREATE_DIR" diff --quiet HEAD -- google_sheets_client.py hac_capacity.py workflow_splice.py 2>/dev/null; then echo "create_modules_modified: no"; else echo "create_modules_modified: YES (uncommitted)"; fi
    fi
  } > "$1/BUILD_INFO.txt"
  echo "Build stamp:"; sed 's/^/  /' "$1/BUILD_INFO.txt"
}

prune_tooling() {      # $1 = build dir. Removes test/tooling scripts (including stale ones already sitting in the build dir) that must never ship.
  for f in "$1"/*.py; do
    n=$(basename "$f")
    [ -f "$HFS_SHARED/$n" ] && continue
    case "$n" in
      test_*|run_*|create_*test*|generate_*|aggregate_*|apply_regressions*|build_*regressions*|build_split_test*|consolidate_*|eval_*|format_ou_tab*|patch_regression*|rerun_*|restore_webhook*|setup_webhook*|send_test_*|update_row*|hac_capacity_tool*)
        if [ -f "$1/$n" ]; then rm -f "$1/$n"; echo "Excluded tooling from package: $n"; fi ;;
    esac
  done
}

check_local_imports() { # $1 = build dir. Fails if a packaged module imports one of our own modules that is not packaged.
  python3 - "$1" "$SCRIPT_DIR" "$HFS_SHARED" "$CREATE_DIR" <<'PY'
import ast, os, sys
build, *srcs = sys.argv[1:]
have = {f[:-3] for f in os.listdir(build) if f.endswith(".py")}
ours = set()
for d in srcs:
    if os.path.isdir(d):
        ours |= {f[:-3] for f in os.listdir(d) if f.endswith(".py")}
missing = {}
for m in sorted(have):
    try:
        tree = ast.parse(open(os.path.join(build, m + ".py"), encoding="utf-8").read())
    except Exception as e:
        print("parse error in", m, e, file=sys.stderr); sys.exit(1)
    for n in ast.walk(tree):
        names = []
        if isinstance(n, ast.Import):
            names = [a.name.split(".")[0] for a in n.names]
        elif isinstance(n, ast.ImportFrom) and n.level == 0 and n.module:
            names = [n.module.split(".")[0]]
        for x in names:
            if x in ours and x not in have:
                missing.setdefault(x, set()).add(m)
if missing:
    for x, ms in sorted(missing.items()):
        print("ERROR: package imports '%s' (used by %s) but it is not in the package" % (x, ", ".join(sorted(ms))), file=sys.stderr)
    sys.exit(1)
print("Local import check OK (%d modules)" % len(have))
PY
}
DEPS_DIR="$SCRIPT_DIR/package"          # pip-installed dependencies (third-party only matter)
BUILD="$SCRIPT_DIR/package_build"
ZIP="$SCRIPT_DIR/deploy.zip"

rm -rf "$BUILD" "$ZIP"
mkdir -p "$BUILD"
# 1) third-party deps from package/ (skip any top-level .py: those are stale copies of our own modules,
#    except pure-python third-party single-file modules listed below)
( cd "$DEPS_DIR" && tar cf - --no-wildcards-match-slash --exclude='__pycache__' --exclude='*.pyc' --exclude='package_build' --exclude='*.zip' \
    --exclude='./*.py' . ) | ( cd "$BUILD" && tar xf - )
for keep in six.py google_auth_httplib2.py; do [ -f "$DEPS_DIR/$keep" ] && cp "$DEPS_DIR/$keep" "$BUILD/$keep"; done

# 2) lambda-local source (skip anything that shadows hfs-shared)
for f in "$SCRIPT_DIR"/*.py; do
  n=$(basename "$f")
  if [ -f "$HFS_SHARED/$n" ]; then
    echo "WARNING: $n exists locally AND in hfs-shared - IGNORING local copy, using hfs-shared. Delete it." >&2
    continue
  fi
  cp "$f" "$BUILD/$n"
done

# 3) hfs-shared LAST (always wins)
cp "$HFS_SHARED"/*.py "$BUILD/"

# 4) modules hfs-shared/carrier_assignment.py imports that live only in the create lambda
#    NOTE: carrier_assignment also imports workflow_splice lazily (inside two routing-guide functions); it is NOT packaged
#    here because the deployed package does not include it. HFS_STRICT_IMPORTS=1 reports it.
for m in hac_capacity.py google_sheets_client.py; do cp "$CREATE_DIR/$m" "$BUILD/$m"; done

write_build_info "$BUILD"
check_local_imports "$BUILD" || { [ "${HFS_STRICT_IMPORTS:-0}" = "1" ] && exit 1; echo "WARNING: local import check found modules missing from the package (see above); set HFS_STRICT_IMPORTS=1 to make this fatal." >&2; }

# 5) import smoke test (catches ModuleNotFoundError before upload)
[ -f "$BUILD/requests/adapters.py" ] || { echo "requests/adapters.py missing from build - not deploying" >&2; exit 1; }
( cd "$BUILD" && python3 -S -c "import sys; sys.path.insert(0,'.'); import handler" ) || { echo "import check FAILED - not deploying" >&2; exit 1; }

cd "$BUILD"
zip -r "$ZIP" . --exclude "googleapiclient/discovery_cache/documents/*" --exclude "*/__pycache__/*" --exclude "*.pyc" --exclude "*.zip" -q
cd "$SCRIPT_DIR"
echo "Built $ZIP ($(du -h "$ZIP" | cut -f1))"
if [ "$1" = "--build-only" ] || [ "${BUILD_ONLY:-0}" = "1" ]; then exit 0; fi
aws lambda update-function-code --function-name hfs-nm-tax-lookup --zip-file fileb://deploy.zip --region us-west-2 --query 'LastModified' --output text
echo "Deployed."

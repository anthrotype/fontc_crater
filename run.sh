#!/usr/bin/env bash

# This script is the main entry point for running fontc_crater.
#
# It supports two modes of operation:
#
# 1. CI Mode (Default):
#    Intended to be run regularly (e.g. nightly via cron) in a CI environment.
#    It clones a fresh copy of the fontc repository, runs the full crater suite,
#    generates the HTML report, and commits/pushes the results back to this repository.
#
# 2. Local Mode (via --local):
#    Intended for local development and testing (e.g. to test local fontc changes).
#    It uses your local sibling 'fontc' workspace, supports target filtering (via --filter),
#    reuses the local virtual environment, and saves results locally without pushing.

# Exit on error
set -e

# Get the directory of this script
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
FONTC_CRATER_DIR="$SCRIPT_DIR"

# Default configuration (CI mode)
LOCAL_MODE=false
FILTER=""
CACHE_DIR=""
CRATER_ARGS=()

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --local)
      LOCAL_MODE=true
      shift
      ;;
    --filter)
      FILTER="$2"
      shift 2
      ;;
    --cache)
      CACHE_DIR="$2"
      shift 2
      ;;
    *)
      CRATER_ARGS+=("$1")
      shift
      ;;
  esac
done

if [ -n "$FILTER" ] && ! $LOCAL_MODE; then
    echo "Warning: --filter is only supported in --local mode. Ignoring filter."
    FILTER=""
fi

if [ -n "$FILTER" ]; then
    # Create a transient temp dir for results so we don't dirty the workspace results/
    # We do not delete this on exit so the user can inspect the output/HTML.
    export FONTC_CRATER_RESULTS=$(mktemp -d -t crater_results_XXXXXX)
    # Filtered runs must not share the cache used by full runs: their run
    # summary lands in the transient results dir above, so fontc_crater's
    # freeze-based cache invalidation never records them, and any fontmake
    # artifacts they cache can go stale undetected and poison later full runs.
    # Use a dedicated cache (source checkouts stay cached; recloning them every
    # time would be slow) but always rebuild the cached fontmake artifacts.
    if [ -z "$CACHE_DIR" ]; then
        CACHE_DIR="$FONTC_CRATER_DIR/cache_filtered"
        rm -rf "$CACHE_DIR/crater_cached_results"
        # Reuse an existing google/fonts clone rather than cloning another one
        # into the filtered cache. NOTE: crater fetches and checks out the
        # pinned fonts_repo_sha (detached HEAD) in whatever repo this points
        # to, so it must be a clone you don't mind being moved around.
        FONTS_CLONE="${CRATER_FONTS_CLONE:-$HOME/.fontc_crater_cache/google/fonts}"
        if [ ! -e "$CACHE_DIR/google/fonts" ] && [ -e "$FONTS_CLONE/.git" ]; then
            mkdir -p "$CACHE_DIR/google"
            ln -s "$FONTS_CLONE" "$CACHE_DIR/google/fonts"
        fi
    else
        echo "Warning: explicit --cache with --filter: cached fontmake artifacts in it can go stale undetected (this run's summary is transient and never participates in cache invalidation)."
    fi
else
    export FONTC_CRATER_RESULTS=$(realpath "$FONTC_CRATER_DIR/results")
fi
export FONTC_CRATER_INPUT=$(realpath "$FONTC_CRATER_DIR/targets.json")

GENERATED_HTML="$FONTC_CRATER_RESULTS/index.html"
LOCKFILE="$FONTC_CRATER_RESULTS/CRATER.lock"
FONTC_REPO=https://github.com/googlefonts/fontc.git

if $LOCAL_MODE; then
    FONTC_DIR="$(realpath "$FONTC_CRATER_DIR/../fontc")"
    VENV_DIR="$FONTC_CRATER_DIR/venv_local"
    if [ ! -d "$FONTC_DIR" ]; then
        echo "Error: fontc directory not found at $FONTC_DIR"
        echo "Local mode expects the 'fontc' repository to be a sibling of 'fontc_crater'."
        exit 1
    fi
else
    FONTC_DIR="$FONTC_CRATER_DIR/fontc"
    VENV_DIR="$FONTC_CRATER_DIR/venv"
fi

# relative to FONTC_DIR
FONTC_REQUIREMENTS="resources/scripts/requirements.txt"
PYTHON_EXEC=python3.13

# Try to find python3.13, fallback to python3 if not found
if ! command -v $PYTHON_EXEC >/dev/null 2>&1; then
    PYTHON_EXEC=python3
fi

TMP_TARGETS=""
cleanup() {
    echo "cleaning up"
    if [ -n "$TMP_TARGETS" ] && [ -f "$TMP_TARGETS" ]; then
        rm -f "$TMP_TARGETS"
    fi
    if ! $LOCAL_MODE; then
        rm -rf "$FONTC_DIR"
        rm -f "$LOCKFILE"
        deactivate || true
        # if we crashed after writing some files, stash them
        git add .
        git stash save "changes found at cleanup $(date '+%a %h %d %Y %H:%M')" || true
    fi
}
trap cleanup EXIT

# 1. CI-only setup: lockfile, git pull, remote setup
if ! $LOCAL_MODE; then
    # acquire lock, or bail:
    if [ -f "$LOCKFILE" ]; then
        echo "$LOCKFILE exists (CI is already running, or failed and requires manual cleanup)"
        exit 1
    else
        touch "$LOCKFILE"
    fi

    # Read token for CI
    if [ -f "$FONTC_CRATER_DIR/GITHUB_TOKEN" ]; then
        GITHUB_TOKEN=$(<"$FONTC_CRATER_DIR/GITHUB_TOKEN")
    elif [ -n "$GITHUB_TOKEN" ]; then
        # already in env
        :
    else
        echo "Error: GITHUB_TOKEN file or env var not found"
        exit 1
    fi

    # make sure that the upstream repo is configured to authenticate with our token:
    git remote set-url origin "https://$GITHUB_TOKEN:x-oauth-basic@github.com/googlefonts/fontc_crater.git"

    # first make sure this repo is up to date, in case some config changes were pushed
    git pull
fi

# 2. Venv setup
if $LOCAL_MODE; then
    # Reuse venv if exists
    if [ ! -d "$VENV_DIR" ]; then
        echo "Creating virtual environment in $VENV_DIR..."
        $PYTHON_EXEC -m venv "$VENV_DIR"
    fi
else
    # Always recreate venv in CI
    if [ -d "$VENV_DIR" ]; then
        rm -rf "$VENV_DIR"
    fi
    echo "setting up venv for $( $PYTHON_EXEC --version)"
    $PYTHON_EXEC -m venv "$VENV_DIR"
fi

source "$VENV_DIR/bin/activate"

# 3. Code source setup
if $LOCAL_MODE; then
    echo "Using local fontc repo at: $FONTC_DIR"
else
    echo "fetching fontc"
    git clone "$FONTC_REPO" "$FONTC_DIR"
fi

# 4. Install python dependencies
echo "Installing/updating python dependencies..."
(
    cd "$FONTC_DIR"
    pip install -r "$FONTC_REQUIREMENTS"
)

# 5. Handle Target Filtering (Local mode only)
TARGETS_FILE="$FONTC_CRATER_DIR/targets.json"

if [ -n "$FILTER" ]; then
    echo "Filtering targets matching: $FILTER"
    TMP_TARGETS=$(mktemp --suffix=.json)
    FILTER_LOWER=$(echo "$FILTER" | tr '[:upper:]' '[:lower:]')
    jq --arg filter "$FILTER_LOWER" '.sources |= map(select(.repo_url | ascii_downcase | contains($filter)))' "$TARGETS_FILE" > "$TMP_TARGETS"
    
    NUM_TARGETS=$(jq '.sources | length' "$TMP_TARGETS")
    if [ "$NUM_TARGETS" -eq 0 ]; then
        echo "Error: No targets matched filter '$FILTER'"
        exit 1
    fi
    echo "Found $NUM_TARGETS matching targets."
    TARGETS_FILE="$TMP_TARGETS"
fi

# 6. Run the actual crater
# We run from FONTC_DIR so cargo finds the workspace
echo "Running fontc_crater..."
(
    cd "$FONTC_DIR"
    
    # Check if 'ci' is already in CRATER_ARGS
    HAS_CI=false
    for arg in "${CRATER_ARGS[@]}"; do
        if [ "$arg" = "ci" ]; then
            HAS_CI=true
            break
        fi
    done
    
    # Set RUST_LOG
    export RUST_LOG="${RUST_LOG:-info}"
    
    # Set cache dir if provided
    if [ -n "$CACHE_DIR" ]; then
        export CRATER_GIT_CACHE="$CACHE_DIR"
    fi
    
    # Set GITHUB_TOKEN if we have it
    if [ -n "$GITHUB_TOKEN" ]; then
        export GITHUB_TOKEN="$GITHUB_TOKEN"
    fi

    if $HAS_CI; then
        cargo run --release -p fontc_crater -- "${CRATER_ARGS[@]}"
    else
        cargo run --release -p fontc_crater -- \
            ci "$TARGETS_FILE" \
            --out "$FONTC_CRATER_RESULTS/" \
            "${CRATER_ARGS[@]}"
    fi
)

# 7. CI-only post-processing: commit and push
if ! $LOCAL_MODE; then
    # move index.html from results/ to repo root
    mv "$GENERATED_HTML" index.html

    ## commit and push repo
    # before we commit let's stash changes and pull
    # in case there's been some maintanance change made upstream
    # while we were running:
    git add .
    git stash save "crater run stash" || true
    git pull
    git stash pop || true

    git add .
    git commit -m 'Automated commit' || true
    git push
fi

echo "Done! Results are in $FONTC_CRATER_RESULTS/"

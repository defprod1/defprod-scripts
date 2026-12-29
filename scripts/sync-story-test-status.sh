#!/usr/bin/env bash
#
# sync-story-test-status.sh
#
# Detects test coverage, runs tests (Playwright + Vitest + Jest), and posts
# per-story results to DefProd. Single product per invocation. Multi-suite
# mode lets one run cover Playwright e2e + non-UI integration harnesses
# (REST API, MCP, CLI) in a single payload.
#
# Usage:
#   DEFPROD_API_KEY=<key> ./sync-story-test-status.sh --product-id <id> --api-url <url> [options]
#   (or put DEFPROD_API_KEY in .defprod/defprod.env — see --api-key below)
#
# Options:
#   --product-id        Product ID (or DEFPROD_PRODUCT_ID env var)
#   --api-url           API base URL, e.g. https://app.defprod.com/api/v1/rpc (or DEFPROD_API_URL)
#   --api-key           API key with read-write product scope. Prefer DEFPROD_API_KEY
#                       or the env file: a value on the command line is visible to
#                       every user on the machine (ps, /proc) and lands in shell
#                       history and CI logs. Kept for compatibility.
#   --test-dir          Single-suite mode: test directory (default ./e2e/areas or DEFPROD_TEST_DIR)
#   --playwright-config Single-suite mode: Playwright config (default ./playwright.config.ts)
#   --project           Playwright project(s) to run, comma-separated (default 'chromium',
#                       or DEFPROD_PLAYWRIGHT_PROJECTS). Set empty to run every project the
#                       Playwright config declares.
#   --test-suites       Multi-suite mode: ';'-separated list of 'harness:dir:config' entries.
#                       harness is one of 'playwright', 'vitest', 'jest', 'system'.
#                       Overrides --test-dir and --playwright-config when set.
#                       Also readable from DEFPROD_TEST_SUITES env var.
#   --adopt-report      Parse a report another runner already produced instead of
#                       running that suite. Repeatable. Format:
#                       '<harness>:<dir>:<path>[,<path>...]' — <harness>:<dir> must
#                       match a --test-suites entry; several comma-separated paths
#                       are unioned (Playwright split across passes). Coverage is
#                       still walked from <dir>, so a covered story missing from the
#                       report is posted as not run.
#                       Also readable from DEFPROD_ADOPT_REPORTS (';'-separated).
#   --adopt-only        Never run a suite: a suite with no --adopt-report is skipped
#                       and its covered stories are posted as not run. Use this when
#                       another runner owns test execution, so a missing report can
#                       never trigger a run under a different configuration.
#                       Also readable from DEFPROD_ADOPT_ONLY=true.
#   --area-key          Narrow scope to a single product area (e.g. CORE)
#   --env-file          Explicit env file to load (else .defprod/defprod.env, legacy .defprod.env)
#   --insecure          Do NOT verify the server's TLS certificate (or
#                       DEFPROD_INSECURE=true, from the environment or the env file;
#                       only the exact value 'true' turns it on). Last resort — see
#                       TLS certificates below.
#   --dry-run           Print payload without posting
#   --skip-run          Coverage only: walk coverage + test-exemptions WITHOUT
#                       running tests. Requires --dry-run: a run that measured no
#                       results has none to post.
#   --init              Interactive setup — creates .defprod/ config
#   --version, -v       Print version and exit
#
# Known failing: a test marked as expected to fail — Vitest it.fails, Jest
# test.failing, Playwright test.fail() — whose defect is still present is counted
# in knownFailingTests (title in knownFailingTestTitles), never in passedTests; a
# Playwright test.fixme counts as known failing too. A story whose only
# non-passing tests are known failures posts result "knownFailing"; a real
# failure or flake takes precedence. Once the defect is fixed the harness reports
# the marked test as failed, and it is posted as a failure so the marker gets
# flipped. Vitest and Jest put no marker in their JSON, so the spec source is
# scanned for it.
#
# Suites run in more than one pass (e.g. a parallel pass plus an @exclusive
# single-worker pass selected by an env var): run every pass yourself, write one
# JSON report per pass, and adopt them together in ONE entry, so stories from
# every pass get results:
#   --adopt-only \
#   --adopt-report 'playwright:e2e:reports/main.json,reports/exclusive.json'
# Never list the same harness:dir twice in --test-suites for this: suites merge
# first-wins, so the second pass's stories would be dropped.
#
# Every posted result reflects THIS run only. A covered story the run produced no
# result for (quarantined, filtered out, or absent from an adopted report) is
# posted as not run — nothing is carried over from an earlier sync.
#
# Config resolution (first writer wins): CLI flags > exported env vars >
# --env-file/DEFPROD_ENV_FILE > .defprod/defprod.env (git-ignored secrets) >
# .defprod/defprod.json (committed: productId, apiUrl, test config) >
# legacy .defprod.env.
#
# TLS certificates: the server's certificate is verified. For a server with a
# self-signed or private-CA certificate, trust that certificate rather than
# turning verification off: CURL_CA_BUNDLE=/path/to/ca.pem keeps verification on.
# Only if that is not possible, use --insecure / DEFPROD_INSECURE=true; each run
# then warns on stderr that the API key could be intercepted. DEFPROD_INSECURE is
# never read from .defprod/defprod.json, which is committed.
#
# Requires curl 7.55 or later: the API key is passed to curl as a header file
# (a pipe), never as a command-line argument.
#
set -euo pipefail

# ---- Helpers ----

VERSION="dev" # baked at pack time

load_env_file() {
    local file="$1"
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        local key="${line%%=*}"
        local val="${line#*=}"
        # Strip surrounding quotes
        val="${val%\"}" ; val="${val#\"}"
        val="${val%\'}" ; val="${val#\'}"
        # Only set if not already exported (exported env vars take precedence)
        if [[ -z "${!key:-}" ]]; then
            export "$key=$val"
        fi
    done < "$file"
}

# Load committed, non-secret config from .defprod/defprod.json. Only fills vars
# still unset, so flags / exported env / the env file take precedence. jq is
# already a hard dependency of this script.
load_json_config() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    _json_set() {
        local var="$1" path="$2" v
        [[ -n "${!var:-}" ]] && return 0
        v=$(jq -r "${path} // empty" "$file" 2>/dev/null) || return 0
        [[ -n "$v" ]] && export "$var=$v"
        return 0
    }
    _json_set DEFPROD_PRODUCT_ID         '.productId'
    _json_set DEFPROD_API_URL            '.apiUrl'
    _json_set DEFPROD_TEST_DIR           '.testDir'
    _json_set DEFPROD_PLAYWRIGHT_CONFIG  '.playwrightConfig'
    _json_set DEFPROD_PLAYWRIGHT_PROJECTS '.playwrightProjects'
    _json_set DEFPROD_TEST_SUITES        '.testSuites'
    return 0
}

# ---- Interactive init ----

run_init() {
    echo "DefProd sync — interactive setup"
    echo "================================"
    echo ""

    read -rp "Config directory [.defprod]: " input_dir
    local dir="${input_dir:-.defprod}"
    local json_file="$dir/defprod.json"
    local env_file="$dir/defprod.env"
    mkdir -p "$dir"

    echo ""

    if [[ -f "$env_file" ]]; then
        read -rp "$env_file already exists. Overwrite? [y/N] " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "Aborted."
            exit 0
        fi
        echo ""
    fi

    read -rp "Product ID (from your DefProd dashboard): " input_product_id
    if [[ -z "$input_product_id" ]]; then
        echo "Error: Product ID is required." >&2
        exit 1
    fi

    read -rp "API URL [https://app.defprod.com/api/v1/rpc]: " input_api_url
    input_api_url="${input_api_url:-https://app.defprod.com/api/v1/rpc}"

    read -rp "API key (read-write product scope): " input_api_key
    if [[ -z "$input_api_key" ]]; then
        echo "Error: API key is required." >&2
        exit 1
    fi

    read -rp "E2E test directory [./e2e/areas]: " input_test_dir
    input_test_dir="${input_test_dir:-./e2e/areas}"

    read -rp "Playwright config path [./playwright.config.ts]: " input_pw_config
    input_pw_config="${input_pw_config:-./playwright.config.ts}"

    read -rp "Playwright projects (comma-separated) [chromium]: " input_pw_projects
    input_pw_projects="${input_pw_projects:-chromium}"

    # Committed, non-secret config. Merge into any existing defprod.json so
    # layout hints written by the DefProd skills (frontendApp, e2eDir, …) survive.
    if [[ -f "$json_file" ]]; then
        local tmp
        tmp=$(jq \
            --arg p "$input_product_id" --arg u "$input_api_url" \
            --arg td "$input_test_dir" --arg pc "$input_pw_config" --arg pp "$input_pw_projects" \
            '.productId=$p | .apiUrl=$u | .testDir=$td | .playwrightConfig=$pc | .playwrightProjects=$pp' \
            "$json_file") && printf '%s\n' "$tmp" > "$json_file"
    else
        cat > "$json_file" <<EOF
{
  "productId": "$input_product_id",
  "apiUrl": "$input_api_url",
  "testDir": "$input_test_dir",
  "playwrightConfig": "$input_pw_config",
  "playwrightProjects": "$input_pw_projects"
}
EOF
    fi

    # Secret. Never commit this file.
    cat > "$env_file" <<EOF
# DefProd secrets — DO NOT COMMIT. Generated by: defprod-sync-tests --init
DEFPROD_API_KEY=$input_api_key

# Multi-suite mode (optional) overrides testDir/playwrightConfig in defprod.json.
# You can set it here or as "testSuites" in defprod.json. Format:
#   harness:dir:config[;harness:dir:config...]
# Example covering Playwright e2e + Vitest API + Vitest MCP + Jest CLI:
# DEFPROD_TEST_SUITES=playwright:apps/defprod-front/e2e:apps/defprod-front/playwright.config.ts;vitest:apps/defprod-back/tests/areas:apps/defprod-back/vitest.config.api.ts;vitest:apps/defprod-mcp/tests/areas:apps/defprod-mcp/vitest.config.mcp.ts;vitest:apps/defprod-cli/tests/areas:apps/defprod-cli/vitest.config.areas.ts
EOF

    echo ""
    echo "Wrote $json_file (commit this) and $env_file (git-ignore this)."
    echo ""

    # Build the example commands with --env-file if a non-default dir was used
    local env_flag=""
    if [[ "$dir" != ".defprod" ]]; then
        env_flag=" --env-file $env_file"
    fi

    echo "Next steps:"
    echo "  defprod-sync-tests${env_flag} --dry-run    # preview"
    echo "  defprod-sync-tests${env_flag}              # full sync"
    echo ""
    echo "Add $env_file to your .gitignore — it contains your API key."
    exit 0
}

# ---- Load config (before reading env vars) ----

ENV_FILE_EXPLICIT="${DEFPROD_ENV_FILE:-}"

# Parse --env-file, --init, and --version early (before full arg parsing)
for arg in "$@"; do
    case "$arg" in
        --init) run_init ;;
        --version|-v) echo "defprod-sync-tests $VERSION"; exit 0 ;;
    esac
done

args=("$@")
for (( i=0; i<${#args[@]}; i++ )); do
    if [[ "${args[$i]}" == "--env-file" ]] && (( i+1 < ${#args[@]} )); then
        ENV_FILE_EXPLICIT="${args[$((i+1))]}"
        break
    fi
done

# Layered config (first writer wins; CLI flags are applied after this block):
[[ -n "$ENV_FILE_EXPLICIT" && -f "$ENV_FILE_EXPLICIT" ]] && load_env_file "$ENV_FILE_EXPLICIT"
[[ -f ".defprod/defprod.env" ]] && load_env_file ".defprod/defprod.env"
load_json_config ".defprod/defprod.json"
[[ -f ".defprod.env" ]] && load_env_file ".defprod.env"   # legacy root (back-compat)

# ---- Configuration (CLI flags override env vars override env file) ----

PRODUCT_ID="${DEFPROD_PRODUCT_ID:-}"
API_URL="${DEFPROD_API_URL:-}"
API_KEY="${DEFPROD_API_KEY:-}"
TEST_DIR="${DEFPROD_TEST_DIR:-./e2e/areas}"
PW_CONFIG="${DEFPROD_PLAYWRIGHT_CONFIG:-./playwright.config.ts}"
# Playwright project(s) to run. Comma-separated list — each value becomes a
# --project= flag. Defaults to 'chromium' so a stock dev machine does not
# try to launch firefox/webkit binaries it has never installed. Set to ''
# (empty) to fall back to Playwright's own default (every project the
# config declares).
PW_PROJECTS="${DEFPROD_PLAYWRIGHT_PROJECTS-chromium}"
TEST_SUITES_RAW="${DEFPROD_TEST_SUITES:-}"
ADOPT_REPORTS_RAW="${DEFPROD_ADOPT_REPORTS:-}"
ADOPT_ONLY="${DEFPROD_ADOPT_ONLY:-false}"
AREA_KEY="${DEFPROD_AREA_KEY:-}"
DRY_RUN=false
SKIP_RUN=false
INSECURE_FLAG=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --product-id)   PRODUCT_ID="$2"; shift 2 ;;
        --api-url)      API_URL="$2"; shift 2 ;;
        --api-key)      API_KEY="$2"; shift 2 ;;
        --test-dir)     TEST_DIR="$2"; shift 2 ;;
        --playwright-config) PW_CONFIG="$2"; shift 2 ;;
        --project)      PW_PROJECTS="$2"; shift 2 ;;
        --test-suites)  TEST_SUITES_RAW="$2"; shift 2 ;;
        --adopt-report) ADOPT_REPORTS_RAW="${ADOPT_REPORTS_RAW:+${ADOPT_REPORTS_RAW};}$2"; shift 2 ;;
        --adopt-only)   ADOPT_ONLY=true; shift ;;
        --area-key)     AREA_KEY="$2"; shift 2 ;;
        --env-file)     shift 2 ;;  # already handled in early parse
        --insecure)     INSECURE_FLAG=true; shift ;;
        --dry-run)      DRY_RUN=true; shift ;;
        --skip-run)     SKIP_RUN=true; shift ;;
        --init)         run_init ;;
        --version|-v)   echo "defprod-sync-tests $VERSION"; exit 0 ;;
        # Print the whole header block rather than a hardcoded line range — the
        # range silently truncated --help every time an option was added.
        -h|--help)      sed -n '3,/^set -euo pipefail$/p' "$0" | sed '$d' | sed 's/^# \?//'; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

# Validate required args
if [[ -z "$PRODUCT_ID" ]]; then echo "Error: --product-id or DEFPROD_PRODUCT_ID required" >&2; exit 1; fi
if [[ -z "$API_URL" ]]; then echo "Error: --api-url or DEFPROD_API_URL required" >&2; exit 1; fi
if [[ -z "$API_KEY" ]]; then echo "Error: DEFPROD_API_KEY (or --api-key) required" >&2; exit 1; fi
if [[ "$ADOPT_ONLY" != "true" && "$ADOPT_ONLY" != "false" ]]; then
    echo "Error: DEFPROD_ADOPT_ONLY must be 'true' or 'false', got '$ADOPT_ONLY'" >&2; exit 1
fi
# Posting is a full statement of this run's results, so a run that executes no
# tests has nothing to post: it would report every covered story as not run.
if [[ "$SKIP_RUN" == "true" && "$DRY_RUN" != "true" ]]; then
    echo "Error: --skip-run measures no results, so it cannot post. Add --dry-run to inspect coverage." >&2
    exit 1
fi

# ---- Resolve suites list ----

declare -a TEST_SUITES
if [[ -n "$TEST_SUITES_RAW" ]]; then
    IFS=';' read -ra TEST_SUITES <<< "$TEST_SUITES_RAW"
else
    # Back-compat: single Playwright suite from --test-dir / --playwright-config
    TEST_SUITES=("playwright:${TEST_DIR}:${PW_CONFIG}")
fi

# ---- Resolve adopted reports ----
#
# An adopted report is a harness-native results file some OTHER runner already
# produced — typically a nightly full-suite run. The suite is then PARSED but
# not RUN: coverage still comes from walking the test directory, so a story
# whose spec exists but is absent from the report stays `covered` and keeps its
# previous result rather than being nulled (see the carry-forward in Step 4).
#
# This is what lets a long full-suite run feed DefProd without paying for the
# suites twice.
# Keyed by '<harness>:<dir>' — the same pair that identifies a suite in
# --test-suites, and the only key that works: a monorepo commonly has SEVERAL
# vitest suites (REST, MCP, CLI), so harness alone would collide and one
# report would be adopted by all three.
declare -A ADOPTED_REPORTS=()
if [[ -n "$ADOPT_REPORTS_RAW" ]]; then
    declare -a _adopt_entries
    IFS=';' read -ra _adopt_entries <<< "$ADOPT_REPORTS_RAW"
    for _entry in "${_adopt_entries[@]}"; do
        [[ -z "$_entry" ]] && continue
        _adopt_harness="${_entry%%:*}"
        _adopt_rest="${_entry#*:}"
        _adopt_dir="${_adopt_rest%%:*}"
        _adopt_paths="${_adopt_rest#*:}"
        if [[ -z "$_adopt_harness" || -z "$_adopt_dir" || -z "$_adopt_paths" \
              || "$_adopt_harness" == "$_entry" || "$_adopt_dir" == "$_adopt_rest" ]]; then
            echo "Error: --adopt-report expects '<harness>:<dir>:<path>[,<path>...]', got '$_entry'" >&2
            exit 1
        fi
        # Every named file must exist. A missing report would parse to zero
        # results and, without this, quietly report a whole suite as unrun —
        # so fail loudly rather than posting a hole.
        IFS=',' read -ra _adopt_check <<< "$_adopt_paths"
        for _p in "${_adopt_check[@]}"; do
            if [[ ! -f "$_p" ]]; then
                echo "Error: --adopt-report file not found: $_p" >&2
                exit 1
            fi
        done
        ADOPTED_REPORTS["${_adopt_harness}:${_adopt_dir}"]="$_adopt_paths"
    done
fi

# ---- DefProd API transport ----
#
# Every call goes through api_post. Two rules hold for all of them:
#
#   * The API key never appears in any process's arguments. Anything in argv is
#     readable by every local user (ps, /proc/<pid>/cmdline) for as long as the
#     process runs. curl reads the header from a pipe (`-H @<(...)`, curl 7.55+),
#     and printf is a bash builtin, so no process is ever started with the key
#     as an argument and nothing is written to disk.
#   * The server's certificate is verified. CURL_INSECURE_OPT is `-k` only when
#     the caller explicitly turned verification off.
#
# A transport failure is reported on stderr, without the key, and ends the run.

CURL_VERSION=$(curl --version 2>/dev/null | awk 'NR==1 {print $2}' || true)
IFS=. read -r CURL_MAJOR CURL_MINOR _ <<< "${CURL_VERSION:-0.0}"
CURL_MAJOR="${CURL_MAJOR//[!0-9]/}"; CURL_MINOR="${CURL_MINOR//[!0-9]/}"
if [[ "${CURL_MAJOR:-0}" -lt 7 || ( "${CURL_MAJOR:-0}" -eq 7 && "${CURL_MINOR:-0}" -lt 55 ) ]]; then
    echo "Error: curl 7.55 or later is required (found: ${CURL_VERSION:-none})" >&2
    exit 1
fi

# Only an explicit `true` turns verification off; anything else leaves it on.
# DEFPROD_INSECURE comes from the environment or an env file only — never from
# the committed .defprod/defprod.json, where one person's setting would turn
# verification off for everyone.
CURL_INSECURE_OPT=""
if [[ "$INSECURE_FLAG" == "true" || "${DEFPROD_INSECURE:-}" == "true" ]]; then
    CURL_INSECURE_OPT="-k"
    echo "Warning: TLS certificate verification is OFF (--insecure / DEFPROD_INSECURE=true): the server's certificate is not checked, so the API key could be intercepted." >&2
elif [[ -n "${DEFPROD_INSECURE:-}" && "${DEFPROD_INSECURE}" != "false" ]]; then
    echo "Warning: DEFPROD_INSECURE='${DEFPROD_INSECURE}' ignored — only 'true' turns certificate verification off" >&2
fi

# Explain a failed curl call on stderr. $1 = curl exit code, $2 = curl's message.
report_transport_error() {
    local rc="$1" nl=$'\n' msg
    msg="${2%%$nl*}"
    msg="${msg#curl: }"
    msg="${msg#(*) }"
    [[ -n "$msg" ]] || msg="no detail"
    case "$rc" in
        35|51|53|54|58|59|60|66|77|80|82|83|90|91)
            if [[ -z "$CURL_INSECURE_OPT" ]]; then
                echo "Error: TLS certificate verification failed for $API_URL: $msg (curl exit $rc). The API key was not sent. If the server uses a self-signed or private-CA certificate, trust it with CURL_CA_BUNDLE=/path/to/ca.pem (verification stays on); only if that is not possible, use --insecure or DEFPROD_INSECURE=true." >&2
                return
            fi
            ;;
    esac
    echo "Error: could not reach the DefProd API at $API_URL: $msg (curl exit $rc)" >&2
}

# POST one JSON body (a string, or @file) and echo the raw response. Exits the
# script on a transport failure: every later call would fail the same way.
api_post() {
    local out rc
    # --stderr - folds curl's own error message into the output: on success
    # there is none, and on failure it is all there is.
    out=$(curl -sS --stderr - $CURL_INSECURE_OPT -X POST "$API_URL" \
        -H "Content-Type: application/json" \
        -H @<(printf 'x-api-key: %s\n' "$API_KEY") \
        -d "$1") && rc=0 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        report_transport_error "$rc" "$out"
        exit 1
    fi
    printf '%s' "$out"
}

# ---- Step 1: Fetch product definition ----

echo "Fetching product definition..."

# Read-only API calls run in all modes (including --dry-run); only the
# write (syncStoryTestStatus) is suppressed by --dry-run.
AREAS_JSON=$(api_post "{\"name\":\"listAreas\",\"input\":{\"productId\":\"$PRODUCT_ID\"}}")

STORIES_JSON=$(api_post "{\"name\":\"listUserStories\",\"input\":{\"productId\":\"$PRODUCT_ID\"}}")

# Filter to single area if --area-key is set
if [[ -n "$AREA_KEY" ]]; then
    AREAS_JSON=$(echo "$AREAS_JSON" | jq --arg key "$AREA_KEY" '{ data: [.data[] | select(.key == $key)] }')
    STORIES_JSON=$(echo "$STORIES_JSON" | jq --arg key "$AREA_KEY" '{ data: [.data[] | select(.key | startswith($key + "-"))] }')
fi

AREA_COUNT=$(echo "$AREAS_JSON" | jq '.data | length')
STORY_COUNT=$(echo "$STORIES_JSON" | jq '.data | length')
echo "  Found $AREA_COUNT areas / $STORY_COUNT user stories"

AREA_KEYS=()
while IFS= read -r key; do
    [[ -n "$key" ]] && AREA_KEYS+=("$key")
done < <(echo "$AREAS_JSON" | jq -r '.data[].key')

# ---- Working state ----

RESULTS_DIR=$(mktemp -d)
trap "rm -rf $RESULTS_DIR" EXIT

# Per-story result accumulator. One entry per (storyKey) that any suite ran.
# Written incrementally to $RESULTS_DIR/per-story-results.json as
# {areaKey, storyKey, totalTests, passedTests, failedTests, flakyTests, skippedTests, failedTestTitles, lastRunAt}.
echo "[]" > "$RESULTS_DIR/per-story-results.json"

# Coverage accumulator: jq-set of "<areaKey>/<storyKey>" paths covered by ANY suite.
echo "[]" > "$RESULTS_DIR/covered-paths.json"

# ---- Per-suite helpers ----

# walk_suite_coverage <harness> <dir>
# Echoes "<areaKey>/<storyKey>" lines for every story covered by <dir>.
#
# Two coverage conventions:
#   - Directory-keyed (playwright/vitest/jest): a story is covered when
#     <dir>/[areas/]<AREA>/<STORY-KEY>/ contains a matching test file. Used by
#     the integration-suite layout (e2e, REST, MCP, CLI).
#   - Filename-keyed (system): a story is covered when a file named
#     <STORY-KEY>.test.ts exists anywhere under <dir>. Used for `system`-surface
#     stories (event handlers, scheduled jobs, reactive fan-out) whose unit tests
#     live under apps/defprod-back/src/unit/modules/<code-module>/ — the
#     directory is the CODE MODULE, not the product area, so the product link is
#     carried by the filename. The area is the story-key prefix.
walk_suite_coverage() {
    local harness="$1"
    local dir="$2"
    local glob

    # System surface: filename-keyed detection (directory = code module).
    if [[ "$harness" == "system" ]]; then
        [[ -d "$dir" ]] || return 0
        local file base story_key area_key
        while IFS= read -r file; do
            base=$(basename "$file" .test.ts)
            # Match a story-key filename: AREA-123 or AREA-MOB-10 (uppercase,
            # dash-delimited). Skips module-named files like user-events.test.ts.
            [[ "$base" =~ ^[A-Z][A-Z0-9]*(-[A-Z0-9]+)+$ ]] || continue
            story_key="$base"
            area_key="${story_key%%-*}"
            [[ -n "$AREA_KEY" ]] && [[ "$area_key" != "$AREA_KEY" ]] && continue
            echo "$area_key/$story_key"
        done < <(find "$dir" -type f -name '*.test.ts' 2>/dev/null)
        return 0
    fi

    case "$harness" in
        playwright) glob="*.spec.ts" ;;
        vitest|jest) glob="*.test.ts" ;;
        *) echo "ERROR: unknown harness '$harness'" >&2; return 1 ;;
    esac

    [[ -d "$dir" ]] || return 0

    # Resolve areas root: <dir>/areas/ if present, else <dir> itself.
    local areas_root="$dir"
    [[ -d "$dir/areas" ]] && areas_root="$dir/areas"

    for area_dir in "$areas_root"/*/; do
        [[ -d "$area_dir" ]] || continue
        local area_key
        area_key=$(basename "$area_dir")
        [[ -n "$AREA_KEY" ]] && [[ "$area_key" != "$AREA_KEY" ]] && continue

        for story_dir in "$area_dir"*/; do
            [[ -d "$story_dir" ]] || continue
            local story_key
            story_key=$(basename "$story_dir")
            local count
            count=$(find "$story_dir" -name "$glob" 2>/dev/null | wc -l)
            if [[ "$count" -gt 0 ]]; then
                echo "$area_key/$story_key"
            fi
        done
    done
}

# run_playwright_suite <dir> <config> <covered_specs_list_file> <output_json>
run_playwright_suite() {
    local dir="$1"
    local config="$2"
    local covered_file="$3"
    local out_json="$4"

    local config_abs config_dir
    config_abs=$(cd "$(dirname "$config")" && pwd)/$(basename "$config")
    config_dir=$(dirname "$config_abs")

    # Prefer package-local playwright to avoid dual-instance errors.
    local pw_cmd=()
    if [[ -x "$config_dir/node_modules/.bin/playwright" ]]; then
        pw_cmd=("$config_dir/node_modules/.bin/playwright")
    elif [[ -f "$config_dir/node_modules/playwright/cli.js" ]]; then
        pw_cmd=(node "$config_dir/node_modules/playwright/cli.js")
    else
        pw_cmd=(npx playwright)
    fi

    # Resolve covered specs back to absolute story dirs to pass as positional args.
    local areas_root="$dir"
    [[ -d "$dir/areas" ]] && areas_root="$dir/areas"

    local spec_dirs=()
    while IFS= read -r covered; do
        [[ -z "$covered" ]] && continue
        spec_dirs+=("$(cd "$areas_root/$covered" && pwd)")
    done < "$covered_file"

    # Build --project= flags from PW_PROJECTS (comma-separated). When empty,
    # we pass no --project flag and Playwright uses every project the config
    # declares (historical behaviour). The default 'chromium' value avoids
    # tripping over firefox/webkit binaries on dev machines that never
    # installed them.
    local project_flags=()
    if [[ -n "${PW_PROJECTS:-}" ]]; then
        local _p
        local IFS_BAK="$IFS"; IFS=','
        for _p in $PW_PROJECTS; do
            _p="${_p// /}"
            [[ -n "$_p" ]] && project_flags+=("--project=$_p")
        done
        IFS="$IFS_BAK"
        echo "  Playwright projects: $PW_PROJECTS"
    else
        echo "  Playwright projects: <all from config>"
    fi

    # Run with JSON reporter. Capture stderr so we can detect a missing
    # browser binary before parsing — otherwise the missing-binary error
    # surfaces as 'unexpected' per project and flips every story to
    # 'failing' for a tooling reason rather than a real defect.
    local pw_stderr_file
    pw_stderr_file=$(dirname "$out_json")/playwright-suite.stderr
    PLAYWRIGHT_JSON_OUTPUT_FILE="$out_json" \
        "${pw_cmd[@]}" test \
        --config="$config_abs" \
        --reporter=json \
        "${project_flags[@]}" \
        "${spec_dirs[@]}" 2>"$pw_stderr_file" || true

    # Abort before posting if any browser binary is missing. Treat this as
    # fatal regardless of --dry-run so a dry run accurately reflects what a
    # real run would do.
    if [[ -f "$pw_stderr_file" ]] && grep -q "browserType.launch: Executable doesn't exist" "$pw_stderr_file" 2>/dev/null; then
        local missing
        missing=$(grep -oE "ms-playwright/(firefox|webkit|chromium)[^/]*" "$pw_stderr_file" \
                  | grep -oE "(firefox|webkit|chromium)" \
                  | sort -u | tr '\n' ' ' | sed 's/ $//')
        echo "" >&2
        echo "Error: Playwright browser binaries are not installed: $missing" >&2
        echo "  Fix one:" >&2
        echo "    1) npx playwright install $missing" >&2
        echo "    2) Or set DEFPROD_PLAYWRIGHT_PROJECTS to a browser you have installed (e.g. chromium)." >&2
        echo "" >&2
        echo "Aborting before posting — partial results would corrupt DefProd state." >&2
        exit 1
    fi
}

# parse_playwright_results <results_json[,results_json...]> <areas_root>
# Reads the Playwright JSON reporter output and emits per-story status objects
# (one JSON array on stdout) matching the per-story-results.json schema.
#
# Accepts a COMMA-SEPARATED list of report files, whose suites are unioned. A
# run may legitimately be split across several reports — the DefProd nightly,
# for one, runs a parallel pass and then an @exclusive single-worker pass and
# writes one report each. Parsing only the first would mark every story in the
# second as unrun.
parse_playwright_results() {
    local results_spec="$1"
    local areas_root="$2"
    local results_json="$results_spec"

    if [[ "$results_spec" == *,* ]]; then
        local -a _files=() _present=()
        IFS=',' read -ra _files <<< "$results_spec"
        for _f in "${_files[@]}"; do
            [[ -f "$_f" ]] && _present+=("$_f")
        done
        [[ ${#_present[@]} -gt 0 ]] || { echo "[]"; return 0; }
        results_json="$RESULTS_DIR/playwright-merged.json"
        jq -s '{ suites: (map(.suites // []) | add) }' "${_present[@]}" > "$results_json" \
            || { echo "[]"; return 0; }
    fi

    [[ -f "$results_json" ]] || { echo "[]"; return 0; }

    jq --slurpfile r "$results_json" --arg areasRoot "$areas_root" '
        # Collect every spec.
        ($r[0].suites // []) as $suites |
        [($suites[] | .. | .specs? // empty | .[]) |
            {
                file: .file,
                title: .title,
                tests: [.tests[] | {
                    status: .status,
                    expectedStatus: (.expectedStatus // "passed"),
                    annotationTypes: [(.annotations // [])[] | .type],
                    results: [.results[] | .status]
                }]
            }
        ] as $allSpecs |

        # Group specs by inferred (areaKey, storyKey) from path segments.
        # Spec file paths look like .../areas/<AREA>/<STORY-KEY>/<name>.spec.ts
        # or .../<AREA>/<STORY-KEY>/<name>.spec.ts (no /areas/).
        [$allSpecs[] |
            # Story keys may have multiple dash-segments (e.g. CORE-MOB-10) —
            # use a non-greedy quantifier on the dash-segment so the trailing
            # /<file>.spec.ts portion can still be matched.
            # (?:^|/) — Playwright reports `file` relative to the common ancestor
            # of the discovered specs, NOT to testDir. Where every spec lives under
            # one story tree that ancestor collapses onto it, so the path can BEGIN
            # at the area segment with no leading slash. Requiring one matched
            # nothing and reported a whole suite as unrun.
            (.file | capture("(?:^|/)(?<areaKey>[A-Z0-9_]+)/(?<storyKey>[A-Z0-9_]+(?:-[A-Z0-9_]+)+)/[^/]+\\.spec\\.ts$")) as $m |
            select($m != null) |
            . + { areaKey: $m.areaKey, storyKey: $m.storyKey }
        ] |
        group_by(.areaKey + "/" + .storyKey) |
        [.[] |
            (.[0].areaKey) as $areaKey | (.[0].storyKey) as $storyKey |

            # Deduplicate by title across browser projects.
            (group_by(.title) | [.[] |
                [.[].tests[]] as $allTests |
                ([$allTests[] | select(.status != "skipped")] | length) as $ranCount |
                ([$allTests[] | select(.status == "unexpected")] | length > 0) as $failed |
                {
                    title: .[0].title,
                    failed: $failed,
                    flaky: ([$allTests[] | .results[] | select(. == "flaky")] | length > 0),
                    skippedOnly: ($ranCount == 0),
                    # Known failing: test.fail() whose defect is still present (it
                    # failed as expected), or test.fixme (declared broken, not run).
                    # A test.fail() whose defect is FIXED reports "unexpected" and
                    # stays a real failure, so the stale marker gets flipped.
                    known: (($failed | not) and (
                        ([$allTests[] | select(.expectedStatus == "failed" and .status == "expected")] | length > 0)
                        or ([$allTests[] | .annotationTypes[] | select(. == "fixme")] | length > 0)
                    ))
                }
            ]) as $dedupedSpecs |

            ([$dedupedSpecs[] | select((.skippedOnly | not) or .known)]) as $activeSpecs |
            ([$dedupedSpecs[] | select(.skippedOnly and (.known | not))]) as $skippedSpecs |

            ($activeSpecs | length) as $total |
            ([$activeSpecs[] | select(.known)] | length) as $known |
            ([$activeSpecs[] | select((.failed | not) and (.known | not))] | length) as $passed |
            ([$activeSpecs[] | select(.failed) | select(.flaky)] | length) as $flaky |
            ($total - $passed - $flaky - $known) as $failed |
            ($skippedSpecs | length) as $skipped |

            # An all-skipped story (no active specs) has NO pass/fail outcome — it
            # must be null, not "passing". Defaulting 0-active to "passing" wrongly
            # painted all-skipped stories green on the dashboard.
            (if $total == 0 then null
             elif $failed > 0 then "failing"
             elif $flaky > 0 then "flaky"
             elif $known > 0 then "knownFailing"
             else "passing" end) as $result |

            ([$activeSpecs[] | select(.failed) | .title] | unique) as $failedTitles |
            ([$activeSpecs[] | select(.known) | .title] | unique) as $knownTitles |

            {
                areaKey: $areaKey,
                storyKey: $storyKey,
                result: $result,
                totalTests: $total,
                passedTests: $passed,
                failedTests: $failed,
                flakyTests: $flaky,
                skippedTests: $skipped,
                failedTestTitles: $failedTitles,
                knownFailingTests: $known,
                knownFailingTestTitles: $knownTitles,
                lastRunAt: (now | todate)
            }
        ]
    ' <<< '{}'
}

# run_vitest_suite <dir> <config> <output_json>
run_vitest_suite() {
    local dir="$1"
    local config="$2"
    local out_json="$3"

    local config_abs
    config_abs=$(cd "$(dirname "$config")" && pwd)/$(basename "$config")

    npx vitest run -c "$config_abs" --reporter=json --outputFile="$out_json" "$dir" 2>/dev/null || true
}

# run_jest_suite <dir> <config> <output_json>
run_jest_suite() {
    local dir="$1"
    local config="$2"
    local out_json="$3"

    local config_abs
    config_abs=$(cd "$(dirname "$config")" && pwd)/$(basename "$config")

    npx jest --config="$config_abs" --json --outputFile="$out_json" "$dir" 2>/dev/null || true
}

# build_known_failing_markers <results_json> <suite_dir>
# Vitest's and Jest's JSON reporters carry NO marker for it.fails / test.failing:
# a known-failing test whose defect is still present simply reports "passed".
# So the markers are read from the spec SOURCE. For every file the report names,
# emits { "<name as reported>": ["<title>", ...] } — the first string-literal
# argument of each it/test(.concurrent|.only|.sequential)*.fails|failing( call.
# A report adopted from another machine names paths that do not exist here; the
# file is then found under <suite_dir> by its last three path segments
# (<AREA>/<STORY>/<file>, or <dir>/<dir>/<KEY>.test.ts for system suites).
build_known_failing_markers() {
    local results_json="$1"
    local suite_dir="$2"
    local out="{}"
    local name src tail titles
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        src="$name"
        if [[ ! -f "$src" && -n "$suite_dir" && -d "$suite_dir" ]]; then
            tail=$(awk -F/ '{ n=NF; if (n>=3) print $(n-2)"/"$(n-1)"/"$n; else print $0 }' <<< "$name")
            src=$(find "$suite_dir" -path "*/$tail" -type f 2>/dev/null | head -n 1)
        fi
        [[ -n "$src" && -f "$src" ]] || continue
        titles=$(jq -Rs '
            [scan("\\b(?:it|test)(?:\\.(?:concurrent|only|sequential))*\\.(?:fails|failing)\\s*\\(\\s*(?:\u0027((?:[^\u0027\\\\]|\\\\.)*)\u0027|\"((?:[^\"\\\\]|\\\\.)*)\"|`((?:[^`$\\\\]|\\\\.)*)`)")
             | map(select(. != null)) | .[0]
             | gsub("\\\\(?<c>.)"; .c)]
        ' "$src" 2>/dev/null) || continue
        [[ "$titles" == "[]" ]] && continue
        out=$(jq --arg f "$name" --argjson t "$titles" '. + { ($f): $t }' <<< "$out")
    done < <(jq -r '(.testResults // [])[] | .name' "$results_json" 2>/dev/null)
    echo "$out"
}

# parse_jest_compat_results <results_json> <suite_dir>
# Vitest's JSON reporter is Jest-compatible. Both produce { testResults: [
#   { name: <spec.test.ts path>, status, assertionResults: [ {title, fullName, status, ...} ] }
# ]}.
parse_jest_compat_results() {
    local results_json="$1"
    local suite_dir="${2:-}"

    [[ -f "$results_json" ]] || { echo "[]"; return 0; }

    local markers_json="$RESULTS_DIR/known-failing-markers.$$.json"
    build_known_failing_markers "$results_json" "$suite_dir" > "$markers_json"

    jq --slurpfile r "$results_json" --slurpfile k "$markers_json" '
        ($r[0].testResults // []) as $files |

        # For each spec file: extract (areaKey, storyKey) from the path.
        # Path looks like .../areas/<AREA>/<STORY-KEY>/<name>.test.ts
        # or .../<AREA>/<STORY-KEY>/<name>.test.ts.
        [$files[] |
            # Story keys may have multiple dash-segments (e.g. CORE-MOB-10).
            (.name | capture("(?:^|/)(?<areaKey>[A-Z0-9_]+)/(?<storyKey>[A-Z0-9_]+(?:-[A-Z0-9_]+)+)/[^/]+\\.test\\.ts$")) as $m |
            select($m != null) |
            .name as $file |
            {
                areaKey: $m.areaKey,
                storyKey: $m.storyKey,
                tests: [(.assertionResults // [])[] | . + { known: ((.title as $t | ($k[0][$file] // []) | index($t)) != null) }]
            }
        ] |

        # Group by (areaKey, storyKey) — handles the case where a story has
        # multiple spec files (rare, but possible).
        group_by(.areaKey + "/" + .storyKey) |

        [.[] |
            (.[0].areaKey) as $areaKey |
            (.[0].storyKey) as $storyKey |
            ([.[] | .tests[]]) as $allTests |

            ($allTests | length) as $total |
            # it.fails / test.failing report "passed" while their defect is still
            # present. The source scan marks them; they are known failing, never
            # passed. Once the defect is fixed they report "failed" — a real
            # failure, so the stale marker gets flipped.
            ([$allTests[] | select(.status == "passed" and .known)] | length) as $known |
            ([$allTests[] | select(.status == "passed" and (.known | not))] | length) as $passed |
            ([$allTests[] | select(.status == "failed")] | length) as $failed |
            ([$allTests[] | select(.status == "pending" or .status == "skipped" or .status == "todo")] | length) as $skipped |

            # Vitest/Jest do not have a native "flaky" concept; report 0.
            0 as $flaky |

            # The backend TestResult enum is passing|failing|flaky only.
            # All-skipped stories map to null (no usable result), not the
            # placeholder string "no-run" (which the backend rejects with
            # "Invalid Request").
            (if $failed > 0 then "failing"
             elif $known > 0 then "knownFailing"
             elif $passed > 0 then "passing"
             else null end) as $result |

            ([$allTests[] | select(.status == "failed") | .title] | unique) as $failedTitles |
            ([$allTests[] | select(.status == "passed" and .known) | .title] | unique) as $knownTitles |

            {
                areaKey: $areaKey,
                storyKey: $storyKey,
                result: $result,
                totalTests: $total,
                passedTests: $passed,
                failedTests: $failed,
                flakyTests: $flaky,
                skippedTests: $skipped,
                failedTestTitles: $failedTitles,
                knownFailingTests: $known,
                knownFailingTestTitles: $knownTitles,
                lastRunAt: (now | todate)
            }
        ]
    ' <<< '{}'
}

# parse_system_results <results_json>
# Like parse_jest_compat_results, but for filename-keyed `system` suites: the
# (areaKey, storyKey) is read from the test file's BASENAME (<STORY-KEY>.test.ts)
# rather than its directory path, because system tests live under code-module
# directories, not areas/<AREA>/<STORY>/. Files not named like a story key
# (e.g. user-events.test.ts) are ignored.
parse_system_results() {
    local results_json="$1"
    local suite_dir="${2:-}"

    [[ -f "$results_json" ]] || { echo "[]"; return 0; }

    local markers_json="$RESULTS_DIR/known-failing-markers.$$.json"
    build_known_failing_markers "$results_json" "$suite_dir" > "$markers_json"

    jq --slurpfile r "$results_json" --slurpfile k "$markers_json" '
        ($r[0].testResults // []) as $files |

        [$files[] |
            (.name | capture("(?:^|/)(?<storyKey>[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)+)\\.test\\.ts$")) as $m |
            select($m != null) |
            .name as $file |
            {
                areaKey: ($m.storyKey | split("-")[0]),
                storyKey: $m.storyKey,
                tests: [(.assertionResults // [])[] | . + { known: ((.title as $t | ($k[0][$file] // []) | index($t)) != null) }]
            }
        ] |

        group_by(.areaKey + "/" + .storyKey) |

        [.[] |
            (.[0].areaKey) as $areaKey |
            (.[0].storyKey) as $storyKey |
            ([.[] | .tests[]]) as $allTests |

            ($allTests | length) as $total |
            # it.fails / test.failing report "passed" while their defect is still
            # present. The source scan marks them; they are known failing, never
            # passed. Once the defect is fixed they report "failed" — a real
            # failure, so the stale marker gets flipped.
            ([$allTests[] | select(.status == "passed" and .known)] | length) as $known |
            ([$allTests[] | select(.status == "passed" and (.known | not))] | length) as $passed |
            ([$allTests[] | select(.status == "failed")] | length) as $failed |
            ([$allTests[] | select(.status == "pending" or .status == "skipped" or .status == "todo")] | length) as $skipped |

            0 as $flaky |

            (if $failed > 0 then "failing"
             elif $known > 0 then "knownFailing"
             elif $passed > 0 then "passing"
             else null end) as $result |

            ([$allTests[] | select(.status == "failed") | .title] | unique) as $failedTitles |
            ([$allTests[] | select(.status == "passed" and .known) | .title] | unique) as $knownTitles |

            {
                areaKey: $areaKey,
                storyKey: $storyKey,
                result: $result,
                totalTests: $total,
                passedTests: $passed,
                failedTests: $failed,
                flakyTests: $flaky,
                skippedTests: $skipped,
                failedTestTitles: $failedTitles,
                knownFailingTests: $known,
                knownFailingTestTitles: $knownTitles,
                lastRunAt: (now | todate)
            }
        ]
    ' <<< '{}'
}

# ---- Step 2 + 3: per-suite coverage + run + parse ----

for suite_spec in "${TEST_SUITES[@]}"; do
    IFS=':' read -r suite_harness suite_dir suite_config <<< "$suite_spec"
    echo ""
    echo "Suite: $suite_harness  $suite_dir"

    # Collect this suite's covered <areaKey>/<storyKey> list.
    suite_covered_file="$RESULTS_DIR/${suite_harness}-covered.txt"
    walk_suite_coverage "$suite_harness" "$suite_dir" > "$suite_covered_file"
    suite_count=$(wc -l < "$suite_covered_file" | tr -d ' ')
    echo "  Covered stories: $suite_count"

    # Merge into global covered set.
    if [[ "$suite_count" -gt 0 ]]; then
        jq --rawfile new "$suite_covered_file" '
            . as $existing |
            ($new | split("\n") | map(select(length > 0))) as $added |
            ($existing + $added | unique)
        ' "$RESULTS_DIR/covered-paths.json" > "$RESULTS_DIR/covered-paths.json.tmp" && \
        mv "$RESULTS_DIR/covered-paths.json.tmp" "$RESULTS_DIR/covered-paths.json"
    fi

    # Skip the run if requested or nothing to run.
    [[ "$SKIP_RUN" == "true" ]] && continue
    [[ "$suite_count" -eq 0 ]] && continue

    suite_results_raw="$RESULTS_DIR/${suite_harness}-raw.json"
    suite_results_parsed="$RESULTS_DIR/${suite_harness}-parsed.json"

    # Adopted report: some other runner already produced this suite's results,
    # so parse those instead of running the suite again.
    suite_adopted="${ADOPTED_REPORTS[${suite_harness}:${suite_dir}]:-}"
    if [[ -n "$suite_adopted" ]]; then
        suite_results_raw="$suite_adopted"
        echo "  Adopting report: $suite_adopted"
    elif [[ "$ADOPT_ONLY" == "true" ]]; then
        # Another runner owns execution. Running the suite here would use a
        # different configuration and environment from the one it intended, so
        # the suite's covered stories are posted as not run instead.
        echo "  No adopted report and --adopt-only set — not running; its covered stories post as not run"
        continue
    fi

    case "$suite_harness" in
        playwright)
            if [[ -z "$suite_adopted" ]]; then
                echo "  Running Playwright..."
                run_playwright_suite "$suite_dir" "$suite_config" "$suite_covered_file" "$suite_results_raw"
            fi
            areas_root="$suite_dir"
            [[ -d "$suite_dir/areas" ]] && areas_root="$suite_dir/areas"
            parse_playwright_results "$suite_results_raw" "$areas_root" > "$suite_results_parsed"
            ;;
        vitest)
            if [[ -z "$suite_adopted" ]]; then
                echo "  Running Vitest..."
                run_vitest_suite "$suite_dir" "$suite_config" "$suite_results_raw"
            fi
            parse_jest_compat_results "$suite_results_raw" "$suite_dir" > "$suite_results_parsed"
            ;;
        system)
            # Filename-keyed unit tests, run via Vitest; attribute by basename.
            if [[ -z "$suite_adopted" ]]; then
                echo "  Running Vitest (system)..."
                run_vitest_suite "$suite_dir" "$suite_config" "$suite_results_raw"
            fi
            parse_system_results "$suite_results_raw" "$suite_dir" > "$suite_results_parsed"
            ;;
        jest)
            if [[ -z "$suite_adopted" ]]; then
                echo "  Running Jest..."
                run_jest_suite "$suite_dir" "$suite_config" "$suite_results_raw"
            fi
            parse_jest_compat_results "$suite_results_raw" "$suite_dir" > "$suite_results_parsed"
            ;;
        *)
            echo "  Unknown harness — skipping" >&2
            continue
            ;;
    esac

    parsed_count=$(jq 'length' "$suite_results_parsed")
    echo "  Parsed results for $parsed_count stories"

    # Merge into the global per-story results accumulator. If a story already
    # has a result, keep the existing one (suites are expected to cover disjoint
    # areas; first-wins is the safer rule).
    #
    # NOTE: bind (areaKey + "/" + storyKey) to $k BEFORE the index() call —
    # inside `index(...)` the value expression is re-evaluated against
    # $existingKeys (an array), which would throw "Cannot index array with
    # string 'storyKey'".
    jq --slurpfile new "$suite_results_parsed" '
        . as $existing |
        $new[0] as $added |
        ($existing | map(.areaKey + "/" + .storyKey)) as $existingKeys |
        $existing + [$added[] |
            (.areaKey + "/" + .storyKey) as $k |
            select(($existingKeys | index($k)) | not)
        ]
    ' "$RESULTS_DIR/per-story-results.json" > "$RESULTS_DIR/per-story-results.json.tmp" && \
    mv "$RESULTS_DIR/per-story-results.json.tmp" "$RESULTS_DIR/per-story-results.json"
done

# ---- Step 4: Build per-story statuses array ----

# Start from the API story list, then enrich each story with coverage + result.
#
# Result fields come only from what THIS run measured ($r). A story the run has
# no result for — quarantined, filtered out, absent from an adopted report, or a
# suite --adopt-only skipped — is posted with null results ("not run"). Nothing
# is read back from the server: the payload is a function of this run alone, so
# re-running the same inputs always posts the same statuses, and one bad run can
# never leave a result behind that later runs keep re-posting.
STATUSES_FILE="$RESULTS_DIR/statuses.json"
echo "$STORIES_JSON" | jq \
    --slurpfile covered "$RESULTS_DIR/covered-paths.json" \
    --slurpfile results "$RESULTS_DIR/per-story-results.json" '
    [.data[] |
        . as $story |
        ($story.key | split("-")[0]) as $areaKey |
        ($areaKey + "/" + $story.key) as $path |
        ([$results[0][] | select(.areaKey == $areaKey and .storyKey == $story.key)] | first) as $r |
        ({
            userStoryId: $story._id,
            storyKey: $story.key,
            areaId: ($story.areaId // ""),
            areaKey: $areaKey,
            storyTitle: ($story.title // null),
            coverage: (
                if (($story.testExemptReason // "") | length) > 0 then "exempt"
                elif ($covered[0] | index($path)) then "covered"
                else "uncovered" end
            ),
            testExemptReason: ($story.testExemptReason // null),
            storyStatus: ($story.status // null),
            surface: ($story.surface // null),
            result: null,
            totalTests: null,
            passedTests: null,
            failedTests: null,
            flakyTests: null,
            skippedTests: null,
            failedTestTitles: [],
            knownFailingTests: null,
            knownFailingTestTitles: [],
            lastRunAt: null
        }) | if $r != null then
            . + {
                result: $r.result,
                totalTests: $r.totalTests,
                passedTests: $r.passedTests,
                failedTests: $r.failedTests,
                flakyTests: $r.flakyTests,
                skippedTests: $r.skippedTests,
                failedTestTitles: $r.failedTestTitles,
                knownFailingTests: ($r.knownFailingTests // 0),
                knownFailingTestTitles: ($r.knownFailingTestTitles // []),
                lastRunAt: $r.lastRunAt
            }
        else . end
    ]' > "$STATUSES_FILE"

echo ""
echo "Per-story summary:"
jq -r '.[] | "  \(.storyKey): \(.coverage) / \(.result // "no-run") \(.passedTests // "-")/\(.totalTests // "-") \(if (.failedTestTitles | length) > 0 then "FAILED: " + (.failedTestTitles | join(", ")) else "" end)\(if (.knownFailingTestTitles | length) > 0 then " KNOWN FAILING: " + (.knownFailingTestTitles | join(", ")) else "" end)"' "$STATUSES_FILE"

# ---- Step 5: Build and post payload ----

AREA_KEYS_ARRAY=$(printf '%s\n' "${AREA_KEYS[@]:-}" | jq -R . | jq -s .)

PAYLOAD_FILE="$RESULTS_DIR/payload.json"
jq -n \
    --arg productId "$PRODUCT_ID" \
    --argjson areaKeys "$AREA_KEYS_ARRAY" \
    --slurpfile statuses "$STATUSES_FILE" \
    '{
        name: "syncStoryTestStatus",
        input: {
            productId: $productId,
            areaKeys: $areaKeys,
            statuses: $statuses[0]
        }
    }' > "$PAYLOAD_FILE"

if [[ "$DRY_RUN" == "true" ]]; then
    echo ""
    echo "=== DRY RUN — payload ==="
    jq . "$PAYLOAD_FILE"
    exit 0
fi

# `storyStatus` and `surface` are for LOCAL tooling, not the server. They are
# not part of the syncStoryTestStatus input, and nothing server-side wants them:
# the dashboard already joins each record to its user story. They exist in the
# payload purely so tools that read the DRY RUN above (coverage checkers, sweep
# runners) can tell a backlog story from a built one, and a UI story from an
# API/MCP/CLI/system one, without a second round-trip — which is why they are
# stripped HERE rather than never added. The server rejects undeclared keys
# inside a status record, so posting them would fail the whole sync.
POST_PAYLOAD_FILE="$RESULTS_DIR/payload.post.json"
jq 'del(.input.statuses[] | .storyStatus, .surface)' "$PAYLOAD_FILE" > "$POST_PAYLOAD_FILE"

echo ""
echo "Posting results to DefProd..."

post_payload() {
    api_post "@$1"
}

RESPONSE=$(post_payload "$POST_PAYLOAD_FILE")

# A server that predates known-failing reporting refuses the new fields (it
# rejects undeclared keys) and the new result value. Rather than lose the whole
# sync, re-post in the older shape with every known failure folded into the
# failures — so a known-broken story still reads as failing, never as passing.
if [[ "$(echo "$RESPONSE" | jq -r '.meta.error // false')" == "true" ]] \
    && echo "$RESPONSE" | grep -qi 'knownFailing'; then
    echo "Warning: this DefProd server does not accept known-failing results yet;" >&2
    echo "         re-posting with known failures reported as failures." >&2
    LEGACY_PAYLOAD_FILE="$RESULTS_DIR/payload.legacy.json"
    jq '.input.statuses |= map(
            (.knownFailingTests // 0) as $k |
            (.knownFailingTestTitles // []) as $kt |
            del(.knownFailingTests, .knownFailingTestTitles)
            | if $k > 0 then
                .failedTests = ((.failedTests // 0) + $k)
                | .failedTestTitles = ((.failedTestTitles + $kt) | unique)
                | .result = (if .result == "knownFailing" then "failing" else .result end)
              else . end
        )' "$POST_PAYLOAD_FILE" > "$LEGACY_PAYLOAD_FILE"
    RESPONSE=$(post_payload "$LEGACY_PAYLOAD_FILE")
fi

UPSERTED=$(echo "$RESPONSE" | jq -r '.data.upsertedCount // "?"')
DELETED=$(echo "$RESPONSE" | jq -r '.data.deletedCount // "?"')
ERROR=$(echo "$RESPONSE" | jq -r '.meta.error // false')

if [[ "$ERROR" == "true" ]]; then
    echo "Error: $(echo "$RESPONSE" | jq -r '.error.details // .error.title // "unknown"')" >&2
    exit 1
fi

echo "Done. Upserted: $UPSERTED, Deleted: $DELETED"

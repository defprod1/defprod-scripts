#!/usr/bin/env bash
#
# defprod-stamp.sh — stamp a DefProd change-pipeline stage from a CI/CD hook.
#
# Calls finishChangeStage (or startChangeStage with --start) for the change(s)
# correlated with the current git state. Designed to sit at the tail (or head)
# of build/package/deploy steps:
#
#   ./defprod-stamp.sh --stage build                 # finish 'build' for the current change
#   ./defprod-stamp.sh --stage build --start          # mark 'build' in progress (pipeline head)
#   ./defprod-stamp.sh --stage ship --range "$BEFORE..$AFTER"   # batched deploy: stamp every change in the range
#
# Correlation (in order):
#   1. --key CHG-NN (or <slug>/CHG-NN)     explicit
#   2. branch matching chg/<slug>/CHG-NN-* (or legacy chg/CHG-NN-*) (current, or --branch)
#   3. 'Change: <slug>/CHG-NN' trailers    on HEAD, or across --range
#      'Change: <slug>/CHG-NN:<stage>'    optional stage ceiling on any trailer
#
# The commit trailer is product-scoped by slug (a bare CHG-NN key is only unique
# WITHIN a product). Each resolved key carries its owning product slug; the slug
# is resolved to a productId via getProductBySlug, so one push range spanning
# several products in a monorepo stamps each against the correct product. A
# legacy bare 'Change: CHG-NN' trailer (or a branch/--key correlation, which
# carry no slug) falls back to the configured DEFPROD_PRODUCT_ID.
#
# --- usage:begin ---
# Usage:
#   ./defprod-stamp.sh --stage <stage> [options]
#
#   --stage             Pipeline stage: merge|push|build|package|staging|ship
#                       (required for --start and finish; ignored by --cancel/--fail)
#
#   Trailer stage ceiling: a commit may declare the furthest stage it delivers as
#   'Change: <slug>/CHG-NN:<stage>'. A stamp beyond every declared ceiling is sent
#   as a no-op rather than advancing the change. Tooling that WRITES the suffix must
#   confirm this support marker is present first, because an older copy of this
#   script silently truncates the suffix and treats the commit as delivering the
#   change in full. Support marker: supports-trailer-stage-ceiling
#
#   Shipped changes: a start or finish for a change that has already shipped is
#   not sent, because a shipped record is frozen and the server would only reject
#   it. The script prints a WARNING naming the commit whose Change: trailer points
#   at the shipped change instead: either that trailer reuses a shipped change's
#   key, or the range baseline is behind a commit that already shipped. Support
#   marker: skips-shipped-start-finish
#   --start             Call startChangeStage (mark the stage in progress)
#   --cancel            Call cancelChangeStage — cancel the in-progress stage
#                       work, returning it to not started (ignores --stage)
#   --fail              Call failChangeStage — report the in-progress stage as
#                       FAILED (ignores --stage). Use when the stage was attempted
#                       and did not succeed, e.g. from a CI EXIT trap: the stage is
#                       recorded as failed rather than reverted to not started, so
#                       an aborted run is not mistaken for one that never began.
#                       Pair it with --note carrying the reason (stage, exit code).
#                       --cancel and --fail skip a change that has no stage work
#                       in progress (it reports "skipped: no in-progress stage"
#                       and sends nothing), because the server would only reject
#                       the call. A --range re-failed by a second failed build is
#                       the usual source. Support marker:
#                       skips-not-in-progress-fail-cancel
#   --key               Explicit change key (e.g. CHG-07) — skips git correlation
#   --branch            Branch name to parse instead of the current branch
#   --range             Git rev range (e.g. abc123..def456) — stamps EVERY distinct
#                       change key found in the range's commit trailers
#   --list-changes      Correlation-only mode: print the change(s) the correlation
#                       resolves, one JSON object per line on stdout, and stamp
#                       NOTHING. Use it when something downstream must act on the
#                       set of changes a git range carries — recording a deployment
#                       run, generating release notes or a changelog — rather than
#                       reimplementing trailer parsing, slug→productId resolution
#                       and the change lookup in a second script that will drift.
#                       Each line: {"key","slug","productId","changeId"}; slug is
#                       null for a slug-less correlation. stdout carries data only,
#                       every diagnostic goes to stderr, so a caller can read the
#                       list without filtering. Cannot be combined with
#                       --stage/--start/--cancel/--fail/--note. Needs only read
#                       access — it calls no mutating use case.
#   --note              Optional note for the change's event trail
#   --product-id        Fallback Product ID for slug-less correlations
#                       (or DEFPROD_PRODUCT_ID env var, or .defprod/defprod.json).
#                       Slug-prefixed trailers resolve their own productId.
#   --api-url           API base URL, e.g. https://app.defprod.com/api/v1/rpc (or DEFPROD_API_URL)
#   --api-key           API key with read-write product scope. Prefer DEFPROD_API_KEY
#                       or the env file: a value on the command line is visible to
#                       every user on the machine (ps, /proc) and lands in shell
#                       history and CI logs. Kept for compatibility.
#   --env-file          Explicit env file to load (else .defprod/defprod.env, legacy .defprod.env)
#   --insecure          Do NOT verify the server's TLS certificate (or
#                       DEFPROD_INSECURE=true, from the environment or the env file;
#                       only the exact value 'true' turns it on). Last resort — see
#                       TLS certificates below.
#   --init              Interactively write the .defprod/ config and exit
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
# Config resolution (first writer wins): CLI flags > exported env vars >
# --env-file/DEFPROD_ENV_FILE > .defprod/defprod.env (git-ignored secrets) >
# .defprod/defprod.json (committed: productId, apiUrl) > legacy .defprod.env.
#
# Exit codes:
#   0  Success. For --list-changes, the correlation COMPLETED — the list may
#      still be legitimately empty (the range carried no tracked change).
#   2  Bad arguments.
#   3  --list-changes only: the correlation could NOT be completed (unreadable
#      rev range, missing API config, or a key that did not resolve to a change).
#      stdout is an incomplete answer and must not be treated as the answer.
#
# Stamping NEVER returns 3: a missed stamp is a visibility bug, not a deploy
# blocker, so every stamp path logs to stderr and exits 0. Listing is held to a
# stricter contract because its output IS the result — a caller that recorded an
# empty list as fact would assert the deploy carried nothing, which is worse than
# a missing stamp.
# --- usage:end ---

set -u

# ---------------------------------------------------------------------------
# Help — prints the usage block above, verbatim, from this file's own header.
#
# Also the capability-probe surface: a CI caller that wants to use a flag this
# script may be too old to know (`--fail`, say) can grep `--help` for it rather
# than discovering the gap as an "Unknown argument" exit 2 mid-pipeline. Keep
# every supported flag named in the header block for that to keep working.
#
# The block is delimited by sentinel comments rather than an absolute line range.
# It used to be `sed -n '25,58p'`, whose bounds sat exactly on the first and last
# lines with no slack: documenting a new flag pushed the tail off the end (or,
# for a line added above, started the help mid-sentence) and silently truncated
# --help. That is precisely the surface a CI caller probes for flag support, so
# the failure mode was a caller not finding a flag we do ship and downgrading.
# ---------------------------------------------------------------------------
print_usage() {
    sed -n '/^# --- usage:begin ---$/,/^# --- usage:end ---$/p' "$0" \
        | sed -e '1d;$d' -e 's/^# \{0,1\}//' -e 's/^#$//'
}

# ---------------------------------------------------------------------------
# Env file loading (exported env vars take precedence) — house convention
# ---------------------------------------------------------------------------
load_env_file() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        local key="${line%%=*}"
        local val="${line#*=}"
        if [[ -z "${!key:-}" ]]; then
            export "$key=$val"
        fi
    done < "$file"
}

# Load committed, non-secret config (productId, apiUrl) from .defprod/defprod.json.
# Only fills vars that are still unset, so flags / exported env / the env file win.
# jq is already a hard dependency of this script.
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
    _json_set DEFPROD_PRODUCT_ID '.productId'
    _json_set DEFPROD_API_URL '.apiUrl'
    return 0
}

init_env_file() {
    read -rp "Config directory [.defprod]: " input_dir
    local dir="${input_dir:-.defprod}"
    local json_file="$dir/defprod.json"
    local env_file="$dir/defprod.env"
    mkdir -p "$dir"
    if [[ -f "$env_file" ]]; then
        read -rp "$env_file already exists. Overwrite? [y/N] " confirm
        [[ "$confirm" =~ ^[Yy]$ ]] || exit 0
    fi
    read -rp "API URL [https://app.defprod.com/api/v1/rpc]: " input_api_url
    input_api_url="${input_api_url:-https://app.defprod.com/api/v1/rpc}"
    read -rp "Product ID: " input_product_id
    read -rp "API key: " input_api_key
    # Committed, non-secret identity. Merge into any existing defprod.json.
    if [[ -f "$json_file" ]] && command -v jq >/dev/null 2>&1; then
        local tmp
        tmp=$(jq --arg u "$input_api_url" --arg p "$input_product_id" \
            '.apiUrl=$u | .productId=$p' "$json_file") && printf '%s\n' "$tmp" > "$json_file"
    else
        cat > "$json_file" <<EOF
{
  "productId": "$input_product_id",
  "apiUrl": "$input_api_url"
}
EOF
    fi
    # Secret. Never commit this file.
    cat > "$env_file" <<EOF
DEFPROD_API_KEY=$input_api_key
EOF
    echo "Wrote $json_file (commit this) and $env_file (git-ignore this)."
    echo "Add to .gitignore: $env_file"
    exit 0
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
STAGE=""
ACTION="finishChangeStage"
EXPLICIT_KEY=""
BRANCH=""
RANGE=""
NOTE=""
LIST_CHANGES=0
INSECURE_FLAG=0
ENV_FILE_EXPLICIT="${DEFPROD_ENV_FILE:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stage) STAGE="$2"; shift 2 ;;
        --start) ACTION="startChangeStage"; shift ;;
        --cancel) ACTION="cancelChangeStage"; shift ;;
        --fail) ACTION="failChangeStage"; shift ;;
        --key) EXPLICIT_KEY="$2"; shift 2 ;;
        --branch) BRANCH="$2"; shift 2 ;;
        --range) RANGE="$2"; shift 2 ;;
        --list-changes) LIST_CHANGES=1; shift ;;
        --note) NOTE="$2"; shift 2 ;;
        --product-id) export DEFPROD_PRODUCT_ID="$2"; shift 2 ;;
        --api-url) export DEFPROD_API_URL="$2"; shift 2 ;;
        --api-key) export DEFPROD_API_KEY="$2"; shift 2 ;;
        --env-file) ENV_FILE_EXPLICIT="$2"; shift 2 ;;
        --insecure) INSECURE_FLAG=1; shift ;;
        --init) init_env_file ;;
        -h|--help) print_usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; echo >&2; print_usage >&2; exit 2 ;;
    esac
done

# --list-changes stamps nothing, so every stamping argument is meaningless with
# it. Reject the combination rather than silently ignoring it: a caller that
# believed it was stamping would otherwise get a listing and no stamp, and find
# out only when the change record turned out to have no stage times.
if [[ "$LIST_CHANGES" -eq 1 ]]; then
    if [[ "$ACTION" != "finishChangeStage" || -n "$STAGE" || -n "$NOTE" ]]; then
        echo "defprod-stamp: --list-changes cannot be combined with --stage/--start/--cancel/--fail/--note" >&2
        exit 2
    fi
fi

# cancel and fail both act on whatever stage is in progress — the server resolves
# it — so neither needs (or uses) --stage. --list-changes performs the same
# correlation but takes no action, so it needs no stage either.
if [[ -z "$STAGE" && "$ACTION" != "cancelChangeStage" && "$ACTION" != "failChangeStage" \
      && "$LIST_CHANGES" -eq 0 ]]; then
    echo "defprod-stamp: --stage is required (merge|push|build|package|staging|ship)" >&2
    exit 2
fi

# Layered config (first writer wins; flags/exported vars already set above).
[[ -n "$ENV_FILE_EXPLICIT" ]] && load_env_file "$ENV_FILE_EXPLICIT"
load_env_file ".defprod/defprod.env"
load_json_config ".defprod/defprod.json"
load_env_file ".defprod.env"   # legacy root location (back-compat)
API_URL="${DEFPROD_API_URL:-}"
API_KEY="${DEFPROD_API_KEY:-}"
PRODUCT_ID="${DEFPROD_PRODUCT_ID:-}"

# API URL + key are always required. PRODUCT_ID is only the fallback for
# slug-less correlations (bare trailer / legacy branch / --key); slug-prefixed
# trailers and slug-prefixed (`chg/<slug>/CHG-NN`) branches resolve their own
# productId, so a multi-product monorepo CI need not set it.
if [[ -z "$API_URL" || -z "$API_KEY" ]]; then
    if [[ "$LIST_CHANGES" -eq 1 ]]; then
        # Not "no changes" — no answer. Emitting an empty list here would let a
        # caller record a misconfigured run as one that carried nothing.
        echo "defprod-stamp: missing DEFPROD_API_URL / DEFPROD_API_KEY — cannot list changes" >&2
        exit 3
    fi
    echo "defprod-stamp: missing DEFPROD_API_URL / DEFPROD_API_KEY — skipping stamp" >&2
    exit 0
fi

# ---------------------------------------------------------------------------
# DefProd API transport
# ---------------------------------------------------------------------------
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
# A transport failure is reported on stderr, without the key, and api_post
# returns curl's exit code so the caller can stop: every later call would fail
# the same way.

# Abort the run after a transport failure. Stamping still exits 0 (a missed
# stamp never blocks a deploy); a listing exits 3, because its output would be
# an incomplete answer.
transport_abort() {
    if [[ "$LIST_CHANGES" -eq 1 ]]; then
        echo "defprod-stamp: --list-changes output is INCOMPLETE — the DefProd API could not be reached" >&2
        exit 3
    fi
    echo "defprod-stamp: nothing stamped — the DefProd API could not be reached" >&2
    exit 0
}

CURL_VERSION=$(curl --version 2>/dev/null | awk 'NR==1 {print $2}')
IFS=. read -r CURL_MAJOR CURL_MINOR _ <<< "${CURL_VERSION:-0.0}"
CURL_MAJOR="${CURL_MAJOR//[!0-9]/}"; CURL_MINOR="${CURL_MINOR//[!0-9]/}"
if [[ "${CURL_MAJOR:-0}" -lt 7 || ( "${CURL_MAJOR:-0}" -eq 7 && "${CURL_MINOR:-0}" -lt 55 ) ]]; then
    echo "defprod-stamp: curl 7.55 or later is required (found: ${CURL_VERSION:-none})" >&2
    transport_abort
fi

# Only an explicit `true` turns verification off; anything else leaves it on.
# DEFPROD_INSECURE comes from the environment or an env file only — never from
# the committed .defprod/defprod.json, where one person's setting would turn
# verification off for everyone.
CURL_INSECURE_OPT=""
if [[ "$INSECURE_FLAG" -eq 1 || "${DEFPROD_INSECURE:-}" == "true" ]]; then
    CURL_INSECURE_OPT="-k"
    echo "defprod-stamp: WARNING: TLS certificate verification is OFF (--insecure / DEFPROD_INSECURE=true): the server's certificate is not checked, so the API key could be intercepted." >&2
elif [[ -n "${DEFPROD_INSECURE:-}" && "${DEFPROD_INSECURE}" != "false" ]]; then
    echo "defprod-stamp: DEFPROD_INSECURE='${DEFPROD_INSECURE}' ignored — only 'true' turns certificate verification off" >&2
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
                echo "defprod-stamp: TLS certificate verification failed for $API_URL: $msg (curl exit $rc). The API key was not sent. If the server uses a self-signed or private-CA certificate, trust it with CURL_CA_BUNDLE=/path/to/ca.pem (verification stays on); only if that is not possible, use --insecure or DEFPROD_INSECURE=true." >&2
                return
            fi
            ;;
    esac
    echo "defprod-stamp: could not reach the DefProd API at $API_URL: $msg (curl exit $rc)" >&2
}

# POST one JSON body (a string, or @file) and echo the raw response.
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
        return "$rc"
    fi
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# Correlation: resolve the change key(s) for this stamp
# ---------------------------------------------------------------------------
# Emit one `slug|key|ceilings|sha` token per correlated change (fields empty when
# the carrier has none). Parses the product-scoped `Change: <slug>/CHG-NN`
# trailer, the legacy bare `Change: CHG-NN`, and the optional stage suffix
# `Change: <slug>/CHG-NN:<stage>`.
#
# The suffix declares the furthest stage that COMMIT is entitled to advance its
# change to. A commit without one delivers the change in full, which is the
# default and the majority case, so the format stays backward compatible.
#
# Note the regex previously ended at the key, and `grep -oE` matches a prefix: a
# suffixed trailer read by an older copy of this script silently truncates to
# `<slug>/CHG-NN` and is treated as delivering the change in full. That is the
# dangerous direction of version skew, which is why the tooling that WRITES the
# suffix must check this script supports it first.

# Extract the raw trailers from one commit message on stdin, as `slug|key|ceiling`.
parse_trailers_raw() {
    grep -oE '^Change:[[:space:]]+([a-z0-9][a-z0-9-]*/)?CHG-[0-9]+(:[A-Za-z][A-Za-z0-9]*)?' 2>/dev/null \
        | sed -E 's/^Change:[[:space:]]+//' \
        | awk -F'[/:]' '{
              if (NF == 3)      { print $1 "|" $2 "|" $3 }
              else if (NF == 2) { if ($0 ~ /\//) print $1 "|" $2 "|"; else print "|" $1 "|" $2 }
              else              { print "|" $1 "|" }
          }' \
        | sort -u
}

# Aggregate the trailers across a set of commits, newest first on stdin (one sha
# per line), into one `slug|key|ceilings|sha` token per change.
#
# Aggregation matters because a deploy range routinely carries SEVERAL commits for
# one change — a design commit and the landing commit often ship in the same
# deploy — and the landing is what entitles the ship. So:
#
#   * if ANY commit for the change carried no suffix, the change is unbounded and
#     the ceilings field is emitted empty;
#   * otherwise every declared ceiling is passed through, comma separated, and the
#     server decides using the one stage order there is. Ordering deliberately
#     does NOT live in this script: a second copy of it here would drift from the
#     first, which has happened before in this pipeline.
#
# `sha` is the NEWEST commit carrying the change in the range — the landing, in
# the usual case — and is what makes the stamp idempotent: the server refuses a
# second advance of the same stage from the same commit, however many times a
# range re-includes it.
aggregate_trailers() {
    awk -F'|' '
        {
            sha = $4; slug = $1; key = $2; ceiling = $3;
            id = slug "|" key;
            if ( !(id in firstsha) ) { firstsha[id] = sha; order[++n] = id; }
            if ( ceiling == "" ) { unbounded[id] = 1; }
            else if ( !(id in unbounded) ) {
                if ( ceilings[id] == "" ) ceilings[id] = ceiling;
                else if ( index("," ceilings[id] ",", "," ceiling ",") == 0 ) ceilings[id] = ceilings[id] "," ceiling;
            }
        }
        END {
            for ( i = 1; i <= n; i++ ) {
                id = order[i];
                c = (id in unbounded) ? "" : ceilings[id];
                print id "|" c "|" firstsha[id];
            }
        }
    '
}

resolve_keys() {
    if [[ -n "$EXPLICIT_KEY" ]]; then
        # Accept either a bare key or a <slug>/CHG-NN form.
        if [[ "$EXPLICIT_KEY" == */* ]]; then
            echo "${EXPLICIT_KEY%%/*}|${EXPLICIT_KEY##*/}||"
        else
            echo "|$EXPLICIT_KEY||"
        fi
        return
    fi
    if [[ -n "$RANGE" ]]; then
        # Batched deploys: every distinct change in the range gets stamped.
        # Capture git's own status before the pipe — an unreadable range (typo,
        # unfetched sha, shallow clone) otherwise looks exactly like a range that
        # genuinely carried no trailers. Returns 4 so the caller can tell them
        # apart; harmless for stamping, load-bearing for --list-changes.
        local shas
        if ! shas=$(git log --format=%H "$RANGE" 2>/dev/null); then
            return 4
        fi
        # Per-commit rather than one concatenated blob: the sha has to stay
        # attached to the trailer it came from, which a single `git log --format=%B`
        # over the whole range throws away. Newest first, as git emits them.
        local sha body
        while IFS= read -r sha; do
            [[ -n "$sha" ]] || continue
            body=$(git log -1 --format=%B "$sha" 2>/dev/null)
            printf '%s\n' "$body" | parse_trailers_raw | sed -e "s|\$|\|${sha}|"
        done <<< "$shas" | aggregate_trailers
        return 0
    fi
    local branch="${BRANCH:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null)}"
    # New form carries the product slug: chg/<slug>/CHG-NN-... The slug pattern is
    # lowercase/url-safe, so it never matches an uppercase `CHG-` — a legacy
    # chg/CHG-NN-... branch correctly falls through to the slug-less case below.
    if [[ "$branch" =~ ^chg/([a-z0-9][a-z0-9-]*)/(CHG-[0-9]+) ]]; then
        echo "${BASH_REMATCH[1]}|${BASH_REMATCH[2]}||"
        return
    fi
    if [[ "$branch" =~ ^chg/(CHG-[0-9]+) ]]; then
        # Legacy branch names carry no slug — fall back to the configured productId.
        echo "|${BASH_REMATCH[1]}||"
        return
    fi
    # HEAD's own trailer, carrying HEAD's sha so this path is de-duplicated too.
    local head_sha
    head_sha=$(git rev-parse HEAD 2>/dev/null || printf '')
    git log -1 --format=%B 2>/dev/null \
        | parse_trailers_raw \
        | sed -e "s|\$|\|${head_sha}|" \
        | aggregate_trailers
}

KEYS=$(resolve_keys)
RESOLVE_RC=$?
if [[ "$RESOLVE_RC" -ne 0 ]]; then
    echo "defprod-stamp: could not read git rev range '$RANGE'" >&2
    [[ "$LIST_CHANGES" -eq 1 ]] && exit 3
    exit 0
fi
if [[ -z "$KEYS" ]]; then
    # A genuinely empty result. For --list-changes this is a complete answer
    # (exit 0, no output), not a failure.
    echo "defprod-stamp: no change key found (branch/trailers) — nothing to stamp" >&2
    exit 0
fi

# Set when any change could not be resolved, so --list-changes can report that
# its output is partial instead of passing an under-count off as the answer.
INCOMPLETE=0

# Resolve a product slug to its productId via getProductBySlug. Echoes the
# productId on success, nothing on failure.
resolve_product_id_from_slug() {
    local slug="$1"
    local json
    json=$(api_post "{\"name\":\"getProductBySlug\",\"input\":{\"slug\":\"$slug\"}}") || return
    echo "$json" | jq -r '.data._id // empty' 2>/dev/null
}

# POST one RPC and echo the raw response body.
post_rpc() {
    local name="$1" input="$2"
    api_post "{\"name\":\"$name\",\"input\":$input}"
}

# ---------------------------------------------------------------------------
# Stamp each change (never fail the pipeline)
# ---------------------------------------------------------------------------
for TOKEN in $KEYS; do
    IFS='|' read -r SLUG KEY CEILINGS COMMIT_SHA <<< "$TOKEN"

    # Product resolution: a slug in the trailer names its own product; otherwise
    # fall back to the configured DEFPROD_PRODUCT_ID.
    PID="$PRODUCT_ID"
    if [[ -n "$SLUG" ]]; then
        RESOLVED=$(resolve_product_id_from_slug "$SLUG") || transport_abort
        if [[ -n "$RESOLVED" ]]; then
            PID="$RESOLVED"
        elif [[ "$LIST_CHANGES" -eq 1 ]]; then
            # No fallback when listing. A CHG-NN key is unique only WITHIN a
            # product, so resolving another product's key against the configured
            # productId can return a real change that this range never carried —
            # a confidently wrong id, not a miss. That trade is acceptable for a
            # stamp (worst case: one stage time on the wrong change, visible in
            # the change's own event trail) and not for a list, whose output is
            # the answer. Drop it and mark the answer partial.
            echo "defprod-stamp: slug '$SLUG' (for $KEY) did not resolve to a product — omitting from the list" >&2
            INCOMPLETE=1
            continue
        else
            echo "defprod-stamp: slug '$SLUG' (for $KEY) did not resolve to a product — falling back to configured productId" >&2
        fi
    fi
    if [[ -z "$PID" ]]; then
        echo "defprod-stamp: no productId for $KEY (no slug resolved and DEFPROD_PRODUCT_ID unset) — skipping" >&2
        INCOMPLETE=1
        continue
    fi

    CHANGE_JSON=$(api_post "{\"name\":\"getChange\",\"input\":{\"productId\":\"$PID\",\"key\":\"$KEY\"}}") \
        || transport_abort
    CHANGE_ID=$(echo "$CHANGE_JSON" | jq -r '.data._id // empty' 2>/dev/null)
    if [[ -z "$CHANGE_ID" ]]; then
        echo "defprod-stamp: change $KEY not found in product $PID — skipping" >&2
        INCOMPLETE=1
        continue
    fi

    # --list-changes stops here: the correlation is the whole product of this
    # mode. One JSON object per line on stdout — line-oriented so a caller can
    # stream it, and self-describing so adding a field later does not silently
    # shift a column out from under anyone. `jq -r .changeId` for bare ids,
    # `jq -s 'map(.changeId)'` to build the array a deployment run wants.
    if [[ "$LIST_CHANGES" -eq 1 ]]; then
        jq -cn --arg key "$KEY" --arg slug "$SLUG" --arg pid "$PID" --arg cid "$CHANGE_ID" \
            '{key:$key, slug:(if $slug == "" then null else $slug end), productId:$pid, changeId:$cid}'
        continue
    fi

    NOTE_FIELD=""
    LEGACY_INPUT=""
    if [[ -n "$NOTE" ]]; then
        NOTE_FIELD=",\"note\":$(jq -Rn --arg n "$NOTE" '$n')"
    fi
    # cancelChangeStage and failChangeStage both act on whatever stage is in
    # progress — they take no `stage` (the server resolves it); start/finish
    # carry the explicit stage.
    if [[ "$ACTION" == "cancelChangeStage" || "$ACTION" == "failChangeStage" ]]; then
        # Both act only on in-progress work, and the server rejects them for a
        # change with none. Over a --range that is routine, not exceptional: a
        # build that fails twice leaves the range baseline where it was, so the
        # second failure re-reports every change the first one already failed,
        # and each rejection lands in the server's error log. The getChange
        # above already says whether there is anything to act on, so skip the
        # change rather than send a call that can only be refused.
        #
        # Absent means send. A server whose getChange carries no stageState
        # must keep getting the call exactly as before: skipping on a missing
        # field would stop this script failing anything at all against it.
        STAGE_STATE=$(echo "$CHANGE_JSON" | jq -r '.data.stageState // empty' 2>/dev/null)
        if [[ -n "$STAGE_STATE" && "$STAGE_STATE" != "inProgress" ]]; then
            CURRENT_STAGE=$(echo "$CHANGE_JSON" | jq -r '.data.stage // "unknown"' 2>/dev/null)
            echo "defprod-stamp: $ACTION skipped for $KEY: no in-progress stage ($CURRENT_STAGE is $STAGE_STATE)" >&2
            continue
        fi
        INPUT="{\"changeId\":\"$CHANGE_ID\"$NOTE_FIELD}"
    else
        # A shipped change is frozen, and the server refuses every start/finish for
        # it. A --range that still carries a commit naming one is the usual source,
        # and each build (and each retry) then sends a pair of calls that can only be
        # refused. So don't send them, and say loudly which commit named the change:
        # either its trailer reuses a shipped change's key, or the range baseline is
        # behind a commit that already shipped. Silence would hide both.
        #
        # Shipped means stage ship, completed: the server's own isChangeShipped.
        # Absent means send, as the skip above does: a server whose getChange
        # carries no position must keep getting the call exactly as before.
        CHANGE_POSITION=$(echo "$CHANGE_JSON" | jq -r '"\(.data.stage // "")/\(.data.stageState // "")"' 2>/dev/null)
        if [[ "$CHANGE_POSITION" == "ship/completed" ]]; then
            DISPLAY_KEY="$KEY"
            [[ -n "$SLUG" ]] && DISPLAY_KEY="$SLUG/$KEY"
            WHERE=""
            if [[ -n "$COMMIT_SHA" && -n "$RANGE" ]]; then
                WHERE=" Commit ${COMMIT_SHA:0:12} in this range carries its Change: trailer — either that trailer reuses a shipped change's key, or the range baseline is behind a commit that already shipped."
            elif [[ -n "$COMMIT_SHA" ]]; then
                WHERE=" Commit ${COMMIT_SHA:0:12} carries its Change: trailer, which reuses a shipped change's key."
            fi
            echo "defprod-stamp: WARNING: $ACTION $STAGE not sent for $DISPLAY_KEY: the change is already shipped.$WHERE" >&2
            continue
        fi
        # Commit provenance rides only on start/finish, the two actions that move
        # the change. An empty CEILINGS field means at least one correlated commit
        # delivers the change in full, so the field is omitted entirely rather than
        # sent empty — an empty array would read as "entitled to nothing".
        PROVENANCE_FIELDS=""
        if [[ -n "$CEILINGS" ]]; then
            CEILINGS_JSON=$(printf '%s' "$CEILINGS" | jq -Rc 'split(",")' 2>/dev/null)
            [[ -n "$CEILINGS_JSON" ]] && PROVENANCE_FIELDS=",\"stageCeilings\":$CEILINGS_JSON"
        fi
        if [[ -n "$COMMIT_SHA" ]]; then
            PROVENANCE_FIELDS="$PROVENANCE_FIELDS,\"commitSha\":$(jq -Rn --arg v "$COMMIT_SHA" '$v')"
        fi
        # oversight — always `cicd` from here, because that is what this script IS:
        # it derives the change and the stage from a git range on a build box, so
        # every report it makes is automated pipeline reporting by construction.
        #
        # Not optional, and not inferable server-side. The backend's forward-only
        # rule for pipeline reporting turns on this exact value, so while the field
        # went unsent the rule was unreachable and a re-swept commit could still
        # rewind a change mid-review — the guard was shipped inert. The backend
        # cannot fill it in either: an agent driving under a person's API key
        # authenticates as that person, so the credential cannot tell automated
        # reporting from a human action. It has to be attested by the caller.
        #
        # The field was named `driver` before the server renamed it. A server that
        # predates the rename refuses `oversight` as an undeclared key, so that
        # refusal is retried once with the same value under the old name below.
        INPUT="{\"changeId\":\"$CHANGE_ID\",\"stage\":\"$STAGE\"$NOTE_FIELD$PROVENANCE_FIELDS,\"oversight\":\"cicd\"}"
        LEGACY_INPUT="{\"changeId\":\"$CHANGE_ID\",\"stage\":\"$STAGE\"$NOTE_FIELD$PROVENANCE_FIELDS,\"driver\":\"cicd\"}"
    fi
    RESPONSE=$(post_rpc "$ACTION" "$INPUT") || transport_abort
    ERROR=$(echo "$RESPONSE" | jq -r '.meta.error // false' 2>/dev/null)
    if [[ "$ERROR" == "true" && -n "$LEGACY_INPUT" ]] \
        && echo "$RESPONSE" | jq -r '.error.detail // .error.title // ""' 2>/dev/null | grep -qi 'oversight'; then
        RESPONSE=$(post_rpc "$ACTION" "$LEGACY_INPUT") || transport_abort
        ERROR=$(echo "$RESPONSE" | jq -r '.meta.error // false' 2>/dev/null)
    fi
    if [[ "$ERROR" == "true" ]]; then
        DETAIL=$(echo "$RESPONSE" | jq -r '.error.detail // .error.title // "unknown"' 2>/dev/null)
        echo "defprod-stamp: $ACTION $STAGE rejected for $KEY: $DETAIL" >&2
    else
        # stderr, not stdout: stdout is the data channel (--list-changes), and a
        # progress line on it would corrupt any caller reading the script's
        # output. Every message this script prints is a diagnostic.
        echo "defprod-stamp: $ACTION $STAGE stamped for $KEY" >&2
    fi
done

# Listing is the only mode that reports partial failure. Stamping stays exit-0
# by design — see the Exit codes note in the header.
if [[ "$LIST_CHANGES" -eq 1 && "$INCOMPLETE" -eq 1 ]]; then
    echo "defprod-stamp: --list-changes output is INCOMPLETE — one or more changes did not resolve" >&2
    exit 3
fi

exit 0

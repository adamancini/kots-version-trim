#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# kots-version-trim.sh
#
# Trims KOTS version history from rqlite and (optionally) corresponding
# MinIO archives. Supports two retention modes:
#   --keep-last N        Keep the last N versions per app, delete older ones
#   --below-sequence N   Delete all versions with sequence < N
#
# Requires: curl, jq, mc (unless --skip-minio)
# Environment: RQLITE_PASSWORD (required), RQLITE_HOST, RQLITE_PORT, RQLITE_USER
#              S3_ENDPOINT, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY, S3_BUCKET_NAME
# ---------------------------------------------------------------------------

# Defaults
NAMESPACE="default"
KEEP_LAST=""
BELOW_SEQUENCE=""
DRY_RUN=false
SKIP_MINIO=false

RQLITE_HOST="${RQLITE_HOST:-kotsadm-rqlite}"
RQLITE_PORT="${RQLITE_PORT:-4001}"
RQLITE_USER="${RQLITE_USER:-kotsadm}"

S3_ENDPOINT="${S3_ENDPOINT:-http://kotsadm-minio:9000}"
S3_ACCESS_KEY_ID="${S3_ACCESS_KEY_ID:-}"
S3_SECRET_ACCESS_KEY="${S3_SECRET_ACCESS_KEY:-}"
S3_BUCKET_NAME="${S3_BUCKET_NAME:-kotsadm}"

# ---------------------------------------------------------------------------
# Functions
# ---------------------------------------------------------------------------

# escape_sql_string escapes single quotes for safe SQL string interpolation.
escape_sql_string() {
    printf '%s' "${1//\'/\'\'}"
}

usage() {
    cat <<'USAGE'
Usage: kots-version-trim.sh [OPTIONS]

Trim KOTS version history from rqlite and corresponding MinIO archives.

Options:
  --namespace <ns>         KOTS namespace (default: "default")
  --keep-last <N>          Keep the last N versions, delete older ones
  --below-sequence <N>     Delete all versions with sequence < N
  --dry-run                Preview what would be deleted (no changes made)
  --skip-minio             Skip MinIO archive cleanup (only trim rqlite)
  --help                   Show usage

Exactly one of --keep-last or --below-sequence must be specified.

Environment variables:
  RQLITE_PASSWORD        rqlite password (required; from kotsadm-rqlite secret)
  RQLITE_HOST            rqlite hostname  (default: kotsadm-rqlite)
  RQLITE_PORT            rqlite port      (default: 4001)
  RQLITE_USER            rqlite username  (default: kotsadm)
  S3_ENDPOINT            MinIO endpoint   (default: http://kotsadm-minio:9000)
  S3_ACCESS_KEY_ID       MinIO access key (from kotsadm-s3 secret, key accessKey)
  S3_SECRET_ACCESS_KEY   MinIO secret key (from kotsadm-s3 secret, key secretKey)
  S3_BUCKET_NAME         S3 bucket name   (default: kotsadm)
USAGE
}

check_deps() {
    local missing=()
    if ! command -v curl &>/dev/null; then
        missing+=("curl")
    fi
    if ! command -v jq &>/dev/null; then
        missing+=("jq")
    fi
    if [[ "$SKIP_MINIO" == "false" ]] && ! command -v mc &>/dev/null; then
        missing+=("mc")
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: Missing required dependencies: ${missing[*]}" >&2
        echo "Install them with your package manager (e.g., apk add ${missing[*]})" >&2
        if [[ " ${missing[*]} " == *" mc "* ]]; then
            echo "mc (MinIO client) is required for MinIO archive cleanup." >&2
            echo "Use --skip-minio to skip MinIO operations if mc is not available." >&2
        fi
        exit 1
    fi
}

# rqlite_query runs a SELECT statement and prints the raw JSON response.
# Exits 1 if the HTTP request fails or the response contains a SQL error.
rqlite_query() {
    local sql="$1"
    local payload
    payload=$(jq -n --arg q "$sql" '[$q]')

    local response
    response=$(curl -sf -u "${RQLITE_USER}:${RQLITE_PASSWORD}" \
        -X POST "http://${RQLITE_HOST}:${RQLITE_PORT}/db/query" \
        -H "Content-Type: application/json" \
        -d "$payload") || {
        echo "ERROR: Failed to query rqlite at ${RQLITE_HOST}:${RQLITE_PORT}" >&2
        echo "Check RQLITE_HOST and RQLITE_PORT environment variables." >&2
        exit 1
    }

    # Check for SQL error in the response
    local sql_error
    sql_error=$(echo "$response" | jq -r '.results[0].error // empty')
    if [[ -n "$sql_error" ]]; then
        echo "ERROR: SQL error from rqlite: $sql_error" >&2
        exit 1
    fi

    echo "$response"
}

# rqlite_execute runs a write statement (INSERT/UPDATE/DELETE).
# Exits 1 if the HTTP request fails or the response contains a SQL error.
rqlite_execute() {
    local sql="$1"
    local payload
    payload=$(jq -n --arg s "$sql" '[$s]')

    local response
    response=$(curl -sf -u "${RQLITE_USER}:${RQLITE_PASSWORD}" \
        -X POST "http://${RQLITE_HOST}:${RQLITE_PORT}/db/execute" \
        -H "Content-Type: application/json" \
        -d "$payload") || {
        echo "ERROR: Failed to execute statement on rqlite at ${RQLITE_HOST}:${RQLITE_PORT}" >&2
        echo "Check RQLITE_HOST and RQLITE_PORT environment variables." >&2
        exit 1
    }

    # Check for SQL error in the response
    local sql_error
    sql_error=$(echo "$response" | jq -r '.results[0].error // empty')
    if [[ -n "$sql_error" ]]; then
        echo "ERROR: SQL error from rqlite: $sql_error" >&2
        exit 1
    fi

    echo "$response"
}

check_connectivity() {
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -u "${RQLITE_USER}:${RQLITE_PASSWORD}" \
        "http://${RQLITE_HOST}:${RQLITE_PORT}/readyz") || {
        echo "ERROR: Cannot reach rqlite at ${RQLITE_HOST}:${RQLITE_PORT}" >&2
        echo "Check RQLITE_HOST and RQLITE_PORT environment variables." >&2
        exit 1
    }

    if [[ "$http_code" == "401" ]]; then
        echo "ERROR: Authentication failed (HTTP 401) connecting to rqlite." >&2
        echo "Check the RQLITE_PASSWORD value (sourced from kotsadm-rqlite secret, key .data.password)." >&2
        exit 1
    fi

    if [[ "$http_code" != "200" ]]; then
        echo "ERROR: rqlite readiness check returned HTTP $http_code" >&2
        echo "Endpoint: http://${RQLITE_HOST}:${RQLITE_PORT}/readyz" >&2
        exit 1
    fi

    echo "Connected to rqlite at ${RQLITE_HOST}:${RQLITE_PORT}"
}

# ---------------------------------------------------------------------------
# MinIO functions
# ---------------------------------------------------------------------------

# setup_minio configures the mc alias for the MinIO endpoint.
# Exits 1 on failure with a recommendation to use --skip-minio.
setup_minio() {
    if [[ -z "$S3_ACCESS_KEY_ID" || -z "$S3_SECRET_ACCESS_KEY" ]]; then
        echo "ERROR: S3_ACCESS_KEY_ID and S3_SECRET_ACCESS_KEY are required for MinIO cleanup." >&2
        echo "Set them from the kotsadm-s3 secret (keys .data.accessKey and .data.secretKey)." >&2
        echo "Use --skip-minio to skip MinIO archive cleanup if MinIO is not needed." >&2
        exit 1
    fi

    if ! mc alias set kots "${S3_ENDPOINT}" "${S3_ACCESS_KEY_ID}" "${S3_SECRET_ACCESS_KEY}" --api s3v4 --quiet 2>/dev/null; then
        echo "ERROR: Failed to configure MinIO client alias." >&2
        echo "Endpoint: ${S3_ENDPOINT}" >&2
        echo "Check S3_ENDPOINT, S3_ACCESS_KEY_ID, and S3_SECRET_ACCESS_KEY." >&2
        echo "Use --skip-minio to skip MinIO archive cleanup if MinIO is not needed." >&2
        exit 1
    fi

    echo "Configured MinIO client for ${S3_ENDPOINT}"
}

# list_minio_archives lists archive sequences below the cutoff for an app_id.
# Prints one sequence number per line to stdout.
# Arguments: app_id cutoff
list_minio_archives() {
    local app_id="$1"
    local cutoff="$2"
    local json_output

    # mc ls --json outputs one JSON object per line per object
    json_output=$(mc ls --json "kots/${S3_BUCKET_NAME}/${app_id}/" 2>/dev/null) || {
        # No objects or path doesn't exist -- not an error
        return 0
    }

    if [[ -z "$json_output" ]]; then
        return 0
    fi

    echo "$json_output" | jq -r '
        select(.status == "success") |
        .key |
        select(endswith(".tar.gz")) |
        rtrimstr(".tar.gz")
    ' | while IFS= read -r seq_str; do
        # Validate the sequence is numeric
        if [[ "$seq_str" =~ ^[0-9]+$ ]] && [[ "$seq_str" -lt "$cutoff" ]]; then
            echo "$seq_str"
        fi
    done
}

# show_minio_preview prints the MinIO archives that would be deleted for an app.
# The last line of stdout is the numeric count (machine-readable).
# Arguments: app_id slug cutoff
show_minio_preview() {
    local app_id="$1"
    local slug="$2"
    local cutoff="$3"
    local -a sequences=()

    while IFS= read -r seq; do
        [[ -n "$seq" ]] && sequences+=("$seq")
    done < <(list_minio_archives "$app_id" "$cutoff")

    if [[ ${#sequences[@]} -eq 0 ]]; then
        echo "  MinIO archives to delete for app ${app_id} (${slug}): none"
        echo ""
        # Store count for summary
        printf '%s\n' "0"
        return
    fi

    # Sort sequences numerically for display
    local sorted
    sorted=$(printf '%s\n' "${sequences[@]}" | sort -n)

    echo "  MinIO archives to delete for app ${app_id} (${slug}):"
    while IFS= read -r seq; do
        echo "    - ${S3_BUCKET_NAME}/${app_id}/${seq}.tar.gz"
    done <<< "$sorted"
    echo "    Total: ${#sequences[@]} archives"
    echo ""

    # Return count via stdout (last line)
    printf '%s\n' "${#sequences[@]}"
}

# delete_minio_archives deletes MinIO archives below the cutoff for an app.
# Individual failures are logged as warnings but do not abort the run.
# Arguments: app_id slug cutoff
# Prints summary lines. Returns the counts via last two lines: deleted warnings
delete_minio_archives() {
    local app_id="$1"
    local slug="$2"
    local cutoff="$3"
    local -a sequences=()
    local deleted=0
    local warnings=0

    while IFS= read -r seq; do
        [[ -n "$seq" ]] && sequences+=("$seq")
    done < <(list_minio_archives "$app_id" "$cutoff")

    if [[ ${#sequences[@]} -eq 0 ]]; then
        echo "No MinIO archives to delete for app ${slug} (${app_id})."
        echo "MINIO_RESULT:0:0"
        return
    fi

    echo "Deleting ${#sequences[@]} MinIO archives for app ${slug} (${app_id})..."
    for seq in "${sequences[@]}"; do
        local archive_path="kots/${S3_BUCKET_NAME}/${app_id}/${seq}.tar.gz"
        if mc rm "${archive_path}" --quiet 2>/dev/null; then
            deleted=$((deleted + 1))
        else
            echo "WARNING: Failed to delete ${S3_BUCKET_NAME}/${app_id}/${seq}.tar.gz (may already be removed)" >&2
            warnings=$((warnings + 1))
        fi
    done

    echo "MINIO_RESULT:${deleted}:${warnings}"
}

# ---------------------------------------------------------------------------
# rqlite functions (continued)
# ---------------------------------------------------------------------------

# discover_apps prints tab-separated lines: app_id  slug  min_seq  max_seq  total
discover_apps() {
    local response
    response=$(rqlite_query "SELECT av.app_id, a.slug, MIN(av.sequence) AS min_seq, MAX(av.sequence) AS max_seq, COUNT(*) AS total FROM app_version av JOIN app a ON av.app_id = a.id GROUP BY av.app_id, a.slug")

    local row_count
    row_count=$(echo "$response" | jq -r '.results[0].values | length // 0')
    if [[ "$row_count" -eq 0 ]]; then
        echo "No applications found in app_version table." >&2
        exit 0
    fi

    echo "$response" | jq -r '.results[0].values[] | @tsv'
}

# calculate_cutoff determines the cutoff sequence for a given app_id.
# For --below-sequence: cutoff = N (same for all apps).
# For --keep-last: query the Nth highest sequence; cutoff = that value + 1.
# Prints the cutoff to stdout. Prints "skip" if the app should be skipped.
calculate_cutoff() {
    local app_id="$1"

    if [[ -n "$BELOW_SEQUENCE" ]]; then
        echo "$BELOW_SEQUENCE"
        return
    fi

    # --keep-last mode: find the sequence at OFFSET N (the highest sequence to delete)
    local response
    local sql
    sql="SELECT sequence FROM app_version WHERE app_id = '$(escape_sql_string "$app_id")' ORDER BY sequence DESC LIMIT 1 OFFSET ${KEEP_LAST}"
    response=$(rqlite_query "$sql")

    local row_count
    row_count=$(echo "$response" | jq '.results[0].values | length // 0')
    if [[ "$row_count" -eq 0 ]]; then
        # Fewer than N versions exist -- nothing to delete
        echo "skip"
        return
    fi

    local boundary_sequence
    boundary_sequence=$(echo "$response" | jq -r '.results[0].values[0][0]')
    # Cutoff = boundary_sequence + 1 (delete where sequence < cutoff)
    echo $(( boundary_sequence + 1 ))
}

# get_count runs a COUNT(*) query and prints the numeric result.
get_count() {
    local sql="$1"
    local response
    response=$(rqlite_query "$sql")
    echo "$response" | jq -r '.results[0].values[0][0] // 0'
}

show_preview() {
    local app_id="$1"
    local slug="$2"
    local min_seq="$3"
    local max_seq="$4"
    local total="$5"
    local cutoff="$6"

    local del_app_version del_downstream_version del_downstream_output
    del_app_version=$(get_count "SELECT COUNT(*) FROM app_version WHERE app_id = '$(escape_sql_string "$app_id")' AND sequence < ${cutoff}")
    del_downstream_version=$(get_count "SELECT COUNT(*) FROM app_downstream_version WHERE app_id = '$(escape_sql_string "$app_id")' AND sequence < ${cutoff}")
    del_downstream_output=$(get_count "SELECT COUNT(*) FROM app_downstream_output WHERE app_id = '$(escape_sql_string "$app_id")' AND downstream_sequence < ${cutoff}")

    local retain_count
    retain_count=$(( total - del_app_version ))

    echo "--- App: ${slug} (${app_id}) ---"
    echo "  Current state:"
    echo "    Total versions: ${total}"
    echo "    Sequence range: [${min_seq}, ${max_seq}]"
    echo "  Cutoff sequence: ${cutoff} (delete where sequence < ${cutoff})"
    echo "  Would delete:"
    echo "    app_version:            ${del_app_version} rows"
    echo "    app_downstream_version: ${del_downstream_version} rows"
    echo "    app_downstream_output:  ${del_downstream_output} rows"
    echo "    Sequence range deleted: [${min_seq}, $(( cutoff - 1 ))]"
    echo "  Would retain: ${retain_count} versions"
    echo ""
}

execute_deletes() {
    local app_id="$1"
    local slug="$2"
    local cutoff="$3"

    local escaped_app_id
    escaped_app_id=$(escape_sql_string "$app_id")

    echo "Deleting from app_version where app_id='${app_id}' and sequence < ${cutoff}..."
    rqlite_execute "DELETE FROM app_version WHERE app_id = '${escaped_app_id}' AND sequence < ${cutoff}" >/dev/null

    echo "Deleting from app_downstream_version where app_id='${app_id}' and sequence < ${cutoff}..."
    rqlite_execute "DELETE FROM app_downstream_version WHERE app_id = '${escaped_app_id}' AND sequence < ${cutoff}" >/dev/null

    echo "Deleting from app_downstream_output where app_id='${app_id}' and downstream_sequence < ${cutoff}..."
    rqlite_execute "DELETE FROM app_downstream_output WHERE app_id = '${escaped_app_id}' AND downstream_sequence < ${cutoff}" >/dev/null

    echo "Deletion complete for app ${slug} (${app_id})."
    echo ""
}

show_post_state() {
    echo "=== Post-execution state ==="
    echo ""

    local response
    response=$(rqlite_query "SELECT av.app_id, a.slug, MIN(av.sequence) AS min_seq, MAX(av.sequence) AS max_seq, COUNT(*) AS total FROM app_version av JOIN app a ON av.app_id = a.id GROUP BY av.app_id, a.slug")

    local row_count
    row_count=$(echo "$response" | jq '.results[0].values | length // 0')
    if [[ "$row_count" -eq 0 ]]; then
        echo "No versions remain in app_version."
        return
    fi

    while IFS=$'\t' read -r app_id slug min_seq max_seq total; do
        local downstream_version_count downstream_output_count
        local escaped_app_id
        escaped_app_id=$(escape_sql_string "$app_id")
        downstream_version_count=$(get_count "SELECT COUNT(*) FROM app_downstream_version WHERE app_id = '${escaped_app_id}'")
        downstream_output_count=$(get_count "SELECT COUNT(*) FROM app_downstream_output WHERE app_id = '${escaped_app_id}'")

        echo "--- App: ${slug} (${app_id}) ---"
        echo "  app_version:            ${total} rows, sequence range [${min_seq}, ${max_seq}]"
        echo "  app_downstream_version: ${downstream_version_count} rows"
        echo "  app_downstream_output:  ${downstream_output_count} rows"
        echo ""
    done < <(echo "$response" | jq -r '.results[0].values[] | @tsv')
}

main() {
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --namespace)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --namespace requires a value" >&2
                    exit 1
                fi
                NAMESPACE="$2"
                shift 2
                ;;
            --keep-last)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --keep-last requires a value" >&2
                    exit 1
                fi
                KEEP_LAST="$2"
                shift 2
                ;;
            --below-sequence)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --below-sequence requires a value" >&2
                    exit 1
                fi
                BELOW_SEQUENCE="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --skip-minio)
                SKIP_MINIO=true
                shift
                ;;
            --help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                echo "" >&2
                usage >&2
                exit 1
                ;;
        esac
    done

    # Validate: exactly one of --keep-last or --below-sequence
    if [[ -n "$KEEP_LAST" && -n "$BELOW_SEQUENCE" ]]; then
        echo "ERROR: --keep-last and --below-sequence are mutually exclusive. Specify exactly one." >&2
        exit 1
    fi
    if [[ -z "$KEEP_LAST" && -z "$BELOW_SEQUENCE" ]]; then
        echo "ERROR: One of --keep-last or --below-sequence is required." >&2
        echo "" >&2
        usage >&2
        exit 1
    fi

    # Validate N is a positive integer
    if [[ -n "$KEEP_LAST" ]]; then
        if ! [[ "$KEEP_LAST" =~ ^[1-9][0-9]*$ ]]; then
            echo "ERROR: --keep-last requires a positive integer, got: ${KEEP_LAST}" >&2
            exit 1
        fi
    fi
    if [[ -n "$BELOW_SEQUENCE" ]]; then
        if ! [[ "$BELOW_SEQUENCE" =~ ^[1-9][0-9]*$ ]]; then
            echo "ERROR: --below-sequence requires a positive integer, got: ${BELOW_SEQUENCE}" >&2
            exit 1
        fi
    fi

    # Validate RQLITE_PASSWORD is set
    if [[ -z "${RQLITE_PASSWORD:-}" ]]; then
        echo "ERROR: RQLITE_PASSWORD environment variable is required." >&2
        echo "Set it from the kotsadm-rqlite secret (key .data.password)." >&2
        exit 1
    fi

    # Warn if not dry-run
    if [[ "$DRY_RUN" == "false" ]]; then
        echo "WARNING: --dry-run is not set. This operation WILL modify data." >&2
    fi

    # Check dependencies
    check_deps

    # Check connectivity
    check_connectivity

    # Auto-detect KOTS deployed without MinIO (object storage not required).
    # When MinIO is present kotsadm runs as a Deployment; without it, a
    # StatefulSet. In both cases the Job pod starts (secretKeyRef optional: true)
    # but empty credentials mean there are no archives to clean.
    if [[ "$SKIP_MINIO" == "false" && -z "$S3_ACCESS_KEY_ID" && -z "$S3_SECRET_ACCESS_KEY" ]]; then
        echo "MinIO cleanup: skipped (no S3 credentials -- KOTS deployed without object storage)"
        SKIP_MINIO=true
    elif [[ "$SKIP_MINIO" == "false" ]]; then
        setup_minio
    else
        echo "MinIO cleanup: skipped (--skip-minio)"
    fi

    echo ""
    echo "Namespace: ${NAMESPACE}"
    if [[ -n "$KEEP_LAST" ]]; then
        echo "Retention mode: keep-last ${KEEP_LAST}"
    else
        echo "Retention mode: below-sequence ${BELOW_SEQUENCE}"
    fi
    echo "Dry run: ${DRY_RUN}"
    echo "MinIO cleanup: $(if [[ "$SKIP_MINIO" == "true" ]]; then echo "disabled"; else echo "enabled"; fi)"
    echo ""

    # Discover apps
    echo "=== Discovering applications ==="
    echo ""

    local has_work=false

    # Collect app data into arrays for two-pass processing (preview then execute)
    local -a app_ids=()
    local -a app_slugs=()
    local -a app_min_seqs=()
    local -a app_max_seqs=()
    local -a app_totals=()
    local -a app_cutoffs=()

    while IFS=$'\t' read -r app_id slug min_seq max_seq total; do
        local cutoff
        cutoff=$(calculate_cutoff "$app_id")

        if [[ "$cutoff" == "skip" ]]; then
            echo "App ${slug} (${app_id}): fewer than ${KEEP_LAST} versions exist (${total} total). Skipping."
            echo ""
            continue
        fi

        # If cutoff <= min_seq, nothing to delete
        if [[ "$cutoff" -le "$min_seq" ]]; then
            echo "App ${slug} (${app_id}): cutoff ${cutoff} <= min sequence ${min_seq}. Nothing to delete."
            echo ""
            continue
        fi

        app_ids+=("$app_id")
        app_slugs+=("$slug")
        app_min_seqs+=("$min_seq")
        app_max_seqs+=("$max_seq")
        app_totals+=("$total")
        app_cutoffs+=("$cutoff")
        has_work=true
    done < <(discover_apps)

    if [[ "$has_work" == "false" ]]; then
        echo "Nothing to delete."
        exit 0
    fi

    # Show preview for all apps (rqlite)
    echo "=== Deletion preview ==="
    echo ""

    for i in "${!app_ids[@]}"; do
        show_preview "${app_ids[$i]}" "${app_slugs[$i]}" "${app_min_seqs[$i]}" "${app_max_seqs[$i]}" "${app_totals[$i]}" "${app_cutoffs[$i]}"
    done

    # Show MinIO preview (unless --skip-minio)
    if [[ "$SKIP_MINIO" == "false" ]]; then
        echo "=== MinIO archive preview ==="
        echo ""
        for i in "${!app_ids[@]}"; do
            local all_preview_output
            all_preview_output=$(show_minio_preview "${app_ids[$i]}" "${app_slugs[$i]}" "${app_cutoffs[$i]}")
            # Last line is the machine-readable count; print only the display lines
            echo "$all_preview_output" | head -n -1
        done
    fi

    # If dry-run, stop here
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "[DRY RUN] No changes were made."
        exit 0
    fi

    # Countdown warning
    echo "WARNING: This will permanently delete records. Proceeding in 5 seconds... Press Ctrl+C to abort."
    sleep 5

    # Execute rqlite deletes FIRST
    echo ""
    echo "=== Executing rqlite deletions ==="
    echo ""

    for i in "${!app_ids[@]}"; do
        execute_deletes "${app_ids[$i]}" "${app_slugs[$i]}" "${app_cutoffs[$i]}"
    done

    # Execute MinIO deletes SECOND (unless --skip-minio)
    local total_minio_deleted=0
    local total_minio_warnings=0
    if [[ "$SKIP_MINIO" == "false" ]]; then
        echo "=== Executing MinIO archive deletions ==="
        echo ""

        for i in "${!app_ids[@]}"; do
            local all_output result_line
            all_output=$(delete_minio_archives "${app_ids[$i]}" "${app_slugs[$i]}" "${app_cutoffs[$i]}" 2>&1)
            # Print non-result lines for display
            echo "$all_output" | grep -v "^MINIO_RESULT:" || true
            # Extract the machine-readable result
            result_line=$(echo "$all_output" | grep "^MINIO_RESULT:" | head -1)
            if [[ -n "$result_line" ]]; then
                local app_deleted app_warnings
                app_deleted=$(echo "$result_line" | cut -d: -f2)
                app_warnings=$(echo "$result_line" | cut -d: -f3)
                total_minio_deleted=$((total_minio_deleted + app_deleted))
                total_minio_warnings=$((total_minio_warnings + app_warnings))
            fi
        done

        echo ""
        echo "=== MinIO cleanup summary ==="
        echo "  Archives deleted: ${total_minio_deleted}"
        if [[ "$total_minio_warnings" -gt 0 ]]; then
            echo "  Warnings (failed deletions): ${total_minio_warnings}"
        fi
        echo ""
    fi

    # Show post-execution state
    show_post_state
}

main "$@"

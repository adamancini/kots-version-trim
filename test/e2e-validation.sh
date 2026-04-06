#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# e2e-validation.sh
#
# End-to-end validation for kots-version-trim against a real CMX VM running
# Embedded Cluster with the storagebox test application.
#
# Provisions a CMX VM, installs storagebox EC, loads the trimmer container
# image, runs a dry-run Job, then runs an execute Job, verifies results,
# and tears down the VM.
#
# Requires:
#   - replicated CLI (authenticated via REPLICATED_API_TOKEN)
#   - docker (to build and save the container image)
#   - jq, ssh, scp
#
# Environment variables:
#   REPLICATED_API_TOKEN   Replicated API token (required)
# ---------------------------------------------------------------------------

# Configuration
CLUSTER_PREFIX="rqlite-trim-test"
SKIP_TEARDOWN=false
REUSE_VM_ID=""   # if set, skip provisioning/install and reuse this VM
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# EC / storagebox constants
EC_DOWNLOAD_URL="https://app.xyyzx.net/embedded/storagebox/unstable"
EC_AUTH_TOKEN="2rxM2eFPmyAAPWCuSkTeEUOOmvB"
KOTS_NAMESPACE="kotsadm"
ADMIN_CONSOLE_PASSWORD="password"
ADMIN_CONSOLE_PORT=30000
LICENSE_FILE="${SCRIPT_DIR}/storagebox-license.yaml"

# ttl.sh image tag (set during load_image, used in apply_manifests)
REMOTE_IMAGE_TAG=""

# EC paths on the remote VM
EC_KUBECONFIG="/var/lib/embedded-cluster/k0s/pki/admin.conf"
EC_KUBECTL="/var/lib/embedded-cluster/bin/kubectl"

# Runtime state (populated during execution)
VM_NAME=""
VM_ID=""
SSH_ENDPOINT=""

# MinIO availability (detected by detect_minio, used to conditionally --skip-minio)
MINIO_AVAILABLE=false

# Baseline counters (populated by record_baseline)
BASELINE_APP_VERSION_COUNT=""
BASELINE_DOWNSTREAM_VERSION_COUNT=""
BASELINE_DOWNSTREAM_OUTPUT_COUNT=""
BASELINE_MINIO_ARCHIVE_COUNT=""
BASELINE_MIN_SEQ=""
BASELINE_MAX_SEQ=""
BASELINE_APP_ID=""

# Test result tracking
TESTS_PASSED=0
TESTS_FAILED=0

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
Usage: e2e-validation.sh [OPTIONS]

End-to-end validation for kots-version-trim against a real CMX VM.

Options:
  --cluster-prefix <prefix>   VM name prefix (default: rqlite-trim-test)
  --skip-teardown             Skip VM cleanup at the end (useful for debugging)
  --reuse-vm <id>             Reuse an existing VM (skip provision/install phases)
  --help                      Show usage

Environment variables required:
  REPLICATED_API_TOKEN        Replicated API token (for replicated CLI)
EOF
}

# ---------------------------------------------------------------------------
# Utility functions
# ---------------------------------------------------------------------------

log_info() {
    echo "[INFO]  $(date '+%H:%M:%S')  $*"
}

log_error() {
    echo "[ERROR] $(date '+%H:%M:%S')  $*" >&2
}

log_pass() {
    echo "[PASS]  $*"
    TESTS_PASSED=$((TESTS_PASSED + 1))
}

log_fail() {
    echo "[FAIL]  $*" >&2
    TESTS_FAILED=$((TESTS_FAILED + 1))
}

# ssh_vm executes a command on the CMX VM via SSH.
# SSH_ENDPOINT is in ssh://user@host:port format.
ssh_vm() {
    ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 "${SSH_ENDPOINT}" "$@"
}

# scp_vm copies a local path to the VM.
# Parses the ssh:// URI since scp does not accept that format.
scp_vm() {
    local src="$1"
    local remote_dst="$2"
    local host_port="${SSH_ENDPOINT#ssh://}"   # user@host:port
    local userhost="${host_port%:*}"           # user@host
    local port="${host_port##*:}"              # port number
    scp -o StrictHostKeyChecking=no -P "${port}" -r "${src}" "${userhost}:${remote_dst}"
}

# kubectl_ec runs kubectl on the EC VM with the correct kubeconfig and path.
kubectl_ec() {
    ssh_vm "sudo KUBECONFIG=${EC_KUBECONFIG} ${EC_KUBECTL} $*"
}

# rqlite_query_on_vm queries rqlite by port-forwarding to the VM's localhost
# and running curl there. The rqlite container has no curl, so we use the VM's.
# Uses port 14001 on the VM to avoid conflicts with in-cluster traffic.
# Kills any stale port-forward on 14001 before starting a new one.
rqlite_query_on_vm() {
    local sql="$1"
    local rqlite_password
    rqlite_password=$(kubectl_ec "get secret kotsadm-rqlite -n ${KOTS_NAMESPACE} -o jsonpath='{.data.password}'" | base64 -d)

    # JSON-encode the SQL string so it can be embedded in a JSON array payload.
    # json.dumps wraps with quotes; [1:-1] strips them, keeping only the escaped content.
    local json_sql
    json_sql=$(printf '%s' "${sql}" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])')

    # Send a bash heredoc to the VM via SSH stdin.
    # Locally-defined vars (EC_KUBECONFIG, KOTS_NAMESPACE, rqlite_password, json_sql) expand here.
    # Remote shell vars (\$PF_PID etc.) are escaped.
    # shellcheck disable=SC2087
    ssh -o StrictHostKeyChecking=no "${SSH_ENDPOINT}" bash <<SSHEOF
pkill -f "port-forward.*14001" 2>/dev/null || true
sleep 1
sudo KUBECONFIG=${EC_KUBECONFIG} ${EC_KUBECTL} port-forward \
    -n ${KOTS_NAMESPACE} svc/kotsadm-rqlite 14001:4001 >/dev/null 2>&1 &
PF_PID=\$!
sleep 2
curl -sf \
    -u "kotsadm:${rqlite_password}" \
    "http://localhost:14001/db/query" \
    -H "Content-Type: application/json" \
    -d '["${json_sql}"]'
EXIT_CODE=\$?
kill "\$PF_PID" 2>/dev/null || true
exit \$EXIT_CODE
SSHEOF
}

# rqlite_execute_on_vm runs a write statement (INSERT/UPDATE/DELETE) on rqlite.
# $1: SQL string to execute
# Uses base64 to pass the JSON payload safely through the SSH heredoc regardless
# of single/double quotes or other shell-special characters in the SQL.
rqlite_execute_on_vm() {
    local sql="$1"
    local rqlite_password
    rqlite_password=$(kubectl_ec "get secret kotsadm-rqlite -n ${KOTS_NAMESPACE} -o jsonpath='{.data.password}'" | base64 -d)

    # Build a proper JSON array payload: ["SQL"] with full JSON encoding.
    # Base64-encode so any SQL string literals (single/double quotes etc.) are safe
    # to embed in the SSH heredoc.
    local payload_b64
    payload_b64=$(printf '%s' "${sql}" | python3 -c 'import sys,json; print(json.dumps([sys.stdin.read()]))' | base64)

    # shellcheck disable=SC2087
    ssh -o StrictHostKeyChecking=no "${SSH_ENDPOINT}" bash <<SSHEOF
pkill -f "port-forward.*14001" 2>/dev/null || true
sleep 1
sudo KUBECONFIG=${EC_KUBECONFIG} ${EC_KUBECTL} port-forward \
    -n ${KOTS_NAMESPACE} svc/kotsadm-rqlite 14001:4001 >/dev/null 2>&1 &
PF_PID=\$!
sleep 2
printf '%s' "${payload_b64}" | base64 -d | curl -sf \
    -u "kotsadm:${rqlite_password}" \
    "http://localhost:14001/db/execute" \
    -H "Content-Type: application/json" \
    -d @-
EXIT_CODE=\$?
kill "\$PF_PID" 2>/dev/null || true
exit \$EXIT_CODE
SSHEOF
}

# minio_list_on_vm lists MinIO archives for an app_id by running mc in a
# temporary pod (pulled from ttl.sh). Uses REMOTE_IMAGE_TAG set by load_image.
minio_list_on_vm() {
    local app_id="$1"
    local s3_access s3_secret
    s3_access=$(kubectl_ec "get secret kotsadm-s3 -n ${KOTS_NAMESPACE} -o jsonpath='{.data.accesskey}'" | base64 -d)
    s3_secret=$(kubectl_ec "get secret kotsadm-s3 -n ${KOTS_NAMESPACE} -o jsonpath='{.data.secretkey}'" | base64 -d)
    kubectl_ec "run minio-list-check --rm -i --restart=Never \
        --image=${REMOTE_IMAGE_TAG} \
        --image-pull-policy=Always \
        -n ${KOTS_NAMESPACE} \
        --env=S3_ENDPOINT=http://kotsadm-minio:9000 \
        --env=S3_ACCESS_KEY_ID=${s3_access} \
        --env=S3_SECRET_ACCESS_KEY=${s3_secret} \
        --command -- sh -c \
        'mc alias set kots \"\$S3_ENDPOINT\" \"\$S3_ACCESS_KEY_ID\" \"\$S3_SECRET_ACCESS_KEY\" --api s3v4 --quiet 2>/dev/null \
         && mc ls kots/kotsadm/${app_id}/ --json 2>/dev/null'" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Phase functions
# ---------------------------------------------------------------------------

check_deps() {
    log_info "Checking local dependencies..."
    local missing=()
    local dep
    for dep in replicated docker jq ssh scp python3; do
        if ! command -v "$dep" &>/dev/null; then
            missing+=("$dep")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        exit 1
    fi

    if [[ -z "${REPLICATED_API_TOKEN:-}" ]]; then
        log_error "REPLICATED_API_TOKEN environment variable is required."
        exit 1
    fi

    log_info "All dependencies present."
}

provision_vm() {
    VM_NAME="${CLUSTER_PREFIX}-node-1"
    log_info "Provisioning CMX VM: ${VM_NAME} ..."

    replicated vm create \
        --name "${VM_NAME}" \
        --distribution ubuntu --version 22.04 \
        --count 1 --instance-type r1.medium --disk 50 --ttl 2h \
        --tag cluster="${CLUSTER_PREFIX}" \
        --wait 5m

    VM_ID=$(replicated vm ls --output json | jq -r --arg name "${VM_NAME}" '.[] | select(.name == $name) | .id')
    if [[ -z "$VM_ID" ]]; then
        log_error "Failed to find VM ID for ${VM_NAME}"
        exit 1
    fi
    log_info "VM created: id=${VM_ID}"

    SSH_ENDPOINT=$(replicated vm ssh-endpoint "${VM_ID}")
    if [[ -z "$SSH_ENDPOINT" ]]; then
        log_error "Failed to get SSH endpoint for VM ${VM_ID}"
        exit 1
    fi
    log_info "SSH endpoint: ${SSH_ENDPOINT}"

    # Expose admin console port
    replicated vm port expose "${VM_ID}" --port "${ADMIN_CONSOLE_PORT}"
    log_info "Exposed port ${ADMIN_CONSOLE_PORT}"
}

install_storagebox() {
    log_info "Downloading and installing storagebox Embedded Cluster on VM..."

    # Upload license file to VM
    if [[ ! -f "${LICENSE_FILE}" ]]; then
        log_error "License file not found: ${LICENSE_FILE}"
        log_error "Download it with: replicated customer download-license --app storagebox --customer somebigbank > test/storagebox-license.yaml"
        exit 1
    fi
    scp_vm "${LICENSE_FILE}" "/tmp/license.yaml"
    log_info "License uploaded to VM."

    # Download EC binary to the VM
    ssh_vm "
        curl -fsSL '${EC_DOWNLOAD_URL}' \
            -H 'Authorization: ${EC_AUTH_TOKEN}' \
            -o storagebox-unstable.tgz && \
        tar -xzf storagebox-unstable.tgz && \
        chmod +x storagebox
    "
    log_info "EC binary downloaded and extracted."

    # Install storagebox headlessly with the license file
    ssh_vm "
        sudo ./storagebox install \
            --admin-console-password '${ADMIN_CONSOLE_PASSWORD}' \
            --license /tmp/license.yaml \
            --no-prompt
    " || {
        log_error "storagebox install failed."
        exit 1
    }

    log_info "storagebox EC installation complete."
}

wait_for_kots() {
    log_info "Waiting for KOTS pods to become ready (timeout: 10m)..."
    local elapsed=0
    local timeout=600
    local interval=30

    while [[ $elapsed -lt $timeout ]]; do
        local not_ready
        not_ready=$(kubectl_ec "get pods -n ${KOTS_NAMESPACE} --no-headers 2>/dev/null" \
            | grep -cvE 'Running|Completed' || true)

        if [[ "$not_ready" -eq 0 ]]; then
            log_info "All KOTS pods are Running or Completed."
            return 0
        fi

        log_info "  ${not_ready} pod(s) not ready yet. Waiting ${interval}s... (${elapsed}s/${timeout}s)"
        sleep "$interval"
        elapsed=$((elapsed + interval))
    done

    log_error "Timed out waiting for KOTS pods after ${timeout}s."
    kubectl_ec "get pods -n ${KOTS_NAMESPACE}" || true
    exit 1
}

detect_minio() {
    log_info "Checking whether MinIO (kotsadm-s3) is deployed..."
    # KOTS can run without object storage (MinIO). When not deployed, no kotsadm-s3
    # secret exists and the trimmer must be run with --skip-minio.
    # See: https://docs.replicated.com/enterprise/installing-stateful-component-requirements
    if kubectl_ec "get secret kotsadm-s3 -n ${KOTS_NAMESPACE}" &>/dev/null 2>&1; then
        MINIO_AVAILABLE=true
        log_info "MinIO is available (kotsadm-s3 secret found)."
    else
        MINIO_AVAILABLE=false
        log_info "MinIO is not deployed (kotsadm-s3 secret absent). Will use --skip-minio."
    fi
}

seed_test_versions() {
    log_info "Seeding synthetic version rows into rqlite (sequences 1-4)..."

    # Discover app_id and cluster_id from the existing installation row
    local av_row
    av_row=$(rqlite_query_on_vm "SELECT app_id FROM app_version LIMIT 1")
    local seed_app_id
    seed_app_id=$(echo "$av_row" | jq -r '.results[0].values[0][0] // empty')

    local dv_row
    dv_row=$(rqlite_query_on_vm "SELECT cluster_id FROM app_downstream_version LIMIT 1")
    local seed_cluster_id
    seed_cluster_id=$(echo "$dv_row" | jq -r '.results[0].values[0][0] // empty')

    if [[ -z "$seed_app_id" || -z "$seed_cluster_id" ]]; then
        log_error "Could not discover app_id or cluster_id from rqlite; cannot seed versions"
        exit 1
    fi

    log_info "  app_id=${seed_app_id}  cluster_id=${seed_cluster_id}"

    local seq
    for seq in 1 2 3 4; do
        rqlite_execute_on_vm \
            "INSERT OR IGNORE INTO app_version (app_id, sequence, created_at, version_label, status) VALUES ('${seed_app_id}', ${seq}, strftime('%s','now'), '0.0.0-seed${seq}', 'deployed')"
        rqlite_execute_on_vm \
            "INSERT OR IGNORE INTO app_downstream_version (app_id, cluster_id, sequence, created_at, status) VALUES ('${seed_app_id}', '${seed_cluster_id}', ${seq}, strftime('%s','now'), 'deployed')"
        rqlite_execute_on_vm \
            "INSERT OR IGNORE INTO app_downstream_output (app_id, cluster_id, downstream_sequence, is_error) VALUES ('${seed_app_id}', '${seed_cluster_id}', ${seq}, 0)"
        log_info "  Seeded sequence ${seq}"
    done

    log_info "Seed complete."
}

record_baseline() {
    log_info "Recording baseline rqlite and MinIO state..."

    # Get app_id from rqlite
    local app_info
    app_info=$(rqlite_query_on_vm "SELECT app_id, MIN(sequence) AS min_seq, MAX(sequence) AS max_seq, COUNT(*) AS total FROM app_version GROUP BY app_id")

    BASELINE_APP_ID=$(echo "$app_info" | jq -r '.results[0].values[0][0] // empty')
    BASELINE_MIN_SEQ=$(echo "$app_info" | jq -r '.results[0].values[0][1] // 0')
    BASELINE_MAX_SEQ=$(echo "$app_info" | jq -r '.results[0].values[0][2] // 0')
    BASELINE_APP_VERSION_COUNT=$(echo "$app_info" | jq -r '.results[0].values[0][3] // 0')

    # Count downstream tables
    local dv_info
    dv_info=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_version")
    BASELINE_DOWNSTREAM_VERSION_COUNT=$(echo "$dv_info" | jq -r '.results[0].values[0][0] // 0')

    local do_info
    do_info=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_output")
    BASELINE_DOWNSTREAM_OUTPUT_COUNT=$(echo "$do_info" | jq -r '.results[0].values[0][0] // 0')

    # Count MinIO archives (only when MinIO is deployed)
    if [[ "$MINIO_AVAILABLE" == "true" && -n "$BASELINE_APP_ID" ]]; then
        local minio_json
        minio_json=$(minio_list_on_vm "$BASELINE_APP_ID")
        BASELINE_MINIO_ARCHIVE_COUNT=$(echo "$minio_json" | jq -r 'select(.status == "success") | .key' 2>/dev/null | grep -c '\.tar\.gz$' || echo "0")
    else
        BASELINE_MINIO_ARCHIVE_COUNT=0
    fi

    log_info "Baseline state:"
    log_info "  app_id:                    ${BASELINE_APP_ID}"
    log_info "  app_version count:         ${BASELINE_APP_VERSION_COUNT}"
    log_info "  app_downstream_version:    ${BASELINE_DOWNSTREAM_VERSION_COUNT}"
    log_info "  app_downstream_output:     ${BASELINE_DOWNSTREAM_OUTPUT_COUNT}"
    log_info "  Sequence range:            [${BASELINE_MIN_SEQ}, ${BASELINE_MAX_SEQ}]"
    log_info "  MinIO archive count:       ${BASELINE_MINIO_ARCHIVE_COUNT}"
}

load_image() {
    log_info "Building container image locally..."

    # Build image if not already present
    if ! docker image inspect kots-version-trim:test &>/dev/null; then
        docker build -t kots-version-trim:test "${REPO_DIR}"
    else
        log_info "Image kots-version-trim:test already exists locally."
    fi

    # Push to ttl.sh (free ephemeral registry, no auth required, 1h TTL).
    # This avoids needing to pipe through SSH into containerd.
    local random_tag
    random_tag="ttl.sh/kots-version-trim-${RANDOM}:1h"
    log_info "Pushing image to ttl.sh as ${random_tag} ..."
    docker tag kots-version-trim:test "${random_tag}"
    docker push "${random_tag}"
    REMOTE_IMAGE_TAG="${random_tag}"
    log_info "Image available at ${REMOTE_IMAGE_TAG}"
}

apply_manifests() {
    log_info "Copying manifests to VM and applying ServiceAccount..."

    if [[ -z "${REMOTE_IMAGE_TAG}" ]]; then
        log_error "REMOTE_IMAGE_TAG is not set -- run load_image first"
        exit 1
    fi

    # Create a temporary manifests directory with the ttl.sh image reference
    local tmpdir
    tmpdir=$(mktemp -d)
    cp "${REPO_DIR}/manifests/serviceaccount.yaml" "${tmpdir}/"

    # Patch manifests: replace placeholder image with ttl.sh tag, pull policy Always.
    # When MinIO is not deployed (KOTS without object storage), also inject --skip-minio
    # so the Job doesn't try to connect to a non-existent MinIO instance.
    local skip_minio_arg=""
    if [[ "$MINIO_AVAILABLE" == "false" ]]; then
        skip_minio_arg="--skip-minio"
    fi

    python3 - "${REPO_DIR}/manifests/job.yaml" "${tmpdir}/job.yaml" "${REMOTE_IMAGE_TAG}" "${skip_minio_arg}" <<'PYEOF'
import sys, re, yaml
src, dst, tag, skip_minio = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(src) as f:
    manifest = yaml.safe_load(f)
# Replace image and set pull policy
container = manifest['spec']['template']['spec']['containers'][0]
container['image'] = tag
container['imagePullPolicy'] = 'Always'
# Inject --skip-minio if requested
if skip_minio and skip_minio not in container.get('args', []):
    container.setdefault('args', []).append(skip_minio)
with open(dst, 'w') as f:
    yaml.dump(manifest, f, default_flow_style=False)
PYEOF

    python3 - "${REPO_DIR}/manifests/job-execute.yaml" "${tmpdir}/job-execute.yaml" "${REMOTE_IMAGE_TAG}" "${skip_minio_arg}" <<'PYEOF'
import sys, re, yaml
src, dst, tag, skip_minio = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(src) as f:
    manifest = yaml.safe_load(f)
container = manifest['spec']['template']['spec']['containers'][0]
container['image'] = tag
container['imagePullPolicy'] = 'Always'
if skip_minio and skip_minio not in container.get('args', []):
    container.setdefault('args', []).append(skip_minio)
with open(dst, 'w') as f:
    yaml.dump(manifest, f, default_flow_style=False)
PYEOF

    scp_vm "${tmpdir}/." "/tmp/kots-trim-manifests"
    rm -rf "${tmpdir}"

    kubectl_ec "apply -f /tmp/kots-trim-manifests/serviceaccount.yaml"
    log_info "ServiceAccount applied."
}

run_dry_run() {
    log_info "=== Phase 3: Dry-run validation ==="

    # Apply the dry-run Job (default manifest includes --dry-run in args)
    kubectl_ec "apply -f /tmp/kots-trim-manifests/job.yaml"
    log_info "Dry-run Job applied. Waiting for completion..."

    kubectl_ec "wait --for=condition=complete job/kots-version-trim -n ${KOTS_NAMESPACE} --timeout=120s"

    log_info "Dry-run Job logs:"
    kubectl_ec "logs job/kots-version-trim -n ${KOTS_NAMESPACE}"

    # Verify no data was modified
    local post_count
    post_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_version" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$post_count" -eq "$BASELINE_APP_VERSION_COUNT" ]]; then
        log_pass "Dry-run: app_version count unchanged (${post_count})"
    else
        log_fail "Dry-run: app_version count changed! Expected ${BASELINE_APP_VERSION_COUNT}, got ${post_count}"
    fi

    local post_dv_count
    post_dv_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_version" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$post_dv_count" -eq "$BASELINE_DOWNSTREAM_VERSION_COUNT" ]]; then
        log_pass "Dry-run: app_downstream_version count unchanged (${post_dv_count})"
    else
        log_fail "Dry-run: app_downstream_version count changed! Expected ${BASELINE_DOWNSTREAM_VERSION_COUNT}, got ${post_dv_count}"
    fi

    local post_do_count
    post_do_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_output" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$post_do_count" -eq "$BASELINE_DOWNSTREAM_OUTPUT_COUNT" ]]; then
        log_pass "Dry-run: app_downstream_output count unchanged (${post_do_count})"
    else
        log_fail "Dry-run: app_downstream_output count changed! Expected ${BASELINE_DOWNSTREAM_OUTPUT_COUNT}, got ${post_do_count}"
    fi

    # Clean up dry-run Job
    kubectl_ec "delete job kots-version-trim -n ${KOTS_NAMESPACE}"
    log_info "Dry-run Job cleaned up."
}

run_execute() {
    log_info "=== Phase 4: Execute validation ==="

    # Apply the execute Job (--keep-last 2, no --dry-run)
    kubectl_ec "apply -f /tmp/kots-trim-manifests/job-execute.yaml"
    log_info "Execute Job applied. Waiting for completion..."

    kubectl_ec "wait --for=condition=complete job/kots-version-trim -n ${KOTS_NAMESPACE} --timeout=120s"

    log_info "Execute Job logs:"
    kubectl_ec "logs job/kots-version-trim -n ${KOTS_NAMESPACE}"

    # Clean up execute Job
    kubectl_ec "delete job kots-version-trim -n ${KOTS_NAMESPACE}"
    log_info "Execute Job cleaned up."
}

verify_results() {
    log_info "=== Verifying results after execute ==="

    # Check app_version: should have at most 2 rows
    local av_count
    av_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_version" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$av_count" -le 2 ]]; then
        log_pass "app_version count <= 2 after --keep-last 2 (actual: ${av_count})"
    else
        log_fail "app_version count should be <= 2, got ${av_count}"
    fi

    # Check app_downstream_version count matches
    local dv_count
    dv_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_version" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$dv_count" -le 2 ]]; then
        log_pass "app_downstream_version count <= 2 (actual: ${dv_count})"
    else
        log_fail "app_downstream_version count should be <= 2, got ${dv_count}"
    fi

    # Check app_downstream_output count matches
    local do_count
    do_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_downstream_output" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$do_count" -le 2 ]]; then
        log_pass "app_downstream_output count <= 2 (actual: ${do_count})"
    else
        log_fail "app_downstream_output count should be <= 2, got ${do_count}"
    fi

    # Check MinIO archives: count should match retained rqlite sequences.
    # Only applicable when MinIO is deployed (KOTS with object storage).
    if [[ "$MINIO_AVAILABLE" == "true" && -n "$BASELINE_APP_ID" ]]; then
        local minio_json
        minio_json=$(minio_list_on_vm "$BASELINE_APP_ID")
        local minio_count
        minio_count=$(echo "$minio_json" | jq -r 'select(.status == "success") | .key' 2>/dev/null | grep -c '\.tar\.gz$' || echo "0")
        if [[ "$minio_count" -le 2 ]]; then
            log_pass "MinIO archive count <= 2 (actual: ${minio_count})"
        else
            log_fail "MinIO archive count should be <= 2, got ${minio_count}"
        fi
    else
        log_info "Skipping MinIO verification: MinIO not deployed or no app_id at baseline."
    fi
}

run_noop_check() {
    log_info "=== Phase 5: No-op re-run verification ==="

    # Re-apply the execute Job with the same --keep-last 2
    kubectl_ec "apply -f /tmp/kots-trim-manifests/job-execute.yaml"
    log_info "No-op Job applied. Waiting for completion..."

    kubectl_ec "wait --for=condition=complete job/kots-version-trim -n ${KOTS_NAMESPACE} --timeout=120s"

    local noop_logs
    noop_logs=$(kubectl_ec "logs job/kots-version-trim -n ${KOTS_NAMESPACE}")
    log_info "No-op Job logs:"
    echo "$noop_logs"

    # Verify the job exited successfully (it did if we got here due to wait --for=condition=complete)
    log_pass "No-op re-run exited 0"

    # Verify counts are still the same as after execute
    local av_count
    av_count=$(rqlite_query_on_vm "SELECT COUNT(*) FROM app_version" | jq -r '.results[0].values[0][0] // 0')
    if [[ "$av_count" -le 2 ]]; then
        log_pass "No-op: app_version count still <= 2 (actual: ${av_count})"
    else
        log_fail "No-op: app_version count changed unexpectedly, got ${av_count}"
    fi

    # Clean up
    kubectl_ec "delete job kots-version-trim -n ${KOTS_NAMESPACE}"
    log_info "No-op Job cleaned up."
}

# shellcheck disable=SC2329  # invoked indirectly via trap
teardown() {
    if [[ "$SKIP_TEARDOWN" == "true" ]]; then
        log_info "Teardown skipped (--skip-teardown). VM ${VM_ID:-unknown} remains running."
        return 0
    fi

    log_info "=== Teardown ==="

    # Delete manifests from the cluster (best-effort)
    if [[ -n "${SSH_ENDPOINT:-}" ]]; then
        kubectl_ec "delete -f /tmp/kots-trim-manifests/ --ignore-not-found" 2>/dev/null || true
    fi

    # Remove the CMX VM
    if [[ -n "${VM_ID:-}" ]]; then
        log_info "Deleting CMX VM ${VM_ID}..."
        replicated vm rm "${VM_ID}" || {
            log_error "Failed to delete VM ${VM_ID}. Manual cleanup required: replicated vm rm ${VM_ID}"
        }
        log_info "VM deleted."
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cluster-prefix)
                if [[ $# -lt 2 ]]; then
                    log_error "--cluster-prefix requires a value"
                    exit 1
                fi
                CLUSTER_PREFIX="$2"
                shift 2
                ;;
            --skip-teardown)
                SKIP_TEARDOWN=true
                shift
                ;;
            --reuse-vm)
                if [[ $# -lt 2 ]]; then
                    log_error "--reuse-vm requires a VM id"
                    exit 1
                fi
                REUSE_VM_ID="$2"
                shift 2
                ;;
            --help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                usage >&2
                exit 1
                ;;
        esac
    done

    # Register teardown trap so cleanup always runs
    trap teardown EXIT

    log_info "Starting e2e validation for kots-version-trim"
    log_info "Cluster prefix: ${CLUSTER_PREFIX}"
    log_info "Skip teardown:  ${SKIP_TEARDOWN}"
    echo ""

    # Phase 0: Prerequisites
    check_deps

    # Phase 1: Provision and install (skipped if --reuse-vm)
    if [[ -n "${REUSE_VM_ID}" ]]; then
        VM_ID="${REUSE_VM_ID}"
        VM_NAME=$(replicated vm ls --output json | jq -r --arg id "${VM_ID}" '.[] | select(.id == $id) | .name')
        SSH_ENDPOINT=$(replicated vm ssh-endpoint "${VM_ID}")
        log_info "Reusing VM ${VM_ID} (${VM_NAME}), SSH: ${SSH_ENDPOINT}"
    else
        provision_vm
        install_storagebox
        wait_for_kots
    fi

    # Phase 2: Build image, detect MinIO, seed test data, record baseline, deploy manifests
    load_image
    detect_minio
    seed_test_versions
    record_baseline
    apply_manifests

    # Phase 3: Dry-run
    run_dry_run

    # Phase 4: Execute
    run_execute
    verify_results

    # Phase 5: No-op re-run
    run_noop_check

    # Summary
    echo ""
    log_info "========================================="
    log_info "  E2E Validation Summary"
    log_info "========================================="
    log_info "  Passed: ${TESTS_PASSED}"
    log_info "  Failed: ${TESTS_FAILED}"
    log_info "========================================="

    if [[ "$TESTS_FAILED" -gt 0 ]]; then
        log_error "${TESTS_FAILED} test(s) failed."
        exit 1
    fi

    log_info "All tests passed."
    exit 0
}

main "$@"

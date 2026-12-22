#!/bin/bash
#
# Find benchmark runs in Prow and send each artifact to the storage worker.
#
# Usage:
#   ci-scripts/prow-to-storage.sh                  # upload for real
#   DRY_RUN=true ci-scripts/prow-to-storage.sh     # preview without uploading

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────

PROW_GCSWEB_HOST="${PROW_GCSWEB_HOST:-https://gcsweb-ci.apps.ci.l2s4.p1.openshiftapps.com}"
PROW_LOGS_URL="${PROW_GCSWEB_HOST%/}/gcs/test-platform-results-public/logs"

DRY_RUN="${DRY_RUN:-false}"

# ── Mirror checkout ───────────────────────────────────────────────────────────

[[ -n "${HDM_DIR:-}" && -d "$HDM_DIR" ]] || {
    echo "HDM_DIR must point to horreum-data-mirror" >&2
    exit 1
}

# ── Functions ─────────────────────────────────────────────────────────────────

log() {
    printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >&2
}

prow_list() {
    shovel.py prow --base-url "$PROW_LOGS_URL" --job-name "$1" list
}

prow_subjob_list() {
    local job="$1" build_id="$2" run="$3" artifact_dir="$4" link
    shovel.py html links \
        --url "$PROW_LOGS_URL/$job/$build_id/artifacts/$run/$artifact_dir" \
        --regexp '.*/run-[^/]+/' |
        while IFS= read -r link; do
            link="${link%/}"
            printf '%s\n' "${link##*/}"
        done
}

# Map a job name to its artifact directory within the Prow run.
artifact_path_for() {
    case "$1" in
        tkn-res-*) echo "openshift-pipelines-scaling-pipelines/artifacts/" ;;
        *)         echo "openshift-pipelines-max-concurrency/artifacts/"   ;;
    esac
}

# Process one benchmark artifact with the Python storage worker.
# $1 - Prow job   $2 - build ID   $3 - run name
# $4 - artifact directory   $5 - subjob name (optional)
process_artifact() {
    local args=(
        --prow-logs-url "$PROW_LOGS_URL" --prow-job "$1" --job-run-id "$2"
        --prow-run "$3" --artifact-dir "$4" --subjob "${5:-}"
    )
    if [[ "$DRY_RUN" == true ]]; then
        args+=(--dry-run)
    else
        args+=(--alert-manifest "$alert_manifest")
    fi
    if ! python3 ci-scripts/prow-to-storage.py "${args[@]}"; then
        errors=$((errors + 1))
    fi
}

# Iterate discovered jobs: list Prow runs, download artifacts, upload.
process_prow_jobs() {
    local prow_job prow_run job_path
    while IFS=$'\t' read -r -u 3 prow_job prow_run; do
        job_path="$(artifact_path_for "$prow_run")"
        log "Processing: $prow_run"

        local run_ids run_id subjobs subjob
        if ! run_ids="$(prow_list "$prow_job")"; then
            log "Failed to list Prow runs for $prow_run"
            errors=$((errors + 1))
            continue
        fi
        for run_id in $run_ids; do
            if ! subjobs="$(prow_subjob_list "$prow_job" "$run_id" "$prow_run" "$job_path")"; then
                log "Failed to list subjobs for $prow_run/$run_id"
                errors=$((errors + 1))
                continue
            fi

            if [[ -z "$subjobs" ]]; then
                process_artifact "$prow_job" "$run_id" "$prow_run" "$job_path"
            else
                for subjob in $subjobs; do
                    process_artifact "$prow_job" "$run_id" "$prow_run" "$job_path" "$subjob"
                done
            fi
        done
    done 3<<< "$1"
}

# ── Main ──────────────────────────────────────────────────────────────────────

prow_jobs="$(python3 ci-scripts/prow-to-storage.py list-jobs)"
errors=0

if [[ "$DRY_RUN" != true ]]; then
    alert_manifest="$(mktemp)"
    trap 'rm -f "$alert_manifest"' EXIT
fi

process_prow_jobs "$prow_jobs"

if [[ "$DRY_RUN" != true ]]; then
    if ! python3 ci-scripts/check-prow-alerts.py \
        --manifest "$alert_manifest" \
        --collection-errors "$errors" \
        --output prow-alert-summary.txt \
        --notifications-json prow-alert-messages.json; then
        log "Post-collection alert check failed"
        errors=$((errors + 1))
    fi
fi

if (( errors > 0 )); then
    log "Finished with $errors failed operations"
    exit 1
fi
log "Finished without errors"

#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

source "$(dirname "$0")/lib.sh"

ARTIFACT_DIR=${ARTIFACT_DIR:-artifacts}
monitoring_collection_data=$ARTIFACT_DIR/benchmark-tekton.json
monitoring_collection_log=$ARTIFACT_DIR/monitoring-collection.log
monitoring_collection_dir=$ARTIFACT_DIR/monitoring-collection-raw-data-dir
tekton_pipelines_controller_log=$ARTIFACT_DIR/tekton-pipelines-controller.log
tekton_chains_controller_log=$ARTIFACT_DIR/tekton-chains-controller.log
tekton_results_watcher_log=$ARTIFACT_DIR/tekton-results-watcher.log
creationtimestamp_collection_log=$ARTIFACT_DIR/creationtimestamp-collection.log
results_api_logs="$ARTIFACT_DIR/results-api-logs.txt"
results_api_json="$ARTIFACT_DIR/results-api-logs.json"
results_api_error_logs="$ARTIFACT_DIR/results-api-logs-parse-errors.txt"
results_api_db_sql="$ARTIFACT_DIR/tekton-results-postgres-pgdump.dump"
INSTALL_RESULTS="${INSTALL_RESULTS:-false}"

info "Collecting artifacts..."
mkdir -p "${ARTIFACT_DIR}"
mkdir -p "${monitoring_collection_dir}"
[ -f tests/scaling-pipelines/benchmark-tekton.json ] && mv tests/scaling-pipelines/benchmark-tekton.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/benchmark-stats.csv ] && mv tests/scaling-pipelines/benchmark-stats.csv "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/cluster-benchmark-stats.csv ] && mv tests/scaling-pipelines/cluster-benchmark-stats.csv "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/pipelineruns-stats.csv ] && mv tests/scaling-pipelines/pipelineruns-stats.csv "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/taskruns-stats.csv ] && mv tests/scaling-pipelines/taskruns-stats.csv "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/benchmark-output.json ] && mv tests/scaling-pipelines/benchmark-output.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/pipelineruns.json ] && mv tests/scaling-pipelines/pipelineruns.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/taskruns.json ] && mv tests/scaling-pipelines/taskruns.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/pods.json ] && mv tests/scaling-pipelines/pods.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/resolutionrequests.json ] && mv tests/scaling-pipelines/resolutionrequests.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/tekton-pipelines-remote-resolvers.log ] && mv tests/scaling-pipelines/tekton-pipelines-remote-resolvers.log "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/imagestreamtags.json ] && mv tests/scaling-pipelines/imagestreamtags.json "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/measure-signed.csv ] && mv tests/scaling-pipelines/measure-signed.csv "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/locust-test.log ] && mv tests/scaling-pipelines/locust-test.log "${ARTIFACT_DIR}/"
[ -f tests/scaling-pipelines/locust-concurrent.json ] && mv tests/scaling-pipelines/locust-concurrent.json "${ARTIFACT_DIR}/"
if [ -d tests/scaling-pipelines/locust-concurrent ]; then
    mkdir -p "${ARTIFACT_DIR}/locust-concurrent"
    for locust_iteration_log in tests/scaling-pipelines/locust-concurrent/*; do
        if [ -e "$locust_iteration_log" ]; then
            mv "$locust_iteration_log" "${ARTIFACT_DIR}/locust-concurrent/"
        fi
    done
fi

info "Collecting logs..."
oc -n openshift-pipelines logs --tail=-1 --all-containers=true --max-log-requests=10 -l app.kubernetes.io/name=controller,app.kubernetes.io/part-of=tekton-pipelines,app=tekton-pipelines-controller >"$tekton_pipelines_controller_log" || true
oc -n openshift-pipelines logs --tail=-1 --all-containers=true --max-log-requests=10 -l app.kubernetes.io/name=controller,app.kubernetes.io/part-of=tekton-chains,app=tekton-chains-controller >"$tekton_chains_controller_log" || true

if [ "$INSTALL_RESULTS" == "true" ]; then
    info "Collecting Tekton Results Watcher logs..."
    oc -n openshift-pipelines logs --tail=-1 --all-containers=true --max-log-requests=10 -l app.kubernetes.io/name=tekton-results-watcher >"$tekton_results_watcher_log" || true
    oc -n tekton-pipelines logs --tail=-1 --all-containers=true --max-log-requests=10 -l app.kubernetes.io/name=tekton-results-watcher >>"$tekton_results_watcher_log" || true
fi

info "Setting up tool to collect monitoring data..."
python3 -m venv venv
set +u
source venv/bin/activate
set -u
python3 -m pip install --quiet -U pip setuptools
python3 -m pip install --quiet -e "git+https://github.com/redhat-performance/opl.git#egg=opl-rhcloud-perf-team-core&subdirectory=core"
set +u
deactivate
set -u

# track monitoring start time
mstart=$(date --utc --iso-8601=seconds)

info "Collecting monitoring data..."
if [ -f "$monitoring_collection_data" ]; then
    set +u
    source venv/bin/activate
    set -u
    mstart=$(date --utc --date "$(status_data.py --status-data-file "$monitoring_collection_data" --get results.started)" --iso-8601=seconds)
    mend=$(date --utc --date "$(status_data.py --status-data-file "$monitoring_collection_data" --get results.ended)" --iso-8601=seconds)
    mhost=$(kubectl -n openshift-monitoring get route -l app.kubernetes.io/name=thanos-query -o json | jq --raw-output '.items[0].spec.host')
    status_data.py \
        --status-data-file "$monitoring_collection_data" \
        --additional ./config/cluster_read_config.yaml \
        --monitoring-start "$mstart" \
        --monitoring-end "$mend" \
        --monitoring-raw-data-dir "$monitoring_collection_dir" \
        --prometheus-host "https://$mhost" \
        --prometheus-port 443 \
        --prometheus-token "$(oc whoami -t)" \
        -d >"$monitoring_collection_log" 2>&1
    
    # Check whether there are cluster_read_config.yaml in test scenario
    if [ -f "tests/scaling-pipelines/scenario/$TEST_SCENARIO/cluster_read_config.yaml" ]; then
        status_data.py \
            --status-data-file "$monitoring_collection_data" \
            --additional "tests/scaling-pipelines/scenario/$TEST_SCENARIO/cluster_read_config.yaml" \
            --monitoring-start "$mstart" \
            --monitoring-end "$mend" \
            --monitoring-raw-data-dir "$monitoring_collection_dir" \
            --prometheus-host "https://$mhost" \
            --prometheus-port 443 \
            --prometheus-token "$(oc whoami -t)" \
            -d >>"$monitoring_collection_log" 2>&1
    else 
        warning "File cluster_read_config.yaml not found in test scenario $TEST_SCENARIO"
    fi

    set +u
    deactivate
    set -u
else
    warning "File $monitoring_collection_data not found!"
fi

info "Collecting TaskRun creationTimestamp -> Pod creationTimestamp difference..."
if [ -f "$monitoring_collection_data" ] && [ -f "${ARTIFACT_DIR}/taskruns.json" ] && [ -f "${ARTIFACT_DIR}/pods.json" ]; then
    set +u
    source venv/bin/activate
    set -u
    tools/compare-TaskRun-Pod-creationTimestamp.py \
        --status-data-file "$monitoring_collection_data" \
        --taskruns-list "${ARTIFACT_DIR}/taskruns.json" \
        --pods-list "${ARTIFACT_DIR}/pods.json" \
        -d >"$creationtimestamp_collection_log" 2>&1
    set +u
    deactivate
    set -u
else
    warning "Required files not found!"
fi

info "Collecting nightly build information..."
if [ -f "$monitoring_collection_data" ]; then
    capture_nightly_build_info "$monitoring_collection_data"
else
    warning "Status data file $monitoring_collection_data not found, skipping nightly build info collection"
fi

info "Collecting HA, QBT and Resolver configuration..."
if [ -f "$monitoring_collection_data" ]; then
    capture_ha_qbt_config "$monitoring_collection_data"
else
    warning "Status data file $monitoring_collection_data not found, skipping HA, QBT and Resolver configuration collection"
fi

info "Collecting scenario name..."
if [ -f "$monitoring_collection_data" ]; then
    capture_scenario_name "$monitoring_collection_data"
else
    warning "Status data file $monitoring_collection_data not found, skipping scenario name collection"
fi

if [ "$INSTALL_RESULTS" == "true" ]; then
    info "Collecting Results-API DB Dump"
    
    # Fetch Postgres User & Password 
    pg_user=$(oc -n openshift-pipelines get secret tekton-results-postgres -o json | jq -r '.data.POSTGRES_USER' | base64 -d)
    pg_pwd=$(oc -n openshift-pipelines get secret tekton-results-postgres -o json | jq -r '.data.POSTGRES_PASSWORD' | base64 -d)

    # Dump Postgres Database
    oc -n openshift-pipelines exec -i tekton-results-postgres-0 -- bash -c "PGPASSWORD=$pg_pwd pg_dump --format=c tekton-results -U $pg_user --file=/tmp/pg_data.dump"

    kubectl -n openshift-pipelines cp --retries 10 tekton-results-postgres-0:/tmp/pg_data.dump "$results_api_db_sql"
    
    # Capture DB Table counts
    info "Collecting Results-API DB Table Counts"

    capture_results_db_query "$pg_user" "$pg_pwd" "tekton-results" "select type, count(*) from records group by type" "$monitoring_collection_data"

    capture_results_db_query "$pg_user" "$pg_pwd" "tekton-results" "select recordsummary_type , count(*) from results group by recordsummary_type" "$monitoring_collection_data"

    capture_results_db_query "$pg_user" "$pg_pwd" "tekton-results" "select count(*) from results where recordsummary_type = ''" "$monitoring_collection_data"

    capture_results_db_query "$pg_user" "$pg_pwd" "tekton-results" "select parent, count(*) from records group by parent order by parent" "$monitoring_collection_data"

    capture_results_db_query "$pg_user" "$pg_pwd" "tekton-results" "select parent, type, count(*) from records group by parent, type order by parent" "$monitoring_collection_data"


    info "Collecting Results-API log data"

    # JSON fields from log lines
    JQ_FIELDS_TO_EXTRACT='{timestamp: .ts, "grpc.start_time": .["grpc.start_time"], "grpc.request.deadline": .["grpc.request.deadline"], "grpc.method": .["grpc.method"], "grpc.code": .["grpc.code"], "grpc.time_duration_in_ms": .["grpc.time_duration_in_ms"]}'

    # Fetch logs from results-api pods
    oc -n openshift-pipelines logs --tail=-1 -l app.kubernetes.io/name=tekton-results-api >> "$results_api_logs"
    oc -n tekton-pipelines logs --tail=-1 -l app.kubernetes.io/name=tekton-results-api >> "$results_api_logs"

    # Parse and store JSON log lines 
    echo "[" > "$results_api_json"
    grep -oE '\{[^}]+\}' "$results_api_logs" \
        | jq -e -c "$JQ_FIELDS_TO_EXTRACT" 2>"$results_api_error_logs" \
        | sed '$!s/$/,/' >> "$results_api_json"
    echo "]" >> "$results_api_json"

    info "Parsing Locust summary stats"
    locust_log="$ARTIFACT_DIR/locust-test.log"
    if [ -f "$ARTIFACT_DIR/locust-concurrent.json" ]; then
        # Keep every iteration. The legacy single-value summary would overwrite earlier cycles.
        jq --slurpfile concurrent "$ARTIFACT_DIR/locust-concurrent.json" \
            '.results.ResultsAPIConcurrent = $concurrent[0]' "$monitoring_collection_data" \
            > "${monitoring_collection_data}.tmp" && mv "${monitoring_collection_data}.tmp" "$monitoring_collection_data"
    elif [ -f "$locust_log" ]; then
        locust_summary=$(python3 -c "
import json, re, sys

with open('$locust_log') as f:
    content = f.read()

# Final summary is printed after 'Shutting down' for each scenario
shutdown_blocks = content.split('Shutting down (exit code 0)')

results = {}
for block in shutdown_blocks[1:]:
    lines = block.strip().split('\n')
    for line in lines:
        match = re.match(
            r'\s*GET\s+(\S+)\s+(\d+)\s+(\d+)\([\d.]+%\)\s+\|\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+\|\s+([\d.]+)\s+([\d.]+)',
            line
        )
        if match and match.group(1) != 'fetch_id':
            name = match.group(1)
            results[name] = {
                'count': int(match.group(2)),
                'failures': int(match.group(3)),
                'latency_ms': {
                    'min': int(match.group(5)),
                    'avg': int(match.group(4)),
                    'max': int(match.group(6)),
                },
                'rps': float(match.group(8))
            }
            break

if results:
    print(json.dumps(results))
")

        if [ -n "$locust_summary" ]; then
            jq --argjson locust "$locust_summary" '.results.ResultsAPI = $locust' "$monitoring_collection_data" > "${monitoring_collection_data}.tmp" && mv "${monitoring_collection_data}.tmp" "$monitoring_collection_data"
        fi
    else
        warning "Locust log file not found, skipping Locust summary"
    fi
else
    info "Skipping Results-API log data"
fi

# The echo scenario has known log lines, so verify every run and TaskRun log.
# Other scenarios can opt in once their expected log lines are defined.
# This is the direct ingestion gate for Citi Results scale testing: every
# expected PipelineRun/TaskRun UID must land complete in PostgreSQL, and every
# expected TaskRun log must be retrievable with the exact echo markers.
if [ -z "${VERIFY_RESULTS_INGESTION:-}" ]; then
    if [ "${TEST_SCENARIO:-}" == "timebased-sign-pruner" ]; then
        VERIFY_RESULTS_INGESTION=true
    else
        VERIFY_RESULTS_INGESTION=false
    fi
fi

if [ "$INSTALL_RESULTS" == "true" ] && [ "$VERIFY_RESULTS_INGESTION" == "true" ]; then
    info "Verifying Tekton Results ingestion..."
    ingestion_report="$ARTIFACT_DIR/results-ingestion-verification.json"
    db_records_csv="$ARTIFACT_DIR/results-ingestion-db-records.csv"
    manifest_src="tests/scaling-pipelines/scenario/${TEST_SCENARIO}/pipeline.yaml"
    manifest_dst="$ARTIFACT_DIR/results-ingestion-pipeline.yaml"
    if [ -f "$manifest_src" ]; then
        cp "$manifest_src" "$manifest_dst"
    elif [ ! -f "$manifest_dst" ]; then
        fatal "Generated pipeline manifest not found at $manifest_src or $manifest_dst"
    fi
    db_query_failed=false
    if ! oc -n openshift-pipelines exec -i tekton-results-postgres-0 -- \
        env "PGPASSWORD=$pg_pwd" psql -X -q -t --csv -d tekton-results -U "$pg_user" \
        -c "SELECT parent, type, name, COALESCE(data #>> '{status,completionTime}', data #>> '{value,status,completionTime}') FROM records WHERE parent LIKE 'benchmark%'" \
        > "$db_records_csv"; then
        db_query_failed=true
    fi
    results_route=$(oc -n openshift-pipelines get route tekton-results-api-service \
        -o jsonpath='{.spec.host}' 2>/dev/null || true)
    verifier_args=(
        --benchmark-output "$ARTIFACT_DIR/benchmark-output.json"
        --status-data "$monitoring_collection_data"
        --pipelineruns "$ARTIFACT_DIR/pipelineruns.json"
        --taskruns "$ARTIFACT_DIR/taskruns.json"
        --db-records "$db_records_csv"
        --manifest "$manifest_dst"
        --api-url "${results_route:+https://$results_route}"
        --output "$ingestion_report"
    )
    if [ "$db_query_failed" == "true" ]; then
        verifier_args+=(--db-query-failed)
    fi
    # Count-based runs know the planned PipelineRun total. Time-based runs
    # (TOTAL_TIMEOUT set) ignore TEST_TOTAL, so do not enforce it here.
    if [ -z "${TOTAL_TIMEOUT:-}" ] && [ "${TEST_TOTAL:-0}" -gt 0 ] 2>/dev/null; then
        verifier_args+=(--expected-pipelineruns "$TEST_TOTAL")
    fi
    python3 tools/verify-results-ingestion.py "${verifier_args[@]}"
fi

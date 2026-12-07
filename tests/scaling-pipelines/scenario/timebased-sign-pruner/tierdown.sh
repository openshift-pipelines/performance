source scenario/common/lib.sh

# Locust test configurations
LOCUST_HOST="https://tekton-results-api-service.openshift-pipelines.svc.cluster.local:8080"
LOCUST_USERS=${LOCUST_USERS:-100}
LOCUST_SPAWN_RATE=${LOCUST_SPAWN_RATE:-10}
LOCUST_DURATION="${LOCUST_DURATION:-15m}"
LOCUST_WORKERS=${LOCUST_WORKERS:-5}
LOCUST_EXTRA_CMD="${LOCUST_EXTRA_CMD:-}"
LOCUST_WAIT_TIME=${LOCUST_WAIT_TIME:-600} # [Default: 10 mins]

concurrent_locust_status=0
if [ "${LOCUST_RUN_PHASE:-after-load}" == concurrent ]; then
    # Preserve failed read results, but still allow the usual post-load settling time.
    finish_concurrent_locust || concurrent_locust_status=$?
    wait_for_timeout "$LOCUST_WAIT_TIME" "allow final Results and log ingestion to settle"
else
    wait_for_timeout "$LOCUST_WAIT_TIME" "start Locust test"
    for locust_scenario in fetch-log fetch-record fetch-all-records; do
        run_locust "$locust_scenario" "$LOCUST_HOST" "$LOCUST_USERS" "$LOCUST_SPAWN_RATE" \
            "$LOCUST_DURATION" "$LOCUST_WORKERS" "$LOCUST_EXTRA_CMD"
    done
fi

# Update test end time
set_ended_now

if [ "${concurrent_locust_status:-0}" -ne 0 ]; then
    fatal "Concurrent Locust failed; inspect locust-concurrent.json and per-iteration logs"
fi

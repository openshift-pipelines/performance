# "timebased-sign-pruner" scenario

This scenario is supposed to stress Pipelines, Chains controller and Pruner by creating PR/TR at constant rate. The first part of the scenario evaluates the performances of TektonResults capacity to fetch and stores logs into persistent layer. The second part of the scenario, we run two locust API tests named *fetch-log* and *fetch-records* that stress tests the Tekton Results API.

## Execution Modes

This scenario supports two execution modes:

1. **Count-based mode**: Use `TEST_TOTAL` to run for a specific number of PipelineRuns (no time limit)
2. **Time-based mode**: Use `TOTAL_TIMEOUT` to run for a specific duration (ignores TEST_TOTAL)

**Note**: If both are set, `TOTAL_TIMEOUT` takes precedence (time-based mode). This handles the default `TEST_TOTAL=100` from `load-test.sh` gracefully.

### Examples

**Count-based execution:**
```bash
export TEST_TOTAL="1000"
# Scenario will create 1000 PipelineRuns
```

**Time-based execution:**
```bash
export TOTAL_TIMEOUT="7200"  # 2 hours
# Scenario will run for 2 hours
```

The following environment variables are available for controlling execution:
- **TEST_TOTAL**: Total number of PipelineRuns to execute (count-based mode, Default: 100 from load-test.sh)
- **TOTAL_TIMEOUT**: Total time for test execution in seconds (time-based mode, no default - must be explicitly set)
- **CHAINS_WAIT_TIME**: Wait period before enabling chains (Default: 600 = 10 mins)
- **PRUNER_WAIT_TIME**: Wait period before enabling pruner (Default: 600 = 10 mins)

The following environment variables are available for controlling the PR/TR payload size and log outputs:
- **TEST_BIGBANG_MULTI_STEP__TASK_COUNT**: Total number of tasks per Pipeline (Default: 5 tasks)
- **TEST_BIGBANG_MULTI_STEP__STEP_COUNT**: Total number of steps per Task (Default: 10 steps)
- **TEST_BIGBANG_MULTI_STEP__LINE_COUNT**: Total number of unique output log lines per step (Default: 15 lines)

The following environment variables are available to set Locust Test parameters:
- **LOCUST_USERS**: Total number of users to spawn (Default: 100)
- **LOCUST_SPAWN_RATE**: Number of users to spawn every second (Default: 10)
- **LOCUST_DURATION**: Total duration for locust testing (Default: 15m)
- **LOCUST_WORKERS**: Number of Locust worker pods (Default: 5)
- **LOCUST_EXTRA_CMD**: Additional Locust Command-line parameters.

This scenario **supports** multi-namespace testing through *TEST_NAMESPACE* env variable.

### Finalizer history

Use `finalizer_history` in `benchmark-output.json` to see which finalizers were
present when deletion started and whether Results had marked the run as stored.
The benchmark records this automatically for each PipelineRun and TaskRun.

The first entry shows the initial state observed by the benchmark. Later entries
show changes to the finalizers, the `results.tekton.dev/stored` annotation, or
the deletion state. Each entry includes the observation time, watch event type,
and Kubernetes resource version. The existing `finalizers` field tracks Chains
finalizers only.

### Authenticated Results API tests

Export `DEPLOYMENT_RESULTS_API_AUTH_DISABLE=false` for **both**
`ci-scripts/setup-cluster.sh` and `ci-scripts/load-test.sh`. Setup enables Results
API authentication and grants the `locust-operator:default` service account
read access to records and logs across namespaces. The Locust
operator uses this account for test pods; keep this namespace dedicated to the
benchmark. No bearer token is written to environment variables, ConfigMaps, or
artifacts. Locust reads its projected service-account token for each request so
rotation is respected.

Watcher authentication already uses its own service-account token. This switch
enables API enforcement, including Kubernetes TokenReview and SubjectAccessReview
calls. API QPS/burst tuning therefore exercises that client.
Leaving the switch unset preserves the previous setup behavior; `true` disables
API authentication explicitly.

### Repeated reads during ingestion

Set `LOCUST_RUN_PHASE=concurrent` to cycle GetRecord, ListRecords, and GetLog
during a time-based run. The default `after-load` mode runs the three endpoints
after ingestion.

```bash
export RUN_LOCUST=true
export LOCUST_RUN_PHASE=concurrent
export TOTAL_TIMEOUT=3600
```

By default, reads start five minutes after the first PipelineRun and stop at
least ten minutes before the end. Each iteration runs one endpoint for five
minutes with 100 total users across five workers. Use the existing Locust load
settings to change the duration, users, workers, or spawn rate. Set
`LOCUST_START_DELAY` or `LOCUST_STOP_BEFORE_END` in seconds to adjust the read
window. `LOCUST_WAIT_TIME` controls the separate settling period after ingestion.

The coordinator reserves five minutes for startup and one minute for cleanup
per iteration. A run must have room for all three endpoints. The last cycle
can end early when another iteration would exceed the cutoff. Leave
`LOCUST_SCENARIO` unset so the coordinator can select the endpoints.

The benchmark checks each read window against observed PipelineRun creation
times. It records how many PipelineRuns started during the window and the
longest gap between starts. Failed or incomplete iterations keep their logs
and available measurements. Cleanup verifies that the previous test's resources
are gone before another iteration can start.

Collection keeps the per-iteration logs under `locust-concurrent/` and stores
the full summary in `locust-concurrent.json` and
`benchmark-tekton.json` under `results.ResultsAPIConcurrent`.

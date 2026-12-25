#!/bin/bash

function _log() {
    echo "$( date -Ins --utc ) $1 $2" >&1
}

function debug() {
    _log DEBUG "$1"
}

function info() {
    _log INFO "$1"
}

function warning() {
    _log WARNING "$1"
}

function error() {
    _log ERROR "$1"
}

function fatal() {
    _log FATAL "$1"
    exit 1
}

function entity_by_selector_exists() {
    local ns
    local entity
    local l
    local expected
    local count

    ns="$1"
    entity="$2"
    l="$3"
    expected="${4:-}"   # Expect this much entities, if not set, expect more than 0

    count=$( kubectl -n "$ns" get "$entity" -l "$l" -o name 2>/dev/null | wc -l )

    if [ -n "$expected" ]; then
        debug "Number of $entity entities in $ns with label $l: $count out of $expected"
        if [ "$count" -eq "$expected" ]; then
            return 0
        fi
    else
        debug "Number of $entity entities in $ns with label $l: $count"
        if [ "$count" -gt 0 ]; then
            return 0
        fi
    fi

    return 1
}

function wait_for_entity_by_selector() {
    local timeout
    local ns
    local entity
    local l
    local expected
    local before
    local now

    timeout="$1"
    ns="$2"
    entity="$3"
    l="$4"
    expected="${5:-}"

    before=$(date --utc +%s)

    while ! entity_by_selector_exists "$ns" "$entity" "$l" "$expected"; do
        now=$(date --utc +%s)
        if [[ $(( now - before )) -ge "$timeout" ]]; then
            fatal "Required $entity did not appeared before timeout"
        fi
        debug "Still not ready ($(( now - before ))/$timeout), waiting and trying again"
        sleep 3
    done
}

# Wait until pods matching a label are Ready, ignoring Terminating pods from a rollout.
# kubectl wait -l ... waits for every matching pod, including ones being replaced, and times out.
function wait_for_ready_pods() {
    local timeout="$1"
    local ns="$2"
    local label="$3"
    local expected="${4:-1}"
    local before now counts ready not_ready

    before=$(date --utc +%s)
    while true; do
        counts=$(kubectl -n "$ns" get pods -l "$label" -o json 2>/dev/null | jq -r '
            [.items[] | select(.metadata.deletionTimestamp == null)] as $active
            | ($active | map(select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))) | length) as $ready
            | "\($ready) \(($active | length) - $ready)"
        ' || echo "0 0")
        ready="${counts%% *}"
        not_ready="${counts##* }"
        if [ "${ready:-0}" -ge "$expected" ] && [ "${not_ready:-0}" -eq 0 ]; then
            return 0
        fi
        now=$(date --utc +%s)
        if [[ $(( now - before )) -ge "$timeout" ]]; then
            fatal "Pods with label $label in $ns not ready before timeout (ready=${ready:-0} not_ready=${not_ready:-0} expected=$expected)"
        fi
        debug "Waiting for $label pods in $ns (ready=${ready:-0} not_ready=${not_ready:-0} expected=$expected, $(( now - before ))/$timeout)"
        sleep 3
    done
}

function capture_results_db_query(){
    local pg_user=$1
    local pg_pwd=$2
    local pg_db=$3
    local query=$4
    local output_file=$5

    local result
    result=$(oc -n openshift-pipelines exec -i tekton-results-postgres-0 -- bash -c "PGPASSWORD=$pg_pwd psql -d $pg_db -U $pg_user -c \"SELECT json_agg(t) from ($query) t\" --tuples-only --no-align ")
    
    if [ -z "$result" ]; then
        warning "No results found or query failed."
        return
    fi

    # Create the JSON structure for the current query
    local new_entry
    new_entry=$(jq -n --arg query "$query" --argjson result "$result" '
        {query: $query, result: $result}'
    )

    # Check if the output file exists
    if [ -f "$output_file" ]; then
        # Append to existing JSON array in the file
        jq --argjson new_entry "$new_entry" '.results.ResultsDB.queries += [$new_entry]' "$output_file" > "${output_file}.tmp" && mv "${output_file}.tmp" "$output_file"
    else
        # Create a new JSON array and add the new entry
        echo "{}" | jq ".results.ResultsDB.queries = [$new_entry]" > "$output_file"
    fi
}

version_gte() {
    # Compare whether the version number specified in the first argument
    # is greater than or equal to the version number in the second argument.

    # TODO: Use package manager utility for version comparison
    # https://github.com/openshift-pipelines/performance/pull/64#discussion_r2041881415
    printf '%s\n%s\n' "$2" "$1" | sort --check=quiet --version-sort
}

capture_nightly_build_info() {
    local output_file=$1

    info "Collecting nightly build information"

    # CatalogSource image reference
    local catalog_image
    catalog_image=$(oc get catalogsource custom-osp-nightly -n openshift-marketplace -o jsonpath='{.spec.image}' 2>/dev/null || echo "unknown")

    # Defaults
    local image_digest="unknown" image_created="unknown"
    local build_release="unknown" build_version="unknown"
    local pipelines_controller_git_commit="unknown"

    if [ "$catalog_image" != "unknown" ]; then
        local image_info_json
        image_info_json=$(oc image info "$catalog_image" --filter-by-os=linux/amd64 -o json 2>/dev/null || echo "")

        if [ -n "$image_info_json" ]; then
            read -r image_digest image_created build_release build_version <<<"$(
              echo "$image_info_json" | jq -r '
                [
                  .digest // "unknown",
                  .config.created // .config.config.Labels["build-date"] // "unknown",
                  (.config.config.Env[] | select(startswith("BUILD_RELEASE=")) | split("=")[1]) // "unknown",
                  (.config.config.Env[] | select(startswith("BUILD_VERSION=")) | split("=")[1]) // "unknown"
                ] | @tsv
              '
            )"
        fi
    fi

    local controller_image
    controller_image=$(
        oc -n openshift-pipelines get deploy tekton-pipelines-controller \
            -o jsonpath='{.spec.template.spec.containers[?(@.name=="tekton-pipelines-controller")].image}' \
            2>/dev/null
    ) || true
    
    controller_image="${controller_image#"${controller_image%%[![:space:]]*}"}"
    controller_image="${controller_image%"${controller_image##*[![:space:]]}"}"

    if [ -n "$controller_image" ] && [ "$controller_image" != "null" ]; then
        local controller_image_info_json
        controller_image_info_json=$(
            oc image info "$controller_image" --filter-by-os=linux/amd64 -o json 2>/dev/null
        ) || true
        if [ -n "$controller_image_info_json" ]; then
            pipelines_controller_git_commit=$(
                echo "$controller_image_info_json" | jq -r '
                    (.config.config.Labels // {}) as $L |
                    $L["upstream-vcs-ref"] // empty
                ' 2>/dev/null
            )
            [ -z "$pipelines_controller_git_commit" ] && pipelines_controller_git_commit="unknown"
        fi
    fi

    # Short SHA (7 chars) for upstream Pipelines revision
    if [ "$pipelines_controller_git_commit" != "unknown" ]; then
        pipelines_controller_git_commit="${pipelines_controller_git_commit:0:7}"
    fi

    # JSON struct
    local deployment_info_entry
    deployment_info_entry=$(jq -n \
        --arg deployment_type "${DEPLOYMENT_TYPE:-unknown}" \
        --arg deployment_version "${DEPLOYMENT_VERSION:-unknown}" \
        --arg is_nightly_build "${NIGHTLY_BUILD:-false}" \
        --arg image "$catalog_image" \
        --arg digest "$image_digest" \
        --arg created "$image_created" \
        --arg build_release "$build_release" \
        --arg build_version "$build_version" \
        --arg pipelines_controller_git_commit "$pipelines_controller_git_commit" \
        '{
            type: $deployment_type,
            version: $deployment_version,
            is_nightly_build: ($is_nightly_build | test("true"; "i")),
            nightly_build: {
                image: $image,
                digest: $digest,
                created: $created,
                build_release: $build_release,
                build_version: $build_version,
                pipelines_controller_git_commit: $pipelines_controller_git_commit
            }
        }')

    # Merge into output file (create if not exists)
    (jq --argjson deployment_info "$deployment_info_entry" \
        '.deployment = $deployment_info' "$output_file" 2>/dev/null \
     || echo "{}" | jq --argjson deployment_info "$deployment_info_entry" '.deployment = $deployment_info') \
     > "${output_file}.tmp" && mv "${output_file}.tmp" "$output_file"

    info "Nightly build info collected: $catalog_image ($image_digest)"
}

capture_ha_qbt_config() {
    local output_file=$1

    info "Collecting HA, QBT and Resolver configuration information"

    (cat "$output_file" 2>/dev/null || echo "{}") | jq \
        --arg ha_replicas "${DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS:-${DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS:-${DEPLOYMENT_RESOLVERS_HA_REPLICAS:-0}}}" \
        --arg controller_type "${DEPLOYMENT_PIPELINES_CONTROLLER_TYPE:-deployments}" \
        --arg qps "${DEPLOYMENT_PIPELINES_KUBE_API_QPS:-${DEPLOYMENT_CHAINS_KUBE_API_QPS:-}}" \
        --arg burst "${DEPLOYMENT_PIPELINES_KUBE_API_BURST:-${DEPLOYMENT_CHAINS_KUBE_API_BURST:-}}" \
        --arg threads "${DEPLOYMENT_PIPELINES_THREADS_PER_CONTROLLER:-${DEPLOYMENT_CHAINS_THREADS_PER_CONTROLLER:-}}" \
        --arg install_results "${INSTALL_RESULTS:-false}" \
        --arg watcher_replicas "${DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS:-0}" \
        --arg watcher_type "${DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE:-deployments}" \
        --arg watcher_qps "${DEPLOYMENT_RESULTS_WATCHER_KUBE_API_QPS:-}" \
        --arg watcher_burst "${DEPLOYMENT_RESULTS_WATCHER_KUBE_API_BURST:-}" \
        --arg watcher_threads "${DEPLOYMENT_RESULTS_WATCHER_THREADINESS:-}" \
        --arg api_replicas "${DEPLOYMENT_RESULTS_API_HA_REPLICAS:-0}" \
        --arg api_qps "${DEPLOYMENT_RESULTS_API_KUBE_API_QPS:-}" \
        --arg api_burst "${DEPLOYMENT_RESULTS_API_KUBE_API_BURST:-}" \
        --arg api_auth_disable "${DEPLOYMENT_RESULTS_API_AUTH_DISABLE:-}" \
        --arg api_auth_cache_enabled "${DEPLOYMENT_RESULTS_API_AUTH_CACHE_ENABLED:-}" \
        --arg resolver_cache_mode "${DEPLOYMENT_RESOLVERS_CACHE_MODE:-}" \
        --arg ocp_version "${OCP_VERSION:-$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null | cut -d. -f1,2)}" \
        'def number_or_null: if . == "" then null else tonumber end;
        def component_config($replicas; $type; $qps; $burst; $threads):
            ($replicas | tonumber) as $replica_count |
            {
                ha_config: {
                    ha_enabled: ($replica_count > 0),
                    ha_replicas: $replica_count,
                    controller_type: $type
                },
                qbt_config: {
                    qbt_enabled: ($qps != "" or $burst != "" or $threads != ""),
                    kube_api_qps: ($qps | number_or_null),
                    kube_api_burst: ($burst | number_or_null),
                    threads_per_controller: ($threads | number_or_null)
                }
            };
        .deployment += (
            if $install_results == "true" then
                {
                    watcher: component_config($watcher_replicas; $watcher_type; $watcher_qps; $watcher_burst; $watcher_threads),
                    # The API server is always a Deployment and has no
                    # threadiness setting, so drop the key rather than store null.
                    api: (component_config($api_replicas; "deployments"; $api_qps; $api_burst; "")
                          | del(.qbt_config.threads_per_controller)
                          | .auth_config = {
                                auth_enabled: ($api_auth_disable == "false"),
                                auth_cache_enabled: ($api_auth_cache_enabled == "true")
                            })
                } as $results |
                {
                    results_config: $results,
                    ha_config: {
                        ha_enabled: ($results.watcher.ha_config.ha_enabled or $results.api.ha_config.ha_enabled),
                        controller_type: $watcher_type
                    },
                    qbt_config: {
                        qbt_enabled: ($results.watcher.qbt_config.qbt_enabled or $results.api.qbt_config.qbt_enabled)
                    }
                }
            else
                component_config($ha_replicas; $controller_type; $qps; $burst; $threads)
            end + {
                resolver_cache_mode: (if $resolver_cache_mode == "" then null else $resolver_cache_mode end),
                ocp_version: (if $ocp_version == "" then null else $ocp_version end)
            }
        )' > "${output_file}.tmp" && mv "${output_file}.tmp" "$output_file"

    info "HA, QBT and Resolver configuration collected"
}

capture_scenario_name() {
    local output_file=$1

    info "Generating scenario descriptive name"

    local base_name
    if [[ "${TEST_SCENARIO:-}" == *signing* ]]; then
        base_name="Chains controller signing performance"
    elif [[ "${TEST_SCENARIO:-}" == *-resolver ]]; then
        base_name="Remote resolvers with rising concurrency"
    else
        base_name="Pipelines controller with rising concurrency"
    fi

    (cat "$output_file" 2>/dev/null || echo "{}") | jq \
        --arg base "$base_name" \
        --arg ha_replicas "${DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS:-${DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS:-${DEPLOYMENT_RESOLVERS_HA_REPLICAS:-0}}}" \
        --arg controller_type "${DEPLOYMENT_PIPELINES_CONTROLLER_TYPE:-deployments}" \
        --arg qps "${DEPLOYMENT_PIPELINES_KUBE_API_QPS:-${DEPLOYMENT_CHAINS_KUBE_API_QPS:-}}" \
        --arg burst "${DEPLOYMENT_PIPELINES_KUBE_API_BURST:-${DEPLOYMENT_CHAINS_KUBE_API_BURST:-}}" \
        --arg threads "${DEPLOYMENT_PIPELINES_THREADS_PER_CONTROLLER:-${DEPLOYMENT_CHAINS_THREADS_PER_CONTROLLER:-}}" \
        --arg resolver_cache_mode "${DEPLOYMENT_RESOLVERS_CACHE_MODE:-}" \
        '(.deployment.results_config != null) as $is_results |
        (if $is_results then "Tekton Results performance" else $base end) as $name |
        (if $is_results then
            [
                if .deployment.ha_config.ha_enabled then "HA" else empty end,
                if .deployment.qbt_config.qbt_enabled then "QBT" else empty end
            ]
        else
            [
                if ($ha_replicas | tonumber) > 0 then "HA=\($ha_replicas)" else empty end,
                if $controller_type == "statefulsets" then "statefulsets" else empty end,
                if ($qps != "" or $burst != "" or $threads != "") then "QBT" else empty end,
                if $resolver_cache_mode != "" then "cache=\($resolver_cache_mode)" else empty end
            ]
        end) as $settings |
        .metadata.scenario_name = (
            if ($settings | length) > 0 then "\($name) with \($settings | join(" ")) setup" else $name end
        )' > "${output_file}.tmp" && mv "${output_file}.tmp" "$output_file" &&
        info "Scenario name: $(jq -r '.metadata.scenario_name' "$output_file")"
}

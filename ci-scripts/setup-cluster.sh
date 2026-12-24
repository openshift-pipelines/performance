#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

source "$(dirname "$0")/lib.sh"

DEPLOYMENT_PIPELINES_CONTROLLER_TYPE="${DEPLOYMENT_PIPELINES_CONTROLLER_TYPE:-deployments}" # Types available: deployments / statefulSets 
DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES="${DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES:-1/2Gi/1/2Gi}"   # In form of "requests.cpu/requests.memory/limits.cpu/limits.memory", use "///" to skip this
NIGHTLY_BUILD="${NIGHTLY_BUILD:-false}"
CUSTOM_BUILD="${CUSTOM_BUILD:-false}"
CUSTOM_BUILD_TAG="${CUSTOM_BUILD_TAG:-}"
pipelines_controller_resources_requests_cpu="$( echo "$DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES" | cut -d "/" -f 1 )"
pipelines_controller_resources_requests_memory="$( echo "$DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES" | cut -d "/" -f 2 )"
pipelines_controller_resources_limits_cpu="$( echo "$DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES" | cut -d "/" -f 3 )"
pipelines_controller_resources_limits_memory="$( echo "$DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES" | cut -d "/" -f 4 )"

# Tekton Results parameters
INSTALL_RESULTS="${INSTALL_RESULTS:-false}"
STORE_LOGS_IN_S3="${STORE_LOGS_IN_S3:-false}"
DEPLOYMENT_TYPE_RESULTS="${DEPLOYMENT_TYPE_RESULTS:-downstream}"
DEPLOYMENT_RESULTS_UPSTREAM_VERSION="${DEPLOYMENT_RESULTS_UPSTREAM_VERSION:-latest}"
DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE="${DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE:-deployments}" # deployments / statefulSets

# Loki stack configuration: https://access.redhat.com/solutions/7006859
LOKI_STACK_SIZE="1x.demo" # Other options: 1x.demo, 1x.small, 1x.extra-small

# Locust setup config - using official Locust operator
RUN_LOCUST="${RUN_LOCUST:-false}"
LOCUST_NAMESPACE=locust-operator
LOCUST_OPERATOR_REPO=locust-operator
LOCUST_OPERATOR=locust-operator
LOCUST_OPERATOR_VERSION=0.1.6

DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS="${DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS:-}"
if [ -n "$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS" ]; then
    pipelines_controller_ha_buckets=$(( DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS * 2 ))
    pipelines_controller_ha_buckets=$(( pipelines_controller_ha_buckets > 10 ? 10 : pipelines_controller_ha_buckets ))
fi

DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS="${DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS:-}"
if [ -n "$DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS" ]; then
    chains_controller_ha_buckets=$(( DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS * 2 ))
    chains_controller_ha_buckets=$(( chains_controller_ha_buckets > 10 ? 10 : chains_controller_ha_buckets ))
fi

DEPLOYMENT_RESOLVERS_HA_REPLICAS="${DEPLOYMENT_RESOLVERS_HA_REPLICAS:-}"
if [ -n "$DEPLOYMENT_RESOLVERS_HA_REPLICAS" ]; then
    resolvers_ha_buckets=$(( DEPLOYMENT_RESOLVERS_HA_REPLICAS * 2 ))
    resolvers_ha_buckets=$(( resolvers_ha_buckets > 10 ? 10 : resolvers_ha_buckets ))
fi

DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS="${DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS:-}"
if [ -n "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" ]; then
    if ! [[ "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" =~ ^[1-9][0-9]*$ ]]; then
        fatal "DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS must be positive integer (got: $DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS)"
    fi
    # Knative leader election caps buckets at 10 (MaxBuckets), enforced by the
    # operator admission webhook. In statefulSets ordinal mode buckets must equal
    # replicas, so replicas cannot exceed 10 there. In deployments mode extra
    # replicas beyond the bucket count are simply idle standbys, so it is allowed.
    if [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" == "statefulSets" ] && [ "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" -gt 10 ]; then
        fatal "DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS cannot exceed 10 in statefulSets mode (buckets must equal replicas, max buckets is 10); got: $DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS"
    fi
    results_watcher_ha_buckets=$(( DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS * 2 ))
    results_watcher_ha_buckets=$(( results_watcher_ha_buckets > 10 ? 10 : results_watcher_ha_buckets ))
fi

# Values: always | never | auto. Empty = operator default.
# Currently applied to cluster-resolver-config only.
DEPLOYMENT_RESOLVERS_CACHE_MODE="${DEPLOYMENT_RESOLVERS_CACHE_MODE:-}"

pipelines_kube_api_qps="${DEPLOYMENT_PIPELINES_KUBE_API_QPS:-}"
pipelines_kube_api_burst="${DEPLOYMENT_PIPELINES_KUBE_API_BURST:-}"
pipelines_threads_per_controller="${DEPLOYMENT_PIPELINES_THREADS_PER_CONTROLLER:-}"

# imagePullBackOff timeout: temporary mitigation for the HA+QBT PipelineRun
# image-pull failure regression (see reg_analysis/root_cause_analysis_ha_qbt_success_rate.md).
# Tekton's default is 0 (fail-fast): the v1.23 TaskRunImagePullFailed feature kills
# TaskRuns on the first transient CRI-O "pull QPS exceeded" signal instead of letting
# Kubernetes retry. Only HA+QBT hits this, because 10 replicas x many threads drain the
# workqueue and create pods in bursts that exceed CRI-O's image pull QPS. Setting a
# non-zero timeout lets the transient error self-heal, restoring v1.23 to v1.22 parity.
# Auto-set to 60s only when HA and QBT are both enabled; all other configs keep the
# default fail-fast behaviour. Override (or disable with "0") via the env var.
# Remove once the upstream tektoncd/pipeline fix (transient-error classification) ships.
pipelines_imagepullbackoff_timeout="${DEPLOYMENT_PIPELINES_IMAGEPULLBACKOFF_TIMEOUT:-}"
if [ -z "$pipelines_imagepullbackoff_timeout" ] && \
   [ -n "$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS" ] && \
   { [ -n "$pipelines_kube_api_qps" ] || [ -n "$pipelines_kube_api_burst" ] || [ -n "$pipelines_threads_per_controller" ]; }; then
    pipelines_imagepullbackoff_timeout="60s"
fi

chains_kube_api_qps="${DEPLOYMENT_CHAINS_KUBE_API_QPS:-}"
chains_kube_api_burst="${DEPLOYMENT_CHAINS_KUBE_API_BURST:-}"
chains_threads_per_controller="${DEPLOYMENT_CHAINS_THREADS_PER_CONTROLLER:-}"

# Results Watcher performance tuning parameters
results_watcher_kube_api_qps="${DEPLOYMENT_RESULTS_WATCHER_KUBE_API_QPS:-}"
results_watcher_kube_api_burst="${DEPLOYMENT_RESULTS_WATCHER_KUBE_API_BURST:-}"
results_watcher_threadiness="${DEPLOYMENT_RESULTS_WATCHER_THREADINESS:-}"
results_watcher_disable_storing_incomplete_runs="${DEPLOYMENT_RESULTS_WATCHER_DISABLE_STORING_INCOMPLETE_RUNS:-}"

case "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" in
    deployments) results_watcher_other_controller_type="statefulSets" ;;
    statefulSets) results_watcher_other_controller_type="deployments" ;;
    *) fatal "DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE must be deployments or statefulSets (got: $DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE)" ;;
esac

# Empty means the Results API keeps its product default (QPS 5, burst 10, replicas 1).
results_api_kube_api_qps="${DEPLOYMENT_RESULTS_API_KUBE_API_QPS:-}"
results_api_kube_api_burst="${DEPLOYMENT_RESULTS_API_KUBE_API_BURST:-}"
results_api_ha_replicas="${DEPLOYMENT_RESULTS_API_HA_REPLICAS:-}"
# Empty preserves the existing downstream auth-disabled setup and upstream defaults.
results_api_auth_disable="${DEPLOYMENT_RESULTS_API_AUTH_DISABLE:-}"
case "$results_api_auth_disable" in
    ""|true|false) ;;
    *) fatal "DEPLOYMENT_RESULTS_API_AUTH_DISABLE must be true or false" ;;
esac
# Empty preserves the product default (AUTH_CACHE_ENABLED=false, i.e. no caching).
# Only meaningful alongside auth; harmless but pointless when auth is disabled.
results_api_auth_cache_enabled="${DEPLOYMENT_RESULTS_API_AUTH_CACHE_ENABLED:-}"
case "$results_api_auth_cache_enabled" in
    ""|true|false) ;;
    *) fatal "DEPLOYMENT_RESULTS_API_AUTH_CACHE_ENABLED must be true or false" ;;
esac
if [ "$INSTALL_RESULTS" == "true" ] && [ -n "${DEPLOYMENT_RESULTS_API_DISABLE_STORING_INCOMPLETE_RUNS:-}" ]; then
    fatal "DEPLOYMENT_RESULTS_API_DISABLE_STORING_INCOMPLETE_RUNS is a watcher setting; use DEPLOYMENT_RESULTS_WATCHER_DISABLE_STORING_INCOMPLETE_RUNS"
fi
if [ -n "$results_api_kube_api_qps" ] && ! [[ "$results_api_kube_api_qps" =~ ^[1-9][0-9]*$ ]]; then
    fatal "DEPLOYMENT_RESULTS_API_KUBE_API_QPS must be a positive integer (got: $results_api_kube_api_qps)"
fi
if [ -n "$results_api_kube_api_burst" ] && ! [[ "$results_api_kube_api_burst" =~ ^[1-9][0-9]*$ ]]; then
    fatal "DEPLOYMENT_RESULTS_API_KUBE_API_BURST must be a positive integer (got: $results_api_kube_api_burst)"
fi
if [ -n "$results_api_ha_replicas" ] && ! [[ "$results_api_ha_replicas" =~ ^[1-9][0-9]*$ ]]; then
    fatal "DEPLOYMENT_RESULTS_API_HA_REPLICAS must be a positive integer (got: $results_api_ha_replicas)"
fi

OCP_VERSION="${OCP_VERSION:-$(oc get clusterversion version -o jsonpath='{.status.desired.version}'|cut -d. -f1,2)}"

# Configure deployment version based on build type
if ${NIGHTLY_BUILD}; then
    info "Deploy pipelines nightly build"
    export DEPLOYMENT_VERSION="nightly"
elif ${CUSTOM_BUILD}; then
    if [ -z "${CUSTOM_BUILD_TAG}" ]; then
        fatal "CUSTOM_BUILD_TAG must be set when CUSTOM_BUILD=true (e.g., export CUSTOM_BUILD_TAG=\"1.20\")"
    fi
    info "Deploy pipelines custom build with tag: ${CUSTOM_BUILD_TAG}"
    export DEPLOYMENT_VERSION="custom"
else
    # For non-nightly and non-custom builds, DEPLOYMENT_VERSION is mandatory
    if [ -z "${DEPLOYMENT_VERSION:-}" ]; then
        fatal "DEPLOYMENT_VERSION must be set for regular operator builds (e.g., export DEPLOYMENT_VERSION=\"1.17\")"
    fi
fi

info "Deploy pipelines $DEPLOYMENT_TYPE/$DEPLOYMENT_VERSION"
if [ "$DEPLOYMENT_TYPE" == "downstream" ]; then

    desired_csv=""

    if [ "$DEPLOYMENT_VERSION" == "nightly" ] || [ "$DEPLOYMENT_VERSION" == "custom" ] || version_gte "$DEPLOYMENT_VERSION" "5"; then
        # Set the image tag based on build type
        if [ "$DEPLOYMENT_VERSION" == "nightly" ]; then
            IMAGE_TAG="next"
            CATALOG_NAME="custom-osp-nightly"
            DISPLAY_NAME="Custom OSP Nightly"
            info "Deploy CatalogSource and Subscription for downstream nightly build"
        elif [ "$DEPLOYMENT_VERSION" == "custom" ]; then
            IMAGE_TAG="${CUSTOM_BUILD_TAG}"
            CATALOG_NAME="custom-osp-build"
            DISPLAY_NAME="Custom OSP Build"
            info "Deploy CatalogSource and Subscription for downstream custom build with tag: ${CUSTOM_BUILD_TAG}"
        else
            IMAGE_TAG="next"
            CATALOG_NAME="custom-osp-nightly"
            DISPLAY_NAME="Custom OSP Nightly"
            info "Deploy CatalogSource and Subscription for downstream nightly build"
        fi

        cat <<EOF | oc apply -f-
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: "${CATALOG_NAME}"
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: quay.io/openshift-pipeline/pipelines-index-${OCP_VERSION}:${IMAGE_TAG}
  displayName: "${DISPLAY_NAME}"
  publisher: Red Hat Local
  updateStrategy:
    registryPoll:
      interval: 30m
EOF

        cat <<EOF | oc apply -f-
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-pipelines-operator
  namespace: openshift-operators
spec:
  channel: latest
  name: openshift-pipelines-operator-rh
  source: "${CATALOG_NAME}"
  sourceNamespace: openshift-marketplace
EOF
    else

        if ! printf '%s' "$DEPLOYMENT_VERSION" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
            fatal "DEPLOYMENT_VERSION must be like 1.22 or 1.22.3, got: ${DEPLOYMENT_VERSION}"
        fi
        operator_channel="pipelines-$(printf '%s' "$DEPLOYMENT_VERSION" | cut -d. -f1,2)"
        csv_pin=""
        case "$DEPLOYMENT_VERSION" in
            *.*.*) csv_pin="openshift-pipelines-operator-rh.v${DEPLOYMENT_VERSION}" ;;
            1.11) csv_pin="openshift-pipelines-operator-rh.v1.11.1" ;;
            1.14) csv_pin="openshift-pipelines-operator-rh.v1.14.3" ;;
        esac

        info "Resolve CSV for channel ${operator_channel}${csv_pin:+ (pin $csv_pin)}"
        deadline=$(( $(date --utc +%s) + 120 ))
        while true; do
            desired_csv=$(kubectl get packagemanifests -n openshift-marketplace -o json | jq -r \
                --arg channel "$operator_channel" \
                --arg pin "$csv_pin" '
                [.items[]
                  | select(.metadata.name == "openshift-pipelines-operator-rh")
                  | select(.status.catalogSource == "redhat-operators")
                  | .status.channels[]?
                  | select(.name == $channel)
                ] | first
                | if . == null then empty
                  else
                    ([.currentCSV] + [.entries[]?.name] | unique) as $csvs
                    | if $pin == "" then
                        (.currentCSV // empty)
                      elif ($csvs | index($pin)) != null then
                        $pin
                      else
                        "missing " + ($csvs | join(", "))
                      end
                  end
            ' || true)
            case "$desired_csv" in
                missing\ *)
                    fatal "CSV $csv_pin is not in ${operator_channel}. Available:${desired_csv#missing}"
                    ;;
            esac
            if [ -n "$desired_csv" ] && [ "$desired_csv" != "null" ]; then
                break
            fi
            if [[ $(date --utc +%s) -ge $deadline ]]; then
                fatal "Could not resolve channel ${operator_channel} from redhat-operators"
            fi
            debug "Channel ${operator_channel} not in catalog yet, retrying"
            sleep 3
        done
        info "Using CSV $desired_csv on ${operator_channel}"

        cat <<EOF | kubectl apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  labels:
    operators.coreos.com/openshift-pipelines-operator-rh.openshift-operators: ""
  name: openshift-pipelines-operator-rh
  namespace: openshift-operators
spec:
  channel: ${operator_channel}
  installPlanApproval: Manual
  name: openshift-pipelines-operator-rh
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  startingCSV: ${desired_csv}
EOF
    fi

    if [ -n "$desired_csv" ]; then
        installed_csv=$(kubectl -n openshift-operators get subscription openshift-pipelines-operator-rh -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
        if [ -n "$installed_csv" ] && [ "$installed_csv" != "$desired_csv" ]; then
            if version_gte "${installed_csv#openshift-pipelines-operator-rh.v}" "${desired_csv#openshift-pipelines-operator-rh.v}"; then
                fatal "Already installed $installed_csv; cannot move to $desired_csv (OLM does not downgrade)"
            fi
        fi

        info "Wait until $desired_csv is installed"
        deadline=$(( $(date --utc +%s) + 600 ))
        csv_phase=""
        while true; do
            csv_phase=$(kubectl -n openshift-operators get csv "$desired_csv" -o jsonpath='{.status.phase}' 2>/dev/null || true)
            if [ "$csv_phase" == "Succeeded" ]; then
                break
            fi
            # Approve only a plan whose CSV list is exactly the requested version.
            install_plan=$(kubectl -n openshift-operators get installplan -o json 2>/dev/null | jq -r --arg csv "$desired_csv" '
                [.items[]
                  | select(.spec.approved != true)
                  | select((.spec.clusterServiceVersionNames // []) == [$csv])
                  | .metadata.name
                ] | first // empty
            ' || true)
            if [ -n "$install_plan" ]; then
                info "Approving InstallPlan $install_plan"
                kubectl -n openshift-operators patch installplan "$install_plan" --type merge -p '{"spec":{"approved":true}}'
            elif [[ $(date --utc +%s) -ge $deadline ]]; then
                pending=$(kubectl -n openshift-operators get installplan -o json | jq -r '
                    .items[] | select(.spec.approved != true) |
                    "\(.metadata.name) csvs=\(.spec.clusterServiceVersionNames)"
                ')
                fatal "Timed out waiting for $desired_csv (phase=${csv_phase:-missing}). Pending InstallPlans: ${pending}"
            fi
            sleep 3
        done
        installed_csv=$(kubectl -n openshift-operators get subscription openshift-pipelines-operator-rh -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
        if [ -n "$installed_csv" ] && [ "$installed_csv" != "$desired_csv" ]; then
            fatal "Requested $desired_csv but Subscription installedCSV is $installed_csv"
        fi
    else
        info "Wait for installplan to appear"
        wait_for_entity_by_selector 300 openshift-operators InstallPlan operators.coreos.com/openshift-pipelines-operator-rh.openshift-operators=
        install_plan=$(kubectl -n openshift-operators get installplan -l operators.coreos.com/openshift-pipelines-operator-rh.openshift-operators= -o name)
        kubectl -n openshift-operators patch -p '{"spec":{"approved":true}}' --type merge "$install_plan"
    fi

    if [ "$DEPLOYMENT_VERSION" == "1.11" ]; then
        warning "Configure resources for tekton-pipelines-controller is supported since 1.12"
    else
        info "Configure resources for tekton-pipelines-controller: $DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES"
        resources_json="{}"
        if [ -n "$pipelines_controller_resources_requests_cpu" ]; then
            resources_json=$(echo "$resources_json" | jq -c ".requests.cpu=\"$pipelines_controller_resources_requests_cpu\"")
        fi
        if [ -n "$pipelines_controller_resources_requests_memory" ]; then
            resources_json=$(echo "$resources_json" | jq -c ".requests.memory=\"$pipelines_controller_resources_requests_memory\"")
        fi
        if [ -n "$pipelines_controller_resources_limits_cpu" ]; then
            resources_json=$(echo "$resources_json" | jq -c ".limits.cpu=\"$pipelines_controller_resources_limits_cpu\"")
        fi
        if [ -n "$pipelines_controller_resources_limits_memory" ]; then
            resources_json=$(echo "$resources_json" | jq -c ".limits.memory=\"$pipelines_controller_resources_limits_memory\"")
        fi
        wait_for_entity_by_selector 300 "" TektonConfig openshift-pipelines.tekton.dev/sa-created=true
        
        if [ "$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE" == "statefulSets" ]; then
          kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"performance":{"statefulset-ordinals":true,"buckets":1,"replicas":1}}}}'
        fi

        kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"options":{"'"$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE"'":{"tekton-pipelines-controller":{"spec":{"template":{"spec":{"containers":[{"name":"tekton-pipelines-controller","resources":'"$resources_json"'}]}}}}}}}}}'

        # Disable Results as its enabled by default in 1.18+ release
        if [ "$DEPLOYMENT_VERSION" == "nightly" ] || [ "$DEPLOYMENT_VERSION" == "custom" ] || version_gte "$DEPLOYMENT_VERSION" "1.18"; then
            info "Disabling Tekton Results"
            kubectl patch TektonConfig/config --type merge --patch '{"spec":{"result":{"disabled":true}}}'
        fi

        info "Configure Pipelines HA: ${DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS:-no}"
        if [ -n "$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS" ]; then
            # Wait for TektonConfig to exist
            wait_for_entity_by_selector 300 "" TektonConfig openshift-pipelines.tekton.dev/sa-created=true

            # Patch TektonConfig with replicas and buckets
            if [ "$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE" == "deployments" ]; then
                kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"performance":{"disable-ha":false,"buckets":'"$pipelines_controller_ha_buckets"'}}}}'

            elif [ "$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE" == "statefulSets" ]; then
                # bucket and replicas should match while using statefulSets
                # https://github.com/tektoncd/operator/commit/efd8c40d9eea49c34db056fc879227727ac0da78#diff-de4b17aab821a4c35f6fe299fb87c2532cb7858590e6b514c4b6ab79b26148abR124
                kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"performance":{"replicas":'"$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS"',"buckets":'"$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS"'}}}}'
            fi

            kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"options":{"'"$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE"'":{"tekton-pipelines-controller":{"spec":{"replicas":'"$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS"'}}}}}}}'

            # Wait for pods to come up
            wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-controller "$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS"
            
            if [ "$DEPLOYMENT_PIPELINES_CONTROLLER_TYPE" == "deployments" ]; then
              # Delete leases
              kubectl get leases -n openshift-pipelines -o name | awk '/tekton-pipelines-controller/' | xargs -r kubectl delete -n openshift-pipelines
              # Wait for pods to come up
              wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-controller "$DEPLOYMENT_PIPELINES_CONTROLLER_HA_REPLICAS"
              # Check if all replicas were assigned some buckets
              for p in $( kubectl -n openshift-pipelines get pods -l app=tekton-pipelines-controller -o name ); do
                  info "Checking if $p successfully acquired leases - not failing if empty as a workaround"
                  kubectl -n openshift-pipelines logs --prefix "$p" | grep 'successfully acquired lease' || true
              done
            fi
        fi

        info "Configure Chains HA: ${DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS:-no}"
        if [ -n "$DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS" ]; then
            # Wait for TektonConfig to exist
            wait_for_entity_by_selector 300 "" TektonConfig openshift-pipelines.tekton.dev/sa-created=true
            # Patch TektonConfig with replicas and buckets for ha
            kubectl patch TektonConfig/config --type merge --patch '{"spec":{"chain":{"options":{"deployments":{"tekton-chains-controller":{"spec":{"replicas":'"$DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS"'}}},"configMaps":{"tekton-chains-config-leader-election":{"data":{"buckets":"'"$chains_controller_ha_buckets"'"}}}}}}}'
            # Wait for pods to come up
            sleep 60
            wait_for_ready_pods 300 openshift-pipelines app=tekton-chains-controller "$DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS"
            # Delete leases
            kubectl get leases -n openshift-pipelines -o name | awk '/tektoncd.chains/' | xargs -r kubectl delete -n openshift-pipelines
            # Wait for pods to come up
            sleep 60
            wait_for_ready_pods 300 openshift-pipelines app=tekton-chains-controller "$DEPLOYMENT_CHAINS_CONTROLLER_HA_REPLICAS"
            # Check if all replicas were assigned some buckets
            for p in $( kubectl -n openshift-pipelines get pods -l app=tekton-chains-controller -o name ); do
                info "Checking if $p successfully acquired leases - not failing if empty as a workaround"
                kubectl -n openshift-pipelines logs --prefix "$p" | grep 'successfully acquired lease' || true
            done
        fi

        info "Configure Resolvers HA: ${DEPLOYMENT_RESOLVERS_HA_REPLICAS:-no}"
        if [ -n "$DEPLOYMENT_RESOLVERS_HA_REPLICAS" ]; then
            wait_for_entity_by_selector 300 "" TektonConfig openshift-pipelines.tekton.dev/sa-created=true
            kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"options":{"deployments":{"tekton-pipelines-remote-resolvers":{"spec":{"replicas":'"$DEPLOYMENT_RESOLVERS_HA_REPLICAS"'}}},"configMaps":{"config-leader-election-resolvers":{"data":{"buckets":"'"$resolvers_ha_buckets"'"}}}}}}}'
            sleep 30
            wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-resolvers "$DEPLOYMENT_RESOLVERS_HA_REPLICAS"
            kubectl get leases -n openshift-pipelines -o name | awk '/tekton-pipelines-resolvers/' | xargs -r kubectl delete -n openshift-pipelines
            sleep 30
            wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-resolvers "$DEPLOYMENT_RESOLVERS_HA_REPLICAS"
            for p in $( kubectl -n openshift-pipelines get pods -l app=tekton-pipelines-resolvers -o name ); do
                info "Checking if $p successfully acquired leases - not failing if empty as a workaround"
                kubectl -n openshift-pipelines logs --prefix "$p" | grep 'successfully acquired lease' || true
            done
        fi

        info "Configure resolvers cache mode: ${DEPLOYMENT_RESOLVERS_CACHE_MODE:-default}"
        if [ -n "$DEPLOYMENT_RESOLVERS_CACHE_MODE" ]; then
            case "$DEPLOYMENT_RESOLVERS_CACHE_MODE" in
                always|never|auto) ;;
                *) fatal "DEPLOYMENT_RESOLVERS_CACHE_MODE must be always, never, or auto (got: $DEPLOYMENT_RESOLVERS_CACHE_MODE)" ;;
            esac
            wait_for_entity_by_selector 300 "" TektonConfig openshift-pipelines.tekton.dev/sa-created=true
            kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"cluster-resolver-config":{"default-cache-mode":"'"$DEPLOYMENT_RESOLVERS_CACHE_MODE"'"}}}}'
            info "cluster-resolver-config default-cache-mode set to '$DEPLOYMENT_RESOLVERS_CACHE_MODE'"
        fi
    fi

    info "Wait for deployment to finish"
    wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-controller
    wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-webhook

    info "Setup monitoring for tekton-pipelines-remote-resolvers"
    # The operator doesn't ship a ServiceMonitor for the resolvers deployment (unlike every
    # other Tekton component), even though its Service already exposes a http-metrics port.
    # Without this, resolver reconcile/queue duration histograms never reach Prometheus/Thanos.
    wait_for_ready_pods 300 openshift-pipelines app=tekton-pipelines-resolvers
    cat <<EOF | kubectl -n openshift-pipelines apply -f -
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  labels:
    app: tekton-pipelines-resolvers
  annotations:
    networkoperator.openshift.io/ignore-errors: ""
  name: tekton-pipelines-remote-resolvers-monitor
  namespace: openshift-pipelines
spec:
  endpoints:
    - interval: 10s
      port: http-metrics
  jobLabel: app
  namespaceSelector:
    matchNames:
      - openshift-pipelines
  selector:
    matchLabels:
      app.kubernetes.io/component: resolvers
      app.kubernetes.io/part-of: tekton-pipelines
EOF

    info "Enable Pipeline performance options"
    pipelines_perf_options=""
    if [ -n "$pipelines_kube_api_qps" ]; then
        pipelines_perf_options+="\"kube-api-qps\":$pipelines_kube_api_qps,"
    fi
    if [ -n "$pipelines_kube_api_burst" ]; then
        pipelines_perf_options+="\"kube-api-burst\":$pipelines_kube_api_burst,"
    fi
    if [ -n "$pipelines_threads_per_controller" ]; then
        pipelines_perf_options+="\"threads-per-controller\":$pipelines_threads_per_controller,"
    fi

    if [[ -n "$pipelines_perf_options" ]]; then
        pipelines_perf_options="${pipelines_perf_options%,}"
        kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"performance":{'"$pipelines_perf_options"'}}}}'
    fi

    info "Configure imagePullBackOff timeout: ${pipelines_imagepullbackoff_timeout:-default (fail-fast)}"
    if [ -n "$pipelines_imagepullbackoff_timeout" ]; then
        # Sets config-defaults' default-imagepullbackoff-timeout so the controller waits
        # (and lets Kubernetes retry) before TaskRunImagePullFailed terminates a TaskRun.
        kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pipeline":{"options":{"configMaps":{"config-defaults":{"data":{"default-imagepullbackoff-timeout":"'"$pipelines_imagepullbackoff_timeout"'"}}}}}}}'
    fi

    info "Enable Chains performance options"
    chains_perf_options=""
    if [ -n "$chains_kube_api_qps" ]; then
        chains_perf_options+="\"--kube-api-qps=$chains_kube_api_qps\","
    fi
    if [ -n "$chains_kube_api_burst" ]; then
        chains_perf_options+="\"--kube-api-burst=$chains_kube_api_burst\","
    fi
    if [ -n "$chains_threads_per_controller" ]; then
        chains_perf_options+="\"--threads-per-controller=$chains_threads_per_controller\","
    fi
    if [[ -n "$chains_perf_options" ]]; then
        chains_perf_options="${chains_perf_options%,}"
        kubectl patch TektonConfig/config --type merge --patch '{"spec":{"chain":{"options":{"deployments":{"tekton-chains-controller":{"spec":{"template":{"spec":{"containers":[{"name":"tekton-chains-controller","args":['"$chains_perf_options"']}]}}}}}}}}}'
    fi

    info "Disable Chains"
    kubectl patch TektonConfig/config --type merge --patch '{"spec":{"chain":{"disabled":true}}}'

    info "Disable pruner"
    kubectl patch TektonConfig/config --type merge --patch '{"spec":{"pruner":{"disabled":true}}}'

    info "Deployment finished"
    kubectl -n openshift-pipelines get pods

elif [ "$DEPLOYMENT_TYPE" == "upstream" ]; then

    info "Prepare project"
    kubectl create namespace tekton-pipelines

    info "Setup policy"
    oc adm policy add-scc-to-user anyuid -z tekton-pipelines-controller
    oc adm policy add-scc-to-user anyuid -z tekton-pipelines-webhook

    info "Deploy yaml"
    if [ "$DEPLOYMENT_VERSION" == "stable" ]; then
        curl https://storage.googleapis.com/tekton-releases/pipeline/latest/release.notags.yaml \
            | yq 'del(.spec.template.spec.containers[].securityContext.runAsUser, .spec.template.spec.containers[].securityContext.runAsGroup)' \
            | kubectl apply --validate=warn -f - || true
    elif [ "$DEPLOYMENT_VERSION" == "nightly" ]; then
        curl https://storage.googleapis.com/tekton-releases-nightly/pipeline/latest/release.notags.yaml \
            | yq 'del(.spec.template.spec.containers[].securityContext.runAsUser, .spec.template.spec.containers[].securityContext.runAsGroup)' \
            | kubectl apply --validate=warn -f - || true
    elif [ "$DEPLOYMENT_VERSION" == "custom" ]; then
        warning "Custom build deployment not supported for upstream deployment type. Falling back to nightly."
        curl https://storage.googleapis.com/tekton-releases-nightly/pipeline/latest/release.notags.yaml \
            | yq 'del(.spec.template.spec.containers[].securityContext.runAsUser, .spec.template.spec.containers[].securityContext.runAsGroup)' \
            | kubectl apply --validate=warn -f - || true
    else
        fatal "Unknown deployment version '$DEPLOYMENT_VERSION'"
    fi

    info "Enabling user workload monitoring"
    rm -f config.yaml
    oc -n openshift-monitoring extract configmap/cluster-monitoring-config --to=. --keys=config.yaml
    sed -i '/^enableUserWorkload:/d' config.yaml
    echo -e "\nenableUserWorkload: true" >> config.yaml
    cat config.yaml
    oc -n openshift-monitoring set data configmap/cluster-monitoring-config --from-file=config.yaml
    wait_for_entity_by_selector 300 openshift-user-workload-monitoring StatefulSet operator.prometheus.io/name=user-workload
    kubectl -n openshift-user-workload-monitoring rollout status --watch --timeout=600s StatefulSet/prometheus-user-workload
    kubectl -n openshift-user-workload-monitoring wait --for=condition=ready pod -l app.kubernetes.io/component=prometheus
    kubectl -n openshift-user-workload-monitoring get pod

    info "Setup monitoring"
    cat <<EOF | kubectl -n tekton-pipelines apply -f -
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  labels:
    app: controller
  annotations:
    networkoperator.openshift.io/ignore-errors: ""
  name: openshift-pipelines-monitor
  namespace: tekton-pipelines
spec:
  endpoints:
    - interval: 10s
      port: http-metrics
      honorLabels: true
  jobLabel: app
  namespaceSelector:
    matchNames:
      - openshift-pipelines
  selector:
    matchLabels:
      app: tekton-pipelines-controller
EOF
    # TODO: (upstream setup) Support statefulSets based deployment of pipelines-controller using DEPLOYMENT_PIPELINES_CONTROLLER_TYPE
    info "Configure resources for tekton-pipelines-controller: $DEPLOYMENT_PIPELINES_CONTROLLER_RESOURCES"
    wait_for_entity_by_selector 300 tekton-pipelines pod app=tekton-pipelines-controller
    pipelines_controller_resources_requests_cpu="${pipelines_controller_resources_requests_cpu:-0}"
    pipelines_controller_resources_requests_memory="${pipelines_controller_resources_requests_memory:-0}"
    pipelines_controller_resources_limits_cpu="${pipelines_controller_resources_limits_cpu:-0}"
    pipelines_controller_resources_limits_memory="${pipelines_controller_resources_limits_memory:-0}"
    kubectl -n tekton-pipelines set resources deployment/tekton-pipelines-controller \
        --requests "cpu=$pipelines_controller_resources_requests_cpu,memory=$pipelines_controller_resources_requests_memory" \
        --limits "cpu=$pipelines_controller_resources_limits_cpu,memory=$pipelines_controller_resources_limits_memory" \
        -c tekton-pipelines-controller

    info "Wait for deployment to finish"
    wait_for_entity_by_selector 300 tekton-pipelines pod app=tekton-pipelines-webhook
    kubectl -n tekton-pipelines wait --for=condition=ready --timeout=300s pod -l app=tekton-pipelines-webhook
    kubectl -n tekton-pipelines wait --for=condition=ready --timeout=300s pod -l app=tekton-pipelines-controller

    info "Deployment finished"
    kubectl -n tekton-pipelines get pods

else

    fatal "Unknown deployment type '$DEPLOYMENT_TYPE'"

fi

# Install Tekton results from downstream/upstream
if [ "$INSTALL_RESULTS" == "true" ]; then
    results_api_loki_labels=""

    # Store temp artifacts for the setup
    TEMP_DIR_PATH=$(mktemp -d)

    if [ "$DEPLOYMENT_TYPE_RESULTS" == "downstream" ]; then
        # Read More on Installation: https://docs.openshift.com/pipelines/1.15/records/using-tekton-results-for-openshift-pipelines-observability.html
        TEKTON_RESULTS_NS="openshift-pipelines"
        export TEKTON_RESULTS_FQDN="tekton-results-api-service.$TEKTON_RESULTS_NS.svc.cluster.local"

        info "Configure resources for tekton-results ($DEPLOYMENT_TYPE_RESULTS)"

        # Setup creds for DB
        kubectl get ns $TEKTON_RESULTS_NS || kubectl create ns $TEKTON_RESULTS_NS

        kubectl get secret tekton-results-postgres -n "$TEKTON_RESULTS_NS" >/dev/null 2>&1 || kubectl create secret generic tekton-results-postgres -n "$TEKTON_RESULTS_NS" \
            --from-literal=POSTGRES_USER=result --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 20)"

        if [ "$DEPLOYMENT_VERSION" == "1.15" ]; then

          # Setup SSL certs for Results API
          openssl req -x509 \
                -newkey rsa:4096 \
                -keyout "$TEMP_DIR_PATH/key.pem" \
                -out "$TEMP_DIR_PATH/cert.pem" \
                -days 365 \
                -nodes \
                -subj "/CN=$TEKTON_RESULTS_FQDN" \
                -config <(envsubst < config/openssl.cnf)

          kubectl get secret tekton-results-tls -n $TEKTON_RESULTS_NS || kubectl create secret tls -n $TEKTON_RESULTS_NS tekton-results-tls \
                --cert="$TEMP_DIR_PATH/cert.pem" \
                --key="$TEMP_DIR_PATH/key.pem"

          if [ "$STORE_LOGS_IN_S3" == "true" ]; then
            CONDITIONAL_FIELDS="
    logs_type: S3
    secret_name: s3-credentials"
            echo "STORE_LOGS_IN_S3 is set to true. Creating S3 credentials secret."

            oc create secret generic s3-credentials -n $TEKTON_RESULTS_NS \
  --from-literal=S3_BUCKET_NAME="${AWS_BUCKET_NAME}" \
  --from-literal=S3_ENDPOINT="${AWS_ENDPOINT}" \
  --from-literal=S3_HOSTNAME_IMMUTABLE="false" \
  --from-literal=S3_REGION="${AWS_REGION}" \
  --from-literal=S3_ACCESS_KEY_ID="${AWS_ACCESS_ID}" \
  --from-literal=S3_SECRET_ACCESS_KEY="${AWS_SECRET_KEY}" \
  --from-literal=S3_MULTI_PART_SIZE="5242880"

          else
            CONDITIONAL_FIELDS="
    logging_pvc_name: tekton-logs
    logs_type: File"
          # Apply the PersistentVolumeClaim using kubectl
            cat <<EOF | kubectl apply -n $TEKTON_RESULTS_NS -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
    name: tekton-logs
spec:
    accessModes:
    - ReadWriteOnce
    resources:
      requests:
        storage: 4Gi
EOF
          fi

        cat <<EOF | oc apply -n $TEKTON_RESULTS_NS -f -
apiVersion: operator.tekton.dev/v1alpha1
kind: TektonResult
metadata:
    name: result
spec:
    targetNamespace: $TEKTON_RESULTS_NS
    logs_api: true
    log_level: debug
    db_port: 5432
    db_host: tekton-results-postgres-service.$TEKTON_RESULTS_NS.svc.cluster.local
$CONDITIONAL_FIELDS
    logs_path: /logs
    logs_buffer_size: 2097152
    auth_disable: ${results_api_auth_disable:-true}
    tls_hostname_override: tekton-results-api-service.$TEKTON_RESULTS_NS.svc.cluster.local
    db_enable_auto_migration: true
    server_port: 8080
    prometheus_port: 9090
EOF

      else
        LOKI_QUERIER_REPLICAS="${LOKI_QUERIER_REPLICAS:-1}"
        if ! [[ "$LOKI_QUERIER_REPLICAS" =~ ^[1-9][0-9]*$ ]]; then
            fatal "LOKI_QUERIER_REPLICAS must be a positive integer (got: $LOKI_QUERIER_REPLICAS)"
        fi

        # Scope log reads when independent Loki stacks share a bucket.
        results_loki_cluster_id=$(kubectl get clusterversion version -o jsonpath='{.spec.clusterID}')
        [ -n "$results_loki_cluster_id" ] || fatal "Cannot scope Results log queries: cluster ID is empty"
        results_api_loki_labels="log_type=application,openshift_cluster_id=$results_loki_cluster_id"

        # Create Namespace for installing openshift-logging
        cat <<EOF | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-logging
  annotations:
    openshift.io/node-selector: ""
  labels:
    openshift.io/cluster-logging: "true"
    openshift.io/cluster-monitoring: "true"
EOF

        if [ "$STORE_LOGS_IN_S3" == "true" ]; then
          info "Creating Loki S3 credentials secret"
          oc get secret logging-loki-s3 -n openshift-logging >/dev/null 2>&1 || oc -n openshift-logging create secret generic logging-loki-s3 \
  --from-literal=bucketnames="${AWS_BUCKET_NAME}" \
  --from-literal=endpoint="${AWS_ENDPOINT}" \
  --from-literal=region="${AWS_REGION}" \
  --from-literal=access_key_id="${AWS_ACCESS_ID}" \
  --from-literal=access_key_secret="${AWS_SECRET_KEY}"
        fi

        oc get ns openshift-operators-redhat >/dev/null 2>&1 || oc create namespace openshift-operators-redhat

        # Create OperatorGroup for installing loki-operator
        oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cluster-logging
  namespace: openshift-operators-redhat
EOF
        if ! loki_default_channel=$(oc -n openshift-marketplace get packagemanifests \
            --selector=catalog=redhat-operators --field-selector=metadata.name=loki-operator -o json |
            jq -er '
                [.items[] | select(.status.catalogSource == "redhat-operators")][0] as $m
                | ($m.status.defaultChannel // ""),
                  ([$m.status.channels[]? | select(.name == "stable") | .name][0] // ""),
                  ([$m.status.channels[]? | select(.name == "alpha") | .name][0] // ""),
                  ($m.status.channels[0].name // "")
                | select(length > 0)
            ' | head -n1); then
            fatal "Could not determine a Loki Operator channel in catalog redhat-operators"
        fi
        info "Using loki-operator channel: $loki_default_channel from source: redhat-operators"

        # Create Subscription for installing Loki Operator
        oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: loki-operator
  namespace: openshift-operators-redhat
spec:
  channel: $loki_default_channel
  name: loki-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

        echo "Checking for InstallPlan..."
        INSTALL_PLAN=$(oc get installplan -n openshift-operators-redhat -o json | jq -r '.items[] | select(.spec.approved == false) | .metadata.name')

        if [[ -n "$INSTALL_PLAN" ]]; then
          echo "Approving InstallPlan: $INSTALL_PLAN"
          echo "$INSTALL_PLAN" | xargs -r -I {} oc patch installplan {} -n openshift-operators-redhat --type='merge' -p '{"spec":{"approved":true}}'
        fi

        wait_for_entity_by_selector 300 openshift-operators-redhat pod name=loki-operator-controller-manager
        kubectl -n openshift-operators-redhat wait --for=condition=ready --timeout=300s pod -l name=loki-operator-controller-manager
        info "Installed Loki Operator CSV: $(oc -n openshift-operators-redhat get subscription loki-operator -o jsonpath='{.status.installedCSV}')"

        # Create OperatorGroup for installing openshift-logging
        cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cluster-logging
  namespace: openshift-logging
spec:
  targetNamespaces:
  - openshift-logging
EOF

        # Prefer defaultChannel, then stable, then alpha, then first available
        LOGGING_MANIFEST=$(oc get packagemanifest cluster-logging -o json 2>/dev/null)
        LOGGING_CHANNEL=$(echo "$LOGGING_MANIFEST" | jq -r '
          .status.defaultChannel //
          (.status.channels[] | select(.name == "stable") | .name) //
          (.status.channels[] | select(.name == "alpha") | .name) //
          (.status.channels[0].name) //
          empty')
        LOGGING_SOURCE=$(echo "$LOGGING_MANIFEST" | jq -r '.status.catalogSource')
        if [[ -z "$LOGGING_CHANNEL" ]]; then
          echo "ERROR: Could not determine channel for cluster-logging. Available channels: $(echo "$LOGGING_MANIFEST" | jq -r '.status.channels[].name' | tr '\n' ' ' || echo 'none')"
          exit 1
        fi
        info "Using cluster-logging channel: $LOGGING_CHANNEL from source: $LOGGING_SOURCE"

        # Create Subscription for installing openshift-logging
        cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cluster-logging
  namespace: openshift-logging
spec:
  channel: $LOGGING_CHANNEL
  name: cluster-logging
  source: $LOGGING_SOURCE
  sourceNamespace: openshift-marketplace
EOF

        wait_for_entity_by_selector 300 openshift-logging pod name=cluster-logging-operator
        kubectl -n openshift-logging wait --for=condition=ready --timeout=300s pod -l name=cluster-logging-operator

        default_storage_class=$(kubectl get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}')

        # Installing Loki
        cat <<EOF | oc apply -f -
apiVersion: loki.grafana.com/v1
kind: LokiStack
metadata:
  name: logging-loki
  namespace: openshift-logging
spec:
  managementState: Managed
  replicationFactor: 1
  size: $LOKI_STACK_SIZE
  template:
    querier:
      replicas: $LOKI_QUERIER_REPLICAS
  storage:
    schemas:
    - effectiveDate: "2023-10-15"
      version: v13
    secret:
      name: logging-loki-s3
      type: s3
  storageClassName: $default_storage_class
  tenants:
    mode: openshift-logging
EOF

        if [ "$LOKI_QUERIER_REPLICAS" != "1" ]; then
            info "Waiting for $LOKI_QUERIER_REPLICAS Loki querier replicas"
            wait_for_entity_by_selector 300 openshift-logging deployment app.kubernetes.io/component=querier 1
            kubectl -n openshift-logging wait deployment/logging-loki-querier \
                --for="jsonpath={.spec.replicas}=$LOKI_QUERIER_REPLICAS" --timeout=300s
            kubectl -n openshift-logging rollout status deployment/logging-loki-querier --timeout=300s
        fi

        # Installing OpenShift Logging
        # Create Service Account and give it permission required.
        oc get sa collector -n openshift-logging >/dev/null 2>&1 || oc create sa collector -n openshift-logging
        oc adm policy add-cluster-role-to-user logging-collector-logs-writer system:serviceaccount:openshift-logging:collector
        oc adm policy add-cluster-role-to-user collect-application-logs system:serviceaccount:openshift-logging:collector
        oc adm policy add-cluster-role-to-user collect-audit-logs system:serviceaccount:openshift-logging:collector
        oc adm policy add-cluster-role-to-user collect-infrastructure-logs system:serviceaccount:openshift-logging:collector

        cat <<EOF | oc apply -f -
apiVersion: observability.openshift.io/v1
kind: ClusterLogForwarder
metadata:
  name: collector
  namespace: openshift-logging
spec:
  inputs:
  - application:
      selector:
        matchLabels:
          app.kubernetes.io/managed-by: tekton-pipelines
    name: only-tekton
    type: application
  managementState: Managed
  outputs:
  - lokiStack:
      labelKeys:
        application:
          ignoreGlobal: true
          labelKeys:
          - log_type
          - kubernetes.namespace_name
          - openshift.cluster_id
      authentication:
        token:
          from: serviceAccount
      target:
        name: logging-loki
        namespace: openshift-logging
    name: default-lokistack
    tls:
      ca:
        configMapName: openshift-service-ca.crt
        key: service-ca.crt
    type: lokiStack
  pipelines:
  - inputRefs:
    - only-tekton
    name: default-logstore
    outputRefs:
    - default-lokistack
  serviceAccount:
    name: collector
EOF

      if [ "$DEPLOYMENT_VERSION" == "nightly" ] || [ "$DEPLOYMENT_VERSION" == "custom" ] || version_gte "$DEPLOYMENT_VERSION" "1.18"; then
          # Starting 1.18, Results is installed as part of Operator
          # https://docs.redhat.com/en/documentation/red_hat_openshift_pipelines/1.18/html/release_notes/op-release-notes#tekton-results-new-features-1-18_op-release-notes
          info "Enabling Tekton-Result in Tekton Operator"
          kubectl patch TektonConfig/config --type merge --patch "$(jq -cn --argjson disabled "${results_api_auth_disable:-true}" '{spec:{result:{disabled:false,auth_disable:$disabled,loki_stack_name:"logging-loki",loki_stack_namespace:"openshift-logging"}}}')"

          # Wait for the default Results install to finish before Watcher HA / statefulSets
          # patches. Applying those while InstallerSets are still converging races the
          # operator (SAs missing → FailedCreate, Deployments torn down, API never Ready).
          info "Waiting for baseline Tekton Results before Watcher HA/STS configuration"
          wait_for_ready_pods 300 "$TEKTON_RESULTS_NS" app.kubernetes.io/name=tekton-results-api 1
          wait_for_ready_pods 300 "$TEKTON_RESULTS_NS" app.kubernetes.io/name=tekton-results-watcher 1
          for sa in tekton-results-api tekton-results-watcher; do
              if ! kubectl -n "$TEKTON_RESULTS_NS" get "sa/$sa" >/dev/null 2>&1; then
                  fatal "Baseline Results install missing ServiceAccount $sa"
              fi
          done

          info "Configure Results Watcher performance: ${DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS:-no HA}, type=$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE"
          results_watcher_performance_options=""
          # These fields are not translated to valid flags by the OSP 1.23
          # Results operator. Remove them if a previous setup left them behind;
          # the supported watcher flags are configured below through options.
          if [ -n "$results_watcher_kube_api_qps" ]; then
              results_watcher_performance_options+="\"kube-api-qps\":null,"
          fi
          if [ -n "$results_watcher_kube_api_burst" ]; then
              results_watcher_performance_options+="\"kube-api-burst\":null,"
          fi
          if [ -n "$results_watcher_threadiness" ]; then
              results_watcher_performance_options+="\"threads-per-controller\":null,"
          fi
          if [ -n "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" ]; then
              results_watcher_performance_options+="\"replicas\":$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS,"
              if [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" == "statefulSets" ]; then
                  # StatefulSet ordinal mode requires buckets and replicas to match.
                  results_watcher_performance_options+="\"buckets\":$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS,"
              else
                  results_watcher_performance_options+="\"buckets\":$results_watcher_ha_buckets,"
              fi
          fi
          if [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" == "statefulSets" ]; then
              results_watcher_performance_options+="\"statefulset-ordinals\":true,"
              if [ -z "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" ]; then
                  results_watcher_performance_options+="\"replicas\":1,\"buckets\":1,"
              fi
          fi
          if [[ -n "$results_watcher_performance_options" ]]; then
              # disable-ha is required by the PerformanceProperties schema.
              results_watcher_performance_options="\"disable-ha\":false,${results_watcher_performance_options}"
              results_watcher_performance_options="${results_watcher_performance_options%,}"
              kubectl patch TektonConfig/config --type merge --patch '{"spec":{"result":{"performance":{'"$results_watcher_performance_options"'}}}}'
          fi

          info "Configure Results Watcher performance options"
          results_watcher_perf_options=""
          if [ -n "$results_watcher_kube_api_qps" ]; then
              results_watcher_perf_options+="\"--qps=$results_watcher_kube_api_qps\","
          fi
          if [ -n "$results_watcher_kube_api_burst" ]; then
              results_watcher_perf_options+="\"--burst=$results_watcher_kube_api_burst\","
          fi
          if [ -n "$results_watcher_threadiness" ]; then
              results_watcher_perf_options+="\"--threadiness=$results_watcher_threadiness\","
          fi
          if [ -n "$results_watcher_disable_storing_incomplete_runs" ]; then
              results_watcher_perf_options+="\"--disable_storing_incomplete_runs=$results_watcher_disable_storing_incomplete_runs\","
          fi
          # Patch controller type structure if perf options set or non-default controller type
          if [[ -n "$results_watcher_perf_options" ]] || [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" != "deployments" ]; then
              if [[ -n "$results_watcher_perf_options" ]]; then
                  results_watcher_perf_options="${results_watcher_perf_options%,}"
                  kubectl patch TektonConfig/config --type merge --patch '{"spec":{"result":{"options":{"'"$results_watcher_other_controller_type"'":null,"'"$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE"'":{"tekton-results-watcher":{"spec":{"template":{"spec":{"containers":[{"name":"watcher","args":['"$results_watcher_perf_options"']}]}}}}}}}}}'
              else
                  # No args to set, but ensure correct controller type structure exists and clean up opposite type
                  kubectl patch TektonConfig/config --type merge --patch '{"spec":{"result":{"options":{"'"$results_watcher_other_controller_type"'":null,"'"$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE"'":{"tekton-results-watcher":{}}}}}}'
              fi
          fi
      else
          info "Installing Tekton-Result Operator"

          # Build Results watcher HA configuration when the standalone Results CR is used.
          results_watcher_performance_yaml=""
          if [ -n "$DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS" ]; then
              results_watcher_performance_yaml+="  performance:\n"
              results_watcher_performance_yaml+="    disable-ha: false\n"
              results_watcher_performance_yaml+="    replicas: $DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS\n"
              if [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" == "statefulSets" ]; then
                  results_watcher_performance_yaml+="    buckets: $DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS\n"
              else
                  results_watcher_performance_yaml+="    buckets: $results_watcher_ha_buckets\n"
              fi
          fi
          if [ "$DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE" == "statefulSets" ]; then
              if [ -z "$results_watcher_performance_yaml" ]; then
                  results_watcher_performance_yaml+="  performance:\n    disable-ha: false\n    replicas: 1\n    buckets: 1\n"
              fi
              results_watcher_performance_yaml+="    statefulset-ordinals: true\n"
          fi

          # Build results watcher args if specified
          results_watcher_args=""
          if [ -n "$results_watcher_kube_api_qps" ]; then
              results_watcher_args+="                - \"--qps=$results_watcher_kube_api_qps\"\n"
          fi
          if [ -n "$results_watcher_kube_api_burst" ]; then
              results_watcher_args+="                - \"--burst=$results_watcher_kube_api_burst\"\n"
          fi
          if [ -n "$results_watcher_threadiness" ]; then
              results_watcher_args+="                - \"--threadiness=$results_watcher_threadiness\"\n"
          fi
          if [ -n "$results_watcher_disable_storing_incomplete_runs" ]; then
              results_watcher_args+="                - \"--disable_storing_incomplete_runs=$results_watcher_disable_storing_incomplete_runs\"\n"
          fi

          # Create TektonResult CR with optional watcher args
          if [[ -n "$results_watcher_args" ]]; then
              cat <<EOF | oc apply -n $TEKTON_RESULTS_NS -f -
apiVersion: operator.tekton.dev/v1alpha1
kind: TektonResult
metadata:
    name: result
spec:
  auth_disable: ${results_api_auth_disable:-true}
  targetNamespace: openshift-pipelines
  loki_stack_name: logging-loki
  loki_stack_namespace: openshift-logging
$(echo -e "$results_watcher_performance_yaml")
  options:
    $DEPLOYMENT_RESULTS_WATCHER_CONTROLLER_TYPE:
      tekton-results-watcher:
        spec:
          template:
            spec:
              containers:
              - name: watcher
                args:
$(echo -e "$results_watcher_args")
EOF
          else
              cat <<EOF | oc apply -n $TEKTON_RESULTS_NS -f -
apiVersion: operator.tekton.dev/v1alpha1
kind: TektonResult
metadata:
    name: result
spec:
  auth_disable: ${results_api_auth_disable:-true}
  targetNamespace: openshift-pipelines
  loki_stack_name: logging-loki
  loki_stack_namespace: openshift-logging
$(echo -e "$results_watcher_performance_yaml")
EOF
          fi
      fi

        fi

        # Wait for tekton-results resources after enable + any Watcher HA/STS patches
        results_watcher_expected_replicas="${DEPLOYMENT_RESULTS_WATCHER_HA_REPLICAS:-1}"
        wait_for_ready_pods 300 $TEKTON_RESULTS_NS app.kubernetes.io/name=tekton-results-api 1
        wait_for_ready_pods 300 $TEKTON_RESULTS_NS app.kubernetes.io/name=tekton-results-watcher "$results_watcher_expected_replicas"

        # Setup route to access Results-API endpoint
        # TODO: Should test this with CI setup and also should evaluate how encryption works
        oc get route -n "$TEKTON_RESULTS_NS" tekton-results-api-service >/dev/null 2>&1 || oc create route -n "$TEKTON_RESULTS_NS" passthrough tekton-results-api-service --service=tekton-results-api-service --port=8080

    elif [ "$DEPLOYMENT_TYPE_RESULTS" == "upstream" ]; then
        # Read More on Installation: https://github.com/tektoncd/results/blob/main/docs/install.md
        TEKTON_RESULTS_NS="tekton-pipelines"
        export TEKTON_RESULTS_FQDN="tekton-results-api-service.$TEKTON_RESULTS_NS.svc.cluster.local"

        info "Configure resources for tekton-results ($DEPLOYMENT_TYPE_RESULTS:$DEPLOYMENT_RESULTS_UPSTREAM_VERSION)"

        # Setup creds for DB
        kubectl get ns $TEKTON_RESULTS_NS || kubectl create ns $TEKTON_RESULTS_NS

        kubectl get secret tekton-results-postgres -n $TEKTON_RESULTS_NS || kubectl create secret generic tekton-results-postgres -n "$TEKTON_RESULTS_NS" \
            --from-literal=POSTGRES_USER=postgres --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 20)"

        # Setup SSL certs for Results API
        openssl req -x509 \
            -newkey rsa:4096 \
            -keyout "$TEMP_DIR_PATH/key.pem" \
            -out "$TEMP_DIR_PATH/cert.pem" \
            -days 365 \
            -nodes \
            -subj "/CN=$TEKTON_RESULTS_FQDN" \
            -config <(envsubst < config/openssl.cnf)

        kubectl get secret tekton-results-tls -n $TEKTON_RESULTS_NS || kubectl create secret tls -n $TEKTON_RESULTS_NS tekton-results-tls \
            --cert="$TEMP_DIR_PATH/cert.pem" \
            --key="$TEMP_DIR_PATH/key.pem"

        # Install tekton results manifest
        if [ "$DEPLOYMENT_RESULTS_UPSTREAM_VERSION" == "latest" ]; then
            kubectl apply -f https://storage.googleapis.com/tekton-releases/results/latest/release.yaml
        else
            kubectl apply -f "https://storage.googleapis.com/tekton-releases/results/previous/${DEPLOYMENT_RESULTS_UPSTREAM_VERSION}/release.yaml"
        fi

        # Wait for tekton-results resources to start
        wait_for_entity_by_selector 300 $TEKTON_RESULTS_NS pod app.kubernetes.io/name=tekton-results-api
        wait_for_entity_by_selector 300 $TEKTON_RESULTS_NS pod app.kubernetes.io/name=tekton-results-watcher

        # Setup route to access Results-API endpoint
        # TODO: Should test this with CI setup and also should evaluate how encryption works
        oc get route -n $TEKTON_RESULTS_NS tekton-results-api-service 2>/dev/null || oc create route -n $TEKTON_RESULTS_NS passthrough tekton-results-api-service --service=tekton-results-api-service --port=8080

    else
        fatal "Unknown deployment type '$DEPLOYMENT_TYPE_RESULTS'"
    fi

    # A fresh baseline keeps the Results API performance defaults unless requested.
    # AUTH_CACHE_ENABLED has no CR-native field (unlike auth_disable below), so it
    # always goes through this env-override path, for both downstream and upstream.
    results_api_tuning_requested=false
    if [ -n "$results_api_kube_api_qps" ] || [ -n "$results_api_kube_api_burst" ] || [ -n "$results_api_ha_replicas" ] || [ -n "$results_api_loki_labels" ] || [ -n "$results_api_auth_cache_enabled" ]; then
        results_api_tuning_requested=true
    fi
    if [ "$results_api_tuning_requested" == "true" ] || [ -n "$results_api_auth_disable" ]; then
        info "Configure Results API: replicas=${results_api_ha_replicas:-default}, QPS=${results_api_kube_api_qps:-default}, burst=${results_api_kube_api_burst:-default}, AUTH_DISABLE=${results_api_auth_disable:-unchanged}, AUTH_CACHE_ENABLED=${results_api_auth_cache_enabled:-unchanged}"
        if [ "$DEPLOYMENT_TYPE_RESULTS" == "downstream" ] && [ "$results_api_tuning_requested" == "true" ]; then
            if [ "$DEPLOYMENT_VERSION" == "1.15" ] || { [ "$DEPLOYMENT_VERSION" != "nightly" ] && [ "$DEPLOYMENT_VERSION" != "custom" ] && ! version_gte "$DEPLOYMENT_VERSION" "1.18"; }; then
                results_api_resource="TektonResult/result"
                results_api_deploy_path='["spec","options","deployments","tekton-results-api","spec"]'
            else
                results_api_resource="TektonConfig/config"
                results_api_deploy_path='["spec","result","options","deployments","tekton-results-api","spec"]'
            fi
            results_api_patch=$(kubectl get "$results_api_resource" -n "$TEKTON_RESULTS_NS" -o json | jq -c --argjson path "$results_api_deploy_path" \
                --arg qps "$results_api_kube_api_qps" --arg burst "$results_api_kube_api_burst" \
                --arg replicas "$results_api_ha_replicas" \
                --arg loki_labels "$results_api_loki_labels" \
                --arg auth_cache "$results_api_auth_cache_enabled" '
                (getpath($path).template.spec.containers // []) as $containers
                | (if $replicas != "" then {replicas: ($replicas | tonumber)} else {} end) as $base
                | [if $qps != "" then {name:"K8S_QPS",value:$qps} else empty end,
                   if $burst != "" then {name:"K8S_BURST",value:$burst} else empty end,
                   if $loki_labels != "" then {name:"LOGGING_PLUGIN_STATIC_LABELS",value:$loki_labels} else empty end,
                   if $auth_cache != "" then {name:"AUTH_CACHE_ENABLED",value:$auth_cache} else empty end] as $env
                | ([$containers[] | select(.name == "api")][0] // {name:"api"}) as $api
                | ($api + {env: ([$api.env[]? | select(.name as $name | all($env[]; .name != $name))] + $env)}) as $api
                | (if ($env | length) > 0 then $base + {template:{spec:{containers:([$containers[] | select(.name != "api")] + [$api])}}} else $base end) as $spec
                | {} | setpath($path; $spec)')
            kubectl patch "$results_api_resource" -n "$TEKTON_RESULTS_NS" --type merge --patch "$results_api_patch"
        elif [ "$DEPLOYMENT_TYPE_RESULTS" == "upstream" ]; then
            # The upstream release manifest has no operator CR.
            if [ -n "$results_api_ha_replicas" ]; then
                kubectl scale deployment/tekton-results-api -n "$TEKTON_RESULTS_NS" --replicas="$results_api_ha_replicas"
            fi
            if [ -n "$results_api_kube_api_qps" ] || [ -n "$results_api_kube_api_burst" ] || [ -n "$results_api_auth_disable" ] || [ -n "$results_api_auth_cache_enabled" ]; then
                results_api_env_args=()
                [ -z "$results_api_auth_disable" ] || results_api_env_args+=("AUTH_DISABLE=$results_api_auth_disable")
                [ -z "$results_api_auth_cache_enabled" ] || results_api_env_args+=("AUTH_CACHE_ENABLED=$results_api_auth_cache_enabled")
                [ -z "$results_api_kube_api_qps" ] || results_api_env_args+=("K8S_QPS=$results_api_kube_api_qps")
                [ -z "$results_api_kube_api_burst" ] || results_api_env_args+=("K8S_BURST=$results_api_kube_api_burst")
                kubectl set env deployment/tekton-results-api -n "$TEKTON_RESULTS_NS" --containers=api "${results_api_env_args[@]}"
            fi
        fi

        # Downstream configures authentication on the Results CR (auth_disable).
        # Upstream sets AUTH_DISABLE on the API Deployment env. Do not require that
        # env var when the CR is the source of truth.
        results_api_auth_env=""
        if [ "$DEPLOYMENT_TYPE_RESULTS" == "upstream" ]; then
            results_api_auth_env="$results_api_auth_disable"
        elif [ "$DEPLOYMENT_TYPE_RESULTS" == "downstream" ] && [ -n "$results_api_auth_disable" ]; then
            if [ "$DEPLOYMENT_VERSION" == "1.15" ] || { [ "$DEPLOYMENT_VERSION" != "nightly" ] && [ "$DEPLOYMENT_VERSION" != "custom" ] && ! version_gte "$DEPLOYMENT_VERSION" "1.18"; }; then
                results_api_auth_resource="TektonResult/result"
                results_api_auth_jsonpath='{.spec.auth_disable}'
            else
                results_api_auth_resource="TektonConfig/config"
                results_api_auth_jsonpath='{.spec.result.auth_disable}'
            fi
            results_api_auth_observed=$(kubectl get "$results_api_auth_resource" -n "$TEKTON_RESULTS_NS" -o "jsonpath=$results_api_auth_jsonpath")
            [ "$results_api_auth_observed" == "$results_api_auth_disable" ] \
                || fatal "Results CR $results_api_auth_resource auth_disable=$results_api_auth_observed, expected $results_api_auth_disable"
        fi

        # Wait for the Deployment to reflect the requested replicas / env.
        results_api_applied=false
        for i in {1..60}; do
            if kubectl get deployment/tekton-results-api -n "$TEKTON_RESULTS_NS" -o json | \
                jq -e --arg qps "$results_api_kube_api_qps" --arg burst "$results_api_kube_api_burst" \
                    --arg replicas "$results_api_ha_replicas" --arg auth_disable "$results_api_auth_env" \
                    --arg loki_labels "$results_api_loki_labels" \
                    --arg auth_cache "$results_api_auth_cache_enabled" '
                    (.spec.replicas | tostring) as $have_replicas
                    | [.spec.template.spec.containers[] | select(.name == "api") | .env[]?] as $env
                    | ($replicas == "" or $have_replicas == $replicas)
                    and ($qps == "" or any($env[]; .name == "K8S_QPS" and .value == $qps))
                    and ($burst == "" or any($env[]; .name == "K8S_BURST" and .value == $burst))
                    and ($auth_disable == "" or any($env[]; .name == "AUTH_DISABLE" and .value == $auth_disable))
                    and ($auth_cache == "" or any($env[]; .name == "AUTH_CACHE_ENABLED" and .value == $auth_cache))
                    and ($loki_labels == "" or any($env[]; .name == "LOGGING_PLUGIN_STATIC_LABELS" and .value == $loki_labels))' >/dev/null 2>&1; then
                results_api_applied=true
                break
            fi
            sleep 2
        done
        [ "$results_api_applied" == "true" ] || fatal "Results API Deployment did not receive the requested replicas/QPS/burst/authentication/log query settings"
        kubectl rollout status deployment/tekton-results-api -n "$TEKTON_RESULTS_NS" --timeout=300s
    fi

    info "Tekton-Results Deployment finished"
fi


if [ "$RUN_LOCUST" == "true" ]; then
    # Create namespace if not exists
    oc get ns "${LOCUST_NAMESPACE}" >/dev/null 2>&1 || oc create ns "${LOCUST_NAMESPACE}"

    if [ "$results_api_auth_disable" == "false" ]; then
        # Locust operator 0.1.6 uses the namespace default service account for test pods.
        # Grant only the permissions used by GetRecord, ListRecords, and GetLog.
        cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: performance-results-reader
rules:
- apiGroups: ["results.tekton.dev"]
  resources: ["records"]
  verbs: ["get", "list"]
- apiGroups: ["results.tekton.dev"]
  resources: ["logs"]
  verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: performance-locust-results-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: performance-results-reader
subjects:
- kind: ServiceAccount
  name: default
  namespace: ${LOCUST_NAMESPACE}
EOF
    fi

    # Add official Locust operator Helm repo
    if ! helm repo list | grep -q "^${LOCUST_OPERATOR_REPO}[[:space:]]"; then
        info "Adding official Locust operator Helm repository"
        helm repo add "${LOCUST_OPERATOR_REPO}" https://locustio.github.io/k8s-operator
        helm repo update "${LOCUST_OPERATOR_REPO}"
    else
        info "Helm repo \"${LOCUST_OPERATOR_REPO}\" already exists"
    fi

    # Check if the Helm release already exists, and install it if it doesn't
    if ! helm list --namespace "${LOCUST_NAMESPACE}" | grep -q "${LOCUST_OPERATOR}"; then
        info "Installing official Locust operator v${LOCUST_OPERATOR_VERSION} (with --wait, timeout 5m)"
        if ! helm install "${LOCUST_OPERATOR}" "${LOCUST_OPERATOR_REPO}/${LOCUST_OPERATOR}" \
            --namespace "${LOCUST_NAMESPACE}" \
            --version "${LOCUST_OPERATOR_VERSION}" \
            --wait --timeout 5m; then
            warning "Helm install failed, collecting diagnostics..."
            kubectl -n "${LOCUST_NAMESPACE}" get all || true
            kubectl -n "${LOCUST_NAMESPACE}" get events --sort-by='.lastTimestamp' | tail -30 || true
            fatal "Locust operator Helm installation failed"
        fi
        info "Locust operator installed successfully"
    else
        info "Helm release \"${LOCUST_OPERATOR}\" already exists"
    fi

    # Verify deployment exists and show initial status
    info "Verifying locust-operator deployment..."
    for i in $(seq 1 30); do
        LOCUST_DEPLOY=$(kubectl get deploy -n "${LOCUST_NAMESPACE}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
        if [[ -n "${LOCUST_DEPLOY}" ]]; then
            info "Found deployment: ${LOCUST_DEPLOY}"
            kubectl -n "${LOCUST_NAMESPACE}" get deployment "${LOCUST_DEPLOY}" -o wide || true
            kubectl -n "${LOCUST_NAMESPACE}" get pods -l "app.kubernetes.io/name=locust-operator" -o wide || true
            break
        fi
        info "Deployment not found yet, waiting... (attempt $i/30)"
        sleep 2
    done

    if [[ -n "${LOCUST_DEPLOY}" ]]; then
        info "Waiting for deployment/${LOCUST_DEPLOY} rollout (timeout 300s)"
        if ! kubectl rollout status "deployment/${LOCUST_DEPLOY}" -n "${LOCUST_NAMESPACE}" --timeout=300s; then
            warning "Locust operator deployment failed to rollout, collecting diagnostics..."
            kubectl -n "${LOCUST_NAMESPACE}" get pods -o wide || true
            kubectl -n "${LOCUST_NAMESPACE}" describe deployment "${LOCUST_DEPLOY}" || true
            kubectl -n "${LOCUST_NAMESPACE}" describe pods -l "app.kubernetes.io/name=locust-operator" || true
            kubectl -n "${LOCUST_NAMESPACE}" get events --sort-by='.lastTimestamp' | tail -30 || true
            fatal "Locust operator deployment failed to become ready"
        fi
        info "Locust operator deployment is ready"
    else
        warning "Could not find locust-operator deployment, trying fallback wait..."
        wait_for_entity_by_selector 300 "${LOCUST_NAMESPACE}" pod "app.kubernetes.io/name=locust-operator"
    fi

    info "Enabling user workload monitoring"
    config_dir=$(mktemp -d)
    if oc -n openshift-monitoring get cm cluster-monitoring-config; then
        oc -n openshift-monitoring extract configmap/cluster-monitoring-config --to="$config_dir" --keys=config.yaml
        sed -i '/^enableUserWorkload:/d' "$config_dir/config.yaml"
        echo -e "\nenableUserWorkload: true" >> "$config_dir/config.yaml"
        oc -n openshift-monitoring set data configmap/cluster-monitoring-config --from-file="$config_dir/config.yaml"
    else
        cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: cluster-monitoring-config
  namespace: openshift-monitoring
data:
  config.yaml: |
    enableUserWorkload: true
EOF
  fi

    wait_for_entity_by_selector 600 "openshift-user-workload-monitoring" StatefulSet operator.prometheus.io/name=user-workload
    kubectl -n openshift-user-workload-monitoring rollout status --watch --timeout=600s StatefulSet/prometheus-user-workload
    kubectl -n openshift-user-workload-monitoring wait --for=condition=ready pod -l app.kubernetes.io/component=prometheus
    kubectl -n openshift-user-workload-monitoring get pod

    # Enable monitoring prometheus metrics
    info "Setup Service Monitoring"
    cat <<EOF | kubectl -n "${LOCUST_NAMESPACE}" apply -f -
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  labels:
    app: locust-operator
  annotations:
    networkoperator.openshift.io/ignore-errors: ""
  name: locust-operator-monitor
spec:
  endpoints:
    - interval: 10s
      port: prometheus-metrics
      honorLabels: true
  jobLabel: app
  namespaceSelector:
    matchNames:
      - locust-operator
  selector: {}
EOF

    info "Locust-Operator deployment finished"

else
    info "Skipping Locust setup"
fi


info "Create namespace 'utils' some scenarios use"
kubectl get ns utils || kubectl create ns utils

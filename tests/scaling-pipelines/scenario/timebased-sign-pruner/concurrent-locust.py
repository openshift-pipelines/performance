#!/usr/bin/env python3
"""Run Results read workloads during the ingestion window."""

import argparse
from bisect import bisect_left
from datetime import datetime, timezone
import json
from itertools import cycle
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

ARTIFACT = Path("locust-concurrent.json")
LOG = Path("locust-test.log")
LOG_DIR = Path("locust-concurrent")
# Reserve time for operator/pod startup and cleanup when admitting another run.
STARTUP_TIMEOUT = 300
CLEANUP_MARGIN = 60
ENDPOINTS = {
    "fetch-record": "/record",
    "fetch-all-records": "/records",
    "fetch-log": "/log",
}


def iteration_budget(duration):
    return duration + STARTUP_TIMEOUT + CLEANUP_MARGIN


def timestamp(value):
    # The CI tooling image uses Python 3.6: fromisoformat and colon-separated
    # offsets in strptime's %z are only supported starting with Python 3.7.
    normalized = re.sub(r"([+-]\d{2}):(\d{2})$", r"\1\2", value.replace("Z", "+0000"))
    normalized = re.sub(r"(\.\d{6})\d+", r"\1", normalized)
    pattern = "%Y-%m-%dT%H:%M:%S" + (".%f" if "." in normalized else "") + "%z"
    return datetime.strptime(normalized, pattern).timestamp()


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def settings(env):
    if env.get("RUN_LOCUST") != "true":
        raise ValueError("Concurrent reads require RUN_LOCUST=true")
    if env.get("LOCUST_SCENARIO"):
        raise ValueError("Remove LOCUST_SCENARIO: the test scenario selects the read workload")
    scenarios = list(ENDPOINTS)
    duration = env.get("LOCUST_DURATION", "5m")
    match = re.fullmatch(r"([1-9][0-9]*)([hms]?)", duration)
    if not match:
        raise ValueError("LOCUST_DURATION must be a positive duration such as 5m or 300s")
    seconds = int(match[1]) * {"h": 3600, "m": 60, "s": 1, "": 1}[match[2]]
    delay = int(env.get("LOCUST_START_DELAY", "300"))
    stop_before = int(env.get("LOCUST_STOP_BEFORE_END", "600"))
    total = int(env.get("TOTAL_TIMEOUT", "0"))
    users = int(env.get("LOCUST_USERS", "100"))
    workers = int(env.get("LOCUST_WORKERS", "5"))
    spawn = int(env.get("LOCUST_SPAWN_RATE", "10"))
    if min(delay, stop_before) < 0 or min(users, workers, spawn) <= 0 or workers > users:
        raise ValueError("Invalid warm-up, user count, worker count or spawn rate")
    if delay + len(scenarios) * iteration_budget(seconds) >= total - stop_before:
        raise ValueError("TOTAL_TIMEOUT must fit warm-up, one round of the selected reads "
                         "with startup/cleanup allowances, and LOCUST_STOP_BEFORE_END")
    return dict(scenarios=scenarios, duration=duration, duration_seconds=seconds,
                start_delay_seconds=delay, stop_before_end_seconds=stop_before,
                ingestion_seconds=total,
                users=users, workers=workers, spawn_rate=spawn,
                authentication_enabled=env.get("DEPLOYMENT_RESULTS_API_AUTH_DISABLE") == "false")


def save(state):
    temporary = ARTIFACT.with_suffix(".tmp")
    temporary.write_text(json.dumps(state, indent=2) + "\n")
    temporary.replace(ARTIFACT)


def read_result(log, scenario, config):
    """Require the final summary, rather than treating a successful log stream as a pass."""
    shutdown = list(re.finditer(r"\[([^]]+)\].*Shutting down \(exit code (\d+)\)", log))
    if not shutdown:
        raise ValueError("Locust did not report shutdown")
    final = log[shutdown[-1].end():]
    endpoint = re.escape(ENDPOINTS[scenario])
    row = re.search(r"^GET\s+" + endpoint + r"\s+(\d+)\s+(\d+)\([^)]*\)\s*\|"
                    r"\s*([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*\|\s*([\d.]+)", final, re.M)
    aggregate = re.search(r"^\s+Aggregated\s+(\d+)\s+(\d+)\(", final, re.M)
    if not row or int(row[1]) == 0 or not aggregate:
        raise ValueError("Locust has no final request summary for the selected endpoint")
    start = re.search(r"\[([^]]+)\].*Run time limit set to (\d+) seconds", log)
    if not start or int(start[2]) != config["duration_seconds"]:
        raise ValueError("Locust did not confirm the configured duration")
    # Locust container timestamps use UTC. Retain the actual read window for overlap checks.
    started = datetime.strptime(start[1], "%Y-%m-%d %H:%M:%S,%f").replace(tzinfo=timezone.utc)
    ended = datetime.strptime(shutdown[-1][1], "%Y-%m-%d %H:%M:%S,%f").replace(tzinfo=timezone.utc)
    elapsed = (ended - started).total_seconds()
    if elapsed < config["duration_seconds"] - 2:
        raise ValueError("Locust stopped before the configured duration")
    percentiles = re.search(
        r"^GET\s+" + endpoint + r"\s+((?:[\d.]+\s+){10}[\d.]+)\s+(\d+)\s*$", final, re.M)
    latency = dict(mean=float(row[3]), min=float(row[4]), max=float(row[5]), median=float(row[6]))
    if percentiles:
        names = ("p50", "p66", "p75", "p80", "p90", "p95", "p98", "p99", "p99_9", "p99_99", "p100")
        latency.update(zip(names, map(float, percentiles[1].split())))
    # A late worker report must not discard the completed window's measurements.
    # Keep user-count validation separate, and never infer observed users from --users.
    reported = re.findall(
        r"(?:All users spawned|Spawning is complete and report waittime is expired[^\n]*):"
        r"[^\n]*\((\d+) total users\)", log)
    return dict(read_started_at=started.isoformat(), read_ended_at=ended.isoformat(),
                read_elapsed_seconds=elapsed,
                user_count_verified=bool(reported and int(reported[-1]) == config["users"]),
                ramp_up_reported_users=int(reported[-1]) if reported else None,
                requests=int(row[1]), failed_requests=int(row[2]),
                total_failed_requests=int(aggregate[2]), locust_exit_code=int(shutdown[-1][2]),
                requests_per_second=float(row[7]), latency_ms=latency)


def verify_overlap():
    state = json.loads(ARTIFACT.read_text())
    observed = json.loads(Path("benchmark-output.json").read_text())
    created = [timestamp(run["creationTimestamp"]) for run in observed["pipelineruns"].values()
               if run.get("creationTimestamp")]
    completions = {
        kind: sorted(timestamp(run["completionTime"]) for run in observed[kind].values()
                     if run.get("outcome") == "succeeded" and run.get("completionTime"))
        for kind in ("pipelineruns", "taskruns") if kind in observed
    }
    for iteration in state["iterations"]:
        start = timestamp(iteration["read_started_at"]) if iteration.get("read_started_at") else None
        end = timestamp(iteration["read_ended_at"]) if iteration.get("read_ended_at") else None
        during = sorted(t for t in created if start <= t <= end) if start is not None and end is not None else []
        iteration["pipelines_created_during_read"] = len(during)
        if start is not None and end is not None and start < end:
            boundaries = [start] + during + [end]
            iteration["max_pipeline_creation_gap_seconds"] = max(
                right - left for left, right in zip(boundaries, boundaries[1:]))
            for kind, times in completions.items():
                iteration[kind + "_succeeded_during_read"] = bisect_left(times, end) - bisect_left(times, start)
        iteration["overlap_verified"] = bool(
            during and min(created) <= start < end <= max(created)
            and end <= timestamp(state["read_cutoff_at"])
        )
    state["overlap_verified"] = bool(state["iterations"]) and all(
        iteration["overlap_verified"] for iteration in state["iterations"])
    if not created:
        state.update(status="failed", error="No PipelineRun creation timestamps available to verify read overlap")
        save(state)
        raise ValueError(state["error"])
    state["first_pipeline_created_at"] = datetime.fromtimestamp(min(created), timezone.utc).isoformat()
    state["last_pipeline_created_at"] = datetime.fromtimestamp(max(created), timezone.utc).isoformat()
    if not state["overlap_verified"]:
        state.update(status="failed", error="A Locust iteration was incomplete or outside the observed ingestion/read window")
    save(state)
    if not state["overlap_verified"]:
        raise ValueError(state["error"])


def cleanup(child, scenario):
    deadline = time.monotonic() + CLEANUP_MARGIN
    errors = []
    recovered = []
    if child is not None and child.poll() is None:
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                errors.append("process (did not exit after SIGKILL)")
    pending = {
        "locusttest": ["locusttest", scenario + "-test"],
        "configmap": ["configmap", "locust." + scenario],
        "pods": ["pod", "-l", f"locust.io/test-run={scenario}-test"],
    }
    last_errors = {}
    observed_errors = {}

    def detail(exc):
        message = getattr(exc, "stderr", None) or str(exc)
        if isinstance(message, bytes):
            message = message.decode("utf-8", errors="replace")
        return message[-400:]

    def request(verb, target):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise subprocess.TimeoutExpired("Locust cleanup budget", CLEANUP_MARGIN)
        return subprocess.run(
            ["kubectl", verb, "-n", "locust-operator"] + target
            + ["--ignore-not-found=true", "--request-timeout=5s"]
            + (["--wait=false"] if verb == "delete" else ["-o", "name"]),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
            timeout=min(10, remaining), check=True,
        )

    # A delete request can fail after the server has accepted it. Verify absence
    # and retry within the original budget instead of treating that alone as a
    # failed iteration. A failed GET never proves absence. Verify pods as well,
    # so reads from one iteration cannot leak into the next.
    while pending and time.monotonic() < deadline:
        for resource, target in list(pending.items()):
            if time.monotonic() >= deadline:
                break
            try:
                request("delete", target)
            except (OSError, subprocess.SubprocessError) as exc:
                last_errors[resource] = observed_errors[resource] = detail(exc)
            try:
                result = request("get", target)
                if not result.stdout.strip():
                    del pending[resource]
                    if resource in observed_errors:
                        recovered.append(resource + ": " + observed_errors.pop(resource))
                else:
                    last_errors[resource] = "resource still exists"
            except (OSError, subprocess.SubprocessError) as exc:
                last_errors[resource] = observed_errors[resource] = detail(exc)
        if pending:
            time.sleep(min(2, max(0, deadline - time.monotonic())))
    errors.extend(resource + ": " + last_errors.get(resource, "deletion not verified") for resource in pending)
    if errors:
        raise RuntimeError("Locust cleanup failed for: " + ", ".join(errors))
    return recovered


def run_iteration(scenario, iteration, config, cutoff, check_parent):
    log_path = Path(iteration["log"])
    log_path.write_text("")
    child = None
    iteration.update(status="running", launched_at=utc_now())
    try:
        host = os.environ.get("LOCUST_HOST") or (
            "https://tekton-results-api-service.openshift-pipelines.svc.cluster.local:8080"
        )
        extra_args = os.environ.get("LOCUST_EXTRA_CMD", "")
        workers = str(config["workers"])
        child = subprocess.Popen(
            [
                "bash", "-euo", "pipefail", "-c",
                'source ../../ci-scripts/lib.sh; source scenario/common/lib.sh; run_locust "$@"',
                "concurrent-locust", scenario, host, str(config["users"]),
                str(config["spawn_rate"]), config["duration"], workers,
                f"{extra_args} --expect-workers={workers}", str(log_path),
            ],
            env=dict(os.environ, LOCUST_RUN_PHASE="concurrent"),
            start_new_session=True,
        )
        startup_deadline = time.monotonic() + STARTUP_TIMEOUT
        deadline = min(cutoff - CLEANUP_MARGIN, time.time() + STARTUP_TIMEOUT + config["duration_seconds"])
        while child.poll() is None:
            check_parent()
            if time.time() >= deadline:
                raise TimeoutError("Iteration exceeded its startup/runtime budget or read cutoff")
            if startup_deadline is not None and time.monotonic() >= startup_deadline:
                if "Run time limit set to" not in log_path.read_text():
                    raise TimeoutError("Locust did not start within its startup allowance")
                startup_deadline = None
            time.sleep(0.5)
        iteration.update(read_result(log_path.read_text(), scenario, config))
        errors = []
        if child.returncode or iteration["locust_exit_code"] or iteration["total_failed_requests"]:
            errors.append("Locust reported failed requests or a nonzero exit")
        if not iteration["user_count_verified"]:
            errors.append("Locust user count unconfirmed: expected {}; ramp-up report {}".format(
                config["users"], iteration["ramp_up_reported_users"]))
        if errors:
            iteration.update(status="failed", error="; ".join(errors))
        else:
            iteration["status"] = "completed"
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        iteration.update(status="incomplete", error=str(exc))
    finally:
        if iteration["status"] == "running":
            iteration.update(status="incomplete", error="Ingestion exited or coordinator was interrupted")
        try:
            recovered = cleanup(child, scenario)
            if recovered:
                iteration["cleanup_recovered_errors"] = recovered
        except RuntimeError as exc:
            iteration.update(status="failed", cleanup_error=str(exc))
            raise
        finally:
            iteration["coordinator_ended_at"] = utc_now()
            with LOG.open("a") as combined:
                combined.write(f"\n# Iteration {iteration['number']}: {scenario}\n")
                combined.write(log_path.read_text())


def run(config, parent_pid):
    state = dict(config, status="waiting", overlap_verified=False, iterations=[])

    def check_parent():
        if os.getppid() != parent_pid:
            raise RuntimeError("Ingestion process exited before concurrent reads completed")

    def interrupted(signum, _frame):
        raise RuntimeError(f"Concurrent read coordinator interrupted by signal {signum}")

    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, interrupted)
    save(state)
    LOG.write_text("")
    LOG_DIR.mkdir(exist_ok=True)
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%f")
    try:
        namespace = "benchmark" if os.environ.get("TEST_NAMESPACE", "1") == "1" else "benchmark1"
        deadline = time.monotonic() + 300
        while True:
            check_parent()
            if time.monotonic() >= deadline:
                raise RuntimeError("No PipelineRun observed within 300 seconds")
            try:
                result = subprocess.run(
                    ["kubectl", "get", "pipelineruns", "-n", namespace, "--request-timeout=10s",
                     "-o", "jsonpath={.items[*].metadata.creationTimestamp}"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    universal_newlines=True, timeout=15, check=True,
                )
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                # A transient API error during startup should not abort the whole
                # coordinator. The existing deadline still bounds this discovery.
                time.sleep(2)
                continue
            created = result.stdout.split()
            if created:
                first = min(map(timestamp, created))
                break
            time.sleep(2)
        state["first_observed_pipeline_at"] = datetime.fromtimestamp(first, timezone.utc).isoformat()
        cutoff = first + config["ingestion_seconds"] - config["stop_before_end_seconds"]
        state["read_cutoff_at"] = datetime.fromtimestamp(cutoff, timezone.utc).isoformat()
        save(state)
        while time.time() < first + config["start_delay_seconds"]:
            check_parent()
            time.sleep(1)
        state["status"] = "running"
        for scenario in cycle(config["scenarios"]):
            check_parent()
            if time.time() + iteration_budget(config["duration_seconds"]) >= cutoff:
                state["stop_reason"] = "Insufficient time for another full iteration before the read cutoff"
                break
            number = len(state["iterations"]) + 1
            iteration = dict(number=number, scenario=scenario, status="starting",
                             log=str(LOG_DIR / f"{run_id}-{number:03d}-{scenario}.log"))
            state["iterations"].append(iteration)
            save(state)
            run_iteration(scenario, iteration, config, cutoff, check_parent)
            save(state)
        seen = {iteration["scenario"] for iteration in state["iterations"]}
        state["status"] = "completed" if seen == set(config["scenarios"]) and all(
            iteration["status"] == "completed" for iteration in state["iterations"]) else "failed"
        if state["status"] == "failed":
            state["error"] = "One or more read iterations failed, were incomplete, or did not run"
    except Exception as exc:
        # Preserve failure state even for an unexpected runtime/programming error.
        state.update(status="failed", error=str(exc))
        raise
    finally:
        state["coordinator_ended_at"] = utc_now()
        save(state)
    if state["status"] != "completed":
        raise RuntimeError(state["error"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validate", action="store_true")
    parser.add_argument("--verify-overlap", action="store_true")
    parser.add_argument("--parent-pid", type=int)
    args = parser.parse_args()
    try:
        if args.verify_overlap:
            verify_overlap()
        else:
            config = settings(os.environ)
            if not args.validate:
                if args.parent_pid is None:
                    raise ValueError("--parent-pid is required")
                run(config, args.parent_pid)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"Concurrent Locust failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

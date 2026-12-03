"""Run and checkpoint Lero's released 146-query STATS workload."""

import csv
import hashlib
import io
import json
import os
import platform
import re
import subprocess
import sys
from datetime import datetime, timezone
from importlib.metadata import version
from pathlib import Path


MODES = ("postgres", "lero")
TIMEOUT_MS = 30_000_000  # Same per-statement ceiling as the authors' test_script/config.py.
WORKLOAD_SHA = "c7d171c0ff609a8d7c8d715269405953face397769130367ec560c5365f06a08"
EXPLAIN = "EXPLAIN (ANALYZE, TIMING, VERBOSE, COSTS, SUMMARY, FORMAT JSON) "


def atomic_text(path, value):
    temp = path.with_name(path.name + ".tmp")
    with temp.open("w", encoding="utf-8", newline="") as stream:
        stream.write(value)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, path)


def save_json(path, value):
    atomic_text(path, json.dumps(value, indent=2) + "\n")


def psql_run(psql, port, mode, statement):
    flags = (
        f"-c enable_lero={'on' if mode == 'lero' else 'off'} "
        f"-c lero_server_host=127.0.0.1 -c lero_server_port={port} "
        f"-c statement_timeout={TIMEOUT_MS} -c client_min_messages=warning"
    )
    return subprocess.run(
        [psql, "-X", "-w", "-Atq", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose"],
        input=statement, capture_output=True, text=True,
        timeout=TIMEOUT_MS // 1000 + 90,
        env={**os.environ, "PGOPTIONS": flags},
    )


def check_environment(psql, port, repo, results, session):
    query = """SELECT json_build_object(
        'postgres', current_setting('server_version'), 'database', current_database(),
        'cluster_id', (SELECT system_identifier::text FROM pg_control_system()),
        'db_oid', (SELECT oid FROM pg_database WHERE datname=current_database()),
        'tables', (SELECT count(*) FROM pg_tables WHERE schemaname='public'),
        'shared_buffers', current_setting('shared_buffers'), 'work_mem', current_setting('work_mem'),
        'geqo', current_setting('geqo'), 'jit', current_setting('jit'),
        'max_parallel_workers', current_setting('max_parallel_workers'),
        'max_parallel_workers_per_gather', current_setting('max_parallel_workers_per_gather'));"""
    probe = psql_run(psql, port, "postgres", query)
    if probe.returncode:
        raise RuntimeError(probe.stderr.strip())
    db = json.loads(probe.stdout)
    if db["postgres"] != "13.1" or db["database"] != "stats" or db["tables"] != 8:
        raise ValueError(f"Expected PostgreSQL 13.1 with the eight STATS tables. Observed {db}")
    model = repo / "lero/reproduce/stats_pw"
    identity = {
        "protocol": "stats146-single-run-v1", "test_query_sha256": WORKLOAD_SHA,
        "upstream_commit": subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip(),
        "model": "stats_pw", "inference": "CPU", "database_settings": db,
        "model_file_sha256": {name: hashlib.sha256((model / name).read_bytes()).hexdigest()
                              for name in ("nn_weights", "feature_generator", "input_feature_dim")},
        "torch": version("torch"), "numpy": version("numpy"), "joblib": version("joblib"),
        "per_statement_timeout_ms": TIMEOUT_MS, "timed_executions_per_mode": 1,
        "extra_warmup_queries": 0, "order": "even query ID: PostgreSQL first; odd query ID: Lero first",
    }
    path = results / "protocol.json"
    if path.exists() and json.loads(path.read_text()) != identity:
        raise ValueError("Database, model or protocol differs from this checkpoint. For a separate run, set CSI5137_RESULTS_DIR to a new directory.")
    save_json(path, identity)
    save_json(session / "environment.json", {
        "utc_start": datetime.now(timezone.utc).isoformat(), "platform": platform.platform(),
        "python": platform.python_version(), "logical_cpus_available": len(os.sched_getaffinity(0)),
        "protocol": identity,
    })


def measure(psql, port, query_id, sql, mode, position, session):
    row = {"query_id": query_id, "mode": mode, "position": position,
           "session": session.name, "started_utc": datetime.now(timezone.utc).isoformat()}
    try:
        result = psql_run(psql, port, mode, EXPLAIN + sql)
    except subprocess.TimeoutExpired:
        return {**row, "status": "error", "error": "The psql client exceeded the server timeout plus 90 seconds."}
    if result.returncode:
        # A read canceled by the configured statement timeout is a censored observation.
        status = "timeout" if "57014" in result.stderr and "statement timeout" in result.stderr else "error"
        return {**row, "status": status, "error": result.stderr.strip()[-5000:]}
    choice = re.search(r"best plan is (\d+)", result.stderr)
    if mode == "lero" and choice is None:
        return {**row, "status": "error", "error": "No plan selection was reported by the patched Lero optimizer."}
    plan = json.loads(result.stdout)[0]
    return {**row, "status": "ok", "execution_ms": plan["Execution Time"],
            "planning_ms": plan["Planning Time"], "lero_candidate": int(choice.group(1)) if choice else None,
            "explain": plan}


def load_records(raw_dir, queries):
    records = {}
    for name, _ in queries:
        for mode in MODES:
            path = raw_dir / f"{name}.{mode}.json"
            if path.exists():
                row = json.loads(path.read_text())
                if (row["query_id"], row["mode"]) != (name, mode) or row["status"] not in ("ok", "timeout", "error"):
                    raise ValueError(f"Invalid checkpoint in {path}")
                records[name, mode] = {k: v for k, v in row.items() if k != "explain"}
    return records


def write_reports(results, queries, records):
    rows, complete_pairs = [], 0
    totals = dict.fromkeys(MODES, 0.0)
    for name, _ in queries:
        line = {"query_id": name}
        for mode in MODES:
            entry = records.get((name, mode), {})
            line[f"{mode}_status"] = entry.get("status", "pending")
            line[f"{mode}_execution_ms"] = entry.get("execution_ms")
            line[f"{mode}_planning_ms"] = entry.get("planning_ms")
        if all(line[f"{mode}_status"] == "ok" for mode in MODES):
            complete_pairs += 1
            for mode in MODES:
                totals[mode] += line[f"{mode}_execution_ms"]
            line["pg_minus_lero_ms"] = round(line["postgres_execution_ms"] - line["lero_execution_ms"], 4)
        else:
            line["pg_minus_lero_ms"] = None
        rows.append(line)
    complete = complete_pairs == len(queries)
    summary = {
        "paired_queries": complete_pairs, "required_queries": len(queries),
        "successful_executions": sum(row["status"] == "ok" for row in records.values()),
        "required_executions": 2 * len(queries),
        "timed_out": sum(row["status"] == "timeout" for row in records.values()),
        "errors": sum(row["status"] == "error" for row in records.values()),
        "complete": complete,
        "postgres_total_execution_ms": round(totals["postgres"], 3) if complete else None,
        "lero_total_execution_ms": round(totals["lero"], 3) if complete else None,
        "execution_time_reduction_pct": round(100 * (1 - totals["lero"] / totals["postgres"]), 4) if complete else None,
    }
    stream = io.StringIO(newline="")
    writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
    writer.writeheader()
    writer.writerows(rows)
    atomic_text(results / "paired.csv", stream.getvalue())
    save_json(results / "summary.json", summary)
    return summary


def main():
    psql, repo_arg, port, results_arg, session_arg, limit = sys.argv[1:]
    repo, results, session = map(Path, (repo_arg, results_arg, session_arg))
    workload = (repo / "lero/reproduce/test_query/stats.txt").read_bytes()
    if hashlib.sha256(workload).hexdigest() != WORKLOAD_SHA:
        raise ValueError("The STATS test workload differs from the released revision.")
    queries = [line.split("#####", 1) for line in workload.decode().splitlines() if line.strip()]
    if [name for name, _ in queries] != [f"q{i}" for i in range(146)]:
        raise ValueError("Expected 146 ordered query IDs (q0 to q145).")
    raw = results / "raw"
    raw.mkdir(exist_ok=True)
    check_environment(psql, port, repo, results, session)
    records = load_records(raw, queries)
    summary = write_reports(results, queries, records)
    print(f"Starting with {summary['successful_executions']}/292 successful executions.")
    for i, (name, sql) in enumerate(queries[:int(limit)]):
        for position, mode in enumerate(MODES if i % 2 == 0 else MODES[::-1], start=1):
            if records.get((name, mode), {}).get("status") == "ok":
                continue
            print(f"[{i + 1}/146] {name}  {mode}  running...", flush=True)
            row = measure(psql, port, name, sql, mode, position, session)
            save_json(raw / f"{name}.{mode}.json", row)
            records[name, mode] = {k: v for k, v in row.items() if k != "explain"}
            summary = write_reports(results, queries, records)
            if row["status"] == "error":
                raise RuntimeError(f"{name} {mode}: {row['error']}")
            message = f"{row['execution_ms']:.2f} ms" if row["status"] == "ok" else "timed out"
            print(f"  {message}   ({summary['paired_queries']}/146 paired)", flush=True)
    print(f"{summary['paired_queries']}/146 paired. See {results / 'summary.json'}")
    if summary["complete"]:
        print(f"Execution-time reduction: {summary['execution_time_reduction_pct']}%")
    elif int(limit) == len(queries):
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)

#!/usr/bin/env bash
set -euo pipefail
umask 077

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=${CSI5137_WORK_DIR:-"$HOME/csi5137-lero-work"}
results=${CSI5137_RESULTS_DIR:-"$work/full-results"}
limit=146
case "${1-}" in
    --status)
        if [[ -f "$results/summary.json" ]]; then
            cat "$results/summary.json"
        else
            echo "No full-run summary yet. Results directory: $results"
        fi
        exit 0 ;;
    --help)
        echo "Usage: bash run_full.sh [--limit N | --status]"; exit 0 ;;
    --limit)
        if [[ $# != 2 || ! $2 =~ ^[1-9][0-9]{0,2}$ ]] || (( $2 > 146 )); then
            echo "Use --limit with a number from 1 to 146." >&2; exit 2
        fi
        limit=$2 ;;
    '') ;;
    *) echo "Usage: bash run_full.sh [--limit N | --status]" >&2; exit 2 ;;
esac

if [[ ! -x "$work/pgsql/bin/pg_ctl" || ! -x "$work/venv/bin/python" || ! -f "$work/pgdata/PG_VERSION" || ! -f "$work/db-password" ]]; then
    echo "The starter's PostgreSQL installation, database and Python environment are needed in $work." >&2
    exit 1
fi
work=$(cd "$work" && pwd -P)
repo="$work/Lero-on-PostgreSQL"
pgbin="$work/pgsql/bin"
py="$work/venv/bin/python"
expected_commit=c22591ea962763d3eac11b56fc231a636ca337b6
[[ $(git -C "$repo" rev-parse HEAD) == "$expected_commit" ]] || { echo "Unexpected Lero revision." >&2; exit 1; }

# Use the same lock as the starter, so a pilot and a full run cannot share this cluster simultaneously.
exec 9>"$work/pilot.lock"
flock -n 9 || { echo "A project run is already active. Use --status to check it." >&2; exit 1; }
mkdir -p "$results/sessions"
results=$(cd "$results" && pwd -P)
session_dir=$(mktemp -d "$results/sessions/$(date +%Y%m%d-%H%M%S)-XXXXXX")
free_port() {
    "$py" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
export PGHOST=127.0.0.1 PGUSER=postgres PGDATABASE=stats PGPORT PGPASSWORD
PGPORT=$(free_port)
PGPASSWORD=$(<"$work/db-password")
pgopts="-p $PGPORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c shared_buffers=256MB"
pgopts+=" -c geqo=off -c max_parallel_workers=0 -c max_parallel_workers_per_gather=0"
"$pgbin/pg_ctl" -D "$work/pgdata" -l "$session_dir/postgres.log" -o "$pgopts" -w start 9>&-
model_pid=''
stop_services() {
    if [[ -n "$model_pid" ]]; then
        kill "$model_pid" 2>/dev/null || true
        wait "$model_pid" 2>/dev/null || true
    fi
    "$pgbin/pg_ctl" -D "$work/pgdata" -w -m fast stop
}
trap stop_services EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lero_port=$(free_port)
cat > "$session_dir/server.conf" <<EOF
[lero]
ListenOn = 127.0.0.1
Port = $lero_port
ModelPath = $repo/lero/reproduce/stats_pw
EOF
(
    cd "$session_dir"
    export CUDA_VISIBLE_DEVICES='' OMP_NUM_THREADS=1 MKL_NUM_THREADS=1
    exec "$py" -u "$repo/lero/server.py"
) 9>&- > "$session_dir/lero.log" 2>&1 &
model_pid=$!
for ((i=0; i<180; i++)); do
    if grep -Fq 'swing_factor_step' "$session_dir/lero.log"; then break; fi
    if ! kill -0 "$model_pid" 2>/dev/null; then break; fi
    sleep 0.5
done
if ! grep -Fq "Load model $repo/lero/reproduce/stats_pw" "$session_dir/lero.log" || ! grep -Fq 'swing_factor_step' "$session_dir/lero.log"; then
    cat "$session_dir/lero.log" >&2
    exit 1
fi
echo "Results: $results"
"$py" -u "$script_dir/measure_full.py" "$pgbin/psql" "$repo" "$lero_port" "$results" "$session_dir" "$limit"

#!/usr/bin/env bash
set -euo pipefail
umask 077

work=${CSI5137_WORK_DIR:-"$HOME/csi5137-lero-work"}
mkdir -p "$work"
work=$(cd "$work" && pwd -P)
repo="$work/Lero-on-PostgreSQL"
commit=c22591ea962763d3eac11b56fc231a636ca337b6
pgbin="$work/pgsql/bin"
py="$work/venv/bin/python"
python_bin=${CSI5137_PYTHON:-python3}

# All databases, binaries and logs belong to this project directory.
exec 9>"$work/pilot.lock"
flock -n 9 || { echo "Another process is using $work" >&2; exit 1; }
"$python_bin" -c 'import sys; sys.exit(0 if (3, 10) <= sys.version_info[:2] <= (3, 12) else "Use Python 3.10, 3.11, or 3.12 with the pinned packages for this project.")'

if [[ ! -d "$repo" ]]; then
    echo "Downloading the paper authors' repository..."
    clone_dir=$(mktemp -d "$work/checkout-XXXXXX")
    git -C "$clone_dir" init -q
    git -C "$clone_dir" fetch -q --depth 1 https://github.com/AlibabaIncubator/Lero-on-PostgreSQL.git "$commit"
    git -C "$clone_dir" checkout -q --detach FETCH_HEAD
    mv "$clone_dir" "$repo"
fi
[[ $(git -C "$repo" rev-parse HEAD) == "$commit" ]] || { echo "Unexpected Lero revision in $repo" >&2; exit 1; }

if [[ ! -f "$work/build-complete" ]]; then
    echo "Building PostgreSQL 13.1 with the Lero patch. See $work/build.log"
    archive=postgresql-13.1.tar.bz2
    checksum=12345c83b89aa29808568977f5200d6da00f88a035517f925293355432ffe61f
    build_dir=$(mktemp -d "$work/build-XXXXXX")
    curl -fsSL --retry 3 "https://ftp.postgresql.org/pub/source/v13.1/$archive" -o "$build_dir/$archive"
    (
        set -e
        cd "$build_dir"
        printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check
        tar -xjf "$archive"
        cd postgresql-13.1
        git apply --whitespace=nowarn "$repo/0001-init-lero.patch"
        ./configure CC=gcc --prefix="$work/pgsql" --without-readline
        make_opts=()
        # GCC 14 promoted diagnostics in the original C patch to errors.
        if (( $(gcc -dumpversion | cut -d. -f1) >= 14 )); then
            make_opts+=(COPT=-fpermissive)
        fi
        make -j4 "${make_opts[@]}"
        make install
    ) > "$work/build.log" 2>&1
    touch "$work/build-complete"
fi

if [[ ! -f "$work/python-complete" ]]; then
    echo "Installing the CPU build of PyTorch and model dependencies..."
    "$python_bin" -m venv "$work/venv"
    "$py" -m pip install 'numpy==1.26.4' 'joblib==1.4.2'
    "$py" -m pip install --index-url https://download.pytorch.org/whl/cpu 'torch==2.6.0+cpu'
    touch "$work/python-complete"
fi

data="$work/pgdata"
pwfile="$work/db-password"
if [[ ! -f "$data/PG_VERSION" ]]; then
    init_dir=$(mktemp -d "$work/cluster-XXXXXX")
    "$py" -c 'import secrets; print(secrets.token_urlsafe(32))' > "$pwfile"
    "$pgbin/initdb" -D "$init_dir" -U postgres --no-locale --encoding=UTF8 \
        --auth-local=peer --auth-host=scram-sha-256 --pwfile="$pwfile" > "$work/initdb.log"
    mv "$init_dir" "$data"
fi

free_port() {
    "$py" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
mkdir -p "$work/results"
out=$(mktemp -d "$work/results/$(date +%Y%m%d-%H%M%S)-XXXXXX")
export PGHOST=127.0.0.1 PGUSER=postgres PGDATABASE=stats
PGPORT=$(free_port)
export PGPORT
export PGPASSWORD
PGPASSWORD=$(<"$pwfile")
pgopts="-p $PGPORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c shared_buffers=256MB"
pgopts+=" -c geqo=off -c max_parallel_workers=0 -c max_parallel_workers_per_gather=0"
"$pgbin/pg_ctl" -D "$data" -l "$out/postgres.log" -o "$pgopts" -w start
stop_services() {
    "$pgbin/pg_ctl" -D "$data" -w -m fast stop
}
trap stop_services EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

psql=("$pgbin/psql" -X -w -v ON_ERROR_STOP=1 -Atq)
if [[ -z $("${psql[@]}" -d postgres -c "SELECT 1 FROM pg_roles WHERE rolname='root'") ]]; then
    # The authors' SQL dump assigns table ownership to a role named root.
    "${psql[@]}" -d postgres -c 'CREATE ROLE root NOLOGIN'
fi
if [[ -z $("${psql[@]}" -d postgres -c "SELECT 1 FROM pg_database WHERE datname='stats'") ]]; then
    "$pgbin/createdb" --maintenance-db=postgres stats
fi
if [[ $("${psql[@]}" -c "SELECT to_regclass('public.votes') IS NULL") == 't' ]]; then
    echo "Importing the eight STATS tables and updating database statistics..."
    "${psql[@]}" -1 -f "$repo/lero/reproduce/stats_db.sql" -c 'ANALYZE' > "$out/import.log"
fi

echo "STATS database configured in $work"

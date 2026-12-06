# CSI5137 Project 2 — Reproducing Lero on STATS

This experiment compares the execution time of 146 STATS queries on PostgreSQL 13.1 with Lero enabled and disabled. Both runs use the same patched PostgreSQL instance. Lero uses the authors' pretrained `stats_pw` model on CPU.

## 1. Prepare the environment

Use Linux with Bash and Python 3.12. On a distribution using APT:

```bash
sudo apt update
sudo apt install -y build-essential git wget bzip2 gzip libreadline-dev zlib1g-dev python3-venv
```

Download or clone this submission and open a terminal in the directory containing this README, the four Python files, and `server.conf`. Keep this terminal open through step 5.

```bash
submission="$PWD"
work="$HOME/csi5137-reproduction"
mkdir -p "$work"
cd "$work"
git clone https://github.com/AlibabaIncubator/Lero-on-PostgreSQL.git
repo="$work/Lero-on-PostgreSQL"
git -C "$repo" checkout --detach c22591ea962763d3eac11b56fc231a636ca337b6
```

The [authors' repository at this revision](https://github.com/AlibabaIncubator/Lero-on-PostgreSQL/tree/c22591ea962763d3eac11b56fc231a636ca337b6/lero/reproduce) supplies the STATS database dump (`stats_db.sql`), test workload (`test_query/stats.txt`), and pretrained model (`stats_pw/`).

The submission includes the compressed database dump in `data/stats_db.sql.gz` and the 146 test queries in `data/stats.txt`.

## 2. Build PostgreSQL with the Lero patch

```bash
cd "$work"
wget https://ftp.postgresql.org/pub/source/v13.1/postgresql-13.1.tar.bz2
tar -xjf postgresql-13.1.tar.bz2
cd postgresql-13.1
git apply "$repo/0001-init-lero.patch"
./configure --prefix="$work/pgsql"
make -j4 && make install
"$work/pgsql/bin/postgres" --version
```

The version check should print `postgres (PostgreSQL) 13.1`.

## 3. Create the STATS database

Run these commands as your regular Linux user. For a fresh installation, initialize the cluster once and choose a password for the database user `postgres`.

```bash
export PATH="$work/pgsql/bin:$PATH"
export PGDATA="$work/pgdata" PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres
initdb -D "$PGDATA" -U postgres --encoding=UTF8 --no-locale \
  --auth-local=peer --auth-host=scram-sha-256 --pwprompt
pg_ctl -D "$PGDATA" -l "$work/postgres.log" \
  -o "-p 55432 -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c geqo=off -c max_parallel_workers=0 -c max_parallel_workers_per_gather=0" \
  -w start
```

The dump assigns table ownership to a role named `root`. Create that role, import the data, and check that all eight tables are present.

```bash
psql -d postgres -c 'CREATE ROLE root NOLOGIN'
createdb stats
gzip -dc "$submission/data/stats_db.sql.gz" > "$work/stats_db.sql" &&
psql -X -v ON_ERROR_STOP=1 -1 -d stats \
  -f "$work/stats_db.sql" -c 'ANALYZE' > "$work/stats-import.log"
psql -d stats -c '\dt public.*'
```

## 4. Configure the model and test programs

```bash
python3 -m venv "$work/.venv"
source "$work/.venv/bin/activate"
python -m pip install numpy==1.26.4 joblib==1.4.2 psycopg2-binary==2.9.13
python -m pip install 'torch==2.6.0+cpu' --index-url https://download.pytorch.org/whl/cpu

cp "$submission"/{config.py,utils.py,test.py,test_pg.py} "$repo/lero/test_script/"
cp "$submission/server.conf" "$repo/lero/server.conf"
cp "$submission/data/stats.txt" "$repo/lero/reproduce/test_query/stats.txt"
echo "$PGDATA"
```

In `lero/test_script/config.py`, set `PG_DB_PATH` to the absolute path printed above. Check that `DB = "stats"`, `USER = "postgres"`, and `PORT = 55432`. Enter your database password when prompted. In `lero/server.conf`, verify that `ModelPath = ./reproduce/stats_pw` is uncommented and that the model service uses port `14567`.

## 5. Start Lero — terminal 1

```bash
cd "$repo/lero"
CUDA_VISIBLE_DEVICES='' python -u server.py
```

Wait for `Load model ./reproduce/stats_pw` and leave this terminal running.

## 6. Run the workload — terminal 2

Open a second Linux terminal. Run the commands from the authors' test directory so that relative paths resolve correctly. For fresh timings, use empty history directories. If you have run the tests before, move the existing `log/query_latency` and `log/query_latency_pg` directories aside first.

```bash
work="$HOME/csi5137-reproduction"
source "$work/.venv/bin/activate"
cd "$work/Lero-on-PostgreSQL/lero/test_script"
queries=../reproduce/test_query/stats.txt
results=$(mktemp -d "$work/stats-results-XXXXXX")
mkdir -p log/query_latency log/query_latency_pg
echo "$results"

python -u test.py --query_path "$queries" --output_query_latency_file "$results/lero.test"
```

After the Lero run finishes, run the PostgreSQL baseline in the same terminal:

```bash
python -u test_pg.py --query_path "$queries" --output_query_latency_file "$results/postgres.test"
```

Each program should read 146 queries. The baseline uses the same measurement code with `enable_lero` set to `False` and a separate history directory.

## 7. Verify and compare results

For a fresh run, use the files in `$results`. To verify the submitted measurements instead, set `results` to the absolute path of this submission's `result/` directory and use `lero-complete.test` as the Lero filename. In the submitted run, q57 was interrupted and rerun separately. Its successful measurement appears once in `lero-complete.test`.

```bash
python - "$results" <<'PY'
import json
import math
import sys
from pathlib import Path

directory = Path(sys.argv[1])
def total(filename):
    times = {}
    for line in (directory / filename).read_text().splitlines():
        query, payload = line.split("#####", 1)
        ms = json.loads(payload)[0]["Execution Time"]
        if query in times or not math.isfinite(ms) or ms < 0:
            raise ValueError(f"Duplicate query or invalid timing: {query}")
        times[query] = ms
    if set(times) != {f"q{i}" for i in range(146)}:
        raise ValueError(f"Incomplete or unexpected workload in {filename}")
    return sum(times.values()) / 60000

lero_file = "lero-complete.test" if (directory / "lero-complete.test").exists() else "lero.test"
pg = total("postgres.test")
lero = total(lero_file)
print(f"PostgreSQL: {pg:.2f} min")
print(f"Lero: {lero:.2f} min")
print(f"Execution time reduction: {100 * (1 - lero / pg):.2f}%")
PY
```

The submitted run totaled **97.01 minutes for PostgreSQL** and **52.89 minutes for Lero**, a **45.48% reduction** across all 146 queries. These totals sum PostgreSQL's reported execution time and exclude planning time.

When finished, press Ctrl+C in terminal 1 to stop Lero. In terminal 2, stop the project database:

```bash
"$work/pgsql/bin/pg_ctl" -D "$work/pgdata" -m fast -w stop
```

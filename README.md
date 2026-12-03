# Running the Lero STATS benchmark

## Environment

Linux with Bash and Python 3.10–3.12. The benchmark uses PostgreSQL 13.1 with the Lero patch and runs the pretrained model on the CPU.

## Setup

On Linux distributions that use APT, install the build dependencies:

```bash
sudo apt update
sudo apt install -y build-essential git curl ca-certificates bzip2 zlib1g-dev python3-venv unzip util-linux
```

Extract the package and enter the project directory:

```bash
unzip CSI5137_Lero_Linux.zip
cd CSI5137_Lero_Linux
```

For a new installation, run setup once as your regular user. It downloads Lero, builds PostgreSQL, installs the Python packages, and imports the STATS database into the project workspace at `~/csi5137-lero-work`. If this workspace is already configured, skip this command.

```bash
bash setup.sh
```

## Run

From the project directory, run all 146 queries with PostgreSQL and Lero:

```bash
bash run_full.sh
```

Results are saved in `~/csi5137-lero-work/full-results/`: `paired.csv` contains per-query timings and `summary.json` contains workload totals.

# Airflow Setup

A ready-to-run, Docker Compose based **Apache Airflow 3.2** stack using the
**CeleryExecutor**, built for both local development and small production
deployments. It ships a custom image with a data-engineering toolbox —
**dlt** for ingestion, **dbt** (+ Cosmos) for transformations, pandas/polars/DuckDB
for dataframes, boto3/MinIO for storage and PDF tooling.

> **Upgrading an existing Airflow 2.11 deployment of this repo?**
> Follow [MIGRATION.md](MIGRATION.md) — it covers the Airflow upgrade, the
> required Postgres 13 → 16 move, and rollback.

---

## Table of contents

- [Stack](#stack)
- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Project structure](#project-structure)
- [Configuration](#configuration)
- [Included libraries](#included-libraries)
- [Using dlt and dbt](#using-dlt-and-dbt)
- [Adding Python dependencies](#adding-python-dependencies)
- [Writing DAGs](#writing-dags)
- [Useful commands](#useful-commands)
- [Troubleshooting](#troubleshooting)
- [Production checklist](#production-checklist)

---

## Stack

| Component        | Version / Image                          | Role                                         |
| ---------------- | ---------------------------------------- | -------------------------------------------- |
| Apache Airflow   | `apache/airflow:3.2.2-python3.12`        | Orchestrator (custom-built image)            |
| Executor         | CeleryExecutor                           | Distributes tasks to workers                 |
| Auth manager     | FAB (`apache-airflow-providers-fab`)     | Users/roles stored in the metadata DB        |
| Metadata DB      | `postgres:16`                            | Airflow metadata + Celery results            |
| Broker           | `redis:7.2-bookworm`                     | Celery message broker                        |
| Flower (opt.)    | same Airflow image                       | Celery monitoring UI                         |

Default timezone: **America/Sao_Paulo**. New DAGs start **paused**, and the
example DAGs are **disabled**.

## Architecture

```
                 ┌───────────────────┐
  browser ───▶   │ airflow-apiserver │ :8080  UI + REST API + Execution API
                 └─────────┬─────────┘
                           │  ▲
                           │  │ Execution API (task state, XComs, connections)
 ┌───────────────────┐     │  │      ┌──────────────────┐
 │ airflow-scheduler │     │  └──────┤  airflow-worker  │ (Celery)
 └─────────┬─────────┘     │         └────────▲─────────┘
           │               │                  │
 ┌─────────┴─────────┐     │                  │
 │ airflow-dag-      │     ▼                  │
 │ processor         ├──▶ postgres     redis ─┘
 └───────────────────┘   (metadata)   (broker)
           ┌───────────────────┐
           │ airflow-triggerer │
           └───────────────────┘
```

- **api-server** replaces the 2.x webserver and also serves the Execution API
  that workers use — tasks no longer connect to the metadata database directly.
- **dag-processor** parses DAG files in its own service (no longer inside the scheduler).
- **airflow-init** runs once on startup: it migrates the database, creates the
  admin user and fixes folder ownership, then exits. All other Airflow services
  wait for it, and for Postgres and Redis to be healthy.

## Prerequisites

- Docker Engine 20.10+ and Docker Compose v2 (`docker compose`)
- At least **4 GB RAM**, **2 CPUs** and **10 GB** free disk for Docker
  (`airflow-init` warns you if any of these are missing)
- Linux/macOS/WSL2

## Quick start

```bash
git clone https://github.com/VicourtBitt/airflow_setup.git
cd airflow_setup
```

Create the folders Airflow mounts, so they are owned by your user and not by root:

```bash
mkdir -p ./dags ./logs ./plugins ./config
```

Create your `.env` from the template:

```bash
cp .env.example .env
```

Fill it in — `AIRFLOW_UID` with the output of `id -u`, then generate the secrets:

```bash
python3 -c "from cryptography.fernet import Fernet; print('FERNET_KEY=' + Fernet.generate_key().decode())"
```

```bash
python3 -c "import secrets; print('AIRFLOW__API__SECRET_KEY=' + secrets.token_urlsafe(32)); print('AIRFLOW__API_AUTH__JWT_SECRET=' + secrets.token_urlsafe(32))"
```

> No `cryptography` locally? Any 32-byte url-safe base64 string works as a
> Fernet key, e.g. `openssl rand -base64 32 | tr '+/' '-_'`.

Build the image and initialise the database (first run only):

```bash
docker compose build
```

```bash
docker compose up airflow-init
```

Start the whole stack:

```bash
docker compose up -d
```

Open **http://localhost:8080** and log in with `airflow` / `airflow`
(change `_AIRFLOW_WWW_USER_USERNAME` / `_AIRFLOW_WWW_USER_PASSWORD` in `.env`
**before** the first `airflow-init`).

Optional — start Flower (Celery monitoring) on **http://localhost:5555**:

```bash
docker compose --profile flower up -d
```

## Project structure

```
.
├── Dockerfile            # Custom image: Airflow 3.2.2 + system libs + Python deps (with constraints) + dbt venv
├── docker-compose.yml    # Full Celery stack (api-server, scheduler, dag-processor, worker, triggerer, ...)
├── requirements.txt      # Extra Python packages and providers for the Airflow environment
├── requirements-dbt.txt  # dbt-core + adapters, installed in a separate virtualenv
├── .env.example          # Template for .env (UID + secrets) — .env itself is git-ignored
├── MIGRATION.md          # Upgrade guide from the Airflow 2.11 version of this repo
├── config/
│   └── airflow.cfg       # Non-default Airflow settings (mounted into the containers)
├── dags/                 # Your DAGs (mounted, hot-reloaded)
│   ├── get_decorators.py   # Example using the TaskFlow API (@dag / @task)
│   └── get_dependencies.py # Example using classic operators + a connection lookup
├── plugins/              # Custom plugins (created on first run)
└── logs/                 # Task and component logs (git-ignored)
```

## Configuration

Configuration is resolved in this order (highest wins):

1. `AIRFLOW__<SECTION>__<KEY>` environment variables (`docker-compose.yml` and `.env`)
2. `config/airflow.cfg` (pointed to by `AIRFLOW_CONFIG`)
3. Airflow built-in defaults

Where things live:

| What                                   | Where                    |
| -------------------------------------- | ------------------------ |
| Secrets (Fernet key, API secret, JWT)  | `.env`                   |
| Infrastructure wiring (DB, broker, executor, Execution API URL) | `docker-compose.yml` |
| Behaviour (timezone, paused-at-creation, parsing intervals, auth manager) | `config/airflow.cfg` |

To see every effective value:

```bash
docker compose run --rm airflow-cli airflow config list
```

## Included libraries

Everything below is baked into the image. The **main Airflow environment** is
installed with the official Airflow constraints file; **dbt** gets its own
virtualenv so its pins never clash with Airflow's.

| Category                 | Packages                                                      | Environment        |
| ------------------------ | ------------------------------------------------------------- | ------------------ |
| Airflow providers        | `http`, `amazon`, `postgres`, `common-sql`, `standard`, `fab`, `celery` | Airflow            |
| Ingestion / ELT          | `dlt[duckdb,postgres,filesystem,parquet]`                     | Airflow            |
| dbt orchestration        | `astronomer-cosmos` (renders dbt models as Airflow tasks)     | Airflow            |
| Transformations          | `dbt-core`, `dbt-postgres`, `dbt-duckdb`                      | `/opt/airflow/dbt_venv` |
| Dataframes / analytics   | `pandas`, `numpy`, `polars`, `duckdb`, `pyarrow`, `tables`    | Airflow            |
| Data quality             | `pandera`                                                     | Airflow            |
| Storage / DB / HTTP      | `psycopg2-binary`, `boto3`, `s3fs`, `minio`, `requests`, `lxml`, `openpyxl` | Airflow |
| Reports / PDF / images   | `weasyprint`, `matplotlib`, `pillow`, `pypdf`                 | Airflow            |

Versions verified with this image (`pip check` clean in both environments):

| Package | Version | | Package | Version |
| --- | --- | --- | --- | --- |
| apache-airflow | 3.2.2 | | dbt-core | 1.12.7 |
| dlt | 1.32.0 | | dbt-postgres | 1.11.0 |
| astronomer-cosmos | 1.16.0 | | dbt-duckdb | 1.11.1 |
| pandas | 2.3.3 | | duckdb (dbt venv) | 2.0.1 |
| polars | 1.40.1 | | duckdb (Airflow) | 1.5.6 |
| pyarrow | 24.0.0 | | SQLAlchemy | 2.0.49 |

> A DAG that loads data with dlt and then runs dbt models through Cosmos was
> run end-to-end on this stack (CeleryExecutor). DuckDB files written by dbt
> are readable from the Airflow environment.

## Using dlt and dbt

**dlt** runs in the Airflow environment, so call it straight from a task:

```python
import dlt
from airflow.sdk import task


@task
def load_orders():
    pipeline = dlt.pipeline(
        pipeline_name="orders",
        destination="postgres",  # or "duckdb", "filesystem" (S3/MinIO), ...
        dataset_name="raw",
    )
    pipeline.run(fetch_orders(), table_name="orders")  # fetch_orders: your generator
```

dlt reads destination credentials from environment variables, e.g.
`DESTINATION__POSTGRES__CREDENTIALS=postgresql://user:pass@host:5432/db`.

**dbt** lives in `/opt/airflow/dbt_venv` (exported as `DBT_VENV_PATH`). Put
your dbt project under `dags/dbt/<project>` so it is mounted into every
container, then either call the binary directly:

```python
# from airflow.providers.standard.operators.bash import BashOperator
BashOperator(
    task_id="dbt_build",
    bash_command="$DBT_VENV_PATH/bin/dbt build --project-dir /opt/airflow/dags/dbt/my_project --profiles-dir /opt/airflow/dags/dbt/my_project",
)
```

or let **Cosmos** turn each dbt model into its own Airflow task (with retries,
lineage and per-model logs):

```python
import os
from cosmos import DbtTaskGroup, ProjectConfig, ProfileConfig, ExecutionConfig

DBT_PROJECT = "/opt/airflow/dags/dbt/my_project"

transform = DbtTaskGroup(
    group_id="transform",
    project_config=ProjectConfig(DBT_PROJECT),
    profile_config=ProfileConfig(
        profile_name="my_project",
        target_name="prod",
        profiles_yml_filepath=f"{DBT_PROJECT}/profiles.yml",
    ),
    execution_config=ExecutionConfig(
        dbt_executable_path=f"{os.environ['DBT_VENV_PATH']}/bin/dbt",
    ),
)
```

Need another warehouse? Add its adapter (`dbt-snowflake`, `dbt-bigquery`,
`dbt-redshift`, ...) to `requirements-dbt.txt` and rebuild.

## Adding Python dependencies

1. Add the package to `requirements.txt` — or to `requirements-dbt.txt` for
   dbt adapters/packages.
2. If it needs OS libraries, add them to the `apt-get install` line in the `Dockerfile`.
3. Rebuild and restart:

```bash
docker compose build && docker compose up -d
```

The image installs everything with the **official Airflow 3.2.2 constraints
file**, so packages that Airflow also uses (pandas, boto3, psycopg2, ...) get
versions tested with this Airflow release. If you pin a version that conflicts
with the constraints, the build fails — drop the pin or pick the constrained one.

> Avoid `_PIP_ADDITIONAL_REQUIREMENTS` for anything beyond quick tests: it
> reinstalls packages on every container start.

## Writing DAGs

Drop `.py` files into `./dags`. The dag-processor lists the folder every 60 s
and new DAGs appear **paused** — unpause them in the UI or with
`airflow dags unpause <dag_id>`.

Use the Airflow 3 **Task SDK** imports:

```python
from airflow.sdk import dag, task, DAG, BaseHook, Variable
from airflow.providers.standard.operators.python import PythonOperator
from airflow.providers.standard.operators.bash import BashOperator
```

Two styles are included as references, both scheduled with `0 */4 * * *`:

- **TaskFlow API** — `dags/get_decorators.py`
- **Classic operators** — `dags/get_dependencies.py`

Check your DAGs for Airflow 3 incompatibilities with Ruff:

```bash
ruff check --preview --select AIR dags/
```

## Useful commands

Call the REST API (v2, JWT auth — basic auth is not supported in Airflow 3):

```bash
TOKEN=$(curl -s -X POST http://localhost:8080/auth/token -H 'Content-Type: application/json' -d '{"username":"airflow","password":"airflow"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
```

```bash
curl -H "Authorization: Bearer $TOKEN" http://localhost:8080/api/v2/dags
```

Run any Airflow CLI command:

```bash
docker compose run --rm airflow-cli airflow dags list
```

Follow the logs of a service:

```bash
docker compose logs -f airflow-scheduler
```

Check which packages are installed in the image:

```bash
docker compose exec airflow-worker pip freeze
```

Stop everything (keeps the database volume):

```bash
docker compose down
```

Stop everything **and wipe the database** (destructive):

```bash
docker compose down --volumes --remove-orphans
```

## Troubleshooting

### `required variable FERNET_KEY is missing a value`

You don't have a `.env` yet, or one of the secrets is empty. See
[Quick start](#quick-start).

### Permission errors (`Permission denied` on `logs/`, `dags/`, ...)

The mounted folders were created by Docker as **root**. Give them back to your user:

```bash
sudo chown -R "$(id -u)" .
```

Then make sure `AIRFLOW_UID` in `.env` matches the output of `id -u`.

### Tasks fail with `Invalid auth token` / `Signature verification failed`

All Airflow services must share the same `AIRFLOW__API_AUTH__JWT_SECRET`. It is
read from `.env`; recreate the containers after changing it:

```bash
docker compose up -d --force-recreate
```

### A service keeps restarting

```bash
docker compose ps
```

```bash
docker compose logs airflow-init
```

`airflow-init` must finish with exit code `0`; most start-up failures come from
it (DB unreachable, low resources, permissions).

### A DAG doesn't show up

```bash
docker compose run --rm airflow-cli airflow dags list-import-errors
```

## Production checklist

- [ ] Unique `FERNET_KEY`, `AIRFLOW__API__SECRET_KEY` and `AIRFLOW__API_AUTH__JWT_SECRET` in `.env` (never committed)
- [ ] Change the default `airflow` / `airflow` admin credentials
- [ ] Change the default Postgres credentials and avoid exposing it publicly
- [ ] Put the api-server behind a reverse proxy with TLS
- [ ] Back up the `postgres-16-db-volume` regularly
- [ ] Pin the non-Airflow packages you depend on (dlt, dbt, polars, ...) for reproducible builds
- [ ] Consider a secrets backend (e.g. AWS Secrets Manager) for connections

## License

No license has been defined yet. Add a `LICENSE` file if you intend others to reuse this setup.

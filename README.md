# Airflow Setup

A ready-to-run, Docker Compose based **Apache Airflow 2.11** stack using the
**CeleryExecutor**, built for both local development and small production
deployments. It ships a custom image with common data-engineering libraries
(pandas, pyarrow, boto3/MinIO, PDF tooling) and the system libraries they need.

> Looking for **Airflow 3.2**? See the `migration/airflow-3.2` branch and its
> `MIGRATION.md` for the upgraded stack and a step-by-step upgrade guide.

---

## Table of contents

- [Stack](#stack)
- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Project structure](#project-structure)
- [Configuration](#configuration)
- [Adding Python dependencies](#adding-python-dependencies)
- [Writing DAGs](#writing-dags)
- [Useful commands](#useful-commands)
- [Troubleshooting](#troubleshooting)
- [Production checklist](#production-checklist)

---

## Stack

| Component        | Version / Image                          | Role                                   |
| ---------------- | ---------------------------------------- | -------------------------------------- |
| Apache Airflow   | `apache/airflow:2.11.0-python3.10`       | Orchestrator (custom-built image)      |
| Executor         | CeleryExecutor                           | Distributes tasks to workers           |
| Metadata DB      | `postgres:13`                            | Airflow metadata + Celery results      |
| Broker           | `redis:7.2-bookworm`                     | Celery message broker                  |
| Flower (opt.)    | same Airflow image                       | Celery monitoring UI                   |

Default timezone: **America/Sao_Paulo**. New DAGs start **paused**, and the
example DAGs are **disabled**.

## Architecture

```
                ┌──────────────────┐
  browser ───▶  │ airflow-webserver│ :8080
                └────────┬─────────┘
                         │
 ┌──────────────────┐    │    ┌──────────────────┐
 │ airflow-scheduler├────┼────┤ airflow-triggerer│
 └────────┬─────────┘    │    └──────────────────┘
          │              │
          ▼              ▼
   ┌────────────┐  ┌────────────┐      ┌──────────────────┐
   │   redis    │  │  postgres  │◀─────┤  airflow-worker  │ (Celery)
   │  (broker)  │  │ (metadata) │      └──────────────────┘
   └────────────┘  └────────────┘
          ▲                                   │
          └───────────────────────────────────┘
```

`airflow-init` runs once on startup: it migrates the database, creates the
admin user and fixes folder ownership, then exits. All other Airflow services
wait for it to complete successfully.

## Prerequisites

- Docker Engine 20.10+ and Docker Compose v2 (`docker compose`)
- At least **4 GB RAM**, **2 CPUs** and **10 GB** free disk for Docker
  (`airflow-init` warns you if any of these are missing)
- Linux/macOS/WSL2. On Linux, your user ID matters — see
  [Troubleshooting](#permission-errors-unable-to-handle-processor-permission-denied)

## Quick start

```bash
git clone https://github.com/VicourtBitt/airflow_setup.git
cd airflow_setup
```

Create the folders Airflow mounts, so they are owned by your user and not by root:

```bash
mkdir -p ./dags ./logs ./plugins ./config
```

Create a `.env` file with your user ID:

```bash
echo "AIRFLOW_UID=$(id -u)" > .env
```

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
(override with `_AIRFLOW_WWW_USER_USERNAME` / `_AIRFLOW_WWW_USER_PASSWORD` in `.env`).

Optional — start Flower (Celery monitoring) on **http://localhost:5555**:

```bash
docker compose --profile flower up -d
```

## Project structure

```
.
├── Dockerfile            # Custom image: Airflow 2.11 + system libs + requirements.txt
├── docker-compose.yml    # Full Celery stack (webserver, scheduler, worker, triggerer, ...)
├── requirements.txt      # Extra Python packages baked into the image
├── config/
│   └── airflow.cfg       # Airflow configuration (mounted into the containers)
├── dags/                 # Your DAGs (mounted, hot-reloaded)
│   ├── get_decorators.py   # Example using the TaskFlow API (@dag / @task)
│   └── get_dependencies.py # Example using classic operators + a connection lookup
├── plugins/              # Custom plugins (created on first run)
└── logs/                 # Task and component logs (git-ignored)
```

## Configuration

Configuration is resolved in this order (highest wins):

1. `AIRFLOW__<SECTION>__<KEY>` environment variables in `docker-compose.yml`
2. `config/airflow.cfg` (pointed to by `AIRFLOW_CONFIG`)
3. Airflow built-in defaults

The most relevant settings already defined in `docker-compose.yml`:

| Variable                                         | Value                       |
| ------------------------------------------------ | --------------------------- |
| `AIRFLOW__CORE__EXECUTOR`                        | `CeleryExecutor`            |
| `AIRFLOW__DATABASE__SQL_ALCHEMY_CONN`            | Postgres `airflow_prd` DB   |
| `AIRFLOW__CORE__DEFAULT_TIMEZONE`                | `America/Sao_Paulo`         |
| `AIRFLOW__CORE__DAGS_ARE_PAUSED_AT_CREATION`     | `true`                      |
| `AIRFLOW__CORE__LOAD_EXAMPLES`                   | `false`                     |
| `AIRFLOW__SCHEDULER__DAG_DIR_LIST_INTERVAL`      | `60` s (new DAG files)      |
| `AIRFLOW__SCHEDULER__MIN_FILE_PROCESS_INTERVAL`  | `30` s (re-parse DAG files) |
| `AIRFLOW__API__AUTH_BACKENDS`                    | basic auth + session        |

## Adding Python dependencies

1. Add the package to `requirements.txt` (pin versions for production).
2. If it needs OS libraries, add them to the `apt-get install` line in the `Dockerfile`.
3. Rebuild and restart:

```bash
docker compose build && docker compose up -d
```

> Avoid `_PIP_ADDITIONAL_REQUIREMENTS` for anything beyond quick tests: it
> reinstalls packages on every container start.

## Writing DAGs

Drop `.py` files into `./dags`. The scheduler lists the folder every 60 s and
new DAGs appear **paused** — unpause them in the UI or with
`airflow dags unpause <dag_id>`.

Two styles are included as references:

- **TaskFlow API** — `dags/get_decorators.py`
- **Classic operators** — `dags/get_dependencies.py` (`PythonOperator`,
  `BashOperator`, `BaseHook.get_connection`)

Both are scheduled with the cron expression `0 */4 * * *` (every 4 hours).

## Useful commands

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

### Permission errors (`unable to handle processor`, `Permission denied`)

This usually means the mounted folders (`logs/`, `dags/`, `plugins/`,
`config/`) were created by Docker as **root**, while the Airflow processes run
as UID `1000` and can't write to them. Give the folders back to your user:

```bash
sudo chown -R "$(id -u)" .
```

Also make sure your UID matches the one the containers run as:

```bash
id -u
```

`docker-compose.yml` currently runs Airflow as UID **1000** (`user: "1000"` and
`AIRFLOW_UID: 1000`). If `id -u` prints something else, change both values (or
the `AIRFLOW_UID` in your `.env`) so they match.

### Known issues in the 2.11 setup

Both are fixed on the `migration/airflow-3.2` branch.

- **`docker compose build` fails on `wkhtmltopdf`** — that PyPI package is an
  old Python 2 wrapper whose only versions were yanked, so pip refuses it.
  Remove the `wkhtmltopdf` line from `requirements.txt` (`weasyprint` already
  covers HTML → PDF).
- **The first `airflow-init` can fail with `could not translate host name "postgres"`**
  — the Airflow services don't wait for Postgres to be ready. Run
  `docker compose up airflow-init` again.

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

- [ ] **Generate a new Fernet key** — the one in `docker-compose.yml` is public:
      `python -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"`
- [ ] Move secrets (Fernet key, `secret_key`, DB password) out of the repo into `.env` / a secrets backend
- [ ] Change the default `airflow` / `airflow` admin credentials
- [ ] Change the default Postgres credentials and avoid exposing it publicly
- [ ] Pin every package in `requirements.txt`
- [ ] Put the webserver behind a reverse proxy with TLS
- [ ] Back up the `postgres-db-volume` regularly

## License

No license has been defined yet. Add a `LICENSE` file if you intend others to reuse this setup.

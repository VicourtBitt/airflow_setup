# Migrating from Airflow 2.11 to Airflow 3.2

This guide upgrades an existing deployment of this repository from
**Airflow 2.11.0 / Postgres 13** to **Airflow 3.2.2 / Postgres 16**, keeping
your DAG history, connections, variables and users.

> Airflow 3.2 no longer supports PostgreSQL 13 (supported: 14–18), so the
> metadata database has to be moved to a newer Postgres as part of the upgrade.
> The old Postgres 13 volume is **never modified**, which makes rolling back easy.

---

## What changed in this branch

| Area               | Airflow 2.11 (before)                         | Airflow 3.2 (after)                                              |
| ------------------ | --------------------------------------------- | ---------------------------------------------------------------- |
| Base image         | `apache/airflow:2.11.0-python3.10`            | `apache/airflow:3.2.2-python3.12`                                |
| Dependency install | `pip install -r requirements.txt`             | Same, plus the official **constraints file** for 3.2.2           |
| Web UI / API       | `airflow-webserver` (`/health`)               | `airflow-apiserver` (`/api/v2/monitor/health`)                   |
| DAG parsing        | Inside the scheduler                          | New `airflow-dag-processor` service                              |
| Task execution     | Workers access the metadata DB directly       | Workers use the **Execution API** on the api-server              |
| Metadata DB        | `postgres:13`, volume `postgres-db-volume`    | `postgres:16`, volume `postgres-16-db-volume`                    |
| Secrets            | Fernet key hard-coded in `docker-compose.yml` | `FERNET_KEY`, `AIRFLOW__API__SECRET_KEY`, `AIRFLOW__API_AUTH__JWT_SECRET` in `.env` |
| `config/airflow.cfg` | Full 3,200-line generated 2.x config        | Short file with only the non-default 3.x settings                |
| UID                | Hard-coded `1000`                             | `AIRFLOW_UID` from `.env`                                        |
| Start-up order     | Airflow didn't wait for Postgres (first `airflow-init` could fail) | Postgres healthcheck + `depends_on: service_healthy` |
| `requirements.txt` | `wkhtmltopdf` (yanked, Python 2-only PyPI wrapper — breaks the build), `psycopg2-binary==2.9.11`, duplicate `Pillow` | Removed / unpinned (versions come from constraints); Airflow providers listed explicitly |
| New libraries      | — | dlt, astronomer-cosmos, polars, duckdb, pandera, s3fs, openpyxl; dbt-core/postgres/duckdb in `/opt/airflow/dbt_venv` |

### Config options that moved

| Airflow 2.x                               | Airflow 3.2                                  |
| ----------------------------------------- | -------------------------------------------- |
| `[scheduler] dag_dir_list_interval`       | `[dag_processor] refresh_interval`           |
| `[scheduler] min_file_process_interval`   | `[dag_processor] min_file_process_interval`  |
| `[api] auth_backends` (basic auth)        | Removed — the REST API now uses JWT tokens (see below) |
| `[webserver] secret_key`                  | `[api] secret_key`                           |
| `[webserver] web_server_port` / `workers` | `[api] port` / `workers`                     |
| `[core] executor = SequentialExecutor`    | Removed — this stack uses `CeleryExecutor`   |

### REST API clients

The stable REST API moved from `/api/v1` to **`/api/v2`**, and HTTP basic auth
no longer works. Scripts that called the API with `-u user:password` must first
request a token and send it as a Bearer header:

```bash
TOKEN=$(curl -s -X POST http://localhost:8080/auth/token -H 'Content-Type: application/json' -d '{"username":"airflow","password":"airflow"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
```

```bash
curl -H "Authorization: Bearer $TOKEN" http://localhost:8080/api/v2/dags
```

### DAG changes

Both example DAGs were updated; apply the same changes to your own DAGs:

| Airflow 2.x                                              | Airflow 3.2                                                  |
| -------------------------------------------------------- | ------------------------------------------------------------ |
| `from airflow.decorators import dag, task`               | `from airflow.sdk import dag, task`                          |
| `from airflow.models.dag import DAG`                     | `from airflow.sdk import DAG`                                |
| `from airflow.hooks.base import BaseHook`                | `from airflow.sdk import BaseHook`                           |
| `from airflow.operators.python import PythonOperator`    | `from airflow.providers.standard.operators.python import PythonOperator` |
| `from airflow.operators.bash import BashOperator`        | `from airflow.providers.standard.operators.bash import BashOperator` |
| `schedule_interval="0 */4 * * *"`                        | `schedule="0 */4 * * *"` (`schedule_interval` was removed)   |
| `catchup` defaulted to `True`                            | Defaults to `False` — set it explicitly if you rely on backfill |
| `execution_date`, `next_ds`, `prev_ds`, ... in context   | Removed — use `logical_date`, `data_interval_start/end`      |
| Tasks query the metadata DB via `settings.Session`/ORM   | Not allowed — use the REST API, `Variable`, `Connection` from `airflow.sdk` |
| SubDAGs, SLAs, `airflow.contrib.*`                       | Removed (use TaskGroups / Deadline alerts)                   |

Find what still needs changing in your DAGs with [Ruff](https://docs.astral.sh/ruff/)'s Airflow rules:

```bash
pip install ruff
```

```bash
ruff check --preview --select AIR dags/
```

Many findings are auto-fixable with `--fix` (review the diff afterwards).

---

## Upgrade steps

Run all commands from the repository root. The Compose project name comes from
the folder name, so run the new stack **from the same folder** as the old one,
otherwise Docker won't find the old database volume.

### 1. Prepare (still on Airflow 2.11)

Make sure the old stack is healthy and no DAG run is in progress, then pause
your DAGs so nothing starts during the upgrade (UI or
`airflow dags pause <dag_id>`).

Optionally shrink the database first (faster dump and migration):

```bash
docker compose run --rm airflow-cli airflow db clean --clean-before-timestamp "$(date -d '-90 days' +%F)" --skip-archive --yes
```

Keep a copy of the **current Fernet key** — without it, the connections and
variables stored in the database cannot be decrypted:

```bash
grep FERNET_KEY docker-compose.yml
```

Take an extra safety backup:

```bash
docker compose exec -T postgres pg_dump -U airflow -d airflow_prd -Fc > airflow_prd_2.11_backup.dump
```

### 2. Stop the 2.11 stack

```bash
docker compose down
```

> Do **not** use `--volumes`: that deletes the old database.

### 3. Switch to this branch and create `.env`

```bash
git fetch origin migration/airflow-3.2 && git checkout migration/airflow-3.2
```

```bash
cp .env.example .env
```

Edit `.env`:

- `AIRFLOW_UID` → output of `id -u`
- `FERNET_KEY` → **the key you copied in step 1**
- `AIRFLOW__API__SECRET_KEY` and `AIRFLOW__API_AUTH__JWT_SECRET` → new random values:

```bash
python3 -c "import secrets; print(secrets.token_urlsafe(32))"
```

### 4. Copy the data from Postgres 13 to Postgres 16

Start the new database and the legacy one (which mounts the old volume):

```bash
docker compose --profile migration up -d --wait postgres postgres-legacy
```

Stream a dump from the old database into the new one:

```bash
docker compose exec -T postgres-legacy pg_dump -U airflow -d airflow_prd --no-owner | docker compose exec -T postgres psql -U airflow -d airflow_prd -v ON_ERROR_STOP=1 -q
```

Stop the legacy database:

```bash
docker compose --profile migration stop postgres-legacy
```

### 5. Build the new image and migrate the schema

```bash
docker compose build
```

```bash
docker compose up airflow-init
```

`airflow-init` runs `airflow db migrate`, which upgrades the schema from 2.11
to 3.2. Wait for it to exit with code `0`.

### 6. Start Airflow 3.2

```bash
docker compose up -d
```

### 7. Verify

```bash
docker compose ps
```

```bash
docker compose run --rm airflow-cli airflow dags list-import-errors
```

```bash
docker compose run --rm airflow-cli airflow connections list
```

Open **http://localhost:8080**, log in with your existing user, check the DAG
run history is there, then unpause your DAGs.

---

## Rollback

The Postgres 13 volume is untouched, so going back is just:

```bash
docker compose down
```

```bash
git checkout main
```

```bash
docker compose up -d
```

Runs executed on Airflow 3.2 are not copied back to the old database.

## Cleanup (after you're confident)

Once you no longer need the rollback path, remove the old volume and the safety
dump. List volumes to find the exact name (prefixed with the project name):

```bash
docker volume ls | grep postgres-db-volume
```

```bash
docker volume rm airflow_setup_postgres-db-volume
```

Then delete the `postgres-legacy` service and the `postgres-db-volume` entry
from `docker-compose.yml`.

## References

- [Upgrading to Airflow 3](https://airflow.apache.org/docs/apache-airflow/stable/installation/upgrading_to_airflow3.html)
- [Airflow 3.2 release notes](https://airflow.apache.org/docs/apache-airflow/stable/release_notes.html)
- [Running Airflow in Docker](https://airflow.apache.org/docs/apache-airflow/stable/howto/docker-compose/index.html)

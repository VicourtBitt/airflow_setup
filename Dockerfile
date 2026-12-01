ARG AIRFLOW_VERSION=3.2.2
ARG PYTHON_VERSION=3.12

FROM apache/airflow:${AIRFLOW_VERSION}-python${PYTHON_VERSION}

ARG AIRFLOW_VERSION
ARG PYTHON_VERSION

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential git libglib2.0-0 \
    libpango-1.0-0 libharfbuzz0b libpangoft2-1.0-0 libharfbuzz-subset0 libre2-dev \
    && apt-get autoremove -yqq --purge \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

USER airflow

# Installing with the official constraints keeps Airflow, its providers and
# shared libraries (pandas, boto3, psycopg2, ...) on versions tested together.
COPY requirements.txt ./requirements.txt
RUN python3 -m pip install --no-cache-dir \
    "apache-airflow==${AIRFLOW_VERSION}" \
    -r ./requirements.txt \
    --constraint "https://raw.githubusercontent.com/apache/airflow/constraints-${AIRFLOW_VERSION}/constraints-${PYTHON_VERSION}.txt"

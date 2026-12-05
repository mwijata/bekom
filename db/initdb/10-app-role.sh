#!/bin/sh
# Runs once, when PostgreSQL initialises an empty data volume (docker-entrypoint-initdb.d).
# Creates the least-privilege role used by the application and hands it the application
# database, so the app never connects as the superuser ($POSTGRES_USER).
set -eu

APP_PASSWORD="$(cat /run/secrets/bekom_db_app_password)"

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v app_password="$APP_PASSWORD" -v db="$POSTGRES_DB" <<'EOSQL'
-- no superuser, no CREATEDB/CREATEROLE, no replication, no RLS bypass;
-- 40 = 2 app replicas x (pool 10 + overflow 10)
CREATE ROLE bekom_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    CONNECTION LIMIT 40 PASSWORD :'app_password';

-- owner of the app database = owner of its "public" schema (PostgreSQL 15+),
-- so the app can create its own tables but nothing outside this database
ALTER DATABASE :"db" OWNER TO bekom_app;
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"db" TO bekom_app;
EOSQL

echo "bekom: created least-privilege role bekom_app (owner of database $POSTGRES_DB)"

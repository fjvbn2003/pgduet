#!/bin/sh
# Runs once, when the data volume is empty, inside the official image's
# entrypoint (as the postgres user, against the temporary local server).
# Creates the non-superuser role pgduet with the privileges in sql/grants.sql
# and sets its password from PGDUET_PASSWORD without putting it on a command line.
set -eu
: "${PGDUET_PASSWORD:?PGDUET_PASSWORD is not set}"
psql -v ON_ERROR_STOP=1 -X -q -U postgres -d "${POSTGRES_DB:-postgres}" \
     -v role=pgduet -f /pgduet/grants.sql
printf '%s\n' '\getenv pw PGDUET_PASSWORD' "ALTER ROLE pgduet PASSWORD :'pw';" \
    | psql -v ON_ERROR_STOP=1 -X -q -U postgres -d "${POSTGRES_DB:-postgres}"

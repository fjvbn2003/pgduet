#!/usr/bin/env bash
# Run the pgduet CLI in a throwaway rootless Podman container on the pgduet
# network, as UID 999 with no capabilities. Arguments go to pgduet:
#
#   examples/podman/pgduet-podman.sh init --tables orders --copy-schema
#   examples/podman/pgduet-podman.sh status
#
# The password of the pgduet role comes from the podman secret pgduet-password
# and never appears on a command line or in a file. Inside the container it is
# PGPASSWORD for the CLI's own connections and is also put into the peer
# connection strings, because the subscriptions are owned by a non-superuser
# (PostgreSQL 16 password_required).
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE="${PGDUET_IMAGE:-docker.io/library/postgres:16}"

# If a database container is not running, aardvark-dns does not know its name
# and the lookup falls through to the host's resolver. A machine elsewhere on
# the network that happens to be called pgduet-a would then receive the
# password. Refuse to run unless both containers are up.
for c in pgduet-a pgduet-b; do
    if [ "$(podman inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]; then
        echo "pgduet-podman: container $c is not running; start it first (systemctl --user start $c)" >&2
        exit 1
    fi
done

exec podman run --rm -i \
    --network pgduet \
    --user postgres --cap-drop all --security-opt no-new-privileges \
    --memory 256m \
    -v "$REPO/bin:/pgduet/bin:ro,z" -v "$REPO/sql:/pgduet/sql:ro,z" \
    --secret pgduet-password,type=env,target=PGPASSWORD \
    -e PGDUET_A_DSN="host=pgduet-a dbname=app user=pgduet" \
    -e PGDUET_B_DSN="host=pgduet-b dbname=app user=pgduet" \
    --entrypoint /bin/sh "$IMAGE" -c '
        export PGDUET_A_PEER_DSN="$PGDUET_A_DSN password=$PGPASSWORD"
        export PGDUET_B_PEER_DSN="$PGDUET_B_DSN password=$PGPASSWORD"
        exec /pgduet/bin/pgduet "$@"' pgduet "$@"

#!/bin/sh
set -e
: ${TEMPORAL_VISIBILITY_DB_NAME:=temporal_visibility}
export TEMPORAL_VISIBILITY_DB_NAME
# Single-host, single-node Temporal: members reach each other on localhost.
# (Multi-node membership across hosts is out of scope — see the AO-on-RHEL RFE.)
TEMPORAL_BROADCAST_ADDRESS=127.0.0.1
export TEMPORAL_BROADCAST_ADDRESS
RENDERED_CONFIG_DIR=/tmp/temporal/config
mkdir -p "${RENDERED_CONFIG_DIR}"
envsubst < /etc/temporal/config/server-config.yaml > "${RENDERED_CONFIG_DIR}/server-config.yaml"
cp /etc/temporal/config/dynamic-config.yaml "${RENDERED_CONFIG_DIR}/dynamic-config.yaml"
exec /usr/local/bin/temporal-server --root /tmp/temporal --env server-config start --service frontend --service internal-frontend --service history --service matching --service worker

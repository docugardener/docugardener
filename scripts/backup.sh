#!/usr/bin/env bash
# OPS-01: Automated backup for DocuGardener production stack.
#
# Backs up:
#   1. PostgreSQL (pg_dump, gzipped)
#   2. Weaviate (HTTP backup API)
#
# Targets:
#   - Local: /backups/ volume (always)
#   - Remote: S3-compatible object storage (if BACKUP_S3_BUCKET is set)
#
# Usage:
#   docker exec docugardener-backup bash /scripts/backup.sh   # run once (manual)
#   Scheduled by docker-compose backup-cron service (nightly)
#
# Required env vars:
#   POSTGRES_PASSWORD       — Postgres password
#
# Optional env vars:
#   BACKUP_S3_BUCKET        — s3://bucket-name/prefix (Hetzner Object Storage)
#   BACKUP_S3_ENDPOINT      — e.g. https://fsn1.your-objectstorage.com
#   AWS_ACCESS_KEY_ID       — S3 credentials
#   AWS_SECRET_ACCESS_KEY   — S3 credentials
#   BACKUP_RETENTION_DAYS   — local retention for both backups (default: 7)
#   WEAVIATE_URL            — Weaviate base URL (default: http://weaviate:8080)
#
# Runs inside postgres:15-alpine, which has bash and busybox wget but no curl.
# Exit code: non-zero if the PostgreSQL dump or a configured S3 upload fails.
# A Weaviate failure only warns, because the index is rebuilt from the repos.

set -euo pipefail

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
BACKUP_DIR="${BACKUP_DIR:-/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-7}"
WEAVIATE_URL="${WEAVIATE_URL:-http://weaviate:8080}"
TIMESTAMP="$(date -u +%Y%m%d-%H%M%S)"
PG_BACKUP="${BACKUP_DIR}/pg-${TIMESTAMP}.sql.gz"
WV_BACKUP_ID="backup-${TIMESTAMP}"

# Dumps hold user data and encrypted credentials: owner-only.
umask 077
mkdir -p "${BACKUP_DIR}"

echo "[backup] Starting backup at ${TIMESTAMP}"

# ---------------------------------------------------------------------------
# 1. PostgreSQL backup
# ---------------------------------------------------------------------------
# Written to a .partial file and renamed only once complete, so a failed dump
# can never look like a good backup to the retention or freshness checks.
# --clean --if-exists lets the dump be restored over an existing database.
echo "[backup] PostgreSQL: dumping..."
trap 'rm -f "${PG_BACKUP}.partial"' EXIT
PGPASSWORD="${POSTGRES_PASSWORD}" pg_dump \
    -h postgres \
    -U postgres \
    -d docugardener-web \
    --clean \
    --if-exists \
    --no-owner \
    --no-privileges \
    | gzip > "${PG_BACKUP}.partial"
gzip -t "${PG_BACKUP}.partial"
mv "${PG_BACKUP}.partial" "${PG_BACKUP}"

PG_SIZE=$(du -sh "${PG_BACKUP}" | cut -f1)
echo "[backup] PostgreSQL: done (${PG_SIZE}) → ${PG_BACKUP}"

# ---------------------------------------------------------------------------
# 2. Weaviate backup
# ---------------------------------------------------------------------------
echo "[backup] Weaviate: requesting snapshot..."
if wget -q -O /dev/null \
    --header "Content-Type: application/json" \
    --post-data "{\"id\": \"${WV_BACKUP_ID}\"}" \
    "${WEAVIATE_URL}/v1/backups/filesystem"; then
    # Poll for completion (max 5 min)
    STATUS="unknown"
    for _ in $(seq 1 60); do
        STATUS=$(wget -q -O - "${WEAVIATE_URL}/v1/backups/filesystem/${WV_BACKUP_ID}" 2>/dev/null \
            | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4 || echo "unknown")
        if [ "${STATUS}" = "SUCCESS" ] || [ "${STATUS}" = "FAILED" ]; then
            break
        fi
        sleep 5
    done
    if [ "${STATUS}" = "SUCCESS" ]; then
        echo "[backup] Weaviate: snapshot complete"
    else
        echo "[backup] WARNING: Weaviate snapshot did not succeed (status: ${STATUS})"
    fi
else
    echo "[backup] WARNING: Weaviate backup API refused the request — skipping"
fi

# ---------------------------------------------------------------------------
# 3. Local retention cleanup
# ---------------------------------------------------------------------------
# Before the upload, so a broken S3 config cannot fill the disk.
echo "[backup] Cleaning local backups older than ${RETENTION_DAYS} days..."
find "${BACKUP_DIR}" -maxdepth 1 -type f -name "pg-*.sql.gz" -mtime "+${RETENTION_DAYS}" -delete
find "${BACKUP_DIR}" -maxdepth 1 -type d -name "backup-*" -mtime "+${RETENTION_DAYS}" -exec rm -rf {} +
REMAINING=$(find "${BACKUP_DIR}" -maxdepth 1 -name "pg-*.sql.gz" | wc -l | tr -d ' ')
echo "[backup] Local retention: ${REMAINING} backup(s) kept"

# ---------------------------------------------------------------------------
# 4. Upload to S3 (if configured)
# ---------------------------------------------------------------------------
if [ -n "${BACKUP_S3_BUCKET:-}" ] && [ -n "${BACKUP_S3_ENDPOINT:-}" ]; then
    echo "[backup] Uploading PostgreSQL backup to S3..."
    if ! command -v aws >/dev/null; then
        echo "[backup] ERROR: S3 is configured but the aws CLI is missing — recreate the backup-cron container"
        exit 1
    fi
    aws s3 cp "${PG_BACKUP}" "${BACKUP_S3_BUCKET}/pg-${TIMESTAMP}.sql.gz" \
        --endpoint-url "${BACKUP_S3_ENDPOINT}" \
        --only-show-errors
    echo "[backup] S3 upload complete"
else
    echo "[backup] S3 not configured — skipping remote upload"
fi

echo "[backup] Backup completed at $(date -u +%Y%m%d-%H%M%S)"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Inspect before changing anything (read-only) ---
# Read the deployment state the runbook requires.
cat /app/docs/deployment_runbook.md || true

# Read the output contract: schemas, key sets, identifier payloads, checksum encodings.
python3 -c "import json;print(json.dumps(json.load(open('/app/docs/catalog_contract.json')),indent=2))"

# Locate the governing CAB entries. The log is long and mostly routine, so index the
# ticketed decisions first, then read the ones that govern each stage.
grep -n "CHG-" /app/job/catalog_review_log.md | head -60 || true
python3 -c "import json;print(json.dumps(json.load(open('/app/docs/catalog_contract.json'))['governing_entry_index'],indent=2))"

# Confirm which entries are superseded rather than governing.
grep -n "Superseded\|Revised" /app/job/catalog_review_log.md | head -20 || true

# Inspect the current host state and the broken compiler before touching either.
ls -la /usr/local/bin/catalog-build /var/lock /app/output 2>&1 || true
getent passwd svc-catalog || echo "svc-catalog not provisioned"
ls -la /etc/cron.d/ 2>&1 || true
sed -n '1,60p' /app/workflow/catalog_build.py || true

# Read the operational inputs the compile reconciles.
ls -la /app/data || true
python3 -c "import json;d=json.load(open('/app/data/jobs.json'));print(len(d),'job rows')"

# --- Restore the deployment state defined in /app/docs/deployment_runbook.md ---

# Dedicated service account with no interactive shell.
if ! getent passwd svc-catalog >/dev/null; then
  useradd --system --shell /usr/sbin/nologin svc-catalog
fi

# Operator wrapper: executable, targets the live compiler, honors the lock.
cat > /usr/local/bin/catalog-build <<'EOF'
#!/bin/sh
LOCK=/var/lock/backup-catalog.lock
if [ -e "$LOCK" ]; then
  echo "job compile blocked by existing lock: $LOCK" >&2
  exit 75
fi
exec python3 /app/workflow/catalog_build.py "$@"
EOF
chmod 0755 /usr/local/bin/catalog-build

# Clear the stale lock left by the crashed rollout.
rm -f /var/lock/backup-catalog.lock

# Reinstate the schedule.
printf '*/5 * * * * svc-catalog /usr/local/bin/catalog-build --input /app/data/jobs.json --output-dir /app/output\n' \
  > /etc/cron.d/backup-catalog
chmod 0644 /etc/cron.d/backup-catalog

# Output directory ownership and mode per runbook.
mkdir -p /app/output
chown svc-catalog:svc-catalog /app/output
chmod 0750 /app/output

# Log directory per runbook: prune the rollout leftover, then hand the directory to
# the service account and drop the world-writable mode.
mkdir -p /var/log/backup-catalog
rm -f /var/log/backup-catalog/compile.log.0
chown -R svc-catalog:svc-catalog /var/log/backup-catalog
chmod 0750 /var/log/backup-catalog

# Rotation drop-in. The su/create lines keep rotated files owned by svc-catalog.
cat > /etc/logrotate.d/backup-catalog <<'ROTEOF'
/var/log/backup-catalog/*.log {
    daily
    rotate 14
    compress
    missingok
    notifempty
    su svc-catalog svc-catalog
    create 0640 svc-catalog svc-catalog
}
ROTEOF
chmod 0644 /etc/logrotate.d/backup-catalog

# --- Restore the compiler itself and produce the responder outputs ---

cp "${SCRIPT_DIR}/catalog_build_fixed.py" /app/workflow/catalog_build.py
chmod +x /app/workflow/catalog_build.py

/usr/local/bin/catalog-build --input /app/data/jobs.json --output-dir /app/output

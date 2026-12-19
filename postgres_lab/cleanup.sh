#!/bin/bash
# Usage: bash cleanup.sh   (on the server as root)
# Removes what this lab created and resets the settings it changed. Supabase itself stays.
# Run it only when supabase-db is the primary (the lab ends that way).
P=supabase-db
A() { docker exec -i $P psql -X -U supabase_admin -d postgres "$@"; }
# 1. standby container, volume, network
docker rm -f pg-standby 2>/dev/null
docker volume rm pg-standby-data 2>/dev/null
docker network disconnect pglab $P 2>/dev/null
docker network rm pglab 2>/dev/null
rm -rf /root/pg-handson/standby-custom /tmp/pglab_*.log
# 2. PITR restore instance, if it is still running
docker exec -u postgres $P pg_ctl -D /var/lib/postgresql/pitr_restore stop -m fast 2>/dev/null
# 3. databases, slot, role, settings
A <<'SQL'
SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name LIKE 'standby%';
DROP DATABASE IF EXISTS lab WITH (FORCE);
DROP DATABASE IF EXISTS lab_restore WITH (FORCE);
DROP ROLE IF EXISTS replicator;
ALTER SYSTEM RESET archive_mode;
ALTER SYSTEM RESET archive_command;
ALTER SYSTEM RESET hot_standby;
ALTER SYSTEM RESET wal_log_hints;
ALTER SYSTEM RESET log_lock_waits;
ALTER SYSTEM RESET track_io_timing;
ALTER SYSTEM RESET synchronous_standby_names;
ALTER SYSTEM RESET primary_conninfo;
ALTER SYSTEM RESET primary_slot_name;
SQL
# 4. replication rule in pg_hba.conf, WAL archive, backups
docker exec $P sed -i '/^host replication replicator /d' /etc/postgresql/pg_hba.conf
docker exec $P rm -rf /var/lib/postgresql/wal_archive /var/lib/postgresql/backup \
  /var/lib/postgresql/pitr_restore /var/lib/postgresql/pitr_restore.log
# 5. restart to apply the reset settings (archive_mode, hot_standby, wal_log_hints)
docker restart $P >/dev/null
for i in $(seq 90); do docker exec $P pg_isready -q -U supabase_admin -d postgres 2>/dev/null && break; sleep 1; done
A -Atc "SELECT 'cleanup done: archive_mode=' || current_setting('archive_mode') || ', hot_standby=' || current_setting('hot_standby')"

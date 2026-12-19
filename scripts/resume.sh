# Usage: source resume.sh   (run on the server as root; also restores everything in a new terminal)
# Defines the shell variables and helper functions that every step of the lab uses.
mkdir -p /root/pg-handson
[[ -f /root/pg-handson/.pw ]] || (umask 077; openssl rand -hex 12 > /root/pg-handson/.pw)
PW=$(cat /root/pg-handson/.pw)                 # password for the replication role (scenario 10)
PRIMARY=supabase-db                           # Supabase's PostgreSQL container
IMAGE=$(docker inspect -f '{{.Config.Image}}' $PRIMARY)
# psql inside a container. stderr is merged into stdout there, so errors stay in order with the results.
_psql() { local c=$1 u=$2; shift 2; docker exec -i $c sh -c 'exec psql -X -P pager=off "$@" 2>&1' sh -U $u -d lab "$@"; }
A() { _psql $PRIMARY supabase_admin "$@"; }   # superuser
P() { _psql $PRIMARY postgres "$@"; }         # lab user (not a superuser)
S() { _psql pg-standby supabase_admin "$@"; } # standby (scenario 10+)
X() { docker exec -i $PRIMARY "$@"; }                                                 # a command inside the container
# bg NAME: run the SQL from stdin in the background as session NAME (application_name). Output goes to /tmp/pglab_NAME.log
bg() { local n=$1 c=${2:-$PRIMARY} sql; sql=$(cat)
  printf '%s\n' '\timing on' "$sql" | docker exec -i -e PGAPPNAME=$n $c sh -c 'exec psql -X -e -U postgres -d lab -P pager=off 2>&1' > /tmp/pglab_$n.log & }
# mon: who is waiting for whom (sessions A to D)
mon() { P -c "SELECT pid, application_name AS app, state, wait_event_type AS wait_type, wait_event,
  pg_blocking_pids(pid) AS blocked_by, left(regexp_replace(query, '\s+', ' ', 'g'), 45) AS query
  FROM pg_stat_activity WHERE datname = 'lab' AND application_name IN ('A','B','C','D') ORDER BY app"; }
# wait_ready [container]: wait until PostgreSQL accepts connections
wait_ready() { local c=${1:-$PRIMARY}
  for i in $(seq 90); do
    docker exec $c pg_isready -q -U supabase_admin -d postgres 2>/dev/null && { echo "$c: ready"; return 0; }
    [[ $(docker inspect -f '{{.State.Running}}' $c) == false ]] && { echo "$c: exited"; return 1; }
    sleep 1
  done; echo "$c: timeout"; return 1; }
echo "Ready: $IMAGE"

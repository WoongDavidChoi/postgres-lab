# 0. Setup

Check Supabase's PostgreSQL container and create the lab database and a 2-million-row table.

## At a glance

```text
Host (RHEL 9.8, root)
 └─ docker: supabase-db  ← the PostgreSQL 17.6 that Supabase uses
      ├─ config files  /etc/postgresql/          (outside the data directory)
      ├─ data          /var/lib/postgresql/data  (bind-mounted host path)
      └─ orders table in the lab DB (2M rows)    ← used throughout this lab
```

| Role | Superuser | Used for |
|---|---|---|
| `supabase_admin` | Yes | Changing settings, work that needs a restart, looking inside pages (`A`) |
| `postgres` | No | Table owner. Most ordinary work (`P`) |

## 0-1. Check the server spec

**Input**

```bash
grep PRETTY_NAME /etc/os-release; nproc; free -h; df -h /
```

**Output**

```text
PRETTY_NAME="Red Hat Enterprise Linux 9.8 (Plow)"
4
               total        used        free      shared  buff/cache   available
Mem:           7.3Gi       2.7Gi       2.4Gi       124Mi       2.7Gi       4.6Gi
Swap:          2.0Gi       0.0Ki       2.0Gi
Filesystem             Size  Used Avail Use% Mounted on
/dev/mapper/rhel-root  247G   20G  228G   8% /
```

**Explanation**

A server with 4 vCPUs and 7.3 GiB of memory. All run times and throughput numbers later in the lab were measured on this spec.

## 0-2. Check the Supabase DB container

**Input**

```bash
docker ps --filter name=supabase-db --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
docker inspect -f '{{range .Mounts}}{{.Type}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' supabase-db | grep -E 'data|custom'
```

**Output**

```text
NAMES         IMAGE                          STATUS
supabase-db   supabase/postgres:17.6.1.136   Up 1 second (health: starting)
volume  /var/lib/docker/volumes/supabase_db-config/_data -> /etc/postgresql-custom
bind  /root/supabase/docker/volumes/db/data -> /var/lib/postgresql/data
```

**Explanation**

- `Up 1 second` is because the cleanup script (`cleanup.sh`) had just restarted the database.
- The data directory is a bind mount of the host's `/root/supabase/docker/volumes/db/data`, so the data survives if the container is recreated.
- `/etc/postgresql-custom` is a volume where Supabase keeps extra settings and an encryption key. Chapter 10 copies this directory when building the standby.

## 0-3. Create the shortcut functions

**Input**

```bash
source resume.sh
A -d postgres -c "SELECT version()"
```

**Output**

```text
Ready: supabase/postgres:17.6.1.136
                                   version                                    
------------------------------------------------------------------------------
 PostgreSQL 17.6 on x86_64-pc-linux-gnu, compiled by gcc (GCC) 15.2.0, 64-bit
(1 row)
```

**Explanation**

`resume.sh` defines shortcut functions such as `A`, `P` and `X`. What each one does is listed in the [README](README.md) table.

They use psql inside the container, so no PostgreSQL client is needed on the host.

## 0-4. Check config file locations and roles

**Input**

```bash
A -d postgres -c "SELECT name, setting FROM pg_settings WHERE name IN ('config_file','hba_file','data_directory','shared_buffers','work_mem','max_connections') ORDER BY name"
A -d postgres -c "SELECT rolname, rolsuper AS super, rolcreaterole AS createrole, rolreplication AS replication, rolbypassrls AS bypassrls FROM pg_roles WHERE rolname IN ('postgres','supabase_admin') ORDER BY 1"
```

**Output**

```text
      name       |             setting             
-----------------+---------------------------------
 config_file     | /etc/postgresql/postgresql.conf
 data_directory  | /var/lib/postgresql/data
 hba_file        | /etc/postgresql/pg_hba.conf
 max_connections | 100
 shared_buffers  | 16384
 work_mem        | 4096
(6 rows)

    rolname     | super | createrole | replication | bypassrls 
----------------+-------+------------+-------------+-----------
 postgres       | f     | t          | t           | t
 supabase_admin | t     | t          | t           | t
(2 rows)
```

**Explanation**

- **The config files live outside the data directory.** `pg_basebackup` copies only the data directory, so settings such as `pg_hba.conf` are not in the backup (chapters 9 and 10).
- `shared_buffers` is counted in 8 kB pages, so 16384 is 128 MB; `work_mem` 4096 is 4 MB.
- **Supabase's `postgres` role is not a superuser.** It can create roles (`createrole`) and replicate (`replication`), but `ALTER SYSTEM`, which changes server settings, must be run as `supabase_admin`.

## 0-5. Create the lab database and extensions

**Input**

```bash
A -d postgres -c "CREATE DATABASE lab OWNER postgres"
A -c "CREATE EXTENSION pg_stat_statements" -c "CREATE EXTENSION pgstattuple" -c "CREATE EXTENSION pageinspect" -c '\dx'
```

**Output**

```text
CREATE DATABASE
CREATE EXTENSION
CREATE EXTENSION
CREATE EXTENSION
                                            List of installed extensions
        Name        | Version |   Schema   |                              Description                               
--------------------+---------+------------+------------------------------------------------------------------------
 pageinspect        | 1.12    | public     | inspect the contents of database pages at a low level
 pg_stat_statements | 1.11    | public     | track planning and execution statistics of all SQL statements executed
 pgstattuple        | 1.5     | public     | show tuple-level statistics
 plpgsql            | 1.0     | pg_catalog | PL/pgSQL procedural language
(4 rows)
```

**Explanation**

Extensions are created per database.

| Extension | Purpose | Used in |
|---|---|---|
| `pg_stat_statements` | Execution statistics per query | Chapter 1 |
| `pgstattuple` | Share of dead tuples and free space in a table | Chapter 7 |
| `pageinspect` | Look directly inside data pages | Chapter 6 |

## 0-6. Create a 2-million-row table

**Input**

```bash
P <<'SQL'
\timing on
CREATE TABLE orders (
    order_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id int           NOT NULL,
    status      text          NOT NULL,
    amount      numeric(10,2) NOT NULL,
    created_at  timestamptz   NOT NULL
);
SELECT setseed(0.42);
INSERT INTO orders (customer_id, status, amount, created_at)
SELECT 1 + floor(random() * 100000)::int,
       CASE WHEN r < 0.70 THEN 'DONE' WHEN r < 0.85 THEN 'SHIPPED' WHEN r < 0.95 THEN 'PAID'
            WHEN r < 0.99 THEN 'NEW' ELSE 'CANCEL' END,
       round((random() * 1000)::numeric, 2),
       timestamptz '2026-12-01 00:00:00+00' - random() * interval '365 days'
FROM (SELECT random() AS r FROM generate_series(1, 2000000)) s;
ANALYZE orders;
SELECT status, count(*), round(100.0 * count(*) / sum(count(*)) OVER (), 1) AS pct FROM orders GROUP BY status ORDER BY 2 DESC;
SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS index_size;
SQL
```

**Output**

```text
Timing is on.
CREATE TABLE
Time: 4.699 ms
 setseed 
---------
 
(1 row)

Time: 0.451 ms
INSERT 0 2000000
Time: 6476.454 ms (00:06.476)
ANALYZE
Time: 151.115 ms
 status  |  count  | pct  
---------+---------+------
 DONE    | 1399006 | 70.0
 SHIPPED |  300406 | 15.0
 PAID    |  200537 | 10.0
 NEW     |   80279 |  4.0
 CANCEL  |   19772 |  1.0
(5 rows)

Time: 110.269 ms
 table_size | index_size 
------------+------------
 118 MB     | 43 MB
(1 row)

Time: 1.383 ms
```

**Explanation**

- Inserting 2 million rows took 6.5 seconds. `setseed(0.42)` runs first, so the same data is produced every time.
- `customer_id` is 1–100,000, about 20 orders per customer.
- `status` is skewed on purpose (`DONE` 70%, `CANCEL` 1%).
- The table is 118 MB. Only the primary key index (`orders_pkey`) exists, so indexes are 43 MB. **There is no index on `customer_id`.** Chapter 1 finds the query this makes slow.

---

[Index](README.md) | [Next](01-pg-stat-statements.md)

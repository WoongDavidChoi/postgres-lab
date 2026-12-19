# 8. Logical backup

Back up a table with pg_dump and restore it into another database with pg_restore.

## At a glance

```text
lab.orders ──pg_dump -Fc──▶ orders.dump (38.9 MB, compressed) ──pg_restore -j 2──▶ lab_restore.orders
  table 118 MB + indexes 163 MB      indexes stored as definitions only          indexes rebuilt
```

| | Logical (`pg_dump`) | Physical (`pg_basebackup`, chapter 9) |
|---|---|---|
| Unit | Database, schema, table | Whole cluster |
| Content | SQL and data | Data files as they are |
| Restore to another version | Yes | Same major version only |
| Recover to a point in time | No (only the backup start) | Yes, with WAL |

## 8-1. Dump one table

**Input**

```bash
source resume.sh
X mkdir -p /var/lib/postgresql/backup
X chown postgres:postgres /var/lib/postgresql/backup
time X pg_dump -U supabase_admin -d lab -t orders -Fc -f /var/lib/postgresql/backup/orders.dump
X ls -lh /var/lib/postgresql/backup/orders.dump
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS index_size"
```

**Output**

```text
Ready: supabase/postgres:17.6.1.136

real	0m5.944s
user	0m0.023s
sys	0m0.017s
-rw-r--r--    1 root     postgres   38.9M Dec 19 04:37 /var/lib/postgresql/backup/orders.dump
 table_size | index_size 
------------+------------
 118 MB     | 163 MB
(1 row)
```

**Explanation**

- The dump finished in 6 seconds. Data is compressed and indexes are saved only as `CREATE INDEX` statements, so the 281 MB of table plus indexes became 38.9 MB.
- `-Fc` (custom format) is compressed and lets `pg_restore` restore selected objects or restore in parallel.
- The dump reads from a snapshot taken at the start, so changes made during the dump are not included, but the data is never inconsistent.

## 8-2. View the table of contents of the dump

**Input**

```bash
X pg_restore -l /var/lib/postgresql/backup/orders.dump
```

**Output**

```text
;
; Archive created at 2026-12-19 04:37:23 UTC
;     dbname: lab
;     TOC Entries: 12
;     Compression: gzip
;     Dump Version: 1.16-0
;     Format: CUSTOM
;     Integer: 4 bytes
;     Offset: 8 bytes
;     Dumped from database version: 17.6
;     Dumped by pg_dump version: 17.6
;
;
; Selected TOC Entries:
;
223; 1259 19008 TABLE public orders postgres
222; 1259 19007 SEQUENCE public orders_order_id_seq postgres
3459; 0 19008 TABLE DATA public orders postgres
3467; 0 0 SEQUENCE SET public orders_order_id_seq postgres
3310; 2606 19014 CONSTRAINT public orders orders_pkey postgres
3307; 1259 19016 INDEX public idx_orders_created postgres
3308; 1259 19017 INDEX public idx_orders_cust_created postgres
```

**Explanation**

The list of objects (TOC) in the dump: table definition, sequence, data (`TABLE DATA`), sequence value, primary key and two indexes.

Make a list file with `pg_restore -l`, delete the lines you don't need, and pass it with `-L` to restore only the objects you want.

## 8-3. Restore into another database

**Input**

```bash
A -d postgres -c "CREATE DATABASE lab_restore OWNER postgres"
time X pg_restore -U supabase_admin -d lab_restore -j 2 /var/lib/postgresql/backup/orders.dump
A -d lab_restore -c "SELECT count(*), sum(amount) FROM orders" -c '\d orders'
P -c "SELECT count(*), sum(amount) FROM orders"
```

**Output**

```text
CREATE DATABASE

real	0m3.590s
user	0m0.022s
sys	0m0.034s
  count  |     sum      
---------+--------------
 2000000 | 999888983.82
(1 row)

                                    Table "public.orders"
   Column    |           Type           | Collation | Nullable |           Default            
-------------+--------------------------+-----------+----------+------------------------------
 order_id    | bigint                   |           | not null | generated always as identity
 customer_id | integer                  |           | not null | 
 status      | text                     |           | not null | 
 amount      | numeric(10,2)            |           | not null | 
 created_at  | timestamp with time zone |           | not null | 
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_created" btree (created_at)
    "idx_orders_cust_created" btree (customer_id, created_at DESC) INCLUDE (amount)

  count  |     sum      
---------+--------------
 2000000 | 999888983.82
(1 row)
```

**Explanation**

- Restoring with 2 parallel jobs took 3.6 seconds, including loading the data and rebuilding the indexes and primary key.
- Row count and `amount` sum match the original.
- The owner (`postgres`) and index definitions were restored too.

## 8-4. View only the structure as SQL

**Input**

```bash
X pg_dump -U supabase_admin -d lab -t orders --schema-only | grep -vE '^(--|SET |SELECT pg_catalog|$)'
```

**Output**

```text
\restrict C8sw53D1ltaubJLln2KqtaJwnJadI9yRh06h7XfkVdrsLkXQgusDaUKXjUwuf2e
CREATE TABLE public.orders (
    order_id bigint NOT NULL,
    customer_id integer NOT NULL,
    status text NOT NULL,
    amount numeric(10,2) NOT NULL,
    created_at timestamp with time zone NOT NULL
);
ALTER TABLE public.orders OWNER TO postgres;
ALTER TABLE public.orders ALTER COLUMN order_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.orders_order_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);
ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (order_id);
CREATE INDEX idx_orders_created ON public.orders USING btree (created_at);
CREATE INDEX idx_orders_cust_created ON public.orders USING btree (customer_id, created_at DESC) INCLUDE (amount);
\unrestrict C8sw53D1ltaubJLln2KqtaJwnJadI9yRh06h7XfkVdrsLkXQgusDaUKXjUwuf2e
```

**Explanation**

- `--schema-only` shows just the structure as SQL — handy for creating the same table elsewhere.
- `\restrict` and `\unrestrict` at the top and bottom are added by recent pg_dump versions. They stop malicious psql meta-commands from being injected into a dump file; the key is random for each dump.
- The primary key is added with `ALTER TABLE ... ADD CONSTRAINT` and the indexes come later, after the data, because building them once after loading is faster.

## 8-5. What pg_dump does not include

**Input**

```bash
X pg_restore -f - /var/lib/postgresql/backup/orders.dump | grep -cE 'CREATE ROLE|GRANT' || true
X pg_dumpall -U supabase_admin --globals-only 2>/dev/null | grep -E '^CREATE ROLE' | head -5
A -d postgres -c "DROP DATABASE lab_restore"
```

**Output**

```text
0
CREATE ROLE anon;
CREATE ROLE authenticated;
CREATE ROLE authenticator;
CREATE ROLE dashboard_user;
CREATE ROLE pgbouncer;
DROP DATABASE
```

**Explanation**

- The table dump contains no roles (`CREATE ROLE`, 0 lines). **Roles belong to the cluster, not the database**, so `pg_dump` does not handle them.
- Back up roles and tablespaces separately with `pg_dumpall --globals-only`. When restoring to a new server, create the roles first so owners and privileges attach correctly.

---

[Previous](07-vacuum.md) | [Index](README.md) | [Next](09-pitr.md)

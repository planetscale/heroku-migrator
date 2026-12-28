# Migrate from Heroku Postgres to PlanetScale

This tool helps you migrate your Heroku Postgres database to [PlanetScale](https://planetscale.com) with minimal downtime. It runs as a temporary app that copies your data and keeps both databases in sync until you're ready to cut over.

## Contents

- [How does it work?](#how-does-it-work)
- [Before you start](#before-you-start)
  - [1. Get your Heroku database credentials](#1-get-your-heroku-database-credentials)
  - [2. Create your PlanetScale database and get credentials](#2-create-your-planetscale-database-and-get-credentials)
  - [3. Check your Heroku Postgres extensions](#3-check-your-heroku-postgres-extensions)
  - [4. Check for blocking vacuum processes](#4-check-for-blocking-vacuum-processes)
  - [5. Size your PlanetScale database](#5-size-your-planetscale-database)
  - [6. Consider your database size and performance](#6-consider-your-database-size-and-performance)
  - [7. Optional preflight SQL checks (recommended)](#7-optional-preflight-sql-checks-recommended)
  - [8. Check application connection compatibility](#8-check-application-connection-compatibility)
- [Where should I deploy the migrator?](#where-should-i-deploy-the-migrator)
- [Deploy on Heroku (databases up to 500 GB)](#deploy-on-heroku-databases-up-to-500-gb)
- [Deploy on a virtual machine (databases over 500 GB)](#deploy-on-a-virtual-machine-databases-over-500-gb)
- [How the migration works](#how-the-migration-works)
  - [Step 1: Setup](#step-1-setup)
  - [Step 2: Data sync](#step-2-data-sync)
  - [Step 3: Switch traffic](#step-3-switch-traffic)
  - [Step 4: Complete](#step-4-complete)
- [Running another migration (rerun)](#running-another-migration-rerun)
- [Verify cleanup completed](#verify-cleanup-completed)
- [Expected warnings vs failures](#expected-warnings-vs-failures)
- [Typical timing by phase](#typical-timing-by-phase)
- [Environment variables](#environment-variables)
- [Faster initial copy (deferred index rebuild)](#faster-initial-copy-deferred-index-rebuild)
- [pg_partman support](#pg_partman-support)
- [What is Bucardo?](#what-is-bucardo)
- [Can I connect this to a Heroku follower/replica?](#can-i-connect-this-to-a-heroku-followerreplica)
- [Need help?](#need-help)

## How does it work?

This app uses [Bucardo](https://bucardo.org/Bucardo/), an open-source PostgreSQL replication tool, to copy your data and keep it in sync in real-time. When you're ready, you switch your app to PlanetScale and tear down the replication. The whole process is managed through a web dashboard.

The migrator is a single Docker image that runs its own small PostgreSQL instance (for Bucardo's bookkeeping), Bucardo, and the dashboard. It connects to your Heroku Postgres database (the source) and your PlanetScale database (the target). 

## Before you start

There are a few things to prepare before deploying the migrator.

> **Important: do not make schema changes during the migration.** Bucardo discovers your tables, columns, and constraints when replication is configured and installs triggers based on that snapshot. Running `CREATE TABLE`, `ALTER TABLE`, `DROP TABLE`, adding/removing indexes or columns, or any other DDL on Heroku **after** the migration starts will break replication and the run will need to be aborted and restarted. Pause all schema migrations on your application (including framework auto-migrations) for the entire duration of the migration -- from clicking **Start Migration** through **Complete Migration**. If you need to ship a schema change, finish or abort the migration first.

> **Important: every table needs a primary key or unique index.** Bucardo uses one to identify rows, so **Start Migration** refuses to begin and lists any tables in `public` that have neither. Add a primary key or unique index to those tables first.

### 1. Get your Heroku database credentials

You'll need your Heroku Postgres connection URL. Run this command to get it:

```bash
heroku config:get DATABASE_URL -a your-app-name
```

It will look something like:

```
postgres://username:password@host:5432/dbname
```

Copy this value. You'll use it as `HEROKU_URL` when deploying the migrator, on Heroku or on a VM.

### 2. Create your PlanetScale database and get credentials

Follow the [PlanetScale Postgres quickstart guide](https://planetscale.com/docs/postgres/tutorials/planetscale-postgres-quickstart) to create a database and generate a password. When creating the password, make sure you select the **Postgres** permission. Copy the Postgres connection string. This is your `PLANETSCALE_URL`.

The **Postgres** permission is required for migration setup and schema copy, not
just for runtime app access. Credentials with only table read/write permissions
may fail during setup.

### 3. Check your Heroku Postgres extensions

Bucardo replicates your data, but it doesn't install Postgres extensions. You'll need to make sure any extensions you use on Heroku are also enabled on PlanetScale **before** starting the migration.

Run this command to see which extensions your Heroku database uses:

```bash
heroku pg:psql -a your-app-name -c "SELECT extname, extversion FROM pg_extension WHERE extname != 'plpgsql' ORDER BY extname;"
```

For each extension listed, enable it on your PlanetScale database before starting the migration. See the [PlanetScale Postgres extensions documentation](https://planetscale.com/docs/postgres/extensions) for supported extensions and how to enable them. If you need help, [contact us](https://planetscale.com/contact).

If `pg_partman` is in that list, read [pg_partman support](#pg_partman-support) before you start -- it needs one manual step.

### 4. Check for blocking vacuum processes

Bucardo creates triggers on your Heroku tables to track changes. In rare cases, a long-running autovacuum process can block trigger creation, which can also block your application's queries. Before starting the migration, check for wraparound vacuum processes:

```bash
heroku pg:locks -a your-app-name
```

If you see any `VACUUM` queries with `(to prevent wraparound)` in the output, wait for them to finish before starting the migration.

### 5. Size your PlanetScale database

**Cluster size:** Choose a PlanetScale cluster with similar CPU and RAM to your Heroku Postgres plan. You don't need to get this exactly right. [Resizing in PlanetScale is an online operation](https://planetscale.com/docs/postgres/cluster-configuration) with no downtime, and you are only billed for the time you use.

**Storage:** Make sure your PlanetScale database has at least **twice the storage** that Heroku reports using. Bucardo is not very space-efficient during migration, and Postgres disk usage can vary significantly between providers. It's not uncommon for a database to use 50% more or less space on PlanetScale than on Heroku. Automatic vacuuming will reclaim the extra space over time after the migration completes.

To check your current Heroku storage usage:

```bash
heroku pg:info -a your-app-name
```

Look for the "Data Size" field. If your Heroku database uses 10 GB, provision at least 20 GB on PlanetScale.

You can adjust your PlanetScale storage at any time via the [Storage tab in Cluster Configuration](https://planetscale.com/docs/postgres/cluster-configuration/cluster-storage).

### 6. Consider your database size and performance

This tool uses **trigger-based replication**. When the migration starts, Bucardo installs triggers on your Heroku database tables. These triggers track every insert, update, and delete so changes can be replicated to PlanetScale.

What this means for your Heroku database:

- **Small to medium databases** (under 10 million rows): You likely won't notice any performance impact. The triggers add negligible overhead.
- **Large databases** (tens of millions to billions of rows): The initial data copy puts additional read load on your Heroku database. The triggers add a small amount of write overhead. For most workloads this is fine, but if your database is already under heavy load, consider:
  - **Upgrade your Heroku Postgres plan temporarily.** A larger plan gives your database more headroom during the migration. You can downgrade or remove it once you're done.
  - **Run the migration during off-peak hours.** Start the initial copy when your app has less traffic.


### 7. Optional preflight SQL checks (recommended)

If you want extra confidence before cutover, run these checks on your source Heroku database:

```bash
# 1) Verify non-default extensions in use
heroku pg:psql -a your-app-name -c "SELECT extname, extversion FROM pg_extension WHERE extname != 'plpgsql' ORDER BY extname;"

# 2) Verify the migrator role can read/write tables (for realistic validation runs)
heroku pg:psql -a your-app-name -c "SELECT table_name, has_table_privilege(current_user, format('public.%I', table_name), 'SELECT,INSERT,UPDATE,DELETE') FROM information_schema.tables WHERE table_schema='public' ORDER BY table_name;"

# 3) Optional table sanity snapshot
heroku pg:psql -a your-app-name -c "SELECT schemaname || '.' || tablename FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"
```

If table privileges are missing for your chosen `HEROKU_URL` user, the migration setup may work but end-to-end validation can be incomplete.

### 8. Check application connection compatibility

Before cutover, verify that every app process can connect with the PlanetScale
connection string, not just `psql` or the migrator. PlanetScale Postgres
connection strings can include libpq-style SSL parameters such as `sslmode`,
`sslrootcert`, and `sslnegotiation`. libpq-based clients handle these directly,
but some drivers and frameworks require driver-specific SSL configuration.

For example, applications using `asyncpg` through SQLAlchemy may fail if
libpq-style SSL query parameters are passed through unchanged. Test web, worker,
sync, and async code paths before switching traffic.

On Heroku, if `sslrootcert=system` works in one client but fails in the deployed
app runtime with a certificate verification error, try the explicit Debian CA
bundle path:

```text
sslrootcert=/etc/ssl/certs/ca-certificates.crt
```

## Where should I deploy the migrator?

Where you run the migrator depends on the size of your **source** Heroku Postgres database.

| Source database size | Where to deploy | Size |
|---|---|---|
| **Up to 100 GB** | Heroku | Performance-M dyno (2.5 GB RAM) |
| **100 GB to 500 GB** | Heroku | Performance-L dyno (14 GB RAM) |
| **Over 500 GB** | A virtual machine | Dedicated-CPU VM (see [VM requirements](#vm-requirements)) |

- **Up to 500 GB:** follow [Deploy on Heroku](#deploy-on-heroku-databases-up-to-500-gb). It's the fastest way to get started: one button, no infrastructure to manage, and you delete the app when you're done.
- **Over 500 GB:** follow [Deploy on a virtual machine](#deploy-on-a-virtual-machine-databases-over-500-gb). Don't run the migrator on Heroku for databases this size.

Wherever you deploy, the migrator is temporary: you remove it after the migration is complete, so oversizing it costs little. When in doubt, go one size up.

## Deploy on Heroku (databases up to 500 GB)

Use this option if your source database is **500 GB or smaller**. For anything larger, skip to [Deploy on a virtual machine](#deploy-on-a-virtual-machine-databases-over-500-gb).

### Choose your dyno

The migrator runs PostgreSQL and Bucardo inside the dyno, so it needs more memory than a typical web app. Memory usage scales with both **data size** and **write volume**.

| Source database size | Dyno | Resize command |
|---|---|---|
| Up to 100 GB | **Performance-M** (2.5 GB) | `heroku ps:resize web=performance-m -a my-migration` |
| 100 GB to 500 GB | **Performance-L** (14 GB) | `heroku ps:resize web=performance-l -a my-migration` |

- **Up to 100 GB:** Performance-M handles the basic workloads. If your database is near 100 GB and has very high write volume or hundreds of tables, use Performance-L instead. 
- **100 GB to 500 GB:** use Performance-L. The initial copy and ongoing replication for large databases can consume several GB of RAM, and smaller dynos will OOM and crash.

### Deploy with the button

[![Deploy to Heroku](https://www.herokucdn.com/deploy/button.svg)](https://www.heroku.com/deploy?template=https://github.com/planetscale/heroku-migrator)

1. Click the button above. Heroku asks for an app name and the config vars `HEROKU_URL`, `PLANETSCALE_URL`, and `PASSWORD`. The optional index-rebuild settings can be left blank to use the defaults (see [Environment variables](#environment-variables)).
2. Wait for the build and release to finish.
3. Resize the dyno to match your database size, then confirm it took effect:
   ```bash
   heroku ps:resize web=performance-m -a my-migration   # up to 100 GB
   heroku ps:resize web=performance-l -a my-migration   # 100 GB to 500 GB
   heroku ps -a my-migration
   ```
4. Open the dashboard:
   ```bash
   heroku open -a my-migration
   ```

You'll be prompted for a password. Enter the `PASSWORD` you set. The username is `admin`.

### Deploy manually

1. Clone this repository:
   ```bash
   git clone https://github.com/planetscale/heroku-migrator.git
   cd heroku-migrator
   ```
2. Create a Heroku app with the container stack:
   ```bash
   heroku create my-migration --stack container
   ```
3. Set the required config vars:
   ```bash
   heroku config:set \
     HEROKU_URL="postgres://..." \
     PLANETSCALE_URL="postgresql://..." \
     PASSWORD="choose-a-password" \
     -a my-migration
   ```
   Optionally, tune the post-copy index rebuild (defaults shown; see
   [Faster initial copy](#faster-initial-copy-deferred-index-rebuild) and the
   [Environment variables](#environment-variables) table). The parallel-jobs
   count can also be changed live from the dashboard before the copy:
   ```bash
   heroku config:set \
     INDEX_REBUILD_WORKERS=4 \
     MAINTENANCE_WORK_MEM=1GB \
     PARALLEL_MAINTENANCE_WORKERS=2 \
     -a my-migration
   ```
4. Deploy:
   ```bash
   git push heroku main
   ```
5. Resize the dyno to match your database size (see [Choose your dyno](#choose-your-dyno)):
   ```bash
   heroku ps:resize web=performance-m -a my-migration   # up to 100 GB
   heroku ps:resize web=performance-l -a my-migration   # 100 GB to 500 GB
   ```
6. Open the dashboard:
   ```bash
   heroku open -a my-migration
   ```

You'll be prompted for a password. Enter the `PASSWORD` you set above. The username is `admin`.

### Watch for memory errors

If the migrator dyno runs out of memory, Bucardo can't keep up with replication, causing delays to grow and potentially cascading into performance issues on your Heroku database. Monitor for R14 errors:

```bash
heroku logs --tail -a my-migration | grep R14
```

If you see R14 errors, resize immediately:

```bash
heroku ps:resize web=performance-l -a my-migration
```

If you're already on Performance-L and still see R14 errors, your workload has outgrown Heroku: abort the migration and [deploy on a virtual machine](#deploy-on-a-virtual-machine-databases-over-500-gb).

### Heroku's 24-hour restart limit

Heroku restarts every dyno at least once every 24 hours, and a restart during the initial copy starts the copy over from the beginning. At roughly 100 GB per hour, a 500 GB copy takes 5 to 8+ hours, which is why larger databases should be migrated from a [virtual machine](#deploy-on-a-virtual-machine-databases-over-500-gb).

Manual restarts reset the 24-hour clock, so restart the migrator dyno right before you click **Start Migration**:

```bash
heroku ps:restart -a my-migration
```

## Deploy on a virtual machine (databases over 500 GB)

Use this option if your source database is **over 500 GB**, or if you've hit Heroku's limits on a smaller one (repeated R14 errors on Performance-L, or a copy that can't finish within Heroku's 24-hour restart window).

**We recommend AWS EC2 with our CloudFormation template.** Everything the migrator needs is already baked in, so there's nothing to install or configure by hand beyond your credentials.

### AWS EC2 with the CloudFormation template

The [CloudFormation template](templates/aws-cloudformation/heroku-migrator-ec2.yaml) provisions an EC2 instance (Ubuntu 24.04) with Docker, builds the migrator from this repository, and runs it as a systemd service. The dashboard is bound to localhost and reached through an SSH tunnel or SSM port forwarding.

The [setup guide](templates/aws-cloudformation/README-heroku-migrator-ec2.md) has the full walkthrough: parameters, tunnel commands, useful commands on the instance, and teardown (delete the stack when the migration is complete).

### Running outside EC2

<a id="vm-requirements"></a>
You can run the migrator on any VM, on another cloud or on-premises. These are the requirements for that setup.

**The machine:**

- **Dedicated CPU cores.** No burstable or shared-core types.
- **Size:** at least 8 vCPU / 32 GB RAM.
- **Disk:** at least **200 GB of SSD** with high provisioned IOPS. 
- **Region:** make sure your machine is in the same region as your PlanetScale database. Avoid cross-provider setups: don't host the migrator on GCP if the target is on AWS, and vice versa.

**The setup:**

- Docker Engine with the Compose plugin, and the migrator image built from this repository (there's no published image).
- Host directories for Bucardo's database, state, logs, and run files, **owned by uid 1000** (the container runs as that user; PostgreSQL refuses to run as root).
- A `docker-compose.yml` that runs the container as `1000:1000`, mounts those directories, mounts `/tmp` as tmpfs with mode `1777`, reads credentials from an `.env` file, binds the dashboard to `127.0.0.1:8080` only, and restarts the container automatically, plus a systemd unit that starts it on boot.
- Larger kernel TCP buffer limits (`sysctl`) for replication over long-distance links. On a non-EC2 VM, set them yourself in `/etc/sysctl.d/99-heroku-migrator.conf` so they persist across reboots:

  ```
  net.core.rmem_max=134217728
  net.core.wmem_max=134217728
  net.ipv4.tcp_rmem=4096 87380 134217728
  net.ipv4.tcp_wmem=4096 65536 134217728
  ```

  Then apply them with `sudo sysctl --system`.
- Only SSH allowed inbound. Reach the dashboard through an SSH tunnel: `ssh -L 8080:localhost:8080 -N user@your-vm-address`.

**Example:**

Build the image and run it with `docker run`.

```bash
docker build -t heroku-migrator .
docker run -it \
  -e HEROKU_URL="postgres://user:pass@host:5432/dbname?sslmode=require" \
  -e PLANETSCALE_URL="postgresql://user:pass@host:5432/dbname?sslmode=require" \
  -e PASSWORD="your-password" \
  -p 127.0.0.1:8080:8080 \
  heroku-migrator
# Then open http://localhost:8080 through the SSH tunnel (Basic Auth user: admin)
```

- **Index-rebuild tuning**:

  ```bash
  -e INDEX_REBUILD_WORKERS=4 \
  -e MAINTENANCE_WORK_MEM=1GB \
  -e PARALLEL_MAINTENANCE_WORKERS=2
  ```

  `INDEX_REBUILD_WORKERS` (parallel index builds) can also be changed live from the dashboard before starting the copy. Peak memory on the target ≈ `INDEX_REBUILD_WORKERS × MAINTENANCE_WORK_MEM`.

## How the migration works

Open **Migration** to review the table check, confirm extensions and storage, and click **Start migration**. Follow the current step here throughout the migration. **Details** shows replication health and lets you export diagnostics. **Logs** lets you switch between setup, Bucardo and index rebuild output.

### Step 1: Setup

The migrator copies your database structure (tables, indexes, constraints) from Heroku to PlanetScale and configures Bucardo replication. This runs on its own and typically takes a minute or two. It then stops and waits for you: no data is copied until you start the next step.

The schema copy skips Heroku management event triggers that call functions in `_heroku`. These triggers can prevent you from reassigning objects owned by a temporary migration role. This affects new copies only. It leaves existing targets and application event triggers alone.

### Step 2: Data sync

If you want to change the number of parallel jobs, expand **Index rebuild settings** and click **Apply** before starting. Click **Start data copy** to copy existing rows from Heroku to PlanetScale. Once the copy and any deferred index rebuilds finish, Bucardo applies changes made during the copy and keeps replicating new writes.

Your Heroku app continues running normally throughout this entire process. You don't need to do anything until you're ready to switch.

For large databases, the initial copy can take hours. You can close the browser and come back later to check estimated progress. Bucardo cannot resume a partial `COPY`, so **Abort migration** is the only way to stop the initial copy. Once replication begins, **Pause sync** lets changes queue on Heroku until you click **Resume sync**.

Bucardo's triggers stay on your Heroku database while paused, so writes still carry trigger overhead. Use **Abort Migration** if you need to remove the triggers entirely.

### Step 3: Switch traffic

When the dashboard shows **Ready to switch traffic**, click **Switch traffic**. The migrator revokes `INSERT`, `UPDATE`, and `DELETE` privileges on migrated tables from the user in `HEROKU_URL`. If other roles can write to the source, stop those writers separately before switching.

For production apps, consider enabling Heroku maintenance mode before clicking
**Switch Traffic**. The migrator blocks writes on the source database, but it
does not update your application's config vars, restart dynos, or verify the app
against PlanetScale. Maintenance mode keeps user traffic out of the handoff
window while you update and test the app.

After a successful switch, your app can still read from Heroku. Inserts, updates, and deletes using the migration role will fail with a permission error.

**Verify the migration.** Now that writes are blocked, the source is frozen and the two databases can fully match — the most reliable moment to check. You can click **Verify Migration** in the dashboard to run an automated source-vs-target comparison. It usually finishes in under a minute and checks, at a high level:

- **Tables, columns, indexes, constraints, and sequences** all present and matching on PlanetScale.
- **Extensions** present and the same version.
- **Row counts** — a random sample of up to 10 tables (skipping any over 10 GB, with a 60s-per-table cap so it never hangs).
- **Pending replication** — every queued change must have been applied to PlanetScale. Run right after Switch Traffic, this often still reports a backlog, which fails the check; it drains on its own, so wait a minute and re-run.

Migrator/Bucardo objects (the `bucardo`, `_ps_migrator`, and `pscale_extensions` schemas) are excluded. The result is `PASSED`, `VERIFIED WITH WARNINGS`, or `FAILED` — review any warnings or failures before completing. It does not modify either database, so you can re-run it as many times as you like.

Then update your app to use PlanetScale:

```bash
heroku config:set DATABASE_URL="your-planetscale-connection-string" -a your-app-name
```

> [!WARNING]
> If your app has a Heroku Postgres add-on attached, `DATABASE_URL` may be owned
> by the add-on attachment rather than being a normal config var. In that case,
> `heroku config:set DATABASE_URL=...` can fail with `Cannot overwrite attachment
> values`. Preserve or rename the old attachment, then detach the attachment that
> owns `DATABASE_URL` before setting the PlanetScale URL.

Your app restarts and begins using PlanetScale. Test it to make sure everything works.

If something goes wrong, click **Revert Switch** in the dashboard. This runs the inverse `GRANT` command to restore write access to your Heroku database, so your app can write to Heroku again immediately.

During **Switch Traffic** or **Revert Switch**, you may see PostgreSQL warnings about `pg_stat_statements` privileges in the dashboard/API output. These warnings are expected on some Heroku Postgres setups and do not mean the switch or revert failed.

### Step 4: Complete

Once you've verified everything is working on PlanetScale, click **Complete Migration** in the dashboard. This removes Bucardo's replication triggers from your Heroku database.

After that:

1. Remove the migrator: on Heroku, `heroku apps:destroy my-migration`; on a VM, `sudo systemctl disable --now heroku-migrator`, then delete the VM.
2. Remove the Heroku Postgres add-on from your main app when you're confident everything is working.

## Running another migration (rerun)

If you want to run another migration test after finishing one:

1. Create a fresh PlanetScale target (database/branch and credentials) and use that as the new `PLANETSCALE_URL`.
2. Keep or reset `HEROKU_URL` depending on your source test dataset.
3. Update the migrator's config vars. On Heroku:
   ```bash
   heroku config:set \
     HEROKU_URL="postgres://..." \
     PLANETSCALE_URL="postgresql://..." \
     PASSWORD="your-password" \
     -a my-migration
   ```
   On a VM, edit `/opt/heroku-migrator/.env` and run `sudo systemctl restart heroku-migrator`.
4. Open the dashboard and start a new run.

Using a fresh PlanetScale target for each rerun keeps validation clean and avoids mixing data from previous migration attempts.

## Verify cleanup completed

After **Complete Migration**, you can confirm Bucardo objects were removed from the source:

```sql
SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'bucardo_%';
SELECT count(*) FROM pg_namespace WHERE nspname = 'bucardo';
```

Expected result for both queries: `0`.

## Expected warnings vs failures

Some output looks alarming but is expected:

- **Usually safe to ignore:** warnings about `pg_stat_statements` privileges during **Switch Traffic** / **Revert Switch**.
- **Requires action:** authentication failures, SSL/certificate errors, inability to find/start Bucardo sync, or repeated `phase=error` in dashboard status.

When in doubt, use the dashboard logs first, then verify current phase/state in the Details panel before retrying an action.

## Typical timing by phase

Actual durations depend on table count, row size, indexes, and source database load.

- **Setup (schema + Bucardo config):** often 30 seconds to a few minutes.
- **Initial copy:** from minutes to hours on large databases.
- **Validation checks:** sampled SQL checks and application smoke tests are recommended after initial copy and during replication.
- **Switch/Revert/Cleanup actions:** usually seconds to a minute.

Plan migration windows around the **initial copy** and your post-copy validation checklist.

## Environment variables

| Variable | Required | Description |
|---|---|---|
| `HEROKU_URL` | Yes | Heroku Postgres connection URL |
| `PLANETSCALE_URL` | Yes | PlanetScale Postgres connection URL |
| `PASSWORD` | Yes | Password to access the migration dashboard |
| `DISABLE_NOTIFICATIONS` | No | Set to `true` to disable migration progress notifications to PlanetScale (enabled by default) |
| `INDEX_REBUILD_WORKERS` | No | How many indexes to rebuild in parallel after the initial copy (default `4`). See [Faster initial copy](#faster-initial-copy-deferred-index-rebuild). |
| `MAINTENANCE_WORK_MEM` | No | `maintenance_work_mem` applied to each index build, e.g. `1GB` (default `1GB`). Allocated per concurrent build. |
| `PARALLEL_MAINTENANCE_WORKERS` | No | `max_parallel_maintenance_workers` per index build (default `2`). |
| `DISABLE_INDEX_DEFERRAL` | No | Set to `true` to keep all indexes in place during the initial copy (disables the speedup below; default `false`). When `true`, `INDEX_REBUILD_WORKERS`, `MAINTENANCE_WORK_MEM`, and `PARALLEL_MAINTENANCE_WORKERS` have no effect. See [Faster initial copy](#faster-initial-copy-deferred-index-rebuild). |

## Faster initial copy (deferred index rebuild)

You have two options for how indexes are handled during the initial copy.

### Option A: Deferred index rebuild (default)

This is the default behavior (`DISABLE_INDEX_DEFERRAL` is `false`). To speed up the initial
copy, the migrator drops the target's **secondary and unique indexes before copying** and
rebuilds them **after** the copy completes. Building indexes once in bulk is far cheaper than
maintaining them row-by-row during `COPY`, and it keeps a single bad index from being able to
restart a multi-hour copy.

How it works:

1. After the schema is copied, the migrator records the exact definition of every secondary
   and unique index (and any foreign keys that depend on a dropped unique) in a dedicated
   `_ps_migrator` schema on the target, then drops them. **Primary keys are kept.** Drops use
   `RESTRICT` (never `CASCADE`); any index with a dependent that cannot be fully reconstructed
   is left in place and recorded as skipped, while the rest are still dropped.

2. The initial copy runs against the index-light tables.
3. When the copy finishes, **delta replication is paused** and the indexes are rebuilt in
   parallel (`INDEX_REBUILD_WORKERS` at a time). Progress and any failures are shown on the
   dashboard.
4. If every index rebuilds, replication resumes automatically. If any index fails, the run
   **pauses for review** so you can fix the issue and **Retry Failed Indexes**, or **Proceed
   Anyway** (replication resumes; the affected tables stay slower until you add the index
   manually). One failure never stops the others.

The parallelism, per-job memory, and parallel-maintenance-workers of this rebuild are tunable
with `INDEX_REBUILD_WORKERS`, `MAINTENANCE_WORK_MEM`, and `PARALLEL_MAINTENANCE_WORKERS` (see
the [Environment variables](#environment-variables) table).

### Option B: Keep all indexes in place (optional)

If you'd rather not drop and rebuild anything, set `DISABLE_INDEX_DEFERRAL=true`. All indexes
stay in place for the entire initial copy. This is **optional** and **off by default** —
you only need it if you specifically want to avoid the drop/rebuild step. The trade-off is a **slower initial copy**, because every index is maintained row-by-row as
data is copied.

When `DISABLE_INDEX_DEFERRAL=true`, there is no post-copy rebuild, so
`INDEX_REBUILD_WORKERS`, `MAINTENANCE_WORK_MEM`, and `PARALLEL_MAINTENANCE_WORKERS` have **no
effect** and the dashboard hides the index-rebuild tuning control.

## pg_partman support

pg_partman is supported, with one manual step: pause pg_partman maintenance before you start, and resume it on PlanetScale after cutover. Everything else is automated. The migrator replicates your **leaf partitions** and recreates the partitioned parent through the schema copy. The `partman` schema is not replicated, because its config and template tables can't be.

### Before you start: pause pg_partman maintenance

**Pause the job that calls `partman.run_maintenance_proc()`** (usually a pg_cron entry) and leave it paused until after cutover. With pg_partman's default `automatic_maintenance = 'on'`, new partitions can appear on the source db, so an unpaused job during a long copy can quietly leave rows behind.

You can leave pg_partman installed on your PlanetScale database if you've already set it up; the schema copy handles a schema that already exists. Letting the schema copy install it for you works too.

### Your partition sets are re-registered automatically

Right after the schema copy, the migrator reads your partition configuration from the source and recreates it on PlanetScale, so maintenance keeps working after cutover. 

Two cases still need your attention, both reported in the Setup Log:

- **Sub-partitioned sets.** pg_partman's own dump function covers single-level sets only, so if you use sub-partitioning (`partman.part_config_sub`) re-register those by hand after cutover.
- **A partition set that failed to register on PlanetScale.** This shows as a warning in the Setup Log and does *not* stop the migration; all your data is still copied. Only pg_partman's settings for that table are missing on PlanetScale, so no new partitions will be created for it until you register it again with `partman.create_parent()` after cutover, using the same settings as on Heroku.

Then resume maintenance on PlanetScale.

## What is Bucardo?

[Bucardo](https://bucardo.org/Bucardo/) is an open-source PostgreSQL replication system that uses triggers to track changes. When a row is inserted, updated, or deleted on the source database, Bucardo's triggers record the change and asynchronously replicate it to the target.

This approach is useful for migrations because:

- **No downtime during the copy phase.** Your app keeps running while data is being replicated.
- **Works with any PostgreSQL host.** Bucardo doesn't need special configuration on the source or target. It just needs standard PostgreSQL connections.
- **Handles large databases.** The initial copy runs in the background and ongoing replication handles the delta.

The trade-off is that triggers add a small amount of overhead to every write on your source database. For most workloads this is negligible, but for write-heavy databases under heavy load, you'll want to monitor performance. Note that pausing replication stops data transfer but does **not** remove the triggers -- every write still has trigger overhead while paused. Pause Sync is available once Bucardo finishes the initial copy and enters delta replication. The initial copy itself cannot be paused. If you need to fully stop the impact on your source database, use the **Abort Migration** button in the dashboard to remove all triggers.

## Can I connect this to a Heroku follower/replica?

No. The migrator must connect to your **primary** Heroku Postgres database.

Bucardo works by installing triggers on the source database tables. These triggers fire on every INSERT, UPDATE, and DELETE to record changes for replication. Installing triggers requires write access to the database (Bucardo also creates a `bucardo` schema and tracking tables on the source).

Heroku followers are read-only replicas. You cannot create triggers, schemas, or tables on them. If you point the migrator at a follower, the setup step will fail when it tries to install triggers.

Use the connection URL for your primary database (`DATABASE_URL`), not a follower.

## Need help?

We offer **complimentary hands-on migration assistance** for Heroku migrations on a case-by-case basis. [Reach out to learn more](https://planetscale.com/contact).

If you prefer to run Bucardo manually instead of using this tool, see the [migration scripts on GitHub](https://github.com/planetscale/migration-scripts).

For troubleshooting notes from real Heroku cutovers, see [Heroku migration field notes](docs/heroku-migration-field-notes.md).

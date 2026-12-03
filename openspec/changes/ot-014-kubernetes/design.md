# Design

## Context

See proposal.md for motivation. Observed on 2026-11-25:

- `deploy/k8s/base` has backend, web, an Ingress and a CNPG cluster with
  barman-cloud backups. `overlays/example` holds placeholders. Nothing in the
  gate renders them.
- Secrets are `deploy/secrets/<level>/<name>.sops[.env]`, encrypted to
  post-quantum age keys only; `secrets.sh` rejects others. A `local` level
  exists and machines can be assigned to it.
- With `DEV_MODE=false` the backend requires an OTLP endpoint, Turnstile, MX
  validation and SMTP configuration. A collector that is down doesn't block startup
  (observability spec).
- SMTP always uses TLS: implicit on 465, STARTTLS otherwise.
- The collector reads Docker's json-file logs, which a cluster doesn't have.
- The repository is public, and CI publishes images to GHCR from `main` only.
  Both packages pull anonymously (checked 2026-11-25).
- Kustomize refuses a `secretGenerator` file outside its own directory, but can
  use a directory elsewhere as a base.
- CI doesn't run `just ci`; it has its own jobs.
- The host has 12 cores, about 22 GiB of available memory, 164 GiB of free
  disk, KVM and QEMU. `kubectl` and `helm` are installed; `talosctl` has no
  version set, and there is no `argocd` CLI or virsh.
- Patterns to reuse: `~/Work/dev-workflows/k8s/` and its
  `talos-cluster-bringup.md` and `dr-rehearsal.md` runbooks.

There are no domain, application or schema changes: everything is in `deploy/`,
`scripts/`, the justfile, CI and docs.

## Goals / Non-Goals

**Goals:** learn by running the pieces a real cluster has; one source of config
shared with compose where practical.

**Non-Goals:** high availability across nodes; hiding Kubernetes behind an abstraction;
parity of every compose convenience.

## Hypothesis

We believe the SOPS operator can decrypt, in the cluster, secrets encrypted to a
post-quantum age key, and that ArgoCD can hold back a workload until it has.

Slice 1 tests it with throwaway secrets. It holds if, from commits alone:

- the Secret appears with exactly the right values, including `$`, `#`, quotes,
  `=` and multiple lines;
- changing one restarts the pod that uses it, with the new value;
- the cluster's key fails on a `prod` file and on the Talos secrets;
- an undecryptable secret committed together with a new image leaves the old pod
  serving and the new one not started, and the status names the secret;
- ArgoCD's Redis and repo-server hold no plaintext;
- `just secrets-check` passes.

Checked in source on 2026-11-25: sops-secrets-operator 0.22.5 embeds SOPS 3.13.3
and age 1.3.2, and SOPS parses hybrid (`age1pq1`, `AGE-SECRET-KEY-PQ-1`) keys from
3.12.0. Nothing has been run.

**Result (2026-11-25): holds, with two changes to the plan.**

- Values match Git byte for byte (compared by hash), awkward ones included. A
  changed secret was served 56 s after the push. With only its own key, the
  cluster can't read the Talos secrets or any `prod` file.
- A dump of ArgoCD's Redis contains the `SopsSecret` and its ciphertext (the
  controls) and no plaintext or base64 of it. The repo-server has no key; a
  search of its files found no plaintext, but also no ciphertext, so that search
  alone proves nothing.
- Undecryptable secret plus new image, five runs: the old pod served throughout,
  the new image never started.
- **Changed: secret names carry a version (D3).** With the operator unreachable,
  its stale "Healthy" let the new image start with the old secret. Repeated with
  a versioned name, the workload waited, stayed blocked when the operator came
  back and couldn't decrypt, and recovered 29 s after the revert.
- **Changed: `retry.refresh` (D10).** With unlimited retries alone, a failing sync
  retried its own revision and ignored the revert (7 minutes, until terminated by
  hand). With it, reverts recovered in 41–46 s.
- About 10,000 requests across all runs, none failed.

### Slice 1 drills (2026-11-25)

With the canary workload on the local cluster and a request loop running: about
14,000 requests in these drills, none failed. Times are from the push.

| Drill | Outcome | Time | Limit |
| --- | --- | --- | --- |
| Deploy a new image | running, one pod | 115 s | 10 min |
| Roll back (revert) | previous image running | 89 s | 10 min |
| Drift: workload replicas | reverted | 2 s | 15 min |
| Drift: ArgoCD's own setting | reverted | 18 s | 15 min |
| Drift: the root Application | reverted | 70 s | 15 min |
| Image that doesn't exist | old pod serves; `k8s-status` names it; Degraded after the 300 s deadline | revert 41–74 s | |
| Missing secret | old pod serves; status names the secret | revert 112 s | |
| Undecryptable secret | see Result | revert 29–46 s | |
| Manifest the API rejects | old state serves; status names the resource | seen at 32 s, revert 92 s | |
| Overlay that doesn't render | old state serves; status names the file | 192 s (was 331 s before the shorter grace period) | |
| Repository unreachable | workload serves, and restarts; status says so | clean 6 s after it returned | |

Not yet tested: a machine restart (slice 2).

Rebuild (1.10, 2026-11-25): `k8s-down`, then `k8s-up` by the operator; seven
Applications Synced and Healthy, the secret decrypted and `k8s-status` clean within
5 minutes of the node registering. CoreDNS and the ArgoCD pods waited for the
network and the Redis password, as expected, and nothing needed a hand.

### Slice 2 so far (2026-11-26)

- The edge: Traefik's LoadBalancer Service gets `10.5.0.100` from Cilium's LB-IPAM,
  announced over L2 on the VM bridge; `k8s-up` maps `todo.k8s.test` to it in
  `/etc/hosts`. Cilium only applies a changed setting on restart, so its pods now
  roll on config changes (`rollOutCiliumPods`); before that, L2 announcements were
  on in the ConfigMap and off in the agent.
- TLS: a local CA whose key is a `local` SopsSecret, so it survives rebuilds and is
  trusted once; it is name-constrained to `k8s.test`. cert-manager issues the
  edge's certificate. TLS 1.3 negotiates `X25519MLKEM768`; `just smoke` passes
  (28 checks), Chromium trusting the CA through the NSS store, without
  `ignoreHTTPSErrors`.
- First boot with development mode off found, in order: five settings the overlays
  lacked (Argon2 cost, token lifetimes; the example overlay too), the app owner
  unable to create `pg_stat_statements` (now a CNPG `Database` with that extension,
  in the base), and a sender name with parentheses, which the backend can't parse.
  Each was named by `k8s-status` and stopped by the 300 s progress deadline, with
  web serving throughout.
- Sign-in (2.5): the operator registered in Chromium over TLS with an emailed
  code from Ethereal and reached the dashboard as a Member; one verified account in
  the database, no backend warnings.
- Email: a Mailtrap sandbox was replaced by Ethereal (Mailtrap allows 50 a month);
  `backend-v1` to `backend-v2`, the old one pruned.

### Slice 2 drills (2026-11-26)

With the app on the local cluster and a loop on the host requesting a page and the
readiness endpoint every 0.2 s. Times are from the push, or from the action.

| Drill | Outcome | Time | Requests failed | Limit |
| --- | --- | --- | --- | --- |
| Deploy (47c6baf → 962508e) | both running alone | 46 s | 1 of 694: a page, as web stopped | 10 min, none |
| Roll back (revert), after web's `preStop` | previous images running alone | 110 s | 0 of 1,064 | 10 min, none |
| Backend image that doesn't exist | old pod serves; `k8s-status` names the pod and image at 91 s | clean 71 s after the revert | 0 of 1,552 | |
| Database stopped (CNPG fencing), 49 s | readiness 503 (and 8 timeouts) within 4 s; pages kept loading; no backend restart | ready 16 s after it returned | pages 0 of 183 | |
| VM restart (`talosctl reboot`) | everything healthy by itself; 1 verified account before and after | API 60 s, serving 130 s | all, from +5 s to +125 s (accepted) | |

The deploy's lost request was web stopping while Traefik still routed to it; the
backend already waits before draining. Web now has a 5 s `preStop` sleep, and the
rollback after it lost nothing. Roll back ran against the same schema: main added
no migration between the two commits; 7.1 found such a rollback couldn't work,
and fixed and tested it.

### Slice 3 so far (2026-11-26)

- Garage with barman-cloud (3.1): Garage v2.6.0 in a container, with the plugin
  v0.16.0's own sidecar image as the client (barman 3.20.1, boto3 1.43). A base
  backup of Postgres 18 and its WAL arrived, requests were path-style
  (`http://<host>:3900/<bucket>?...`), and boto3's default request checksums
  were accepted without the `when_required` workaround other S3 clones need. A copy
  restored with `barman-cloud-restore` and `barman-cloud-wal-restore` recovered
  a row written after the backup. Garage checks the signing region (`garage` here),
  so the ObjectStore's credentials need a region.
- Garage on the host (3.2): `k8s-up` starts it after the bridge, on
  `10.5.0.1:3900` only, with host networking so ufw applies (Docker's published
  ports bypass it); its key is the `local` SopsSecret `garage-s3-v1`, imported, so
  host and cluster share it (until 8.1's review: the cluster now reads with a
  read-only key). An object written before `k8s-down` was read after
  `k8s-up` by a pod using that Secret. Up to `k8s-status` clean: 6 min 21 s.
- The VM died overnight (2026-11-27 00:57): systemd-oomd killed the terminal
  `k8s-up` ran from, at 30.3 of 33.5 GB with 3 GB swapped, and QEMU was in its
  scope. The VM now runs in its own scope with `ManagedOOMPreference=avoid`. The
  rebuild started empty, as slice 2's did: what 3.3 stops.
- Backups (3.3): the barman-cloud plugin 0.9.0 (v0.16.0) in `cnpg-system`. The
  local overlay restores (`bootstrap.recovery`) from the newest backup; the first
  run is `just k8s-db-init`, which creates the Cluster from `overlays/local-initdb`
  and refuses if the bucket holds any object. The workloads Application ignores
  `spec.bootstrap` (`RespectIgnoreDifferences`), so switching the overlay left the
  running database alone. A restored cluster archives to the same `serverName`, on
  its new timeline, with `cnpg.io/skipEmptyWalArchiveCheck` (honoured by the plugin
  v0.16.0), so a rebuild needs no commit. The cost: the store isn't checked for
  another cluster's archive, which on one VM there can't be.
- Verified: WAL archiving and a base backup arrived (7 objects, 4.4 MB); a Cluster
  set to restore from an empty path never started ("no target backup found",
  recovery pods retrying, no primary) and `k8s-status` named it; `k8s-db-init`
  refused with backups present and changed nothing.
- The ScheduledBackup's immediate backup ran before the database pod had the
  plugin's sidecar and failed ("requested plugin is not available"). It now syncs
  in wave 1, after ArgoCD's CNPG health check passes. `k8s-status` now names a
  database that isn't ready, or whose archiving or last backup failed; it didn't
  see that failure.

### Slice 3 restore drill (2026-11-27)

Row 1 of a drill table (`ot014_drill`, kept for 3.7) written at 07:28:44, after
the 07:22 base backup; its WAL segment was archived at 07:28:45 after a forced
switch, and was in Garage before the destroy.

| Step | Time |
| --- | --- |
| `k8s-down` | 3 s |
| `k8s-up` to its last line | 3 min 16 s |
| Database restored and healthy, from `k8s-up` | 5 min 49 s |
| First backup on the new timeline (wave 1) | 20 s after that |
| `k8s-status` clean, from `k8s-up` | 6 min 25 s |

Row 1 and all 13 migrations were back, on timeline 2, and the backend and web
served through the edge with nothing done by hand. Newest data recovered: the
last archived segment. Without a forced switch that lags by up to
`archive_timeout` (CNPG's 5 min), so a rebuild can lose up to the last 5 minutes
of writes. Accepted locally; another environment sets its own. The archiver
counted 12 failures between 07:34:33 and 07:34:44, while the restored instance
promoted; Postgres retried, and `00000002.history` and every segment since
arrived. Object keys repeat the name (`overkill-todo-db/overkill-todo-db/`),
from `destinationPath` and `serverName`; changing either would orphan the
existing backups, so it stays.

### Slice 3 storage outage (2026-11-27)

Garage stopped (`docker stop`) for 2 min while a loop requested a page and
readiness every 0.2 s; row 2 written and its segment switched, and a backup
requested, during the outage.

| Step | Outcome | Time |
| --- | --- | --- |
| Archiving fails | `k8s-status` names `ContinuousArchiving` (exit status 4) | 11 s after the stop |
| Backup during the outage | fails cleanly ("exit status 1"); `k8s-status` names `LastBackupSucceeded` | 107 s |
| Garage back (`./scripts/k8s.sh garage`) | row 2's segment archived; `ContinuousArchiving` true | 53 s after the restart |
| Backup after | completed; `k8s-status` clean | 10 s after that |

Requests: 0 of 2,942 failed; no pod restarted. The 53 s is Postgres's archiver
waiting before it retries.

### Slice 3 replicas (2026-11-27)

Three instances (3.6), healthy 46 s after ArgoCD synced: one primary and two
streaming replicas, cloned from the primary. With `method: any, number: 1`
Postgres lists both replicas as `quorum` (`ANY 1 (...)`), not one as `sync`: each
commit waits for whichever replica confirms first, which is D15's intent. Memory,
idle: 64 to 106 MiB per instance (limit 512 MiB); the VM's available memory fell
from 8.38 to 8.24 GiB and QEMU's resident memory rose from 9.17 to 9.42 GiB. The
limits allow up to 1 GiB more than one instance under load.

### Slice 3 failover drills (2026-11-27)

A pod wrote a numbered row each second through `-rw` with the app's credentials,
another read through `-r` each second, and the host loop requested a page and
readiness every 0.2 s. Times are from the action.

| Drill | New primary | Writes failed | Reads failed (`-r`) | Readiness 503 | Pages failed |
| --- | --- | --- | --- | --- | --- |
| Primary pod force-deleted (db-1) | db-2 at 21.1 s | 23.7 s (20 attempts) | not running | 19 s | 0 |
| Switchover db-2 → db-3 | healthy at 13.1 s | 4 attempts, about 4 s | 0 | 18 requests | 0 |
| Switchover db-3 → db-2 | healthy at 17.4 s | 5 attempts, about 5 s | 1 of 202 | 18 requests | 0 |

All 304 confirmed rows were present afterwards. The backend never restarted;
its readiness turned 503 while `-rw` had no primary, and back by itself. WAL
archiving continued from each new primary (timeline 3 after the failover, 5 after
the switchovers), and each old primary rejoined as a streaming replica; CNPG
restarted each demoted primary's container once. The one failed read was during
the second switchover: `-r` includes the primary, so a read can land on the one
being demoted. Reads that must not fail belong on `-ro` (replicas only), with
D15's backend change. A switchover was triggered by setting the Cluster's
`status.targetPrimary`, which is what `kubectl cnpg promote` does; the plugin
isn't installed.

Second restore, after the failover drills (`just ci` ran with the cluster down,
for memory): 333 rows on timeline 5, every segment archived, then `k8s-down` and
`k8s-up`. All 333 rows were back on timeline 6, with three instances, two replicas
streaming and a first backup completed; `k8s-status` clean 6 min 54 s after
`k8s-up` started. Its last step, the `/etc/hosts` line, failed: the sudo it was
given had expired, and the rest needs none.

### Unplanned VM loss (2026-11-27 18:29)

The kernel's OOM killer (a global OOM, not systemd-oomd) killed QEMU while the
host ran formal-verification jobs and the VM together, load average about 80.
Its own scope only steers oomd; the kernel picks the largest process, the VM.
Kept as is: protecting the VM would make the kernel kill the operator's apps
instead. Heavy jobs and the cluster don't overlap. The failed scope stayed loaded
and blocked `k8s-up`; `k8s-down` now resets it, and the preflight names it. After
`k8s-down` and `k8s-up` the database restored from Garage by itself: all 333 rows,
timeline 7, `k8s-status` clean. Nothing was lost, the last writes having been
archived hours before.

### Slice 3, streaming Barman proof (3.8, 2026-11-27)

On the host, in throwaway containers: Postgres 18; a Barman server built from
PGDG packages, streaming over the slot `barman` with `pg_receivewal` and taking a
`pg_basebackup`; `barman-cloud-backup` as `post_backup_retry_script` and
`barman-cloud-wal-archive` as `pre_archive_retry_script`, both with
`--addressing-style path`, into its own Garage. Row 1 before the backup, row 2 in
a WAL file Barman finished (…04), row 3 only in the open one (…05.partial);
then Postgres killed outright, the `.partial` copied to Garage under its
segment's name, and the plugin v0.16.0's `barman-cloud-restore` and
`barman-cloud-wal-restore` used to restore. All three rows were back; replay
ended inside …05 at the end of its records ("invalid record length", the zeroed
rest), so row 3 came from the `.partial`.

- Barman 3.21.0 failed it: its `backup.info` has a field (`whpg_dbid`) the
  plugin's Barman 3.20.1 rejects. The server is pinned to the plugin sidecar's
  Barman (3.20.1), and they move together.
- Barman's streaming user needs a `pg_hba` replication rule; Barman's own role
  needs `pg_checkpoint`, `pg_read_all_settings`, `pg_read_all_stats`,
  `pg_monitor`, `pg_signal_backend` and execute on the backup functions.
- Expected from Barman's docs, not yet seen: a `retry` hook script is retried
  until it succeeds, so a Garage outage holds up Barman's WAL processing while
  streaming continues into its own directory. 3.12's outage drill checks it.

### Slice 3, Barman in place (3.9–3.11, 2026-11-27)

- Barman 3.20.1 runs on the host (`deploy/k8s/barman/`, PGDG packages on a pinned
  Debian), started by `k8s.sh` after Garage, host networking, its volume kept by
  `k8s-down`. It reaches the primary through CNPG's managed `rw` Service of type
  LoadBalancer at `10.5.0.101`, from its own Cilium pool; the edge pool now
  selects only Traefik, which it didn't before, so whichever Service came first
  could have taken the edge's address. Postgres sees Barman as `10.5.0.1`, so the
  `pg_hba` rules hold to the bridge.
- The role is a CNPG-managed superuser with replication, as in Barman's own
  setup: least privilege needs `GRANT EXECUTE` on the backup functions, which
  CNPG can't declare.
- Two pushes, so the database always had a backup path: Barman beside the
  plugin's archiving first (streaming, its first backup 1.5 min after the sync,
  uploaded by the hook), then the plugin's archiving and the ScheduledBackup
  removed. After that Garage received WAL only from Barman's hook. CNPG copied
  the slot `barman` to both replicas (`synchronizeReplicas`).
- A bug: `barman -q list-backups` prints nothing, so the entrypoint took its
  "first" backup every loop, six in seven minutes; `-q` dropped, the extras
  deleted from Barman and Garage. The image's tag now includes a hash of its
  build files, or the fix wouldn't have been rebuilt.
- `k8s-up` copies Barman's `.partial` to Garage before the database restores (3.11);
  `k8s-db-init` refuses while Garage or Barman hold a backup, and no longer
  requests a plugin backup: Barman takes the first one by itself.

### Slice 3, Barman drills (3.12, 2026-11-28)

A writer on the host inserted a numbered row each second through `10.5.0.101`
with the app's credentials, logging to the host, so its record outlived the VM.

| Drill | Outcome | Time |
| --- | --- | --- |
| VM killed (`kill -9` on QEMU), then `k8s-down`, `k8s-up` | all 44 confirmed rows back, the last committed 11 ms before the kill; `k8s-up` copied Barman's `…41.partial` to Garage; timeline 8 | database ready 10 min 42 s after `k8s-down` started |
| Primary pod force-deleted | 73 confirmed rows, none missing; Barman streamed from the new primary over the synchronised slot, `barman check` clean | new primary 20.1 s; writes failed 19 s |
| Barman stopped 113 s | `k8s-status` named it within 12 s; the slot held 16 MB a switched segment (48 MB); requests 0 of 1,766 failed, writes 0 of 115 | slot caught up 27 s after the restart, WAL in Garage 33 s after |
| Garage stopped 162 s | Barman's upload hook failed and retried, holding its WAL processing (two finished segments waiting); streaming went on, slot lag 0 | uploads within 1 s of Garage's return |

- Without the `.partial` copy the VM-kill restore would have stopped at the last
  finished segment, losing the newest rows; with it, every confirmed row came back.
- After the restore Barman continued by itself: pg_receivewal finished the old
  timeline's file, streamed the new one, and uploaded the history files.
- During the Garage outage `k8s-status` said only "barman check command timed
  out": the check waits behind the stuck hook. Visible, but vague; slice 5's
  alerting should look at the hook's failures.
- The rebuild took longer than slice 3's first drills (10 min 42 s against about
  6): three instances, each cloned in turn.

### Why a failover takes 20 s (2026-11-28)

From the operator's and db-2's logs for the 3.12 primary kill: failure noticed
0.2 s after the kill, db-2 chosen at 2.5 s, then 16 s waiting for CNPG's primary
lease (a Kubernetes Lease, `leaseDurationSeconds` 15, retried every 2 s), and
promotion in milliseconds. A force-deleted primary can't release the lease, so it
has to expire; a switchover releases it (`releasedLeaseDurationSeconds` 1),
hence about 5 s there. The lease keeps two primaries from ever both taking
writes. Kept at CNPG's defaults: a shorter one (`spec.primaryLease`, say 6/4/1 s
for about 8 s) makes a primary that can't renew within the deadline stop itself,
and here the API server shares one VM with a host that has run out of memory, so
it would trade slow failovers for needless ones. Patroni's default lease is 30 s.
Revisit with API server latency from slice 5.

### Slice 4, client address through the edge (4.1, 2026-11-28)

Requests from the host to `10.5.0.100`, and a throwaway `traefik/whoami` behind
Traefik on its own host name (removed after):

- No SNAT on the way in: Traefik's access log has `ClientHost` 10.5.0.1, the
  host's bridge address, and the primary sees Barman's stream from 10.5.0.1
  through its LoadBalancer (`pg_stat_replication.client_addr`). Policies can
  match those sources by address.
- Traefik, with no `trustedIPs`, replaces a client's `X-Forwarded-For` and
  `X-Real-Ip` with the connection's address (10.5.0.1 for a forged
  203.0.113.9), as the contract's item 2 wants.
- It passes `CF-Connecting-IP`, `Forwarded` and `X-Analytics-Client-IP` through
  as the client sent them. Nothing behind the edge reads them today; 4.4 must
  overwrite `X-Analytics-Client-IP` (item 2) before Umami (slice 6) relies on it.

### Slice 4, network policies (4.2, 2026-11-28)

Built from traffic, not guesses (D16): 15 minutes of Hubble flows (45,102)
while smoke ran, Barman took a backup and the primary switched over, then
the policies under Cilium's audit mode while every component's pods were
recreated, a chart re-fetched, a registration email sent, a volume made and
deleted, and the same app traffic again. The only audited flows from real
workloads were the ArgoCD controller retrying a repo-server pod just deleted.
Enforcement then took 108 s from the push (Cilium's pods restart).

Under enforcement, allowed and working: smoke (28), a registration (Turnstile
on 443 and Ethereal on 587 seen leaving), `barman check` and a backup,
streaming from Barman and both replicas, a switchover to db-1 with Barman
following, a volume deleted by the provisioner's helper pod, and ArgoCD
syncing this commit. Refused, tested from a pod in a new namespace and from
debug containers inside web, backend and Traefik: anything to the database but
the backend's 5432 and the instances' own traffic; web reaching anything;
backend reaching web, the database's status port, the API server, ArgoCD, Garage
or port 80; Traefik reaching the database, ArgoCD or the internet; the new pod
reaching anything but DNS. The only drops logged were those tests. From the
host, the app's role on `10.5.0.101` hits the new `pg_hba` reject, and the two
LoadBalancer addresses answer only on 80/443 and 5432. Every operator path
tried through `todo.k8s.test` (`/dashboard/`, `/metrics`, `/argocd`,
`/pgadmin`, `/stats/login`, Traefik's `/api/rawdata`) is the web app's own
page or a 404; `/stats/` should 404 under the edge contract (4.4).

Found on the way: `k8s-check`'s schema generator closed the `anyOf`/`oneOf`
branches in Cilium's policy schema, which only require a field, so every
valid policy failed; it now leaves those open, and a misspelt field still fails.
`CiliumClusterwideNetworkPolicy` with `endpointSelector: {}` also selects
Cilium's health endpoint; its health is unaffected on one node.

Rebuild under the policies (`k8s-down`, `k8s-up` by the operator, 19:44):
Hubble's certificate Job ran, the database restored from Garage (the recovery
Job's egress) and both replicas joined, every Application Synced and Healthy,
smoke passed, and no workload's traffic was dropped but one: Traefik checking
for a new version at `update.traefik.io`, now turned off in its values.

The rebuild found a slice 3 bug, not a policy one: Barman couldn't resume,
because the restore stopped one segment short of what Barman had received
and Postgres started a new timeline there. Barman keeps the last finished
segment in its streaming directory when there is no `.partial`, to know where
to resume, and doesn't archive it. A graceful `k8s-down` makes exactly that:
CNPG switches WAL as the primary stops. `k8s-up` copied only `.partial` files,
so that segment never reached Garage. This time it held only the shutdown's
checkpoint and switch (read with `pg_waldump`), so nothing was lost; under
writes it would have been their last segment. 3.12's VM kill left a `.partial`
and so didn't show it. `k8s-up` now copies whatever Barman's streaming
directory holds. Barman recovered with `barman receive-wal --reset` (an empty
`.partial` on the new timeline, after which it archived the old segment) and
a backup to cover the fork.

### Slice 4, admission and memory (4.3, 2026-11-28)

Before: every namespace already had Pod Security, at Talos's `baseline`
default where unlabelled, and only Cilium, Hubble's Job and the control plane
lacked memory limits (D12 lists why some still do). ArgoCD's `baseline` label
was stale: its whole chart passes `restricted`, checked by server dry run with
`warn` set, since `enforce` alone checks only pods, not their controllers.

The default went to `restricted` on the running node with `talosctl patch`
(no reboot) and in the committed patch for `k8s-up`, checked against a fresh
`talosctl gen config`; patch lists are appended, so `kube-system`'s exemption
isn't repeated. Server dry runs in a new unlabelled namespace, the app's and
ArgoCD's: a privileged container, a host path, the host network and a root
container are all rejected; a compliant pod is accepted. A pod with no limit
in the app namespace gets 256 MiB.

`local-path-storage` was the hole left (the operator's catch): `privileged`
lets anyone who can start a pod there have root on the node, and the
provisioner's Role can, while it ran as root, unhardened, and started helpers
from `busybox:latest`. Now both images are pinned by digest, the provisioner is
hardened and an admission policy holds the namespace to the helpers' shape
(D12). The provisioner refuses a helper template that adds a capability, so
the helpers drop the rest of containerd's defaults instead. Tested: a volume
made, written as uid 26 into a 0700 directory, and deleted, its directory
gone from the node; the helpers ran from the pinned digest with 13
capabilities dropped and only `/var/mnt/local-path/` mounted. As the
provisioner's own service account, its helper's shape is admitted and the
host root, a sibling path, privileged, an added `SYS_ADMIN`, the host network
and PID namespace, an unpinned image, an init container and no seccomp are each
denied with their reason; `kubectl debug` on the provisioner and a pod started
by the cluster admin are denied too. An admin can still delete the policy.

Memory hog: a pod limited to 64 MiB reading 300 MiB into memory, beside an idle
neighbour with the same limit. The kernel's cgroup OOM killer ended it three
times in 75 s (`OOMKilled`, exit 137); the neighbour and every other pod in
the cluster kept their restart counts.

### Slice 4, the edge contract (4.4, 2026-11-29)

The compose README's contract on Traefik, Umami's half left to slice 6:

1. `/stats/` answers 404 for any method: a base Ingress path sends it to the
   backend, which has no such route (Traefik's `noop@internal` answers 418, and
   web's fallback 200). The path is `/stats/`, not `/stats`: Traefik matches an
   Ingress `Prefix` as a string, and `/stats` took `/statsfoo` from web.
   Umami's two `Exact` paths, being more specific, win over it.
2. The client address: no forwarded header is trusted (`trustedIPs` empty), so
   `X-Forwarded-For` and `X-Real-Ip` are the connection's address, which Umami
   will read (`CLIENT_IP_HEADER`, the README's second Traefik option, since
   Traefik can't set a header to the client's address). An entry-point
   middleware drops `X-Analytics-Client-IP`, `CF-Connecting-IP`,
   `True-Client-IP`, `X-Client-IP` and `Forwarded` on every request, which
   4.1 found passing through.
3. A `umami` middleware chain in Traefik's namespace strips `/stats` and drops
   `Cookie` and `Authorization`, for Umami's Ingress to name.

Checked with `traefik/whoami` standing in for Umami, routed as Umami will be,
and requests carrying a forged address in each of those headers, a cookie and
a bearer token: on the two paths it saw `/script.js` and `/api/send`,
`X-Forwarded-For: 10.5.0.1` and none of the rest; on a plain route the cookie
and token arrived and the forged addresses didn't. `/stats/`, `/stats/login`,
`/stats/script.jsx`, `/stats/api` and `/stats/api/send/x` were 404; `/stats`
and `/statsfoo` stayed web's, as with compose's Caddy. Smoke passed. Left for
slice 6: `scripts/check-analytics-visitors.sh` against a real Umami, and its
network policies, which the stand-in needed.

### Slice 5, memory and pod logs (5.1, 2026-11-29)

Memory with slices 1–4 running, after a rebuild: the VM uses 3.1 GiB of its
11.85 (8.4 GiB available, most of the rest page cache); pods 3.0 GiB of it,
the API server 1.1 GiB alone. The host has 10.2 GiB available with the VM up.
Compose's observability stack is limited to 2.3 GiB in all (collector 256 MiB,
Tempo 512, VictoriaLogs 256, VictoriaMetrics 512, vmalert 128, Alertmanager
128, Grafana 512, postgres_exporter 64), so at its limits the VM would use
about 5.4 GiB. Decided: all of it, nothing trimmed. The host's risk doesn't
change with it: the VM is capped at 12 GiB whatever runs inside.

Pod logs, tested before building on them: `collector/pods.yaml`, merged over
compose's `config.yaml` by a second `--config`, so only the logs pipeline's
receiver differs and every processor, redaction included, is shared. It reads
the CRI files of the app's containers (backend, web, Postgres, Traefik) and
names them as compose does. The pinned collector ran it over 500 lines copied
from the node after traffic carrying secrets (a magic-link JWT and an email in a
query string, a sign-in code, a password, a Postgres error quoting an email),
plus synthetic backend lines (an email and token as fields and in the message,
a JWT in plain text, a line split across two CRI records). No secret survived
anywhere in the output, bodies included. Each source parsed: backend lines
kept their identity, severity and trace; the split line was rejoined;
Traefik's access lines, which have no message, got `METHOD path status`.

Found: CNPG wraps every Postgres line as `{"msg":"record","record":{...}}` at
level `info`, so the body was the word "record" and every error looked like
info. The message is now `record.message`, and severity Postgres's own
`error_severity` (`LOG` as info, `ERROR` as error). `just obs-check` validates
the merged pair as well as `config.yaml`.

### Slice 5, the stack on the cluster (5.2, 2026-11-29)

App images moved to bcc6259 (main's tip; no migration since 47c6baf) first.

Built as planned: `deploy/observability/kustomization.yaml` reads compose's
files, images by digest (`k8s-check` fails if they leave compose's). Two
collectors: the log agent (`agent.yaml` + 5.1's `pods.yaml`) in its own
`privileged` namespace sends parsed lines unredacted over OTLP to the main
collector (`config.yaml` + `cluster.yaml`), which runs every processor.
postgres_exporter runs beside the database, in the app's namespace, as a
`monitoring` role (pg_monitor only, its own secret), verifying CNPG's CA.
Every policy is beside what it serves; the app's side (backend OTLP and probe,
the exporter) is in the stack's files, so the base knows nothing of it.
Fixed on the way: the backend's endpoint was gRPC's port (4317); it speaks
OTLP over HTTP (4318).

Redaction, split, tested before deploying (copied-shape CRI lines through
agent and main collector in Docker): every secret removed but one Traefik
wrote, `email=carol%40example.com`. The email rule now matches `%40` too
(compose's as well).

On the cluster, policies under audit mode: every flow of the stack
FORWARDED, no AUDIT verdict; then enforced, no drop. Verified: traces from
edge and backend (edge and backend spans join in one trace), logs from all
four sources (backend, web, db, edge), metrics (`pg_up`, the backend probe,
every scrape target `up`), an alert emailed through Ethereal
(`alertmanager_notifications_total{integration="email"}` 1, no failure),
Grafana's sign-in and all three datasources, nothing of the stack reachable
on the edge's address. Probes carrying secrets (a sign-in, a magic-link JWT
and URL-encoded email in a query string, a registration, a reset code) left
nothing in traces, and nothing in logs but one value, below.

Found:

- **The backend logs rejected input.** `ValidatedJson` logs
  `tracing::error!("Validation error: {:?}", e)`, whose Debug form carries each
  failing field's value: a malformed reset code appeared in VictoriaLogs, and a
  failing password or email would too. No second-line rule can know such a
  value. The backend's (main's) code, so compose has it too. Fixed on main
  (81903e1: field names and a fixed rejection kind, never values).
- **Health checks make traces.** The HTTP layer skips health routes, but
  `health_check` and `health_ready` carry their own `#[tracing::instrument]`,
  which, without a parent, start a trace each. The spec's "Health checks do not
  flood traces" fails wherever the backend runs; kubelet's probes make it worse
  here. Also main's code; fixed on main (55132ac).
- **Grafana 13 updates its bundled plugins at start** from grafana.com
  (Tempo, Prometheus and the rest), unpinned; under a read-only root the update
  fails and leaves them unregistered. Here preinstall is off and the logs
  plugin is installed at compose's version by an init container. Then pinned
  in compose too, at the operator's request (2026-11-30): downloaded plugins
  on the data volume win over the image's even with preinstall off, so both
  remove all but the pinned plugin before Grafana starts (compose's
  `grafana-plugins`, the cluster's init container; `k8s-check` keeps them
  equal). Grafana then runs exactly the image's plugins plus that one.
- An ungraceful host restart forked the restore at Barman's exact position:
  `receive-wal --reset` and a backup, as 4.2 found.
- Traefik's spans stopped for about two minutes while Cilium restarted to leave
  audit mode, then resumed by themselves.

Re-verified on 55132ac (main merged, images bumped): the same probes, plus a
malformed email and a body that isn't JSON, left no value in logs or traces;
the backend logged `fields=code:code`, `fields=email:email` and `kind=syntax`.
No health trace in 3 minutes of kubelet's and the collector's probes, against
about 15 a minute before. The spec holds but for D6's accepted trace context.

### Slice 5, the backup alert (5.3, 2026-11-30)

Backups are taken outside the cluster (D7a), so nothing in it knew when one
succeeded, and the backend's job metrics don't cover them. "Succeeded" means a
finished base backup in Garage, what a rebuild restores from, not Barman's
local copy: an upload hook failing, or Garage down, counts as failing.

Built (chosen with the operator over the host's Barman serving a metric, which
sees only its own side and needs a listener on the host): a CronJob,
`backup-check` in the local overlay, every 15 minutes. It runs the barman-cloud
plugin's sidecar image at `BARMAN_PLUGIN_VERSION`, by digest (`k8s-check` holds
it there), whose Barman reads the catalog the plugin restores from. The image
has no shell, so the check is a short Python script on Barman's own catalog
(its `end_time` carries a zone; the CLI's list prints local ctime). It sends
one gauge, `backup.last_success_timestamp` (0 with no finished backup), to
the collector over OTLP/HTTP JSON with no SDK. It reads Garage with a key of
its own that can only read the bucket (`garage-s3-readonly-v1`; `k8s.sh`
imports it, allows read and denies the rest): writes and deletes were refused.
Its policies, both directions including the collector's side, are beside it,
so the stack doesn't know it.

The rules (`BackupNotSucceeding` at 26 hours on `last_over_time(…[14d])`, so a
check that goes quiet still fires once its last backup is that old;
`BackupCheckNotReporting` when it never reported for an hour) are in
`alerts/cluster/`, loaded only by the cluster's `alert-rules` ConfigMap:
compose's vmalert loads `alerts/*.yml`, and compose prod backs up with
`pg_dump` and emits no such metric. vmalert-tool tests cover daily backups
(quiet), 26 hours (quiet at exactly 26 h, fires 30 s later), a silent check,
an empty bucket and a check that never reports; mutated expectations fail.

Verified: policies under audit mode, every flow of the check allowed, no
AUDIT verdict; then enforced, and the scheduled run succeeded. The value in
VictoriaMetrics matched Barman's newest backup (03:00:32 UTC). With the
threshold lowered to an hour by a temporary commit (reverted), the alert fired
(the newest backup 17 h 50 m old) and Alertmanager sent one email, none
failed; the operator saw it in Ethereal. Back at 26 hours, both rules inactive.

Supersedes OT-001 4.1–4.4 (its Kubernetes observability, never built; OT-001
is archived and left as it is): 5.2 and slice 4 did what they asked, here,
with the policies, secrets from SOPS and checks in `just ci`.

### Slice 6, analytics (6.1, 2026-12-01)

Built as D9 says: `deploy/analytics/` is a component the local overlay lists,
in its own `restricted` namespace. Umami runs compose's image by digest
(`k8s-check` compares it) with compose's settings, but for
`CLIENT_IP_HEADER=x-forwarded-for`: Traefik trusts no forwarded header, so that
is the connection's address (4.4). Read-only root filesystem, non-root, two
small `emptyDir`s. Its Ingress is the two `Exact` paths with
`traefik-umami@kubernetescrd`, under the app's host with its own certificate
(the app's is in another namespace). `umami-db` is a one-instance CNPG cluster
with no plugin, no WAL archiving and no ScheduledBackup; Umami's
`DATABASE_URL` is the `uri` of the Secret CNPG generates, so the database has
no SOPS secret. `umami-v1` (`APP_SECRET`) and `umami-admin-v1` are.

A database nobody backs up comes back empty from any rebuild, with Umami's
default `admin`/`umami` and no site, and Umami migrates only as it starts. So
(chosen with the operator over compose's by-hand setup) the site's ID is
pinned in `web-config`, and `./scripts/k8s.sh analytics-init` makes any
database match it: it restarts Umami if the schema is missing, sets the admin
password from `umami-admin-v1`, and creates the site with that ID (3.5.0's
create-website API takes one). Idempotent. Its first live run found that a
password change ends the session, and that an unknown site is a 200 with a
null body, not a 404; both fixed.

Retention is compose's script and SQL, run by a daily CronJob (04:30 UTC) on
the database's own image: `retention.sh --once` runs the SQL once, pushes the
metric only on success, and fails the Job if either fails. Compose's loop is
unchanged. `AnalyticsRetentionNotSucceeding` was already loaded by the
cluster and takes `last_over_time(…[14d])`, so one push a day is enough.

Policies: Traefik → Umami (both sides), Umami → its database, retention → the
database and VictoriaMetrics (with VictoriaMetrics' side in `observability`),
the CNPG operator → the instance's status port (its namespace list in
`cluster/policies`), the instance → the API server. Under audit mode the only
AUDIT verdicts were Umami's start reaching three public addresses on 443:
`checkpoint.prisma.io`, Prisma's CLI telemetry from the migration Umami runs,
which `DISABLE_TELEMETRY` doesn't cover. `CHECKPOINT_DISABLE=1`, in compose
too; then none, with every path exercised (Umami's start, a new database from
nothing, retention, the visitor check). Enforced.

Verified:

- Client address: `check-analytics-visitors.sh` sends from two of the host's
  own addresses (10.5.0.1, and 10.5.0.250 added to the bridge for the test;
  `SOURCE_A`/`SOURCE_B`), every request forging `X-Forwarded-For` and
  `X-Analytics-Client-IP` alike. 3 page views from 2 Visitors, so the forged
  header was overwritten and the real one arrived; no address in a dump of
  the database. Again under enforcement.
- Routes: `/stats/script.js` 200, `/stats/api/send` routed to Umami;
  `/stats/`, `/stats/login`, `/stats/api`, `/stats/script.jsx`,
  `/stats/api/send/x` 404. The web's `config.js` carries the site ID.
- Retention: an event and session 91 days old deleted, 89 days old kept; the
  metric in VictoriaMetrics (age about 0 s) and the alert's expression false.
- No analytics in the account backups: Garage's bucket holds only
  `overkill-todo-db/`, Barman knows only that server, no Cluster has a backup
  plugin or ScheduledBackup, and the backed-up database has no `umami`
  database or role.
- A lost analytics database: `umami-db` deleted, ArgoCD recreated it, and
  `analytics-init` brought Umami and the site back.

### Barman stranded at the fork, fixed for good (2026-12-01)

The third time (after 4.2 and 5.2): after a graceful `k8s-down` and `k8s-up`,
Barman stopped streaming, and `BackupNotSucceeding` fired at 41 hours. Cause,
found by running `pg_receivewal` by hand: `k8s-up` copies Barman's newest
finished segment to Garage, so the restore replays all of it and promotes
timeline 16 exactly at its end (0/84000000). Barman resumes there on timeline
15. Postgres answers a `START_REPLICATION` at a timeline's exact end with the
next timeline at once, without entering streaming, and `pg_receivewal` treats
any answer but streaming as an error with no message (`could not send
replication command "START_REPLICATION": `). The server logs nothing. Barman
retries every 30 s, for ever. A fork mid-segment (3.12's VM kill) streams fine.

The earlier fix by hand, `receive-wal --reset` and a backup, skips WAL: reset
starts at the server's current position, so WAL from the fork to then never
reaches Garage, and without the backup a rebuild would restore only to the
gap. Instead, Barman's loop (`deploy/k8s/barman/run.sh`) checks each turn
whether its newest streaming file is a finished segment that the server's
timeline history (`TIMELINE_HISTORY` over a replication connection) says ends
its timeline. If so, it writes the empty `.partial` that `--reset` would, but
for the child timeline at the fork. Tried by hand first in a scratch
directory: streaming started on timeline 16 at 0/84000000 and fetched every
segment since. Left alone: a finished segment not at a fork, a `.partial`, a
segment on the current timeline. Deployed: Barman resumed on 16 at the fork,
archived the old segment, caught up with no gap; a backup at 20:38 reached
Garage, the backup check read it, and the alert resolved.

### Slice 7, rebuild from nothing (7.1, 2026-12-01/02)

**Found first: a rollback across a migration could not work.** The backend
migrates at startup with sqlx, which by default refuses a database holding a
migration the binary doesn't know (`VersionMissing`), so a reverted backend
would have crash-looped behind the old pod. Slice 2 couldn't see it: no
migration between its images. Fixed on `main` (31eab19: `ignore_missing`, with
a test that failed before with exactly that error, and one that an edited
migration still fails), then a comment-only migration to roll back across
(7604043); both published, merged here.

**Rebuild.** A writer pod inserted a numbered row each second into
`ot014_drill` through `-rw`, its log streamed to the host; stopped, and
Barman's flush position confirmed equal to the primary's, so every confirmed
row's WAL had reached Barman. Then `k8s-down`, and everything else removed
but the Garage and Barman volumes and the two keys: the Barman image, the
generated configs, every file in the state directory.

| From `k8s-down` (21:23:13) | Time |
| --- | --- |
| cluster gone | 5 s |
| `k8s-up` started (cleanup, the operator's step) | 1 min 18 s |
| `k8s-up` done | 4 min 48 s |
| app serving through the edge (primary restored) | **7 min 33 s** |
| all three instances | 11 min 10 s |
| `k8s-status` clean | **11 min 37 s** |
| `analytics-init` done | 11 min 59 s |

From `k8s-up` alone: serving 6 min 15 s, clean 10 min 19 s. Every table's row
count and the drill table's checksum matched the baseline; the newest row was
8103, written 21:22:48. Timeline 17, `barman check` clean. `k8s-down` stops
Barman before the VM, so it held a `.partial` and the restore forked
mid-segment: the fork fix (above) wasn't needed. Analytics came back empty, as
designed, and `analytics-init` restored it in 3 s.

**Creation interrupted, and a second rebuild** (with 7604043 running): the
operator stopped `k8s-up` at "waiting for the Kubernetes API", ran `k8s-down`
(which cleaned the half-built cluster) and `k8s-up` again, which succeeded with
no leftovers. Serving 10 min 48 s after that `k8s-up` started, clean at
11 min 18 s (`k8s-up` itself took 6 min this time, against 3.5). 879 rows,
newest 8294, checksum identical; all 14 migrations; timeline 20.

**Every scenario, on the rebuilt cluster** (a host loop requesting a page and
readiness every 0.2 s ran through each drill):

| Scenario | Result |
| --- | --- |
| Deploy (31eab19 → 7604043, a migration) | both running alone 108 s after the push; migration applied |
| Roll back, against the newer schema | 31eab19 running alone 82 s after the revert, on 14 migrations, no restart; 2,250 requests, 0 failed |
| Manual change (web replicas, a ConfigMap value) | both reverted in 2 s |
| Broken image (a digest that doesn't exist) | old pod served, 5,186 requests, 0 failed; `k8s-status` named the pod and image; clean 62 s after the revert |
| Invalid manifest | `k8s-check` fails naming the resource and field (schema), or the kustomization (render) |
| Cluster can't write to the repository | ArgoCD holds no repository credentials (public HTTPS); no Secret holds a GitHub token or key |
| Repository unreachable (Cilium deny on the repo-server) | `k8s-status` named the failed fetch in 18 s; 780 requests, 0 failed; clean 5 s after |
| Cluster reads only its own environment | the cluster key refuses every `prod` file and the Talos secrets; a `local` one decrypts |
| Secret changes (Umami's `APP_SECRET` to `umami-v2`) | Umami restarted on it 48 s after the push (hash equal in Git, Secret and pod); `umami-v1` pruned |
| Smoke checks | 28 passed; `X25519MLKEM768` negotiated |
| Database unavailable (fenced 45 s) | readiness 503 within 4 s (8 timeouts), pages 0 failed; ready 9 s after, no restart |
| Machine restarts (`talosctl reboot`) | API +71 s, serving +140 s, clean +163 s; drill rows identical |
| Primary fails (force-deleted under the writer) | new primary 22.5 s; 22 failed attempts over 22 s; 133 of 133 confirmed rows; pages 0 failed; no backend restart |
| Planned switchover | writes back in about 2 s (3 attempts); pages 0 failed; Barman followed to timeline 19 |
| Backup storage unavailable (Garage stopped 3 min) | 1,796 requests, 0 failed; `k8s-status` showed Barman's check timing out; the WAL switched meanwhile in Garage 2 s after it returned |
| Unneeded connection refused / only the edge reaches the backend / decrypted secrets not exposed | from a new namespace: both databases, backend, web, Umami, ArgoCD's repo-server and Redis, VictoriaMetrics, Grafana, Garage, the API server and the internet refused; DNS reachable (control) |
| Operator tools stay private | `/stats/` beyond the two paths 404 (6.1); nothing but 80 and 443 on the edge (4.4) |
| Privileged workload rejected | privileged, host network and host path refused, in a new namespace and the app's |
| Workload exceeds its memory limit | the test pod OOM-killed and restarted; no other pod restarted |
| Not enough resources | with the VM up, `k8s-up`'s preflight refused (10 GiB available, 14 needed) and changed nothing |
| Rebuild never silently starts empty / backups stop succeeding | unchanged since 3.x and 5.3 (no backup: the database waits; the alert fired for real on 2026-12-01) |
| Local development unaffected | `ci-checks` (compose database, backend, fuzzing, e2e) green with the cluster up |
| Member signs in | the operator registered over TLS with a code from Ethereal and reached the dashboard: verified, one live session (after the fix below) |

**Found on the way: both Ethereal accounts had stopped authenticating** (`535`),
the backend's and Alertmanager's, so no registration code and no alert could
be sent; nothing said so until something tried. One new account replaced
both, as `backend-v3` and `alertmanager-smtp-v2` (the documented rotation),
checked by an SMTP login before use. A sandbox account is disposable:
`k8s-status` can't see this, and the alert path itself is unmonitored until
slice 8 or production gives it a heartbeat (noted in Open Questions).


### Review fixes before the merge (8.1, 2026-12-03)

A review of the merge PR (#32) found these, each checked against the code first:

- Barman's `run.sh` died on its first loop with a new volume: an unmatched
  glob stays literal in `sh`, and `$((0x????????))` is fatal. Reproduced in the
  image's `sh`; the loop now skips a name that doesn't exist. Every drill so
  far kept the Barman volume, which is why none saw it.
- `k8s-db-init` read "no backups" from a stopped Barman, and so could replace
  the database while Barman held backups; it now fails closed, as the Garage
  check above it does. `k8s-up`'s copy of Barman's newest WAL skips a file
  `barman cron` archived (and so uploaded) between glob and copy, instead of
  aborting. `k8s-down` deletes its ufw rules by their comment, so a reboot
  that took the bridge doesn't strand them. `secrets.sh decrypt` checks for
  yq, without which every file looked like one a machine may read.
- Garage's read-write key left the cluster: the cluster only restores, so the
  ObjectStore reads with `garage-s3-readonly-v1`, and `garage-s3` is the host's
  alone (`machines: false`, re-keyed, renamed `garage-s3-v2`, left out of the
  workloads Application). The cluster's age key can still read the old version
  in git history; rotating the key itself is for production.
- Reloader restarted nothing, as no workload opted in, though D3 counted on it:
  the five Deployments that read a Secret (backend, Umami, Grafana,
  Alertmanager, postgres-exporter) now carry `reloader.stakater.com/auto`.
- The two admission policies now refuse a container-level seccomp or
  `procMount` override; local-path's demands the helper's exact capability
  drop (all of containerd's defaults but `DAC_OVERRIDE`) and no service
  account token in the provisioner's helpers, whose template sets
  `automountServiceAccountToken: false`.
- Secrets off the host's command line: Barman's and Garage's go to `docker run`
  by name from the environment, Umami's admin password to jq on stdin. One
  remains: `garage key import` takes the key only as an argument, for a moment,
  once per new volume.
- Smaller: ArgoCD's repo-server reaches public addresses only (as the backend
  does); Barman's `pg_hba` lines are `hostssl`; analytics retention checks its
  database's certificate (`verify-full`); the CNPG Postgres and Garage images
  are pinned by digest; the database Cluster has `Prune=false`; the backup
  check fails on points the collector rejects; the Alertmanager init container
  refuses an SMTP username that isn't a plain address; the example overlay has
  what a `DEV_MODE=false` backend needs and TLS.
- Alerts: a retention CronJob that never succeeds left no series, which the
  OT-005 rule reads as "not deployed"; the cluster adds
  `AnalyticsRetentionNotReporting` (`alerts/cluster/analytics.yml`, unit
  tested). `BackupCheckNotReporting`'s summary said "for an hour" of a 14-day
  window, and emails no longer print an empty `Dashboard:` line.
- CI's observability job ran one of `obs-check`'s checks; both now run
  `scripts/obs-check.sh`.

Left as they are: CI can't apply secrets-check's "values changed, name didn't"
(it compares with HEAD; the pre-commit hook applies it), and `/api` as an
Ingress prefix also takes `/api-anything` to the backend, which answers 404.

### What slice 7 changed for later slices

- The backend ignores migrations it doesn't know, so a revert across a
  migration works; this holds only while every migration stays
  backward-compatible (`backend/migrations/README.md`).
- A rebuild from nothing: serving in about 6–11 minutes from `k8s-up`, clean
  in about 10–11, every confirmed row back; then `analytics-init`.
- The Ethereal sandbox accounts can disappear: check one with an SMTP login
  before trusting email or alerts.

### What slice 6 changed for later slices

- Barman follows a restore's new timeline by itself when it forks at
  Barman's position (the graceful-down case): slice 7's rebuild shouldn't
  need `--reset`.
- A rebuild (slice 7) starts analytics empty: run `./scripts/k8s.sh
  analytics-init` after it. Visit counts before it are gone, by design.
- A database added to the cluster needs its namespace in the CNPG operator's
  egress list (`cluster/policies/cnpg-system.yaml`), and Traefik's egress
  names every backend it routes to.
- An image's start-up can phone home through a dependency its own switches
  don't cover (Prisma here): audit mode is what finds it.
- VictoriaMetrics hides the newest 30 s from queries (`-search.latencyOffset`):
  a check straight after a push sees nothing yet.

### What slice 5 changed for later slices

- A new workload's telemetry needs a policy both ways: its egress to the
  collector, and the collector's ingress from it (a separate policy in
  `observability` is fine; policies add up).
- The stack's images, and Grafana's one pinned plugin, must match compose's;
  `k8s-check` enforces both. Grafana runs only its image's plugins plus that
  one.
- `observability-logs` is the second `privileged` exception, held to its
  shape by admission like `local-path-storage`.
- A rule only the cluster can evaluate goes in `alerts/cluster/`, with its
  tests in `alerts/tests/`; anything in `alerts/*.yml` also pages compose.
- Health routes start no trace, and rejected input is logged by field name
  only (main's fixes, 55132ac and 81903e1): a new probe or extractor keeps
  both.

### What slice 4 changed for later slices

- Every new pod reaches nothing but DNS until a policy allows it, in both
  directions: a new component comes with its policies (D16), tried under
  Cilium's audit mode first, and a drill pod needs its own.
- Every namespace is `restricted` by default, and any container without a
  memory limit gets 256 MiB from its namespace's `LimitRange`; a namespace
  needs one when it is added. A `privileged` exception gets an admission
  policy holding it to its pods' shape, as `local-path-storage` has.
- The backend's egress is the database, DNS, and public 443 and 587; the
  OTLP collector (slice 5) must be added to it.
- Images by digest everywhere the cluster runs something unreviewed; tags move.
- A graceful `k8s-down` leaves Barman holding a finished segment, not a
  `.partial`; `k8s-up` now copies either. A restore that forks exactly at
  Barman's position is followed by Barman itself (2026-12-01); one that forks
  before it still needs `barman receive-wal --reset` and a backup.
- Umami's route (slice 6) is two `Exact` Ingress paths with the
  `traefik-umami@kubernetescrd` middleware, reading `X-Forwarded-For`.

### What slice 3 changed for later slices

- The database restores on every creation; the first run is `just k8s-db-init`.
  Anything that recreates the Cluster (a rename, a storage change) restores it.
- Resources that need a component's sidecar or webhook go in a later sync wave
  than what they depend on; ArgoCD's CNPG health check makes that work.
- Slice 4's policies must allow the database's egress to Garage
  (`10.5.0.1:3900`), the instances' replication between themselves, and the
  operator and the barman-cloud plugin reaching the instances; a pod in the
  database's namespace must pass `restricted`, as the drill pods had to.
- Backups are Barman's: anything that changes the primary, its address or its
  slot must keep streaming working (slice 4's policies: Barman to `10.5.0.101`).
- The host runs short of memory with the VM up (the oomd kill); measure before
  slice 5, as planned, and expect to trim.
- A switchover drops writes for about 5 s and a failover for about 25 s; the
  backend rides both without restarting.

### What slice 2 changed for later slices

- Every cluster setting change needs its consumer to restart or reload; check it
  took effect in the running component, not just in its ConfigMap (Cilium).
- Overlay generators need the base's namespace, or references silently miss.
- Compose's app user is a superuser and CNPG's isn't: anything a migration needs
  extra privilege for goes in CNPG's `Database` resource.
- Pods behind Traefik need a pause before stopping (`preStop`), or a rollout drops
  requests.
- Images come only from `main` commits whose CI published them; merge that commit.

### What slice 1 changed for later slices

- An overlay can't be emptied: Kustomize refuses to render one, and ArgoCD refuses
  to prune an Application to nothing. The canary's removal left the app's namespace.
- Secrets get versioned names (D3), and ArgoCD needs `retry.refresh` (D10).
- Wait for `.status.sync.revisions` to name the commit before judging a result.
- Traefik reads a client's trace context before any middleware, so D6's test comes
  first in slice 2, and the edge isn't chosen until it has run.
- The VM takes 12 GiB, and the host had about 15 GiB available with it up.
  Measure before slice 5.

## Decisions

**D1. One Talos VM under QEMU.** One control-plane node that also runs
workloads; about 4 vCPU, 12 GiB of memory and 40 GiB of disk. Immutable and
API-only, and it matches the runbook. _Alternatives:_ kind or k3d (containers,
not a VM); k3s on Debian (brings its own CNI, ingress and storage).

**D2. Cilium.** CNI and network policy, replacing kube-proxy, from the existing
install script's values without its gVisor setting, kept in one file used by both
the bootstrap and the Application. `k8s-up` applies `helm template` output
server-side, under the release name and namespace ArgoCD uses, so no unmanaged
Helm release is left behind. Hubble's certificates use `method: cronJob`: the
default, `helm`, generates a CA while rendering and reuses it through a cluster
lookup ArgoCD's rendering doesn't have, so every render would differ and roll
pods. _Alternative:_ Flannel, which doesn't enforce NetworkPolicy.

**D3. ArgoCD, with secrets decrypted by an operator.** ArgoCD v3.6.3, full
install without Dex and notifications, chosen by the operator of this project,
who wants to practise it. sops-secrets-operator 0.22.5 decrypts; ArgoCD only
handles ciphertext, which is the style its docs recommend.

- Each cluster secret is a `SopsSecret` at
  `deploy/secrets/local/<name>.sops.yaml`, with an explicit namespace. Only
  `data` and `stringData` are encrypted, so names stay reviewable. No `local`
  secrets exist yet, so this is their only copy; compose's local values are
  unencrypted defaults and stay as they are.
- `secrets.sh` learns that one extra form in its path checks, `store`,
  `file_recipients`, `check`, `sync` and `new`. `.sops.yaml` gets a rule per level
  for it, before the level's general rule (first match wins), that sets
  `encrypted_regex`. `decrypt` writes compose's files and skips it. The check also
  rejects one that isn't a `SopsSecret` or has an unencrypted value.
- The Talos secrets are an opaque `talos.sops`, so the source's include never
  hands ArgoCD or the operator a file the cluster's key can't read (D4).
- The workloads Application has two sources: that directory, including only
  `*.sops.yaml`, and the kustomize overlay. Kustomize can't read files outside
  its directory, and one Application lets waves order both.
- `SopsSecret`s sync in an earlier wave, with a custom health check that is
  healthy only when the operator says so. Waves across separate Applications
  wouldn't hold back an ordinary commit, since each syncs on its own.
- `secrets-check` fails if values change and the name doesn't (agreed
  2026-11-25).
- The `SopsSecret` and its Secret share a versioned name (`canary-v2`), which
  workloads refer to. Any change to the values bumps it: a new name has no status
  until the operator decrypts it, and a pod can't start without its Secret.
  `PruneLast` keeps the previous version until the new one is in use.
- Reloader restarts pods if a Secret is changed in place all the same.
- The age key is mounted only in the operator.

Accepted limits: the operator doesn't verify SOPS's file-level MAC, so removing
or replacing a field isn't detected by decryption (Git review is the control);
anyone who can create a `SopsSecret` in a namespace and read its Secrets can
decrypt with it, here only the operator of the cluster; and its ClusterRole can
manage all Secrets. Its status has no observed generation, so an old "Healthy"
is read for a new revision while the operator is down (tested).

_Alternatives:_ decrypting while ArgoCD renders, by a plugin or KSOPS (puts
plaintext in ArgoCD's Redis and the key in its repo-server; KSOPS 4.5.1 does
support these keys); Flux (decrypts SOPS itself, but not the tool to be learned);
projectcapsule's sops-operator 0.11.0 (bundles its own age code, whose recipient
parsing looks X25519-only). _Fallback:_ a plugin sidecar running our SOPS.
_Rejected:_ Sealed Secrets: RSA wrapping breaks the security spec's
post-quantum-only requirement for committed secrets.

**D4. The cluster is a `local` machine.** Its age key is generated on the host,
added under `machines:` with `env: local`, and placed in the cluster at
bring-up. It can't read `prod`, and we don't grant it any. `secrets.sh` always
adds an environment's machines as readers (its `only:` narrows people alone),
so slice 1 adds a per-secret `machines: false` exception, used for the Talos
secrets: the cluster must not read the keys to its own control plane.
Observability and analytics get their own `local` secrets (Grafana, Umami, its
database). _Alternative:_ `also:` on the `prod` files, which would let a local
machine read production secrets.

**D5. Development mode off.** Turnstile uses Cloudflare's published test keys;
SMTP uses a sandbox account (agreed 2026-11-25), since a mail catcher would need a publicly trusted
certificate. Both are `local` secrets. The OTLP endpoint names the collector
that arrives in slice 5. _Alternative:_ `DEV_MODE=true`, which would skip the
startup checks this is meant to exercise.

**D6. Traefik edge, private CA.** Traefik matches the intended production edge;
cert-manager issues from a local CA. Plain HTTP redirects to HTTPS, which the
smoke suite requires. Smoke trusts the CA through `NODE_EXTRA_CA_CERTS` and the
browser's trust store. If Chromium ignores that store, add an env-gated
`ignoreHTTPSErrors`, off by default. Slice 4 implements the compose
README's edge contract.

The edge must start each trace, ignore a client's `traceparent` and log the trace
ID; the backend trusts what the edge sends. Traefik's entry point extracts
incoming trace context before any middleware (read in its source, 2026-11-25),
so stripping the header in a middleware looks too late, and turning propagation
off would also stop the backend joining the trace. Slice 2 tests this before
building on Traefik. If it fails, as we expect, the operator chooses between
Caddy with the existing rules as the edge, and a small header-stripping hop in
front of Traefik. Either way it is settled before slices 3–5.

**Result (2026-11-26): fails.** Traefik v3.8.0 (chart 43.0.0) in Docker, OTLP to
a collector, a header echo behind it, and a request carrying a forged
`traceparent` and `tracestate`:

| Setup | Forged ID reaches the backend | Edge's span and access-log trace ID |
| --- | --- | --- |
| Default | yes, `tracestate` too | the forged one |
| Headers middleware deleting both | yes: re-injected after the middleware | the forged one |
| Entry-point tracing off, plus that middleware | no | none: the edge neither traces nor logs an ID |

Without a client header each request got a new trace. Traefik 3.8 has no option
to ignore incoming context (`--help`, 2026-11-26).

**Decided (2026-11-26): Traefik as it is, risk accepted by the operator.** On the
cluster a client can choose a request's trace ID, which the backend adopts and
returns in `X-Trace-Id`, so the observability scenario "Client-supplied trace
context is ignored" fails there, and only there: compose's Caddy still strips it.
A client could join its requests to a trace it knows the ID of, or make traces
collide; it gains no access. Slice 5 checks the rest of that spec, and 8.2 adds
this to the threat model's edge assumptions.

**D7. Backups go to S3-compatible storage on the host.** Garage in a container
with its own volume, reached over the VM bridge, with the barman-cloud plugin
installed in the cluster. Slice 3 first proves Garage with barman-cloud,
path-style addressing included; verified in 3.1 (Garage v2.6.0). A normal
rebuild uses `bootstrap.recovery`; `initdb` is a separate, explicit first-run
overlay, so nothing silently starts empty. _Alternatives:_ in-cluster storage
(destroyed by the wipe); MinIO (repository archived).

**D7a. A streaming Barman server does the backing up (agreed 2026-11-27).**
Revises D7, after 3.1–3.7. File archiving (`archive_command`, which barman-cloud
is limited to) loses the open WAL file with the VM: up to `archive_timeout`.
The operator wants the cluster as close as possible to a production Barman
setup, where a Barman server streams WAL. So a Barman server runs on the host
beside Garage, with its own volume, started and stopped by `k8s.sh`:
`streaming_archiver` over a replication slot, base backups with
`pg_basebackup`, its own retention. It reaches the primary through a
LoadBalancer Service on the bridge, as a CNPG-managed role with replication,
from the bridge only, and CNPG synchronises the slot so it follows a failover.
Barman's hook scripts (`barman-cloud-backup`, `barman-cloud-wal-archive`) copy
each backup and finished WAL file to Garage, in the layout the plugin restores
from; in the cluster the plugin only restores, so WAL archiving and the
ScheduledBackup leave the local overlay, and base backups are taken once. Before
a rebuild restores, `k8s-up` copies what Barman's streaming directory still
holds (its open `.partial`, or the last finished segment it keeps back) to Garage
under its segment's name, so recovery replays everything Barman received. While Barman
is down the slot holds WAL on the database's disk, capped by
`max_slot_wal_keep_size`, and `k8s-status` names the lag. Slice 3 first proves
that a backup and WAL uploaded by the hooks, and a renamed `.partial`, restore
with the plugin's tools; otherwise barman-cloud keeps its own base backups and
only WAL comes from Barman. _Alternatives:_ archiving only (loses the open file;
what 3.3–3.7 built); a Barman server alone (CNPG can't restore from one); a
replica cluster outside the VM (what a Kubernetes production would more usually
do, but not the Barman setup the operator wants to rehearse).

**D8. Local-path storage.** Enough for one node, and managed by ArgoCD.
Talos's root is read-only, so its path moves from `/opt` to under `/var`, and its
namespace is `privileged`, since its helper pods mount host paths. Data is as
durable as the VM disk, hence D7.

**D9. `overlays/local`; `example` stays a template.** Observability and analytics
are components reading the existing files in `deploy/observability/` and
`deploy/analytics/`, with two exceptions: a pod-log receiver for the collector
(redaction shared), and `alertmanager.cluster.yml`, which emails the operator
through the sandbox account. Compose's local stack still sends no email.
Umami gets its own CNPG cluster with no plugin and no ScheduledBackup, plus a
retention CronJob.

**D10. Branch, tracking and timing.** Work stays on `ot-014-kubernetes`; other
work continues on `main`. Nothing goes back to `main` until the operator asks.
Meanwhile `main` is merged into the branch at least at each slice boundary
(merged, not rebased, once the branch is pushed, so ArgoCD's tracked branch is
never force-pushed). `targetRevision` is the branch, switched to `main` when the
work is merged. Secrets policy changes are made on the branch only, since
`.sops.yaml` is generated. CI doesn't run on branch pushes, so it is started
with `workflow_dispatch`; the `images` job runs only on `main`, so its new
dependency is checked after the merge. ArgoCD reads GitHub, so a commit has to
be pushed to deploy. App images come from `main`, and a newer digest brings its
migrations with it: merge `main` first so manifests and image match.
Polling is every 60 s with no jitter (`timeout.reconciliation`; the
default is 2 minutes plus up to 1). Automated sync with `prune`, `selfHeal`,
and `ServerSideApply`, and a `retry` with backoff, no limit and
`refresh: true`, so a failure that clears doesn't need a hand and a revert is
picked up. `selfHeal` reverts manual changes.
ArgoCD hides repository errors, a commit that doesn't
render included, for a grace period; it is cut from 180 s to 30.
Deployments set `progressDeadlineSeconds: 300`, so a stuck rollout turns the
Application Degraded.

**D11. What ArgoCD doesn't manage.** Only the Talos machine config, the
cluster's age key, and the first application of ArgoCD and Cilium. ArgoCD
is its Helm chart at a pinned version with committed values, applied once by `k8s-up`, and then managed by an
Application of their own; a root Application holds the rest, itself included. There is no Git
credential: the repository is public. Order is by sync wave: controllers, their
config, then workloads. ArgoCD no longer assesses Application health by default,
so we restore that check for waves to wait, and custom resources use
`SkipDryRunOnMissingResource`. The UI is reached by port-forward only.

**D12. Admission and limits.** Pod Security Admission, built in. The
cluster's default is `restricted` (Talos's `KubeAdmissionControlConfig`, raised
from its `baseline` in 4.3), so every namespace, a new one included, is
restricted unless labelled otherwise. The app namespace also holds its CNPG
cluster (the backend reads the Secret CNPG generates, and a pod can't read
another namespace's); analytics gets its own. Namespaces are committed manifests
carrying their labels, in the first wave, rather than created by ArgoCD; each
base sets its own namespace and the overlays don't transform it. Observability
is `restricted` except the log collector, which reads host paths and gets its
own `privileged` namespace.

Every container has a memory limit: the charts' own, or a `LimitRange` default
(256 MiB, request 64 MiB) in each namespace but `kube-system`, which catches
those that set none (ArgoCD's Redis password Job). Listed exceptions:

- `kube-system` is exempt from Pod Security (Talos's default, kept): Cilium
  and the control plane need the host's network, paths and privileges.
- `local-path-storage` is `privileged`: its helper pods mount a host path to
  make and remove volume directories, which no other level allows. A
  `ValidatingAdmissionPolicy` (built in, CEL) narrows it back: pods there only
  from the provisioner or its ReplicaSet, host paths only under
  `/var/mnt/local-path`, no host namespaces, privilege, escalation, added
  capability, init or ephemeral container, and images by digest. The
  provisioner itself runs as `restricted` would require; the helpers run as
  root (the directory is root's) with every default capability dropped but
  `DAC_OVERRIDE`, which teardown needs for a pod's own 0700 directories.
- `observability-logs` is `privileged` (5.2): the log agent reads the node's
  pod logs through a host path. Its admission policy admits only pods from the
  DaemonSet controller, the one host path `/var/log/pods` mounted read-only
  without propagation, no host namespaces, privilege, escalation, init or
  ephemeral container, a read-only root, every capability dropped, and images
  by digest. The agent runs as root (the logs are root's, 0640) with no
  capability, and only parses: redaction is the main collector's, in
  `restricted` `observability`.
- Cilium's agent has no memory limit: killed, it stops updating every pod's
  networking and policy. Its operator, Envoy and certificate Job have limits.
- The control plane (API server, controller manager, scheduler, etcd) has
  none: Talos runs it as static pods, and the API server already uses 1.1 GiB.

ArgoCD, CNPG, cert-manager, Traefik, the SOPS operator and Reloader all run
under `restricted` unchanged (ArgoCD's chart, hook Job included, checked in
4.3), so none is an exception. _Alternative:_ Kyverno, more capable but
unneeded for this.

**D13. Manifest checks.** `kubeconform` v0.8.0 in strict mode, with custom
resource schemas generated from the pinned definitions and committed, so CNPG,
Traefik, cert-manager and ArgoCD resources are checked, not skipped. A
`just k8s-check` recipe joins `ci-checks`; a `k8s` CI job runs it and joins the
`images` job's `needs`.

**D14. Pins.** CLIs in `.mise.toml`; everything else in `deploy/k8s/versions.env`
or its Application. Starting points, the latest releases on 2026-11-25: Talos
1.14.7, Cilium 1.20.5, ArgoCD 3.6.3 (chart 10.20.0), sops-secrets-operator 0.22.5, Reloader chart 2.2.21, cert-manager 1.21.3, Traefik chart 43.0.0,
CNPG 1.30.2, barman-cloud plugin 0.16.0. Kubernetes
is 1.36.6: Talos 1.14 supports up to 1.37, but Cilium 1.20, cert-manager 1.21 and
CNPG 1.30 list 1.36 as their newest tested. Garage is pinned in slice 3.

**D15. Database replicas on one node (agreed 2026-11-26).** The local overlay
runs three CNPG instances, the base keeps one, so other environments choose. One
replica is synchronous (`synchronous: {method: any, number: 1}`), so a failover
never loses a committed write; the other is asynchronous, so losing one replica
doesn't stop writes. The backend keeps using the `-rw` service, which follows the
primary. This rehearses failover and switchover only: every instance shares the
VM's disk, so slice 3's backups are still the only protection against losing it.
WAL archiving must continue from whichever instance is primary. Sending reads to
the `-ro` service is backend work, a separate change on `main`, since replicas
lag and the dashboard re-reads after its writes. _Alternative:_ one instance,
which restarts in place but never fails over.

**D16. Network policy: cluster-wide default deny (chosen 2026-11-28).** One
`CiliumClusterwideNetworkPolicy` makes every pod default deny in both
directions, in every namespace including `kube-system`, and allows only DNS to
CoreDNS. Each component's allowances sit beside it: the cluster's in
`deploy/k8s/cluster/policies/` (their own Application, wave -3), the app's as
plain NetworkPolicies in the base (portable to any CNI), and what is this
cluster's own in the local overlay: Barman's and Garage's address, and the API
server, which only Cilium's policies can name. Policies are tried under
Cilium's audit mode before they are enforced. Listed exceptions:

- Host-network components (Cilium, the API server and the rest of the control
  plane, Talos) aren't pod endpoints, so no policy applies; Cilium's host
  firewall stays off.
- The node reaches every pod, so kubelet's probes work. Here the API server is
  on the node, so webhooks would pass anyway; they are allowed explicitly so
  that doesn't matter.
- DNS for every pod: it reveals no more than a pod can already see.
- ArgoCD's repo-server reaches any address on 443 (GitHub and the chart
  repositories), and the backend any public address on 443 and 587 (Turnstile,
  SMTP), Alertmanager any public address on 587 (the sandbox's SMTP), and
  Grafana's plugin init container any public address on 443 (grafana.com):
  their addresses change. Cilium's FQDN policies could narrow these, at
  the cost of its DNS proxy in every lookup's path; not done.
- ArgoCD's server takes ingress from anywhere, as its chart's NetworkPolicy
  says (policies add up, so a narrower one can't override it); it is reached
  by port-forward, from the node.
- The database's bridge address admits only 10.5.0.1 at the network, and
  only Barman's role there in `pg_hba`, where CNPG's closing rule admitted any
  role with a password.

_Alternatives:_ policies for the app and edge only, with the cluster's
components listed as exceptions (less work; the operator chose this one instead);
per-namespace default deny (`kube-system` left open).

### Slice plan

Only slice 1 has tasks until it ships.

| Slice | Delivers | Tests first |
| --- | --- | --- |
| 1 | Cluster, GitOps, secrets | Hypothesis above |
| 2 | App, database and TLS; sign-in, smoke, rollout, database and VM failures | Traefik's trace context (D6), then the smoke suite |
| 3 | Backups, destructive restore drill; destroying the cluster leaves backups alone; streaming Barman (D7a) | Garage with barman-cloud; Barman hooks with the plugin |
| 4 | Isolation, admission, full edge contract | Client address through the edge |
| 5 | Observability and the backup alert | Pod log parsing and redaction |
| 6 | Analytics; account backups hold no analytics data | Real client address |
| 7 | Rebuild all from nothing | Total recovery time |

Slices 4 and 5 supersede OT-001's tasks 4.1–4.4. The backup alert belongs to
the deployment spec.

## Risks / Trade-offs

- [Post-quantum decryption fails in the cluster] → test it before building on
  it; D3 fallback.
- [Operator abandoned or drops support] → SOPS files stay readable by `sops`; D3
  fallback.
- [Stale operator status lets a workload through] → tested in slice 1; versioned
  names (D3).
- [Losing the computer loses the cluster and its backups] → accepted; the drill
  covers VM loss only, and the docs say so.
- [Two deploy paths drift] → shared config, both overlays checked in the gate.
- [VM memory too tight with observability] → measure before slice 5; components
  are optional.
- [A broken secret blocks the one workloads Application] → the running version keeps
  serving, and status names it.
- [VM networking needs root] → scripts print what needs `sudo`.
- [Single node] → restarts are outages; accepted. Database replicas (D15) cover
  a lost Postgres process, not a lost VM.

## Migration Plan

No data or schema migration. Workloads roll back by reverting their commit.
Policy changes need more: to remove the cluster's key, delete it from
`access.yaml`, run `just secrets-sync`, commit all three parts together, and
rotate the values it could read. Reverting the policy commit alone leaves files
encrypted to a removed key, and `just secrets-check` fails. Destroying the
cluster removes everything else. Compose is unaffected.

## Open Questions

- Whether the production target becomes Kubernetes: separate, after slice 7.
- Alert delivery is unmonitored: a dead SMTP account (7.1) fails silently.
  An always-firing heartbeat alert to an external dead-man's switch would show
  it; for production, not the local sandbox.
- For a production cluster, from the merge review: more than one node needs
  the stateful observability Deployments to set `fsGroup` (local-path's
  directories are 0777, a CSI volume's aren't), the collector to sit with the
  stores whose ReadWriteOnce volumes it mounts, and the LoadBalancer Services to
  keep client addresses (`externalTrafficPolicy: Local`); Grafana installs its
  pinned plugin from grafana.com on every start, which needs outbound HTTPS.

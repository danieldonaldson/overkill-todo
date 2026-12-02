# Kubernetes

A local single-node cluster that ArgoCD fills from Git (OT-014). It sits beside
`../compose/`, which stays the way to run the app locally and has its own
production override. Which one production uses is not decided.

> **Status:** done (OT-014). The app runs at https://todo.k8s.test with
> development mode off. The database runs three instances; a streaming Barman
> server on the host backs it up, with a copy in Garage, and a rebuild restores
> it with nothing by hand (drilled with the VM killed: every confirmed row back,
> about 11 minutes). Every pod is default deny on the network, `restricted`
> unless listed, and memory-limited; the edge meets the compose edge contract.
> Compose's observability stack runs beside it, and an alert emails the
> operator when no backup has reached Garage for 26 hours. Web analytics
> (Umami) runs on its own database, which is never backed up. Rebuilt from
> nothing with every scenario rechecked: serving about 6–11 minutes after
> `k8s-up`, every confirmed row back. Not production: nothing here has served
> real traffic.

```
cluster/apps/      ArgoCD Applications; root.yaml owns them all, itself included
cluster/<name>/    chart values and manifests each Application uses
overlays/local/    what the cluster runs (the workloads Application)
overlays/example/  template for another environment
base/              backend, web, database and Ingress
schemas/           generated, for `just k8s-check`
versions.env       what runs in the cluster; CLIs are pinned in /.mise.toml
```

## Bring-up

Needs KVM, QEMU, 14 GiB of available memory, 45 GiB of disk and `mise install`.
Two keys: your own age key, cleared for `local` in
[`../secrets/access.yaml`](../secrets/access.yaml), and the cluster's, at
`~/.config/overkill-todo/cluster.agekey` (or `$OVERKILL_CLUSTER_AGE_KEY`). Keep a
copy of the cluster's key; if it is lost, see [Replacing the key](#replacing-the-clusters-key).

```bash
just k8s-up       # prints each sudo command it runs; about 5 minutes
just k8s-status   # what is out of sync, failing or stuck
just k8s-down     # destroys the VM, its network and firewall rules
```

`k8s-up` refuses, changing nothing, if something is missing or a cluster (or part
of one) exists. `k8s-down` cleans up after an interrupted `k8s-up`. Neither
touches the compose stacks. A host reboot stops the VM: run both again.
The VM runs in its own systemd scope, `overkill-todo-k8s.scope`, so closing or
losing the terminal that started it leaves it running.

### Backup storage

Garage, an S3-compatible store, runs on the host in Docker so that destroying the
VM leaves the backups. `k8s-up` starts it once the VM's bridge exists, listening
only on the bridge's address (`10.5.0.1:3900`); `k8s-down` stops it. Its data is in
the Docker volume `overkill-todo-garage`, which neither removes:
`docker volume rm overkill-todo-garage` deletes every backup. Its key is
[`../secrets/local/garage-s3.sops.yaml`](../secrets/local/garage-s3.sops.yaml),
which the cluster reads too. `./scripts/k8s.sh garage` restarts it alone.

### Backups and restore

A Barman server on the host, beside Garage, backs up the database the way a
dedicated Barman host would: it streams WAL over the replication slot `barman`
and takes a base backup with `pg_basebackup` daily at 03:00 UTC (and at once when
it has none), keeping 14 days. It reaches the primary at `10.5.0.101:5432`, a
LoadBalancer address on the bridge, as the role `barman` (password in
[`../secrets/local/barman-db.sops.yaml`](../secrets/local/barman-db.sops.yaml)).
Its own copies are in the Docker volume `overkill-todo-barman`, and its hooks copy
each backup and finished WAL file to Garage, which is what the cluster restores
from. Barman is pinned to the barman-cloud plugin's Barman version
(`BARMAN_VERSION` in `versions.env`); they are upgraded together.

A new cluster restores from the newest backup in Garage, so a rebuild needs
nothing by hand. `k8s-up` first copies the WAL file Barman was still receiving
into Garage, so the restore includes everything Barman got. When that file
was a finished segment, the restored database starts a new timeline exactly
where it ends, and Barman follows it there by itself (`barman-run:` in `docker
logs overkill-todo-barman`), losing no WAL. With no backup the
database doesn't start, rather than starting empty: `k8s-status` shows it stuck
at "Setting up primary", its recovery pods failing with "no target backup found".

The first run, with an empty bucket, is the one exception, and it is explicit:

```bash
just k8s-db-init   # empty database; refused if Garage or Barman hold any backup
```

Barman, by hand:

```bash
docker exec overkill-todo-barman barman check overkill-todo-db
docker exec overkill-todo-barman barman list-backups overkill-todo-db
docker exec overkill-todo-barman barman backup --wait overkill-todo-db
./scripts/k8s.sh barman   # restart it; its data stays
```

`k8s-status` names a stopped Barman and every failing `barman check` line: no
streaming, a missing slot, no backup.

For `kubectl` and `talosctl` (without this, `kubectl` tries `localhost:8080`,
which is the compose edge):

```bash
eval "$(./scripts/k8s.sh env)"
```

The ArgoCD UI, user `admin`:

```bash
kubectl -n argocd port-forward svc/argocd-server 8443:443   # https://localhost:8443
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## The app

`k8s-up` adds `todo.k8s.test` to `/etc/hosts` (`./scripts/k8s.sh hosts` does it
alone). Trust the local CA once, in the NSS store that Chromium-based browsers and
Playwright use (Firefox has its own):

```bash
certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "overkill-todo local CA" -i deploy/k8s/local-ca.crt
NODE_EXTRA_CA_CERTS=$PWD/deploy/k8s/local-ca.crt just smoke https://todo.k8s.test
```

The CA can only sign names under `k8s.test`. Email goes to an Ethereal sandbox:
codes appear in its Messages tab, never in a real inbox.

## Observability

Compose's stack, from the same files (`deploy/observability/kustomization.yaml`,
design.md D9): traces from Traefik and the backend, the app's pod logs, metrics
and alerts. Alerts email the operator through the same Ethereal account. Grafana
has no route; user `admin`:

```bash
kubectl -n observability port-forward svc/grafana 3000   # http://localhost:3000
kubectl -n observability get secret grafana-admin-v1 -o jsonpath='{.data.password}' | base64 -d
```

Backups are Barman's, on the host, so the cluster checks them from outside: the
`backup-check` CronJob (`overlays/local/backup-check.py`) reads Garage every 15
minutes with a read-only key and reports when the newest finished base backup
ended. `BackupNotSucceeding` emails when that is over 26 hours ago, and
`BackupCheckNotReporting` when the check has never reported for an hour. Their
rules are in `../observability/alerts/cluster/`, which compose doesn't load. To
run the check now:

```bash
kubectl -n overkill-todo create job --from=cronjob/backup-check backup-check-now
kubectl -n overkill-todo logs job/backup-check-now
```

## Analytics

Compose's Umami (`../analytics/kustomization.yaml`, design.md D9) in the
`analytics` namespace. Only `/stats/script.js` and `/stats/api/send` are routed,
through Traefik's `umami` middleware; Umami reads the client address from
`X-Forwarded-For`, which Traefik sets to the connection's. Its database,
`umami-db`, has no backups, so analytics never reaches the account backups; a
rebuild starts it empty. After any new analytics database:

```bash
./scripts/k8s.sh analytics-init   # admin password from umami-admin-v1, and the site; safe to repeat
```

The site's ID is pinned in `overlays/local` (`PUBLIC_UMAMI_WEBSITE_ID`), so the
web needs no change. The admin UI has no route; user `admin`:

```bash
kubectl -n analytics port-forward svc/umami 3001:3000   # http://localhost:3001
kubectl -n analytics get secret umami-admin-v1 -o jsonpath='{.data.password}' | base64 -d
```

The `analytics-retention` CronJob deletes data older than 90 days at 04:30 UTC
(`../analytics/retention.sql`, compose's) and reports success to
VictoriaMetrics; `AnalyticsRetentionNotSucceeding` emails after two days
without. To run it now:
`kubectl -n analytics create job retention-now --from=cronjob/analytics-retention`.

To check the client address through the edge, the host needs a second address
on the bridge (`sudo ip addr add 10.5.0.250/32 dev <bridge>`, the one holding
10.5.0.1), then, with Umami port-forwarded as above:

```bash
SOURCE_A=10.5.0.1 SOURCE_B=10.5.0.250 CURL_CA_BUNDLE=deploy/k8s/local-ca.crt \
  UMAMI_URL=http://localhost:3001 UMAMI_PASSWORD=<as above> \
  ANALYTICS_PG_DUMP='kubectl -n analytics exec umami-db-1 -c postgres -- pg_dump -d umami --data-only' \
  ./scripts/check-analytics-visitors.sh https://todo.k8s.test
```

## What is not in Git

`k8s-up` does by hand only what ArgoCD can't: the Talos machine config (from
`../secrets/local/talos.sops`), the cluster's age key, and the first application
of Cilium and ArgoCD, which ArgoCD then manages. Everything else is a commit. The
cluster holds no Git credential, and CI holds no cluster credential.

## Deploying and rolling back

Deploy by committing a digest in `overlays/local/kustomization.yaml` and pushing
to the tracked branch (`targetRevision` in `cluster/apps/`). Roll back with
`git revert`. ArgoCD polls every minute; expect one to two minutes. A version that
doesn't start leaves the previous one serving, and `just k8s-status` names it.
Manual changes are reverted.

`just k8s-check` (in `just ci` and CI) renders everything and checks it against
its schema. After changing a version in `versions.env`, change the matching
Application too, and run `./scripts/k8s-check.sh schemas` if it has CRDs.

## Network policies

Every pod is default deny in both directions (`cluster/policies/default-deny.yaml`),
with DNS the only thing allowed to all. Each component's allowances are beside it:
the cluster's in `cluster/policies/`, the app's in `base/network-policies.yaml`,
and this cluster's own paths (Barman and Garage on the host, the API server) in
`overlays/local/network-policies.yaml`. A new workload reaches nothing until its
policy says so. To see what is being refused:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --verdict DROPPED --last 50
```

To try a policy change without risk, set `policyAuditMode: true` in
`cluster/cilium/values.yaml` first: drops become `AUDIT` verdicts and nothing is
refused. Remove it to enforce.

## Pod Security and memory

Every namespace is `restricted` unless labelled otherwise (the cluster default,
in `cluster/talos/patch.yaml`); `kube-system` is exempt and `local-path-storage`
and `observability-logs` are `privileged`, for reasons in design.md D12. Each
admits only its own pods' shape (`cluster/storage/admission.yaml`,
`../observability/k8s/admission.yaml`). A pod asking for more is
rejected; its Deployment shows why in `kubectl describe replicaset`. Every
container has a memory limit, its own or its namespace's `LimitRange` default
(256 MiB), and one that exceeds it restarts alone.

## Secrets

Each is a `SopsSecret` in `../secrets/local/<name>.sops.yaml`, decrypted in the
cluster by the SOPS operator. ArgoCD only ever sees ciphertext. To change one:

1. `sops edit` it: change the value and give both names the next version
   (`backend-v1` → `backend-v2`).
2. Point the workloads at the new name, and commit both together.

The version matters: while the operator is down its last status still says
"Healthy", so a reused name could let a new version start with old values.
`just secrets-check` enforces it.

### Replacing the cluster's key

1. `age-keygen -pq -o ~/.config/overkill-todo/cluster.agekey`
2. Put its public key under `machines:` in `access.yaml`, `just secrets-sync`.
3. Commit the policy, `.sops.yaml` and the re-keyed secrets together. The files'
   data keys are rotated, so every `SopsSecret` needs its next version.
4. If the old key may have leaked, rotate the values: it still reads git history.
5. `just k8s-down && just k8s-up`.

Reverting only the policy commit leaves files encrypted to a removed key, and
`just secrets-check` fails.

## More

- Design and measurements: `openspec/changes/ot-014-kubernetes/design.md`
- Web analytics (Umami, OT-005): [Analytics](#analytics); any edge in front of it
  must meet the [edge contract](../compose/README.md#edge-contract).
- The same stack in the cloud: `~/Work/dev-workflows/runbooks/`

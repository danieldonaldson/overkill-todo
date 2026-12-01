# Tasks

"Deployed" here means running on the local cluster; there is no production.
Work stays on the branch until the operator asks for the merge (D10).
Slices 3–7 are coarse: revise each one's tasks at the boundary before it.

## 1. Slice 1 (first slice): commits drive a fresh cluster, secrets included

Delivers these scenarios: Creation is interrupted; Not enough resources; Local
development is unaffected; Manual change; Invalid manifest; Repository
unreachable; Cluster cannot write to the repository; Cluster reads only its own
environment; Missing or undecryptable secret; Decrypted secrets are not exposed by the deploy tooling; Secret changes.
With a throwaway workload it also exercises Create from nothing, Deploy, Roll
back and Broken image, which slice 2 completes for the app.

- [x] 1.1 Pin `talosctl`, `kubectl`, `helm`, `argocd`, `sops` (at least 3.13, no longer `latest`) and `kubeconform` in `.mise.toml`, and the rest in `deploy/k8s/versions.env` (D14); check the versions support each other. Verify: each CLI prints its pin, and the pinned operator's `go.mod` has SOPS ≥ 3.13 and age ≥ 1.3.
- [x] 1.2 Add `just k8s-up` / `k8s-down`: resource preflight, Talos VM, per-cluster kubeconfig, Cilium (D2). Verify: the node is Ready; interrupting, then down and up, works; too little memory or disk stops before any change; `just dev` runs alongside, and its data survives `k8s-down`.
- [x] 1.3 Extend `scripts/secrets.sh` with `machines: false` and the `<name>.sops.yaml` form (D3), and document both. Verify: `just secrets-check` accepts one, and fails on a plaintext value, on a classical recipient and on a kind other than `SopsSecret`; `secrets-new`, `secrets-sync` and `secrets-decrypt` behave as in D3.
- [x] 1.4 Add the cluster's key to the policy; encrypt the Talos secrets and the throwaway `local` secrets. Verify: `just secrets-check` passes; the cluster's key fails on a `prod` file and on the Talos secrets.
- [x] 1.5 Commit ArgoCD's manifests and NetworkPolicies, the root, self and two-source workloads Applications (D3, D10, D11), the SOPS operator, Reloader, local-path storage and the Cilium Application, applied once by `k8s-up`. Verify: every Application is Synced and Healthy, ArgoCD manages itself, Cilium is adopted without restarting, a test volume binds, no Secret holds a Git credential, the age key is mounted only in the SOPS operator, a second render of Cilium shows no diff, and a pod outside ArgoCD can't reach its Redis or repo-server.
- [x] 1.6 Retire the Hypothesis with the throwaway secrets and a workload using them. Verify: every condition in design.md holds, recorded there; if the stale-status case fails, use versioned names, and otherwise apply the D3 fallback, before going on.
- [x] 1.7 Add `just k8s-check` with committed schemas for the custom resources (D13), in `ci-checks` and a `k8s` CI job the `images` job needs. Verify: an invalid field in a Deployment and in an ArgoCD Application each fail, naming the resource, and no keys are needed.
- [x] 1.8 Add `just k8s-status`: failed syncs, plus rollout and pod state. Verify: it names the resource for a broken commit, and the stuck workload for an image that never becomes ready.
- [x] 1.9 Exercise deploy, rollback, drift on a workload and on ArgoCD itself, broken image, missing and undecryptable secret, and repository outage, with the throwaway workload. Verify: outcomes and timings are recorded in design.md and within the spec's limits.
- [x] 1.10 Rewrite `deploy/k8s/README.md` (bring-up, deploy, rollback, bootstrap boundary, key removal) and remove Sealed Secrets guidance from it, `.mise.toml`, `backend/.env.example` and `overlays/example/` (both files). Verify: following the README on a destroyed cluster converges with no other manual steps, and nothing recommends Sealed Secrets.
- [x] 1.11 `just ci` green. Revise design.md with what slice 1 showed, remove the throwaway workload and secrets, and add tasks for slices 2–7. Slice 2 starts with the D6 edge test and moves the base's namespace into it (D12), and removes the base's barman-cloud plugin and ScheduledBackup from the local overlay, not just its ObjectStore, until slice 3. Verify: `openspec validate ot-014-kubernetes --strict` passes.

## 2. Slice 2: the app over TLS

Delivers: Create from nothing; Deploy; Roll back; Broken image; Member signs in;
Smoke checks pass; Database unavailable; Machine restarts.

- [x] 2.1 Test Traefik's trace context at the edge before building on it (D6): a client's `traceparent` must not reach the backend, and the edge's trace must. Verify: the result is recorded in design.md. If it fails, the operator chooses between Caddy and a header-stripping hop, recorded in D6, before 2.4.
- [x] 2.2 Commit the CNPG operator, cert-manager and the edge's chart as Applications, pinned and with schemas (D13), and Postgres running from `overlays/local` with the base's barman-cloud plugin and ScheduledBackup removed (until slice 3). Move the base's namespace into it and drop the overlay's `namespace.yaml` copy (D12). Verify: `just k8s-check` passes with no skipped resource, the database is ready with its data on local-path, and `overlays/example` still renders.
- [x] 2.3 Add the `local` backend secrets: keys, Turnstile test keys, sandbox SMTP (D5); the operator supplies the SMTP credentials. Verify: `just secrets-check` passes, and the backend starts with `DEV_MODE=false`.
- [x] 2.4 Run backend and web from pinned `main` digests behind Traefik (D6), TLS from a local CA, HTTP redirected. Verify: `just smoke` passes trusting the CA, post-quantum check included.
- [x] 2.5 Sign in as a Member over TLS with an emailed code. Verify: it works end to end in a real browser.
- [x] 2.6 Drills with the app: deploy, rollback, broken image, database stopped and returned, VM restart (measured, data intact). Verify: outcomes and timings are in design.md and within the spec's limits.
- [x] 2.7 Merge `main` (D10), `just ci` green, README status updated, design.md revised, slice 3's tasks checked. Verify: strict validation passes.

## 3. Slice 3: backups and the restore drill

Delivers: Destroying the cluster touches nothing else; Restore into a rebuilt
cluster; Rebuild never silently starts empty; Backup storage unavailable.
3.8–3.12 replace file archiving with a streaming Barman server (D7a).

- [x] 3.1 Prove Garage with barman-cloud, path-style addressing included, and pin it (D7). Verify: a base backup and WAL arrive, recorded in design.md; otherwise revise D7.
- [x] 3.2 Run Garage on the host with its own volume, reached from the VM at the bridge's gateway (10.5.0.1, check ufw allows it); its credentials are `local` secrets. Verify: `k8s-down` leaves its data.
- [x] 3.3 Install the barman-cloud plugin as an Application (chart `plugin-barman-cloud` 0.9.0 for v0.16.0; it needs cert-manager), and add the base's backup to the local overlay, with a separate explicit first-run `initdb` overlay and `bootstrap.recovery` for a rebuild. CNPG reads `bootstrap` only when it creates a Cluster, so switching the running one to `recovery` changes nothing until a rebuild. Verify: with no usable backup the database doesn't start.
- [x] 3.4 Drill: write a row, confirm its backup, destroy and rebuild, restore. Verify: the row is there; duration and newest data recovered are recorded.
- [x] 3.5 Drill: storage stopped while the app runs. Verify: the app serves, the failure is visible, and backups resume.
- [x] 3.6 Run three instances in the local overlay, one synchronous replica (D15); the base stays at one. Verify: the cluster reports one primary and two streaming replicas, one of them synchronous, and memory is recorded.
- [x] 3.7 Drills: kill the primary pod under the request loop, writing a numbered row each second; then a planned switchover. Verify: promotion within 60 s, every confirmed row present, no backend restart, WAL archiving continuing from the new primary; reads keep succeeding during the switchover. Timings in design.md. Boundary work as in 2.7.

### Slice 3, continued: a streaming Barman server (D7a)

- [x] 3.8 Prove on the host: a Barman server (pinned, built from PGDG packages) streaming from Postgres 18 over a slot, its hooks uploading a base backup and finished WAL to Garage, and a renamed `.partial`. Verify: the plugin's `barman-cloud-restore` and `barman-cloud-wal-restore` recover a row written after the last finished WAL file, recorded in design.md; otherwise revise D7a.
- [x] 3.9 Run Barman on the host beside Garage, its own volume, started and stopped by `k8s.sh`; its password a `local` secret. Verify: `k8s-down` leaves its data, and `barman check` passes once the cluster is up.
- [x] 3.10 In the cluster: a LoadBalancer Service for the primary on the bridge, a managed replication role, a `pg_hba` rule for it from the bridge only, slot synchronisation, `max_slot_wal_keep_size`; remove WAL archiving and the ScheduledBackup from the local overlay, so the plugin only restores. `k8s-status` names a lagging slot and a failing `barman check`. Verify: streaming and a Barman backup work, and Garage receives both.
- [x] 3.11 `k8s-up` copies Barman's newest `.partial` to Garage before the database restores; `k8s-db-init` also refuses when Barman holds backups. Verify: the scripts' checks pass.
- [x] 3.12 Drills: rows written each second, the VM killed outright (no `k8s-down`), rebuild; then the primary killed, then Barman stopped while the app runs. Verify: every row confirmed more than a second before the kill is back; streaming continues from the new primary; with Barman down the app serves, `k8s-status` names it, and streaming catches up. Timings in design.md. Boundary work as in 2.7.

## 4. Slice 4: isolation, admission and the edge contract

Delivers: Unneeded connection is refused; Only the edge reaches the backend;
Operator tools stay private; Privileged workload is rejected; Workload exceeds
its memory limit.

- [x] 4.1 Test the client address through the edge. Verify: recorded in design.md.
- [x] 4.2 NetworkPolicies, default deny, for every app, database and tool, including Barman on the host reaching the primary at `10.5.0.101` (and nothing else reaching that address), the restore's egress to Garage, replication between the instances, and the CNPG operator and barman-cloud plugin reaching them; CNPG's default `pg_hba` admits any role with a password, so narrow what the bridge can log in as. Verify: Barman's streaming and backups, a restore, and replication still work, each allowed path works, and the rest is refused, tested both ways.
- [x] 4.3 Pod Security on every namespace, memory limits, exceptions listed with reasons (D12). Verify: a privileged pod is rejected, and a memory hog restarts alone.
- [x] 4.4 The compose README's edge contract on the cluster's edge. Verify: every item is checked. Boundary work as in 2.7.

## 5. Slice 5: observability

Delivers: Backups stop succeeding, and the observability spec on the cluster.

- [x] 5.1 Measure memory with slices 1–4 running and decide what fits (D12, Risks). Test pod-log parsing and redaction first. Verify: recorded in design.md.
- [x] 5.2 Run the stack as a component from `deploy/observability/`, with the pod-log receiver and `alertmanager.cluster.yml` (D9). Under slice 4 it needs: network policies for each part (the backend's and Traefik's OTLP egress to the collector, scraping each metrics port, Alertmanager's SMTP egress), its namespace `restricted` with a `LimitRange`, and the log collector, which reads host paths, as a listed exception in its own `privileged` namespace, held to its shape by admission as `local-path-storage` is. Verify: traces, logs and metrics arrive, no secret appears in a log, and the observability spec holds except the client trace context accepted in D6.
- [x] 5.3 Alert when no backup has succeeded for 26 hours. Verify: it fires and emails. Boundary work as in 2.7. Supersedes OT-001 4.1–4.4 with slice 4.

## 6. Slice 6: analytics (cut first)

- [x] 6.1 Umami with its own CNPG cluster, no plugin or ScheduledBackup, and a retention CronJob (D9). Its route is 4.4's: an Ingress in its namespace for exactly `/stats/script.js` and `/stats/api/send` with the `traefik-umami@kubernetescrd` middleware, `CLIENT_IP_HEADER=x-forwarded-for`, and policies letting Traefik reach it (and the CNPG operator its database). Verify: the real client address arrives through the edge, retention runs, and account backups hold no analytics data. Boundary work as in 2.7.

## 7. Slice 7: rebuild from nothing

- [ ] 7.1 Destroy everything but the backups and the keys, rebuild, restore. Verify: every scenario holds, including a rollback against a newer schema (slice 2 had no migration to test it with), and total recovery time is recorded in design.md.

## 8. Feature done

- [ ] 8.1 When the operator asks, merge the branch to `main` and switch ArgoCD to it (D10). Then check every scenario on a cluster rebuilt from nothing, with ArgoCD tracking `main`. Verify: results recorded in design.md.
- [ ] 8.2 Update README, `deploy/k8s/README.md`, `deploy/compose/README.md` and the threat model's edge assumptions. Verify: docs match the final state and `just ci` is green.
- [ ] 8.3 Archive the change. Verify: `openspec/specs/deployment/spec.md` exists and strict validation passes.

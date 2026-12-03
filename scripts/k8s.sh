#!/usr/bin/env bash
# Local Kubernetes cluster: one Talos VM under QEMU (OT-014, deploy/k8s/README.md).
#
#   k8s.sh up      create the cluster and hand it to ArgoCD
#   k8s.sh down    destroy it, whatever state it is in
#   k8s.sh status  what is out of sync, failing or stuck; exits 1 if anything is
#   k8s.sh env     print the exports for kubectl and talosctl
#   k8s.sh hosts   add the app's name to /etc/hosts (up does this)
#   k8s.sh garage  (re)start Garage, the backups' storage (up does this)
#   k8s.sh barman  (re)start the Barman server that backs up the database (up does this)
#   k8s.sh db-init first run only: an empty database, refused if any backup exists
#   k8s.sh analytics-init  after a new analytics database: Umami's admin password
#                  and the site the web reports to; safe to repeat
#
# Runs as you; only the VM, its network and one firewall rule need sudo, and each
# such command is printed first. State is in $XDG_STATE_HOME/overkill-todo/k8s;
# backups are in the Docker volumes overkill-todo-garage and overkill-todo-barman,
# which down keeps.
set -euo pipefail
cd "$(dirname "$0")/.."

name=overkill-todo
cidr=10.5.0.0/24
gateway=10.5.0.1
node=10.5.0.2
# Traefik's LoadBalancer address (deploy/k8s/cluster/edge) and the app's name.
edge_ip=10.5.0.100
app_host=todo.k8s.test
hosts_tag="# $name k8s"
cpus=4
mem_gib=12
disk_gib=40
# Left over for everything else once the VM has its memory.
spare_mem_gib=2

state=${XDG_STATE_HOME:-$HOME/.local/state}/overkill-todo/k8s
age_key=${OVERKILL_CLUSTER_AGE_KEY:-$HOME/.config/overkill-todo/cluster.agekey}
talos_secrets=deploy/secrets/local/talos.sops
garage_secret=deploy/secrets/local/garage-s3.sops.yaml
# Read-only, for the cluster's backup check (OT-014 5.3).
garage_reader_secret=deploy/secrets/local/garage-s3-readonly.sops.yaml
garage_container=$name-garage
garage_volume=$name-garage
garage_bucket=backups
barman_secret=deploy/secrets/local/barman-db.sops.yaml
barman_container=$name-barman
barman_volume=$name-barman
barman_server=overkill-todo-db
# The database's primary on the bridge: its LoadBalancer Service (cluster/edge pool).
db_host_ip=10.5.0.101
export KUBECONFIG=$state/kubeconfig TALOSCONFIG=$state/talosconfig

# shellcheck source=deploy/k8s/versions.env
. deploy/k8s/versions.env

die() { echo "k8s: $*" >&2; exit 1; }
say() { echo "k8s: $*" >&2; }
as_root() { say "sudo $*"; sudo "$@"; }
# sudo resets PATH, so name the binary. Resolved here, in the repo, because mise
# picks the pinned version by directory.
talosctl_bin=$(mise which talosctl 2>/dev/null || command -v talosctl || true)
root_talosctl() { as_root env HOME="$HOME" "$talosctl_bin" "$@" --name "$name" --state "$state/clusters"; }
bridge() { ip -o -4 addr show | awk -v a="$gateway/" 'index($4, a) == 1 {print $2; exit}'; }
ufw_active() { systemctl is-active --quiet ufw; }

wait_for() { # seconds, what, command...
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  say "waiting for $what"
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || die "timed out waiting for $what"
    sleep 3
  done
}

# Checks only; changes nothing. Reports every problem at once.
preflight() {
  local problems=() tool have dir
  for tool in talosctl kubectl helm sops qemu-system-x86_64 ip sudo docker; do
    command -v "$tool" >/dev/null || problems+=("$tool is not installed")
  done
  [[ -r /dev/kvm && -w /dev/kvm ]] || problems+=("/dev/kvm is not usable")
  have=$(awk '/^MemAvailable:/ {print int($2 / 1048576)}' /proc/meminfo)
  ((have >= mem_gib + spare_mem_gib)) ||
    problems+=("memory: $have GiB available, $((mem_gib + spare_mem_gib)) GiB needed ($mem_gib for the VM)")
  dir=$state
  while [[ ! -d $dir ]]; do dir=$(dirname "$dir"); done
  have=$(df --output=avail -BG "$dir" | tail -1 | tr -dc 0-9)
  ((have >= disk_gib + 5)) || problems+=("disk: $have GiB free at $dir, $((disk_gib + 5)) GiB needed")
  [[ -f $age_key ]] || problems+=("the cluster's age key is missing: $age_key")
  [[ -f $talos_secrets ]] || problems+=("$talos_secrets is missing")
  sops decrypt "$garage_secret" >/dev/null 2>&1 || problems+=("can't decrypt $garage_secret")
  sops decrypt "$garage_reader_secret" >/dev/null 2>&1 || problems+=("can't decrypt $garage_reader_secret")
  sops decrypt "$barman_secret" >/dev/null 2>&1 || problems+=("can't decrypt $barman_secret")
  [[ ! -e $state/clusters/$name ]] || problems+=("a cluster (or part of one) exists: run \`just k8s-down\` first")
  [[ -z $(bridge) ]] || problems+=("$gateway is already in use on $(bridge)")
  # A scope stays loaded after it fails (say the VM was killed) until it's reset.
  [[ $(systemctl show -p LoadState --value "$name-k8s.scope") == not-found ]] ||
    problems+=("$name-k8s.scope is left over: run \`just k8s-down\` first")
  if ((${#problems[@]})); then
    printf 'k8s: %s\n' "${problems[@]}" >&2
    die "nothing was changed"
  fi
}

# `kubectl get nodes` succeeds with no nodes, and `kubectl wait --all` then fails.
node_registered() { [[ -n $(kubectl get nodes -o name) ]]; }

install_cilium() {
  helm template cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
    --namespace kube-system --kube-version "$KUBERNETES_VERSION" --include-crds \
    --values deploy/k8s/cluster/cilium/values.yaml |
    kubectl apply --server-side --field-manager=argocd-controller --force-conflicts -f - >/dev/null
}

# The last thing done by hand: from here ArgoCD manages the cluster, itself included.
bootstrap_argocd() {
  local apply=(kubectl apply --server-side --field-manager=argocd-controller --force-conflicts)
  "${apply[@]}" -f deploy/k8s/cluster/apps/namespaces.yaml >/dev/null
  # The cluster's only hand-placed secret; it decrypts the rest.
  kubectl -n sops-operator create secret generic age-key --from-file=key.txt="$age_key" \
    --dry-run=client -o yaml | kubectl apply --server-side -f - >/dev/null
  say "installing ArgoCD $ARGOCD_VERSION"
  helm template argocd argo-cd --repo https://argoproj.github.io/argo-helm --version "$ARGOCD_CHART_VERSION" \
    --namespace argocd --kube-version "$KUBERNETES_VERSION" --include-crds \
    --values deploy/k8s/cluster/argocd/values.yaml | "${apply[@]}" -n argocd -f - >/dev/null
  kubectl wait --for=condition=Established crd/applications.argoproj.io --timeout=60s >/dev/null
  kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=300s
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
  "${apply[@]}" -f deploy/k8s/cluster/apps/root.yaml >/dev/null
}

# Garage: S3 storage for the database's backups, on the host so destroying the VM
# leaves them (D7). It listens only on the bridge's address, so it starts after the
# bridge and stops before it goes; its data stays in the volume. Host networking
# keeps ufw in charge (Docker's published ports bypass it), and ufw already lets
# the bridge in. The key comes from the same SopsSecret the cluster reads.
sops_value() { sops decrypt --extract "[\"spec\"][\"secretTemplates\"][0][\"stringData\"][\"$2\"]" "$1"; }
garage_value() { sops_value "$garage_secret" "$1"; }
garage() { docker exec -e RUST_LOG=warn "$garage_container" /garage "$@"; }
garage_stop() { docker rm -f "$garage_container" >/dev/null 2>&1 || true; }
garage_start() {
  [[ -n $(bridge) ]] || die "no bridge has $gateway: Garage listens there, so start the cluster first"
  local key_id secret region
  key_id=$(garage_value ACCESS_KEY_ID)
  secret=$(garage_value SECRET_ACCESS_KEY)
  region=$(garage_value REGION)
  garage_stop
  mkdir -p "$state"
  # Nothing secret here. The RPC secret only joins nodes, and there is one, so a
  # new one each start is fine.
  cat >"$state/garage.toml" <<TOML
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"
[s3_api]
s3_region = "$region"
api_bind_addr = "$gateway:3900"
TOML
  say "starting Garage $GARAGE_VERSION on $gateway:3900"
  GARAGE_RPC_SECRET=$(openssl rand -hex 32) docker run -d --name "$garage_container" --network host --restart no \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    -e GARAGE_RPC_SECRET \
    -v "$state/garage.toml:/etc/garage.toml:ro" -v "$garage_volume:/var/lib/garage" \
    "dxflrs/garage:$GARAGE_VERSION@$GARAGE_DIGEST" >/dev/null
  wait_for 60 "Garage" garage status
  # A new volume has no layout; an existing one keeps its own.
  if garage layout show 2>/dev/null | grep -q "No nodes currently have a role"; then
    garage layout assign -z local -c 20G "$(garage node id -q | cut -d@ -f1)" >/dev/null
    garage layout apply --version 1 >/dev/null
  fi
  garage bucket info "$garage_bucket" >/dev/null 2>&1 || garage bucket create "$garage_bucket" >/dev/null
  # The one secret on a command line: garage's CLI takes the key only as an
  # argument. It shows in the host's process list for the import's moment, once
  # per new volume.
  garage key info "$key_id" >/dev/null 2>&1 || garage key import --yes -n backups "$key_id" "$secret" >/dev/null
  garage bucket allow --read --write "$garage_bucket" --key "$key_id" >/dev/null
  # The backup check's key reads, and only reads (`deny` takes back anything more).
  key_id=$(sops_value "$garage_reader_secret" ACCESS_KEY_ID)
  secret=$(sops_value "$garage_reader_secret" SECRET_ACCESS_KEY)
  garage key info "$key_id" >/dev/null 2>&1 || garage key import --yes -n backup-check "$key_id" "$secret" >/dev/null
  garage bucket allow --read "$garage_bucket" --key "$key_id" >/dev/null
  garage bucket deny --write --owner "$garage_bucket" --key "$key_id" >/dev/null
  say "Garage is serving bucket $garage_bucket from the volume $garage_volume"
}

# Barman: a streaming backup server for the database, beside Garage on the host
# (D7a). It streams WAL over the slot `barman` and takes backups with
# pg_basebackup, from the primary's address on the bridge; its hooks copy each
# backup and finished WAL file to Garage, where the cluster restores from. Its own
# copies stay in its volume. Its Barman is the plugin's version (Dockerfile).
# Docker tags allow no "+". The build files' hash rebuilds it when they change.
barman_image="$name-barman:${BARMAN_VERSION//+/_}-$(cat deploy/k8s/barman/* | sha256sum | cut -c1-12)"
barman_stop() { docker rm -f "$barman_container" >/dev/null 2>&1 || true; }
barman_start() {
  local cloud="--endpoint-url http://$gateway:3900 --addressing-style path"
  local dest="s3://$garage_bucket/$barman_server"
  if ! docker image inspect "$barman_image" >/dev/null 2>&1; then
    say "building $barman_image"
    docker build -q --build-arg BARMAN_VERSION="$BARMAN_VERSION" -t "$barman_image" deploy/k8s/barman >/dev/null
  fi
  barman_stop
  mkdir -p "$state"
  # Passwords come in the environment, not this file.
  cat >"$state/barman.conf" <<CONF
[barman]
barman_home = /var/lib/barman
barman_user = barman
log_file = /var/lib/barman/barman.log
log_level = INFO

[$barman_server]
description = overkill-todo local cluster
conninfo = host=$db_host_ip user=barman dbname=postgres sslmode=require
streaming_conninfo = host=$db_host_ip user=barman sslmode=require
backup_method = postgres
streaming_archiver = on
slot_name = barman
create_slot = auto
archiver = off
compression = gzip
retention_policy = RECOVERY WINDOW OF 14 DAYS
minimum_redundancy = 1
pre_archive_retry_script = barman-cloud-wal-archive $cloud -z $dest $barman_server
post_backup_retry_script = barman-cloud-backup $cloud -z $dest $barman_server
CONF
  say "starting Barman $BARMAN_VERSION for $db_host_ip"
  # Secrets go by name, from this environment, so they're never on docker's
  # command line.
  PGPASSWORD=$(sops_value "$barman_secret" password) \
    AWS_ACCESS_KEY_ID=$(garage_value ACCESS_KEY_ID) \
    AWS_SECRET_ACCESS_KEY=$(garage_value SECRET_ACCESS_KEY) \
    AWS_DEFAULT_REGION=$(garage_value REGION) \
    docker run -d --name "$barman_container" --network host --restart no \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
    -e PGPASSWORD -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION \
    -e STREAMING_CONNINFO="host=$db_host_ip user=barman sslmode=require" \
    -e BARMAN_SERVER="$barman_server" -e GARAGE_URL="http://$gateway:3900" -e GARAGE_DEST="$dest" \
    -e RETENTION="RECOVERY WINDOW OF 14 DAYS" \
    -v "$state/barman.conf:/etc/barman.conf:ro" -v "$barman_volume:/var/lib/barman" \
    "$barman_image" >/dev/null
  say "Barman keeps its copies in the volume $barman_volume; \`docker exec $barman_container barman check $barman_server\`"
}
barman() { docker exec "$barman_container" barman "$@"; }

# Barman archives, and so uploads, only what it no longer needs in its streaming
# directory: it keeps the .partial it was writing when the cluster went, or, if
# there is none, the last finished file, to know where to resume. A graceful
# `down` leaves the latter: CNPG switches WAL as the primary stops, finishing the
# segment (OT-014 4.2's rebuild restored without it). With the old cluster gone,
# copy whatever is left to Garage under its segment's name, so the restore
# replays everything Barman received (Postgres stops at the end of its records).
# Only from `up`: while a cluster runs, the segment is still being written.
barman_push_newest() {
  local cloud="--endpoint-url http://$gateway:3900 --addressing-style path"
  local out
  # shellcheck disable=SC2016 # expanded in the container
  out=$(docker exec "$barman_container" sh -c '
    set -e
    for p in /var/lib/barman/'"$barman_server"'/streaming/*; do
      [ -f "$p" ] || continue
      case $p in *.tmp) continue ;; esac
      seg=$(basename "$p" .partial)
      # Gone since the glob: barman cron archived it, and its hook uploads it.
      cp "$p" "/tmp/$seg" 2>/dev/null || { [ ! -e "$p" ] && continue; }
      barman-cloud-wal-archive '"$cloud"' -z s3://'"$garage_bucket/$barman_server $barman_server"' "/tmp/$seg"
      rm "/tmp/$seg"
      echo "$seg"
    done') || die "couldn't copy Barman's newest WAL file to Garage: the restore would miss its writes"
  if [[ -n $out ]]; then say "copied Barman's newest WAL files to Garage: ${out//$'\n'/ }"; fi
}

# One line in /etc/hosts, tagged so `down` removes only its own.
add_host() {
  grep -qF "$hosts_tag" /etc/hosts && return
  printf '%s %s %s\n' "$edge_ip" "$app_host" "$hosts_tag" | as_root tee -a /etc/hosts >/dev/null
}
remove_host() {
  grep -qF "$hosts_tag" /etc/hosts || return 0
  as_root sed -i "\\|$hosts_tag\$|d" /etc/hosts
}

cmd_up() {
  preflight
  # Plaintext machine secrets live in memory only, and go when this exits.
  tmp=$(mktemp -d -p /dev/shm k8s.XXXXXX)
  trap 'rm -rf "$tmp" 2>/dev/null || sudo rm -rf "$tmp"' EXIT
  # Before sudo: fails here if you can't decrypt them.
  (umask 077 && sops decrypt --input-type binary --output-type binary "$talos_secrets" >"$tmp/secrets.yaml")
  talosctl gen config "$name" "https://$node:6443" --with-secrets "$tmp/secrets.yaml" \
    --talos-version "$TALOS_VERSION" --kubernetes-version "$KUBERNETES_VERSION" \
    --install-image "factory.talos.dev/metal-installer/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba:$TALOS_VERSION" \
    --install-disk /dev/vda --config-patch @deploy/k8s/cluster/talos/patch.yaml \
    --with-docs=false --with-examples=false \
    --output-types controlplane,talosconfig --output "$tmp/config" >/dev/null
  talosctl validate --config "$tmp/config/controlplane.yaml" --mode metal >/dev/null

  mkdir -p "$state/clusters"
  chmod 700 "$state"
  # `maintenance` leaves the VM waiting for our config instead of making its own
  # keys; the throwaway config it writes goes to $tmp. The VM gets its own scope:
  # started in the terminal's, it died when systemd-oomd killed the terminal
  # (2026-11-27), and oomd now passes it over while anything else can go.
  repo=$PWD
  cd "$tmp"
  as_root systemd-run --scope --quiet --unit "$name-k8s" -p ManagedOOMPreference=avoid \
    env HOME="$HOME" "$talosctl_bin" cluster create qemu --name "$name" --state "$state/clusters" \
    --presets iso,maintenance --talos-version "$TALOS_VERSION" \
    --controlplanes 1 --workers 0 --cpus-controlplanes "$cpus" --memory-controlplanes "${mem_gib}GiB" \
    --disks "virtio:${disk_gib}GiB" --cidr "$cidr" --talosconfig-destination "$tmp/unused"
  cd "$repo"
  if ufw_active; then
    local br
    br=$(bridge)
    [[ -n $br ]] || die "no bridge has $gateway"
    # Without these the VM gets no DHCP answer and can't reach the internet.
    as_root ufw allow in on "$br" comment "$name k8s"
    as_root ufw route allow in on "$br" comment "$name k8s"
    as_root ufw route allow out on "$br" comment "$name k8s"
  fi

  garage_start
  barman_start
  barman_push_newest

  install -m 600 "$tmp/config/talosconfig" "$TALOSCONFIG"
  talosctl config endpoint "$node"
  talosctl config node "$node"
  wait_for 300 "the VM" talosctl get disks --insecure --nodes "$node"
  talosctl apply-config --insecure --nodes "$node" --file "$tmp/config/controlplane.yaml"
  wait_for 600 "Talos to install and restart" talosctl version
  wait_for 300 "etcd to be bootstrapped" talosctl bootstrap
  wait_for 300 "the Kubernetes API's credentials" talosctl kubeconfig "$KUBECONFIG" --force
  chmod 600 "$KUBECONFIG"
  wait_for 600 "the Kubernetes API" kubectl get --raw /readyz
  wait_for 300 "the node to register" node_registered
  say "installing Cilium $CILIUM_VERSION"
  wait_for 120 "Cilium to be applied" install_cilium
  kubectl wait --for=condition=Ready node --all --timeout=600s
  # The node is Ready before cluster DNS answers.
  kubectl -n kube-system rollout status deployment/coredns --timeout=300s
  bootstrap_argocd
  add_host
  say "the app will be at https://$app_host once ArgoCD has synced; trust deploy/k8s/local-ca.crt"
  say "ready. For kubectl and talosctl: eval \"\$(./scripts/k8s.sh env)\""
}

cmd_down() {
  local br
  br=$(bridge)
  # Their data stays in the volumes.
  barman_stop
  garage_stop
  if [[ -e $state/clusters/$name ]]; then
    root_talosctl cluster destroy --force || say "destroy reported errors; cleaning up what is left"
  fi
  # A creation that stopped early can leave these behind.
  local pids
  mapfile -t pids < <(pgrep -f "qemu-system.*$state/clusters/$name/")
  if ((${#pids[@]})); then as_root kill "${pids[@]}" || true; fi
  if systemctl is-active --quiet "$name-k8s.scope"; then as_root systemctl stop "$name-k8s.scope" || true; fi
  if systemctl is-failed --quiet "$name-k8s.scope"; then as_root systemctl reset-failed "$name-k8s.scope" || true; fi
  # By comment, not bridge: after a reboot the bridge is gone, its rules aren't.
  if ufw_active; then
    local n
    while n=$(sudo ufw status numbered | awk -v c="# $name k8s" 'index($0, c) {
        sub(/^\[ */, ""); sub(/\].*/, ""); print; exit }') && [[ -n $n ]]; do
      as_root ufw --force delete "$n" >/dev/null
    done
  fi
  if [[ -n $br ]] && ip link show "$br" >/dev/null 2>&1; then as_root ip link delete "$br" || true; fi
  [[ ! -e $state/clusters ]] || as_root rm -rf "$state/clusters"
  rm -f "$state/kubeconfig" "$state/talosconfig"
  remove_host
  say "the cluster is gone"
}

cmd_env() {
  # Without it kubectl falls back to localhost:8080, the compose edge's port.
  [[ -f $KUBECONFIG ]] || die "no cluster: run \`just k8s-up\` first"
  printf 'export KUBECONFIG=%q\nexport TALOSCONFIG=%q\n' "$KUBECONFIG" "$TALOSCONFIG"
}

# A failed sync, a secret that won't decrypt and a rollout that never finishes each
# show up in a different place; this looks in all of them. Names only, no values.
cmd_status() {
  [[ -f $KUBECONFIG ]] || die "no cluster: run \`just k8s-up\` first"
  local problems
  problems=$(
    kubectl -n argocd get applications -o json | jq -r '.items[]
      | .metadata.name as $n
      | (select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
          | "application \($n): \(.status.sync.status // "Unknown"), \(.status.health.status // "Unknown")"),
        (.status.conditions[]? | "application \($n): \(.type): \(.message)"),
        (select(.status.operationState.phase as $p | ["Running", "Failed", "Error"] | index($p))
          | .status.operationState
          | "application \($n): sync \(.phase): \(.message)",
            (.syncResult.resources[]? | select((.status // "") == "SyncFailed" or (.hookPhase // "") == "Failed")
              | "application \($n): \(.kind) \(.namespace)/\(.name): \(.message)"))'
    kubectl get sopssecrets -A -o json 2>/dev/null | jq -r '.items[]
      | select(.status.message != "Healthy")
      | "secret \(.metadata.namespace)/\(.metadata.name): \(.status.message // "not decrypted yet")"'
    # A database that isn't ready, or whose WAL archiving or last backup failed.
    kubectl get clusters.postgresql.cnpg.io -A -o json 2>/dev/null | jq -r '.items[]
      | "database \(.metadata.namespace)/\(.metadata.name)" as $n
      | (select([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length == 0)
          | "\($n): \(.status.phase // "not ready")"),
        (.status.conditions[]? | select((.type == "ContinuousArchiving" or .type == "LastBackupSucceeded") and .status == "False")
          | "\($n): \(.type): \(.message)")'
    # Barman on the host: running, streaming, its slot and its backups (D7a).
    if [[ $(docker inspect -f '{{.State.Running}}' "$barman_container" 2>/dev/null) != true ]]; then
      echo "barman: $barman_container is not running (./scripts/k8s.sh barman)"
    else
      barman check "$barman_server" 2>&1 | sed -n 's/^[[:space:]]*\(.*FAILED.*\)$/barman: \1/p'
    fi
    kubectl get deployments,statefulsets,daemonsets -A -o json | jq -r '.items[]
      | (.spec.replicas // .status.desiredNumberScheduled // 0) as $want
      | (.status.updatedReplicas // .status.updatedNumberScheduled // 0) as $new
      | (.status.availableReplicas // .status.numberAvailable // 0) as $up
      | (.status.replicas // $want) as $all
      | select($new < $want or $up < $want or $all > $want)
      | "\(.kind | ascii_downcase) \(.metadata.namespace)/\(.metadata.name): \($new) of \($want) updated, \($up) available, \($all) in total"
        + ([.status.conditions[]? | select(.type == "Progressing" and .status == "False") | ": \(.message)"] | join(""))'
    kubectl get pods -A -o json | jq -r '.items[]
      | select(.status.phase != "Succeeded")
      | . as $p | (.status.containerStatuses // [])[], (.status.initContainerStatuses // [])[]
      | select(.state.waiting.reason // "" | . != "" and . != "ContainerCreating" and . != "PodInitializing")
      | "pod \($p.metadata.namespace)/\($p.metadata.name): \(.state.waiting.reason): \(.state.waiting.message // "")"'
  )
  if [[ -n $problems ]]; then
    echo "$problems"
    exit 1
  fi
  echo "every Application is synced and healthy, every secret decrypted, every rollout finished"
}

cmd_hosts() { add_host; grep -F "$hosts_tag" /etc/hosts; }
cmd_garage() { garage_start; }
cmd_barman() { barman_start; }

# The database restores from its newest backup when ArgoCD creates it, and doesn't
# start without one (D7). Starting empty is this explicit step, refused while the
# store holds anything: delete the backups first if that is really meant.
cmd_db_init() {
  [[ -f $KUBECONFIG ]] || die "no cluster: run \`just k8s-up\` first"
  local objects
  objects=$(garage bucket info "$garage_bucket" | awk '/^Objects:/ {print $2}') ||
    die "can't read bucket $garage_bucket: is Garage running? (./scripts/k8s.sh garage)"
  [[ $objects == 0 ]] ||
    die "bucket $garage_bucket holds $objects objects: the database restores from them, so nothing was changed"
  local backups
  backups=$(barman list-backups --minimal "$barman_server") ||
    die "can't list Barman's backups: is Barman running? (./scripts/k8s.sh barman)"
  [[ -z $backups ]] ||
    die "Barman holds backups of $barman_server: restore from them, so nothing was changed"
  local cluster
  cluster=$(kubectl kustomize deploy/k8s/overlays/local-initdb | yq 'select(.kind == "Cluster")')
  [[ -n $cluster ]] || die "overlays/local-initdb renders no Cluster"
  say "replacing the database with an empty one"
  # Straight after the delete, so ArgoCD doesn't recreate it as a restore first.
  kubectl -n overkill-todo delete cluster overkill-todo-db --ignore-not-found --wait
  kubectl create -f - <<<"$cluster"
  kubectl -n overkill-todo wait --for=condition=Ready cluster/overkill-todo-db --timeout=600s
  # Barman takes the first backup by itself once it can stream (deploy/k8s/barman/run.sh).
  say "the database is empty; Barman's first backup follows within minutes (just k8s-status)"
}

# Umami's database has no backups (D9), so a new one starts with Umami's
# default admin/umami and no site. This sets the admin password from
# the umami-admin secret and creates the site with the ID the web is configured with
# (overlays/local web-config), through a port-forward: the admin API isn't
# routed. Nothing secret is printed or put on a command line.
cmd_analytics_init() {
  [[ -f $KUBECONFIG ]] || die "no cluster: run \`just k8s-up\` first"
  local site password port pf token status admin
  admin=$(yq '.metadata.name' deploy/secrets/local/umami-admin.sops.yaml)
  site=$(kubectl kustomize deploy/k8s/overlays/local |
    yq 'select(.kind == "ConfigMap" and .metadata.name == "web-config*") | .data.PUBLIC_UMAMI_WEBSITE_ID')
  [[ $site =~ ^[0-9a-f-]{36}$ ]] || die "overlays/local sets no PUBLIC_UMAMI_WEBSITE_ID"
  password=$(kubectl -n analytics get secret "$admin" -o jsonpath='{.data.password}' | base64 -d)
  [[ -n $password ]] || die "secret analytics/$admin is missing or empty"
  kubectl -n analytics wait --for=condition=Ready cluster/umami-db --timeout=300s >/dev/null
  # Umami migrates only as it starts: against a database newer than it, restart it.
  if [[ $(kubectl -n analytics exec umami-db-1 -c postgres -- psql -X -At -d umami \
    -c "select to_regclass('public.website') is null") == t ]]; then
    say "the analytics database has no schema: restarting Umami to create it"
    kubectl -n analytics rollout restart deploy/umami >/dev/null
  fi
  kubectl -n analytics rollout status deploy/umami --timeout=300s >/dev/null
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  kubectl -n analytics port-forward svc/umami "$port:3000" >/dev/null &
  pf=$!
  # shellcheck disable=SC2064 # expand now: pf is local
  trap "kill $pf 2>/dev/null" EXIT
  local umami=http://127.0.0.1:$port
  for _ in {1..30}; do curl -fsS "$umami/api/heartbeat" >/dev/null 2>&1 && break; sleep 1; done
  login() { # password on stdin; prints the token, or nothing
    jq -Rn '{username: "admin", password: input}' |
      curl -sS "$umami/api/auth/login" -H 'content-type: application/json' --data-binary @- | jq -r '.token // empty'
  }
  token=$(login <<<"$password")
  if [[ -z $token ]]; then
    token=$(login <<<umami)
    [[ -n $token ]] || die "Umami accepts neither $admin's password nor the default: changed by hand?"
    jq -Rn '{currentPassword: "umami", newPassword: input}' <<<"$password" |
      curl -fsS "$umami/api/me/password" -H "authorization: Bearer $token" \
        -H 'content-type: application/json' --data-binary @- >/dev/null ||
      die "couldn't change Umami's default admin password"
    say "admin password set from $admin"
    # The change ends the session.
    token=$(login <<<"$password")
    [[ -n $token ]] || die "Umami doesn't accept the password it was just given"
  fi
  # An unknown site is a 200 with a null body, not a 404.
  local body
  body=$(curl -sS -w '\n%{http_code}' "$umami/api/websites/$site" -H "authorization: Bearer $token")
  status=${body##*$'\n'}
  body=${body%$'\n'*}
  [[ $status == 200 ]] || die "Umami answered $status for site $site"
  case $(jq -r '.id // empty' <<<"$body") in
    "$site") say "site $site exists" ;;
    '')
      jq -n --arg id "$site" --arg domain "$app_host" '{id: $id, name: "Overkill Todo (local cluster)", domain: $domain}' |
        curl -fsS "$umami/api/websites" -H "authorization: Bearer $token" \
          -H 'content-type: application/json' --data-binary @- >/dev/null ||
        die "couldn't create site $site"
      say "site $site created"
      ;;
    *) die "Umami answered a different site for $site" ;;
  esac
}

case ${1:-} in
  up | down | status | env | hosts | garage | barman) "cmd_$1" ;;
  db-init) cmd_db_init ;;
  analytics-init) cmd_analytics_init ;;
  *) sed -n '2,18s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac

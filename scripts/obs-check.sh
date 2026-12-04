#!/usr/bin/env bash
# Checks the observability config with the pinned images (`just obs-check`, and
# CI's observability job): the collector configs (compose's, and the cluster's
# log agent and collector, OT-014 D9), the alert rule unit tests, and every
# Alertmanager config.
set -euo pipefail
cd "$(dirname "$0")/.."
# Rule unit-test runner; same release as the vmalert image in compose.yaml.
vmalert_tool="victoriametrics/vmalert-tool:v1.156.0@sha256:5db1f962282311fe37212711fce72d55983a49a627c632feb38b318d949920fa"
images=$(docker compose --profile observability config --images)
collector=$(grep opentelemetry-collector <<<"$images")
alertmanager=$(grep alertmanager <<<"$images")
obs=$PWD/deploy/observability
docker run --rm -v "$obs/collector/config.yaml:/c.yaml:ro" "$collector" validate --config=/c.yaml
docker run --rm -v "$obs/collector:/c:ro" "$collector" validate --config=/c/agent.yaml --config=/c/pods.yaml
docker run --rm -v "$obs/collector:/c:ro" "$collector" validate --config=/c/config.yaml --config=/c/cluster.yaml
docker run --rm -v "$obs/alerts:/alerts:ro" "$vmalert_tool" unittest --disableAlertgroupLabel --files=/alerts/tests/*.yml
for f in alertmanager.yml alertmanager.prod.yml alertmanager.cluster.yml; do
  docker run --rm --entrypoint amtool -v "$obs/alertmanager:/am:ro" "$alertmanager" check-config "/am/$f"
done

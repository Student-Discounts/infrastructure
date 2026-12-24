#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(dirname "$infra")
context= values= render_dir= apply=0
while (( $# )); do
    case $1 in
        --context) context=${2:?}; shift 2 ;;
        --values) values=${2:?}; shift 2 ;;
        --render-dir) render_dir=${2:?}; shift 2 ;;
        --apply) apply=1; shift ;;
        *) fail "Unknown argument: $1" ;;
    esac
done
[[ -n "$context" && -n "$values" && -r "$values" ]] || fail 'Pass --context VK_CONTEXT --values FILE [--render-dir DIR] [--apply].'
case "$context" in sd-first|sd-monitoring-check|minikube|kind-*) fail 'Production profile cannot use a local development context.' ;; esac
for tool in helm kubectl yq jq python3; do command -v "$tool" >/dev/null || fail "Required command: $tool"; done

app=sd-prod
obs=sd-observability
kube=(kubectl --context "$context")
chart="$infra/helm/student-discounts"
telemetry_chart="$infra/helm/observability"
work=$(mktemp -d "${TMPDIR:-/tmp}/sd-vk.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
if [[ -z "$render_dir" ]]; then render_dir=$work; else mkdir -p -- "$render_dir"; fi

get() { yq -er "$1" "$values"; }
origin=$(get '.publicOrigin')
domain=$(get '.production.domain')
storage_class=$(get '.data.storageClass')
zone=$(get '.production.zone')
worker_selector=$(get '.production.workerSelector')
[[ "$origin" == "https://$domain" ]] || fail 'publicOrigin must equal https://production.domain.'
[[ "$storage_class" == "csi-ceph-ssd-$zone-retain" ]] || fail 'StorageClass must match the verified VK Cloud Cinder zone.'
[[ -n "$worker_selector" ]] || fail 'Select the four dedicated workers using production.workerSelector.'

yq -o=json '.' "$values" | python3 -c '
import ipaddress, json, sys
v = json.load(sys.stdin)
p, data = v["production"], v["data"]
for ranges in (p["loadBalancerSourceCIDRs"], p["podCIDRs"], p["apiServerCIDRs"], p["geoCIDRs"],
               p.get("studentStatusCIDRs", []), p.get("organizationsCIDRs", []), p["media"]["cidrs"],
               data["backup"]["endpointCIDRs"], v["networkPolicy"]["nodeCIDRs"],
               v["networkPolicy"]["s3CIDRs"], v["networkPolicy"]["webhookCIDRs"]):
    for value in ranges:
        network = ipaddress.ip_network(value)
        if network.prefixlen == 0:
            sys.exit("Production CIDR must not admit the entire Internet")
if p["apiServerCIDRs"] != v["networkPolicy"]["apiServerCIDRs"]:
    sys.exit("Application and observability charts must use the same validated API server CIDRs")
backup = data["backup"]["destinationPath"].removeprefix("s3://").split("/")[0]
buckets = (p["media"]["bucket"], backup, v["loki"]["s3"]["bucket"], v["tempo"]["s3"]["bucket"])
if len(set(buckets)) != 4:
    sys.exit("Media, PostgreSQL, Loki and Tempo require separate buckets")
'

endpoint=http://otel-collector.$obs.svc:4318
bash "$workspace/gateway/scripts/render-config.sh" --target kubernetes --profile prod \
    --otlp-endpoint "$endpoint" --origin "$origin" --output "$work/kong.yml"
app_values=(-f "$chart/values-prod.yaml" -f "$values" --set-file "kongConfig=$work/kong.yml")
telemetry_values=(-f "$telemetry_chart/values-prod.yaml" -f "$values" --set-string "storageClass=$storage_class")
helm template "$app" "$chart" -n "$app" "${app_values[@]}" --set production.publishEdge=true > "$render_dir/student-discounts.yaml"
helm template "$obs" "$telemetry_chart" -n "$obs" "${telemetry_values[@]}" > "$render_dir/observability.yaml"
bash "$infra/scripts/install-vk-data.sh" --context "$context" --values "$values" --render-dir "$render_dir"

# No cluster writes before all read-only preflight checks pass.
server_minor=$("${kube[@]}" version -o json | jq -er '.serverVersion | select(.major == "1") | .minor | match("^[0-9]+").string | tonumber')
(( server_minor >= 34 && server_minor <= 36 )) || fail 'Expected operator-supported Kubernetes 1.34–1.36.'
"${kube[@]}" -n kube-system get daemonsets -o json | jq -e 'any(.items[]; .metadata.name == "calico-node" and .status.numberReady >= 4)' >/dev/null ||
    "${kube[@]}" -n calico-system get daemonset calico-node -o json | jq -e '.status.numberReady >= 4' >/dev/null || fail 'Calico is not ready on the required workers.'
"${kube[@]}" get storageclass "$storage_class" -o json | jq -e '.reclaimPolicy == "Retain" and .provisioner == "cinder.csi.openstack.org"' >/dev/null || fail 'The verified StorageClass must use Cinder CSI with Retain.'
"${kube[@]}" get nodes -l "$worker_selector" -o json | jq -e --arg zone "$zone" '
    def millicpu: if endswith("m") then rtrimstr("m")|tonumber else tonumber*1000 end;
    def mib: if endswith("Ki") then (rtrimstr("Ki")|tonumber)/1024 elif endswith("Mi") then rtrimstr("Mi")|tonumber else (rtrimstr("Gi")|tonumber)*1024 end;
    .items | length == 4 and all(.[];
      .metadata.labels["topology.kubernetes.io/zone"] == $zone and
      (.spec.unschedulable != true) and
      ((.spec.taints // []) | all(.effect != "NoSchedule" and .effect != "NoExecute")) and
      any(.status.conditions[]; .type == "Ready" and .status == "True") and
      (.status.capacity.cpu | millicpu) >= 4000 and (.status.capacity.memory | mib) >= 7500 and
      (.status.allocatable.cpu | millicpu) >= 3400 and (.status.allocatable.memory | mib) >= 6850)
' >/dev/null || fail 'Need four eligible same-zone workers with one-worker-loss allocatable headroom.'
# Provider quota, attached root disks, LB reservation/source ranges and bucket
# IAM are not Kubernetes objects. Require an explicit operator attestation.
[[ $(get '.production.providerCapacityVerified') == true ]] || fail 'Verify VK quotas, disks, reserved LB/IP and bucket access before setting production.providerCapacityVerified=true.'

keys() {
    local namespace=$1 secret=$2; shift 2
    for key in "$@"; do
        # Query only for presence; do not print secret content.
        "${kube[@]}" -n "$namespace" get secret "$secret" -o json |
            jq -e --arg key "$key" '(.data[$key] // "") | length > 0' >/dev/null || fail "Missing $namespace/$secret key: $key"
    done
}
keys "$app" "$(get '.production.jwtSecret')" private.pem public.pem
keys "$app" "$(get '.production.tlsSecret')" tls.crt tls.key
keys "$app" "$(get '.production.mediaTokenSecret')" media-token
keys "$app" "$(get '.production.antifraudSecret')" antifraud-token-secret antifraud-ip-hash-salt antifraud-valkey-password
keys "$app" "$(get '.production.media.secretName')" access-key-id secret-access-key
keys "$app" "$(get '.data.valkeySecret')" password
keys "$app" "$(get '.data.backup.credentialsSecret')" ACCESS_KEY_ID ACCESS_SECRET_KEY REGION
if [[ $(yq -r '.production.registrySecret // ""' "$values") != '' ]]; then
    keys "$app" "$(get '.production.registrySecret')" .dockerconfigjson
fi
for service in auth submission moderation media catalog search antifraud; do
    secret=$(get ".data.databaseSecrets.$service")
    keys "$app" "$secret" username password
    "${kube[@]}" -n "$app" get secret "$secret" -o json | jq -e --arg user "$service" '
       .type == "kubernetes.io/basic-auth" and (.data.username | @base64d) == $user' >/dev/null ||
        fail "The $service database Secret must use its service's own role."
done
keys "$obs" "$(get '.grafana.adminSecret')" admin-user admin-password
keys "$obs" "$(get '.loki.s3.secretName')" access-key-id secret-access-key
keys "$obs" "$(get '.tempo.s3.secretName')" access-key-id secret-access-key
webhook=$(get '.alertmanager.webhookSecret')
keys "$obs" "$webhook" webhook-url
"${kube[@]}" -n "$obs" get secret "$webhook" -o json |
    jq -e '(.data["webhook-url"] | @base64d) | startswith("https://")' >/dev/null || fail 'Alertmanager webhook must use HTTPS.'

if (( ! apply )); then
    printf 'Rendered and passed read-only cluster preflight for %s. No changes applied.\n' "$context"
    exit 0
fi

bash "$infra/scripts/install-vk-data.sh" --context "$context" --values "$values" --render-dir "$render_dir" --apply
helm upgrade --install "$obs" "$telemetry_chart" --kube-context "$context" -n "$obs" \
    "${telemetry_values[@]}" --wait --timeout 8m

# Verify a ready Search consumer before enabling the new Catalog publisher.
# Keep an existing public Service during upgrades; publish it last on first install.
publish=false
if [[ -n $("${kube[@]}" -n "$app" get svc web-public --ignore-not-found -o name) ]]; then publish=true; fi
helm upgrade --install "$app" "$chart" --kube-context "$context" -n "$app" \
    "${app_values[@]}" --set "production.publishEdge=$publish" --set production.searchPublisherEnabled=false \
    --atomic --timeout 12m
helm upgrade --install "$app" "$chart" --kube-context "$context" -n "$app" \
    "${app_values[@]}" --set production.publishEdge=true --set production.searchPublisherEnabled=true \
    --atomic --timeout 12m
printf 'Rolled out %s; validate DNS, client IP and TLS before directing public traffic.\n' "$context"

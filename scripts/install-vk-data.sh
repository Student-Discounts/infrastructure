#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s --context CONTEXT --values FILE [--render-dir DIR] [--apply]\n' "${0##*/}" >&2
}
fail() { printf 'vk-data: %s\n' "$*" >&2; exit 1; }

context='' values='' render_dir='' apply=false
while (( $# )); do
  case $1 in
    --context|--values|--render-dir)
      if (( $# < 2 )) || [[ -z $2 || $2 == --* ]]; then
        usage
        exit 2
      fi
      case $1 in
        --context) context=$2 ;;
        --values) values=$2 ;;
        --render-dir) render_dir=$2 ;;
      esac
      shift 2 ;;
    --apply) apply=true; shift ;;
    *) usage; exit 2 ;;
  esac
done
[[ -n $context && -f $values ]] || { usage; exit 2; }

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
chart="$root/helm/vk-data"
prod_ns=sd-prod
operator_ns=sd-operators
work=$(mktemp -d)
forward_pid=
cleanup() {
  if [[ -n $forward_pid ]]; then
    kill "$forward_pid" 2>/dev/null || true
    wait "$forward_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

if [[ -z $render_dir ]]; then
  render_dir=$(mktemp -d "${TMPDIR:-/tmp}/sd-vk-data-render.XXXXXX")
fi
mkdir -p "$render_dir"
render_dir=$(cd "$render_dir" && pwd)
helm template sd-vk-data "$chart" -n "$prod_ns" --kube-version 1.34.0 -f "$values" > "$render_dir/vk-data.yaml"

# Pinned published archives are also the source of the CRDs in the preflight output.
operators=(cert-manager cloudnative-pg plugin-barman-cloud strimzi-kafka-operator)
urls=(
  'https://charts.jetstack.io/charts/cert-manager-v1.21.3.tgz'
  'https://github.com/cloudnative-pg/charts/releases/download/cloudnative-pg-v0.29.2/cloudnative-pg-0.29.2.tgz'
  'https://github.com/cloudnative-pg/charts/releases/download/plugin-barman-cloud-v0.9.0/plugin-barman-cloud-0.9.0.tgz'
  'https://github.com/strimzi/strimzi-kafka-operator/releases/download/1.0.1/strimzi-kafka-operator-helm-3-chart-1.0.1.tgz'
)
digests=(
  9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
  9df3f074ecaa8af10277ad155899470618ea9a565d7c7c48187bdc7887655960
  7fb78e89f25c18737e5649ae3c5e840065052f89757d541eaf310a1706ebd7dd
  94ed329041426d9044616efd006dbcac8a94e3258a41ac5c849d37adb1e42cf5
)
for i in "${!operators[@]}"; do
  name=${operators[$i]}
  archive="$work/$name.tgz"
  curl -fsSL --retry 2 --connect-timeout 10 --max-time 45 -o "$archive" "${urls[$i]}"
  printf '%s  %s\n' "${digests[$i]}" "$archive" | shasum -a 256 -c - >/dev/null
  helm template "$name" "$archive" --namespace "$operator_ns" --include-crds \
    --kube-version 1.34.0 -f "$chart/operators/$name.yaml" > "$render_dir/$name.yaml"
done
printf 'Rendered pinned data and operator manifests: %s\n' "$render_dir"
$apply || exit 0

for tool in jq kubectl yq; do command -v "$tool" >/dev/null || fail "$tool is required for --apply"; done
kube=(kubectl --context "$context")
prod=("${kube[@]}" --namespace "$prod_ns")
operator=("${kube[@]}" --namespace "$operator_ns")
data=$(yq -o=json '.data' "$values")
apps=(auth submission moderation media catalog search antifraud)
version=$("${kube[@]}" version -o json | jq -r '.serverVersion.gitVersion')
[[ $version =~ ^v1\.(34|35|36)\.[0-9]+ ]] || fail "Kubernetes $version is outside the pinned operator range (1.34–1.36)"
storage=$(jq -er '.storageClass' <<< "$data")
"${kube[@]}" get storageclass "$storage" -o json | jq -e '
  .reclaimPolicy == "Retain" and .provisioner == "cinder.csi.openstack.org"
' >/dev/null || fail "StorageClass $storage must be retained OpenStack Cinder storage"
"${kube[@]}" get namespace "$prod_ns" >/dev/null

require_secret() {
  local name=$1
  shift
  "${prod[@]}" get secret "$name" -o json | jq -e --args '
    .data as $data | all($ARGS.positional[]; ($data[.] // "") | length > 0)
  ' "$@" >/dev/null || fail "Secret $name in $prod_ns needs nonempty keys: $*"
}
for app in "${apps[@]}"; do
  secret=$(jq -er --arg app "$app" '.databaseSecrets[$app]' <<< "$data")
  "${prod[@]}" get secret "$secret" -o json | jq -e --arg app "$app" '
    .type == "kubernetes.io/basic-auth" and .data.username == ($app | @base64)
    and ((.data.password // "") | length > 0)
  ' >/dev/null || fail "Secret $secret in $prod_ns must be kubernetes.io/basic-auth with username $app and a nonempty password"
done
require_secret "$(jq -er '.valkeySecret' <<< "$data")" password
require_secret "$(jq -er '.backup.credentialsSecret' <<< "$data")" ACCESS_KEY_ID ACCESS_SECRET_KEY REGION
catalog=${CATALOG_SOURCE:-$root/../catalog}
[[ -f $catalog/scripts/register-search-schema.sh ]] || fail "Catalog schema registration script not found in $catalog"

"${kube[@]}" create namespace "$operator_ns" --dry-run=client -o yaml | "${kube[@]}" apply -f - >/dev/null
for i in "${!operators[@]}"; do
  name=${operators[$i]}
  helm upgrade --install "$name" "$work/$name.tgz" --kube-context "$context" --namespace "$operator_ns" \
    -f "$chart/operators/$name.yaml" --wait --timeout 5m
  case $name in
    cert-manager)
      "${kube[@]}" wait --for=condition=Established --timeout=90s crd/certificates.cert-manager.io ;;
    cloudnative-pg)
      "${kube[@]}" wait --for=condition=Established --timeout=90s crd/clusters.postgresql.cnpg.io \
        crd/databases.postgresql.cnpg.io crd/scheduledbackups.postgresql.cnpg.io ;;
    plugin-barman-cloud)
      "${kube[@]}" wait --for=condition=Established --timeout=90s crd/objectstores.barmancloud.cnpg.io
      "${operator[@]}" wait --for=condition=Ready --timeout=120s certificate --all ;;
    strimzi-kafka-operator)
      "${kube[@]}" wait --for=condition=Established --timeout=90s crd/kafkas.kafka.strimzi.io \
        crd/kafkanodepools.kafka.strimzi.io crd/kafkatopics.kafka.strimzi.io crd/kafkausers.kafka.strimzi.io ;;
  esac
done

"${kube[@]}" apply --dry-run=server -f "$render_dir/vk-data.yaml" >/dev/null
helm upgrade --install sd-vk-data "$chart" --kube-context "$context" --namespace "$prod_ns" -f "$values"
"${prod[@]}" wait --for=condition=Ready --timeout=10m clusters.postgresql.cnpg.io/sd-postgres
for app in "${apps[@]}"; do
  database="databases.postgresql.cnpg.io/sd-postgres-$app"
  generation=$("${prod[@]}" get "$database" -o jsonpath='{.metadata.generation}')
  "${prod[@]}" wait --for="jsonpath={.status.observedGeneration}=$generation" --timeout=120s "$database"
  "${prod[@]}" wait --for='jsonpath={.status.applied}=true' --timeout=120s "$database"
done

# Database CRs manage objects and ownership, not ACLs. Use the operator's pod-local
# peer authentication rather than creating a remote superuser credential.
primary=$("${prod[@]}" get clusters.postgresql.cnpg.io sd-postgres -o jsonpath='{.status.currentPrimary}')
{
  printf 'BEGIN;\nREVOKE ALL ON DATABASE postgres, template1 FROM PUBLIC;\nGRANT CONNECT ON DATABASE postgres TO cnpg_metrics_exporter;\n'
  for app in "${apps[@]}"; do
    printf 'REVOKE ALL ON DATABASE "%s" FROM PUBLIC;\nGRANT CONNECT ON DATABASE "%s" TO "%s", cnpg_metrics_exporter;\n' "$app" "$app" "$app"
  done
  printf 'COMMIT;\n'
  for app in "${apps[@]}"; do
    printf '\\connect %s\nBEGIN;\nREVOKE ALL ON SCHEMA public FROM PUBLIC;\nGRANT USAGE, CREATE ON SCHEMA public TO "%s";\nGRANT USAGE ON SCHEMA public TO cnpg_metrics_exporter;\nCOMMIT;\n' "$app" "$app"
  done
} | "${prod[@]}" exec -i "$primary" -c postgres -- psql -X -w -v ON_ERROR_STOP=1 -d postgres -U postgres

"${prod[@]}" wait --for=condition=Ready --timeout=10m kafkas.kafka.strimzi.io/sd-kafka
"${prod[@]}" wait --for=condition=Ready --timeout=5m -l strimzi.io/cluster=sd-kafka \
  kafkatopics.kafka.strimzi.io,kafkausers.kafka.strimzi.io
require_secret sd-kafka-cluster-ca-cert ca.p12 ca.password
for app in submission moderation media catalog search antifraud registry; do
  require_secret "sd-kafka-$app" user.p12 user.password
done
"${prod[@]}" rollout status deployment/sd-rate-limit --timeout=180s
"${prod[@]}" rollout status deployment/schema-registry --timeout=300s

"${prod[@]}" port-forward --address 127.0.0.1 service/schema-registry :8081 > "$work/port-forward.log" 2>&1 &
forward_pid=$!
for ((i = 0; i < 10; i++)); do
  registry_port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> 8081$/\1/p' "$work/port-forward.log")
  [[ -n $registry_port ]] && break
  kill -0 "$forward_pid" 2>/dev/null || break
  sleep 1
done
[[ -n $registry_port ]] || fail 'could not port-forward to the private Schema Registry'
CATALOG_SCHEMA_REGISTRY_URL="http://127.0.0.1:$registry_port" bash "$catalog/scripts/register-search-schema.sh"
printf '\nPrivate production data services and Catalog Search schema are ready.\n'

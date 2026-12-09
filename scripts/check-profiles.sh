#!/usr/bin/env bash
set -euo pipefail
umask 077
infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workspace=$(dirname "$infra")
chart="$infra/helm/student-discounts"
observability="$infra/helm/observability"
# shellcheck source=../versions.lock
source "$infra/versions.lock"
for tool in helm docker yq jq openssl python3 curl; do
    command -v "$tool" >/dev/null || { printf 'Missing %s\n' "$tool" >&2; exit 1; }
done
work=$(mktemp -d "${TMPDIR:-/tmp}/sd-profiles.XXXXXXXX")
work=$(cd "$work" && pwd -P)
network="sd-profile-$(openssl rand -hex 5)"
cleanup() {
    docker rm -f "$network-receiver" "$network-alertmanager" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf -- "$work"
}
trap cleanup EXIT

render_gateway() {
    bash "$workspace/gateway/scripts/render-config.sh" --target "$1" --profile "$2" \
        --otlp-endpoint "$3" --origin "$4" --output "$5"
}
render_gateway kubernetes dev '' http://localhost:5173 "$work/kong-off.yml"
render_gateway kubernetes dev http://otel-collector.sd-first.svc:4318 http://localhost:5173 "$work/kong-dev.yml"
render_gateway kubernetes prod http://otel-collector.sd-observability.svc:4318 https://discounts.example.org "$work/kong-prod.yml"
render_gateway compose dev http://otel-collector:4318 http://localhost:5173 "$work/kong-compose.yml"

geo="$workspace/submission/dev/stubs/mappings"
fixture="$infra/deploy/vk-cloud.example.yaml"
yq '{"images": .images, "seniorEmail": .seniorEmail}' "$fixture" > "$work/dev-values.yaml"
chmod 644 "$work"/kong-*.yml
dev_values=(-f "$chart/values-dev.yaml" -f "$work/dev-values.yaml"
    --set-file "geoTimezone=$geo/timezone-moscow.json" --set-file "geoSuggestions=$geo/geo-suggestions.json"
    --set-file "geoNoMatch=$geo/geo-no-match.json")
helm template sd-first "$chart" -n sd-first "${dev_values[@]}" --set-file "kongConfig=$work/kong-off.yml" > "$work/app-off.yml"
helm template sd-first "$chart" -n sd-first "${dev_values[@]}" --set-file "kongConfig=$work/kong-dev.yml" --set telemetry.enabled=true > "$work/app-dev.yml"
helm template sd-prod "$chart" -n sd-prod -f "$chart/values-prod.yaml" -f "$fixture" \
    --set-file "kongConfig=$work/kong-prod.yml" > "$work/app-prod.yml"
helm template sd-observability "$observability" -n sd-first -f "$observability/values-dev.yaml" > "$work/obs-dev.yml"
helm template sd-observability "$observability" -n sd-observability -f "$observability/values-prod.yaml" -f "$fixture" \
    --set-string storageClass=csi-ceph-ssd-ru-msk-a-retain > "$work/obs-prod.yml"
if helm template sd-prod "$chart" -f "$chart/values-prod.yaml" > "$work/invalid.log" 2>&1; then
    printf 'Production render accepted missing inputs\n' >&2; exit 1
fi
yq '.production.geoURL = "http://geo-fixture:8080"' "$fixture" > "$work/invalid-values.yml"
if helm template sd-prod "$chart" -n sd-prod -f "$chart/values-prod.yaml" -f "$work/invalid-values.yml" \
    --set-file "kongConfig=$work/kong-prod.yml" > "$work/invalid.log" 2>&1; then
    printf 'Production render accepted fixture Geo\n' >&2; exit 1
fi
bash "$infra/scripts/install-vk-data.sh" --context offline-check --values "$fixture" --render-dir "$work"
python3 "$infra/scripts/validate-profiles.py" "$work" "$observability/files/dashboards"

for profile in off dev prod compose; do
    docker run --rm -e KONG_DATABASE=off --entrypoint kong -v "$work/kong-$profile.yml:/tmp/kong.yml:ro" kong:3.9.4 config parse /tmp/kong.yml >/dev/null
done
KONG_RENDERED_CONFIG="$work/kong-compose.yml" docker compose -f "$workspace/gateway/compose.yaml" \
    -f "$workspace/gateway/compose.observability.yaml" config --quiet
docker compose -f "$infra/compose.observability.yaml" config --quiet

map() {
    NAME=$2 KEY=$3 yq -r 'select(.kind == "ConfigMap" and .metadata.name == strenv(NAME)).data[strenv(KEY)]' "$1"
}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=discounts.example.org' \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null
for profile in off dev prod; do
    mkdir "$work/nginx-$profile"
    map "$work/app-$profile.yml" web-nginx default.conf > "$work/nginx-$profile/default.conf"
    docker run --rm --add-host gateway:127.0.0.1 --add-host otel-collector.sd-first.svc:127.0.0.1 \
        --add-host otel-browser.sd-first.svc:127.0.0.1 --add-host otel-collector.sd-observability.svc:127.0.0.1 \
        --add-host otel-browser.sd-observability.svc:127.0.0.1 \
        -v "$work/nginx-$profile:/etc/nginx/conf.d:ro" -v "$work/tls.key:/etc/nginx/tls/tls.key:ro" \
        -v "$work/tls.crt:/etc/nginx/tls/tls.crt:ro" nginx:1.28-alpine nginx -t
done
# promtool checks referenced credential files without making a network request.
mkdir "$work/serviceaccount"
printf 'offline-validation\n' > "$work/serviceaccount/token"
cp "$work/tls.crt" "$work/serviceaccount/ca.crt"
chmod 755 "$work/serviceaccount"
chmod 644 "$work/serviceaccount/"*
for profile in dev prod; do
    config="$work/$profile"; mkdir "$config"
    for spec in 'otel-collector collector.yaml' 'prometheus prometheus.yml' 'prometheus scrape-kubernetes.yml' \
                'prometheus alerts.yml' 'loki loki.yaml' 'tempo tempo.yaml'; do
        read -r name key <<< "$spec"
        map "$work/obs-$profile.yml" "$name" "$key" > "$config/$key"
    done
    if [[ "$profile" == prod ]]; then
        map "$work/obs-$profile.yml" prometheus alertmanager-targets.json > "$config/alertmanager-targets.json"
    fi
    chmod 755 "$config"
    chmod 644 "$config"/*
    docker run --rm -e SD_OBSERVABILITY_PROFILE="$profile" -v "$config:/etc/sd:ro" "$collector" validate --config=/etc/sd/collector.yaml
    docker run --rm --entrypoint /bin/promtool -v "$config:/etc/sd:ro" \
        -v "$work/serviceaccount:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
        "$prometheus" check config /etc/sd/prometheus.yml
    docker run --rm -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -v "$config:/etc/sd:ro" "$loki" \
        -config.file=/etc/sd/loki.yaml -config.expand-env=true -verify-config=true
    docker run --rm -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -v "$config:/etc/sd:ro" "$tempo" \
        -config.file=/etc/sd/tempo.yaml -config.expand-env=true -config.verify=true
done
docker run --rm --entrypoint /bin/promtool -v "$observability/files/rules:/rules:ro" "$prometheus" test rules /rules/alerts.test.yml

# Use the production notification configuration and mount its webhook URL from
# a file. Shorten timings only for this isolated firing/recovery transport check.
map "$work/obs-prod.yml" alertmanager alertmanager.yml > "$work/alertmanager.yml"
chmod 644 "$work/alertmanager.yml"
docker run --rm --entrypoint /bin/amtool -v "$work/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
    "$alertmanager" check-config /etc/alertmanager/alertmanager.yml
mkdir "$work/webhook"; chmod 755 "$work/webhook"
printf 'http://receiver:8080/notification\n' > "$work/webhook/webhook-url"
chmod 644 "$work/webhook/webhook-url"
yq -i '.route.group_wait = "1s" | .route.group_interval = "1s"' "$work/alertmanager.yml"
docker network create --internal "$network" >/dev/null
docker run -d --name "$network-receiver" --network "$network" --network-alias receiver python:3.13-alpine python -u -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/notification" and any(a["labels"]["alertname"] == "SdNotificationSmoke" for a in data["alerts"]):
            print("verified " + data["status"], flush=True)
        self.send_response(204)
        self.end_headers()
HTTPServer(("0.0.0.0",8080), Handler).serve_forever()
' >/dev/null
chmod 644 "$work/alertmanager.yml"
docker run -d --name "$network-alertmanager" --network "$network" --network-alias alertmanager \
    -v "$work/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" -v "$work/webhook:/run/sd-secrets:ro" \
    "$alertmanager" --config.file=/etc/alertmanager/alertmanager.yml --cluster.listen-address= >/dev/null
wait_signal() {
    local deadline=$((SECONDS+22))
    until "$@"; do (( SECONDS < deadline )) || return 1; sleep 1; done
}
wait_signal docker exec "$network-receiver" python -c \
    'from urllib.request import urlopen; urlopen("http://alertmanager:9093/-/ready", timeout=2).close()' >/dev/null 2>&1
alert() {
    docker exec "$network-receiver" python -c '
import datetime, json, sys
from urllib.request import Request, urlopen
now = datetime.datetime.now(datetime.timezone.utc)
payload = [{"labels":{"alertname":"SdNotificationSmoke"}, "startsAt":(now-datetime.timedelta(minutes=1)).isoformat(),
            "endsAt":(now+datetime.timedelta(seconds=int(sys.argv[1]))).isoformat()}]
request = Request("http://alertmanager:9093/api/v2/alerts", data=json.dumps(payload).encode(),
                  headers={"Content-Type": "application/json"})
urlopen(request, timeout=3).close()' "$1"
}
received() { docker logs "$network-receiver" 2>&1 | grep -Fxq "verified $1"; }
alert 120
wait_signal received firing
alert -1
wait_signal received resolved
printf 'PASS: profiles, pinned native configuration validators, Prometheus rules and actual Alertmanager firing/resolution delivery\n'

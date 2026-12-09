#!/usr/bin/env bash
set -euo pipefail
infra=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../versions.lock
source "$infra/versions.lock"
output=${1:?Pass the destination jar path}
verify() {
    local actual
    actual=$(openssl dgst -sha256 -r "$1")
    [[ ${actual%% *} == "$java_agent_sha256" ]]
}
if [[ -f "$output" ]] && verify "$output"; then exit 0; fi
work=$(mktemp "${output}.XXXXXXXX")
trap 'rm -f -- "$work"' EXIT
curl -fLSs --retry 2 --max-time 120 \
    "https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v${java_agent_version}/opentelemetry-javaagent.jar" \
    -o "$work"
verify "$work" || { printf 'OpenTelemetry Java agent checksum mismatch\n' >&2; exit 1; }
mv -- "$work" "$output"

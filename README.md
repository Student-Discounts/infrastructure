# Platform deployment and observability

The application chart deploys Auth, Submission, Moderation, Media, Catalog, Search, Antifraud (with its own Valkey), Kong and Web/Nginx. Use the Minikube profile for development or the VK Cloud profile for production. Monitoring is a separate `sd-observability` release; application readiness does not depend on telemetry.

## Prerequisites

Place this repository beside `auth/`, `submission/`, `moderation/`, `catalog/`,
`search/`, `antifraud/`, `gateway/` and `web/` on the corresponding `feature/monitoring` branches.
Use absolute `WEB_SOURCE` and `MODERATION_SOURCE` paths for sibling worktrees.
If the default Moderation checkout has no services, the development runner uses a
temporary detached worktree from `origin/dev`.

Install a Java 25 JDK and put it on `PATH` or set `JAVA_HOME`. Install Gradle and
Maven (the runner uses their binaries, not wrappers), Docker, Helm, kubectl,
Minikube, Python 3, Git, jq, yq v4, OpenSSL and curl 7.76 or newer. Start Docker before
running the script and allocate at least 8 CPUs and 8 GiB for Minikube. Keep at
least 5 GiB free in Docker storage for app images and dependencies. Node is a
Docker build stage; it does not need to be installed on the host. Keep local
ports `18085` (temporary Schema Registry setup), `8000` (Kong) and `5173` (web)
available.

## Deploy

From this repository, generate a dedicated demo senior identity. Keep the values
in the shell environment for the smoke and browser login; do not commit them.

```bash
export SD_E2E_SENIOR_EMAIL="sd-e2e-$(openssl rand -hex 6)@example.com"
export SD_E2E_SENIOR_PASSWORD="E2e-$(openssl rand -hex 20)"
bash scripts/deploy-minikube.sh
```

The runner builds the service images, loads them into Minikube, provisions the
local Secrets, and installs or upgrades `sd-first` in the `sd-first` namespace
and context without switching the current kubectl context. Helm waits for the
workloads and Kafka topic job. The script then registers Catalog's Search schema
and inserts the `cafe` category if absent. No demo users, cards or events are
inserted directly.

Antifraud gets its own small Valkey (`antifraud-valkey`, 48 MB, no persistence,
ACL limited to `af:*` keys without dangerous commands) instead of sharing Kong's
rate-limit Valkey: losing it only resets bot-scoring profiles, and Kong's limiter
keeps its strict command list. In production Antifraud requests 256 MiB with a
384 MiB limit and a 192 MiB heap. Development credentials live in the separate
`sd-antifraud` Secret, so clusters created before Antifraud keep their
`sd-first-secrets`.

The default Minikube profile omits the agent, Nginx exporter and observability release.
Opt in to traces, metrics and redacted logs:

```bash
SD_OBSERVABILITY=1 WEB_SOURCE=/absolute/path/to/web-monitoring bash scripts/deploy-minikube.sh
```

The optional `SD_MINIKUBE_PROFILE` changes the Minikube context, not the `sd-first`
namespace or release. Use a disposable context for outage/verification runs.
Disabling telemetry on redeploy disables application export; if you no longer
need an existing monitoring release, uninstall it separately.

Run the same command to redeploy. It uses a fresh app image tag and leaves the
profile, PVCs and Secrets in place. Existing Secret values are not overwritten;
if a required key is missing, repair the Secret before retrying. The runner
closes its own temporary Registry port-forward and removes any worktree it
created, even on interruption. A failed deployment leaves the cluster available
for inspection:

```bash
kubectl --context sd-first -n sd-first get pods,jobs,pvc
helm status sd-first --kube-context sd-first -n sd-first
```

## Run the end-to-end smoke

In two separate terminals, start and leave these forwards running. Nothing else
needs a host port.

```bash
kubectl --context sd-first -n sd-first port-forward --address 127.0.0.1 svc/gateway 8000:8000
```

```bash
kubectl --context sd-first -n sd-first port-forward --address 127.0.0.1 svc/web 5173:8080
```

In the original shell, with the same senior email and password exported:

```bash
GATEWAY_URL=http://localhost:8000 WEB_URL=http://localhost:5173 python3 scripts/e2e.py
```

The smoke registers the senior through Auth, restarts only the Auth deployment
so the configured role is assigned, and exercises authorization, an uploaded
image, moderation, publication, a place-name change, public Catalog and Search,
and the web proxy. On a rerun with the same email, use the same password. The
smoke uses the deterministic Geo fixture for its place coordinates, not a live
Geo provider.

For browser verification, open `http://localhost:5173/login` in a fresh tab,
sign in with the demo senior credentials, and verify `/profile` shows the
configured identity and `SENIOR_MODERATOR` role. The full submission workflow is
verified over the public APIs, not the current web UI placeholders. Stop the two
port-forwards with Ctrl-C when finished; the cluster and data stay intact.

## Inspect development telemetry

Forward the private services from `sd-first` (`$SD_MINIKUBE_PROFILE` if overridden):

| Service | Forward |
|---|---|
| Grafana | `3000:3000` |
| Prometheus | `19090:9090` |
| Loki | `13100:3100` |
| Tempo | `13200:3200` |

For each service, run `kubectl --context sd-first -n sd-first port-forward --address 127.0.0.1 svc/<service> <forward>`.
Open [Grafana](http://localhost:3000) as `admin` using the local-only initial Grafana password `admin`.
The provisioned Student Discounts dashboards cover the platform, JVM requests/resources,
submission and moderation, Kubernetes/dependencies, and traces/logs/browser signals.
Production-only panels show no data in development.

Use a current [Grafana-supported browser](https://grafana.com/docs/grafana/latest/setup-grafana/installation/#supported-web-browsers).
On Safari, the trace tables require Safari 18.4 or newer for JavaScript iterator
helpers. If a table shows `toArray is not a function`, open the same dashboard
in current Chrome/Chromium or update Safari. The error affects rendering, not
trace or log collection; no deployment restart is needed.

Record `export SD_E2E_STARTED_AT=$(date +%s)` before the API smoke, then run
`python3 scripts/check-observability.py`. With disposable context `sd-monitoring-check`,
add `--outage-context sd-monitoring-check` to check that service traffic works while
the collector is down. Nginx access records link to the server trace; a browser API
span links to a **separate** backend trace when Kong returns a sampled trace ID.
Data in the local telemetry backends is ephemeral. Development does not send notifications.

### Develop on the host without Minikube

1. In `infrastructure`, run `docker compose -f compose.observability.yaml up -d --wait`.
2. In `gateway`, render an opt-in config, then start Kong:
   ```bash
   export KONG_RENDERED_CONFIG=\"$(mktemp)\"
   bash scripts/render-config.sh --target compose --profile dev \\
     --otlp-endpoint http://otel-collector:4318 --output \"$KONG_RENDERED_CONFIG\"
   docker compose -f compose.yaml -f compose.observability.yaml up -d
   ```
3. Use each service's own local dependency setup. Fetch the locked agent using
   `bash scripts/fetch-java-agent.sh /absolute/path/opentelemetry-javaagent.jar`
   and add the following to the application's environment before `bootRun` or Maven:
   ```bash
   export JAVA_TOOL_OPTIONS=\"-javaagent:/absolute/path/opentelemetry-javaagent.jar\"
   export OTEL_SERVICE_NAME=auth # use the actual service name for each JVM
   export OTEL_RESOURCE_ATTRIBUTES=\"service.instance.id=$(hostname)-auth,deployment.environment.name=dev\"
   export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:14318 OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
   export OTEL_PROPAGATORS=tracecontext OTEL_INSTRUMENTATION_MICROMETER_ENABLED=true
   export OTEL_METRIC_EXPORT_INTERVAL=15000 OTEL_EXPORTER_OTLP_TIMEOUT=3000
   ```
4. In the Web checkout, use `VITE_TELEMETRY_ENABLED=true npm run dev`. The Vite
   config endpoint enables same-origin, bounded browser tracing only in this mode.
   The gateway override and collector share `sd-telemetry`; Grafana and both local
   OTLP endpoints bind to loopback. Start only the services you need.

## VK Cloud production

Verify [VK networking](https://cloud.vk.com/docs/en/kubernetes/k8s/concepts/network),
[PROXY protocol](https://cloud.vk.com/docs/en/kubernetes/k8s/instructions/addons/advanced-installation/install-advanced-ingress),
[Cinder storage](https://cloud.vk.com/docs/en/kubernetes/k8s/concepts/storage) and
[private S3](https://cloud.vk.com/docs/en/storage/s3/concepts/about) for the operator's region.
Before rollout:

- Supply a Kubernetes 1.34–1.36 context, Calico, four dedicated 4 vCPU/8 GiB
  workers in the selected zone, a retained Cinder StorageClass, one reserved public
  IPv4 address, and real HTTPS Geo. Confirm API server, worker, pod, load-balancer
  source and each external provider's CIDRs. Kubelet scrapes verify TLS in prod.
- Confirm VM/disk quotas with the provider. Four workers plus up to three
  2 vCPU/4 GiB control planes fit 22 vCPU/44 GiB. With seven 24 GiB roots,
  three 24 GiB PostgreSQL PVCs, three 24 GiB Kafka PVCs and one 20 GiB Prometheus
  PVC: 14 of 16 disks, 332 GiB (~357 GB) of 540 GB. Check real allocations and
  one-worker-loss packing; the single-zone setup does not tolerate zone loss.
- Reserve separate private S3 buckets and IAM credentials. From 350 GB:
  media 230 GB, PostgreSQL backup/WAL 40 GB, Loki 35 GB, Tempo 20 GB, reserve 25 GB.
  These are budgets, not provider-enforced quotas. Configure matching lifecycle
  safeguards, provider usage alerts, and monitor backup and restore.
- Build the nine immutable images in an authorized registry pipeline:
  `bash scripts/build-images.sh --registry registry.example.org/student-discounts --publish --output images.yaml`.
  Merge `images.yaml` into an operator-owned copy of
  [`deploy/vk-cloud.example.yaml`](deploy/vk-cloud.example.yaml). Replace all example
  values. Set `production.providerCapacityVerified=true` only after quota, IP
  reservation, storage and credential checks. Do not put credentials in the values.
- Create the `sd-prod` and `sd-observability` namespaces and their Secrets beforehand.
  Restrict Grafana access via Kubernetes RBAC and loopback port-forward. Only
  `web-public` uses a LoadBalancer; verify trusted client IPs and TLS before public DNS.

| Namespace | Secret reference | Keys |
|---|---|---|
| `sd-prod` | `production.jwtSecret` | `private.pem`, `public.pem` |
| `sd-prod` | `production.tlsSecret` | `tls.crt`, `tls.key` |
| `sd-prod` | `production.mediaTokenSecret` | `media-token` |
| `sd-prod` | `production.antifraudSecret` | `antifraud-token-secret`, `antifraud-ip-hash-salt`, `antifraud-valkey-password` (each at least 32 random bytes) |
| `sd-prod` | `production.media.secretName` | `access-key-id`, `secret-access-key` |
| `sd-prod` | `production.registrySecret` (for private pull) | `.dockerconfigjson` |
| `sd-prod` | `data.databaseSecrets.<service>` | `username` = service name, `password`; type `kubernetes.io/basic-auth` |
| `sd-prod` | `data.valkeySecret` | `password` |
| `sd-prod` | `data.backup.credentialsSecret` | `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY`, `REGION` |
| `sd-observability` | `grafana.adminSecret` | `admin-user`, `admin-password` |
| `sd-observability` | `loki.s3.secretName`, `tempo.s3.secretName` | `access-key-id`, `secret-access-key` |
| `sd-observability` | `alertmanager.webhookSecret` | `webhook-url` (HTTPS) |

```bash
bash scripts/deploy-vk-cloud.sh --context \"$SD_VK_CONTEXT\" --values \"$SD_VK_VALUES\"
# Only in an explicitly authorized cluster:
bash scripts/deploy-vk-cloud.sh --context \"$SD_VK_CONTEXT\" --values \"$SD_VK_VALUES\" --apply
```

The first command is read-only. The second installs the operators and private
dependencies, registers the Search schema, installs monitoring, waits for app
readiness and creates the public Web service. The production profile does not seed
demo data or install a Geo substitute. Organizations writes fail closed if no
provider URI is configured. Auth, Search, Kong and Web use two replicas; workflow
JVMs and the metrics/log/trace/UI/alert stores are initially singletons. The collector
has two replicas. PostgreSQL uses three instances with Barman WAL and daily
backups; Kafka uses three brokers with mTLS, ACLs and single-partition application topics.
Before accepting staging, verify backup restore, broker ACL denials, client-IP rate
limits across replicas, real HTTPS, and delivery to the isolated HTTPS alert receiver.
Configuration alone does not demonstrate SLO, RPO or RTO attainment.

## Web application firewall

The VK Cloud profile runs ModSecurity with OWASP CRS on `/api/` in blocking
mode (`wafMode: "On"`). Requests that the WAF blocks do not reach Kong.
Static assets, JWKS and health checks are not inspected. The WAF uses the
existing Nginx pods and does not provide upstream DDoS protection.

Run `bash scripts/check-profiles.sh --waf-only` for an offline profile render and
a Docker smoke test of SQL injection, XSS, and path traversal patterns in all
three WAF modes. On staging, exercise search, sign-in, submission and media
upload; watch the `web` pod logs and check latency, CPU and memory. Audit records
contain timestamps, transaction IDs and connection addresses, not request URLs,
headers, bodies or matched values. `kubectl logs -n sd-prod -l app=web -c web`
reads the container logs; keep access restricted.

CRS blocks the HTTP `Expect` header; use `-H 'Expect:'` for
multipart uploads from curl, which can add it automatically. Browser uploads
do not send it. Set `wafMode: DetectionOnly` to stop blocking while keeping
inspection, or `wafMode: "Off"` to bypass inspection. The Minikube profile
defaults to `"Off"`.

## Validate deployment profiles

With Docker, Helm, yq v4, jq, and Python 3 with PyYAML/jsonschema installed, run
`bash scripts/check-profiles.sh`. It renders all profiles without a cluster,
checks the pinned CRD schemas and dashboard links, and uses the pinned
component containers to validate configs, rules, and a synthetic local webhook
delivery and recovery. No provider credentials are needed.

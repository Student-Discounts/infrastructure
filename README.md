# First platform integration

This standalone repository deploys Auth, Submission, Moderation, Media, Catalog,
Search, Kong and the web app to one local Minikube profile. Each service has its
own PostgreSQL database. Kafka, Schema Registry and S3 run in the cluster. The
services use the real APIs and event flows; only Geo is a fixture. No Organizations
provider is configured, so writes that require it fail closed. This is not a
production deployment.

## Prerequisites

Place this repository beside `auth/`, `submission/`, `moderation/`, `catalog/`,
`search/`, `gateway/` and `web/`. Check out the integration changes on `integration/first`
in Submission, Catalog and Search, and use the `dev` checkouts of Auth, Gateway
and Web. If Moderation/Media sources are not checked out in `moderation/`, the
runner uses a temporary detached worktree of its existing `origin/dev` ref. To
use a different checkout, set `MODERATION_SOURCE` to its absolute path.

Install a Java 25 JDK and put it on `PATH` or set `JAVA_HOME`. Install Gradle and
Maven (the runner uses their binaries, not wrappers), Docker, Helm, kubectl,
Minikube, Python 3, Git, jq, OpenSSL and curl 7.76 or newer. Start Docker before
running the script and allocate at least 4 CPUs and 6 GiB for Minikube. Keep at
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

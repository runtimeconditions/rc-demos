# Sveltos demo

What this demo shows: on a fresh KinD cluster, [Project Sveltos](https://projectsveltos.io/main/)
fulfills the committed request-logger Profile
([`artifacts/request-logger-http.profile.yaml`](../artifacts/request-logger-http.profile.yaml)).
There is no custom controller. Sveltos is a stock, open-source add-on manager, and all
the Runtime Conditions work happens in one Lua policy that Sveltos runs.

A team posts two things to the cluster, unchanged:

- the app's Profile, as a `RuntimeConditionsProfile` object ("I need the Todos API with
  this response shape, and a Redis cache");
- a small release request, an `ApplicationRelease` ("run this image, for that
  Profile").

The API catalog is not part of the request. The platform names it, so a team cannot
point its release at a catalog of its own.

Sveltos reads both and checks the Profile against the platform's API catalog
([`catalog/apis/`](../catalog/apis/)). If every need is supported and the API matches,
it deploys Redis and the app, already wired with the right environment variables, and
records what it did as `RuntimeConditionsFulfillment` objects. The smoke test proves
it: `GET /demo` answers `"todosApi":"ok"` and `"cache":"ok"`.

Three more steps show the other outcomes:

- When the catalog publishes an incompatible Todos API (`completed` becomes a string),
  Sveltos refuses the release with a readable reason, deploys nothing new, and leaves
  the running app alone.
- When the Profile's Conditions have names, Sveltos writes a `RuntimeConditionsFulfillment`
  for each one, and removes them again when the release is deleted.
- When the Profile asks for something this platform cannot give (a memcached cache),
  Sveltos refuses it and says which Condition is not supported.

Everything runs locally in KinD with pinned versions. You do not need a cloud account
or any secrets.

## Why this matters

A Profile is written once, from the app's code. Any platform tool should be able to
fulfill it. This demo shows that a general add-on manager can do it with its own
building blocks (an event source, an event trigger and a Lua policy), without any
change to the app or the Profile. The platform team decides how each need is met (here:
Redis in the cluster and a Todos API from a catalog). The app team only declares what
the app needs.

## How it fits together

```mermaid
flowchart LR
  AR["ApplicationRelease<br/>demo/request-logger"]
  AG["sveltos-agent<br/>EventSource rc-application-release"]
  ER["EventReport"]
  ET["EventTrigger<br/>rc-application-release"]
  CP["ClusterProfile rc-demo-request-logger<br/>templateResourceRefs: release, profile,<br/>catalog, platform, redis<br/>policy: rc-resolver (Lua)"]
  AC["addon-controller<br/>runs the Lua"]
  P["RuntimeConditionsProfile<br/>request-logger-http"]
  C["ConfigMap platform-api-catalog"]
  S["ConfigMap rc-platform-settings"]
  OUT["Redis Deployment + Service<br/>app Deployment + Service<br/>RuntimeConditionsFulfillments<br/>ConfigMap request-logger-resolution"]

  AR -- watched by --> AG
  AG -- reports --> ER
  ER -- matched by --> ET
  ET -- creates --> CP
  CP -- deployed by --> AC
  AC -- reads --> AR
  AC -- reads --> P
  AC -- reads --> C
  AC -- reads --> S
  AC -- applies --> OUT
```

Step by step:

1. The `sveltos-agent` watches `ApplicationRelease` objects in the `demo` namespace,
   through the EventSource `rc-application-release`, and reports each one in an
   EventReport.
2. The EventTrigger `rc-application-release` creates one ClusterProfile per release. Its
   name is `rc-<namespace>-<release>`, so release `request-logger` gets
   `rc-demo-request-logger`.
3. That ClusterProfile names five objects the Lua may read (its `templateResourceRefs`):
   the release, the Profile it points to, the platform's API catalog ConfigMap, the
   platform settings ConfigMap, and the release's Redis Deployment (if it exists yet). It also
   names the Lua policy, the ConfigMap `rc-resolver`.
4. The Sveltos addon-controller runs the Lua and applies the objects it returns to the
   same cluster.

See the Sveltos docs on
[event-driven add-on deployment](https://projectsveltos.io/main/events/addon_event_deployment/),
[templates](https://projectsveltos.io/main/template/additional_template_info/) and
[Lua policies](https://projectsveltos.io/main/template/lua/).

## Prerequisites

- Docker
- [kind](https://kind.sigs.k8s.io/). The cluster uses a Kubernetes 1.35 node image,
  because the Profile CRD needs Kubernetes 1.33 or newer.
- kubectl 1.31 or newer, because the scripts use `kubectl wait --for=create`
- Helm 3.8 or newer, or Helm 4, because the Runtime Conditions CRD chart comes from an
  OCI registry
- curl, and `sha256sum` or `shasum`
- Only to run the Lua policy tests: Go. See [CI](#ci).

`00-check-prereqs.sh` checks that these tools are installed and that Docker answers,
and prints their versions. It does not compare the versions with the minimums above,
and it does not look for Go.

## Pinned versions

All versions are pinned in [`versions.env`](versions.env). Every script reads that
file, and any value there can be changed by setting the variable in your environment,
for example `KIND_CLUSTER_NAME=my-cluster`.

| Variable in `versions.env` | What it pins |
| --- | --- |
| `KIND_CLUSTER_NAME` | Name of the local KinD cluster |
| `KIND_NODE_IMAGE` | KinD node image (Kubernetes version) |
| `RC_CRD_CHART`, `RC_CRD_CHART_VERSION` | Helm chart with the `RuntimeConditionsProfile` and `RuntimeConditionsFulfillment` CRDs ([runtime-conditions-crd](https://github.com/runtimeconditions/runtime-conditions-crd)) |
| `SVELTOS_CHART_VERSION`, `SVELTOS_CHART_URL`, `SVELTOS_CHART_SHA256` | Sveltos Helm chart, downloaded and checked with sha256 before install. Change the version and the sha256 together. |
| `REDIS_IMAGE` | Redis image for the cache |
| `APP_IMAGE_REGISTRY`, `APP_IMAGE_TAG` | Registry path and tag of the `request-logger` and `todos-api` images |
| `CI_KIND_*`, `CI_KUBECTL_*`, `CI_HELM_*` (`VERSION`, `URL`, `SHA256`) | kind, kubectl and Helm that CI downloads, each checked with sha256 |

The manifests also hold an app image tag. Before a script applies a manifest,
`apply_manifest` in [`scripts/_lib.sh`](scripts/_lib.sh) gives every image under
`APP_IMAGE_REGISTRY` the tag `APP_IMAGE_TAG`. `00-check-prereqs.sh`, `load-images.sh`
and `apply_manifest` stop if that tag is `latest`.

## Quick start

From the repository root:

```sh
sveltos/scripts/00-check-prereqs.sh
sveltos/scripts/01-create-cluster.sh
sveltos/scripts/02-install-rc-crds.sh
sveltos/scripts/03-install-sveltos.sh
sveltos/scripts/04-install-platform.sh
sveltos/scripts/05-deploy-application.sh
sveltos/scripts/06-smoke-test.sh
```

Then the other paths:

```sh
sveltos/scripts/07-demo-breaking-change.sh
sveltos/scripts/08-demo-fulfillments.sh
sveltos/scripts/09-demo-unsupported.sh
```

To remove the cluster afterwards:

```sh
sveltos/scripts/down.sh
```

The published app images are built for amd64 only. On another CPU, read
[Running on arm64](#running-on-arm64) before step 04.

## What each step does

| Script | What it does |
| --- | --- |
| `00-check-prereqs.sh` | Checks that docker, kind, kubectl, helm, curl and a sha256 tool are installed and that Docker is running, and prints their versions. Checks the app image tag. |
| `01-create-cluster.sh` | Creates the KinD cluster `rc-sveltos` if it does not exist yet, and creates the `demo` and `sveltos-demo-system` namespaces. |
| `02-install-rc-crds.sh` | Installs the Runtime Conditions CRDs (`RuntimeConditionsProfile` and `RuntimeConditionsFulfillment`) from their Helm chart and waits until both are ready. |
| `03-install-sveltos.sh` | Downloads the Sveltos chart, checks its sha256, and installs it in `projectsveltos`. Waits until Sveltos has registered the cluster as the SveltosCluster `mgmt/mgmt` with the label `type=mgmt` (and adds the label if it is missing), and until the `sveltos-agent` Deployment is available. |
| `load-images.sh` | Optional locally, always run in CI. Builds the two app images from this checkout, pulls Redis, and imports all three into the kind node as one archive. See [Running on arm64](#running-on-arm64). |
| `04-install-platform.sh` | Installs the `ApplicationRelease` CRD, the API catalog ConfigMap, the platform settings ConfigMap, the Lua policy ConfigMap `rc-resolver`, the EventSource and EventTrigger, and the Todos API. |
| `05-deploy-application.sh` | Posts the Profile to the `demo` namespace unchanged, applies the release `request-logger`, and waits until Sveltos reports `Provisioned` and Redis and the app are ready. Checks the app's env vars and the `request-logger-resolution` ConfigMap. |
| `06-smoke-test.sh` | Calls the app through the Kubernetes API server's service proxy (no local port), waits until its readiness path answers, and checks that `GET /demo` reports `"todosApi":"ok"` and `"cache":"ok"`. |
| `07-demo-breaking-change.sh` | Swaps in a catalog where the Todos API changed in a breaking way, applies a second release, and waits until Sveltos refuses it with the contract error. Checks that nothing was deployed for it and that the running `request-logger` still works. Then it removes that release and puts the good catalog back. |
| `08-demo-fulfillments.sh` | Makes a copy of the Profile with named Conditions, applies a release for it, and checks that the `RuntimeConditionsFulfillment` objects appear. Then deletes the release and checks that everything it created is gone. |
| `09-demo-unsupported.sh` | Applies a Profile that asks for a memcached cache and a release for it, and waits until Sveltos refuses it. Then removes both and checks that Sveltos drops the ClusterProfile. |
| `show-status.sh` | Prints the state of the demo: the SveltosCluster, the ClusterProfiles and their results, and everything in `demo`. It changes nothing. |
| `down.sh` | Deletes the demo's kind cluster. Files in `sveltos/generated/` stay. |
| `kind-ci.sh` | Makes a new cluster `sveltos-ci`, runs every step above on it, saves diagnostics and deletes the cluster. CI uses it. |

You can run a script by itself when the steps before it are done, and running a script
a second time is safe. If 07, 08 or 09 fails, it first writes the state of its release
(the release, its ClusterProfile, ClusterSummary and EventReports) to
`sveltos/generated/diagnostics/`, and then removes what it posted.

## The release request

`ApplicationRelease` (group `sveltos.demoteam.io`, version `v1alpha1`, namespaced) is
the app team's request. Its CRD is
[`manifests/platform/applicationrelease-crd.yaml`](manifests/platform/applicationrelease-crd.yaml).

| Field | Required | Meaning |
| --- | --- | --- |
| `spec.image` | yes | The app image |
| `spec.imagePullPolicy` | no (default `IfNotPresent`) | Pull policy for the app |
| `spec.port` | yes | Port the app listens on |
| `spec.replicas` | no (default 1) | Number of app pods, 0 to 10 |
| `spec.readinessPath` | no (default `/ready`) | HTTP path for the readiness and liveness probes |
| `spec.environment` | yes | Environment name, for example `dev`. Written into each Fulfillment. |
| `spec.profileRef.name` | yes | The `RuntimeConditionsProfile` in the same namespace |

There is no catalog field. The EventTrigger always gives the policy the platform's
catalog, the ConfigMap `platform-api-catalog` in `sveltos-demo-system`.

The release requests are in [`manifests/requests/`](manifests/requests/). The
`ApplicationRelease` has no status. The result of each release is on its Sveltos
ClusterSummary and in the ConfigMap `<release>-resolution` (see
[Things to know](#things-to-know)).

## How the Lua policy works

The policy is [`lua/resolver.lua`](lua/resolver.lua). `04-install-platform.sh` puts it
in the ConfigMap `rc-resolver`. Sveltos runs it once for every release, and again when
one of the objects it reads changes.

**What it reads** (by the names the EventTrigger gives them):

| Name | Object | If missing |
| --- | --- | --- |
| `release` | the `ApplicationRelease` | Sveltos does not run the policy and reports `FailedNonRetriable` |
| `profile` | the `RuntimeConditionsProfile` named in `spec.profileRef.name` | refused with a clear message, retried |
| `catalog` | the ConfigMap `platform-api-catalog` in `sveltos-demo-system`, fixed in the EventTrigger | refused with a clear message, retried |
| `platform` | the ConfigMap `rc-platform-settings`: the Redis image, its pull policy, and the name of the EventTrigger | Sveltos does not run the policy and reports `FailedNonRetriable` |
| `redis` | the release's Redis Deployment `<release>-cache`, only its `status.availableReplicas` | normal on the first run |

**Order of checks.** Nothing is deployed if any check fails.

1. The inputs: the Profile and catalog exist, the release has every field, the
   settings have every key.
2. The whole Profile: right `apiVersion` and `kind`, every Condition has a kind, no
   two Conditions share a name, each configuration has a valid shape.
3. Support: every Condition is one this platform can fulfill. That is an HTTP API from
   the catalog, or one Redis cache (`key_value` with engine `redis`). The platform can
   give an API its `baseUrl`, and a cache its `url`, `hostname` and `port`.
4. The catalog: each API Condition is matched to a catalog API, and its contract is
   checked: version, operations and response fields. Every catalog API must have the
   annotation `platform.demoteam.io/base-url`; the policy never guesses a URL.

**What it deploys,** all in the release's namespace, in this order:

1. Redis Deployment and Service `<release>-cache` (only if the Profile asks for a cache)
2. App Deployment and Service `<release>`, with the image, pull policy, port, replicas
   and probe path from the release
3. A `RuntimeConditionsFulfillment` for each named Condition that is fulfilled
4. ConfigMap `<release>-resolution` with the message `Application release resolved` and
   a summary in `resolvedConditions.json`

For the committed Profile the app gets exactly these env vars:

| Env var | Value |
| --- | --- |
| `TODOS_API_URL` | the base URL of the Todos API from the catalog annotation `platform.demoteam.io/base-url` |
| `REDIS_HOST` | `<release>-cache.<namespace>.svc.cluster.local` |
| `REDIS_PORT` | `6379` |

The cache Condition offers two choices: one `REDIS_URL`, or `REDIS_HOST` with
`REDIS_PORT`. Inside the cluster the policy picks the host and port choice.

**Where the tests are.** [`policy/`](policy/) is a Go test module. It runs the Lua in
the same Lua sandbox and with the same modules that Sveltos uses, on the real Profile,
the real catalog files and the release files in this folder. Run it from the
repository root:

```sh
cd sveltos/policy && go test ./...
```

## Refusal messages

When the policy refuses a release, the message starts with one of these:

| Message starts with | When |
| --- | --- |
| `Application release resolution failed: ` | Something the release needs is missing: the Profile, the catalog, a release field, a platform setting, or the base-url annotation of a catalog API. |
| `Invalid Runtime Conditions Profile: ` | The Profile itself is wrong, for example a Condition without a kind, or two Conditions with the same name. All problems are listed. |
| `Unsupported Runtime Conditions: ` | The Profile asks for something this platform cannot give, for example `cache-1 (cache): no binding for cache type key_value engine memcached`. |
| `API contract validation failed:` | The catalog API does not match what the app expects. |

Conditions without a name get a made-up name in messages only, such as `api-1` or
`cache-1`.

Where to read them:

- `sveltos/scripts/show-status.sh` prints each ClusterSummary with its result and
  message.
- Or read the ClusterSummary yourself. Sveltos puts the message in its
  `failureMessage`. It starts with `failed to instantiate policy from Data` and the
  first line of the Lua file, and then the refusal text:

```sh
kubectl --context kind-rc-sveltos -n mgmt get clustersummaries.config.projectsveltos.io \
  -l projectsveltos.io/cluster-profile-name=rc-demo-request-logger-breaking \
  -o jsonpath='{.items[0].status.featureSummaries[?(@.featureID=="Resources")].failureMessage}'
```

## RuntimeConditionsFulfillment

A `RuntimeConditionsFulfillment` tells other tools (for example Backstage) which
resource meets which Condition. Runtime Conditions only allows a Fulfillment for a
Condition that has a `name` in the Profile, because a made-up name would not be
stable. (The CRD itself accepts any text in `spec.condition`; the policy keeps to the
rule.)

The generated Profile in `artifacts/` has no Condition names (the profilers do not set
them yet). So `05-deploy-application.sh` gets no Fulfillments. The
`request-logger-resolution` ConfigMap counts these Conditions instead
(`"unnamedConditions":2`).

`08-demo-fulfillments.sh` shows the named case. It makes a copy of the Profile in
`sveltos/generated/profiles/`, renames it to `request-logger-named`, and names the API
Condition `todos-api` and the cache Condition `cache`. The committed Profile is never
changed. Then it applies the release `request-logger-named` and checks:

- `request-logger-named-todos-api` appears as soon as the API contract check passes.
  Its resource is the catalog API, and its automation is `sveltos` with the
  EventTrigger's name.
- `request-logger-named-cache` appears only after the Redis Deployment has an available
  pod. Its resources are the Redis Deployment and Service. Sveltos runs the policy again
  when that Deployment becomes available, because the EventTrigger watches its
  `status.availableReplicas`.
- When the release is deleted, Sveltos removes the ClusterProfile and everything it
  deployed, both Fulfillments included.

Each Fulfillment is named `<release>-<condition>`. If that is not a valid Kubernetes
name, the policy cleans it up and adds a short hash.

## The breaking-change step

In [`catalog/apis/todos.openapi.breaking.yaml`](../catalog/apis/todos.openapi.breaking.yaml)
the Todos API is at version 2.0.0, and `completed` has become a string. The Profile
still expects `completed: boolean`, so the contract no longer matches.

`07-demo-breaking-change.sh` swaps that file into the catalog ConfigMap and applies a
second release, `request-logger-breaking`. Sveltos runs the policy, which refuses it.
The ClusterSummary shows `Failed` and a message like this:

```text
API contract validation failed:
condition:
  api: api-1
  operation: GET /todos/{id}

expected by workload:
  response.completed: boolean

published by catalog:
  response.completed: string

result:
  incompatible
```

No app is deployed for that release. The running `request-logger` keeps running and the
smoke test still passes. Its own ClusterSummary also fails while the breaking catalog is
in place, because Sveltos runs its policy again when the catalog changes. But Sveltos
does not remove objects it already deployed after an error. At the end, the script
removes the broken release and puts the good catalog back, even if a check failed, and
waits until `request-logger` is `Provisioned` again.

## The unsupported step

[`manifests/profiles/request-logger-unsupported.profile.yaml`](manifests/profiles/request-logger-unsupported.profile.yaml)
is the same Profile, but its cache Condition asks for memcached. This platform only
offers Redis. `09-demo-unsupported.sh` applies it with the release
`request-logger-unsupported`. Sveltos refuses it with a message that starts with
`Unsupported Runtime Conditions:` and names memcached. Nothing is deployed for it.

## Things to know

- **The release has no status.** Sveltos does not write to the objects it watches. The
  result of a release is on its ClusterSummary (`Provisioned` or `Failed`, and the
  refusal in `failureMessage`). After a success it is also in the ConfigMap
  `<release>-resolution`.
- **One cache per release.** The Redis Deployment is named after the release, so a
  Profile with two caches is refused as unsupported.
- **The cache Fulfillment follows Redis.** The policy writes the cache Fulfillment only
  while the Redis Deployment has an available pod. If Redis goes down, Sveltos runs the
  policy again and the cache Fulfillment is removed until Redis is back.
- **The platform picks the catalog.** A release cannot name another ConfigMap as its
  catalog, so a team cannot skip the contract check with a catalog it wrote itself.
- **A refused release leaves the running app alone.** After a deploy error, Sveltos
  keeps the objects it deployed before.
- **Changes are picked up by events.** Sveltos runs the policy again when the release
  or an object it reads changes (for example the catalog, or the Redis Deployment's
  available pods). See
  [Template resource refs](https://projectsveltos.io/main/template/additional_template_info/).
- **The cluster manages itself.** The ClusterProfile targets the management cluster
  (`mgmt/mgmt`), which Sveltos registers during install. See
  [management cluster classification](https://projectsveltos.io/main/features/mgmt_cluster_classification/).
- **Docker Hub rate limits are the known CI risk.** The Sveltos images come from Docker
  Hub. If CI hits a rate limit, a later version can pull those images once and load them
  into KinD.

## Running on arm64

The published app images are amd64 only. On another CPU, build them from this
checkout, import them into the cluster, and set `IMAGE_PULL_POLICY=IfNotPresent` for
every later step, so the node uses those copies and does not pull:

```sh
sveltos/scripts/01-create-cluster.sh
sveltos/scripts/load-images.sh
export IMAGE_PULL_POLICY=IfNotPresent
sveltos/scripts/02-install-rc-crds.sh
sveltos/scripts/03-install-sveltos.sh
sveltos/scripts/04-install-platform.sh
sveltos/scripts/05-deploy-application.sh
sveltos/scripts/06-smoke-test.sh
```

`load-images.sh` builds the images from [`apps/todos-api/`](../apps/todos-api/) and
[`apps/request-logger-http/`](../apps/request-logger-http/). It also pulls Redis once on
your machine, so the cluster does not pull it from Docker Hub.

## CI

[`.github/workflows/sveltos.yaml`](../.github/workflows/sveltos.yaml) starts when a pull
request or a push to `main` changes this folder, the workflow, one of the two apps,
`artifacts/` or `catalog/apis/`. You can also start it by hand. It uses no secrets,
so pull requests from forks get it too.

- `policy-tests` runs `go test ./...` in `sveltos/policy`, with the Go version from
  `sveltos/policy/go.mod`.
- `kind` downloads kind, kubectl and Helm from the `CI_*_URL` values in `versions.env`
  and stops if a file does not have its `CI_*_SHA256`. Then it runs
  `sveltos/scripts/kind-ci.sh`, which runs every step (00 to 09, and `load-images.sh`)
  on a new cluster `sveltos-ci`. On exit it saves diagnostics to
  `sveltos/generated/diagnostics/` and deletes the cluster. CI uploads that folder as
  `sveltos-demo-diagnostics`, also when a step failed.

You can run the same flow on your machine. It makes its own cluster `sveltos-ci` and deletes it again at the end:

```sh
sveltos/scripts/kind-ci.sh
```

## Cleanup

```sh
sveltos/scripts/down.sh
```

This deletes the KinD cluster `rc-sveltos` and everything in it.

## Troubleshooting

All commands below use the demo's kube context, `kind-rc-sveltos`.

Show everything at once (read-only):

```sh
sveltos/scripts/show-status.sh
```

See the releases and what they created:

```sh
kubectl --context kind-rc-sveltos -n demo get applicationreleases.sveltos.demoteam.io,deploy,svc,configmaps
kubectl --context kind-rc-sveltos -n demo get runtimeconditionsfulfillments.runtimeconditions.io
kubectl --context kind-rc-sveltos -n demo get configmap request-logger-resolution -o yaml
```

See the ClusterProfiles the EventTrigger made, and their results:

```sh
kubectl --context kind-rc-sveltos get clusterprofiles.config.projectsveltos.io --show-labels
kubectl --context kind-rc-sveltos -n mgmt get clustersummaries.config.projectsveltos.io -o yaml
```

Check that Sveltos sees the release:

```sh
kubectl --context kind-rc-sveltos get sveltosclusters.lib.projectsveltos.io -A --show-labels
kubectl --context kind-rc-sveltos get eventreports.lib.projectsveltos.io -A
```

Read the Sveltos logs (the addon-controller runs the Lua, the event-manager makes the
ClusterProfiles):

```sh
kubectl --context kind-rc-sveltos -n projectsveltos logs deploy/addon-controller --tail=100
kubectl --context kind-rc-sveltos -n projectsveltos logs deploy/event-manager --tail=100
```

Typical problems and what to look at:

- **No ClusterProfile appears for a release.** The EventTrigger selects the
  SveltosCluster `mgmt/mgmt` by the label `type=mgmt`. Check the label with the command
  above, and check that an EventReport lists the release.
- **The ClusterSummary shows `Failed`.** Read its `failureMessage`. It starts with
  `failed to instantiate policy from Data` and the first line of the Lua file, and then
  the refusal text (see [Refusal messages](#refusal-messages)).
- **Pods show `ImagePullBackOff` or `exec format error`.** Build and load the images.
  See [Running on arm64](#running-on-arm64).
- **CI failed.** Download the `sveltos-demo-diagnostics` artifact. It has the nodes and
  pods, events, the Sveltos objects and the demo objects as YAML, the logs of Sveltos
  and the demo apps, and, when 07, 08 or 09 failed, the state of that step's release
  before it was removed.

More help is in the
[Sveltos troubleshooting guide](https://projectsveltos.io/main/help_and_tutorials/troubleshooting/).

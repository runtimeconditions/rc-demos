package policy

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

const (
	resolutionPrefix  = "Application release resolution failed: "
	invalidPrefix     = "Invalid Runtime Conditions Profile: "
	unsupportedPrefix = "Unsupported Runtime Conditions: "
	contractPrefix    = "API contract validation failed:\n"

	releaseLabel       = "sveltos.demoteam.io/release"
	baseURLAnnotation  = "platform.demoteam.io/base-url"
	fulfillmentKind    = "RuntimeConditionsFulfillment"
	fulfillmentVersion = "runtimeconditions.io/v1alpha1"
	redisPort          = "6379"
)

// catalogAPI is the API entity of the good catalog, read from catalog/apis/.
type catalogAPI struct {
	name, namespace, baseURL string
}

func (a catalogAPI) reference() string { return a.namespace + "/" + a.name }

func todosAPI(t *testing.T) catalogAPI {
	t.Helper()
	for key, text := range catalogFiles(t, "good") {
		if !strings.HasSuffix(key, ".catalog-info.yaml") {
			continue
		}
		entity := decodeLikeAPIServer(t, []byte(text), key)
		if entity["kind"] != "API" {
			continue
		}
		metadata := mapAt(t, entity, "metadata")
		api := catalogAPI{name: metadata["name"].(string), namespace: "default"}
		if ns, ok := metadata["namespace"].(string); ok {
			api.namespace = ns
		}
		api.baseURL = stringAt(t, metadata, "annotations", baseURLAnnotation)
		return api
	}
	t.Fatalf("no API entity in catalog/apis/")
	return catalogAPI{}
}

func hashedName(head, release, condition string) string {
	sum := sha256.Sum256([]byte(release + "/" + condition))
	return head + "-" + hex.EncodeToString(sum[:])[:8]
}

var (
	dnsSubdomain = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$`)
	dnsLabel     = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
)

// checkCommon checks what every emitted object must have: the release
// namespace, the four labels, names Kubernetes accepts, selectors on the name
// label only.
func checkCommon(t *testing.T, docs []map[string]any, release string) {
	t.Helper()
	wantComponent := map[string]string{
		"Deployment/" + release + "-cache":     "cache",
		"Service/" + release + "-cache":        "cache",
		"Deployment/" + release:                "application",
		"Service/" + release:                   "application",
		"ConfigMap/" + release + "-resolution": "resolution",
	}
	for _, doc := range docs {
		kind := doc["kind"].(string)
		name := stringAt(t, doc, "metadata", "name")
		if got := stringAt(t, doc, "metadata", "namespace"); got != demoNamespace {
			t.Errorf("%s/%s is in namespace %q, want %q", kind, name, got, demoNamespace)
		}
		if len(name) > 253 || !dnsSubdomain.MatchString(name) {
			t.Errorf("%s name %q is not a valid Kubernetes name", kind, name)
		}
		if kind == "Service" && (len(name) > 63 || !dnsLabel.MatchString(name)) {
			t.Errorf("Service name %q is not a valid DNS label", name)
		}
		component, ok := wantComponent[kind+"/"+name]
		labelName := name
		if kind == fulfillmentKind {
			component, ok, labelName = "fulfillment", true, release
		}
		if kind == "ConfigMap" {
			labelName = release
		}
		if !ok {
			t.Errorf("unexpected object %s/%s", kind, name)
			continue
		}
		want := map[string]any{
			"app.kubernetes.io/name":       labelName,
			"app.kubernetes.io/component":  component,
			"app.kubernetes.io/managed-by": "sveltos",
			releaseLabel:                   release,
		}
		labels := mapAt(t, doc, "metadata", "labels")
		if !reflect.DeepEqual(labels, want) {
			t.Errorf("%s/%s labels = %v, want %v", kind, name, labels, want)
		}
		for key, value := range labels {
			if len(value.(string)) > 63 {
				t.Errorf("%s/%s label %s is longer than 63 characters", kind, name, key)
			}
		}
		switch kind {
		case "Deployment":
			selector := mapAt(t, doc, "spec", "selector", "matchLabels")
			if !reflect.DeepEqual(selector, map[string]any{"app.kubernetes.io/name": name}) {
				t.Errorf("Deployment %s selector = %v", name, selector)
			}
			if podLabels := mapAt(t, doc, "spec", "template", "metadata", "labels"); !reflect.DeepEqual(podLabels, want) {
				t.Errorf("Deployment %s pod labels = %v, want %v", name, podLabels, want)
			}
		case "Service":
			selector := mapAt(t, doc, "spec", "selector")
			if !reflect.DeepEqual(selector, map[string]any{"app.kubernetes.io/name": name}) {
				t.Errorf("Service %s selector = %v", name, selector)
			}
		}
	}
}

func onlyContainer(t *testing.T, deployment map[string]any) map[string]any {
	t.Helper()
	containers := listAt(t, deployment, "spec", "template", "spec", "containers")
	if len(containers) != 1 {
		t.Fatalf("want one container, got %d", len(containers))
	}
	return containers[0].(map[string]any)
}

func resolution(t *testing.T, docs []map[string]any, release string) (message, summary string) {
	t.Helper()
	cm := findDoc(t, docs, "ConfigMap", release+"-resolution")
	data := mapAt(t, cm, "data")
	return data["message"].(string), data["resolvedConditions.json"].(string)
}

// 1. The committed Profile, the good catalog, Redis not there yet.
func TestHappyPath(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	release := in["release"]
	spec := mapAt(t, release, "spec")
	res := mustResolve(t, in)

	want := []string{
		"Deployment/request-logger-cache",
		"Service/request-logger-cache",
		"Deployment/request-logger",
		"Service/request-logger",
		"ConfigMap/request-logger-resolution",
	}
	if got := kindAndName(t, res.docs); !reflect.DeepEqual(got, want) {
		t.Fatalf("emitted %v, want %v", got, want)
	}
	checkCommon(t, res.docs, "request-logger")

	// Redis: image and pull policy from the platform settings.
	redis := findDoc(t, res.docs, "Deployment", "request-logger-cache")
	redisContainer := onlyContainer(t, redis)
	if redisContainer["name"] != "redis" || redisContainer["image"] != testRedisImage || redisContainer["imagePullPolicy"] != testPullPolicy {
		t.Errorf("redis container = %v", redisContainer)
	}
	redisPorts := listAt(t, redisContainer, "ports")
	if fmt.Sprint(redisPorts) != "[map[containerPort:6379 name:redis]]" {
		t.Errorf("redis ports = %v", redisPorts)
	}
	if stringAt(t, redisContainer, "readinessProbe", "tcpSocket", "port") != "redis" {
		t.Errorf("redis readiness probe = %v", redisContainer["readinessProbe"])
	}
	redisService := findDoc(t, res.docs, "Service", "request-logger-cache")
	if fmt.Sprint(listAt(t, redisService, "spec", "ports")) != "[map[name:redis port:6379 targetPort:redis]]" {
		t.Errorf("redis Service ports = %v", listAt(t, redisService, "spec", "ports"))
	}

	// App: image, pull policy, port, replicas and readiness path from the release.
	app := findDoc(t, res.docs, "Deployment", "request-logger")
	container := onlyContainer(t, app)
	if container["name"] != "app" || container["image"] != spec["image"] || container["imagePullPolicy"] != spec["imagePullPolicy"] {
		t.Errorf("app container = %v", container)
	}
	port := float64(spec["port"].(int64))
	if numberAt(t, app, "spec", "replicas") != float64(spec["replicas"].(int64)) {
		t.Errorf("replicas = %v", mapAt(t, app, "spec")["replicas"])
	}
	appPort := listAt(t, container, "ports")[0].(map[string]any)
	if appPort["name"] != "http" || appPort["containerPort"] != port {
		t.Errorf("app port = %v", appPort)
	}
	for _, probe := range []string{"readinessProbe", "livenessProbe"} {
		if stringAt(t, container, probe, "httpGet", "path") != spec["readinessPath"] || stringAt(t, container, probe, "httpGet", "port") != "http" {
			t.Errorf("%s = %v", probe, container[probe])
		}
	}
	appService := findDoc(t, res.docs, "Service", "request-logger")
	servicePort := listAt(t, appService, "spec", "ports")[0].(map[string]any)
	if servicePort["name"] != "http" || servicePort["port"] != port || servicePort["targetPort"] != "http" {
		t.Errorf("app Service port = %v", servicePort)
	}

	// Env: exactly these, in this order.
	wantEnv := []any{
		map[string]any{"name": "TODOS_API_URL", "value": todosAPI(t).baseURL},
		map[string]any{"name": "REDIS_HOST", "value": "request-logger-cache." + demoNamespace + ".svc.cluster.local"},
		map[string]any{"name": "REDIS_PORT", "value": redisPort},
	}
	if env := listAt(t, container, "env"); !reflect.DeepEqual(env, wantEnv) {
		t.Errorf("env = %v, want %v", env, wantEnv)
	}

	message, summary := resolution(t, res.docs, "request-logger")
	if message != "Application release resolved" {
		t.Errorf("message = %q", message)
	}
	for _, text := range []string{`"unnamedConditions":2`, `"fulfillments":[]`, `"catalogApi":"todos-api"`, `"engine":"redis"`} {
		if !strings.Contains(summary, text) {
			t.Errorf("resolvedConditions.json does not contain %s: %s", text, summary)
		}
	}
	if docs := docsOfKind(res.docs, fulfillmentKind); len(docs) != 0 {
		t.Errorf("unnamed Conditions must not get a Fulfillment, got %d", len(docs))
	}
}

// 2. Redis is available, but the Conditions have no names: still no Fulfillment.
func TestUnnamedConditionsGetNoFulfillment(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	in["redis"] = redisStatus(1)
	res := mustResolve(t, in)
	if docs := docsOfKind(res.docs, fulfillmentKind); len(docs) != 0 {
		t.Errorf("got %d Fulfillments, want none", len(docs))
	}
	if _, summary := resolution(t, res.docs, "request-logger"); !strings.Contains(summary, `"fulfillments":[]`) {
		t.Errorf("resolvedConditions.json = %s", summary)
	}
}

// 3. The breaking catalog publishes completed as a string.
func TestBreakingCatalogIsRefused(t *testing.T) {
	in := defaultInputs(t, "request-logger-breaking.yaml", artifactProfile(t), "breaking")
	text := mustRefuse(t, in, contractPrefix,
		"condition:\n  api: api-1\n  operation: GET /todos/{id}",
		"response.completed: boolean",
		"response.completed: string",
		"result:\n  incompatible")
	want := contractPrefix +
		"condition:\n  api: api-1\n  operation: GET /todos/{id}\n\n" +
		"expected by workload:\n  response.completed: boolean\n\n" +
		"published by catalog:\n  response.completed: string\n\n" +
		"result:\n  incompatible"
	if text != want {
		t.Errorf("refusal =\n%s\nwant\n%s", text, want)
	}
}

func namedInputs(t *testing.T, names map[string]string) inputs {
	t.Helper()
	return defaultInputs(t, "request-logger-named.yaml", namedProfile(t, "request-logger-named", names), "good")
}

var stepNames = map[string]string{"api": "todos-api", "cache": "cache"}

func checkAPIFulfillment(t *testing.T, doc map[string]any, name, condition string) {
	t.Helper()
	api := todosAPI(t)
	if doc["apiVersion"] != fulfillmentVersion || stringAt(t, doc, "metadata", "name") != name {
		t.Errorf("Fulfillment = %v", doc)
	}
	spec := mapAt(t, doc, "spec")
	if _, set := spec["profileNamespace"]; set {
		t.Errorf("profileNamespace must not be written")
	}
	want := map[string]any{
		"profileName": "request-logger-named",
		"condition":   condition,
		"environment": stringAt(t, releaseObject(t, "request-logger-named.yaml"), "spec", "environment"),
		"resources": []any{map[string]any{
			"kind":         "api",
			"provider":     "kubernetes",
			"reference":    api.reference(),
			"componentRef": "api:" + api.reference(),
			"automation":   map[string]any{"tool": "sveltos", "reference": automationReference(t)},
		}},
	}
	if !reflect.DeepEqual(spec, want) {
		t.Errorf("Fulfillment spec =\n%v\nwant\n%v", spec, want)
	}
}

// 4 and 5. Named Conditions, Redis not there or not available: only the api Fulfillment.
func TestNamedWithoutAvailableRedis(t *testing.T) {
	for label, redis := range map[string]map[string]any{"no redis": nil, "0 available": redisStatus(0)} {
		t.Run(label, func(t *testing.T) {
			in := namedInputs(t, stepNames)
			in["redis"] = redis
			res := mustResolve(t, in)
			checkCommon(t, res.docs, "request-logger-named")
			rcfs := docsOfKind(res.docs, fulfillmentKind)
			if len(rcfs) != 1 {
				t.Fatalf("got %d Fulfillments, want 1", len(rcfs))
			}
			checkAPIFulfillment(t, rcfs[0], "request-logger-named-todos-api", "todos-api")
			_, summary := resolution(t, res.docs, "request-logger-named")
			for _, text := range []string{`"fulfillments":["request-logger-named-todos-api"]`, `"unnamedConditions":0`} {
				if !strings.Contains(summary, text) {
					t.Errorf("resolvedConditions.json does not contain %s: %s", text, summary)
				}
			}
		})
	}
}

// 6. Named Conditions and Redis available: both Fulfillments, api first.
func TestNamedWithAvailableRedis(t *testing.T) {
	in := namedInputs(t, stepNames)
	in["redis"] = redisStatus(1)
	res := mustResolve(t, in)
	checkCommon(t, res.docs, "request-logger-named")
	want := []string{
		"Deployment/request-logger-named-cache",
		"Service/request-logger-named-cache",
		"Deployment/request-logger-named",
		"Service/request-logger-named",
		fulfillmentKind + "/request-logger-named-todos-api",
		fulfillmentKind + "/request-logger-named-cache",
		"ConfigMap/request-logger-named-resolution",
	}
	if got := kindAndName(t, res.docs); !reflect.DeepEqual(got, want) {
		t.Fatalf("emitted %v, want %v", got, want)
	}
	checkAPIFulfillment(t, findDoc(t, res.docs, fulfillmentKind, "request-logger-named-todos-api"), "request-logger-named-todos-api", "todos-api")

	cache := mapAt(t, findDoc(t, res.docs, fulfillmentKind, "request-logger-named-cache"), "spec")
	if cache["condition"] != "cache" || cache["profileName"] != "request-logger-named" {
		t.Errorf("cache Fulfillment spec = %v", cache)
	}
	reference := demoNamespace + "/request-logger-named-cache"
	automation := map[string]any{"tool": "sveltos", "reference": automationReference(t)}
	wantResources := []any{
		map[string]any{"kind": "Deployment", "provider": "kubernetes", "reference": reference, "automation": automation},
		map[string]any{"kind": "Service", "provider": "kubernetes", "reference": reference, "automation": automation},
	}
	if !reflect.DeepEqual(cache["resources"], wantResources) {
		t.Errorf("cache resources = %v, want %v", cache["resources"], wantResources)
	}
	_, summary := resolution(t, res.docs, "request-logger-named")
	if !strings.Contains(summary, `"fulfillments":["request-logger-named-todos-api","request-logger-named-cache"]`) {
		t.Errorf("resolvedConditions.json = %s", summary)
	}
}

// 7. A memcached cache has no binding on this platform.
func TestUnsupportedProfileIsRefused(t *testing.T) {
	profile := profileObject(t, "sveltos/manifests/profiles/request-logger-unsupported.profile.yaml")
	in := defaultInputs(t, "request-logger-unsupported.yaml", profile, "good")
	mustRefuse(t, in, unsupportedPrefix, "memcached", "cache-1 (cache): no binding for cache type key_value engine memcached")
}

// 8. A missing Profile or catalog gives a clear message (Sveltos retries it).
func TestMissingProfileOrCatalog(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	in["profile"] = nil
	mustRefuse(t, in, resolutionPrefix, "RuntimeConditionsProfile demo/request-logger-http not found")

	in = defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	in["catalog"] = nil
	mustRefuse(t, in, resolutionPrefix, "the platform API catalog ConfigMap is missing")
}

// A catalog API without the base-url annotation is refused. The Lua never
// guesses the URL of an API.
func TestCatalogAPIWithoutBaseURL(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	data := mapAt(t, in["catalog"], "data")
	removed := false
	for key, value := range data {
		if !strings.HasSuffix(key, ".catalog-info.yaml") {
			continue
		}
		var lines []string
		for _, line := range strings.Split(value.(string), "\n") {
			if strings.Contains(line, baseURLAnnotation+":") {
				removed = true
				continue
			}
			lines = append(lines, line)
		}
		data[key] = strings.Join(lines, "\n")
	}
	if !removed {
		t.Fatalf("the catalog has no %s annotation to remove", baseURLAnnotation)
	}
	mustRefuse(t, in, resolutionPrefix, "catalog API "+todosAPI(t).name+" in ConfigMap "+
		platformNamespace+"/"+catalogName+" has no "+baseURLAnnotation+" annotation")
}

// 9. Every platform setting is needed.
func TestMissingSettings(t *testing.T) {
	for _, key := range []string{"redisImage", "imagePullPolicy", "automationReference"} {
		t.Run(key, func(t *testing.T) {
			in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
			delete(mapAt(t, in["platform"], "data"), key)
			text := mustRefuse(t, in, resolutionPrefix)
			if text != resolutionPrefix+"platform settings have no "+key {
				t.Errorf("refusal = %q", text)
			}
		})
	}
}

// 10. A release without a required field is refused, not guessed.
func TestMissingReleaseField(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	delete(mapAt(t, in["release"], "spec"), "port")
	if text := mustRefuse(t, in, resolutionPrefix); text != resolutionPrefix+"spec.port is required" {
		t.Errorf("refusal = %q", text)
	}

	in = defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	delete(mapAt(t, in["release"], "spec", "profileRef"), "name")
	mustRefuse(t, in, resolutionPrefix, "spec.profileRef.name is required")
}

// 11. A broken Profile: every problem is reported.
func TestInvalidProfile(t *testing.T) {
	t.Run("wrong kind and a condition without kind", func(t *testing.T) {
		profile := artifactProfile(t)
		profile["kind"] = "Profile"
		delete(listAt(t, profile, "conditions")[1].(map[string]any), "kind")
		in := defaultInputs(t, "request-logger.yaml", profile, "good")
		text := mustRefuse(t, in, invalidPrefix)
		want := invalidPrefix + "expected runtimeconditions.io/v1alpha1 RuntimeConditionsProfile, got runtimeconditions.io/v1alpha1 Profile\n" +
			"conditions[1] must have a kind"
		if text != want {
			t.Errorf("refusal =\n%s\nwant\n%s", text, want)
		}
	})
	t.Run("duplicate condition name", func(t *testing.T) {
		in := namedInputs(t, map[string]string{"api": "same", "cache": "same"})
		mustRefuse(t, in, invalidPrefix, "conditions[1]: duplicate condition name same")
	})
	t.Run("bad configuration shape", func(t *testing.T) {
		profile := artifactProfile(t)
		env := listAt(t, profile, "conditions")[0].(map[string]any)["configuration"].(map[string]any)["env"].([]any)
		delete(env[0].(map[string]any), "property")
		in := defaultInputs(t, "request-logger.yaml", profile, "good")
		mustRefuse(t, in, invalidPrefix, "conditions[0].configuration.env[0] must have name and property")
	})
	t.Run("two Conditions with one Fulfillment name", func(t *testing.T) {
		hashed := hashedName("request-logger-named-q", "request-logger-named", "Q")
		literal := strings.TrimPrefix(hashed, "request-logger-named-")
		in := namedInputs(t, map[string]string{"api": "Q", "cache": literal})
		mustRefuse(t, in, invalidPrefix, "two Conditions would get the RuntimeConditionsFulfillment name "+hashed+"; rename one of them")
	})
}

// 12. One cache per release.
func TestTwoCachesAreRefused(t *testing.T) {
	profile := artifactProfile(t)
	conditions := listAt(t, profile, "conditions")
	second := profileObject(t, artifactProfileFile)
	profile["conditions"] = append(conditions, listAt(t, second, "conditions")[1])
	in := defaultInputs(t, "request-logger.yaml", profile, "good")
	mustRefuse(t, in, unsupportedPrefix, "one cache per application release; the Profile asks for 2")
}

// 13. Without operations, the version rule is the contract.
func TestVersionRuleWithoutOperations(t *testing.T) {
	versioned := func(rule string) inputs {
		profile := artifactProfile(t)
		api := listAt(t, profile, "conditions")[0].(map[string]any)
		iface := api["interface"].(map[string]any)
		delete(iface, "operations")
		iface["spec"].(map[string]any)["version"] = rule
		return defaultInputs(t, "request-logger.yaml", profile, "good")
	}
	mustResolve(t, versioned("^1.0.0"))
	text := mustRefuse(t, versioned("2.0.0"), contractPrefix)
	want := contractPrefix + "condition:\n  api: api-1\n\n" +
		"expected by workload:\n  version: 2.0.0\n\n" +
		"published by catalog:\n  version: 1.0.0\n\n" +
		"result:\n  incompatible"
	if text != want {
		t.Errorf("refusal =\n%s\nwant\n%s", text, want)
	}
	mustRefuse(t, versioned("latest"), unsupportedPrefix, "api-1 (api): version requirement latest is not a rule this platform understands")
}

// 14. Fulfillment names: kept when valid, otherwise cleaned and hashed.
func TestFulfillmentNames(t *testing.T) {
	in := namedInputs(t, map[string]string{"api": "Todos.API", "cache": "cache"})
	res := mustResolve(t, in)
	want := hashedName("request-logger-named-todos-api", "request-logger-named", "Todos.API")
	checkAPIFulfillment(t, findDoc(t, res.docs, fulfillmentKind, want), want, "Todos.API")

	res = mustResolve(t, namedInputs(t, stepNames))
	findDoc(t, res.docs, fulfillmentKind, "request-logger-named-todos-api")
}

// Release names must leave room for the Service <release>-cache.
func TestLongReleaseNameIsRefused(t *testing.T) {
	in := defaultInputs(t, "request-logger.yaml", artifactProfile(t), "good")
	mapAt(t, in["release"], "metadata")["name"] = strings.Repeat("a", 60)
	mustRefuse(t, in, resolutionPrefix, "metadata.name must be at most 57 characters")
}

// 15. The same inputs give the same bytes, so Sveltos sees no change.
func TestOutputIsStable(t *testing.T) {
	in := namedInputs(t, stepNames)
	in["redis"] = redisStatus(1)
	first := mustResolve(t, in)
	for i := 0; i < 5; i++ {
		in := namedInputs(t, stepNames)
		in["redis"] = redisStatus(1)
		if again := mustResolve(t, in); again.raw != first.raw {
			t.Fatalf("run %d gave different output:\n%s\nvs\n%s", i+2, again.raw, first.raw)
		}
	}
}

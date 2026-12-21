package policy

import (
	"reflect"
	"regexp"
	"strings"
	"testing"
)

const eventTriggerFile = "sveltos/manifests/platform/eventtrigger.yaml"

// The EventTrigger and the Lua must agree on the inputs: the identifiers the
// Lua reads, which of them may be missing, and what the redis ref passes in.
func TestEventTriggerMatchesTheLua(t *testing.T) {
	trigger := readObject(t, eventTriggerFile)
	if trigger["kind"] != "EventTrigger" {
		t.Fatalf("%s is a %v, want EventTrigger", eventTriggerFile, trigger["kind"])
	}
	name := stringAt(t, trigger, "metadata", "name")
	if name != "rc-application-release" {
		t.Errorf("EventTrigger name = %q", name)
	}
	if automationReference(t) != "EventTrigger/"+name {
		t.Errorf("automationReference = %q", automationReference(t))
	}
	if got := stringAt(t, trigger, "spec", "profileNameFormat"); got != "rc-{{ .MatchingResource.Namespace }}-{{ .MatchingResource.Name }}" {
		t.Errorf("profileNameFormat = %q", got)
	}

	var identifiers, optional []string
	var redis map[string]any
	for _, raw := range listAt(t, trigger, "spec", "templateResourceRefs") {
		ref := raw.(map[string]any)
		id, _ := ref["identifier"].(string)
		identifiers = append(identifiers, id)
		if ref["optional"] == true {
			optional = append(optional, id)
		}
		if id == "redis" {
			redis = ref
		}
	}
	if want := []string{"release", "profile", "catalog", "platform", "redis"}; !reflect.DeepEqual(identifiers, want) {
		t.Errorf("identifiers = %v, want %v", identifiers, want)
	}
	if want := []string{"profile", "catalog", "redis"}; !reflect.DeepEqual(optional, want) {
		t.Errorf("optional refs = %v, want %v", optional, want)
	}
	if redis == nil {
		t.Fatalf("no redis ref")
	}
	// The platform fixes the catalog; a release cannot choose it.
	for _, raw := range listAt(t, trigger, "spec", "templateResourceRefs") {
		ref := raw.(map[string]any)
		if ref["identifier"] != "catalog" {
			continue
		}
		if got := stringAt(t, ref, "resource", "name"); got != catalogName {
			t.Errorf("catalog ref name = %q, want %q", got, catalogName)
		}
		if got := stringAt(t, ref, "resource", "namespace"); got != platformNamespace {
			t.Errorf("catalog ref namespace = %q, want %q", got, platformNamespace)
		}
	}
	if got := listAt(t, redis, "watchFields"); !reflect.DeepEqual(got, []any{"status.availableReplicas"}) {
		t.Errorf("redis watchFields = %v", got)
	}
	if !strings.HasSuffix(stringAt(t, redis, "resource", "name"), "-cache") {
		t.Errorf("redis ref name = %q, want a name ending in -cache", stringAt(t, redis, "resource", "name"))
	}

	policies := listAt(t, trigger, "spec", "policyRefs")
	want := []any{map[string]any{"kind": "ConfigMap", "name": "rc-resolver", "namespace": platformNamespace}}
	if !reflect.DeepEqual(policies, want) {
		t.Errorf("policyRefs = %v, want %v", policies, want)
	}

	script := luaScript(t)
	for _, id := range identifiers {
		call := regexp.MustCompile(`getResource\(resources, "` + regexp.QuoteMeta(id) + `"\)`)
		if !call.MatchString(script) {
			t.Errorf("resolver.lua does not read the %q input", id)
		}
	}
}

// Sveltos prints the first 100 characters of the script in every error, so
// the first line must say what the script is.
func TestFirstLineIsReadable(t *testing.T) {
	first, _, _ := strings.Cut(luaScript(t), "\n")
	if !strings.HasPrefix(first, "-- ") || len(first) > 110 {
		t.Errorf("first line of resolver.lua = %q", first)
	}
}

// The scripts keep some names as constants in _lib.sh. They must match the
// EventTrigger and the Sveltos chart values.
func TestScriptNamesMatchManifests(t *testing.T) {
	lib := string(readRepoFile(t, "sveltos/scripts/_lib.sh"))
	constant := func(name string) string {
		t.Helper()
		match := regexp.MustCompile(`(?m)^` + name + `=(\S+)$`).FindStringSubmatch(lib)
		if match == nil {
			t.Fatalf("_lib.sh does not set %s", name)
		}
		return match[1]
	}

	trigger := readObject(t, eventTriggerFile)
	refs := map[string]map[string]any{}
	for _, raw := range listAt(t, trigger, "spec", "templateResourceRefs") {
		ref := raw.(map[string]any)
		refs[ref["identifier"].(string)] = ref
	}
	for id, want := range map[string]string{
		"catalog":  constant("CATALOG_CONFIGMAP"),
		"platform": constant("SETTINGS_CONFIGMAP"),
	} {
		if got := stringAt(t, refs[id], "resource", "name"); got != want {
			t.Errorf("%s ref name = %q, but _lib.sh says %q", id, got, want)
		}
		if got := stringAt(t, refs[id], "resource", "namespace"); got != constant("PLATFORM_NAMESPACE") {
			t.Errorf("%s ref namespace = %q, but _lib.sh says %q", id, got, constant("PLATFORM_NAMESPACE"))
		}
	}
	if got := stringAt(t, listAt(t, trigger, "spec", "policyRefs")[0].(map[string]any), "name"); got != constant("RESOLVER_CONFIGMAP") {
		t.Errorf("policyRef name = %q, but _lib.sh says %q", got, constant("RESOLVER_CONFIGMAP"))
	}

	key, value := constant("MGMT_CLUSTER_LABEL_KEY"), constant("MGMT_CLUSTER_LABEL_VALUE")
	selector := mapAt(t, trigger, "spec", "sourceClusterSelector", "matchLabels")
	if selector[key] != value || len(selector) != 1 {
		t.Errorf("sourceClusterSelector.matchLabels = %v, want only %s: %s", selector, key, value)
	}
	values := string(readRepoFile(t, "sveltos/manifests/sveltos/values.yaml"))
	if !strings.Contains(values, "- --labels="+key+"="+value+"\n") {
		t.Errorf("values.yaml does not register the cluster with --labels=%s=%s", key, value)
	}
}

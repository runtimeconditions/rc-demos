// Package policy tests the Sveltos Lua policy in sveltos/lua/resolver.lua.
//
// The tests run the Lua the way the Sveltos addon-controller does: in the
// libsveltos sandbox, with the libsveltos modules (json, sprig, ...) and the
// getResource helper, with every input converted by libsveltos MapToTable.
// The inputs are the files the demo applies: the Profile in artifacts/, the
// catalog in catalog/apis/ and the release requests in sveltos/manifests/.
package policy

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	sveltoslua "github.com/projectsveltos/libsveltos/lib/lua"
	lua "github.com/yuin/gopher-lua"
	"sigs.k8s.io/yaml"
)

const (
	demoNamespace       = "demo"
	platformNamespace   = "sveltos-demo-system"
	catalogName         = "platform-api-catalog"
	settingsName        = "rc-platform-settings"
	testRedisImage      = "registry.example/test-redis:1.2.3"
	testPullPolicy      = "IfNotPresent"
	breakingSuffix      = ".breaking.yaml"
	documentSeparator   = "\n---\n"
	artifactProfileFile = "artifacts/request-logger-http.profile.yaml"
)

// repoPath returns the absolute path of a file given relative to the repo root.
// Tests run in sveltos/policy, so the root is two levels up.
func repoPath(t *testing.T, rel string) string {
	t.Helper()
	root, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatalf("cannot find the repo root: %v", err)
	}
	return filepath.Join(root, filepath.FromSlash(rel))
}

func readRepoFile(t *testing.T, rel string) []byte {
	t.Helper()
	path := repoPath(t, rel)
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("cannot read %s (it should be in the repo): %v", path, err)
	}
	return raw
}

// decodeLikeAPIServer turns YAML into the map an Unstructured object holds:
// whole numbers become int64, other numbers float64.
func decodeLikeAPIServer(t *testing.T, raw []byte, what string) map[string]any {
	t.Helper()
	data, err := yaml.YAMLToJSON(raw)
	if err != nil {
		t.Fatalf("%s is not valid YAML: %v", what, err)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var value any
	if err := decoder.Decode(&value); err != nil {
		t.Fatalf("cannot decode %s: %v", what, err)
	}
	object, ok := fixNumbers(value).(map[string]any)
	if !ok {
		t.Fatalf("%s is not a YAML mapping", what)
	}
	return object
}

func fixNumbers(value any) any {
	switch v := value.(type) {
	case map[string]any:
		for key, item := range v {
			v[key] = fixNumbers(item)
		}
		return v
	case []any:
		for i, item := range v {
			v[i] = fixNumbers(item)
		}
		return v
	case json.Number:
		if n, err := v.Int64(); err == nil {
			return n
		}
		f, _ := v.Float64()
		return f
	}
	return value
}

func readObject(t *testing.T, rel string) map[string]any {
	t.Helper()
	return decodeLikeAPIServer(t, readRepoFile(t, rel), rel)
}

// releaseObject reads a release request from sveltos/manifests/requests/.
func releaseObject(t *testing.T, file string) map[string]any {
	t.Helper()
	return readObject(t, "sveltos/manifests/requests/"+file)
}

// profileObject reads a Profile file as it is stored once applied in demo.
func profileObject(t *testing.T, rel string) map[string]any {
	t.Helper()
	profile := readObject(t, rel)
	mapAt(t, profile, "metadata")["namespace"] = demoNamespace
	return profile
}

func artifactProfile(t *testing.T) map[string]any {
	t.Helper()
	return profileObject(t, artifactProfileFile)
}

// namedProfile is the artifact Profile renamed, with names given to its
// Conditions, picked by kind (kind -> name).
func namedProfile(t *testing.T, name string, names map[string]string) map[string]any {
	t.Helper()
	profile := artifactProfile(t)
	mapAt(t, profile, "metadata")["name"] = name
	found := map[string]int{}
	for _, raw := range listAt(t, profile, "conditions") {
		condition := raw.(map[string]any)
		kind, _ := condition["kind"].(string)
		if newName, ok := names[kind]; ok {
			condition["name"] = newName
			found[kind]++
		}
	}
	for kind := range names {
		if found[kind] != 1 {
			t.Fatalf("the artifact Profile has %d Conditions of kind %s, want 1", found[kind], kind)
		}
	}
	return profile
}

// catalogFiles lists the catalog files the way apply_catalog does: key = file
// base name; for "breaking", X.breaking.yaml is stored under the key X.yaml.
func catalogFiles(t *testing.T, variant string) map[string]string {
	t.Helper()
	paths, err := filepath.Glob(repoPath(t, "catalog/apis/*.yaml"))
	if err != nil || len(paths) == 0 {
		t.Fatalf("no catalog files in %s", repoPath(t, "catalog/apis"))
	}
	data := map[string]string{}
	for _, path := range paths {
		base := filepath.Base(path)
		if !strings.HasSuffix(base, breakingSuffix) {
			if _, set := data[base]; !set {
				data[base] = string(readRepoFile(t, "catalog/apis/"+base))
			}
			continue
		}
		if variant == "breaking" {
			data[strings.TrimSuffix(base, breakingSuffix)+".yaml"] = string(readRepoFile(t, "catalog/apis/"+base))
		}
	}
	return data
}

func catalogConfigMap(t *testing.T, variant string) map[string]any {
	t.Helper()
	data := map[string]any{}
	for key, value := range catalogFiles(t, variant) {
		data[key] = value
	}
	return configMap(catalogName, platformNamespace, data)
}

// automationReference is the EventTrigger reference that 04 puts into the
// platform settings: EventTrigger/<metadata.name of eventtrigger.yaml>.
func automationReference(t *testing.T) string {
	t.Helper()
	trigger := readObject(t, eventTriggerFile)
	name, _ := mapAt(t, trigger, "metadata")["name"].(string)
	if name == "" {
		t.Fatalf("%s has no metadata.name", eventTriggerFile)
	}
	return "EventTrigger/" + name
}

func platformSettings(t *testing.T) map[string]any {
	t.Helper()
	return configMap(settingsName, platformNamespace, map[string]any{
		"redisImage":          testRedisImage,
		"imagePullPolicy":     testPullPolicy,
		"automationReference": automationReference(t),
	})
}

func configMap(name, namespace string, data map[string]any) map[string]any {
	return map[string]any{
		"apiVersion": "v1",
		"kind":       "ConfigMap",
		"metadata":   map[string]any{"name": name, "namespace": namespace},
		"data":       data,
	}
}

// redisStatus is what Sveltos passes for the redis ref: only the watched field.
func redisStatus(available int64) map[string]any {
	return map[string]any{"status": map[string]any{"availableReplicas": available}}
}

// inputs is one set of templateResourceRefs, keyed by identifier.
type inputs map[string]map[string]any

func defaultInputs(t *testing.T, releaseFile string, profile map[string]any, variant string) inputs {
	t.Helper()
	return inputs{
		"release":  releaseObject(t, releaseFile),
		"profile":  profile,
		"catalog":  catalogConfigMap(t, variant),
		"platform": platformSettings(t),
	}
}

// result is what one run of the Lua gives back.
type result struct {
	raw     string           // the "resources" string
	docs    []map[string]any // its documents, decoded
	refusal string           // the error text, when the Lua refused
	err     error
}

func luaScript(t *testing.T) string {
	t.Helper()
	return string(readRepoFile(t, "sveltos/lua/resolver.lua"))
}

// run evaluates the Lua the way the addon-controller does it.
func run(t *testing.T, in inputs) result {
	t.Helper()
	l := sveltoslua.NewSandboxedState(lua.Options{})
	defer l.Close()
	sveltoslua.LoadModulesAndRegisterMethods(l)

	if err := l.DoString(luaScript(t)); err != nil {
		t.Fatalf("the Lua does not load: %v", err)
	}
	arg := l.NewTable()
	for identifier, object := range in {
		if object != nil {
			arg.RawSetString(identifier, sveltoslua.MapToTable(object))
		}
	}
	l.SetGlobal("resources", arg)

	err := l.CallByParam(lua.P{Fn: l.GetGlobal("evaluate"), NRet: 1, Protect: true}, arg)
	if err != nil {
		var apiErr *lua.ApiError
		if errors.As(err, &apiErr) && apiErr.Object != nil {
			return result{refusal: apiErr.Object.String(), err: err}
		}
		return result{refusal: err.Error(), err: err}
	}

	table, ok := l.Get(-1).(*lua.LTable)
	if !ok {
		t.Fatalf("evaluate did not return a table")
	}
	encoded, err := json.Marshal(sveltoslua.ToGoValue(table))
	if err != nil {
		t.Fatalf("cannot marshal the result: %v", err)
	}
	var out struct {
		Resources string `json:"resources"`
	}
	if err := json.Unmarshal(encoded, &out); err != nil {
		t.Fatalf("cannot read the result: %v", err)
	}
	res := result{raw: out.Resources}
	for _, part := range strings.Split(out.Resources, documentSeparator) {
		var doc map[string]any
		if err := json.Unmarshal([]byte(part), &doc); err != nil {
			t.Fatalf("an emitted document is not JSON: %v\n%s", err, part)
		}
		res.docs = append(res.docs, doc)
	}
	return res
}

// mustResolve runs the Lua and fails the test on a refusal.
func mustResolve(t *testing.T, in inputs) result {
	t.Helper()
	res := run(t, in)
	if res.err != nil {
		t.Fatalf("the Lua refused: %s", res.refusal)
	}
	return res
}

// mustRefuse runs the Lua and checks the start of the refusal text.
func mustRefuse(t *testing.T, in inputs, prefix string, contains ...string) string {
	t.Helper()
	res := run(t, in)
	if res.err == nil {
		t.Fatalf("the Lua did not refuse; it returned:\n%s", res.raw)
	}
	if res.raw != "" || res.docs != nil {
		t.Fatalf("a refusal must return nothing, got:\n%s", res.raw)
	}
	if !strings.HasPrefix(res.refusal, prefix) {
		t.Fatalf("refusal does not start with %q:\n%s", prefix, res.refusal)
	}
	for _, text := range contains {
		if !strings.Contains(res.refusal, text) {
			t.Errorf("refusal does not contain %q:\n%s", text, res.refusal)
		}
	}
	return res.refusal
}

// Small accessors that fail the test instead of panicking.

func mapAt(t *testing.T, object map[string]any, keys ...string) map[string]any {
	t.Helper()
	current := object
	for _, key := range keys {
		next, ok := current[key].(map[string]any)
		if !ok {
			t.Fatalf("no mapping at %s in %v", strings.Join(keys, "."), object)
		}
		current = next
	}
	return current
}

func listAt(t *testing.T, object map[string]any, keys ...string) []any {
	t.Helper()
	parent := mapAt(t, object, keys[:len(keys)-1]...)
	list, ok := parent[keys[len(keys)-1]].([]any)
	if !ok {
		t.Fatalf("no list at %s", strings.Join(keys, "."))
	}
	return list
}

func stringAt(t *testing.T, object map[string]any, keys ...string) string {
	t.Helper()
	parent := mapAt(t, object, keys[:len(keys)-1]...)
	value, ok := parent[keys[len(keys)-1]].(string)
	if !ok {
		t.Fatalf("no string at %s", strings.Join(keys, "."))
	}
	return value
}

func numberAt(t *testing.T, object map[string]any, keys ...string) float64 {
	t.Helper()
	parent := mapAt(t, object, keys[:len(keys)-1]...)
	value, ok := parent[keys[len(keys)-1]].(float64)
	if !ok {
		t.Fatalf("no number at %s", strings.Join(keys, "."))
	}
	return value
}

// kindAndName lists the documents as "Kind/name".
func kindAndName(t *testing.T, docs []map[string]any) []string {
	t.Helper()
	var names []string
	for _, doc := range docs {
		names = append(names, doc["kind"].(string)+"/"+stringAt(t, doc, "metadata", "name"))
	}
	return names
}

func findDoc(t *testing.T, docs []map[string]any, kind, name string) map[string]any {
	t.Helper()
	for _, doc := range docs {
		if doc["kind"] == kind && stringAt(t, doc, "metadata", "name") == name {
			return doc
		}
	}
	t.Fatalf("no %s %s in %v", kind, name, kindAndName(t, docs))
	return nil
}

func docsOfKind(docs []map[string]any, kind string) []map[string]any {
	var out []map[string]any
	for _, doc := range docs {
		if doc["kind"] == kind {
			out = append(out, doc)
		}
	}
	return out
}

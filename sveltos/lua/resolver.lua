-- Runtime Conditions resolver for the Sveltos demo: checks a release, its Profile and the API catalog.
--
-- Sveltos runs this file as a Lua policy (the ConfigMap has the annotation
-- projectsveltos.io/lua: ok). The EventTrigger gives it these inputs, each one
-- read with getResource(resources, "<identifier>"):
--   release  - the ApplicationRelease (sveltos.demoteam.io/v1alpha1)
--   profile  - the RuntimeConditionsProfile the release names (optional ref)
--   catalog  - the platform API catalog ConfigMap (optional ref). The
--              EventTrigger names it; a release cannot pick its own.
--   platform - the platform settings ConfigMap: redisImage, imagePullPolicy,
--              automationReference
--   redis    - the Redis Deployment of this release (optional ref); only its
--              status.availableReplicas is passed in
--
-- The checks run in this order, and nothing is emitted if one fails:
--   1. inputs and release fields
--   2. the whole Profile
--   3. support for every Condition
--   4. the API catalog
-- A failed check calls error(). Sveltos then deploys nothing new and shows
-- the text in the ClusterSummary, in featureSummaries[].failureMessage.
-- When every check passes, the policy returns Redis (if the Profile asks for
-- a cache), the app, a RuntimeConditionsFulfillment for each named Condition
-- that is fulfilled, and a ConfigMap <release>-resolution.
local json = require("json")
local sprig = require("sprig")

local RC_API_VERSION = "runtimeconditions.io/v1alpha1"
local PROFILE_KIND = "RuntimeConditionsProfile"
local BASE_URL_ANNOTATION = "platform.demoteam.io/base-url"
local RELEASE_LABEL = "sveltos.demoteam.io/release"
local MANAGED_BY = "sveltos"
-- The port Redis listens on by default.
local REDIS_PORT = 6379
-- Redis objects are named <release>-cache.
local CACHE_SUFFIX = "-cache"
-- Kubernetes limits: Service names and label values, object names.
local MAX_LABEL_LENGTH = 63
local MAX_NAME_LENGTH = 253
local MAX_ENVIRONMENT_LENGTH = 63
-- A Fulfillment name that had to change gets "-" and this many hex chars of a hash.
local NAME_HASH_LENGTH = 8

-- The properties this platform can give to the app, per binding kind.
local PROVIDES = { api = { baseUrl = true }, cache = { url = true, hostname = true, port = true } }
-- Inside the cluster Redis is a Service, so host and port fit best.
local PREFERRED = { cache = { hostname = true, port = true } }
local VERSION_OPERATORS = { ["="] = true, [">"] = true, [">="] = true, ["<"] = true, ["<="] = true, ["^"] = true, ["~"] = true }

local RESOLUTION = "Application release resolution failed: "
local INVALID = "Invalid Runtime Conditions Profile: "
local UNSUPPORTED = "Unsupported Runtime Conditions: "
local CONTRACT = "API contract validation failed:\n"

local function refuse(prefix, text)
  error(prefix .. text, 0)
end

-- Helpers --------------------------------------------------------------------

local function sortedKeys(t)
  local keys = {}
  if type(t) == "table" then
    for k in pairs(t) do
      table.insert(keys, k)
    end
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

local function isList(t)
  return type(t) == "table" and #t > 0
end

local function asTable(t)
  if type(t) == "table" then
    return t
  end
  return {}
end

local function isText(v)
  return type(v) == "string" and v ~= ""
end

-- dig(t, { "a", "b" }) is t.a.b, or nil when a step is missing.
local function dig(t, path)
  local value = t
  for _, key in ipairs(path) do
    if type(value) ~= "table" then
      return nil
    end
    value = value[key]
  end
  return value
end

local function labels(name, component, release)
  local l = {}
  l["app.kubernetes.io/name"] = name
  l["app.kubernetes.io/component"] = component
  l["app.kubernetes.io/managed-by"] = MANAGED_BY
  l[RELEASE_LABEL] = release
  return l
end

-- 1. Inputs ------------------------------------------------------------------

local RELEASE_TEXT_FIELDS = {
  { "metadata", "name" },
  { "metadata", "namespace" },
  { "spec", "image" },
  { "spec", "imagePullPolicy" },
  { "spec", "port" },
  { "spec", "replicas" },
  { "spec", "readinessPath" },
  { "spec", "environment" },
  { "spec", "profileRef", "name" },
}
local RELEASE_NUMBER_FIELDS = { ["spec.port"] = true, ["spec.replicas"] = true }
local SETTINGS_KEYS = { "redisImage", "imagePullPolicy", "automationReference" }

-- The CRD gives defaults to the optional fields, so on a real cluster every
-- field is set. A release without one is refused rather than guessed.
local function readRelease(release)
  if type(release) ~= "table" then
    refuse(RESOLUTION, "the ApplicationRelease is missing")
  end
  for _, path in ipairs(RELEASE_TEXT_FIELDS) do
    local where = table.concat(path, ".")
    local value = dig(release, path)
    if RELEASE_NUMBER_FIELDS[where] then
      if value == nil then
        refuse(RESOLUTION, where .. " is required")
      end
      if type(value) ~= "number" then
        refuse(RESOLUTION, where .. " must be a number")
      end
    elseif not isText(value) then
      refuse(RESOLUTION, where .. " is required")
    end
  end
  if #release.spec.environment > MAX_ENVIRONMENT_LENGTH then
    refuse(RESOLUTION, "spec.environment must be at most " .. MAX_ENVIRONMENT_LENGTH .. " characters")
  end
  if #release.metadata.name > MAX_LABEL_LENGTH then
    refuse(RESOLUTION, "metadata.name must be at most " .. MAX_LABEL_LENGTH
      .. " characters, because it names a Service and is used as a label value")
  end
  return release
end

local function readSettings(platform)
  if type(platform) ~= "table" then
    refuse(RESOLUTION, "the platform settings ConfigMap is missing")
  end
  local data = asTable(platform.data)
  for _, key in ipairs(SETTINGS_KEYS) do
    if not isText(data[key]) then
      refuse(RESOLUTION, "platform settings have no " .. key)
    end
  end
  return data
end

-- 2. Profile -----------------------------------------------------------------

-- <release>-<condition>, changed so Kubernetes accepts it as a name. If it had
-- to change, a short hash of "<release>/<condition>" keeps names distinct.
local function fulfillmentName(release, condition)
  local wanted = release .. "-" .. condition
  local name = wanted:lower():gsub("[^a-z0-9-]+", "-"):gsub("%-%-+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if name == wanted and #name <= MAX_NAME_LENGTH then
    return name
  end
  local suffix = string.sub(sprig.sha256sum(release .. "/" .. condition), 1, NAME_HASH_LENGTH)
  local head = name:sub(1, MAX_NAME_LENGTH - NAME_HASH_LENGTH - 1):gsub("%-+$", "")
  return head .. "-" .. suffix
end

local function checkEnvShape(problems, where, raw)
  if not isList(raw) then
    table.insert(problems, where .. " must be a non-empty list")
    return
  end
  for index, item in ipairs(raw) do
    if type(item) ~= "table" or not isText(item.name) or not isText(item.property) then
      table.insert(problems, where .. "[" .. (index - 1) .. "] must have name and property")
    end
  end
end

-- Checks the shape of one Condition and adds every problem found.
local function checkConditionShape(problems, at, raw)
  local interface = raw.interface
  if interface ~= nil and type(interface) ~= "table" then
    table.insert(problems, at .. ".interface must be a mapping")
  elseif interface ~= nil then
    if interface.spec ~= nil and type(interface.spec) ~= "table" then
      table.insert(problems, at .. ".interface.spec must be a mapping")
    end
    if interface.operations ~= nil then
      if not isList(interface.operations) then
        table.insert(problems, at .. ".interface.operations must be a non-empty list")
      else
        for index, operation in ipairs(interface.operations) do
          if type(operation) ~= "table" or not isText(operation.method) or not isText(operation.path) then
            table.insert(problems, at .. ".interface.operations[" .. (index - 1) .. "] must have method and path")
          end
        end
      end
    end
  end
  local cfg = raw.configuration
  if cfg == nil then
    return
  end
  if type(cfg) ~= "table" then
    table.insert(problems, at .. ".configuration must be a mapping")
    return
  end
  if cfg.env ~= nil then
    checkEnvShape(problems, at .. ".configuration.env", cfg.env)
  end
  if cfg.alternatives ~= nil then
    if not isList(cfg.alternatives) then
      table.insert(problems, at .. ".configuration.alternatives must be a non-empty list")
    else
      for index, alt in ipairs(cfg.alternatives) do
        checkEnvShape(problems, at .. ".configuration.alternatives[" .. (index - 1) .. "].env", asTable(alt).env)
      end
    end
  end
end

-- Reads every Condition and reports all problems at once.
local function readProfile(profile, releaseName)
  local problems = {}
  if profile.apiVersion ~= RC_API_VERSION or profile.kind ~= PROFILE_KIND then
    table.insert(problems, "expected " .. RC_API_VERSION .. " " .. PROFILE_KIND .. ", got "
      .. tostring(profile.apiVersion) .. " " .. tostring(profile.kind))
  end
  if not isText(dig(profile, { "metadata", "name" })) then
    table.insert(problems, "metadata.name is required")
  end
  if not isList(profile.conditions) then
    table.insert(problems, "conditions must be a non-empty list")
    refuse(INVALID, table.concat(problems, "\n"))
  end

  local conditions, used = {}, {}
  for index, raw in ipairs(profile.conditions) do
    local at = "conditions[" .. (index - 1) .. "]"
    if type(raw) ~= "table" or not isText(raw.kind) then
      table.insert(problems, at .. " must have a kind")
    else
      local c = { at = at, kind = raw.kind, named = false, interface = asTable(raw.interface), configuration = raw.configuration }
      if raw.name ~= nil then
        if not isText(raw.name) then
          table.insert(problems, at .. ".name must be a non-empty string")
        elseif used[raw.name] then
          table.insert(problems, at .. ": duplicate condition name " .. raw.name)
        else
          used[raw.name] = true
          c.name = raw.name
          c.named = true
        end
      end
      checkConditionShape(problems, at, raw)
      table.insert(conditions, c)
    end
  end

  -- Made-up names (<kind>-<n>) are only for messages and the summary; they
  -- never reach a Fulfillment. They skip names the Profile already uses.
  local perKind = {}
  for _, c in ipairs(conditions) do
    if c.name == nil then
      local n = perKind[c.kind] or 0
      repeat
        n = n + 1
      until not used[c.kind .. "-" .. n]
      perKind[c.kind] = n
      c.name = c.kind .. "-" .. n
      used[c.name] = true
    end
  end

  -- Two named Conditions must not end up with the same Fulfillment name.
  local owners = {}
  for _, c in ipairs(conditions) do
    if c.named then
      c.fulfillmentName = fulfillmentName(releaseName, c.name)
      if owners[c.fulfillmentName] then
        table.insert(problems, "two Conditions would get the RuntimeConditionsFulfillment name "
          .. c.fulfillmentName .. "; rename one of them")
      end
      owners[c.fulfillmentName] = true
    end
  end

  if #problems > 0 then
    refuse(INVALID, table.concat(problems, "\n"))
  end
  return conditions
end

-- 3. Support -----------------------------------------------------------------

local function catalogRef(uri)
  if type(uri) ~= "string" then
    return nil
  end
  return uri:match("^catalog://api/([^/]+)/([^/]+)$")
end

-- "1.2.3", or an operator (=, >, >=, <, <=, ^, ~) and "1.2.3".
local function versionRule(text)
  if type(text) ~= "string" then
    return nil
  end
  local op, a, b, c = text:match("^([=<>%^~]*)(%d+)%.(%d+)%.(%d+)$")
  if op == nil then
    return nil
  end
  if op == "" then
    op = "="
  end
  if not VERSION_OPERATORS[op] then
    return nil
  end
  return op, { tonumber(a), tonumber(b), tonumber(c) }
end

local function bindingKind(c)
  local i = c.interface
  if c.kind == "api" then
    if i.type ~= "http" then
      return nil, "no binding for API interface type " .. tostring(i.type)
    end
    if isList(i.operations) then
      return "api"
    end
    local spec = asTable(i.spec)
    if (spec.format or "openapi") ~= "openapi" then
      return nil, "no binding for API spec format " .. tostring(spec.format)
    end
    if spec.uri ~= nil and catalogRef(spec.uri) == nil then
      return nil, "no binding for API spec uri " .. tostring(spec.uri)
    end
    if spec.version ~= nil and versionRule(spec.version) == nil then
      return nil, "version requirement " .. tostring(spec.version) .. " is not a rule this platform understands"
    end
    return "api"
  end
  if c.kind == "cache" then
    if i.type == "key_value" and i.engine == "redis" then
      return "cache"
    end
    return nil, "no binding for cache type " .. tostring(i.type) .. " engine " .. tostring(i.engine)
  end
  return nil, "no binding for condition kind " .. tostring(c.kind)
end

-- A fresh copy of a configuration env list (its shape is already checked).
local function envList(raw)
  local env = {}
  for _, item in ipairs(raw) do
    table.insert(env, { name = item.name, property = item.property })
  end
  return env
end

local function missingProperty(env, provided)
  for _, e in ipairs(env) do
    if not provided[e.property] then
      return e.property
    end
  end
  return nil
end

local function sameSet(env, wanted)
  local count, size = 0, 0
  for _, e in ipairs(env) do
    if not wanted[e.property] then
      return false
    end
    count = count + 1
  end
  for _ in pairs(wanted) do
    size = size + 1
  end
  return count == size
end

-- Picks the env vars for one Condition, or says why this platform cannot.
local function chooseEnv(c, kind)
  local cfg = c.configuration
  if type(cfg) ~= "table" or next(cfg) == nil then
    return nil, "the condition asks for no configuration; this platform only sets env vars"
  end
  for _, key in ipairs(sortedKeys(cfg)) do
    if key ~= "env" and key ~= "alternatives" then
      return nil, "unsupported configuration form " .. tostring(key)
    end
  end
  if cfg.env ~= nil and cfg.alternatives ~= nil then
    return nil, "configuration has both env and alternatives; this platform supports one form per condition"
  end
  local provided = PROVIDES[kind]
  if cfg.env ~= nil then
    local env = envList(cfg.env)
    local missing = missingProperty(env, provided)
    if missing then
      return nil, "the platform does not provide property " .. missing
    end
    return env
  end
  local usable = {}
  for _, alt in ipairs(cfg.alternatives) do
    local env = envList(alt.env)
    if not missingProperty(env, provided) then
      table.insert(usable, env)
    end
  end
  if #usable == 0 then
    return nil, "the platform provides " .. table.concat(sortedKeys(provided), ", ") .. " but no alternative can be met"
  end
  if PREFERRED[kind] then
    for _, env in ipairs(usable) do
      if sameSet(env, PREFERRED[kind]) then
        return env
      end
    end
  end
  return usable[1]
end

-- Checks every Condition, and reports all that this platform cannot fulfill.
local function planBindings(conditions)
  local bindings, refused, caches = {}, {}, 0
  for _, c in ipairs(conditions) do
    local kind, reason = bindingKind(c)
    local env
    if kind then
      env, reason = chooseEnv(c, kind)
    end
    if reason then
      table.insert(refused, c.name .. " (" .. c.kind .. "): " .. reason)
    else
      if kind == "cache" then
        caches = caches + 1
      end
      table.insert(bindings, { condition = c, kind = kind, env = env })
    end
  end
  if caches > 1 then
    table.insert(refused, "this platform gives one cache per application release; the Profile asks for " .. caches)
  end
  if #refused > 0 then
    refuse(UNSUPPORTED, table.concat(refused, "; "))
  end
  return bindings
end

-- 4. API catalog ---------------------------------------------------------------

local function parseYaml(text, what)
  local ok, value, err = pcall(json.fromYAML, text)
  if not ok or type(value) ~= "table" then
    refuse(RESOLUTION, what .. " is not a YAML mapping: " .. tostring(err or value))
  end
  return value
end

-- Each <name>.catalog-info.yaml key holds one Backstage API entity. Its
-- spec.definition.$text names the key that holds the OpenAPI document.
local function readCatalog(configMap, where)
  local data = asTable(configMap.data)
  local apis = {}
  for _, key in ipairs(sortedKeys(data)) do
    if key:match("%.catalog%-info%.ya?ml$") then
      local entity = parseYaml(data[key], "catalog key " .. key .. " in ConfigMap " .. where)
      local definition = dig(entity, { "spec", "definition", "$text" })
      if entity.kind == "API" and isText(definition) then
        local metadata = asTable(entity.metadata)
        local baseUrl = asTable(metadata.annotations)[BASE_URL_ANNOTATION]
        if not isText(baseUrl) then
          refuse(RESOLUTION, "catalog API " .. tostring(metadata.name) .. " in ConfigMap " .. where
            .. " has no " .. BASE_URL_ANNOTATION .. " annotation")
        end
        local openapiKey = definition:match("([^/]+)$")
        if data[openapiKey] == nil then
          refuse(RESOLUTION, "catalog API " .. tostring(metadata.name) .. " names the OpenAPI document "
            .. definition .. ", but ConfigMap " .. where .. " has no key " .. tostring(openapiKey))
        end
        table.insert(apis, {
          name = metadata.name,
          namespace = metadata.namespace or "default",
          openapi = parseYaml(data[openapiKey], "catalog key " .. openapiKey .. " in ConfigMap " .. where),
          baseUrl = baseUrl,
        })
      end
    end
  end
  return apis
end

local function contractResult(where, result)
  refuse(CONTRACT, where .. "\n\nresult:\n  " .. result)
end

local function incompatible(where, location, expected, published)
  refuse(CONTRACT, where
    .. "\n\nexpected by workload:\n  " .. location .. ": " .. tostring(expected)
    .. "\n\npublished by catalog:\n  " .. location .. ": " .. tostring(published)
    .. "\n\nresult:\n  incompatible")
end

-- Follows a local $ref such as #/components/schemas/Todo.
local function deref(where, openapi, value)
  if type(value) ~= "table" or value["$ref"] == nil then
    return value
  end
  local ref = tostring(value["$ref"])
  if ref:sub(1, 2) ~= "#/" then
    contractResult(where, "unsupported external OpenAPI reference " .. ref)
  end
  local target = openapi
  for part in ref:sub(3):gmatch("[^/]+") do
    part = part:gsub("~1", "/"):gsub("~0", "~")
    if type(target) ~= "table" or target[part] == nil then
      contractResult(where, "OpenAPI reference " .. ref .. " points at nothing")
    end
    target = target[part]
  end
  return target
end

-- expected is what the Profile wrote: a type name ("boolean"), a list with
-- one item shape for an array, or a mapping of field names for an object.
local function compare(where, location, expected, published, openapi)
  published = deref(where, openapi, published)
  local publishedType = published
  if type(published) == "table" then
    publishedType = published.type
  end
  if type(expected) == "string" then
    if publishedType ~= expected then
      incompatible(where, location, expected, publishedType or "none")
    end
  elseif isList(expected) then
    if type(published) ~= "table" or publishedType ~= "array" then
      incompatible(where, location, "array", publishedType or "none")
    end
    compare(where, location .. "[]", expected[1], published.items or {}, openapi)
  elseif type(expected) == "table" then
    if type(published) == "table" and publishedType ~= nil and publishedType ~= "object" then
      incompatible(where, location, "object", publishedType)
    end
    local properties = {}
    if type(published) == "table" then
      properties = asTable(published.properties)
    end
    for _, field in ipairs(sortedKeys(expected)) do
      if properties[field] == nil then
        incompatible(where, location .. "." .. field, "present", "missing")
      end
      compare(where, location .. "." .. field, expected[field], properties[field], openapi)
    end
  end
end

local function operationDoc(api, operation)
  local pathItem = asTable(asTable(api.openapi.paths)[operation.path])
  return pathItem[string.lower(operation.method)]
end

-- The JSON schema of the 200 response, or else of the first 2xx one.
local function responseSchema(where, openapi, doc)
  local responses = asTable(doc.responses)
  local chosen = responses["200"]
  if chosen == nil then
    for _, code in ipairs(sortedKeys(responses)) do
      if tostring(code):sub(1, 1) == "2" then
        chosen = responses[code]
        break
      end
    end
  end
  if chosen == nil then
    return nil
  end
  local media = asTable(asTable(deref(where, openapi, chosen)).content)["application/json"]
  if type(media) ~= "table" or media.schema == nil then
    return nil
  end
  return deref(where, openapi, media.schema)
end

local function checkOperations(c, api, operations)
  for _, operation in ipairs(operations) do
    local method = string.upper(operation.method)
    local where = "condition:\n  api: " .. c.name .. "\n  operation: " .. method .. " " .. operation.path
    local doc = operationDoc(api, operation)
    if type(doc) ~= "table" then
      contractResult(where, "missing operation in published OpenAPI")
    end
    if operation.responseSchema ~= nil then
      local published = responseSchema(where, api.openapi, doc)
      if published == nil then
        contractResult(where, "missing JSON response schema in published OpenAPI")
      end
      compare(where, "response", operation.responseSchema, published, api.openapi)
    end
  end
end

local function compareVersions(a, b)
  for i = 1, 3 do
    if a[i] ~= b[i] then
      if a[i] < b[i] then
        return -1
      end
      return 1
    end
  end
  return 0
end

local function checkVersion(c, wanted, api)
  local where = "condition:\n  api: " .. c.name
  local published = asTable(api.openapi.info).version
  if type(published) ~= "string" or not published:match("^%d+%.%d+%.%d+$") then
    contractResult(where, "published version " .. tostring(published) .. " is not MAJOR.MINOR.PATCH")
  end
  local _, have = versionRule(published)
  local op, want = versionRule(wanted)
  local cmp = compareVersions(have, want)
  local ok
  if op == "=" then
    ok = cmp == 0
  elseif op == ">" then
    ok = cmp > 0
  elseif op == ">=" then
    ok = cmp >= 0
  elseif op == "<" then
    ok = cmp < 0
  elseif op == "<=" then
    ok = cmp <= 0
  elseif op == "^" then
    ok = cmp >= 0 and have[1] == want[1]
  else -- "~"
    ok = cmp >= 0 and have[1] == want[1] and have[2] == want[2]
  end
  if not ok then
    refuse(CONTRACT, where
      .. "\n\nexpected by workload:\n  version: " .. wanted
      .. "\n\npublished by catalog:\n  version: " .. published
      .. "\n\nresult:\n  incompatible")
  end
end

-- With operations, the operations are the contract and the version is not
-- checked. Without them, the uri (or the Condition name) picks the API and
-- the version rule is checked.
local function matchApi(c, apis)
  local spec = asTable(c.interface.spec)
  local refNamespace, refName = catalogRef(spec.uri)
  local operations = c.interface.operations
  if isList(operations) then
    -- The API the uri names first, then the one with the Condition's name, then all others.
    local candidates = {}
    for index, api in ipairs(apis) do
      local rank = 0
      if not (api.namespace == refNamespace and api.name == refName) then
        rank = rank + 2
      end
      if api.name ~= c.name then
        rank = rank + 1
      end
      table.insert(candidates, { api = api, rank = rank, index = index })
    end
    table.sort(candidates, function(a, b)
      if a.rank ~= b.rank then
        return a.rank < b.rank
      end
      return a.index < b.index
    end)
    for _, candidate in ipairs(candidates) do
      if pcall(checkOperations, c, candidate.api, operations) then
        return candidate.api
      end
    end
    -- None fits. Explain why the first API that has every operation does not.
    for _, candidate in ipairs(candidates) do
      local all = true
      for _, operation in ipairs(operations) do
        if type(operationDoc(candidate.api, operation)) ~= "table" then
          all = false
        end
      end
      if all then
        checkOperations(c, candidate.api, operations)
      end
    end
    contractResult("condition:\n  api: " .. c.name, "no catalog API satisfies the declared operations")
  end
  for _, api in ipairs(apis) do
    if (refName ~= nil and api.namespace == refNamespace and api.name == refName)
      or (refName == nil and api.name == c.name) then
      if spec.version ~= nil then
        checkVersion(c, spec.version, api)
      end
      return api
    end
  end
  contractResult("condition:\n  api: " .. c.name, "no catalog API with that reference")
end

-- Emitted objects ----------------------------------------------------------------

local function fulfillment(c, release, profileName, fulfilling)
  return {
    apiVersion = RC_API_VERSION,
    kind = "RuntimeConditionsFulfillment",
    metadata = {
      name = c.fulfillmentName,
      namespace = release.metadata.namespace,
      labels = labels(release.metadata.name, "fulfillment", release.metadata.name),
    },
    spec = {
      profileName = profileName,
      condition = c.name,
      environment = release.spec.environment,
      resources = fulfilling,
    },
  }
end

-- A new table each time: the json module refuses to encode one table twice.
local function automation(settings)
  return { tool = MANAGED_BY, reference = settings.automationReference }
end

local function redisObjects(name, namespace, release, settings)
  local function probe(delay, period)
    return { tcpSocket = { port = "redis" }, initialDelaySeconds = delay, periodSeconds = period }
  end
  local deployment = {
    apiVersion = "apps/v1",
    kind = "Deployment",
    metadata = { name = name, namespace = namespace, labels = labels(name, "cache", release) },
    spec = {
      replicas = 1,
      selector = { matchLabels = { ["app.kubernetes.io/name"] = name } },
      template = {
        metadata = { labels = labels(name, "cache", release) },
        spec = { containers = { {
          name = "redis",
          image = settings.redisImage,
          imagePullPolicy = settings.imagePullPolicy,
          ports = { { name = "redis", containerPort = REDIS_PORT } },
          readinessProbe = probe(2, 5),
          livenessProbe = probe(10, 10),
        } } },
      },
    },
  }
  local service = {
    apiVersion = "v1",
    kind = "Service",
    metadata = { name = name, namespace = namespace, labels = labels(name, "cache", release) },
    spec = {
      selector = { ["app.kubernetes.io/name"] = name },
      ports = { { name = "redis", port = REDIS_PORT, targetPort = "redis" } },
    },
  }
  return deployment, service
end

local function appObjects(release, env)
  local name, namespace, spec = release.metadata.name, release.metadata.namespace, release.spec
  local function probe(delay, period)
    return { httpGet = { path = spec.readinessPath, port = "http" }, initialDelaySeconds = delay, periodSeconds = period }
  end
  local container = {
    name = "app",
    image = spec.image,
    imagePullPolicy = spec.imagePullPolicy,
    ports = { { name = "http", containerPort = spec.port } },
    readinessProbe = probe(3, 5),
    livenessProbe = probe(15, 10),
  }
  if #env > 0 then
    container.env = env
  end
  local deployment = {
    apiVersion = "apps/v1",
    kind = "Deployment",
    metadata = { name = name, namespace = namespace, labels = labels(name, "application", name) },
    spec = {
      replicas = spec.replicas,
      selector = { matchLabels = { ["app.kubernetes.io/name"] = name } },
      template = { metadata = { labels = labels(name, "application", name) }, spec = { containers = { container } } },
    },
  }
  local service = {
    apiVersion = "v1",
    kind = "Service",
    metadata = { name = name, namespace = namespace, labels = labels(name, "application", name) },
    spec = {
      selector = { ["app.kubernetes.io/name"] = name },
      ports = { { name = "http", port = spec.port, targetPort = "http" } },
    },
  }
  return deployment, service
end

local function encode(doc)
  local text, err = json.encode(doc)
  if text == nil then
    error("cannot encode " .. tostring(doc.kind) .. " " .. tostring(dig(doc, { "metadata", "name" })) .. ": " .. tostring(err), 0)
  end
  return text
end

-- Entry point ----------------------------------------------------------------------

function evaluate()
  -- 1. Inputs and release fields.
  local release = readRelease(getResource(resources, "release"))
  local settings = readSettings(getResource(resources, "platform"))
  local profile = getResource(resources, "profile")
  local catalog = getResource(resources, "catalog")
  local redis = getResource(resources, "redis")

  local name, namespace, spec = release.metadata.name, release.metadata.namespace, release.spec
  if profile == nil then
    refuse(RESOLUTION, PROFILE_KIND .. " " .. namespace .. "/" .. spec.profileRef.name .. " not found")
  end
  if catalog == nil then
    refuse(RESOLUTION, "the platform API catalog ConfigMap is missing")
  end
  local catalogWhere = tostring(dig(catalog, { "metadata", "namespace" })) .. "/"
    .. tostring(dig(catalog, { "metadata", "name" }))

  -- 2. The whole Profile, then 3. support for every Condition.
  local conditions = readProfile(profile, name)
  local bindings = planBindings(conditions)

  local cacheName = name .. CACHE_SUFFIX
  for _, b in ipairs(bindings) do
    if b.kind == "cache" and #cacheName > MAX_LABEL_LENGTH then
      refuse(RESOLUTION, "metadata.name must be at most " .. (MAX_LABEL_LENGTH - string.len(CACHE_SUFFIX))
        .. " characters, because the Service " .. cacheName .. " must fit in " .. MAX_LABEL_LENGTH)
    end
  end

  -- 4. The API catalog, read only when a Condition needs it.
  local apis
  local matched = {}
  for index, b in ipairs(bindings) do
    if b.kind == "api" then
      apis = apis or readCatalog(catalog, catalogWhere)
      matched[index] = matchApi(b.condition, apis)
    end
  end

  -- Every check passed. Build the objects.
  local summary = { apis = {}, caches = {}, fulfillments = {}, unnamedConditions = 0 }
  for _, c in ipairs(conditions) do
    if not c.named then
      summary.unnamedConditions = summary.unnamedConditions + 1
    end
  end

  local env, cacheDocs, apiFulfillments, cacheFulfillments = {}, {}, {}, {}
  local function bind(binding, values)
    local names = {}
    for _, e in ipairs(binding.env) do
      table.insert(env, { name = e.name, value = tostring(values[e.property]) })
      table.insert(names, e.name)
    end
    return names
  end

  -- The redis ref watches status.availableReplicas, so Sveltos runs this
  -- policy again when Redis becomes available (or stops being available).
  local redisAvailable = (tonumber(dig(redis, { "status", "availableReplicas" })) or 0) >= 1

  for index, b in ipairs(bindings) do
    local c = b.condition
    if b.kind == "api" then
      local api = matched[index]
      local url = api.baseUrl
      table.insert(summary.apis, { condition = c.name, catalogApi = api.name, env = bind(b, { baseUrl = url }), url = url })
      if c.named then
        local reference = api.namespace .. "/" .. api.name
        table.insert(apiFulfillments, fulfillment(c, release, profile.metadata.name, { {
          kind = "api",
          provider = "kubernetes",
          reference = reference,
          componentRef = "api:" .. reference,
          automation = automation(settings),
        } }))
      end
    elseif b.kind == "cache" then
      local host = cacheName .. "." .. namespace .. ".svc.cluster.local"
      local names = bind(b, { url = "redis://" .. host .. ":" .. REDIS_PORT, hostname = host, port = tostring(REDIS_PORT) })
      local deployment, service = redisObjects(cacheName, namespace, name, settings)
      table.insert(cacheDocs, deployment)
      table.insert(cacheDocs, service)
      table.insert(summary.caches, { condition = c.name, resource = cacheName, engine = c.interface.engine, env = names })
      -- The cache is only reported as fulfilled once Redis is available.
      if c.named and redisAvailable then
        local reference = namespace .. "/" .. cacheName
        table.insert(cacheFulfillments, fulfillment(c, release, profile.metadata.name, {
          { kind = "Deployment", provider = "kubernetes", reference = reference, automation = automation(settings) },
          { kind = "Service", provider = "kubernetes", reference = reference, automation = automation(settings) },
        }))
      end
    end
  end

  local docs = {}
  for _, d in ipairs(cacheDocs) do
    table.insert(docs, d)
  end
  local appDeployment, appService = appObjects(release, env)
  table.insert(docs, appDeployment)
  table.insert(docs, appService)
  for _, group in ipairs({ apiFulfillments, cacheFulfillments }) do
    for _, f in ipairs(group) do
      table.insert(docs, f)
      table.insert(summary.fulfillments, f.metadata.name)
    end
  end
  table.insert(docs, {
    apiVersion = "v1",
    kind = "ConfigMap",
    metadata = { name = name .. "-resolution", namespace = namespace, labels = labels(name, "resolution", name) },
    data = { message = "Application release resolved", ["resolvedConditions.json"] = encode(summary) },
  })

  local out = {}
  for _, d in ipairs(docs) do
    table.insert(out, encode(d))
  end
  return { resources = table.concat(out, "\n---\n") }
end

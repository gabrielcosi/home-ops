#!/usr/bin/env bash
# model_sync.sh plan: probe opencode zen go and decide the catalog sync.
# model_sync.sh apply: apply the plan and the judge's decisions, write the PR body.
set -euo pipefail

config=kubernetes/apps/ai/agentgateway/app/config
base=https://opencode.ai/zen/go/v1
systemone_base=https://opencode.ai/inference/go/systemone/v1
plan=/tmp/model-sync-plan.json
decisions=/tmp/model-sync-decisions.json
summary="${SUMMARY_FILE:-/tmp/model-sync.md}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

read -r -d '' PLAN_JQ <<'JQ' || true
$catalog[0] as $catalog | $go[0] as $go | $dev[0] as $dev | $sheet[0] as $sheet | $pinned[0] as $pinned |

def probe($id): first($probes[] | select(.id == $id)) // {chat: 0, messages: 0, systemone: 0, chat_error: "", messages_error: ""};

def status($p; $provider):
  if $provider == "opencode" then $p.chat elif $provider == "opencode-anthropic" then $p.messages else $p.systemone end;

def other($provider):
  if $provider == "opencode" then "opencode-anthropic" elif $provider == "opencode-anthropic" then "opencode" else $provider end;

# A shape counts as not served only on a definitive rejection, never on a
# timeout, quota, outage or request validation error.
def rejected($status; $error):
  ($status | IN(401, 403, 404, 405)) or ($status == 400 and ($error | test("does not support this protocol"; "i")));

# Where a model answers decides its provider; models.dev breaks a tie. $was is
# the carried provider, or null for a new model.
def provider_of($id; $was):
  probe($id) as $p | $dev[$id] as $m
  | if $m.decision then "opencode-systemone"
    elif ($m.provider.npm // "") == "@ai-sdk/openai" then $was
    elif $p.chat == 200 and $p.messages == 200 then
      if $m == null then $was elif $m.provider.npm == "@ai-sdk/anthropic" then "opencode-anthropic" else "opencode" end
    elif $p.chat == 200 and rejected($p.messages; $p.messages_error) then "opencode"
    elif $p.messages == 200 and rejected($p.chat; $p.chat_error) then "opencode-anthropic"
    else $was end;

# Go bills a cache write per lifetime: the shortest is the default rate, and agentgateway prices only 1h and 12h on top.
def minutes: (capture("^(?<n>[0-9]+)(?<u>[mhd])$") | (.n | tonumber) * ({m: 1, h: 60, d: 1440}[.u])) // infinite;
def cache_rates($cache):
  (if ($cache.read // 0) > 0 then {cacheRead: ($cache.read | tostring)} else {} end)
  + if ($cache.write | type) == "object" then
      ($cache.write | to_entries | map(select((.value // 0) > 0)) | sort_by(.key | minutes)) as $w
      | if $w == [] then {} else {cacheWrite: ($w[0].value | tostring)} end
        + ($w[1:] | map(select(.key | IN("1h", "12h")) | {key, value: (.value | tostring)}) | from_entries
          | if . == {} then {} else {cacheWriteDetails: .} end)
    elif ($cache.write // 0) > 0 then {cacheWrite: ($cache.write | tostring)}
    else {} end;

# Prices come from Go's own list, the account that bills them. agentgateway applies only the highest
# matching tier, so each tier carries every side's override in force at its threshold.
def pricing($id):
  $go[$id].cost as $c
  | ([$c.input.overrides[]?, $c.output.overrides[]? | .when.context.gt] | unique) as $over
  | {rates: ({input: ($c.input.price | tostring), output: ($c.output.price | tostring)} + cache_rates($c.input.cache))}
    + if $over == [] then {} else
        {tiers: [$over[] as $gt
          | ([$c.input.overrides[]? | select(.when.context.gt <= $gt)] | sort_by(.when.context.gt) | last) as $in
          | ([$c.output.overrides[]? | select(.when.context.gt <= $gt)] | sort_by(.when.context.gt) | last) as $out
          | {contextOver: $gt, rates: (
              (if $in then {input: ($in.price | tostring)} + cache_rates($in.cache) else {} end)
              + if $out then {output: ($out.price | tostring)} else {} end)}]}
      end;

def efforts($m):
  [$m.reasoning_options[]? | select(.type == "effort") | .values[]? | strings]
  | if . == [] then {} else {reasoning: {effort: .}} end;

def row($provider; $id):
  $dev[$id] as $m
  | if $m.decision then
      {provider: $provider, base_model: $id, name: $go[$id].name} + pricing($id)
      + {limits: {context: $m.limit.context},
         modalities: {input: $m.modalities.input, output: ["text"]},
         capabilities: {toolCall: false}}
    else
      {provider: $provider, base_model: $id, name: $go[$id].name} + pricing($id)
      + {limits: {context: $m.limit.context, output: $m.limit.output},
         modalities: {
           input: (if ($m.modalities.input | index("image")) then ["text", "image"] else ["text"] end),
           output: ["text"]},
         capabilities: {toolCall: ($m.tool_call == true), reasoning: ($m.reasoning == true)}}
      + efforts($m)
    end;

# Decision models bill input only and publish no output limit.
def complete:
  (.name // "") != ""
  and ([.tiers[]?.contextOver] | all(. > 0))
  and if .provider == "opencode-systemone" then
    (.limits.context // 0) > 0 and (.rates.input | tonumber? // 0) > 0 and .rates.output == "0"
  else
    (.limits.context // 0) > 0 and (.limits.output // 0) > 0
    and ([.rates.input, .rates.output] | all(. != null and (tonumber? // 0) > 0))
  end;

def suffix_rule($id):
  if $id | test("(^|-)(preview|exp|experimental|alpha|beta)(-|$)") then "unreleased"
  elif $id | test("(^|-)(free|contributor)(-|$)") then "free"
  else null end;

# Go publishes its data terms per model; only ZDR models that are not trained on are carried.
def data_rule($id):
  if $go[$id].training != false then "trains on data"
  elif $go[$id].zdr != true then "not zero data retention"
  else null end;

def gone($id; $was):
  if ($catalog | index($id)) == null then "gone"
  elif data_rule($id) then data_rule($id)
  elif status(probe($id); $was) == 410 then "410"
  elif $dev[$id].status == "deprecated" then "deprecated"
  else null end;

($sheet | to_entries | map(select(.value.provider | IN("opencode", "opencode-anthropic", "opencode-systemone")))) as $carried
| ($carried | map(.value.base_model)) as $carried_ids
| {
    carried: [$carried[] | .key as $key | .value.base_model as $id | .value.provider as $was
      | probe($id) as $p | gone($id; $was) as $gone
      | provider_of($id; $was) as $to
      | ($pinned | index($key)) as $pin
      | (if $dev[$id] == null then null else row($to; $id) end) as $row
      | if $gone and $pin == null then {key: $key, action: "remove", reason: $gone}
        elif $gone then {key: $key, action: "keep", needs_you: "`\($key)` is \($gone) but clients.yaml names it"}
        elif $to != $was and $pin != null then {key: $key, action: "keep", needs_you: "`\($key)` answers as \($to) but clients.yaml names it"}
        elif $was == "opencode-systemone" and rejected($p.systemone; $p.systemone_error // "") then
          {key: $key, action: "keep", needs_you: "`\($key)` is rejected on System One (\($p.systemone))"}
        elif $was != "opencode-systemone" and status($p; $was) != 200 and status($p; other($was)) != 200 then
          {key: $key, action: "keep", needs_you: "`\($key)` answers on neither API (chat \($p.chat), messages \($p.messages))"}
        elif $row == null then {key: $key, action: "keep", needs_you: "`\($key)` is served but missing from models.dev"}
        elif ($row | complete | not) then {key: $key, action: "keep"}
        else {key: $key, action: "keep", new_key: "\($to)/\($id)", row: $row} end],
    candidates: [], skipped: []
  }
| reduce ($catalog[] | . as $c | select(($carried_ids | index($c)) == null)) as $id (.;
    $dev[$id] as $m | provider_of($id; null) as $to
    | (suffix_rule($id) // data_rule($id)
       // if $m == null then "no rate card"
          elif $m.status == "deprecated" then "deprecated"
          elif ($m.family // "") == "" then "anonymous"
          elif ($m.provider.npm // "") == "@ai-sdk/openai" then "responses only"
          elif ($m.decision | not) and $m.modalities.output != ["text"] then "not chat"
          elif $m.decision and probe($id).systemone != 200 then "no 200"
          elif $to == null then (probe($id) | if .chat == 200 or .messages == 200 then "unclear shape" else "no 200" end)
          elif row($to; $id) | complete | not then "no rate card"
          else null end) as $skip
    | if $skip then .skipped += [{id: $id, reason: $skip}]
      else .candidates += [{
        id: $id, provider: $to, row: row($to; $id),
        description: $m.description, family: $m.family, release_date: $m.release_date,
        superseded_by: [$dev[] | select(.family == $m.family and .release_date > $m.release_date
          and suffix_rule(.id) == null and .status != "deprecated") | .id]}]
      end)
| .served = [$catalog[] | {id: ., family: $dev[.].family, release_date: $dev[.].release_date}]
JQ

read -r -d '' APPLY_JQ <<'JQ' || true
$plan[0] as $plan | $decisions[0] as $decisions | $sheet[0] as $sheet |

($plan.carried | map({key, value: .}) | from_entries) as $carried
| ($plan.candidates | map(select($decisions[.id] == "add"))) as $added
| $sheet | to_entries
| map($carried[.key] as $c
    | if $c == null then .
      elif $c.action == "remove" then empty
      elif $c.new_key then {key: $c.new_key, value: $c.row}
      else . end)
| . + ($added | map({key: "\(.provider)/\(.id)", value: .row}))
| from_entries
JQ

read -r -d '' BODY_JQ <<'JQ' || true
$old[0] as $old | $new[0] as $new | $plan[0] as $plan | $decisions[0] as $decisions |

def ours: to_entries | map(select(.value.provider | IN("opencode", "opencode-anthropic", "opencode-systemone")) | {key: .value.base_model, value})
  | from_entries;
def price: [.rates.input, .rates.output, .rates.cacheRead, .rates.cacheWrite] | map(. // "–") | join(" / ");
def limits: "\(.limits.context) / \(.limits.output // "–")";
def name($id): "\(.provider)/\($id)";
def cell($a; $b): if $a == $b then $b else "\($a) → \($b)" end;
def costs: {rates, tiers};
def rest: del(.provider, .rates, .tiers);

($old | ours) as $o | ($new | ours) as $n
| ($plan.carried | map(select(.action == "remove") | {key: (.key | sub("^[^/]+/"; "")), value: .reason}) | from_entries) as $why
| [($o + $n | keys[]) as $id | $o[$id] as $a | $n[$id] as $b
    | if $a == null then ["added", ($b | name($id)), ($b | limits), ($b | price)]
      elif $b == null then ["removed (\($why[$id] // "gone"))", ($a | name($id)), "", ""]
      elif $a == $b then empty
      else [([if $a.provider != $b.provider then "moved" else empty end,
              if ($a | costs) != ($b | costs) then "repriced" else empty end,
              if ($a | rest) != ($b | rest) then "updated" else empty end] | join(", ")),
            cell($a | name($id); $b | name($id)), cell($a | limits; $b | limits), cell($a | price; $b | price)]
      end] as $rows
| ([$plan.skipped[] | [.id, .reason]]
   + [$plan.candidates[] | select($decisions[.id] != "add") | [.id, $decisions[.id] // "no verdict"]]) as $skipped
| [$plan.carried[] | .needs_you // empty] as $needs
| [if $rows == [] then empty else
     "| | Model | Context / output | $/M in / out / cache read / cache write |", "|---|---|---|---|",
     ($rows[] | "| \(join(" | ")) |"), "" end,
   if $skipped == [] then empty else
     "| Skipped | Reason |", "|---|---|", ($skipped[] | "| `\(.[0])` | \(.[1]) |"), "" end,
   ($needs[] | "**Needs you:** \(.)")]
| join("\n")
JQ

probe() {
  local path="$1" id="$2"
  local -a auth=(-H "Authorization: Bearer ${OPENCODE_API_KEY}")
  [ "${path}" = messages ] && auth=(-H "x-api-key: ${OPENCODE_API_KEY}" -H 'anthropic-version: 2023-06-01')
  : > "${work}/body.json"
  curl -s -o "${work}/body.json" -w '%{http_code}' --max-time 20 \
    "${auth[@]}" -H 'Content-Type: application/json' \
    -H "x-opencode-session: model-sync-${RANDOM}" \
    "${base}/${path}" \
    -d "$(jq -n --arg m "${id}" '{model: $m, max_tokens: 16, messages: [{role: "user", content: "hi"}]}')" || true
}

# Decision models answer only on the System One API, so they get a one-question decision instead.
probe_decision() {
  : > "${work}/body.json"
  curl -s -o "${work}/body.json" -w '%{http_code}' --max-time 20 \
    -H "Authorization: Bearer ${OPENCODE_API_KEY}" -H 'Content-Type: application/json' \
    "${systemone_base}/systemone" \
    -d "$(jq -n --arg m "$1" '{model: $m, state: "hi", questions: {greeting: {type: "noul", instructions: "Is this a greeting?"}}}')" || true
}

error() { jq -r '.error.message // .error // ""' "${work}/body.json" 2>/dev/null | head -c 200 || true; }

# The opencode models that models.yaml serves, as "<provider>/<id>" lines.
served() { grep -oE '^ +- name: opencode(-anthropic|-systemone)?/[^ ]+$' "${config}/models.yaml" | sed -E 's/^ +- name: //'; }

# The served opencode models with their catalog rows, keyed by "<provider>/<id>".
sheet() {
  served | jq -Rn --slurpfile cat "${config}/catalog.json" '
    [inputs | capture("^(?<provider>[^/]+)/(?<id>.+)$")
      | {key: "\(.provider)/\(.id)", value: ({provider, base_model: .id} + ($cat[0].providers.opencode.models[.id] // {}))}]
    | from_entries'
}

plan() {
  : "${OPENCODE_API_KEY:?OPENCODE_API_KEY is required}"
  curl -fsS -H "Authorization: Bearer ${OPENCODE_API_KEY}" "${base}/models" > "${work}/models.json"
  jq '[.data[].id] | sort' "${work}/models.json" > "${work}/catalog.json"
  jq '[.data[] | {key: .id, value: {name, training: .go.training, zdr: .go.zdr, cost: .cost.text}}] | from_entries' "${work}/models.json" > "${work}/go.json"
  # models.dev publishes no decision models in api.json, so their datasheet comes from Go's own list.
  jq '[.data[] | select(.type == "decision") | {key: .id, value: {
      id, decision: true, family, release_date, description,
      limit: {context: .limit.context},
      modalities: {input: (["text"] + if any(.modalities.input[]; startswith("image/")) then ["image"] else [] end)}}}]
    | from_entries' "${work}/models.json" > "${work}/decisions.json"
  [ "$(jq length "${work}/catalog.json")" -gt 0 ] || { echo "The zen go catalog is empty" >&2; exit 1; }
  curl -fsS https://models.dev/api.json | jq --slurpfile decisions "${work}/decisions.json" \
    '(."opencode-go".models // {}) + $decisions[0]' > "${work}/dev.json"
  [ "$(jq length "${work}/dev.json")" -gt 0 ] || { echo "models.dev lists no opencode-go models" >&2; exit 1; }

  for id in $(jq -r '.[]' "${work}/catalog.json"); do
    if jq -e --arg id "${id}" 'has($id)' "${work}/decisions.json" >/dev/null; then
      systemone="$(probe_decision "${id}")"
      jq -nc --arg id "${id}" --arg systemone "${systemone}" --arg error "$(error)" \
        '{id: $id, chat: 0, chat_error: "", messages: 0, messages_error: "", systemone: ($systemone | tonumber? // 0), systemone_error: $error}'
      continue
    fi
    chat="$(probe chat/completions "${id}")"
    chat_error="$(error)"
    messages="$(probe messages "${id}")"
    jq -nc --arg id "${id}" --arg chat "${chat}" --arg chat_error "${chat_error}" \
      --arg messages "${messages}" --arg messages_error "$(error)" \
      '{id: $id, chat: ($chat | tonumber? // 0), chat_error: $chat_error,
        messages: ($messages | tonumber? // 0), messages_error: $messages_error, systemone: 0}'
  done > "${work}/probes.jsonl"

  awk '
    /^ +allowedModels:$/ { inlist = 1; next }
    inlist && /^ +- /    { sub(/^ +- /, ""); gsub(/["'"'"']/, ""); if ($0 !~ /\*/) print; next }
    inlist               { inlist = 0 }
  ' "${config}/clients.yaml" | jq -Rn '[inputs] | unique' > "${work}/pinned.json"

  sheet > "${work}/sheet.json"

  jq -n \
    --slurpfile catalog "${work}/catalog.json" --slurpfile go "${work}/go.json" --slurpfile dev "${work}/dev.json" \
    --slurpfile probes "${work}/probes.jsonl" --slurpfile sheet "${work}/sheet.json" \
    --slurpfile pinned "${work}/pinned.json" \
    "${PLAN_JQ}" > "${plan}"

  jq -r '"Plan: \(.candidates | length) candidates, \([.carried[] | select(.action == "remove")] | length) removals.",
    (.carried[] | select(.needs_you) | "Needs you: \(.needs_you)")' "${plan}"
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "candidates=$(jq '.candidates | length' "${plan}")" >> "${GITHUB_OUTPUT}"
}

apply() {
  [ -z "$(git status --porcelain --untracked-files=all)" ] || { echo "Refusing: the tree changed before apply" >&2; exit 1; }
  [ -e "${decisions}" ] || echo '{}' > "${decisions}"
  jq -e 'type == "object" and all(.[]; type == "string")' "${decisions}" >/dev/null \
    || { echo "Refusing: ${decisions} is not an object of strings" >&2; exit 1; }

  sheet > "${work}/old.json"
  cp "${config}/catalog.json" "${work}/catalog.json"

  jq -n --slurpfile plan "${plan}" --slurpfile decisions "${decisions}" --slurpfile sheet "${work}/old.json" \
    "${APPLY_JQ}" > "${work}/new.json"

  jq --slurpfile new "${work}/new.json" \
    '.providers.opencode.models = ($new[0] | [to_entries[] | {key: .value.base_model, value: (.value | del(.provider, .base_model))}]
      | sort_by(.key) | from_entries)' "${work}/catalog.json" > "${config}/catalog.json"

  jq -r 'keys[]' "${work}/new.json" | LC_ALL=C sort -t/ -k1,1 -k2,2 | awk '{ printf "      - name: %s\n        provider:\n          reference: %s\n", $0, substr($0, 1, index($0, "/") - 1) }' \
    > "${work}/entries.yaml"
  awk -v entries="${work}/entries.yaml" '
    /^      - name: opencode(-anthropic|-systemone)?\// { if (!done) { while ((getline l < entries) > 0) print l; done = 1 }
                                              skip = 1; next }
    skip && /^        /                       { next }
                                              { skip = 0; print }
  ' "${config}/models.yaml" > "${work}/models.yaml"
  cp "${work}/models.yaml" "${config}/models.yaml"

  others='del(.providers.opencode)'
  diff -q <(jq -S "${others}" "${work}/catalog.json") <(jq -S "${others}" "${config}/catalog.json") >/dev/null \
    || { echo "Refusing: apply changed the catalog outside the opencode provider" >&2; exit 1; }

  jq -rn --slurpfile old "${work}/old.json" --slurpfile new "${work}/new.json" \
    --slurpfile plan "${plan}" --slurpfile decisions "${decisions}" \
    "${BODY_JQ}" > "${summary}"
  cat "${summary}"

  if [ -z "$(git status --porcelain --untracked-files=all)" ] && jq -e 'any(.carried[]; .needs_you)' "${plan}" >/dev/null; then
    echo "Nothing changed, but the plan needs a human." >&2
    exit 1
  fi
}

case "${1:-}" in
  plan | apply) "$1" ;;
  *) echo "usage: $0 plan|apply" >&2; exit 2 ;;
esac

#!/usr/bin/env bash
# Guard the catalog and model list edits of a model-sync run.
set -euo pipefail

CONFIG=kubernetes/apps/ai/agentgateway/app/config
CATALOG="${CONFIG}/catalog.json"
MODELS="${CONFIG}/models.yaml"
CLIENTS="${CONFIG}/clients.yaml"

fail() { echo "Refusing: $*" >&2; exit 1; }

# The writer re-serialises the catalog through jq, so pin that canonical form
# to keep a no-op sync from opening a formatting-only pull request.
jq . "${CATALOG}" | cmp -s - "${CATALOG}" || fail \
  "catalog.json formatting is not canonical; normalise it with: jq . ${CATALOG}"

changed="$(git status --porcelain --untracked-files=all \
  | awk '{ if ($0 ~ / -> /) sub(/.* -> /, ""); else sub(/^.../, ""); print }')"

if [ -z "${changed}" ]; then
  echo "No changes produced."
  exit 0
fi

echo "Changed files:"
echo "${changed}" | sed 's/^/  /'

stray="$(echo "${changed}" | grep -vxF -e "${CATALOG}" -e "${MODELS}" || true)"
[ -z "${stray}" ] || fail "touched files outside the catalog and model list: $(echo "${stray}" | tr '\n' ' ')"

if echo "${changed}" | grep -qxF "${MODELS}"; then
  outside="$(git diff -U0 -- "${MODELS}" \
    | grep -E '^[+-]' | grep -vE '^[+-]{3}' \
    | grep -vE '^[+-]      - name: opencode(-anthropic|-systemone)?/[a-z0-9][a-z0-9._-]*$' \
    | grep -vE '^[+-]        provider:$' \
    | grep -vE '^[+-]          reference: opencode(-anthropic|-systemone)?$' || true)"
  [ -z "${outside}" ] || fail "models.yaml changed outside the opencode models: ${outside}"
fi

served="$(grep -oE '^ +- name: opencode(-anthropic|-systemone)?/[^ ]+$' "${MODELS}" | sed -E 's/^ +- name: //' | sort -u)"
ids="$(echo "${served}" | sed 's#^[^/]*/##' | sort)"
decision="$(echo "${served}" | sed -n 's#^opencode-systemone/##p' | jq -Rsc 'split("\n") | map(select(. != ""))')"

# One mistyped value makes agentgateway reject the whole config.
bad_field="$(jq -r --argjson decision "${decision}" '
  def num: type == "string" and test("^[0-9]+(\\.[0-9]{1,6})?$") and (tonumber? // 0) > 0;
  def int: type == "number" and . > 0 and . == floor;
  def rate_errors($at; $decision):
    (if type != "object" then "\($at) (not an object)" else
      ((keys - ["input", "output", "cacheRead", "cacheWrite", "cacheWriteDetails"])[] | "\($at).\(.) (unknown field)"),
      (to_entries[] | select(.key != "cacheWriteDetails" and ($decision and .key == "output" | not))
        | select(.value | num | not) | "\($at).\(.key) (not a positive number string)"),
      (if $decision and has("output") and .output != "0" then "\($at).output (decision output must be \"0\")" else empty end),
      (.cacheWriteDetails // {} | to_entries[] | select((.key | IN("1h", "12h") | not) or (.value | num | not))
        | "\($at).cacheWriteDetails.\(.key) (needs a 1h or 12h key and a positive number string)")
    end);
  .providers.opencode.models | to_entries[] | .key as $id | .value | ($decision | index($id) != null) as $d
  | ((keys - ["name", "rates", "tiers", "limits", "modalities", "capabilities", "reasoning"])[] | "\($id).\(.) (unknown field)"),
    (if (.name | type) != "string" or .name == "" then "\($id).name (not a non-empty string)" else empty end),
    (.rates | rate_errors("\($id).rates"; $d)),
    (if (.rates.input == null or .rates.output == null) then "\($id).rates (input or output missing)" else empty end),
    (if has("tiers") | not then empty
      elif (.tiers | type) != "array" or .tiers == [] then "\($id).tiers (not a non-empty array)"
      else
        (.tiers | to_entries[] | .key as $n | .value
          | ((keys - ["contextOver", "rates"])[] | "\($id).tiers[\($n)].\(.) (unknown field)"),
            (if .contextOver | int | not then "\($id).tiers[\($n)].contextOver (not a positive integer)" else empty end),
            (if (.rates | type) != "object" or .rates == {} then "\($id).tiers[\($n)].rates (empty)"
              else .rates | rate_errors("\($id).tiers[\($n)].rates"; $d) end)),
        (if [.tiers[].contextOver] != ([.tiers[].contextOver] | unique) then "\($id).tiers (contextOver not strictly increasing)" else empty end)
      end),
    (if $d then
      (if (.limits | keys) != ["context"] or (.limits.context | int | not)
        then "\($id).limits (decision needs exactly a positive integer context)" else empty end),
      (if .capabilities != {toolCall: false} then "\($id).capabilities (decision needs toolCall false only)" else empty end)
    else
      (.limits | if keys != ["context", "output"] then "\($id).limits (needs exactly context and output)"
        elif ([.[] | int] | all | not) then "\($id).limits (not positive integers)"
        else empty end),
      (.capabilities | if keys != ["reasoning", "toolCall"] or ([.[] | type == "boolean"] | all | not)
        then "\($id).capabilities (needs boolean toolCall and reasoning)" else empty end)
    end),
    (if has("reasoning") | not then empty
      elif .capabilities.reasoning != true then "\($id).reasoning (needs capabilities.reasoning true)"
      elif (.reasoning | type != "object" or keys != ["effort"]) then "\($id).reasoning (needs exactly effort)"
      else .reasoning.effort | if type != "array" or . == [] or (unique | length) != length
          or . - ["none", "minimal", "low", "medium", "high", "xhigh", "max"] != []
        then "\($id).reasoning.effort (not a list of unique effort levels)" else empty end end),
    (.modalities | if (.input | type) != "array" or (.input | index("text")) == null or (.input - ["text", "image"]) != []
        or .output != ["text"] then "\($id).modalities (not text in, optional image, text out)" else empty end)
' "${CATALOG}")"
[ -z "${bad_field}" ] || fail "catalog rows outside the allowlist or of the wrong type: $(echo "${bad_field}" | tr '\n' ' ')"

twice="$(echo "${ids}" | uniq -d)"
[ -z "${twice}" ] || fail "under two opencode providers: $(echo "${twice}" | tr '\n' ' ')"

catalog="$(jq -r '.providers.opencode.models | keys[]' "${CATALOG}" | sort)"

missing_row="$(comm -23 <(echo "${ids}") <(echo "${catalog}"))"
[ -z "${missing_row}" ] || fail "served, not in the catalog: $(echo "${missing_row}" | tr '\n' ' ')"

missing_model="$(comm -13 <(echo "${ids}") <(echo "${catalog}"))"
[ -z "${missing_model}" ] || fail "in the catalog, not served: $(echo "${missing_model}" | tr '\n' ' ')"

pinned="$(awk '
  /^ +allowedModels:$/ { inlist = 1; next }
  inlist && /^ +- /    { sub(/^ +- /, ""); gsub(/["'"'"']/, ""); print; next }
  inlist               { inlist = 0 }
' "${CLIENTS}" | grep -E '^opencode(-anthropic|-systemone)?/[^*]+$' | sort -u || true)"
orphan_pin="$(comm -13 <(echo "${served}") <(echo "${pinned}"))"
[ -z "${orphan_pin}" ] || fail "a client allows a model the sync dropped: $(echo "${orphan_pin}" | tr '\n' ' ')"

echo
echo "Validation passed: $(echo "${ids}" | wc -l | tr -d ' ') opencode models, catalog and model list consistent."

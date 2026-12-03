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
    | grep -vE '^[+-]      - name: opencode(-anthropic)?/[a-z0-9][a-z0-9._-]*$' \
    | grep -vE '^[+-]        provider:$' \
    | grep -vE '^[+-]          reference: opencode(-anthropic)?$' || true)"
  [ -z "${outside}" ] || fail "models.yaml changed outside the opencode models: ${outside}"
fi

# One mistyped value makes agentgateway reject the whole config.
bad_field="$(jq -r '
  def num: type == "string" and (tonumber? // 0) > 0;
  .providers.opencode.models | to_entries[] | .key as $id | .value
  | ((keys - ["rates", "limits", "modalities", "capabilities"])[] | "\($id).\(.) (unknown field)"),
    (((.rates | keys) - ["input", "output", "cacheRead", "cacheWrite"])[] | "\($id).rates.\(.) (unknown field)"),
    (.rates | to_entries[] | select(.value | num | not) | "\($id).rates.\(.key) (not a positive number string)"),
    (if (.rates.input == null or .rates.output == null) then "\($id).rates (input or output missing)" else empty end),
    (.limits | if keys != ["context", "output"] then "\($id).limits (needs exactly context and output)"
      elif ([.[] | type == "number" and . > 0 and . == floor] | all | not) then "\($id).limits (not positive integers)"
      else empty end),
    (.modalities | if (.input | type) != "array" or (.input | index("text")) == null or (.input - ["text", "image"]) != []
        or .output != ["text"] then "\($id).modalities (not text in, optional image, text out)" else empty end),
    (.capabilities | if keys != ["reasoning", "toolCall"] or ([.[] | type == "boolean"] | all | not)
      then "\($id).capabilities (needs boolean toolCall and reasoning)" else empty end)
  ' "${CATALOG}")"
[ -z "${bad_field}" ] || fail "catalog rows outside the allowlist or of the wrong type: $(echo "${bad_field}" | tr '\n' ' ')"

served="$(grep -oE '^ +- name: opencode(-anthropic)?/[^ ]+$' "${MODELS}" | sed -E 's/^ +- name: //' | sort -u)"
ids="$(echo "${served}" | sed 's#^[^/]*/##' | sort)"

twice="$(echo "${ids}" | uniq -d)"
[ -z "${twice}" ] || fail "under both opencode providers: $(echo "${twice}" | tr '\n' ' ')"

catalog="$(jq -r '.providers.opencode.models | keys[]' "${CATALOG}" | sort)"

missing_row="$(comm -23 <(echo "${ids}") <(echo "${catalog}"))"
[ -z "${missing_row}" ] || fail "served, not in the catalog: $(echo "${missing_row}" | tr '\n' ' ')"

missing_model="$(comm -13 <(echo "${ids}") <(echo "${catalog}"))"
[ -z "${missing_model}" ] || fail "in the catalog, not served: $(echo "${missing_model}" | tr '\n' ' ')"

pinned="$(awk '
  /^ +allowedModels:$/ { inlist = 1; next }
  inlist && /^ +- /    { sub(/^ +- /, ""); gsub(/["'"'"']/, ""); print; next }
  inlist               { inlist = 0 }
' "${CLIENTS}" | grep -E '^opencode(-anthropic)?/[^*]+$' | sort -u || true)"
orphan_pin="$(comm -13 <(echo "${served}") <(echo "${pinned}"))"
[ -z "${orphan_pin}" ] || fail "a client allows a model the sync dropped: $(echo "${orphan_pin}" | tr '\n' ' ')"

echo
echo "Validation passed: $(echo "${ids}" | wc -l | tr -d ' ') opencode models, catalog and model list consistent."

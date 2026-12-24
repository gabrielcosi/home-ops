---
name: renovate
description: How to review a Renovate dependency update in this Flux repository and write its summary. Covers finding the upstream, what breaks, what actuates a bump, what depends on it here, and what a check proves.
---

# Reviewing Renovate updates in home-ops

Flux reconciles `kubernetes/` from `main`: a merge rolls out within minutes. `talos/` is applied to the nodes by hand, `ansible/` and `docker/` deploy off-cluster through doco-cd. Secrets are ExternalSecrets from the `onepassword-connect` ClusterSecretStore: judge key names and mappings from the manifests.

## A Renovate update

Judge whether the update is safe to merge: what changed upstream between the old and new versions, and whether anything here depends on it.

### The update

Take from the title, body and diff the package, its datasource (container image, chart as an `OCIRepository`, GitHub Action, mise tool, Grafana dashboard, Renovate preset), the old and new version or digest, and the changed files. `v1.2.3@sha256:aaa -> v1.3.0@sha256:bbb` is a version bump; `v1.2.3@sha256:aaa -> v1.2.3@sha256:bbb` is a rebuild of the same tag, a different question rather than a smaller one.

Renovate's body carries collapsed release notes. Read them first; go upstream when they are missing, truncated or ambiguous, and always for a major update or a jump over several versions: read every intermediate release, breaking changes land in the middle. A body that only points elsewhere ("see the changelog", a vendor URL, "see #123") is not release notes: follow the pointer.

### Finding the upstream

The changelog lives at the source, not the wrapper: an image bump v1.2 -> v1.3 may re-wrap a tool that jumped 4.0 -> 5.0.

- Read GitHub with `gh`: `gh release view <tag> -R <o>/<r>`, `gh api repos/<o>/<r>/releases`, `gh api "repos/<o>/<r>/compare/<old>...<new>"`, a CHANGELOG or UPGRADING file with `gh api -H "Accept: application/vnd.github.raw+json" repos/<o>/<r>/contents/<path>?ref=<tag>`. Anything else (GitLab, Artifact Hub, vendor docs) with `curl`.
- Find the release tag rather than guessing its shape: `gh api "repos/<o>/<r>/releases?per_page=100" --jq '.[].tag_name' | grep -F <version>`, or the same on `tags` when there are no releases. Monorepos prefix tags per component (`helm-chart-v2.1.47`, `transports/v2.4.0`), and a release body there is often one line: read the component's README or CHANGELOG at that tag, or the compare narrowed to its directory.
- An image's `org.opencontainers.image.source`, `version` and `revision` labels, read with `fetch_oci` on the new pinned digest, show what it was built from: check them against the release reviewed. A label naming another version or source than the PR claims is a finding; an image without labels is not.
- A chart's source is the `OCIRepository` chart template in the app's `helmrelease.yaml` (`spec.chart.kind: OCIRepository`): `spec.chart.spec.url` is the registry path, `spec.chart.spec.ref.tag` the version. Charts under `registry.xcd.dev/x/<host>/...` (OCI registry) and `registry.xcd.dev/x/helm/<host>/...` (classic Helm repository) are pulled through the cachette proxy: `<host>/...` is the real upstream. A repository that publishes many charts prefixes their release tags (`<chart>-1.2.3`, `helm-chart-v1.2.3`): list the tags to find which. Chart and app versions are independent streams: read the chart's changelog, and the app's too when `appVersion` moved.
- A release note that says "see #123" is read with `gh pr view` or `gh issue view`, and an issue is taken to the merged PR that closed it.
- A rebuilt tag still has a cause: a scheduled base-image rebuild, a CI re-run of the same commit, a floating tag now resolving to newer source, or a re-tag of different code. Compare the two digests' `created` and `revision`. If the source moved, treat it as a version bump.
- Read a digest with `crane`, which handles the registry's anonymous token, called through the run tool with command `crane` alone and each argument its own element: `crane manifest <ref>@<digest>` (an index lists per-platform manifests), `crane config` for `created` and labels, and the two layer lists to see which layers moved. Diff a chart's contents by extracting its chart layer from both digests, `crane blob <ref>@<layer digest> | tar -xz`, the layer digest read from `crane manifest`: a chart that pins its own image digest in `values.yaml` moves that image too, and the image is then reviewed the same way.
- A same-commit rebuild usually comes from a re-run release workflow: `gh api "repos/<o>/<r>/actions/runs?created=<old created date>"` and the release run's `run_attempt`, `run_started_at` and `triggering_actor` show who rebuilt it and when, against the new digest's `created`.
- A cause is established only by evidence of what is inside the new digest: the source diff between the two `revision`s read, or the base-image digest that moved with the source `revision` unchanged. A newer `created`, identical `Chart.yaml` or image config, and the same version label show when it was rebuilt, not why.
- A digest move whose cause is not established is an unverified change (see *What a check proves*).

### What breaks

Flag in each release: `BREAKING CHANGE`, `⚠` or `!:` markers; removed or renamed Helm values, CRD fields, environment variables and flags; a required Kubernetes, Flux, Talos or kernel version; one-way schema or data migrations; changed defaults (authentication, storage, ports, probes); deprecations that became errors; new required keys without a default; label values or resource names that changed while the key stayed.

An update also moves images that appear nowhere in the diff: a chart or operator that changes its default images. Name each with its old and new version, read from the chart's `values.yaml` at both tags unless the HelmRelease pins it.

Some apps pin `image.tag` in values on top of the chart, so chart and image bump as separate Renovate PRs. Say so only when the order matters: a chart whose templates need the newer app, or an image needing a value the current chart cannot express.

### What actuates the bump

A version in the diff is a request; something else here carries it out: an operator that reconciles it, a controller that watches it, a CLI pinned in a job image. Find it, read its pinned version from the repo, and check its supported range against the new target. A target outside the range fails when it runs, not when it renders. The constraint runs both ways.

### Inference engines

The `image` of an InferenceService in `kubernetes/apps/llmkube-system/llmkube/models/` is an inference engine: vLLM, SGLang, llama.cpp or basalt. Engines move daily or close to it, and one step can touch hundreds of files. The review answers what changes for the models served here, not what changed in the engine. Do not try to read the whole diff.

1. Find the models that run the bumped image: search `kubernetes/apps/llmkube-system/llmkube/models/` for its repository. For each one, note what the engine touches: the model and its architecture (the engine's model file, found by searching the engine source at the new revision for the model name), the layer types it is built from (attention backend, linear attention such as GDN or Mamba, MoE, vision encoder), the quantization from the `Model` (`quantization`, `format`), the GPU from its `resourceClaims`, and every flag, config field and env var the InferenceService sets.
2. List the commits between the two revisions by title: `gh api "repos/<o>/<r>/compare/<old>...<new>" --jq '.commits[] | .sha[0:9] + " " + (.commit.message | split("\n")[0])'`. Pick the ones whose title names one of those models, layers, quantizations, GPUs or flags, and the ones that change the CLI, the config or the base image. Read those PRs with `gh pr view`. To find a change the titles hide, list the changed paths with the same compare call and `--jq '.files[].filename'` and match them against the model's files.
3. Commits outside that scope are out of scope, not unverified. Do not read them, and do not report them except for a removed or renamed flag or env var that the manifest sets.

The update is unverified only when the scoped part cannot be established: the image revision labels are missing, or the compare and the picked PRs cannot be read.

## Exposure here

The question is whether anything here depends on what changed. Search `kubernetes/` for:

- a label key or value: `matchLabels` and `selector` fields of monitors, network policies and disruption budgets, label matchers in PromQL rules and dashboards;
- a resource name: route backends, `<name>.<namespace>.svc.cluster.local`, Flux `dependsOn` and `healthChecks`;
- a value, flag or CRD field: HelmRelease `values`, `valuesFrom`, `postRenderers`, kustomize patches, and the custom resources other apps create from the dependency's CRDs.

An app configured through its own UI keeps that configuration on its volume, not in git: a search here proves nothing about it.

Before prescribing a rename or new value, confirm it from the upstream PR's diff or the chart's template at the new tag. Without that, make it a check to do after the merge rather than an edit.

## Intentional here, never flag

- `metadata.namespace` absent on a HelmRelease or Kustomization: `ks.yaml` sets `targetNamespace`.
- CNPG clusters carrying a permanent `bootstrap.recovery` block.
- `# renovate:` annotations, digest pins, and versions Renovate manages.
- No generic GitOps, Helm or Flux best-practice notes.

## What a check proves

- Write an inference out, and only one the evidence carries. A default the release changes to a value this repository already sets explicitly changes nothing here.
- Put the evidence in the claim: the value found and the file it came from, or the source that says so.
- What the repository cannot show is not a check: say what could not be verified and what to look at after the merge.
- Upstream is not "unreadable" until both `gh` and `curl` have been tried on it: name what was tried and what came back.
- An update is unverified when what it changes cannot be established from evidence: a digest move without a cause, a version without readable release notes or a source diff, or a wrapper whose upstream went unread. An unverified update is a finding on the changed line: "what this update changes could not be established", with what was tried. It is not safe to merge without a person, whatever else the review found. For an inference engine, the scoped read in *Inference engines* is the full check: a diff too large to read whole does not make it unverified.

## The summary

A Renovate review answers one question: what changed upstream, and does it hit this repository. The reader glances at it before an automerge, so these rules override the general guidance on the take.

- **Headline**: the package and the version range, nothing else: `jellyfin 12.2 → 12.3`, or `hermes-agent v2026.9.24 rebuild` for a digest-only move.
- **Take**: Markdown sections in this order, each a heading on its own line followed by bullets, one fact per bullet. Leave out a section with nothing in it, and never state an absence anywhere ("no breaking changes", "nothing renamed", "our values are unaffected").
  - `#### Breaking` — what needs a change to keep working, with the version that introduced it and the file it hits here.
  - `#### Security` — CVEs, advisories, hardening, credential or permission changes.
  - `#### Features` — what the new version adds. Name it only when this repository could use it, with the setting and file.
  - `#### Fixes` — bugs fixed, grouped; a long list is summarised in one or two bullets.
  - `#### Rebuild` — for a digest-only move: why the digest changed, with the evidence that established it. When the cause is not established, the first bullet says so.
  - For an inference engine, `#### <model>` for each model that runs the image, in place of Features and Fixes: what changes for that model, such as speed, a fix to its architecture or quantization, a new option it could use with the flag and file, or a regression. Leave out a model that nothing touches.
- Every bullet is upstream substance. Never restate the diff (the tag, the digest, the file it sits in), never describe how Flux, Helm or the pod rolls it out, and never list what stayed the same.
- A summary of an unverified update says so in its first bullet: it cannot carry a safe-to-merge score.
- A breaking change that touches nothing here is still one bullet under Breaking, saying why it does not apply: the confidence scorer has no tools and credits only what the summary states.
- A defect this repository must fix before merging is a finding on the changed line, not only a bullet.
- Praise is empty.

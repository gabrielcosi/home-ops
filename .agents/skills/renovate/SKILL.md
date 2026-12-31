---
name: renovate
description: How to review a Renovate dependency update in this Flux repository. Covers finding the upstream, what breaks, what actuates a bump, what depends on it here, and what a check proves.
---

# Reviewing Renovate updates in home-ops

Flux reconciles `kubernetes/` from `main`: a merge rolls out within minutes. `talos/` is applied to the nodes by hand, `ansible/` and `docker/` deploy off-cluster through doco-cd. Secrets are ExternalSecrets from the `onepassword-connect` ClusterSecretStore: judge key names and mappings from the manifests.

Judge whether the update is safe to merge: what changed upstream between the old and new versions, and whether anything here depends on it.

## Finding the upstream

Read the release notes in the description first. Go upstream when they are missing, cut or only point elsewhere, and always for a major update or a jump over several versions: read every release in between.

- `gh` is not available here. Read a repository's files, tags and the diff between two versions with `fetch_repo`, an image or OCI chart with `fetch_oci`, and release notes, pull requests and vendor pages with `curl`. The run tool has no shell: no pipes, each argument is its own element.
- The changelog lives at the source, not the wrapper: an image that repackages a tool moves that tool's version too. The `org.opencontainers.image.source`, `version` and `revision` labels show what an image was built from. A label that names another version or source than the update claims is a finding.
- A chart's source is `spec.chart.spec.url` in the app's `helmrelease.yaml`. In `registry.xcd.dev/x/<host>/...` and `registry.xcd.dev/x/helm/<host>/...`, the upstream is `<host>/...`.
- Chart and app versions move separately: read the app's notes too when `appVersion` moved.
- A digest that moves under the same tag has a cause: compare `created` and the `revision` label of both digests with `crane config`. If `revision` moved, read the source diff between the two. If it did not, compare the layers with `crane manifest` to see whether the base image moved.

## What breaks

Check each release for removed or renamed values, CRD fields, environment variables and flags; a required Kubernetes, Flux, Talos or kernel version; one-way migrations; changed defaults; deprecations that became errors; new required keys; and renamed label values or resources.

- An update also moves images that appear nowhere in the diff: a chart or operator that changes its default images. Compare the chart's `values.yaml` at both versions.
- A version in the diff is a request that something else carries out: an operator, a controller, or a CLI pinned in a job image. Find it, read its pinned version here, and check that it supports the new target. A target outside its range fails when it runs, not when it renders.

## Exposure here

The question is whether anything here depends on what changed. Search `kubernetes/` for:

- a label key or value: selectors of monitors, network policies and disruption budgets, and label matchers in PromQL rules and dashboards;
- a resource name: route backends, `<name>.<namespace>.svc.cluster.local`, Flux `dependsOn` and `healthChecks`;
- a value, flag or CRD field: HelmRelease `values`, `valuesFrom`, `postRenderers`, kustomize patches, and the custom resources other apps create from the dependency's CRDs.

An app configured through its own UI keeps that configuration on its volume: a search here proves nothing about it.

Confirm a rename or new value from the upstream source at the new version before prescribing it. Without that, make it a check to do after the merge.

## Inference engines

The `image` of an InferenceService in `kubernetes/apps/llmkube-system/llmkube/models/` is an inference engine. Engines move almost daily and one step can touch hundreds of files, so review only what reaches the models served here.

1. Find the models that run the image. For each, note the architecture, attention and layer types, quantization, GPU, and every flag, config field and environment variable it sets.
2. List the commits between the two revisions by title, with `curl` on `https://api.github.com/repos/<o>/<r>/compare/<old>...<new>`. Read the ones that name one of those, or that change the CLI, the config or the base image.
3. The other commits are out of scope, not unverified. A removed or renamed flag or environment variable that a manifest sets is always in scope.

## Intentional here, never flag

- `metadata.namespace` absent on a HelmRelease or Kustomization: `ks.yaml` sets `targetNamespace`.
- CNPG clusters carrying a permanent `bootstrap.recovery` block.
- `# renovate:` annotations, digest pins, and versions Renovate manages.
- Generic GitOps, Helm or Flux best practices.

## What a check proves

- Put the evidence in the claim: the value found and its file, or the source that says so.
- Release notes that are a stub, or that defer to a later release, are no finding by themselves. Read the source diff for what this repository configures, as for an inference engine.
- An update is unverified when no source shows what it changes: a digest move without a cause, or a version with neither readable notes nor a readable source diff. That is a p1 finding on the changed line, naming what was tried.

## In kritika

The confidence scorer reads the `checked` notes, which no comment shows. There are at most ten.

- Every breaking change or upgrade step that does not apply here goes in a `checked` note, with the reason. Combine related entries. Never put it in the summary's take.
- The headline and take follow kritika's own format.

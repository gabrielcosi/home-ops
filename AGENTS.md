# AGENTS.md

Operational guide for coding agents working in this repository.

## Scope and stack

Homelab infrastructure-as-code. Work from the repo root.

- `kubernetes/` — Flux-managed cluster: `HelmRelease` with an inline `OCIRepository` chart, with reusable Kustomize Components.
- `talos/` — Talos machine-config rendering (minijinja + `talosctl`).
- `bootstrap/` — mise tasks that bring up a fresh cluster (secrets, CRDs, core apps).
- `ansible/` + `docker/` — off-cluster nodes (VPS edge). `ansible` provisions them (`mise run //ansible:install|deploy <target>`); `docker/` holds their Compose stacks, deployed by doco-cd (compose-GitOps), not Flux.

## Tooling

- mise tasks are the entrypoint, in monorepo mode: `ansible/`, `bootstrap/`, `kubernetes/`, and `talos/` each have a `mise.toml`, and `mise tasks --all` lists every task. Prefer tasks over their underlying commands. After the user approves a mutating op, answer the task confirmation with `mise --yes run //<dir>:<task> ...` rather than bypassing the task.
- `flate` validates Kubernetes manifests — it renders the full Flux pipeline with bundled helm/kustomize/source SDKs (no `helm`/`kustomize`/`flux` binaries).
- `talosctl` for Talos machine config, via `mise run //talos:<task>` (render/validate/apply); `op` (1Password CLI) for secret material.
- Cluster reads use read-only `kubectl` (`get`/`describe`/`logs`).
- Outline wiki via `outline-mcp` tools — for a `https://docs.xcd.dev/` link use `outline-mcp_fetch` (`resource: "document"`); search with `outline-mcp_list_documents`.
- Self-hosted Forgejo (`git.xcd.dev`) via the `fjo` CLI, not WebFetch (auth-gated): for any `git.xcd.dev/<owner>/<repo>` link use e.g. `fjo pr view <n> -R <owner>/<repo>`, or pass the link itself. Read-only subcommands by default.

## Safety — read/validate-only by default

Never run commands that change live infrastructure or cluster state. If recovery genuinely needs one, ask for explicit permission first in the same conversation.

Forbidden:

- `//bootstrap:cluster` and its hidden stages
- Live-mutating `//kubernetes` tasks: `apply-ks`, `delete-ks`, `sync`, `prune-pods`, `browse-pvc`, `debug-node`, `maintenance`
- Mutating `//talos` tasks: `apply-node`, `reboot-node`, `reset-node`, `shutdown-node`, `upgrade-node`, `upgrade-k8s`

Allowed (non-mutating): `flate test|build|diff`, `mise run //kubernetes:view-secret`, `mise run //kubernetes:render-local-ks`, read-only `kubectl` diagnostics.

## Validate changes — `flate`, from repo root

flate renders what Flux applies (Kustomizations + HelmReleases + `postBuild` substitutions + components + OCI/Helm/Git sources).

- Whole tree (PASS/FAIL per object, non-zero exit on failure): `flate test all --path ./kubernetes/apps`
- Change vs a baseline branch (git-to-git, not the live cluster): `flate diff all --path ./kubernetes/apps --base main`
- Render one namespace, charts included: `flate build all --path ./kubernetes/apps -n <ns>`

kritika reviews every PR, with `flate` installed to render its Flux changes; on Renovate's it follows `.agents/skills/renovate/SKILL.md` and its confidence score gates automerge through the `Kritika / Review` check. Its repository settings live in `.kritika.yaml`.

## Conventions

### Files & YAML

- 2-space indent (YAML, HCL, TOML); one resource type per file where practical; no trailing whitespace.
- Filenames: no hyphens, at most 22 characters including the extension. Default to the lowercased kind, singular even when the file holds several objects (`externalsecret.yaml`, `trafficpolicy.yaml`).
- Where the kind is unwieldy use a short token (`pool.yaml`, `l3.yaml`, `talos.yaml`); in a collection directory name by subject instead (`dashboards/dcgm.yaml`, `netpols/cidrgroup.yaml`). Keep related objects together rather than splitting one kind per file (`vmauth.yaml` holds its `VMUser`s).
- Key order `apiVersion`, `kind`, `metadata`, `spec`. Explicit `namespace` on namespaced objects. Quote values YAML may coerce (bools, numbers, durations, IDs).

### Comments

- No explanatory or justification comments in manifests, templates, HCL or task files. The reason goes in the commit body. Functional comments stay: `# renovate:` annotations and tool directives.
- One exception: a workaround or interim choice that waits on upstream gets a one-line comment on the line it affects. The comment names what it waits for and links the issue, PR or release, e.g. `# single replica until https://github.com/<org>/<repo>/issues/<n>`. Remove the workaround and its comment when that lands.
- In code, prefer self-explanatory names over comments. Comment only a non-obvious constraint (e.g. why a secret goes through stdin). No design history and no comments that restate the code.
- Keep the user's existing comments.

### Flux

- App shape: `kubernetes/apps/<group>/<app>` with a `ks.yaml` (Flux `Kustomization`) and an `app/` dir (`HelmRelease` + manifests). Apps use HelmReleases, not kustomize `helmCharts` inflation.
- Reusable Kopiur/dragonfly/alert behaviour attaches via `components` at the `ks.yaml` layer, parameterized with `postBuild.substitute`.

### Secrets

- Never commit plaintext secrets. Use `ExternalSecret` (`secretStoreRef` → the `onepassword-connect` `ClusterSecretStore`). `op://` paths live only in bootstrap/talos templates, not app manifests.

### Renovate & git hygiene

- Pin every version explicitly — chart tags (`HelmRelease` `spec.chart.spec.ref`), container image tags, tool/provider versions; no floating tags or ranges. Renovate proposes the bumps.
- Small, low-risk changes go straight to `main`. Big or infra changes go through a Forgejo PR, merged in Forgejo, never by pushing to `main`.
- Never push a branch or open a PR without the user's explicit approval for that PR.
- Apply a `talos/` change to the nodes from its PR branch before the PR merges, so `main` only carries config that is live.
- Committing is fine unprompted; **pushing is not**. Never `git push` (or force-push) without the user's explicit say-so in the same conversation — approval for one push does not carry to the next.
- Preserve `# renovate:` annotations; don't bump chart/provider/image versions unless asked.
- Keep edits scoped to the request; don't reformat unrelated files.

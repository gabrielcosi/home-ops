# AGENTS.md

Guide for coding agents in this repository.

## Scope

Homelab infrastructure-as-code. Work from the repo root.

- `kubernetes/`: Flux-managed cluster, HelmReleases with inline `OCIRepository` charts and reusable Kustomize Components.
- `talos/`: Talos machine config, rendered with minijinja and `talosctl`.
- `bootstrap/`: mise tasks that bring up a fresh cluster.
- `ansible/` + `docker/`: off-cluster nodes (VPS edge). `ansible` provisions them (`mise run //ansible:install|deploy <target>`); doco-cd deploys the `docker/` Compose stacks, not Flux.

## Tooling

- mise tasks are the entrypoint (`mise tasks --all`); prefer them over raw commands. After the user approves a mutating task, answer its prompt with `mise --yes run //<dir>:<task>`.
- `flate` renders and validates the Flux tree; no `helm`/`kustomize`/`flux` binaries needed.
- `op` (1Password CLI) holds secret material.
- `kubectl` and `talosctl` default to read-only credentials. Privileged tasks fetch admin credentials from 1Password for each run; use `//talos:admin` or `//kubernetes:admin` for approved changes.
- When the user grants temporary access with `//kubernetes:grant-access <namespaces|all> <hours>`, use its kubeconfig in `.kube/` for the approved work; never use its pod or exec rights to read Secrets or to act as another ServiceAccount.
- Commands that print configs or secrets, such as `get mc` or `get secret -o yaml`, run only when the user asks, in a separate Rex block (`rex run --wait -- …`).
- If the read-only identity hits Forbidden on a new operator's resources, add its API group to the reader ClusterRole in the same change.
- Metrics, logs and firing alerts: use the `vmetrics-mcp` and `vlogs-mcp` tools, not a port-forward.
- Outline wiki (`docs.xcd.dev`): use the `outline-mcp` tools.
- Forgejo (`git.xcd.dev`): use the `fjo` CLI, read-only by default, not WebFetch.

## Safety

Never change live infrastructure or cluster state. If recovery needs it, ask for explicit permission first.

Forbidden:

- `//bootstrap:cluster` and its stages
- `//kubernetes`: `admin`, `apply-ks`, `delete-ks`, `sync`, `prune-pods`, `browse-pvc`, `debug-node`, `maintenance`, `view-secret`, `revoke-access`
- `//talos`: `admin`, `apply-node`, `reboot-node`, `reset-node`, `shutdown-node`, `upgrade-node`, `upgrade-k8s`
- Credential tasks: `//kubernetes:gen-kubeconfig`, `//kubernetes:grant-access`, `//talos:gen-talosconfig`

Allowed: `flate test|build|diff`, `//kubernetes:render-local-ks`, `//talos:render-config`, `//talos:validate`, `//talos:apply-node <node> --dry-run`, `//kubernetes:list-access`, read-only `kubectl`.

## Validate with `flate`

- Whole tree: `flate test all --path ./kubernetes/apps`
- Against main: `flate diff all --path ./kubernetes/apps --base main`
- One namespace: `flate build all --path ./kubernetes/apps -n <ns>`

kritika reviews every PR with `flate`; for Renovate PRs it follows `.agents/skills/renovate/SKILL.md` and gates automerge. Settings: `.kritika.yaml`.

## Conventions

### Files & YAML

- 2-space indent; one resource type per file where practical; no trailing whitespace.
- Filenames: no hyphens, at most 22 characters, named after the lowercased singular kind (`externalsecret.yaml`), or a short token or subject where that reads better (`pool.yaml`, `dashboards/dcgm.yaml`). Keep related objects together.
- Key order `apiVersion`, `kind`, `metadata`, `spec`. Explicit `namespace` on namespaced objects. Quote values YAML may coerce.

### Comments

- No explanatory comments in manifests, templates, HCL or task files; the reason goes in the commit body. Keep `# renovate:` annotations and tool directives.
- Exception: a workaround waiting on upstream gets a one-line comment linking the issue, e.g. `# single replica until <issue>`. Remove both when it lands.
- In code, prefer clear names; comment only non-obvious constraints. Keep the user's existing comments.

### Flux

- App shape: `kubernetes/apps/<group>/<app>/ks.yaml` plus `app/` (HelmRelease + manifests). No kustomize `helmCharts`.
- Shared behaviour attaches as `components` in `ks.yaml`, parameterized with `postBuild.substitute`.

### Secrets

- No plaintext secrets. Use `ExternalSecret` with the `onepassword-connect` `ClusterSecretStore`. `op://` paths only in bootstrap/talos templates.

### Renovate & git

- Pin every version (charts, images, tools); Renovate proposes bumps. Keep `# renovate:` annotations; don't bump unless asked.
- Small, low-risk changes go to `main`; big or infra changes go through a Forgejo PR, merged in Forgejo.
- Apply a `talos/` change to the nodes from its PR branch before merging.
- Commit freely, but never push or open a PR without the user's explicit approval each time.
- Keep edits scoped; don't reformat unrelated files.

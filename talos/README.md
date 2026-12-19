# Talos

This directory holds the [Talos Linux](https://www.talos.dev) machine configuration for the cluster. Patches of several YAML documents build the configuration in layers. Nothing applies this directory automatically. Tasks render the configuration on demand, and `talosctl` pushes it to the nodes.

## Layout

| Path                            | Purpose                                                      |
| ------------------------------- | ------------------------------------------------------------ |
| `cluster.yaml.j2`               | Documents applied to every node                              |
| `controlplane.yaml.j2`          | Control-plane-only documents, including `machine.type`       |
| `workers.yaml.j2`               | Worker-only documents, including `machine.type`              |
| `networking/<role>.yaml.j2`     | Network documents for each role                              |
| `nodes/<role>/<node>.yaml.j2`   | Per-node documents                                           |
| `schematic.yaml.j2`             | Shared [Image Factory](https://factory.talos.dev) schematic  |
| `schematics/<node>.yaml.j2`     | Optional per-node schematic override                         |
| `mise.toml`                     | Tasks (`mise run //talos:...`)                               |

## Rendering

`mise run //talos:render-config <node>` builds the final machine configuration in four layers:

```
talosctl machineconfig patch <(cluster.yaml.j2) \
    -p @<(controlplane.yaml.j2 | workers.yaml.j2) \
    -p @<(networking/<role>.yaml.j2) \
    -p @<(nodes/<role>/<node>.yaml.j2)
```

Each layer passes through `minijinja-cli` (strict Jinja templating) and `op inject` before `talosctl` merges the layers. `talosctl` merges each later patch into the earlier layers with a strategic merge. It deep-merges documents that have the same kind and name, and it appends new documents.

The directory of a node file is the single source of truth for the role of the node. The task chooses the role and networking patches from the `nodes/<role>/` directory that contains the node file.

This repository holds no secrets. The 1Password document `talos` in the `k8s` vault holds the secrets bundle that `talosctl gen secrets` writes. The task passes it to the cluster and role templates as their context, and the templates read its values by key path, for example `{{ certs.os.crt }}`. The private registry credentials stay an `op://` reference that `op inject` resolves.

## Schematics

The schematic defines the Image Factory build: the system extensions, the kernel arguments and the early network configuration. The hidden `//talos:schematic-id` task sends the schematic to the factory with a POST request. The factory returns an ID that it derives from the content. The templates put this ID in the installer image of the `UnattendedInstallConfig` document. The `download-image` and `upgrade-node` tasks use the same ID.

The task resolves the schematic for each node. If `schematics/<node>.yaml.j2` exists, the task uses it. If not, the task uses the shared `schematic.yaml.j2`. An override is a complete file, not a list of differences.

The schematic embeds the node's `networking/<role>.yaml.j2` as early configuration, so the bond is up before the machine configuration arrives. A change to the networking patch therefore changes the schematic ID and the installer image.

## Gotchas

- `machine.ca` merges as one unit of certificate and key. A patch that supplies only `key` blanks `crt`. For this reason, `controlplane.yaml.j2` repeats the `crt` reference next to the key.
- The secrets bundle holds certificates and keys as base64, the old v1alpha1 format, but the CA and service account documents take PEM. The YAML `!!binary` tag decodes the base64 when `talosctl` parses the patch.
- If a template names a bundle key that does not exist, the `minijinja-cli` error prints the first 100 characters of the secret values near that line. Run `mise run //talos:validate`, which uses a generated bundle, before the first real render of a template change.

## Common tasks

```sh
mise run //talos:render-config <node>        # render a node's full machine config to stdout
mise run //talos:apply-node <node>           # render and apply (talosctl apply-config)
mise run //talos:upgrade-node <node>         # upgrade Talos using the node's schematic image
mise run //talos:upgrade-k8s <version>       # upgrade Kubernetes across the cluster
mise run //talos:validate                    # validate every node's config with a generated secrets bundle
mise run //talos:download-image <version>    # fetch a metal ISO from the Image Factory
mise run //talos:gen-talosconfig             # write a talosconfig from the secrets bundle
```

A control plane node's rendered configuration contains the whole bundle, so it can rebuild the document:

```sh
mise run //talos:render-config <node> | talosctl gen secrets --from-controlplane-config /dev/stdin -o -
```

After a refactor of these templates, compare the rendered output of every node before and after. Then make sure that `render-config <node> | talosctl -n <node> apply-config -f /dev/stdin --dry-run` reports "No changes." on every node.

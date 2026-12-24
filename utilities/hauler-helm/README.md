# Air-gapped Anchore Enterprise with Hauler + Helm

This example shows how to install the [Anchore Enterprise Helm chart](https://github.com/anchore/anchore-charts/tree/master/stable/enterprise) on an air-gapped (disconnected) Kubernetes cluster using [Hauler](https://docs.hauler.dev/).

Hauler packs the chart and every image it deploys into one portable archive. On the disconnected side, Hauler either pushes that content into the registry your cluster already uses, or serves it from a registry of its own. Helm then installs the chart from that registry as an OCI artifact.

It is the Kubernetes counterpart of [`../hauler-docker-compose`](../hauler-docker-compose/).

> [!IMPORTANT]
> Like everything in this repository, this example is **unmaintained and provided "AS IS"**. It isn't an officially supported Anchore deployment method. Review and test it in a non-production environment first.

> [!WARNING]
> **The Anchore chart changes often.** This example was last tested with **chart 4.7.0 (Anchore Enterprise v6.4.0)**, Hauler v2.0.2, Helm v4.2.2 and Kubernetes v1.34.
>
> - Images are not hardcoded. They are discovered from whichever chart version you bundle, so new image versions and digests are picked up automatically.
> - **Value keys are not.** `values-airgap.yaml` uses keys that the chart can rename or move in any release (they're marked `[chart-version-specific]`). Before you bump `CHART_VERSION`, read the [chart release notes](https://github.com/anchore/anchore-charts/tree/master/stable/enterprise) and the [Anchore Kubernetes upgrade docs](https://docs.anchore.com/current/docs/upgrade/), and diff the chart defaults that `--prep` saves (see [Upgrading](#upgrading)).
> - Chart and Enterprise upgrades can include database migrations. **Back up PostgreSQL before every upgrade.**

---

## How it works

```
 LOW SIDE (internet)                                  HIGH SIDE (air-gapped)
 ───────────────────                                  ──────────────────────
 ./airgap.sh --prep                                   ./airgap.sh --deploy
  ├─ helm pull enterprise --version $CHART_VERSION     ├─ hauler store load
  ├─ helm template (values-discovery + values-airgap)  ├─ copy:  hauler store copy → your registry
  │     └─ list every image the chart deploys          │  serve: hauler store serve registry
  ├─ hauler store add chart                            ├─ namespace, license + pull secrets
  ├─ hauler store add image  (each discovered image)   ├─ write values-generated.yaml
  ├─ hauler store save                                 ├─ helm upgrade --install oci://<registry>/hauler/enterprise
  └─ tar  ──►  bundles/*-deploy-bundle.tar.gz  ─────►  └─ wait for rollout
                          transfer media
```

The chart pins Anchore images **by digest**, so the mirror has to contain exactly those manifests. `--prep` therefore keeps digest-pinned images as full multi-arch indexes (filtering them to one platform would change their digest). On the high side the only thing that changes is the registry host: `global.imageRegistryHost` (and `ui-redis.image.registry` for the Redis subchart) points at your mirror. Repositories, tags and digests stay as the chart ships them.

### What's in this directory

| File | Purpose |
|---|---|
| `airgap.sh` | Helper with `--prep`, `--deploy`, `--status` and `--uninstall` modes |
| `versions.env` | **The place to change versions and site settings**: chart version, namespace, release name, registry mode and address |
| `values-airgap.yaml` | Your chart overrides (no secrets). Used on both sides: on the low side to decide which images to bundle, on the high side for the install |
| `values-discovery.yaml` | Dummy database values that let the chart render on the low side. Never deployed |
| `.gitignore` | Keeps your license, secrets, Hauler store and bundles out of git |

Files created at run time (all git-ignored): `bundles/` (chart, store export, image list, chart defaults, bundle), `hauler-store/`, `.airgap-config` and `values-generated.yaml` (secrets, mode 600), and in serve mode `hauler-registry/`, `.hauler-registry.pid` and `.hauler-registry.log`.

### Images bundled (chart 4.7.0)

| Image | Notes |
|---|---|
| `docker.io/anchore/enterprise@sha256:…` | All Anchore services, plus upgrade/hook jobs |
| `docker.io/anchore/enterprise-ui@sha256:…` | UI |
| `docker.io/library/redis:7.4.6` | UI session store (Bitnami `redis` subchart, `ui-redis`) |
| `docker.io/bitnamilegacy/kubectl:1.30` | Scale-down step of the upgrade job |

The exact list for the version you bundle is written to `bundles/images-<chart version>.txt`. For chart 4.7.0 the bundle is about 2 GB (the Anchore images are bundled for both amd64 and arm64; see [Choosing versions](#choosing-versions)).

---

## Prerequisites

**Both sides**

- Linux host with bash, `tar`, and [`hauler`](https://docs.hauler.dev/docs/intro/install) on `PATH`
- [`helm`](https://helm.sh/docs/intro/install/) v3.13 or later (OCI `--plain-http` support). v4 works.

**Low side only**

- Internet access to `charts.anchore.io` and Docker Hub
- Your Anchore Enterprise `license.yaml`
- No Docker daemon or Docker Hub login is needed. The chart's images are public.

**High side only**

- `kubectl` with a context for the target cluster, and permission to create a namespace, secrets and the chart's resources
- A Kubernetes version within the chart's `kubeVersion` range (`helm show chart bundles/enterprise-<version>.tgz`)
- **An external PostgreSQL database.** The chart doesn't deploy one. Use PostgreSQL 13 or later with the **`pg_cron` extension available** (in `shared_preload_libraries`); see the [Anchore database requirements](https://docs.anchore.com/current/docs/deployment/). Create an empty database and a user that owns it. It must be reachable from the pods.
- A registry your nodes can pull from:
  - **copy mode (default, recommended):** an existing registry such as Harbor, Artifactory, Nexus or Quay that the nodes already trust, plus credentials that can push to it
  - **serve mode:** a host whose port `REGISTRY_PORT` the nodes can reach, plus per-node container runtime configuration (see [Serve mode](#serve-mode-node-configuration))
- Disk space for the bundle, the extracted store and (serve mode) the served copy: plan for about 3× the bundle size

---

## Step 1: Prepare the bundle (low side)

```bash
git clone https://github.com/anchore/anchore-examples.git
cd anchore-examples/utilities/hauler-helm

cp /path/to/license.yaml .
$EDITOR versions.env          # CHART_VERSION, REGISTRY_MODE, TARGET_REGISTRY, ...
$EDITOR values-airgap.yaml    # ingress, resources, anything that adds images

./airgap.sh --prep
```

`--prep` does the following:

1. Prompts you to confirm `CHART_VERSION`, then checks `charts.anchore.io` for a newer chart and warns if you're behind. This check is informational and never stops the run.
2. Downloads the chart to `bundles/enterprise-<version>.tgz` and saves its default values to `bundles/enterprise-<version>-default-values.yaml`.
3. Renders the chart with `values-discovery.yaml` + `values-airgap.yaml` and writes every image reference to `bundles/images-<version>.txt`.
4. Starts a fresh `./hauler-store` and adds the chart and each image to it.
5. Saves the store to `bundles/anchore-enterprise-helm-<version>-store.tar.zst`, then packs it with `airgap.sh`, `versions.env`, the values files, `license.yaml`, the image list and the chart defaults into `bundles/anchore-enterprise-helm-<version>-deploy-bundle.tar.gz`.
6. Prints the bundle path, size and SHA-256.

> [!NOTE]
> **Why not `hauler store add chart --add-images`?** For chart 4.7.0 it also scans the vendored Bitnami Redis subchart's own defaults, tries to pull an image tag that no longer exists on Docker Hub, and aborts. It also can't see your `values-airgap.yaml`. Rendering with `helm template` lists exactly the images you'll deploy.

`hauler store save` prints a `compatibility warning... docker... specify platform` for the multi-arch Anchore images. It only matters if you `docker load` the archive directly, which this workflow never does, so you can ignore it.

`license.yaml` is **not** put inside the Hauler store, because in copy mode the whole store is pushed to a shared registry. It travels only in the outer `.tar.gz`.

## Step 2: Transfer

Copy these to the high-side host through your approved transfer process:

- `bundles/anchore-enterprise-helm-<version>-deploy-bundle.tar.gz`
- The `hauler`, `helm` and `kubectl` binaries, if the high side doesn't have them
- (Optional) `anchorectl`, for the feed import in Step 4

On the high side:

```bash
mkdir -p ~/anchore-airgap/bundles && cd ~/anchore-airgap
mv /media/transfer/anchore-enterprise-helm-4.7.0-deploy-bundle.tar.gz bundles/
sha256sum bundles/*.tar.gz      # compare with the value printed by --prep

# Get the script and settings out of the bundle
tar -xzf bundles/anchore-enterprise-helm-4.7.0-deploy-bundle.tar.gz airgap.sh versions.env values-airgap.yaml
```

Review `versions.env` for this site (especially `REGISTRY_MODE`, `TARGET_REGISTRY` / `SERVE_HOST`, `NAMESPACE`). `--deploy` extracts the rest of the bundle without overwriting files you have already edited.

## Step 3: Deploy (high side)

Make sure `kubectl config current-context` points at the target cluster, then:

```bash
./airgap.sh --deploy
```

`--deploy` prompts for anything it doesn't already have and saves it to `.airgap-config` (mode 600):

| Setting | Notes |
|---|---|
| `ANCHORE_ADMIN_PASSWORD` | Initial `admin` password. Only used when the admin user is first created. Can't contain `"`, `'` or `\` |
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD` | Your external PostgreSQL. `DB_PASSWORD` can't contain `"`, `'` or `\` |
| `REGISTRY_USERNAME`, `REGISTRY_PASSWORD` | Copy mode only. Used to push, for Helm's chart pull, and for the `anchore-enterprise-pullcreds` pull secret. Leave empty for anonymous |
| `UI_REDIS_PASSWORD` | Generated automatically |

For unattended runs, set these as environment variables (or write `.airgap-config` yourself) and run with no terminal attached.

Then it:

1. Uses `bundles/*-store.tar.zst` if present, otherwise extracts the bundle.
2. Loads it into `./hauler-store`.
3. Publishes it:
   - **copy:** logs Hauler and Helm in to the registry (if you gave credentials) and runs `hauler store copy registry://$TARGET_REGISTRY`. Images land at `$TARGET_REGISTRY/anchore/enterprise@sha256:…` and so on, and the chart at `oci://$TARGET_REGISTRY/hauler/enterprise:<version>`.
   - **serve:** starts `hauler store serve registry` on `REGISTRY_PORT` in the background and waits for it.
4. Creates the namespace, the `anchore-enterprise-license` secret from `license.yaml` and, if you gave credentials, the pull secret. These steps are idempotent.
5. Writes `values-generated.yaml` (mode 600) with the mirror registry, database settings and passwords.
6. Runs `helm template` as a dry run, then `helm upgrade --install $RELEASE_NAME oci://<registry>/hauler/enterprise --version $CHART_VERSION -f values-airgap.yaml -f values-generated.yaml`.
7. Waits for every deployment to roll out, then prints the image mapping and the images actually running.

If it fails in serve mode, it stops the Hauler registry it started, so you can re-run without a port conflict. Re-running `--deploy` is safe: it's a `helm upgrade`.

To reach the services for a quick check:

```bash
kubectl -n anchore port-forward svc/anchore-enterprise-api 8228:8228   # http://localhost:8228/health
kubectl -n anchore port-forward svc/anchore-enterprise-ui  8080:80     # http://localhost:8080 (admin / ANCHORE_ADMIN_PASSWORD)
```

For real use, configure `ingress` or service types in `values-airgap.yaml`.

### Serve mode: node configuration

`hauler store serve registry` serves plain HTTP unless you set `SERVE_TLS_CERT`/`SERVE_TLS_KEY`. Either way, the **container runtime on every node** must be told about it. Kubernetes can't do this for you. Set `SERVE_HOST` to the name or IP the nodes use to reach this host.

**containerd 1.7+/2.x** (most distributions): on every node, create `/etc/containerd/certs.d/<SERVE_HOST>:<REGISTRY_PORT>/hosts.toml`. Make sure the containerd config sets `config_path = "/etc/containerd/certs.d"` (the default in containerd 2.x).

```toml
# /etc/containerd/certs.d/hauler.example.internal:5000/hosts.toml
server = "http://hauler.example.internal:5000"

[host."http://hauler.example.internal:5000"]
  capabilities = ["pull", "resolve"]
  # with TLS and a private CA instead:
  # ca = "/etc/pki/hauler-ca.crt"
```

**RKE2 / k3s:** on every node, add the registry to `/etc/rancher/rke2/registries.yaml` (or `/etc/rancher/k3s/registries.yaml`) and restart the service:

```yaml
mirrors:
  "hauler.example.internal:5000":
    endpoint:
      - "http://hauler.example.internal:5000"
```

The served registry has no authentication and runs only as long as its background process. For anything long-lived, prefer copy mode into a managed registry.

## Step 4: Import vulnerability feeds (required)

> [!WARNING]
> **The bundle contains the chart and images only, not vulnerability data.** The deployment can't produce meaningful scan results until you import feed data.

`values-airgap.yaml` turns off automatic feed sync (`anchoreConfig.data_syncer.auto_sync_enabled: false`) because the cluster can't reach Anchore's feed service. Use the `anchorectl` air-gapped feed workflow: download feeds on a connected host, transfer them, and import them on the high side:

```bash
# Connected host
anchorectl airgap feed download -l /path/to/license.yaml
#   or: anchorectl airgap feed download -k $API_KEY

# High side: import per the docs below, then confirm
anchorectl system status
```

Full procedure: <https://docs.anchore.com/current/docs/configuration/feeds/air_gapped/>

The deployment is scan-ready only after `anchorectl system status` reports all feeds as synced. Repeat the import regularly to keep vulnerability data current.

---

## Day-2 operations

```bash
./airgap.sh --status                # helm status + pods (+ served registry PID)
./airgap.sh --uninstall             # helm uninstall; stop a served registry
./airgap.sh --uninstall --purge     # also delete the namespace (license + pull secrets)
```

`--uninstall` never touches your PostgreSQL database. Reinstalling against the same database keeps your data. Drop and recreate the database yourself if you want a clean start.

In serve mode, the cluster keeps pulling from the Hauler registry whenever a pod is rescheduled onto a node that doesn't have the image cached. Keep it running (re-run `--deploy` after a host reboot), or switch to copy mode.

### Upgrading

1. **Low side:** find the new chart version (`--prep` tells you if you're behind), then set `CHART_VERSION` in `versions.env` and run `./airgap.sh --prep`.
2. **Diff the chart defaults** before you transfer anything:

   ```bash
   diff bundles/enterprise-4.7.0-default-values.yaml bundles/enterprise-<new>-default-values.yaml
   ```

   Update `values-airgap.yaml` if any key it sets has been renamed, moved or removed. Look especially at the `[chart-version-specific]` keys. If you changed it, re-run `--prep`.
3. Read the chart release notes and the [Anchore upgrade docs](https://docs.anchore.com/current/docs/upgrade/) for the target Enterprise version. **Back up the database.**
4. Transfer the new bundle. On the high side, put it in `bundles/`, update `CHART_VERSION` in `versions.env`, and run `./airgap.sh --deploy`. It runs `helm upgrade` on the existing release; keep the same `RELEASE_NAME` and `NAMESPACE`. The chart's upgrade job runs the database migration.

Images from the previous version stay in your registry. Clean them up with your registry's own tools once the upgrade is done.

---

## Choosing versions

Everything is set in `versions.env`. An environment variable with the same name overrides the file, e.g. `CHART_VERSION=4.7.0 ./airgap.sh --prep`.

| Variable | Default | Used for |
|---|---|---|
| `CHART_VERSION` | `4.7.0` | Chart to bundle and install. Image versions follow from it. **Use the same value on both sides** |
| `CHART_REPO` | `https://charts.anchore.io` | Where `--prep` downloads the chart |
| `APP_VERSION` | `v6.4.0` | Informational; `--prep` warns if it doesn't match the chart's `appVersion` |
| `KUBE_VERSION` | `v1.34.0` | Kubernetes version used when rendering the chart on the low side; set to your cluster's |
| `PLATFORM` | `linux/amd64` | Platform for **tag**-referenced images (Redis, kubectl). Digest-pinned Anchore images are always bundled with all platforms. Set to `""` to bundle every platform for everything |
| `NAMESPACE`, `RELEASE_NAME` | `anchore`, `anchore` | Helm release location |
| `REGISTRY_MODE` | `copy` | `copy` or `serve` |
| `TARGET_REGISTRY` | `registry.example.internal/anchore-mirror` | copy mode: registry host and optional path prefix |
| `SERVE_HOST`, `REGISTRY_PORT` | `hauler.example.internal`, `5000` | serve mode: address the nodes use to reach the Hauler registry |
| `SERVE_TLS_CERT`, `SERVE_TLS_KEY` | empty | serve mode: serve over HTTPS |
| `REGISTRY_PLAIN_HTTP`, `REGISTRY_INSECURE` | `false` | copy mode: registry is HTTP-only / has an untrusted certificate (affects Hauler and Helm on this host only) |
| `PULL_SECRET_NAME` | `anchore-enterprise-pullcreds` | Must match `imagePullSecretName` in `values-airgap.yaml` |

To see which chart versions exist and which Enterprise version each one deploys:

```bash
helm repo add anchore https://charts.anchore.io && helm search repo anchore/enterprise --versions | head
```

---

## Adapting to your environment

**Turning on optional components.** Anything you enable in `values-airgap.yaml` before `--prep` is rendered on the low side, so its images are bundled automatically. Examples: `prometheus.chartEnabled` (its subchart images also need `prometheus.*.image.registry` set to your mirror, because `global.imageRegistryHost` doesn't reach subcharts), or `initContainers` / `extraInitContainers` (their images are used exactly as written, so write them with your mirror's host and add the upstream reference to the bundle yourself, e.g. with an extra `hauler store add image` line).

**Database TLS, ingress, resources, encryption.** These are all chart values. Add them to `values-airgap.yaml` (merge them into the existing `anchoreConfig:` block rather than adding a second one). Certificates go in the secret named by `certStoreSecretName`, which you create yourself.

**Secrets from a secrets manager.** `values-generated.yaml` puts passwords into the Helm release. If you'd rather manage Kubernetes secrets yourself, set `useExistingSecrets: true` and the `existingSecretName` / `ui.existingSecretName` secrets the chart documents, and remove the corresponding keys from `write_generated_values` in `airgap.sh`.

**Pushing without this script.** The store is ordinary Hauler content, so you can do the high-side steps by hand:

```bash
hauler store load --filename bundles/anchore-enterprise-helm-4.7.0-store.tar.zst --store ./hauler-store
hauler login harbor.example.internal -u <user> --password-stdin < /path/to/password-file
hauler store copy registry://harbor.example.internal/anchore-mirror --store ./hauler-store
helm upgrade --install anchore oci://harbor.example.internal/anchore-mirror/hauler/enterprise --version 4.7.0 \
  -n anchore -f values-airgap.yaml \
  --set global.imageRegistryHost=harbor.example.internal/anchore-mirror \
  --set ui-redis.image.registry=harbor.example.internal/anchore-mirror \
  --set postgresql.externalEndpoint=... # plus the other database/admin values
```

---

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `--prep`: `Error: ... postgresql.externalEndpoint is required` | `values-discovery.yaml` is missing or wasn't passed. It must sit next to `airgap.sh` |
| `--prep` warns an expected image wasn't rendered | The chart changed how it references that image, or `values-airgap.yaml` disables it. Check `bundles/images-<version>.txt` against the chart defaults |
| Pods `ImagePullBackOff` with `manifest unknown` for an `@sha256:` image | The image was bundled with a single platform, so its digest changed. Don't filter digest-pinned images by platform (the script doesn't). Re-run `--prep` with an unmodified `airgap.sh` |
| Pods `ImagePullBackOff` with `http: server gave HTTP response to HTTPS client` | Nodes don't trust the registry for HTTP. Configure containerd / `registries.yaml` on every node (see [Serve mode](#serve-mode-node-configuration)) |
| Pods `ImagePullBackOff` with `unauthorized` | The pull secret is missing or wrong. Re-run `--deploy` with `REGISTRY_USERNAME`/`REGISTRY_PASSWORD`, or allow anonymous pulls on the project |
| `ui-redis` pod pulls `.../redis:7.4.6` and fails | `ui-redis.image.repository` must be `library/redis`, which is where Hauler stores Docker Hub official images. Keep that line in `values-airgap.yaml` |
| Helm: `failed to do request ... http: server gave HTTP response to HTTPS client` | Set `REGISTRY_PLAIN_HTTP=true` (copy mode). Serve mode without TLS sets `--plain-http` automatically |
| `--deploy` can't find the bundle | Filenames are derived from `CHART_VERSION`. Make sure it matches the version used for `--prep` |
| Anchore pods crash-loop on database errors | `DB_HOST` isn't reachable from pods, the user can't create objects in `DB_NAME`, or `pg_cron` isn't in `shared_preload_libraries` |
| Re-running `--deploy` fails with `pre-upgrade hooks failed` and the upgrade job logs `anchore table not found` | The first install never initialized the database (for example, services crash-looped), so there's nothing to upgrade. Run `./airgap.sh --uninstall --purge`, drop and recreate the empty database, fix the cause, and deploy again |
| Services crash-loop with a YAML `ParserError` near `default_admin_password` | The admin password contains `"` or `\`. The script now rejects those; change the password, then do a clean reinstall as above |
| Services healthy but scans show no vulnerabilities | Feeds haven't been imported. See [Step 4](#step-4-import-vulnerability-feeds-required) |

Logs: `kubectl -n anchore logs deploy/anchore-enterprise-api` (likewise `-catalog`, `-policy`, `-datasyncer`, `-ui`). Hook and upgrade jobs: `kubectl -n anchore get jobs`.

---

## Security notes

- `.airgap-config` and `values-generated.yaml` hold plaintext secrets (mode 600). Don't commit them; the included `.gitignore` excludes them. Delete them after deployment, or use your own secrets management for long-lived production use.
- Passwords in `values-generated.yaml` end up in the Helm release secret in the cluster. Restrict who can read secrets in the namespace.
- `license.yaml` is inside the deploy bundle (not the Hauler store). Handle the bundle as sensitive.
- The Hauler-served registry (serve mode) has no authentication. Keep it on a trusted, firewalled network segment.

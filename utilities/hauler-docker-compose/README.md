# Air-gapped Anchore Enterprise with Hauler + Docker Compose

This example shows how to move an [Anchore Enterprise](https://docs.anchore.com/current/docs/deployment/docker_compose/) Docker Compose deployment into an air-gapped (disconnected) environment using [Hauler](https://docs.hauler.dev/).

Hauler packs container images and files into one portable archive. On the disconnected side it serves those images from a local OCI registry, so Docker Compose can pull from it without any internet access. You don't need Kubernetes, Harbor, or a separately managed registry.

Deploying to Kubernetes with Helm instead? See [`../hauler-helm`](../hauler-helm/).

> [!IMPORTANT]
> Like everything in this repository, this example is **unmaintained and provided "AS IS"**. It isn't an officially supported Anchore deployment method. Review and test it in a non-production environment first.

---

## How it works

```
 LOW SIDE (internet)                                    HIGH SIDE (air-gapped)
 ───────────────────                                    ──────────────────────
 ./airgap.sh --prep                                     ./airgap.sh --deploy
  ├─ build anchore/enterprise-db (needs APT)             ├─ hauler store load
  ├─ hauler store add image  enterprise                  ├─ hauler store serve registry  (:5000)
  ├─ hauler store add image  enterprise-ui               ├─ write .env  (REGISTRY=registry.local:5000)
  ├─ hauler store add image  redis                       ├─ docker compose config
  ├─ hauler store add image  enterprise-db --local       └─ docker compose up -d
  ├─ hauler store add file   license.yaml, compose
  └─ hauler store save  ──►  bundles/*.tar.gz  ── transfer media ──►  bundles/
```

The included `docker-compose.yaml` is the upstream Anchore Enterprise **v6.3.2** compose file (enterprise-ui v6.3.1) with every `image:` reference parameterized:

```yaml
image: ${REGISTRY:-docker.io}/anchore/enterprise:${ANCHORE_VERSION:-v6.3.2}
```

Secrets (`ANCHORE_ADMIN_PASSWORD`, `ANCHORE_AUTH_SECRET`, `POSTGRES_PASSWORD`) and `ANCHORE_DATA_SYNC_AUTO_SYNC_ENABLED` are also read from `.env` instead of being hardcoded. The project `name:` is fixed at `anchore-enterprise`; see [Upgrading](#upgrading) for why.

On the high side, `airgap.sh --deploy` writes `REGISTRY=registry.local:5000` into `.env`, so every service pulls from the local Hauler registry instead of Docker Hub. You don't need to rewrite image lines by hand.

### What's in this directory

| File | Purpose |
|---|---|
| `airgap.sh` | Helper with `--prep`, `--deploy`, `--status`, and `--stop` modes |
| `docker-compose.yaml` | Anchore Enterprise compose file with `${REGISTRY}`, `${ANCHORE_VERSION}`, `${ANCHORE_UI_VERSION}`, and `${REDIS_VERSION}` parameterized |
| `Dockerfile.anchore-db` | PostgreSQL 17 + `pg_cron` image, built on the low side because it needs APT |
| `.gitignore` | Keeps your license, secrets, Hauler store, and bundles out of git |

### Images bundled

| Original | Served on the high side as |
|---|---|
| `docker.io/anchore/enterprise:<ANCHORE_VERSION>` | `registry.local:5000/anchore/enterprise:<ANCHORE_VERSION>` |
| `docker.io/anchore/enterprise-ui:<ANCHORE_UI_VERSION>` | `registry.local:5000/anchore/enterprise-ui:<ANCHORE_UI_VERSION>` |
| `docker.io/library/redis:<REDIS_VERSION>` | `registry.local:5000/library/redis:<REDIS_VERSION>` |
| `anchore/enterprise-db:<ANCHORE_VERSION>` (built locally) | `registry.local:5000/anchore/enterprise-db:<ANCHORE_VERSION>` |

For v6.0.0 the exported image archive was about 1.4 GB. `--prep` prints the actual size for the version you bundle.

---

## Prerequisites

**Both sides**

- Linux host with Docker Engine and the Docker Compose v2 plugin (`docker compose`)
- [`hauler`](https://docs.hauler.dev/docs/intro/install) on `PATH`. Download the binary on the low side and carry it across with the bundle, because the high side can't install it from the internet.
- `curl`

**Low side only**

- Internet access to Docker Hub, Debian APT mirrors (for `Dockerfile.anchore-db`), and `docs.anchore.com`
- `docker login docker.io` with an account that can pull `anchore/enterprise` images
- Your Anchore Enterprise `license.yaml`

**High side only**

- Enough disk space for the bundle, the extracted Hauler store, and the loaded Docker images (plan for at least 3× the bundle size)
- Port `5000` free for the Hauler registry, plus `3000`, `8228`, `8558`, `8668`, and `8778` for Anchore

---

## Step 1: Prepare the bundle (low side)

```bash
git clone https://github.com/anchore/anchore-examples.git
cd anchore-examples/utilities/hauler-docker-compose

cp /path/to/license.yaml .
docker login docker.io

./airgap.sh --prep
```

`--prep` does the following:

1. Prompts you to confirm image versions (see [Choosing versions](#choosing-versions)).
   It then compares them with the tags in the current upstream compose file on docs.anchore.com and warns if a newer release is available. This check is informational and never stops the run.
2. Downloads `docker-compose.yaml` and `Dockerfile.anchore-db` from docs.anchore.com **only if they're missing**. The files in this directory are kept, which matters because the upstream compose file doesn't have the `${REGISTRY}` parameterization this workflow depends on.
3. Prompts for `ANCHORE_ADMIN_PASSWORD`, `ANCHORE_AUTH_SECRET`, and `POSTGRES_PASSWORD`, then saves them to `.airgap-config` with mode `600`.
4. Checks Docker Hub authentication with a test pull.
5. Builds `anchore/enterprise-db:<version>` from `Dockerfile.anchore-db`.
6. Adds the images and files to `./hauler-store`, then saves them to:
   - `bundles/anchore-enterprise-<version>-images.tar.zst`: the Hauler store export
   - `bundles/anchore-enterprise-<version>-deploy-bundle.tar.gz`: the `.tar.zst` plus `license.yaml`, `docker-compose.yaml`, `Dockerfile.anchore-db`, and `airgap.sh`
7. Prints the bundle path, size, and SHA-256.

Write down the SHA-256 so you can verify the transfer.

## Step 2: Transfer

Copy these to the high-side host through your approved transfer process:

- `bundles/anchore-enterprise-<version>-deploy-bundle.tar.gz`
- The `hauler` binary
- (Optional) `anchorectl`, for the feed import in Step 4

On the high side, put the bundle in a `bundles/` directory inside an empty working directory, then verify it:

```bash
mkdir -p ~/anchore-airgap/bundles && cd ~/anchore-airgap
mv /media/transfer/anchore-enterprise-v6.3.2-deploy-bundle.tar.gz bundles/
sha256sum bundles/*.tar.gz   # compare with the value printed by --prep
```

`airgap.sh` is inside the bundle, so extract it once to get the script:

```bash
tar -xzf bundles/anchore-enterprise-v6.3.2-deploy-bundle.tar.gz airgap.sh
```

`.airgap-config` isn't in the bundle, so your secrets don't travel on the transfer media. `--deploy` prompts for them again. To reuse the low-side values, transfer `.airgap-config` separately through a channel approved for secrets.

## Step 3: Deploy (high side)

Map `registry.local` to the host, then deploy:

```bash
echo '127.0.0.1  registry.local' | sudo tee -a /etc/hosts

./airgap.sh --deploy
```

`--deploy` does the following:

1. Looks in `./bundles/` for `*-images.tar.zst` first and uses it directly if found. Otherwise it extracts `*-deploy-bundle.tar.gz`.
2. Loads secrets from `.airgap-config`, or prompts for them.
3. Runs `hauler store load` into `./hauler-store`.
4. Starts `hauler store serve registry --port 5000` in the background (PID in `.hauler-registry.pid`) and waits for `/v2/` to respond.
5. Writes `.env` (mode `600`) with the secrets, versions, `REGISTRY=registry.local:5000`, and `ANCHORE_DATA_SYNC_AUTO_SYNC_ENABLED=false`.
6. Runs `docker compose config --quiet`, then `docker compose up -d`.
7. Polls service health for up to 3 minutes and prints the image mapping and access URLs.

When it finishes:

- UI: <http://localhost:3000> (user `admin`, password = `ANCHORE_ADMIN_PASSWORD`)
- API: <http://localhost:8228/v2/health>

If `--deploy` fails partway through, it stops the Hauler registry it started, so you can re-run it without a port conflict.

## Step 4: Import vulnerability feeds (required)

> [!WARNING]
> **The Hauler bundle contains images only, not vulnerability data.** The deployment can't produce meaningful scan results until you import feed data.

Automatic feed sync is turned off (`ANCHORE_DATA_SYNC_AUTO_SYNC_ENABLED=false`) because the high side can't reach Anchore's feed service. Use the `anchorectl` air-gapped feed workflow: download feeds on a connected host, transfer them, and import them on the high side:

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
./airgap.sh --status            # docker compose ps
./airgap.sh --stop              # stop the stack and the Hauler registry; keep the DB volume
./airgap.sh --stop --volumes    # also delete the database volume (destroys all data)
```

`--stop` also stops the Hauler registry. To start the stack again, re-run `./airgap.sh --deploy`. It reuses the existing `.tar.zst` and `.airgap-config`.

### Upgrading

1. On the low side, run `--prep` with the new versions (for example `ANCHORE_VERSION=v6.3.3 ANCHORE_UI_VERSION=v6.3.2 ./airgap.sh --prep`). `--prep` prints the tags in the current upstream compose file on docs.anchore.com and warns if they differ from what you're bundling. If upstream added new settings between releases, merge them into `docker-compose.yaml` first.
2. Transfer the new bundle.
3. On the high side, run `./airgap.sh --stop` (without `--volumes`), then `./airgap.sh --deploy` with the same version values.

Follow the [Anchore Enterprise Docker Compose upgrade notes](https://docs.anchore.com/current/docs/upgrade/minor_versions/docker_compose/) for the target release. Back up the database volume before upgrading.

> [!NOTE]
> **Keep the project name.** Docker Compose names the database volume `<project name>_anchore-enterprise-db`. The upstream compose file changes `name:` every release (for example `anchore-6032`), which would point an upgraded stack at a new, empty database. This example pins `name: "anchore-enterprise"`, so the volume is always `anchore-enterprise_anchore-enterprise-db`. If you merge in a newer upstream file, keep that line.
>
> If you're moving an existing deployment that used an upstream project name onto this example, set `name:` to your old value (check with `docker volume ls | grep anchore-enterprise-db`) so it keeps using the same database.

---

## Choosing versions

Version defaults can be set with environment variables. In an interactive terminal, the script also prompts you to confirm each one before it pulls or deploys anything:

| Variable | Default | Used for |
|---|---|---|
| `ANCHORE_VERSION` | `v6.3.2` | `anchore/enterprise`, `anchore/enterprise-db`, and bundle filenames |
| `ANCHORE_UI_VERSION` | `v6.3.1` | `anchore/enterprise-ui` (released on its own patch line, so check the upstream compose file for the matching tag) |
| `REDIS_VERSION` | `7.4.6` | `library/redis` |
| `REGISTRY_HOST` | `registry.local` | Hostname compose uses to reach the Hauler registry |
| `REGISTRY_PORT` | `5000` | Hauler registry port |

```bash
ANCHORE_VERSION=v6.3.2 ANCHORE_UI_VERSION=v6.3.1 ./airgap.sh --prep
ANCHORE_VERSION=v6.3.2 ANCHORE_UI_VERSION=v6.3.1 ./airgap.sh --deploy
```

To find the latest release, check the `image:` tags in the [upstream compose file](https://docs.anchore.com/current/docs/deployment/docker_compose/docker-compose.yaml). `--prep` does this for you and prints a ready-to-run command if you're behind.

**Use the same values for `--prep` and `--deploy`.** Bundle filenames and `.env` are derived from them. In non-interactive shells (CI), the prompts are skipped and the environment values are used as-is.

---

## Adapting to your environment

**Serving the registry to other hosts.** `hauler store serve registry` serves plain HTTP. Docker allows HTTP only for registries that resolve to loopback, which is why the default `registry.local` → `127.0.0.1` works without extra setup. If you set `REGISTRY_HOST` to a name or IP that other machines use, add it to `insecure-registries` in `/etc/docker/daemon.json` on every Docker host that pulls from it, then restart Docker:

```json
{ "insecure-registries": ["hauler.example.internal:5000"] }
```

**Using an existing internal registry.** If you already run Harbor, Artifactory, Nexus, or similar on the high side, you can skip `serve` and push the store into that registry:

```bash
hauler store load --filename bundles/anchore-enterprise-v6.3.2-images.tar.zst --store ./hauler-store
hauler login registry.example.internal -u <user> --password-stdin < /path/to/password-file
hauler store copy registry://registry.example.internal/anchore-mirror --store ./hauler-store
```

Then set `REGISTRY=registry.example.internal/anchore-mirror` in `.env` and run `docker compose up -d`. The compose file needs no other changes.

**Customizing the compose file.** Edit `docker-compose.yaml` on the low side before running `--prep`, for example to mount a `config-enterprise.yaml`, change ports, or turn on metrics. Keep the `${REGISTRY:-docker.io}/...` prefix on every `image:` line. If you add a service that uses another image, add a matching `hauler store add image` line to `do_prep` in `airgap.sh`.

**At-rest database encryption (6.3+).** The compose file includes upstream's commented-out `ANCHORE_DB_ENCRYPTION_KEY_CURRENT` lines. Encryption stays off unless you set a key. To turn it on, uncomment that line on **every** Anchore service and set the same key on each one, for example `ANCHORE_DB_ENCRYPTION_KEY_CURRENT=${ANCHORE_DB_ENCRYPTION_KEY_CURRENT}` with the value in `.env`. **Back the key up in a secrets manager.** If you lose it, the encrypted data can't be recovered, and backups won't help. See the [database configuration docs](https://docs.anchore.com/current/docs/configuration/storage/database/).

**Pulling files out of the store.** `license.yaml` and `docker-compose.yaml` are also stored inside the Hauler archive, so you can recover them from the `.tar.zst` alone:

```bash
hauler store extract hauler/docker-compose.yaml:latest --store ./hauler-store
hauler store extract hauler/license.yaml:latest       --store ./hauler-store
```

---

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `--prep` stops with `Cannot pull anchore/enterprise` | Run `docker login docker.io` with an entitled account. |
| `Dockerfile.anchore-db` build fails | The low side can't reach Debian APT mirrors. Use a proxy or mirror. |
| `--deploy`: `Timed out waiting for http://localhost:5000/v2/` | Port 5000 is in use, or an old Hauler process is still running. Check `ss -ltnp \| grep 5000` and `./airgap.sh --stop`. |
| Compose pulls fail with `http: server gave HTTP response to HTTPS client` | `REGISTRY_HOST` doesn't resolve to loopback. Add the `/etc/hosts` entry, or configure `insecure-registries` (see above). |
| Compose pulls fail with `no such host` / `registry.local` | The `/etc/hosts` entry is missing. |
| `--deploy` can't find the bundle | Filenames are derived from `ANCHORE_VERSION`. Make sure it matches the version used for `--prep`. |
| Services healthy but scans show no vulnerabilities | Feeds haven't been imported. See [Step 4](#step-4-import-vulnerability-feeds-required). |

Logs: `docker compose logs -f <service>` (for example `api`, `catalog`, `policy-engine`, `data-syncer`).

---

## Security notes

- `.airgap-config` and `.env` hold plaintext secrets (mode `600`). Don't commit them; the included `.gitignore` excludes them. Delete them, or move to a secrets manager, for long-lived production use.
- `license.yaml` is inside the bundle. Handle the bundle as sensitive.
- The Hauler registry has no authentication. Keep it on loopback or on a trusted, firewalled network segment.

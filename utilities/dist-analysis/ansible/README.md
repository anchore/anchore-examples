# Distributed analysis with Ansible

An example Ansible playbook that runs **Anchore Enterprise distributed analysis** across a set of VMs. Ansible connects to each host, puts `anchorectl` on it, and analyzes on the host itself:

- the **host filesystem** (OS and application packages installed on the VM), and
- the images of **running containers** under **Docker** and/or **Podman**.

Only the resulting SBOMs are sent back to Anchore Enterprise. Anchore never needs registry access or a connection into the VM.

Two modes are available, set with `anchore_analysis_mode`:

- **`direct`** (default): each host analyzes and uploads straight to Anchore Enterprise.
- **`bundle`**: each host only *generates* analysis bundles (`anchorectl generate analysis-bundle`). The bundles are copied back to the controller and nothing is sent to Anchore. You upload them later with `upload-bundles.yml`. See [Analyze now, upload later](#analyze-now-upload-later-bundle-mode).

> [!IMPORTANT]
> This is a reference example, not a production-ready role. Like everything in this repository it is **unmaintained and provided "AS IS"**. Read it, adapt it, and test it in a non-production environment first.

## How it works

```
 Ansible controller                     Target VM                                Anchore Enterprise
 ──────────────────                     ─────────                                ──────────────────
 distributed-analysis.yml ──ssh──▶ 1. anchorectl placed in /tmp/anchore-dist-analysis
   (push: copies anchorectl)            (push from controller, or pull from a repo)
                                   2. anchorectl system status ───────────────▶ connectivity check
                                   3. app add / app version add ──────────────▶ App = host, Version = run
                                   4. asset add filesystem /  (Syft runs here) ─▶ filesystem asset
                                   5. docker|podman ps → for each image:
                                        asset add container-image ────────────▶ container asset on App
                                   6. app version policy status get ◀──────────── policy result
                                   7. work dir removed
```

That is `direct` mode. In `bundle` mode the connectivity check in step 2 and steps 3 and 6 are skipped. Steps 4 and 5 write analysis bundles instead of uploading, and the bundles are fetched to the controller before step 7.

In Anchore Enterprise each host gets an **App** (named after the inventory hostname). Every run adds a **Version** (a UTC timestamp), so you get a history per host. The host filesystem and each running image are **assets** on that Version. Vulnerabilities and the policy evaluation are reported for the Version as a whole.

> Locally generated SBOMs (distributed analysis) go to **Applications** in current Anchore Enterprise releases. `anchorectl image add --from docker|podman` is therefore **not** used. Running images are added with `anchorectl app version asset add container-image --from docker|podman`.

## Prerequisites

| Where | What |
|---|---|
| Controller | Ansible ≥ 2.14 (only `ansible.builtin` modules are used) |
| Targets | Linux (amd64 or arm64), SSH access, `sudo` for the Ansible user, Python for Ansible |
| Targets (containers) | Docker and/or Podman CLI. For Podman, the API socket (see [Podman notes](#podman-notes)) |
| Anchore Enterprise | A version that supports **Applications** and anchorectl **v6** (`anchorectl app version asset add filesystem`) |
| Network | `direct` mode: targets → Anchore Enterprise API. `bundle` mode: only the controller → Anchore, when you upload. With `pull`, also targets → the download location |
| Controller (`bundle` mode upload) | anchorectl v6 on the controller (`anchorectl_controller_bin`) |

> The CI/CD examples elsewhere in this repo pin anchorectl **v5.27.1**. This example needs **v6** because host-filesystem analysis uses the App / Version / Asset commands. Set `anchorectl_version` to match your Anchore Enterprise release, or download from your Enterprise server so the versions always match (see below).

## Files

| File | Purpose |
|---|---|
| `distributed-analysis.yml` | The playbook |
| `upload-bundles.yml` | `bundle` mode: uploads collected bundles from the controller |
| `inventory.yml` | Example inventory (Docker hosts, Podman hosts, hosts without containers, `localhost`) |
| `group_vars/all.yml` | Every setting, with comments |
| `tasks/install-anchorectl.yml` | Push or pull install of anchorectl |
| `tasks/app-version.yml` | Creates the host's App (if missing) and this run's Version |
| `tasks/scan-host.yml` | Filesystem analysis |
| `tasks/scan-containers.yml`, `tasks/scan-runtime.yml` | Container discovery and image analysis per runtime / user |
| `tasks/collect-bundles.yml` | `bundle` mode: writes `manifest.json` and fetches the bundles to the controller |
| `templates/anchorectl.yaml.j2` | anchorectl config written on each host (no password inside) |

## Quick start

```bash
cd utilities/dist-analysis/ansible

# Anchore Enterprise connection details, read on the controller
export ANCHORECTL_URL=https://anchore.example.com
export ANCHORECTL_USERNAME=dist-analysis
export ANCHORECTL_PASSWORD='...'
# export ANCHORECTL_ACCOUNT=my-account     # optional

# 1. Edit inventory.yml with your hosts
# 2. Check connectivity and the anchorectl install only
ansible-playbook distributed-analysis.yml --tags install

# 3. Full run
ansible-playbook distributed-analysis.yml
```

More examples:

```bash
# Only the host filesystem, on one group
ansible-playbook distributed-analysis.yml -l plain_hosts --tags host

# Only running containers on Podman hosts
ansible-playbook distributed-analysis.yml -l podman_hosts --tags containers

# Have each host download anchorectl itself from an internal mirror
ansible-playbook distributed-analysis.yml -e anchorectl_install_method=pull \
  -e anchorectl_download_url=https://nexus.example.com/repository/tools/anchorectl_6.2.0_linux_amd64.tar.gz

# Narrower filesystem scan and a fixed version label
ansible-playbook distributed-analysis.yml \
  -e '{"anchore_host_scan_paths": ["/usr", "/etc", "/var/lib/rpm", "/opt"]}' \
  -e anchore_app_version=2026-Q4-baseline

# Try it on the controller itself
ansible-playbook distributed-analysis.yml -l local -K

# Analyze now, upload later (bundle mode)
ansible-playbook distributed-analysis.yml -e anchore_analysis_mode=bundle -e anchore_app_version=nightly-01
ansible-playbook upload-bundles.yml -e anchore_bundle_run=nightly-01
```

## Installing anchorectl: push or pull

Pick one with `anchorectl_install_method`. Both put the binary in `anchore_work_dir` (default `/tmp/anchore-dist-analysis`), which is removed at the end of the run (`anchore_cleanup: true`). Nothing is installed permanently.

### `push` (default): controller → hosts

The controller downloads `anchorectl_download_url` once per CPU architecture into `.cache/` next to the playbook, then copies it to each host. Targets need **no outbound access** apart from the Anchore API.

For fully air-gapped controllers, point `anchorectl_local_path` at a binary or `.tar.gz` that already exists on the controller. Nothing is downloaded then:

```yaml
anchorectl_install_method: push
anchorectl_local_path: /opt/tools/anchorectl_6.2.0_linux_amd64.tar.gz
anchorectl_download_is_archive: true   # false if it's the bare binary
```

### `pull`: each host downloads from a repository

Each host fetches `anchorectl_download_url` itself. This suits environments with an internal artifact repository (Artifactory, Nexus, an internal web server).

```yaml
anchorectl_install_method: pull
anchorectl_download_url: "https://artifactory.example.com/tools/anchorectl/{{ anchorectl_version }}/anchorectl_{{ anchorectl_version }}_linux_{{ anchorectl_arch }}.tar.gz"
anchorectl_download_username: svc-reader          # optional basic auth
anchorectl_download_password: "{{ vault_artifactory_password }}"
anchorectl_checksum: "sha256:..."                 # optional
```

### Download location options (both methods)

| Source | `anchorectl_download_url` | Notes |
|---|---|---|
| Public releases (default) | `https://anchorectl-releases.anchore.io/anchorectl/v{{ anchorectl_version }}/anchorectl_{{ anchorectl_version }}_linux_{{ anchorectl_arch }}.tar.gz` | |
| Internal mirror | your URL | Mirror the release tarball, or a bare binary with `anchorectl_download_is_archive: false` |
| Your Anchore Enterprise | `{{ anchore_url \| regex_replace('/$', '') }}/v2/system/anchorectl?operating_system=linux&architecture={{ anchorectl_arch }}` | Always matches the server version. Set `anchorectl_download_username/password` to Anchore credentials (e.g. `"{{ anchore_username }}"` / `"{{ anchore_password }}"`) |

`anchorectl_arch` is worked out per host (`amd64` / `arm64`), so mixed-architecture fleets work with both methods.

## Analyze now, upload later (bundle mode)

Some environments don't want SBOMs uploaded the moment a host is analyzed. Examples include a review step, a change window, or hosts that can't reach Anchore at all. Set `anchore_analysis_mode: bundle` (in `group_vars/all.yml`, the inventory, or with `-e`) and the run splits in two:

1. **`distributed-analysis.yml`**: each host runs `anchorectl generate analysis-bundle filesystem <path>` for every scan path, and `anchorectl generate analysis-bundle image <image> --from docker|podman` for every running image. Nothing is sent to Anchore Enterprise. The connectivity check, App/Version creation and policy check are skipped, and the **Anchore password never reaches the targets**. The bundles are copied back to the controller:

   ```
   bundles/                       # anchore_bundle_dir
   └── <version label>/           # anchore_run_version, e.g. 20261201T120000Z
       └── <inventory hostname>/
           ├── manifest.json
           ├── web01__etc-<hash>.tar
           └── docker_root_nginx_1.27-<hash>.tar
   ```

2. **`upload-bundles.yml`**: whenever you're ready, upload one run from the controller:

   ```bash
   ansible-playbook upload-bundles.yml -e anchore_bundle_run=20261201T120000Z
   ```

   For each inventory host with bundles under that label, it creates the App and a Version named after the label, then uploads every bundle with `anchorectl app version asset add analysis-bundle ... --wait`. Asset names, types and annotations match what `direct` mode would have produced. It then reports the policy status. Hosts without bundles for that label are skipped. The run fails if no host has any.

Notes:

- **One mode per run.** `anchore_analysis_mode` must be `direct` or `bundle`, and the same for every host in the play. Anything else, including a mix across hosts, stops the run before any work is done. To use both modes, run the playbook twice with `-l`.
- `manifest.json` lists each bundle as `{"source", "file", "host_path", "asset", "type", "annotations"}`. File names are the asset name with unsafe characters replaced, plus a short hash of the asset name so two assets can never share a file. If you move bundles somewhere else (e.g. across an air gap), keep the directory layout and point `anchore_bundle_dir` at it.
- For images, an analysis bundle holds a full local analysis (SBOM, secrets, content search, file contents, manifests). For filesystems it holds the SBOM.
- Bundles are copied back without `sudo`. The bundle directory on the host is handed to the SSH login user first, because a `become` fetch holds the whole file in memory. Bundles can be large.
- Re-using a run label overwrites that host's bundles and replaces its `manifest.json`, so a later upload only sees the latest run. Old bundle files with different names stay where they are. Prefer a fresh label per run.
- Bundles are never deleted by either playbook. Remove them yourself once they're uploaded. `bundles/` is in `.gitignore`.
- Give the run a recognizable label with `-e anchore_app_version=...` so it's easy to pass to the upload. The summary at the end of the bundle run prints the exact upload command.

## Credentials

By default `anchore_url`, `anchore_username`, `anchore_password` and `anchore_account` are read from the `ANCHORECTL_*` environment variables **on the controller**. On each host:

- `anchorectl.yaml` in the work dir holds only the URL, username, account and TLS setting.
- The password is given to anchorectl via the `ANCHORECTL_PASSWORD` environment variable on each task and is **never written to disk**.

To use **ansible-vault** instead:

```bash
ansible-vault create group_vars/vault.yml
#   anchore_url: https://anchore.example.com
#   anchore_username: dist-analysis
#   anchore_password: ...
ansible-playbook distributed-analysis.yml -e @group_vars/vault.yml --ask-vault-pass
```

Use a dedicated Anchore user with the least privilege it needs (create images, apps and app versions, run policy evaluations) in the account the results belong to.

## Settings

All in `group_vars/all.yml`. Override them per host or group in the inventory, or with `-e`.

| Variable | Default | Description |
|---|---|---|
| `anchore_url` / `anchore_username` / `anchore_password` / `anchore_account` | `ANCHORECTL_*` env on the controller | Anchore Enterprise connection |
| `anchore_tls_insecure` | `false` | Skip TLS verification (lab only) |
| `anchorectl_version` | `6.3.4` | Version used in the default download URL |
| `anchorectl_install_method` | `push` | `push` or `pull` |
| `anchorectl_download_url` | public release URL | Where to download anchorectl |
| `anchorectl_download_is_archive` | `true` | URL serves a `.tar.gz` (`true`) or the bare binary (`false`) |
| `anchorectl_download_username` / `_password` | `""` | Basic auth for the download |
| `anchorectl_checksum` | `""` | e.g. `sha256:…`. One value only, so set it per arch group if you have mixed architectures |
| `anchorectl_download_validate_certs` | `true` | TLS verification for the download |
| `anchorectl_local_path` | `""` | push: use this file on the controller instead of downloading |
| `anchorectl_controller_cache_dir` | `<playbook dir>/.cache` | push: download cache |
| `anchore_analysis_mode` | `direct` | `direct` (analyze and upload) or `bundle` (generate bundles, fetch to the controller, upload later). Must be the same on every host in a run |
| `anchore_bundle_dir` | `<playbook dir>/bundles` | `bundle` mode: where bundles land on the controller, as `<dir>/<version label>/<host>/` |
| `anchore_bundle_run` | `""` | `upload-bundles.yml`: the version label to upload (required there) |
| `anchorectl_controller_bin` | `anchorectl` | `upload-bundles.yml`: anchorectl v6 on the controller |
| `anchore_work_dir` | `/tmp/anchore-dist-analysis` | Where anchorectl runs on the host |
| `anchore_cleanup` | `true` | Remove the work dir at the end |
| `anchore_app_name` | inventory hostname | App per host |
| `anchore_app_version` | UTC timestamp | Version label, evaluated once per run |
| `anchore_app_contact_name` / `anchore_app_description` | | Used when the App is created |
| `anchore_scan_host` | `true` | Analyze the host filesystem |
| `anchore_host_scan_paths` | `['/home', '/etc']` | Each path becomes a `filesystem` asset |
| `anchore_host_scan_excludes` | `[]` | Absolute paths that host scans skip, for example `[/mnt]` (needs anchorectl 6.3.4+) |
| `anchore_scan_containers` | `true` | Analyze running containers |
| `anchore_container_runtimes` | `[docker, podman]` | Runtimes to look at. Missing CLIs are skipped |
| `anchore_podman_users` | `[]` | Users whose rootless Podman containers are also scanned |
| `anchore_podman_start_socket` | `true` | Start the rootful `podman.socket` if needed |
| `anchore_policy_check` | `true` | Report the App Version's policy status (`anchorectl app version policy status get`) |
| `anchore_fail_on_policy` | `false` | Fail the host if the App Version's policy evaluation is `fail` |

## Caveats and notes

### Scanning `/`

By default, scanning `/` walks everything on the host. That includes network mounts (`/mnt`, `/media`) and container storage (`/var/lib/docker`, `/var/lib/containers`, `~/.local/share/containers`). Packages inside images then also appear in the host's filesystem asset, and a large disk or a slow share takes a while. Skip those with `anchore_host_scan_excludes` (anchorectl 6.3.4+):

```yaml
anchore_host_scan_paths: [/]
anchore_host_scan_excludes: [/mnt, /media, /var/lib/docker, /var/lib/containers]
```

Excludes are absolute paths, without commas. Each one applies to every scan path it falls under, and is passed to anchorectl as the glob `--exclude ./<path relative to the scan root>`, so `*`, `?` and `[...]` act as wildcards. Rootless Podman storage lives in each user's home, so add for example `/home/alice/.local/share/containers` too.

Or list only the paths that matter instead:

```yaml
anchore_host_scan_paths: [/etc, /usr, /var/lib/rpm, /var/lib/dpkg, /opt]
```

Each path becomes its own asset. The OS package database and `/etc/os-release` must fall under a path you scan for OS packages to be detected.

### Podman notes

- anchorectl reads Podman images through the Podman **API socket**. For rootful Podman the playbook starts `podman.socket` (`anchore_podman_start_socket`), which uses `/run/podman/podman.sock`.
- **Rootless** containers belong to a user and are invisible to root. Add those users to `anchore_podman_users`. Each needs their user socket running, and the playbook only warns if it is missing:
  ```bash
  sudo loginctl enable-linger appuser
  sudo -iu appuser systemctl --user enable --now podman.socket
  ```
  Becoming an unprivileged user needs Ansible's usual setup for that (e.g. `setfacl` on the target or `pipelining = True`).

### Containers

- Only **running** containers are looked at (`docker ps` / `podman ps`). Images that are present but not running are ignored.
- A container whose image tag was removed shows only an image ID. It has no name to record it under, so it is skipped and reported.
- Each image becomes an asset named `<runtime>:<user>:<image>`, so the same image under Docker and Podman, or under two rootless users, shows up separately.
- Locally built images that aren't in any registry work, because the image is read from the runtime.

### Other

- `become: true` is used for the whole play. Reading the full filesystem and the Docker socket needs root.
- Large fleets: tune `forks` in `ansible.cfg` and expect a CPU/IO spike on each host while Syft runs.
- Scheduling (cron, AWX/AAP schedules, systemd timers) is left to you.

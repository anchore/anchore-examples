#!/usr/bin/env python3
# ---------------------------------------------------------------------------
# Part of the Anchore Examples Repository.
# Licensed under the Apache License, Version 2.0 (the "License").
#
# THIS FILE IS UNMAINTAINED AND PROVIDED "AS IS", WITHOUT WARRANTIES OR 
# CONDITIONS OF ANY KIND. USE AT YOUR OWN RISK.
# ---------------------------------------------------------------------------
import requests
import argparse
import logging
import sys
import time

from rich.console import Console
from rich.logging import RichHandler
from rich.progress import (
    Progress,
    BarColumn,
    SpinnerColumn,
    TaskProgressColumn,
    TextColumn,
    TimeElapsedColumn,
)
from rich.table import Table

console = Console()

# Constants
APPLICATIONS_API_ENDPOINT = "/v2/applications"
APPS_API_ENDPOINT = "/v2/apps"
IMAGES_API_ENDPOINT = "/v2/images"
SOURCES_API_ENDPOINT = "/v2/sources"
ACCOUNTS_API_ENDPOINT = "/v2/accounts"
POLICIES_API_ENDPOINT = "/v2/policies"
REQUEST_TIMEOUT = 60  # Timeout for HTTP requests in seconds. SBOM fetches can be large.

# AssetType for v6: container images map to "container"; syft-scanned source
# directories map to "filesystem".
IMAGE_ASSET_TYPE = "container"
SOURCE_ASSET_TYPE = "filesystem"

# Job types under /apps/{app_id}/jobs/<type>
IMAGE_JOB_TYPE = "add-container-image-asset"
SBOM_JOB_TYPE = "add-sbom-asset"

# AppCreateRequest requires a contact; v5 apps had none, so use a placeholder.
DEFAULT_CONTACT_NAME = "Migrated"


def parse_args():
    parser = argparse.ArgumentParser(
        description="Migrate legacy /applications app groups to the new /apps API, "
                    "and clean up legacy records once migration is verified."
    )

    # Args shared by every subcommand
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "-u", "--username", type=str, help="The Anchore Admin username", required=True
    )
    common.add_argument(
        "-p",
        "--password",
        type=str,
        help="The Anchore Admin user password",
        required=True,
    )
    common.add_argument(
        "-r",
        "--url",
        type=str,
        help="The URL to the Anchore API (ex. http://localhost:8228)",
        required=True,
    )
    common.add_argument(
        "-a",
        "--account",
        type=str,
        help="The Anchore account to operate on, or 'all' to iterate every "
             "enabled account (default: admin)",
        default="admin",
    )
    verbosity = common.add_mutually_exclusive_group()
    verbosity.add_argument(
        "-v",
        "--verbose",
        help="Enable verbose logging",
        action="store_const",
        dest="loglevel",
        const=logging.DEBUG,
        default=logging.INFO,
    )
    verbosity.add_argument(
        "-q",
        "--quiet",
        action="store_true",
        help="Suppress non-essential INFO output. Section rules, the wait-phase "
             "progress bar, the final summary table, warnings, and errors still "
             "show; per-step submission/skip lines are hidden.",
    )
    common.add_argument(
        "-d",
        "--dry-run",
        action="store_true",
        help="Run the script in dry-run mode to see output without execution",
    )

    subparsers = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    migrate_p = subparsers.add_parser(
        "migrate",
        parents=[common],
        help="Create new /apps from legacy /applications and re-attach artifacts.",
    )
    migrate_p.add_argument(
        "--include-head",
        action="store_true",
        help="Also migrate auto-created HEAD versions (skipped by default)",
    )
    migrate_p.add_argument(
        "--image-ref-mode",
        choices=("digest", "tag"),
        default="digest",
        help="How to reference image artifacts when attaching them. "
             "'digest' (default) pins the exact image the legacy artifact recorded, "
             "sending registry/repo:tag@sha256:... — no re-pull or re-analysis, since "
             "migration runs within one account and that digest is already analyzed "
             "there. 'tag' sends registry/repo:tag and lets the server re-resolve it, "
             "picking up whatever the tag points at now (and re-analyzing it). 'tag' "
             "is a fallback for when the recorded digest can no longer be attached, "
             "not a routine choice.",
    )
    migrate_p.add_argument(
        "--no-wait",
        action="store_true",
        help="Return as soon as all asset jobs are submitted, without polling for "
             "completion. By default the script polls until every submitted job "
             "reaches a terminal state (complete or failed) and prints a final summary.",
    )
    migrate_p.add_argument(
        "--wait-timeout",
        type=int,
        default=600,
        help="Seconds to keep polling before giving up (default: 600). "
             "Ignored when --no-wait is set.",
    )
    migrate_p.add_argument(
        "--wait-interval",
        type=int,
        default=15,
        help="Seconds between status checks while polling (default: 15).",
    )

    delete_p = subparsers.add_parser(
        "delete-legacy",
        parents=[common],
        help="Delete legacy /applications and their versions (artifacts/SBOMs are left intact).",
    )
    delete_p.add_argument(
        "-y",
        "--yes",
        action="store_true",
        help="Skip the confirmation prompt (useful for non-interactive runs)",
    )
    delete_p.add_argument(
        "--force",
        action="store_true",
        help="Also delete legacy applications that aren't fully migrated to /apps",
    )

    return parser.parse_args()


class ErrorCountingFilter(logging.Filter):
    """Counts ERROR-level (and above) log records so main() can exit non-zero."""

    def __init__(self):
        super().__init__()
        self.count = 0

    def filter(self, record):
        if record.levelno >= logging.ERROR:
            self.count += 1
        return True


ERROR_FILTER = ErrorCountingFilter()


def setup_logging(loglevel):
    """Setup logging through rich so log lines, panels, and progress share one Console."""
    logging.basicConfig(
        level=loglevel,
        format="%(message)s",
        datefmt="[%X]",
        handlers=[
            RichHandler(
                console=console,
                markup=True,
                show_time=False,
                show_path=False,
                rich_tracebacks=True,
            )
        ],
    )
    logging.getLogger().addFilter(ERROR_FILTER)
    logging.debug(
        "Arguments: %s", {k: v for k, v in vars(args).items() if k != "password"}
    )


class Client:
    """Thin requests.Session wrapper that carries auth, account, base URL, and dry-run."""

    def __init__(self, url, username, password, account, dry_run=False):
        self.base_url = url.rstrip("/")
        self.account = account
        self.dry_run = dry_run
        self.session = requests.Session()
        self.session.auth = (username, password)
        self.session.headers.update({"x-anchore-account": account})

    def _check_auth(self, response):
        """Halt with a clear error if the response is 401/403.

        Auth failures are non-recoverable for the rest of the run (every
        subsequent request would fail the same way), so we exit immediately
        rather than logging and continuing.
        """
        if response.status_code in (401, 403):
            console.print(
                f"\n[bold red]✗ Unauthorized[/] [dim](HTTP {response.status_code})[/] "
                f"for account [magenta]{self.account}[/]"
            )
            body = (response.text or "").strip()
            if body:
                console.print(f"[red]{body}[/]")
            sys.exit(1)

    def get(self, path, **kwargs):
        response = self.session.get(
            f"{self.base_url}{path}", timeout=REQUEST_TIMEOUT, **kwargs
        )
        self._check_auth(response)
        return response

    def post_json(self, path, body):
        if self.dry_run:
            logging.info(f"[Dry-run] POST {path} body={body}")
            return None
        response = self.session.post(
            f"{self.base_url}{path}",
            json=body,
            timeout=REQUEST_TIMEOUT,
        )
        self._check_auth(response)
        return response

    def post_multipart(self, path, data, files=None):
        if self.dry_run:
            file_names = [name for name, _ in (files or [])]
            logging.info(
                f"[Dry-run] POST(multipart) {path} data={data} files={file_names}"
            )
            return None
        # The /apps/.../jobs/* endpoints declare multipart/form-data even when no
        # binary file is uploaded. requests only switches to multipart encoding
        # when `files=` is non-empty, so encode data fields as text parts via
        # (None, value) tuples to force multipart unconditionally.
        parts = [(k, (None, str(v))) for k, v in (data or {}).items()]
        parts.extend(files or [])
        response = self.session.post(
            f"{self.base_url}{path}",
            files=parts,
            timeout=REQUEST_TIMEOUT,
        )
        self._check_auth(response)
        return response

    def delete(self, path):
        if self.dry_run:
            logging.info(f"[Dry-run] DELETE {path}")
            return None
        response = self.session.delete(f"{self.base_url}{path}", timeout=REQUEST_TIMEOUT)
        self._check_auth(response)
        return response


def has_active_policy(client):
    """Whether the account has an active policy; asset jobs need one to attach.

    Reports the problem itself and returns False so the caller can skip this
    account. Deliberately not fatal: under --account all one account without a
    policy must not stop the remaining accounts from migrating. The ERROR is
    what sets the exit code.

    An unreadable policy listing returns True — better to attempt the migration
    than to block on a precondition we couldn't check.
    """
    try:
        response = client.get(POLICIES_API_ENDPOINT)
        response.raise_for_status()
        body = response.json()
        policies = body.get("items", body) if isinstance(body, dict) else body
    except requests.exceptions.RequestException as e:
        logging.warning(f"Could not verify that an active policy exists: {e}")
        return True
    if any(p.get("active") for p in policies or []):
        return True
    if client.dry_run:
        logging.warning(f"Account '{client.account}' has no active policy.")
        return True
    logging.error(
        f"Account '{client.account}' has no active policy; skipping it. "
        "Asset jobs need one to attach."
    )
    return False


def list_enabled_accounts(client):
    """Fetch every enabled account name. Requires an admin-capable user."""
    try:
        response = client.get(ACCOUNTS_API_ENDPOINT)
        response.raise_for_status()
        return [a["name"] for a in response.json() if a.get("state") == "enabled"]
    except requests.exceptions.RequestException as e:
        logging.error(f"Failed to list accounts: {e}")
        sys.exit(1)


def get_legacy_applications(client):
    """Retrieve all legacy applications, including their versions."""
    logging.info("[dim]Gathering all legacy applications and versions...[/]")
    try:
        response = client.get(
            APPLICATIONS_API_ENDPOINT, params={"include_versions": "true"}
        )
        response.raise_for_status()
        apps = response.json()
        logging.debug(f"Retrieved {len(apps)} legacy applications.")
        return apps
    except requests.exceptions.RequestException as e:
        logging.error(f"Failed to retrieve legacy applications: {e}")
        sys.exit(1)


def get_legacy_artifacts(client, application_id, version_id):
    """List artifacts (image + source) attached to a legacy application version."""
    try:
        response = client.get(
            f"{APPLICATIONS_API_ENDPOINT}/{application_id}/versions/{version_id}/artifacts"
        )
        response.raise_for_status()
        return response.json()
    except requests.exceptions.RequestException as e:
        logging.error(
            f"Failed to list artifacts for {application_id}/{version_id}: {e}"
        )
        return {}


def resolve_image_reference(client, image_digest):
    """Resolve an image digest to its registry/repo:tag reference via /v2/images/{digest}.

    Returns ``(tag_reference, tag_count)``. ``tag_reference`` is None when the
    image record carries no usable tag; ``tag_count`` is how many tags the
    record has, so callers can warn that the choice was arbitrary. Tags are
    sorted so repeat runs always pick the same one — the API does not promise a
    stable ``image_detail`` order, and an unstable pick would create duplicate
    assets under different names on re-run.

    A tag is required even in digest mode: the /apps API rejects a bare
    ``registry/repo@sha256:...`` reference with 422, so digest mode sends the
    combined ``registry/repo:tag@sha256:...`` form instead.
    """
    try:
        response = client.get(f"{IMAGES_API_ENDPOINT}/{image_digest}")
        response.raise_for_status()
        body = response.json()
        if isinstance(body, dict) and "items" in body:
            items = body.get("items") or []
            body = items[0] if items else {}
        elif isinstance(body, list):
            body = body[0] if body else {}
        details = body.get("image_detail") or []
        if not details:
            return None, 0
        tags = []
        for d in details:
            if d.get("fulltag"):
                tags.append(d["fulltag"])
                continue
            registry, repo, tag = d.get("registry"), d.get("repo"), d.get("tag")
            if registry and repo and tag:
                tags.append(f"{registry}/{repo}:{tag}")
        if not tags:
            return None, len(details)
        return sorted(tags)[0], len(tags)
    except requests.exceptions.RequestException as e:
        logging.warning(f"Could not resolve image reference for {image_digest}: {e}")
        return None, 0


def fetch_source_sbom(client, source_uuid):
    """Download the CycloneDX-JSON SBOM bytes for a source record.

    The /apps add-sbom-asset job only accepts Syft, SPDX, or CycloneDX. Anchore's
    own /sources/{uuid}/sbom/native-json format is rejected ("UnrecognisedSbomFormat"),
    so we use the CycloneDX variant which the same endpoint also serves.
    """
    try:
        response = client.get(
            f"{SOURCES_API_ENDPOINT}/{source_uuid}/sbom/cyclonedx-json"
        )
        response.raise_for_status()
        return response.content
    except requests.exceptions.RequestException as e:
        logging.error(f"Failed to fetch SBOM for source '{source_uuid}': {e}")
        return None


def find_new_app(client, name):
    """Look up an existing app on the new /apps side by exact name."""
    try:
        response = client.get(APPS_API_ENDPOINT, params={"name": name, "limit": 1})
        response.raise_for_status()
        items = response.json().get("items", [])
        return items[0] if items else None
    except requests.exceptions.RequestException as e:
        logging.warning(f"Could not check for existing app '{name}': {e}")
        return None


def find_new_version(client, app_id, version_name):
    """Look up an existing app version by exact name."""
    try:
        response = client.get(
            f"{APPS_API_ENDPOINT}/{app_id}/versions",
            params={"name": version_name, "limit": 1},
        )
        response.raise_for_status()
        items = response.json().get("items", [])
        return items[0] if items else None
    except requests.exceptions.RequestException as e:
        logging.warning(f"Could not check for existing version '{version_name}': {e}")
        return None


def list_existing_assets(client, app_id, version_id):
    """Return what is already attached to a new app version.

    Returns ``(names, digests_by_name)``. ``names`` is the set of asset names,
    used for the skip check. ``digests_by_name`` maps each asset name to the set
    of image digests attached under it, which lets the caller tell "this exact
    image is already here" (skip) apart from "this name is taken by a different
    image" (disambiguate rather than silently drop the artifact).
    """
    names = set()
    digests_by_name = {}
    cursor = None
    while True:
        params = {"limit": 1000}
        if cursor:
            params["cursor"] = cursor
        try:
            response = client.get(
                f"{APPS_API_ENDPOINT}/{app_id}/versions/{version_id}/assets",
                params=params,
            )
            response.raise_for_status()
            body = response.json()
        except requests.exceptions.RequestException as e:
            logging.warning(f"Could not list existing assets: {e}")
            return names, digests_by_name
        for item in body.get("items", []):
            n = item.get("name") or item.get("asset_name")
            if not n:
                continue
            names.add(n)
            for art in (item.get("artifacts") or {}).get("items", []):
                dg = (art.get("reference") or {}).get("digest")
                if dg:
                    digests_by_name.setdefault(n, set()).add(dg)
        cursor = body.get("pagination", {}).get("next_cursor")
        if not cursor:
            break
    return names, digests_by_name


def create_or_get_app(client, name, description):
    """Create an app via /apps (or return the existing one with a matching name)."""
    existing = find_new_app(client, name) if not client.dry_run else None
    if existing:
        new_id = existing["system_metadata"]["id"]
        logging.info(f"[yellow]·[/] App [bold cyan]{name}[/] already exists [dim](id={new_id}); reusing[/]")
        return new_id
    body = {
        "name": name,
        "description": description or "",
        "contact": {"name": DEFAULT_CONTACT_NAME},
    }
    if client.dry_run:
        logging.info(f"[yellow]·[/] [dim]\\[dry-run][/] would create app [bold cyan]{name}[/]")
        return f"dry-run-app-{name}"
    try:
        response = client.post_json(APPS_API_ENDPOINT, body)
        response.raise_for_status()
        new_id = response.json()["system_metadata"]["id"]
        logging.info(f"[green]✓[/] Created app [bold cyan]{name}[/] [dim]({new_id})[/]")
        return new_id
    except requests.exceptions.RequestException as e:
        logging.error(f"Failed to create app '{name}': {e}")
        return None


def create_or_get_version(client, app_id, version_name):
    """Create an app version (or return the existing one with a matching name)."""
    existing = (
        find_new_version(client, app_id, version_name) if not client.dry_run else None
    )
    if existing:
        new_id = existing["system_metadata"]["id"]
        logging.info(
            f"  [yellow]·[/] Version [cyan]{version_name}[/] already exists [dim](id={new_id}); reusing[/]"
        )
        return new_id
    if client.dry_run:
        logging.info(f"  [yellow]·[/] [dim]\\[dry-run][/] would create version [cyan]{version_name}[/]")
        return f"dry-run-version-{version_name}"
    try:
        response = client.post_json(
            f"{APPS_API_ENDPOINT}/{app_id}/versions", {"name": version_name}
        )
        response.raise_for_status()
        new_id = response.json()["system_metadata"]["id"]
        logging.info(f"  [green]✓[/] Created version [cyan]{version_name}[/] [dim]({new_id})[/]")
        return new_id
    except requests.exceptions.RequestException as e:
        logging.error(f"  Failed to create version '{version_name}': {e}")
        return None


def find_existing_asset_job(client, app_id, job_type, asset_name):
    """Find a job (any status) that targets this asset_name. Returns dict or None."""
    cursor = None
    while True:
        params = {"limit": 1000}
        if cursor:
            params["cursor"] = cursor
        try:
            response = client.get(
                f"{APPS_API_ENDPOINT}/{app_id}/jobs/{job_type}", params=params
            )
            response.raise_for_status()
            body = response.json()
        except requests.exceptions.RequestException as e:
            logging.warning(f"Could not list {job_type} jobs: {e}")
            return None
        for item in body.get("items", []):
            spec = item.get("job_spec", {}).get("asset", {})
            if spec.get("name") == asset_name:
                return item
        cursor = body.get("pagination", {}).get("next_cursor")
        if not cursor:
            break
    return None


def report_existing_job_or_warn(client, app_id, job_type, asset_name, kind_label):
    """Log a useful message about an existing job that triggered a 409.

    Distinguishes failed-terminal jobs (which can't be cleaned up via the API
    and require deleting the parent app version) from in-progress / complete
    jobs (where skipping is the correct behavior).
    """
    job = find_existing_asset_job(client, app_id, job_type, asset_name)
    if not job:
        logging.info(f"    {kind_label} '{asset_name}' already known to server (409); skipping.")
        return
    error = job.get("error")
    status = job.get("status")
    job_id = (job.get("system_metadata") or {}).get("id", "?")
    if error:
        reason = error.get("reason", "unknown")
        logging.error(
            f"    {kind_label} '{asset_name}' has a stuck failed job ({job_id}): "
            f"{reason}. The asset name is permanently held by this terminal job; "
            f"to retry, delete the parent app version (DELETE "
            f"/v2/apps/{app_id}/versions/<version_id>) and re-run migrate."
        )
    elif status == "complete":
        logging.info(f"    {kind_label} '{asset_name}' already created (job complete); skipping.")
    else:
        logging.info(f"    {kind_label} '{asset_name}' already submitted (status={status}); skipping.")


def add_image_asset(
    client, app_id, app_name, version_id, image_reference, asset_name, existing_names, submissions
):
    """Submit an add-container-image-asset job to create an image asset.

    Note: this is asynchronous — a 2xx response means the job was accepted, not
    that the asset has been created. Use `app_migration.py` post-run to inspect
    job status, or query /v2/apps/{app_id}/jobs/add-container-image-asset.
    """
    if asset_name in existing_names:
        logging.info(f"    Image asset '{asset_name}' already attached; skipping.")
        return
    data = {
        "app_version_id": version_id,
        "asset_name": asset_name,
        "asset_type": IMAGE_ASSET_TYPE,
        "image_reference": image_reference,
    }
    if client.dry_run:
        logging.info(
            f"    [yellow]·[/] [dim]\\[dry-run][/] [magenta]image[/]  [dim]{image_reference}[/]"
        )
        existing_names.add(asset_name)
        submissions.append(
            {"app_id": app_id, "app_name": app_name, "asset_name": asset_name,
             "job_type": IMAGE_JOB_TYPE, "dry_run": True}
        )
        return
    try:
        response = client.post_multipart(
            f"{APPS_API_ENDPOINT}/{app_id}/jobs/{IMAGE_JOB_TYPE}", data=data
        )
        if response.status_code == 409:
            report_existing_job_or_warn(
                client, app_id, IMAGE_JOB_TYPE, asset_name, "Image asset"
            )
            existing_names.add(asset_name)
            return
        response.raise_for_status()
        logging.info(f"    [green]✓[/] Submitted [magenta]image[/]  [dim]{image_reference}[/]")
        existing_names.add(asset_name)
        submissions.append(
            {"app_id": app_id, "app_name": app_name, "asset_name": asset_name, "job_type": IMAGE_JOB_TYPE}
        )
    except requests.exceptions.RequestException as e:
        logging.error(f"    Failed to submit image asset job for '{asset_name}': {e}")


def add_source_asset(
    client, app_id, app_name, version_id, sbom_bytes, asset_name, existing_names, submissions
):
    """Submit an add-sbom-asset job to create a source asset from CycloneDX bytes.

    Note: this is asynchronous — a 2xx response means the job was accepted, not
    that the asset has been created. Use post-run job listing
    (/v2/apps/{app_id}/jobs/add-sbom-asset) to confirm completion.
    """
    if asset_name in existing_names:
        logging.info(f"    Source asset '{asset_name}' already attached; skipping.")
        return
    if client.dry_run:
        logging.info(
            f"    [yellow]·[/] [dim]\\[dry-run][/] [magenta]source[/] [dim]{asset_name}  ({len(sbom_bytes):,} bytes)[/]"
        )
        existing_names.add(asset_name)
        submissions.append(
            {"app_id": app_id, "app_name": app_name, "asset_name": asset_name,
             "job_type": SBOM_JOB_TYPE, "dry_run": True}
        )
        return
    data = {
        "app_version_id": version_id,
        "asset_name": asset_name,
        "asset_type": SOURCE_ASSET_TYPE,
    }
    files = [("sbom", (f"{asset_name}.json", sbom_bytes, "application/json"))]
    try:
        response = client.post_multipart(
            f"{APPS_API_ENDPOINT}/{app_id}/jobs/{SBOM_JOB_TYPE}",
            data=data,
            files=files,
        )
        if response.status_code == 409:
            report_existing_job_or_warn(
                client, app_id, SBOM_JOB_TYPE, asset_name, "Source asset"
            )
            existing_names.add(asset_name)
            return
        response.raise_for_status()
        logging.info(
            f"    [green]✓[/] Submitted [magenta]source[/] [dim]{asset_name}  ({len(sbom_bytes):,} bytes)[/]"
        )
        existing_names.add(asset_name)
        submissions.append(
            {"app_id": app_id, "app_name": app_name, "asset_name": asset_name, "job_type": SBOM_JOB_TYPE}
        )
    except requests.exceptions.RequestException as e:
        logging.error(f"    Failed to submit source asset job for '{asset_name}': {e}")


def migrate_application(client, application, submissions):
    """Migrate one legacy application: create the new app + all versions + assets."""
    legacy_app_id = application["application_id"]
    name = application["name"]
    description = application.get("description") or ""
    console.rule(f"[bold cyan]{name}[/]", align="left", style="cyan")

    new_app_id = create_or_get_app(client, name, description)
    if not new_app_id:
        return

    for v in application.get("application_versions") or []:
        legacy_version_id = v["application_version_id"]
        version_name = v["version_name"]
        if not getattr(args, "include_head", False) and version_name == "HEAD":
            logging.info("  [dim]· Skipping auto-created HEAD version[/]")
            continue

        new_version_id = create_or_get_version(client, new_app_id, version_name)
        if not new_version_id:
            continue

        existing_names, existing_digests = (
            list_existing_assets(client, new_app_id, new_version_id)
            if not client.dry_run
            else (set(), {})
        )

        artifacts = get_legacy_artifacts(client, legacy_app_id, legacy_version_id)
        image_artifacts = artifacts.get("associated_image_artifacts") or []
        source_artifacts = artifacts.get("associated_source_artifacts") or []
        logging.info(
            f"  [dim]Version[/] [cyan]{version_name}[/][dim]: {len(image_artifacts)} image, {len(source_artifacts)} source artifact(s)[/]"
        )

        for ia in image_artifacts:
            digest = (ia.get("image") or {}).get("image_digest")
            if not digest:
                logging.warning("    Skipping image artifact with no digest.")
                continue
            tag_ref, tag_count = resolve_image_reference(client, digest)
            if not tag_ref:
                logging.error(
                    f"    Skipping image artifact {digest}: image record has no tag. "
                    "The /apps API requires a registry/repo:tag reference and rejects "
                    "a bare digest, so this artifact cannot be attached."
                )
                continue
            if tag_count > 1:
                logging.warning(
                    f"    Image {digest[:19]}… carries {tag_count} tags; using "
                    f"'{tag_ref}' as the asset name."
                )
            # The asset name is the plain tag, so idempotency holds if the mode
            # is changed between runs. But a single legacy version can hold
            # several distinct digests sharing one tag (e.g. four images all
            # tagged :0.1.1). Naming them all after the tag would collapse them
            # into one asset and silently drop the rest, so in digest mode the
            # name is suffixed with the digest to keep every artifact.
            image_ref_mode = getattr(args, "image_ref_mode", "digest")
            asset_name = tag_ref
            if digest not in existing_digests.get(tag_ref, set()) and tag_ref in existing_names:
                if image_ref_mode == "digest":
                    asset_name = f"{tag_ref}@{digest[:19]}"
                    logging.warning(
                        f"    Tag '{tag_ref}' already used by a different image in "
                        f"this version; naming this one '{asset_name}'."
                    )
                else:
                    logging.warning(
                        f"    Dropping image artifact {digest[:19]}…: tag '{tag_ref}' "
                        "is already attached for a different digest, and tag mode "
                        "cannot distinguish them. Re-run with --image-ref-mode digest "
                        "to preserve every artifact."
                    )
                    continue
            reference = f"{tag_ref}@{digest}" if image_ref_mode == "digest" else tag_ref
            add_image_asset(
                client, new_app_id, name, new_version_id, reference, asset_name,
                existing_names, submissions,
            )
            existing_digests.setdefault(asset_name, set()).add(digest)

        for sa in source_artifacts:
            src = sa.get("source") or {}
            src_uuid = src.get("uuid")
            host = src.get("host", "")
            repo = src.get("repository_name", "")
            revision = src.get("revision", "")
            if not src_uuid:
                logging.warning("    Skipping source artifact with no uuid.")
                continue
            asset_name = "/".join(p for p in (host, repo) if p)
            asset_name = (
                f"{asset_name}@{revision}"
                if asset_name and revision
                else (asset_name or revision or src_uuid)
            )
            sbom_bytes = fetch_source_sbom(client, src_uuid)
            if sbom_bytes is None:
                continue
            add_source_asset(
                client,
                new_app_id,
                name,
                new_version_id,
                sbom_bytes,
                asset_name,
                existing_names,
                submissions,
            )


def wait_for_jobs(client, submissions, timeout, interval):
    """Poll job statuses until every submission reaches a terminal state or timeout fires.

    Renders a live progress bar; prints one ✓/✗ line above the bar each time a
    job resolves. A submission is terminal when its job has either completed or
    recorded an error.
    """
    if not submissions:
        logging.info("Nothing to wait for (no jobs were submitted this run).")
        return

    quiet = getattr(args, "quiet", False)

    console.rule(
        f"[bold]Waiting for {len(submissions)} job(s)[/]  "
        f"[dim](timeout {timeout}s, poll every {interval}s)[/]",
        align="left",
        style="dim",
    )

    grouped = {}
    for s in submissions:
        grouped.setdefault((s["app_id"], s["job_type"]), []).append(s)

    progress = Progress(
        SpinnerColumn(),
        TextColumn("[progress.description]{task.description}"),
        BarColumn(bar_width=40),
        TaskProgressColumn(),
        TimeElapsedColumn(),
        console=console,
        transient=False,
    )

    with progress:
        task = progress.add_task("Jobs", total=len(submissions))
        deadline = time.time() + timeout
        while time.time() < deadline:
            unresolved = 0
            for (app_id, job_type), entries in grouped.items():
                # Page through all jobs of this type; an app may accumulate more
                # than one page, and a just-submitted job could land past page 1.
                jobs_by_name = {}
                cursor = None
                poll_failed = False
                while True:
                    params = {"limit": 1000}
                    if cursor:
                        params["cursor"] = cursor
                    try:
                        response = client.get(
                            f"{APPS_API_ENDPOINT}/{app_id}/jobs/{job_type}",
                            params=params,
                        )
                        response.raise_for_status()
                        body = response.json()
                    except requests.exceptions.RequestException as e:
                        logging.warning(f"Poll failed for {job_type} on {app_id}: {e}")
                        poll_failed = True
                        break
                    for j in body.get("items", []):
                        name = (j.get("job_spec") or {}).get("asset", {}).get("name")
                        jobs_by_name[name] = j
                    cursor = body.get("pagination", {}).get("next_cursor")
                    if not cursor:
                        break
                if poll_failed:
                    unresolved += sum(1 for s in entries if "result" not in s)
                    continue
                for s in entries:
                    if "result" in s:
                        continue
                    job = jobs_by_name.get(s["asset_name"])
                    if not job:
                        unresolved += 1
                        continue
                    error = job.get("error")
                    status = job.get("status")
                    if error:
                        s["result"] = "failed"
                        s["error_reason"] = error.get("reason", "unknown")
                        if not quiet:
                            progress.console.print(
                                f"  [red]✗[/] [magenta]{_short_type(s['job_type'])}[/]  "
                                f"[dim]{s['asset_name']}[/]  [red]— {s['error_reason']}[/]"
                            )
                        progress.advance(task, 1)
                    elif status == "complete":
                        s["result"] = "complete"
                        if not quiet:
                            progress.console.print(
                                f"  [green]✓[/] [magenta]{_short_type(s['job_type'])}[/]  "
                                f"[dim]{s['asset_name']}[/]"
                            )
                        progress.advance(task, 1)
                    else:
                        s["last_status"] = status
                        unresolved += 1
            if unresolved == 0:
                break
            time.sleep(interval)

    # The per-job ✓/✗ lines above are written to the progress console, not the
    # logger, so they never reach ERROR_FILTER. Without this block a run in which
    # every job failed still exits 0, which silently breaks the documented CI
    # contract. Re-emit each terminal state through logging: failures at ERROR so
    # they set the exit code, timeouts at WARNING so they don't.
    complete = sum(1 for s in submissions if s.get("result") == "complete")
    failed = [s for s in submissions if s.get("result") == "failed"]
    pending = [s for s in submissions if s.get("result") not in ("complete", "failed")]
    logging.info(
        f"Job summary: {complete} complete, {len(failed)} failed, "
        f"{len(pending)} still pending after timeout."
    )
    for s in failed:
        logging.error(
            f"  FAILED  {s['job_type']:30} {s['asset_name']} — "
            f"{s.get('error_reason', 'unknown')}"
        )
    for s in pending:
        logging.warning(
            f"  PENDING {s['job_type']:30} {s['asset_name']} "
            f"(last status: {s.get('last_status', 'unknown')})"
        )
    if pending:
        # Timing out only stops the polling; it does not cancel anything. Say so,
        # because the exit code is 0 here and a bare list of PENDING lines reads
        # like the migration gave up on them.
        logging.warning(
            f"{len(pending)} job(s) were still running when polling stopped. "
            "Nothing was cancelled — they continue server-side. Re-run migrate to "
            "see the current state, or raise --wait-timeout."
        )


def _short_type(job_type):
    """Compact label for use in per-job progress lines."""
    return {IMAGE_JOB_TYPE: "image ", SBOM_JOB_TYPE: "source"}.get(job_type, job_type)


def render_summary(submissions, elapsed_seconds, account_name=None, dry_run=False):
    """Render a Table summarizing the migration: per-app counts + totals.

    In dry-run mode, the table shows what *would* be migrated (image + source
    counts per app) without complete/failed/pending columns since nothing was
    actually submitted. When account_name is supplied (e.g., during --account
    all loops), it's surfaced in the table title.
    """
    by_app = {}
    for s in submissions:
        bucket = by_app.setdefault(
            s.get("app_name", s["app_id"]),
            {"complete": 0, "failed": 0, "pending": 0, "image": 0, "source": 0},
        )
        if not dry_run:
            result = s.get("result", "pending")
            bucket[result] += 1
        bucket["image" if s["job_type"] == IMAGE_JOB_TYPE else "source"] += 1

    title = "Migration Summary"
    if account_name:
        title += f" — account [magenta]{account_name}[/]"
    if dry_run:
        title += " [yellow]\\[dry-run][/]"

    table = Table(title=title, title_style="bold", expand=False)
    table.add_column("Application", style="cyan", no_wrap=True)
    table.add_column("Images", justify="right")
    table.add_column("Sources", justify="right")
    if not dry_run:
        table.add_column("Complete", justify="right", style="green")
        table.add_column("Failed", justify="right", style="red")
        table.add_column("Pending", justify="right", style="yellow")

    for name, b in sorted(by_app.items()):
        row = [name, str(b["image"]), str(b["source"])]
        if not dry_run:
            row.extend([
                str(b["complete"]),
                str(b["failed"]) if b["failed"] else "[dim]0[/]",
                str(b["pending"]) if b["pending"] else "[dim]0[/]",
            ])
        table.add_row(*row)

    console.print(table)

    if dry_run:
        total_image = sum(b["image"] for b in by_app.values())
        total_source = sum(b["source"] for b in by_app.values())
        console.print(
            f"[yellow]\\[dry-run][/] would queue [magenta]{total_image}[/] image asset(s) "
            f"and [magenta]{total_source}[/] source asset(s) across "
            f"[cyan]{len(by_app)}[/] application(s)   [dim]({elapsed_seconds:.1f}s)[/]"
        )
    else:
        totals = {
            "complete": sum(b["complete"] for b in by_app.values()),
            "failed": sum(b["failed"] for b in by_app.values()),
            "pending": sum(b["pending"] for b in by_app.values()),
        }
        console.print(
            f"[green]✓ {totals['complete']} complete[/]   "
            f"[red]✗ {totals['failed']} failed[/]   "
            f"[yellow]· {totals['pending']} pending[/]"
            f"   [dim]({elapsed_seconds:.1f}s)[/]"
        )


def migrate(client, account_name=None):
    """Migrate every legacy application, version, and artifact to the new /apps API."""
    started = time.time()
    if client.dry_run:
        logging.info("[yellow]Dry-run mode enabled. No changes will be made.[/]")
    if not has_active_policy(client):
        return
    mode = getattr(args, "image_ref_mode", "digest")
    if mode == "digest":
        logging.info(
            "Image reference mode: [bold]digest[/] [dim](pins the digest the legacy "
            "artifact recorded; no re-pull when already analyzed)[/]"
        )
    else:
        logging.info(
            "Image reference mode: [bold yellow]tag[/] [dim](server re-resolves the "
            "tag, so assets pick up whatever it points at now)[/]"
        )
    legacy_apps = get_legacy_applications(client)
    logging.info(f"Found [bold]{len(legacy_apps)}[/] legacy application(s) to migrate.")
    submissions = []
    for app in legacy_apps:
        migrate_application(client, app, submissions)
    if not getattr(args, "no_wait", False) and not client.dry_run:
        wait_for_jobs(client, submissions, args.wait_timeout, args.wait_interval)
    if submissions:
        render_summary(
            submissions,
            time.time() - started,
            account_name=account_name,
            dry_run=client.dry_run,
        )


def delete_legacy_version(client, application_id, version_id, version_name):
    """Delete a single legacy application version (artifacts/SBOMs are unaffected)."""
    try:
        response = client.delete(
            f"{APPLICATIONS_API_ENDPOINT}/{application_id}/versions/{version_id}"
        )
        if response is None:
            return  # dry-run
        # If the parent app delete already cascaded, we'll see a 404 here — that's fine.
        if response.status_code == 404:
            logging.info(f"  Version '{version_name}' already gone.")
            return
        response.raise_for_status()
        logging.info(f"  Deleted legacy version '{version_name}'.")
    except requests.exceptions.RequestException as e:
        logging.error(f"  Failed to delete version '{version_name}': {e}")


def delete_legacy_application(client, application):
    """Delete a single legacy application and all its versions."""
    application_id = application["application_id"]
    name = application["name"]
    versions = application.get("application_versions") or []
    console.rule(
        f"[bold red]Deleting[/] [bold cyan]{name}[/] [dim]({len(versions)} version(s))[/]",
        align="left",
        style="red",
    )

    for v in versions:
        delete_legacy_version(
            client, application_id, v["application_version_id"], v["version_name"]
        )

    try:
        response = client.delete(f"{APPLICATIONS_API_ENDPOINT}/{application_id}")
        if response is None:
            return  # dry-run
        if response.status_code == 404:
            logging.info(f"Application '{name}' already gone.")
            return
        response.raise_for_status()
        logging.info(f"Deleted legacy application '{name}'.")
    except requests.exceptions.RequestException as e:
        logging.error(f"Failed to delete application '{name}': {e}")


def list_new_app_version_names(client, app_id):
    """Return the set of all version names on a new /apps app (paginated)."""
    names = set()
    cursor = None
    while True:
        params = {"limit": 1000}
        if cursor:
            params["cursor"] = cursor
        try:
            response = client.get(
                f"{APPS_API_ENDPOINT}/{app_id}/versions", params=params
            )
            response.raise_for_status()
            body = response.json()
        except requests.exceptions.RequestException as e:
            logging.warning(f"Could not list new app versions for {app_id}: {e}")
            return names
        for item in body.get("items", []):
            n = item.get("name")
            if n:
                names.add(n)
        cursor = body.get("pagination", {}).get("next_cursor")
        if not cursor:
            break
    return names


def verify_migration(client, application):
    """Check that a legacy app has a corresponding /apps entry with all non-HEAD versions.

    Returns (status, missing_versions) where status is one of:
      - "migrated": new app exists and contains every non-HEAD legacy version
      - "partial":  new app exists but is missing one or more legacy versions
      - "missing":  no new app with the same name exists
    """
    name = application["name"]
    new_app = find_new_app(client, name)
    if not new_app:
        return "missing", []
    new_app_id = new_app["system_metadata"]["id"]
    legacy_versions = [
        v["version_name"]
        for v in (application.get("application_versions") or [])
        if v["version_name"] != "HEAD"
    ]
    new_versions = list_new_app_version_names(client, new_app_id)
    missing = [v for v in legacy_versions if v not in new_versions]
    if missing:
        return "partial", missing
    return "migrated", []


def confirm(prompt):
    """Read a y/N confirmation from stdin. Defaults to no on EOF or non-y answer."""
    try:
        answer = input(prompt).strip().lower()
    except (EOFError, KeyboardInterrupt):
        return False
    return answer in ("y", "yes")


def delete_legacy(client, account_name=None):
    """Delete every legacy application and its versions, leaving artifacts intact.

    Each application is verified against /apps first; partial/missing migrations
    are skipped unless --force is passed. The user is prompted before any
    destructive action unless --yes (or --dry-run) is set.

    `account_name` is accepted for symmetry with `migrate()` so callers can pass
    it uniformly during --account=all iteration; it's currently informational
    only (the active account header is already on the client).
    """
    _ = account_name  # acknowledge the parameter; account context is on the client
    if client.dry_run:
        logging.info("Dry-run mode enabled. No changes will be made.")

    legacy_apps = get_legacy_applications(client)
    logging.info(f"Found {len(legacy_apps)} legacy application(s).")

    plan = []  # list of (application, status, missing_versions)
    for app in legacy_apps:
        status, missing = verify_migration(client, app)
        plan.append((app, status, missing))
        name = app["name"]
        non_head = [
            v for v in app.get("application_versions") or [] if v["version_name"] != "HEAD"
        ]
        if status == "migrated":
            logging.info(f"  [green]✓ OK     [/] [bold cyan]{name}[/] [dim]— {len(non_head)} version(s) migrated[/]")
        elif status == "partial":
            logging.warning(
                f"  [yellow]⚠ PARTIAL[/] [bold cyan]{name}[/] [yellow]— missing on /apps: {', '.join(missing)}[/]"
            )
        else:
            logging.warning(f"  [red]✗ MISSING[/] [bold cyan]{name}[/] [red]— no matching app on /apps[/]")

    if args.force:
        deletable = plan
    else:
        deletable = [t for t in plan if t[1] == "migrated"]

    skipped = len(plan) - len(deletable)
    if skipped:
        logging.warning(
            f"{skipped} application(s) will be SKIPPED (not fully migrated). "
            "Pass --force to delete anyway."
        )

    if not deletable:
        logging.info("Nothing to delete. Exiting.")
        return

    names = ", ".join(f"'{a['name']}'" for a, _, _ in deletable)
    if not client.dry_run and not args.yes:
        if not confirm(
            f"\nAbout to delete {len(deletable)} legacy application(s): {names}\n"
            "Underlying images, sources, and SBOMs are NOT affected.\n"
            "Proceed? [y/N]: "
        ):
            logging.info("Aborted by user.")
            return

    for app, _, _ in deletable:
        delete_legacy_application(client, app)


def main():
    """Dispatch to the requested subcommand. Iterates accounts when --account=all."""
    if args.account == "all":
        # Use admin context to enumerate accounts; per-iteration clients are
        # then created scoped to each account name.
        bootstrap = Client(args.url, args.username, args.password, "admin", dry_run=args.dry_run)
        accounts = list_enabled_accounts(bootstrap)
        logging.info(f"Iterating [bold]{len(accounts)}[/] enabled account(s): {', '.join(accounts)}")
        for acct in accounts:
            console.rule(f"[bold magenta]Account: {acct}[/]", style="magenta")
            client = Client(args.url, args.username, args.password, acct, dry_run=args.dry_run)
            if args.command == "migrate":
                migrate(client, account_name=acct)
            elif args.command == "delete-legacy":
                delete_legacy(client, account_name=acct)
    else:
        client = Client(args.url, args.username, args.password, args.account, dry_run=args.dry_run)
        if args.command == "migrate":
            migrate(client, account_name=args.account)
        elif args.command == "delete-legacy":
            delete_legacy(client, account_name=args.account)

    if ERROR_FILTER.count:
        logging.warning(f"Completed with {ERROR_FILTER.count} error(s).")
        sys.exit(1)
    logging.info("Script complete. \n")


if __name__ == "__main__":
    args = parse_args()
    # --quiet wins over the default INFO; --verbose remains independent.
    effective_level = logging.WARNING if args.quiet else args.loglevel
    setup_logging(effective_level)
    main()

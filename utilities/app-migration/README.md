# app-migration

`app_migration.py` is for upgrading from **Anchore Enterprise 5.x to 6.x**. It
migrates the 5.x application groups from the legacy `/v2/applications` API to the
`/v2/apps` API that 6.x introduced. Once you've checked that the migration worked,
it can also delete the legacy records.

Run it **after** upgrading the deployment to 6.x. The 5.x applications carry over
on the legacy API, and this script recreates them on `/v2/apps`.

For each legacy application it:

1. Creates (or reuses) an app with the same name and description on `/v2/apps`
2. Creates (or reuses) each version by name. Auto-created `HEAD` versions are skipped unless you pass `--include-head`
3. Attaches each legacy artifact as an asset by submitting an asset job:
   - **Image artifacts** become `container` assets through `add-container-image-asset`, referenced as `registry/repo:tag@sha256:...`. Because the digest is already analyzed in the account, nothing is re-pulled.
   - **Source artifacts** become `filesystem` assets through `add-sbom-asset`. The script downloads the source's CycloneDX SBOM from `/v2/sources/{uuid}/sbom/cyclonedx-json` and uploads it.
4. Polls the jobs until every one completes or fails, then prints a summary table for each app

The script is **idempotent**, so it's safe to run again. Apps, versions and assets that already exist are found by name and reused. If a job was already submitted, the server answers `409` and the script skips it. Re-running is also how you pick up jobs that were still pending when an earlier run stopped polling.

## Prerequisites

- `python3` (3.8+) with `requests` and `rich`:

  ```bash
  pip install requests rich
  ```

- An Anchore Enterprise deployment that has been upgraded from 5.x to 6.x, so it still holds the 5.x applications on the legacy `/v2/applications` API and also serves the new `/v2/apps` API
- An admin user. You need one for `--account all`, which lists every account through `/v2/accounts`.
- An **active policy** in each account being migrated. Asset jobs won't attach without one, so accounts that have no active policy are skipped and logged as an error.

## Usage

Always start with a dry run. It reads the legacy data and shows what would be created without changing anything:

```bash
python3 app_migration.py migrate \
  -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD" \
  --dry-run
```

Migrate one account, or every enabled account:

```bash
# admin account (default)
python3 app_migration.py migrate -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD"

# a specific account
python3 app_migration.py migrate -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD" -a team-a

# every enabled account
python3 app_migration.py migrate -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD" -a all
```

Once you've checked the new apps, delete the legacy records:

```bash
# preview first
python3 app_migration.py delete-legacy -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD" --dry-run

# then delete (you'll get a y/N prompt)
python3 app_migration.py delete-legacy -r http://localhost:8228 -u admin -p "$ANCHORE_PASSWORD"
```

`delete-legacy` removes only the legacy application and version records. **The underlying images, sources and SBOMs aren't touched.** Before deleting anything, it checks each legacy app against `/v2/apps`:

| Status    | Meaning                                                    | Deleted?             |
|-----------|------------------------------------------------------------|----------------------|
| `OK`      | A matching app exists with every non-`HEAD` legacy version | Yes                  |
| `PARTIAL` | The app exists but is missing one or more versions         | Only with `--force`  |
| `MISSING` | There's no app with that name on `/v2/apps`                | Only with `--force`  |

> [!NOTE]
> This check matches **app and version names only**. It doesn't confirm that every asset job finished. Make sure the last `migrate` run reported no failed or pending jobs before you delete.

## Options

These options apply to both subcommands:

| Flag | Description |
|------|-------------|
| `-r, --url` | Anchore API URL, such as `http://localhost:8228` (required) |
| `-u, --username` | Admin username (required) |
| `-p, --password` | Admin password (required) |
| `-a, --account` | The account to work on, or `all` to go through every enabled account (default: `admin`) |
| `-d, --dry-run` | Log what would happen without making any changes |
| `-v, --verbose` | Debug logging |
| `-q, --quiet` | Hide the per-step INFO lines. Section headers, progress, the summary, warnings and errors still show. |

These options are for `migrate`:

| Flag | Description |
|------|-------------|
| `--include-head` | Also migrate auto-created `HEAD` versions |
| `--image-ref-mode {digest,tag}` | `digest` (default) pins the exact image the legacy artifact recorded. `tag` sends only `registry/repo:tag`, so the server resolves it again and re-analyzes whatever the tag points at now. Use `tag` only as a fallback. |
| `--no-wait` | Return as soon as the jobs are submitted, without polling them |
| `--wait-timeout N` | How many seconds to keep polling (default: `600`) |
| `--wait-interval N` | How many seconds to wait between polls (default: `15`) |

These options are for `delete-legacy`:

| Flag | Description |
|------|-------------|
| `-y, --yes` | Skip the confirmation prompt |
| `--force` | Also delete legacy apps that are `PARTIAL` or `MISSING` |

## Exit codes

| Code | Meaning |
|------|---------|
| `0`  | Success. Jobs that were still pending when polling timed out don't count as failures: they keep running on the server. |
| `1`  | At least one error was logged (such as a failed job, a failed API call, or an account with no active policy), or authentication failed (`401`/`403`) |

## Notes and caveats

- **Image tags are required.** The `/v2/apps` API rejects a bare `repo@sha256:...` reference, so an image record with no tag can't be attached. The script logs it as an error and skips it. If an image has several tags, the alphabetically first one is used so that repeat runs pick the same name.
- **Images that share a tag.** One legacy version can hold several digests under the same tag. In `digest` mode each extra image gets a name with its digest added (`repo:tag@sha256:abcd…`) so no image is lost. In `tag` mode the script can't tell them apart, so it drops the extras and logs a warning.
- **Failed asset jobs hold on to their asset name.** If an asset job fails, the name stays taken by that failed job and can't be retried through the API. To retry, delete the new app version (`DELETE /v2/apps/{app_id}/versions/{version_id}`) and run `migrate` again. The script logs the exact path.
- **Apps get a placeholder contact.** Legacy apps had no contact, so new apps are created with the contact name `Migrated`. Change it afterward if you need to.
- **Credentials.** A password passed with `-p` shows up in shell history and in the process list. Pass it from an environment variable, as in the examples above, and run the script from a trusted host.

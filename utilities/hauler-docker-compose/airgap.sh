#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Part of the Anchore Examples Repository.
# Licensed under the Apache License, Version 2.0 (the "License").
#
# THIS FILE IS UNMAINTAINED AND PROVIDED "AS IS", WITHOUT WARRANTIES OR
# CONDITIONS OF ANY KIND. USE AT YOUR OWN RISK.
# ---------------------------------------------------------------------------
# airgap.sh — Anchore Enterprise airgap packaging and deployment helper
#
# Usage:
#   ./airgap.sh --prep      Build local DB image, pull remote images into Hauler store,
#                           export store to a transportable bundle archive.
#   ./airgap.sh --deploy    Load Hauler store from bundle, serve local registry,
#                           write .env (sets REGISTRY= for compose), bring stack up.
#   ./airgap.sh --status    Show docker compose service states.
#   ./airgap.sh --stop [--volumes]
#                           Tear down the stack, optionally removing volumes.
#
# Run --prep on the low side (internet access required).
# Run --deploy on the high/airgap side (no internet needed after bundle transfer).
#
# NOTE: --prep fetches docker-compose.yaml and Dockerfile.anchore-db from
# docs.anchore.com ONLY IF they don't already exist in this directory — a
# local, hand-edited copy of either file is never overwritten. Delete a file
# first if you want --prep to pull a fresh copy from upstream.
#
# NOTE: --deploy looks in ./bundles/ for EITHER file, in this order:
#   1. *-images.tar.zst  (the Hauler store export alone) — used directly if present,
#      no extraction needed. Requires license.yaml already present in this directory.
#   2. *-deploy-bundle.tar.gz (the full bundle) — extracted first to produce the
#      .tar.zst plus license.yaml/docker-compose.yaml/etc.
# If you already have the .tar.zst from a prior extraction, just leave it in
# ./bundles/ — you do not need to re-copy or re-extract the full .tar.gz bundle.
#
# NOTE: Feed and vulnerability data is NOT included in the Hauler bundle.
# After deployment, download feed data with:
#   anchorectl airgap feed download -l $PATH/TO/LICENSE
#   (or: anchorectl airgap feed download -k $API_KEY)
# The deployment is NOT scan-ready until that import is complete and
# 'anchorectl system status' reports all feeds as synced.
#
# NOTE: Image versions. When run from an interactive terminal, --prep and
# --deploy prompt you to confirm ANCHORE_VERSION, ANCHORE_UI_VERSION and
# REDIS_VERSION (press Enter to accept the default shown). In a
# non-interactive shell (CI/automation) the prompt is skipped. Defaults can
# be set via environment variables BEFORE invoking the script, e.g.:
#   ANCHORE_VERSION=v6.3.2 ./airgap.sh --prep
# enterprise-ui sometimes ships on its own version line (e.g. enterprise
# v6.3.2 next to enterprise-ui v6.3.1) — set it independently with
# ANCHORE_UI_VERSION:
#   ANCHORE_VERSION=v6.3.2 ANCHORE_UI_VERSION=v6.3.1 ./airgap.sh --prep
# --prep compares these against the tags in the current upstream compose file
# on docs.anchore.com and warns if a newer release is available.
# Whatever you use for --prep, use IDENTICALLY for --deploy — bundle/store
# filenames and .env are derived from these values, so a mismatch means
# --deploy will look for (or write) the wrong version.

set -euo pipefail

# ---------------------------------------------------------------------------
# Top-level variables — override via environment before invoking the script
# ---------------------------------------------------------------------------
# Defaults match the upstream Anchore Enterprise docker-compose.yaml for the
# release this example was last updated against. enterprise and enterprise-ui
# are versioned independently — check the upstream compose file for the pair.
ANCHORE_VERSION="${ANCHORE_VERSION:-v6.3.2}"
ANCHORE_UI_VERSION="${ANCHORE_UI_VERSION:-v6.3.1}"
REDIS_VERSION="${REDIS_VERSION:-7.4.6}"
BUNDLE_NAME="anchore-enterprise-${ANCHORE_VERSION}-deploy-bundle.tar.gz"
STORE_EXPORT="anchore-enterprise-${ANCHORE_VERSION}-images.tar.zst"
REGISTRY_HOST="${REGISTRY_HOST:-registry.local}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
REGISTRY="${REGISTRY_HOST}:${REGISTRY_PORT}"
HAULER_STORE="./hauler-store"
BUNDLES_DIR="./bundles"
CONFIG_FILE=".airgap-config"

# ---------------------------------------------------------------------------
# ANSI colour helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
NC='\033[0m'  # No Colour

info()    { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
prep()    { echo -e "${GREEN}[PREP]${NC} $*"; }
deploy()  { echo -e "${GREEN}[DEPLOY]${NC} $*"; }

print_usage() {
    cat <<USAGE
Anchore Enterprise airgap packaging and deployment helper.

Usage:
  $0 --prep
      Build local DB image, pull remote images into Hauler store,
      export store to a transportable bundle archive.
  $0 --deploy
      Load Hauler store from bundle, serve local registry,
      write .env (sets REGISTRY= for compose), bring stack up.
      Looks in ./bundles/ for *-images.tar.zst first (used directly,
      no extraction — requires license.yaml already present here);
      falls back to extracting *-deploy-bundle.tar.gz if no .tar.zst
      is found. If you already have the .tar.zst, just leave it in
      ./bundles/ — no need to keep/re-extract the full .tar.gz.
  $0 --status
      Show docker compose service states.
  $0 --stop [--volumes]
      Tear down the stack, optionally removing volumes.
  $0 --help
      Show this help message.

Run --prep on the low side (internet access required).
Run --deploy on the high/airgap side (no internet needed after bundle transfer).

NOTE: In an interactive terminal you are prompted to confirm image versions.
Defaults (v6.3.2 / ui v6.3.1 / redis 7.4.6) can be overridden with env vars,
e.g. ANCHORE_VERSION=v6.3.2 ANCHORE_UI_VERSION=v6.3.1 $0 --prep.
--prep warns if docs.anchore.com lists newer versions than you are bundling.
Use the SAME values for --deploy as for --prep — bundle/store filenames
and .env are derived from them.

NOTE: Feed and vulnerability data is NOT included in the Hauler bundle.
After deployment, download feed data with:
  anchorectl airgap feed download -l \$PATH/TO/LICENSE
  (or: anchorectl airgap feed download -k \$API_KEY)
The deployment is NOT scan-ready until that import is complete and
'anchorectl system status' reports all feeds as synced.
USAGE
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

check_prereqs() {
    local missing=0
    for cmd in docker hauler curl; do
        if ! command -v "${cmd}" &>/dev/null; then
            error "Required tool not found: ${cmd}"
            missing=1
        fi
    done
    if [[ ${missing} -ne 0 ]]; then
        error "Install missing prerequisites and re-run."
        exit 1
    fi
}

# Interactively confirm the image versions before pulling/deploying anything,
# so a version is never silently assumed. Each prompt defaults to whatever
# ANCHORE_VERSION/ANCHORE_UI_VERSION/REDIS_VERSION already resolved to (env
# var override, or the hardcoded default) — press Enter to accept it, or
# type a different version to override. Skipped entirely when stdin isn't a
# terminal (e.g. CI/automation), so scripted use never hangs.
confirm_versions() {
    if [[ ! -t 0 ]]; then
        info "Non-interactive shell — using ANCHORE_VERSION=${ANCHORE_VERSION}, ANCHORE_UI_VERSION=${ANCHORE_UI_VERSION}, REDIS_VERSION=${REDIS_VERSION} without prompting."
        return
    fi

    echo ""
    echo "  Confirm image versions (press Enter to accept the default shown):"
    local input

    read -r -p "  ANCHORE_VERSION (enterprise, enterprise-db) [${ANCHORE_VERSION}]: " input
    ANCHORE_VERSION="${input:-${ANCHORE_VERSION}}"

    read -r -p "  ANCHORE_UI_VERSION (enterprise-ui)          [${ANCHORE_UI_VERSION}]: " input
    ANCHORE_UI_VERSION="${input:-${ANCHORE_UI_VERSION}}"

    read -r -p "  REDIS_VERSION                                [${REDIS_VERSION}]: " input
    REDIS_VERSION="${input:-${REDIS_VERSION}}"
    echo ""

    # BUNDLE_NAME/STORE_EXPORT are derived from ANCHORE_VERSION — recompute
    # in case the prompt just changed it.
    BUNDLE_NAME="anchore-enterprise-${ANCHORE_VERSION}-deploy-bundle.tar.gz"
    STORE_EXPORT="anchore-enterprise-${ANCHORE_VERSION}-images.tar.zst"

    info "Using ANCHORE_VERSION=${ANCHORE_VERSION}, ANCHORE_UI_VERSION=${ANCHORE_UI_VERSION}, REDIS_VERSION=${REDIS_VERSION}"
}

# Prompt for secrets interactively, write CONFIG_FILE (chmod 600)
prompt_and_write_config() {
    warn "No ${CONFIG_FILE} found."
    echo ""
    echo "  Enter deployment secrets below. Input will not echo."
    echo "  These will be saved to ${CONFIG_FILE} (chmod 600) for reuse."
    echo ""

    local admin_pass auth_secret pg_pass

    while true; do
        read -r -s -p "  ANCHORE_ADMIN_PASSWORD: " admin_pass; echo
        [[ -n "${admin_pass}" ]] && break
        warn "  Value cannot be empty."
    done

    while true; do
        read -r -s -p "  ANCHORE_AUTH_SECRET:    " auth_secret; echo
        [[ -n "${auth_secret}" ]] && break
        warn "  Value cannot be empty."
    done

    while true; do
        read -r -s -p "  POSTGRES_PASSWORD:      " pg_pass; echo
        [[ -n "${pg_pass}" ]] && break
        warn "  Value cannot be empty."
    done

    cat > "${CONFIG_FILE}" <<EOF
ANCHORE_ADMIN_PASSWORD=${admin_pass}
ANCHORE_AUTH_SECRET=${auth_secret}
POSTGRES_PASSWORD=${pg_pass}
EOF
    chmod 600 "${CONFIG_FILE}"
    info "Secrets written to ${CONFIG_FILE} (mode 600)."
}

# Load config: source if present, otherwise prompt
load_config() {
    if [[ -f "${CONFIG_FILE}" ]]; then
        info "Loading secrets from ${CONFIG_FILE}."
        # shellcheck source=/dev/null
        source "${CONFIG_FILE}"
    else
        prompt_and_write_config
        # shellcheck source=/dev/null
        source "${CONFIG_FILE}"
    fi

    # Validate all three are now set and non-empty
    local missing=0
    for var in ANCHORE_ADMIN_PASSWORD ANCHORE_AUTH_SECRET POSTGRES_PASSWORD; do
        if [[ -z "${!var:-}" ]]; then
            error "Variable ${var} is empty after loading config."
            missing=1
        fi
    done
    if [[ ${missing} -ne 0 ]]; then
        exit 1
    fi
}

# Wait for an HTTP endpoint to return 2xx/3xx, up to max_wait seconds
wait_for_http() {
    local url="$1"
    local max_wait="${2:-30}"
    local elapsed=0
    info "Waiting for ${url} (up to ${max_wait}s)..."
    until curl -sf --max-time 2 "${url}" &>/dev/null; do
        sleep 2
        elapsed=$((elapsed + 2))
        if [[ ${elapsed} -ge ${max_wait} ]]; then
            error "Timed out waiting for ${url}"
            return 1
        fi
    done
    info "${url} is ready."
}

# Download a file from upstream only if it's not already present locally,
# so local customizations (e.g. a hand-edited docker-compose.yaml) survive
# repeated --prep runs. Delete the local file to force a fresh fetch.
fetch_if_missing() {
    local url="$1"
    local dest="$2"
    if [[ -f "${dest}" ]]; then
        info "${dest} already exists locally — skipping fetch (delete it to pull a fresh copy from upstream)."
        return
    fi
    prep "Fetching ${dest} from ${url}..."
    local tmp
    tmp="$(mktemp)"
    curl -sSfL "${url}" -o "${tmp}"
    mv "${tmp}" "${dest}"
    info "${dest} fetched."
}

# Compare the versions being bundled with the tags in the current upstream
# compose file on docs.anchore.com. Informational only — never fails --prep.
UPSTREAM_COMPOSE_URL="https://docs.anchore.com/current/docs/deployment/docker_compose/docker-compose.yaml"

check_upstream_versions() {
    local tmp up_ent up_ui up_redis
    tmp="$(mktemp)"
    if ! curl -sSfL --max-time 15 "${UPSTREAM_COMPOSE_URL}" -o "${tmp}" 2>/dev/null; then
        warn "Could not fetch ${UPSTREAM_COMPOSE_URL} to check for newer releases — skipping."
        rm -f "${tmp}"
        return 0
    fi
    up_ent="$(grep -oE 'anchore/enterprise:[^"[:space:]]+' "${tmp}" | head -1 | cut -d: -f2 || true)"
    up_ui="$(grep -oE 'anchore/enterprise-ui:[^"[:space:]]+' "${tmp}" | head -1 | cut -d: -f2 || true)"
    up_redis="$(grep -oE 'library/redis:[^"[:space:]]+' "${tmp}" | head -1 | cut -d: -f2 || true)"
    rm -f "${tmp}"

    info "Latest upstream compose: enterprise=${up_ent:-?} enterprise-ui=${up_ui:-?} redis=${up_redis:-?}"
    local mismatch=0
    [[ -n "${up_ent}"   && "${up_ent}"   != "${ANCHORE_VERSION}" ]]    && mismatch=1
    [[ -n "${up_ui}"    && "${up_ui}"    != "${ANCHORE_UI_VERSION}" ]] && mismatch=1
    [[ -n "${up_redis}" && "${up_redis}" != "${REDIS_VERSION}" ]]      && mismatch=1
    if [[ ${mismatch} -eq 1 ]]; then
        warn "Bundling enterprise=${ANCHORE_VERSION} enterprise-ui=${ANCHORE_UI_VERSION} redis=${REDIS_VERSION},"
        warn "which differs from the latest upstream release above. That is fine if intentional;"
        warn "to bundle the latest, re-run with:"
        warn "  ANCHORE_VERSION=${up_ent} ANCHORE_UI_VERSION=${up_ui} REDIS_VERSION=${up_redis} $0 --prep"
        warn "and review the upstream compose file for new settings."
    fi
}

# ---------------------------------------------------------------------------
# --prep mode
# ---------------------------------------------------------------------------

HAULER_REGISTRY_PID_FILE=".hauler-registry.pid"

do_prep() {
    prep "=== Anchore Enterprise Airgap Prep ==="
    prep "Checking prerequisites..."
    check_prereqs

    confirm_versions
    check_upstream_versions
    prep "=== Building/pulling version ${ANCHORE_VERSION} ==="

    fetch_if_missing \
        "https://docs.anchore.com/current/docs/deployment/docker_compose/docker-compose.yaml" \
        "./docker-compose.yaml"
    fetch_if_missing \
        "https://docs.anchore.com/current/docs/deployment/docker_compose/Dockerfile.anchore-db" \
        "./Dockerfile.anchore-db"

    prep "Checking license.yaml..."
    if [[ ! -f "./license.yaml" ]]; then
        error "license.yaml not found in current directory. Cannot proceed."
        exit 1
    fi

    # Load / prompt for secrets
    load_config

    # -----------------------------------------------------------------
    # Check Docker Hub auth by attempting a dry-run pull
    # -----------------------------------------------------------------
    prep "Checking Docker Hub authentication for anchore/enterprise:${ANCHORE_VERSION}..."
    local pull_log
    pull_log="$(mktemp)"
    if ! docker pull "docker.io/anchore/enterprise:${ANCHORE_VERSION}" --quiet --disable-content-trust 2>"${pull_log}"; then
        # Distinguish auth errors from other failures
        if grep -qiE "unauthorized|access denied|authentication required|login" "${pull_log}" 2>/dev/null; then
            error "Cannot pull anchore/enterprise:${ANCHORE_VERSION}."
            error "Run:  docker login docker.io"
            error "Then re-run this script."
            exit 1
        fi
        # Non-auth failure — still exit with context
        error "docker pull failed. Check the output below and resolve before retrying:"
        cat "${pull_log}" >&2
        exit 1
    fi
    rm -f "${pull_log}"
    info "Docker Hub auth confirmed."

    # -----------------------------------------------------------------
    # Build the local DB image (requires apt/internet access)
    # -----------------------------------------------------------------
    prep "Building local DB image: anchore/enterprise-db:${ANCHORE_VERSION}..."
    docker build \
        -t "anchore/enterprise-db:${ANCHORE_VERSION}" \
        -f Dockerfile.anchore-db \
        .
    info "anchore/enterprise-db:${ANCHORE_VERSION} built successfully."

    # -----------------------------------------------------------------
    # Add images to Hauler store
    # -----------------------------------------------------------------
    mkdir -p "${HAULER_STORE}"

    prep "Adding docker.io/anchore/enterprise:${ANCHORE_VERSION} to Hauler store..."
    hauler store add image \
        "docker.io/anchore/enterprise:${ANCHORE_VERSION}" \
        --store "${HAULER_STORE}"

    prep "Adding docker.io/anchore/enterprise-ui:${ANCHORE_UI_VERSION} to Hauler store..."
    hauler store add image \
        "docker.io/anchore/enterprise-ui:${ANCHORE_UI_VERSION}" \
        --store "${HAULER_STORE}"

    prep "Adding docker.io/library/redis:${REDIS_VERSION} to Hauler store..."
    hauler store add image \
        "docker.io/library/redis:${REDIS_VERSION}" \
        --store "${HAULER_STORE}"

    # Locally built image: fetch straight from the local Docker daemon
    prep "Adding anchore/enterprise-db:${ANCHORE_VERSION} to Hauler store (--local)..."
    hauler store add image \
        "anchore/enterprise-db:${ANCHORE_VERSION}" \
        --store "${HAULER_STORE}" \
        --local

    # -----------------------------------------------------------------
    # Add files to Hauler store
    # -----------------------------------------------------------------
    prep "Adding license.yaml to Hauler store..."
    hauler store add file ./license.yaml --store "${HAULER_STORE}"

    prep "Adding docker-compose.yaml to Hauler store..."
    hauler store add file ./docker-compose.yaml --store "${HAULER_STORE}"

    # -----------------------------------------------------------------
    # Export Hauler store
    # -----------------------------------------------------------------
    mkdir -p "${BUNDLES_DIR}"
    prep "Exporting Hauler store to ${BUNDLES_DIR}/${STORE_EXPORT}..."
    hauler store save \
        --filename "${BUNDLES_DIR}/${STORE_EXPORT}" \
        --store "${HAULER_STORE}"

    # -----------------------------------------------------------------
    # Create deployment bundle tarball
    # Content: images store + license.yaml + docker-compose.yaml +
    #          Dockerfile.anchore-db + airgap.sh
    # -----------------------------------------------------------------
    prep "Creating deployment bundle: ${BUNDLES_DIR}/${BUNDLE_NAME}..."
    tar -czf "${BUNDLES_DIR}/${BUNDLE_NAME}" \
        -C "${BUNDLES_DIR}" "${STORE_EXPORT}" \
        -C "$(pwd)" license.yaml docker-compose.yaml Dockerfile.anchore-db airgap.sh

    # -----------------------------------------------------------------
    # Summary
    # -----------------------------------------------------------------
    local bundle_path
    bundle_path="$(pwd)/${BUNDLES_DIR}/${BUNDLE_NAME}"
    local bundle_size
    bundle_size="$(du -sh "${bundle_path}" | cut -f1)"
    local sha256
    sha256="$(sha256sum "${bundle_path}" | awk '{print $1}')"

    echo ""
    info "===== PREP COMPLETE ====="
    info "Bundle path : ${bundle_path}"
    info "Bundle size : ${bundle_size}"
    info "SHA-256     : ${sha256}"
    echo ""
    warn "IMAGES BUNDLED:"
    warn "  docker.io/anchore/enterprise:${ANCHORE_VERSION}"
    warn "  docker.io/anchore/enterprise-ui:${ANCHORE_UI_VERSION}"
    warn "  docker.io/library/redis:${REDIS_VERSION}"
    warn "  anchore/enterprise-db:${ANCHORE_VERSION}  (locally built)"
    echo ""
    info "Transfer instructions:"
    info "  1. Copy ${bundle_path} to the airgap host."
    info "  2. On the airgap host, run:  ./airgap.sh --deploy"
    echo ""
    warn "AIRGAP FEED SYNC NOTE:"
    warn "  Feed/vulnerability data is NOT in this bundle."
    warn "  After deployment, download feed data with:"
    warn "    anchorectl airgap feed download -l \$PATH/TO/LICENSE"
    warn "    (or: anchorectl airgap feed download -k \$API_KEY)"
    warn "  The deployment is NOT scan-ready until all feeds report as synced."
}

# ---------------------------------------------------------------------------
# --deploy mode
# ---------------------------------------------------------------------------


write_env_file() {
    deploy "Writing .env file..."
    cat > .env <<ENVFILE
ANCHORE_ADMIN_PASSWORD=${ANCHORE_ADMIN_PASSWORD}
ANCHORE_AUTH_SECRET=${ANCHORE_AUTH_SECRET}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
ANCHORE_DATA_SYNC_AUTO_SYNC_ENABLED=false
ANCHORE_VERSION=${ANCHORE_VERSION}
ANCHORE_UI_VERSION=${ANCHORE_UI_VERSION}
REDIS_VERSION=${REDIS_VERSION}
REGISTRY=${REGISTRY}
ENVFILE
    chmod 600 .env
    info ".env written (mode 600) — REGISTRY=${REGISTRY} will redirect all images to the local registry."
}

cleanup_deploy_registry() {
    if [[ -f "${HAULER_REGISTRY_PID_FILE}" ]]; then
        local pid
        pid=$(cat "${HAULER_REGISTRY_PID_FILE}")
        if kill -0 "${pid}" 2>/dev/null; then
            warn "Deploy failed — stopping Hauler registry (PID ${pid})..."
            kill "${pid}" || true
        fi
        rm -f "${HAULER_REGISTRY_PID_FILE}"
    fi
}

do_deploy() {
    deploy "=== Anchore Enterprise Airgap Deploy ==="
    deploy "Checking prerequisites..."
    check_prereqs

    confirm_versions
    deploy "=== Deploying version ${ANCHORE_VERSION} ==="

    # -----------------------------------------------------------------
    # Locate required files
    # -----------------------------------------------------------------
    local have_bundle=0
    local have_store=0

    [[ -f "${BUNDLES_DIR}/${BUNDLE_NAME}" ]] && have_bundle=1
    [[ -f "${BUNDLES_DIR}/${STORE_EXPORT}" ]] && have_store=1

    if [[ ${have_bundle} -eq 0 && ${have_store} -eq 0 ]]; then
        error "Neither ${BUNDLES_DIR}/${BUNDLE_NAME} nor ${BUNDLES_DIR}/${STORE_EXPORT} found."
        error "Transfer the bundle archive to this host and place it in ${BUNDLES_DIR}/, then re-run."
        exit 1
    fi

    if [[ ${have_bundle} -eq 1 && ${have_store} -eq 0 ]]; then
        # license.yaml check — it will be extracted from the bundle
        deploy "Bundle archive found: ${BUNDLES_DIR}/${BUNDLE_NAME}"
        deploy "Extracting bundle..."
        mkdir -p "${BUNDLES_DIR}"
        tar -xzf "${BUNDLES_DIR}/${BUNDLE_NAME}" -C "$(pwd)"
        info "Bundle extracted."
    else
        deploy "Store export found directly: ${BUNDLES_DIR}/${STORE_EXPORT}"
        if [[ ! -f "./license.yaml" ]]; then
            error "license.yaml not found. Either use the full bundle archive or copy license.yaml manually."
            exit 1
        fi
    fi

    # Load / prompt for secrets
    load_config

    # -----------------------------------------------------------------
    # Load Hauler store
    # -----------------------------------------------------------------
    deploy "Loading Hauler store from ${BUNDLES_DIR}/${STORE_EXPORT}..."
    mkdir -p "${HAULER_STORE}"
    hauler store load --filename "${BUNDLES_DIR}/${STORE_EXPORT}" --store "${HAULER_STORE}"
    info "Hauler store loaded."

    # -----------------------------------------------------------------
    # Start Hauler registry
    # -----------------------------------------------------------------
    deploy "Starting Hauler registry on port ${REGISTRY_PORT}..."
    hauler store serve registry \
        --port "${REGISTRY_PORT}" \
        --store "${HAULER_STORE}" &
    echo $! > "${HAULER_REGISTRY_PID_FILE}"
    info "Hauler registry PID: $(cat "${HAULER_REGISTRY_PID_FILE}")"

    # If anything below fails, kill the registry we just started so a retry
    # isn't blocked by a zombie process still holding the port. Cleared once
    # the deploy fully succeeds — --stop is then responsible for tearing it down.
    trap cleanup_deploy_registry EXIT

    wait_for_http "http://localhost:${REGISTRY_PORT}/v2/" 30
    info "Hauler registry is serving the store's images directly at ${REGISTRY} — no separate copy/push needed."

    # -----------------------------------------------------------------
    # Write .env and override file
    # -----------------------------------------------------------------
    write_env_file

    # -----------------------------------------------------------------
    # /etc/hosts hint
    # -----------------------------------------------------------------
    if [[ "${REGISTRY_HOST}" == "registry.local" ]]; then
        warn "HOSTS FILE: Ensure the following entry exists on this host:"
        warn "  127.0.0.1  registry.local"
        warn "  Add it with:  echo '127.0.0.1  registry.local' | sudo tee -a /etc/hosts"
    fi

    # -----------------------------------------------------------------
    # Validate compose config before bringing stack up
    # -----------------------------------------------------------------
    deploy "Validating docker compose config..."
    docker compose config --quiet
    info "Compose config is valid."

    # -----------------------------------------------------------------
    # Bring the stack up
    # -----------------------------------------------------------------
    deploy "Starting Anchore Enterprise stack..."
    docker compose up -d
    info "Stack started. Polling service health..."

    # -----------------------------------------------------------------
    # Poll for all services running/healthy (up to 3 minutes)
    # -----------------------------------------------------------------
    local max_wait=180
    local elapsed=0
    local interval=5
    while [[ ${elapsed} -lt ${max_wait} ]]; do
        sleep ${interval}
        elapsed=$((elapsed + interval))
        echo ""
        deploy "--- Status at ${elapsed}s ---"
        docker compose ps --format "table {{.Name}}\t{{.Status}}"
        # Check if any service is still starting (not healthy/running)
        local still_starting
        still_starting=$(docker compose ps --format "{{.Status}}" 2>/dev/null | \
            grep -cvE "(healthy|running|exited \(0\))" || true)
        if [[ ${still_starting} -eq 0 ]]; then
            info "All services are healthy/running."
            break
        fi
        if [[ ${elapsed} -ge ${max_wait} ]]; then
            warn "Timed out waiting for all services. Check 'docker compose ps' and logs."
        fi
    done

    # -----------------------------------------------------------------
    # Summary
    # -----------------------------------------------------------------
    echo ""
    info "===== DEPLOY COMPLETE ====="
    echo ""
    info "IMAGE MAPPING (original -> airgap registry):"
    info "  docker.io/anchore/enterprise:${ANCHORE_VERSION}    ->  ${REGISTRY}/anchore/enterprise:${ANCHORE_VERSION}"
    info "  docker.io/anchore/enterprise-ui:${ANCHORE_UI_VERSION} ->  ${REGISTRY}/anchore/enterprise-ui:${ANCHORE_UI_VERSION}"
    info "  docker.io/library/redis:${REDIS_VERSION}           ->  ${REGISTRY}/library/redis:${REDIS_VERSION}"
    info "  anchore/enterprise-db:${ANCHORE_VERSION} (local)   ->  ${REGISTRY}/anchore/enterprise-db:${ANCHORE_VERSION}"
    echo ""
    info "ACCESS URLS:"
    info "  UI  : http://localhost:3000"
    info "  API : http://localhost:8228/v2/health"
    echo ""
    warn "AIRGAP FEED SYNC — DEPLOYMENT IS NOT SCAN-READY YET"
    warn "  Feed and vulnerability data is NOT included in the bundle."
    warn "  Download feed data manually with:"
    warn "    anchorectl airgap feed download -l \$PATH/TO/LICENSE"
    warn "    (or: anchorectl airgap feed download -k \$API_KEY)"
    warn "  Do NOT consider this deployment scan-ready until"
    warn "  'anchorectl system status' reports all feeds as synced."

    # Deploy fully succeeded — leave the registry running; --stop tears it down.
    trap - EXIT
}

# ---------------------------------------------------------------------------
# --status mode
# ---------------------------------------------------------------------------

do_status() {
    docker compose ps
}

# ---------------------------------------------------------------------------
# --stop mode
# ---------------------------------------------------------------------------

do_stop() {
    local remove_volumes=0
    for arg in "$@"; do
        [[ "${arg}" == "--volumes" ]] && remove_volumes=1
    done

    if [[ ${remove_volumes} -eq 1 ]]; then
        warn "Removing stack AND volumes..."
        docker compose down --volumes
    else
        info "Stopping stack (preserving volumes)..."
        docker compose down
    fi

    # Kill Hauler registry if PID file exists
    if [[ -f "${HAULER_REGISTRY_PID_FILE}" ]]; then
        local pid
        pid=$(cat "${HAULER_REGISTRY_PID_FILE}")
        if kill -0 "${pid}" 2>/dev/null; then
            info "Stopping Hauler registry (PID ${pid})..."
            kill "${pid}" || true
        fi
        rm -f "${HAULER_REGISTRY_PID_FILE}"
    fi
    info "Stack stopped."
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

if [[ $# -eq 0 ]]; then
    error "No mode specified."
    print_usage
    exit 1
fi

MODE="$1"
shift

case "${MODE}" in
    -h|--help)
        print_usage
        ;;
    --prep)
        do_prep
        ;;
    --deploy)
        do_deploy
        ;;
    --status)
        do_status
        ;;
    --stop)
        do_stop "$@"
        ;;
    *)
        error "Unknown mode: ${MODE}"
        print_usage
        exit 1
        ;;
esac

#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Part of the Anchore Examples Repository.
# Licensed under the Apache License, Version 2.0 (the "License").
#
# THIS FILE IS UNMAINTAINED AND PROVIDED "AS IS", WITHOUT WARRANTIES OR
# CONDITIONS OF ANY KIND. USE AT YOUR OWN RISK.
# ---------------------------------------------------------------------------
# airgap.sh: package the Anchore Enterprise Helm chart and its images with
# Hauler, then install it on an air-gapped Kubernetes cluster.
#
# Usage:
#   ./airgap.sh --prep                 Low side: pull chart + images into a Hauler
#                                      store and write a transferable bundle.
#   ./airgap.sh --deploy               High side: load the bundle, publish it to a
#                                      registry the nodes trust, helm install.
#   ./airgap.sh --status               helm status + pods.
#   ./airgap.sh --uninstall [--purge]  helm uninstall (and delete the namespace).
#
# Versions and site settings live in versions.env. Chart overrides live in
# values-airgap.yaml. See README.md.
#
# NOTE: Feed and vulnerability data is NOT included in the bundle. After
# deployment, import feeds with the anchorectl air-gapped feed workflow:
#   anchorectl airgap feed download -l $PATH/TO/LICENSE
#   (or: anchorectl airgap feed download -k $API_KEY)
# The deployment is NOT scan-ready until 'anchorectl system status' reports
# all feeds as synced.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# ---------------------------------------------------------------------------
# Settings: versions.env sets defaults; environment variables win.
# ---------------------------------------------------------------------------
if [[ -f ./versions.env ]]; then
    # shellcheck source=/dev/null
    source ./versions.env
else
    echo "[ERROR] versions.env not found next to airgap.sh." >&2
    exit 1
fi

HAULER_STORE="./hauler-store"
BUNDLES_DIR="./bundles"
CONFIG_FILE=".airgap-config"
GENERATED_VALUES="values-generated.yaml"
HAULER_REGISTRY_PID_FILE=".hauler-registry.pid"
HAULER_SERVE_DIR="./hauler-registry"

set_derived_names() {
    CHART_TGZ="${CHART_NAME}-${CHART_VERSION}.tgz"
    STORE_EXPORT="anchore-enterprise-helm-${CHART_VERSION}-store.tar.zst"
    BUNDLE_NAME="anchore-enterprise-helm-${CHART_VERSION}-deploy-bundle.tar.gz"
    IMAGES_LIST="images-${CHART_VERSION}.txt"
    DEFAULT_VALUES="${CHART_NAME}-${CHART_VERSION}-default-values.yaml"
}
set_derived_names

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
NC='\033[0m'

info()    { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
prep()    { echo -e "${GREEN}[PREP]${NC} $*"; }
deploy()  { echo -e "${GREEN}[DEPLOY]${NC} $*"; }

is_true() { [[ "${1,,}" == "true" || "$1" == "1" || "${1,,}" == "yes" ]]; }

print_feed_warning() {
    warn "AIRGAP FEED SYNC: DEPLOYMENT IS NOT SCAN-READY YET"
    warn "  Feed and vulnerability data is NOT included in the bundle."
    warn "  Import feed data with the anchorectl air-gapped workflow:"
    warn "    anchorectl airgap feed download -l \$PATH/TO/LICENSE"
    warn "    (or: anchorectl airgap feed download -k \$API_KEY)"
    warn "  https://docs.anchore.com/current/docs/configuration/feeds/air_gapped/"
    warn "  Do NOT consider this deployment scan-ready until"
    warn "  'anchorectl system status' reports all feeds as synced."
}

print_usage() {
    cat <<USAGE
Anchore Enterprise Helm air-gap helper (Hauler).

Usage:
  $0 --prep
      Low side. Downloads chart ${CHART_NAME} ${CHART_VERSION} from ${CHART_REPO},
      renders it with values-discovery.yaml + values-airgap.yaml to find every
      image it deploys, adds chart + images to a Hauler store, and writes
      ${BUNDLES_DIR}/<...>-deploy-bundle.tar.gz.
  $0 --deploy
      High side. Loads the Hauler store, publishes it (REGISTRY_MODE=copy:
      push to TARGET_REGISTRY; REGISTRY_MODE=serve: run a Hauler registry on
      this host), creates the namespace / license / pull secrets, and runs
      helm upgrade --install from the mirrored OCI chart.
  $0 --status
      helm status and pod list for the release.
  $0 --uninstall [--purge]
      helm uninstall and stop a served Hauler registry. --purge also deletes
      the namespace (including the license and pull secrets).
      Your external PostgreSQL database is never touched.
  $0 --help

Settings come from versions.env; environment variables override it, e.g.
  CHART_VERSION=4.7.0 REGISTRY_MODE=copy TARGET_REGISTRY=harbor.example/anchore $0 --deploy
Use the SAME CHART_VERSION for --prep and --deploy.

NOTE: Feed and vulnerability data is NOT included in the bundle. After
deployment, import it with 'anchorectl airgap feed'. The deployment is NOT
scan-ready until 'anchorectl system status' reports all feeds as synced.
USAGE
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

check_prereqs() {
    local missing=0
    for cmd in "$@"; do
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

# Prompt to confirm the chart version (interactive terminals only).
confirm_versions() {
    if [[ ! -t 0 ]]; then
        info "Non-interactive shell: using CHART_VERSION=${CHART_VERSION} without prompting."
        return
    fi
    echo ""
    echo "  Confirm the chart version (press Enter to accept the default shown):"
    local input
    read -r -p "  CHART_VERSION (${CHART_NAME} chart) [${CHART_VERSION}]: " input
    CHART_VERSION="${input:-${CHART_VERSION}}"
    echo ""
    set_derived_names
    info "Using chart ${CHART_NAME} ${CHART_VERSION}"
}

# Informational only: warn if a newer chart exists upstream. Never fails.
check_upstream_versions() {
    local latest_chart latest_app meta
    if ! meta="$(helm show chart "${CHART_NAME}" --repo "${CHART_REPO}" 2>/dev/null)"; then
        warn "Could not query ${CHART_REPO} for the latest chart version. Skipping check."
        return 0
    fi
    latest_chart="$(awk '/^version:/ {print $2}' <<<"${meta}")"
    latest_app="$(awk '/^appVersion:/ {print $2}' <<<"${meta}")"
    info "Latest upstream chart: ${CHART_NAME} ${latest_chart:-?} (Anchore Enterprise ${latest_app:-?})"
    if [[ -n "${latest_chart}" && "${latest_chart}" != "${CHART_VERSION}" ]]; then
        warn "You are bundling chart ${CHART_VERSION}, which is not the latest (${latest_chart})."
        warn "That is fine if intentional. To bundle the latest, re-run with:"
        warn "  CHART_VERSION=${latest_chart} $0 --prep"
        warn "and first check values-airgap.yaml against the new chart defaults (see README)."
    fi
}

wait_for_http() {
    local url="$1" max_wait="${2:-30}" elapsed=0
    info "Waiting for ${url} (up to ${max_wait}s)..."
    until curl -skf --max-time 2 "${url}" &>/dev/null; do
        sleep 2
        elapsed=$((elapsed + 2))
        if [[ ${elapsed} -ge ${max_wait} ]]; then
            error "Timed out waiting for ${url}"
            return 1
        fi
    done
    info "${url} is ready."
}

# Quote a string as a JSON (and therefore YAML) string literal.
json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "${s}"
}

random_alnum() {
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-32}" || true
}

# Extract every container image reference from rendered manifests on stdin.
extract_images() {
    grep -oE '^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]*["'"'"']?[^"'"'"'[:space:]]+' \
        | sed -E 's/.*image:[[:space:]]*["'"'"']?//' \
        | sort -u
}

# The registry (and optional path) that images are published to.
mirror_registry() {
    if [[ "${REGISTRY_MODE}" == "serve" ]]; then
        echo "${SERVE_HOST}:${REGISTRY_PORT}"
    else
        echo "${TARGET_REGISTRY}"
    fi
}

# Where helm on THIS host pulls the chart from.
chart_registry() {
    if [[ "${REGISTRY_MODE}" == "serve" ]]; then
        echo "localhost:${REGISTRY_PORT}"
    else
        echo "${TARGET_REGISTRY}"
    fi
}

helm_registry_flags() {
    local flags=()
    if [[ "${REGISTRY_MODE}" == "serve" ]]; then
        [[ -z "${SERVE_TLS_CERT}" ]] && flags+=(--plain-http)
        [[ -n "${SERVE_TLS_CERT}" ]] && flags+=(--insecure-skip-tls-verify)
    else
        is_true "${REGISTRY_PLAIN_HTTP}" && flags+=(--plain-http)
        is_true "${REGISTRY_INSECURE}" && flags+=(--insecure-skip-tls-verify)
    fi
    echo "${flags[@]+"${flags[@]}"}"
}

# ---------------------------------------------------------------------------
# --prep
# ---------------------------------------------------------------------------

do_prep() {
    prep "=== Anchore Enterprise Helm Airgap Prep ==="
    check_prereqs helm hauler tar sha256sum

    confirm_versions
    check_upstream_versions

    if [[ ! -f ./license.yaml ]]; then
        error "license.yaml not found in ${SCRIPT_DIR}. Copy your Anchore Enterprise license here first."
        exit 1
    fi

    mkdir -p "${BUNDLES_DIR}"

    # -----------------------------------------------------------------
    # Chart: download the exact version and keep its defaults for diffing
    # -----------------------------------------------------------------
    prep "Downloading chart ${CHART_NAME} ${CHART_VERSION} from ${CHART_REPO}..."
    rm -f "${BUNDLES_DIR}/${CHART_TGZ}"
    helm pull "${CHART_NAME}" --repo "${CHART_REPO}" --version "${CHART_VERSION}" -d "${BUNDLES_DIR}"
    local app_version
    app_version="$(helm show chart "${BUNDLES_DIR}/${CHART_TGZ}" | awk '/^appVersion:/ {print $2}')"
    info "Chart ${CHART_VERSION} deploys Anchore Enterprise ${app_version}."
    # shellcheck disable=SC2153  # APP_VERSION comes from versions.env
    if [[ -n "${app_version}" && "${app_version#v}" != "${APP_VERSION#v}" ]]; then
        warn "versions.env says APP_VERSION=${APP_VERSION}; the chart says ${app_version}. Update versions.env to keep it accurate."
    fi

    helm show values "${BUNDLES_DIR}/${CHART_TGZ}" > "${BUNDLES_DIR}/${DEFAULT_VALUES}"
    info "Chart defaults saved to ${BUNDLES_DIR}/${DEFAULT_VALUES}. Diff it against the previous version when upgrading."

    # -----------------------------------------------------------------
    # Images: render the chart with the values you will deploy
    #
    # We do not use "hauler store add chart --add-images": it also scans the
    # vendored Bitnami Redis subchart's own defaults (an image tag that no
    # longer exists on Docker Hub) and aborts, and it can't see the values
    # you deploy with. Rendering with helm gives exactly the deployed images.
    # -----------------------------------------------------------------
    prep "Rendering chart to discover images (values-discovery.yaml + values-airgap.yaml)..."
    helm template "${RELEASE_NAME}" "${BUNDLES_DIR}/${CHART_TGZ}" \
        --namespace "${NAMESPACE}" \
        --kube-version "${KUBE_VERSION}" \
        -f values-discovery.yaml \
        -f values-airgap.yaml \
        | extract_images > "${BUNDLES_DIR}/${IMAGES_LIST}"

    if [[ ! -s "${BUNDLES_DIR}/${IMAGES_LIST}" ]]; then
        error "No images found when rendering the chart. Check values-airgap.yaml."
        exit 1
    fi
    for expected in anchore/enterprise anchore/enterprise-ui redis kubectl; do
        if ! grep -qE "/${expected}[:@]" "${BUNDLES_DIR}/${IMAGES_LIST}"; then
            warn "Expected an image matching '${expected}' but none was rendered. Check the chart version and values-airgap.yaml."
        fi
    done
    info "Images to bundle:"
    sed 's/^/         /' "${BUNDLES_DIR}/${IMAGES_LIST}"

    # -----------------------------------------------------------------
    # Hauler store (fresh each run so old versions don't pile up)
    # -----------------------------------------------------------------
    if [[ -d "${HAULER_STORE}" ]]; then
        prep "Removing previous ${HAULER_STORE} so only chart ${CHART_VERSION} content is bundled..."
        rm -rf "${HAULER_STORE}"
    fi
    mkdir -p "${HAULER_STORE}"

    prep "Adding chart to Hauler store..."
    hauler store add chart "${BUNDLES_DIR}/${CHART_TGZ}" --repo . --store "${HAULER_STORE}"

    local image
    while IFS= read -r image; do
        [[ -z "${image}" ]] && continue
        if [[ "${image}" == *@sha256:* || -z "${PLATFORM}" ]]; then
            # Digest-pinned images must keep their full multi-arch index;
            # filtering by platform changes the digest and the chart's pin
            # would no longer resolve in the mirror.
            prep "Adding image ${image} (all platforms)..."
            hauler store add image "${image}" --store "${HAULER_STORE}"
        else
            prep "Adding image ${image} (${PLATFORM})..."
            hauler store add image "${image}" --platform "${PLATFORM}" --store "${HAULER_STORE}"
        fi
    done < "${BUNDLES_DIR}/${IMAGES_LIST}"

    # license.yaml is deliberately NOT added to the Hauler store: in copy mode
    # the whole store is pushed to a shared registry. It travels in the
    # outer bundle tarball only.

    hauler store info --store "${HAULER_STORE}"

    # -----------------------------------------------------------------
    # Export
    # -----------------------------------------------------------------
    prep "Saving Hauler store to ${BUNDLES_DIR}/${STORE_EXPORT}..."
    rm -f "${BUNDLES_DIR}/${STORE_EXPORT}"
    hauler store save --filename "${BUNDLES_DIR}/${STORE_EXPORT}" --store "${HAULER_STORE}"

    prep "Creating deployment bundle ${BUNDLES_DIR}/${BUNDLE_NAME}..."
    tar -czf "${BUNDLES_DIR}/${BUNDLE_NAME}" \
        airgap.sh versions.env values-airgap.yaml values-discovery.yaml license.yaml \
        "${BUNDLES_DIR#./}/${STORE_EXPORT}" \
        "${BUNDLES_DIR#./}/${IMAGES_LIST}" \
        "${BUNDLES_DIR#./}/${DEFAULT_VALUES}"

    local bundle_path bundle_size sha256
    bundle_path="${SCRIPT_DIR}/${BUNDLES_DIR#./}/${BUNDLE_NAME}"
    bundle_size="$(du -sh "${bundle_path}" | cut -f1)"
    sha256="$(sha256sum "${bundle_path}" | awk '{print $1}')"

    echo ""
    info "===== PREP COMPLETE ====="
    info "Chart       : ${CHART_NAME} ${CHART_VERSION} (Anchore Enterprise ${app_version})"
    info "Bundle path : ${bundle_path}"
    info "Bundle size : ${bundle_size}"
    info "SHA-256     : ${sha256}"
    echo ""
    info "Transfer to the air-gapped host: the bundle, plus the hauler, helm and kubectl binaries."
    info "On that host, with the bundle in ./bundles/:"
    info "  tar -xzf bundles/${BUNDLE_NAME} airgap.sh versions.env values-airgap.yaml"
    info "  (review versions.env)  then:  ./airgap.sh --deploy"
    echo ""
    print_feed_warning
}

# ---------------------------------------------------------------------------
# --deploy
# ---------------------------------------------------------------------------

# Secrets for the high side. Values already in the environment are used as-is;
# anything missing is prompted for (interactive) and saved to .airgap-config.
CONFIG_VARS=(ANCHORE_ADMIN_PASSWORD DB_HOST DB_PORT DB_NAME DB_USER DB_PASSWORD
             UI_REDIS_PASSWORD REGISTRY_USERNAME REGISTRY_PASSWORD)

load_config() {
    local var
    if [[ -f "${CONFIG_FILE}" ]]; then
        info "Loading settings from ${CONFIG_FILE} (environment variables take precedence)."
        # Remember anything set in the environment so it wins over the file.
        local -A from_env=()
        for var in "${CONFIG_VARS[@]}"; do
            [[ -n "${!var:-}" ]] && from_env["${var}"]="${!var}"
        done
        # shellcheck source=/dev/null
        source "${CONFIG_FILE}"
        for var in "${!from_env[@]}"; do
            printf -v "${var}" '%s' "${from_env[${var}]}"
        done
    fi

    : "${DB_PORT:=5432}"
    : "${REGISTRY_USERNAME:=}"
    : "${REGISTRY_PASSWORD:=}"

    local need_prompt=0
    for var in ANCHORE_ADMIN_PASSWORD DB_HOST DB_USER DB_PASSWORD DB_NAME; do
        [[ -z "${!var:-}" ]] && need_prompt=1
    done

    if [[ ${need_prompt} -eq 1 ]]; then
        if [[ ! -t 0 ]]; then
            error "Missing settings and no terminal to prompt on. Set ANCHORE_ADMIN_PASSWORD, DB_HOST, DB_USER,"
            error "DB_PASSWORD and DB_NAME in the environment or in ${CONFIG_FILE}."
            exit 1
        fi
        echo ""
        echo "  Enter deployment settings. Secrets do not echo."
        echo "  They are saved to ${CONFIG_FILE} (mode 600) for reuse."
        echo ""
        prompt_value  ANCHORE_ADMIN_PASSWORD "Anchore admin password" secret
        prompt_value  DB_HOST     "PostgreSQL host (reachable from pods)"
        prompt_value  DB_PORT     "PostgreSQL port"
        prompt_value  DB_NAME     "PostgreSQL database"
        prompt_value  DB_USER     "PostgreSQL user"
        prompt_value  DB_PASSWORD "PostgreSQL password" secret
        if [[ "${REGISTRY_MODE}" == "copy" ]]; then
            echo "  Registry credentials for ${TARGET_REGISTRY%%/*} (leave empty for anonymous):"
            read -r -p "  Registry username []: " REGISTRY_USERNAME
            if [[ -n "${REGISTRY_USERNAME}" ]]; then
                prompt_value REGISTRY_PASSWORD "Registry password" secret
            fi
        fi
    fi

    : "${UI_REDIS_PASSWORD:=$(random_alnum 32)}"

    # The chart (4.7.0) templates these into its config files inside quotes
    # without escaping, so quote and backslash characters break the services.
    local bad_chars='["'"'"'\\]'
    for var in ANCHORE_ADMIN_PASSWORD DB_PASSWORD; do
        if [[ "${!var}" =~ ${bad_chars} ]]; then
            error "${var} contains a quote (\" or ') or a backslash, which the chart can't carry"
            error "in its generated config. Choose a password without those characters."
            exit 1
        fi
    done
    if ! [[ "${DB_PORT}" =~ ^[0-9]+$ ]]; then
        error "DB_PORT must be a number (got '${DB_PORT}')."
        exit 1
    fi

    umask 077
    {
        for var in "${CONFIG_VARS[@]}"; do
            printf '%s=%q\n' "${var}" "${!var}"
        done
    } > "${CONFIG_FILE}"
    chmod 600 "${CONFIG_FILE}"
    umask 022
}

prompt_value() {
    local var="$1" label="$2" secret="${3:-}" input current="${!1:-}"
    while true; do
        if [[ -n "${secret}" ]]; then
            read -r -s -p "  ${label}: " input; echo
        else
            read -r -p "  ${label} [${current}]: " input
        fi
        input="${input:-${current}}"
        [[ -n "${input}" ]] && break
        warn "  Value cannot be empty."
    done
    printf -v "${var}" '%s' "${input}"
}

write_generated_values() {
    local mirror
    mirror="$(mirror_registry)"
    deploy "Writing ${GENERATED_VALUES} (mode 600)..."
    umask 077
    cat > "${GENERATED_VALUES}" <<EOF
{
  "global": { "imageRegistryHost": $(json_str "${mirror}") },
  "ui-redis": {
    "image": { "registry": $(json_str "${mirror}") },
    "auth": { "password": $(json_str "${UI_REDIS_PASSWORD}") }
  },
  "postgresql": {
    "externalEndpoint": $(json_str "${DB_HOST}"),
    "port": ${DB_PORT},
    "auth": {
      "username": $(json_str "${DB_USER}"),
      "password": $(json_str "${DB_PASSWORD}"),
      "database": $(json_str "${DB_NAME}")
    }
  },
  "anchoreConfig": { "default_admin_password": $(json_str "${ANCHORE_ADMIN_PASSWORD}") }
}
EOF
    chmod 600 "${GENERATED_VALUES}"
    umask 022
}

stop_served_registry() {
    if [[ -f "${HAULER_REGISTRY_PID_FILE}" ]]; then
        local pid
        pid="$(cat "${HAULER_REGISTRY_PID_FILE}")"
        if kill -0 "${pid}" 2>/dev/null; then
            info "Stopping Hauler registry (PID ${pid})..."
            kill "${pid}" || true
        fi
        rm -f "${HAULER_REGISTRY_PID_FILE}"
    fi
}

cleanup_failed_deploy() {
    if [[ -f "${HAULER_REGISTRY_PID_FILE}" ]]; then
        warn "Deploy failed. Stopping the Hauler registry this run started."
        stop_served_registry
    fi
}

publish_copy() {
    local host="${TARGET_REGISTRY%%/*}"
    local copy_flags=()
    is_true "${REGISTRY_PLAIN_HTTP}" && copy_flags+=(--plain-http)
    is_true "${REGISTRY_INSECURE}" && copy_flags+=(--insecure)

    if [[ -n "${REGISTRY_USERNAME}" ]]; then
        deploy "Logging in to ${host} (hauler and helm)..."
        hauler login "${host}" -u "${REGISTRY_USERNAME}" --password-stdin <<<"${REGISTRY_PASSWORD}"
        local login_flags=()
        is_true "${REGISTRY_PLAIN_HTTP}" && login_flags+=(--plain-http)
        is_true "${REGISTRY_INSECURE}" && login_flags+=(--insecure)
        helm registry login "${host}" -u "${REGISTRY_USERNAME}" --password-stdin \
            "${login_flags[@]+"${login_flags[@]}"}" <<<"${REGISTRY_PASSWORD}"
    fi

    deploy "Copying Hauler store to registry://${TARGET_REGISTRY}..."
    hauler store copy "registry://${TARGET_REGISTRY}" --store "${HAULER_STORE}" \
        "${copy_flags[@]+"${copy_flags[@]}"}"
    info "Store copied to ${TARGET_REGISTRY}."
}

publish_serve() {
    stop_served_registry
    local serve_flags=() scheme=http
    if [[ -n "${SERVE_TLS_CERT}" || -n "${SERVE_TLS_KEY}" ]]; then
        if [[ ! -f "${SERVE_TLS_CERT}" || ! -f "${SERVE_TLS_KEY}" ]]; then
            error "SERVE_TLS_CERT and SERVE_TLS_KEY must both point to existing files."
            exit 1
        fi
        serve_flags+=(--tls-cert "${SERVE_TLS_CERT}" --tls-key "${SERVE_TLS_KEY}")
        scheme=https
    fi

    deploy "Starting Hauler registry on port ${REGISTRY_PORT} (${scheme})..."
    hauler store serve registry \
        --port "${REGISTRY_PORT}" \
        --store "${HAULER_STORE}" \
        --directory "${HAULER_SERVE_DIR}" \
        "${serve_flags[@]+"${serve_flags[@]}"}" > .hauler-registry.log 2>&1 &
    echo $! > "${HAULER_REGISTRY_PID_FILE}"
    info "Hauler registry PID $(cat "${HAULER_REGISTRY_PID_FILE}"), log in .hauler-registry.log"

    wait_for_http "${scheme}://localhost:${REGISTRY_PORT}/v2/" 60

    warn "NODES MUST TRUST THIS REGISTRY: every node's container runtime must be able to pull"
    warn "  from ${SERVE_HOST}:${REGISTRY_PORT} over ${scheme}. See README > 'Serve mode: node configuration'."
}

ensure_k8s_objects() {
    deploy "Creating namespace ${NAMESPACE} and secrets (idempotent)..."
    kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

    kubectl -n "${NAMESPACE}" create secret generic anchore-enterprise-license \
        --from-file=license.yaml=./license.yaml --dry-run=client -o yaml | kubectl apply -f -

    if [[ "${REGISTRY_MODE}" == "copy" && -n "${REGISTRY_USERNAME}" ]]; then
        kubectl -n "${NAMESPACE}" create secret docker-registry "${PULL_SECRET_NAME}" \
            --docker-server="${TARGET_REGISTRY%%/*}" \
            --docker-username="${REGISTRY_USERNAME}" \
            --docker-password="${REGISTRY_PASSWORD}" \
            --dry-run=client -o yaml | kubectl apply -f -
        info "Pull secret ${PULL_SECRET_NAME} created for ${TARGET_REGISTRY%%/*}."
    else
        info "No registry credentials: nodes will pull anonymously (pull secret ${PULL_SECRET_NAME} not created)."
    fi
}

do_deploy() {
    deploy "=== Anchore Enterprise Helm Airgap Deploy ==="
    check_prereqs helm hauler kubectl tar curl

    case "${REGISTRY_MODE}" in
        copy|serve) ;;
        *) error "REGISTRY_MODE must be 'copy' or 'serve' (got '${REGISTRY_MODE}')."; exit 1 ;;
    esac

    confirm_versions
    deploy "Chart ${CHART_NAME} ${CHART_VERSION}, REGISTRY_MODE=${REGISTRY_MODE}, images from $(mirror_registry)"
    deploy "kubectl context: $(kubectl config current-context 2>/dev/null || echo '<none>'), namespace: ${NAMESPACE}"

    # -----------------------------------------------------------------
    # Locate the store export, extracting the bundle if needed
    # -----------------------------------------------------------------
    if [[ ! -f "${BUNDLES_DIR}/${STORE_EXPORT}" ]]; then
        if [[ -f "${BUNDLES_DIR}/${BUNDLE_NAME}" ]]; then
            deploy "Extracting ${BUNDLES_DIR}/${BUNDLE_NAME}..."
            # Keep any values-airgap.yaml / versions.env already edited on this side.
            tar -xzf "${BUNDLES_DIR}/${BUNDLE_NAME}" --skip-old-files
        else
            error "Neither ${BUNDLES_DIR}/${STORE_EXPORT} nor ${BUNDLES_DIR}/${BUNDLE_NAME} found."
            error "Put the bundle in ${BUNDLES_DIR}/ (and check CHART_VERSION matches --prep), then re-run."
            exit 1
        fi
    else
        deploy "Using store export ${BUNDLES_DIR}/${STORE_EXPORT}."
    fi
    if [[ ! -f ./license.yaml ]]; then
        error "license.yaml not found. Extract it from the bundle or copy it here."
        exit 1
    fi

    load_config

    # -----------------------------------------------------------------
    # Load the store and publish it
    # -----------------------------------------------------------------
    deploy "Loading Hauler store from ${BUNDLES_DIR}/${STORE_EXPORT}..."
    rm -rf "${HAULER_STORE}"
    mkdir -p "${HAULER_STORE}"
    hauler store load --filename "${BUNDLES_DIR}/${STORE_EXPORT}" --store "${HAULER_STORE}"

    trap cleanup_failed_deploy EXIT

    if [[ "${REGISTRY_MODE}" == "serve" ]]; then
        publish_serve
    else
        publish_copy
    fi

    # -----------------------------------------------------------------
    # Kubernetes objects and values
    # -----------------------------------------------------------------
    ensure_k8s_objects
    write_generated_values

    local chart_ref helm_flags
    chart_ref="oci://$(chart_registry)/hauler/${CHART_NAME}"
    read -r -a helm_flags <<<"$(helm_registry_flags)"

    deploy "Rendering ${chart_ref}:${CHART_VERSION} as a dry run..."
    helm template "${RELEASE_NAME}" "${chart_ref}" --version "${CHART_VERSION}" \
        --namespace "${NAMESPACE}" \
        "${helm_flags[@]+"${helm_flags[@]}"}" \
        -f values-airgap.yaml -f "${GENERATED_VALUES}" > /dev/null
    info "Chart renders."

    deploy "helm upgrade --install ${RELEASE_NAME} ${chart_ref} --version ${CHART_VERSION}..."
    helm upgrade --install "${RELEASE_NAME}" "${chart_ref}" --version "${CHART_VERSION}" \
        --namespace "${NAMESPACE}" \
        "${helm_flags[@]+"${helm_flags[@]}"}" \
        -f values-airgap.yaml -f "${GENERATED_VALUES}" \
        --timeout 20m

    # -----------------------------------------------------------------
    # Wait for rollout
    # -----------------------------------------------------------------
    deploy "Waiting for deployments to become ready (up to 15 minutes)..."
    local rollout_ok=1 dep
    for dep in $(kubectl -n "${NAMESPACE}" get deploy -l "app.kubernetes.io/instance=${RELEASE_NAME}" -o name); do
        if ! kubectl -n "${NAMESPACE}" rollout status "${dep}" --timeout=15m; then
            rollout_ok=0
        fi
    done
    kubectl -n "${NAMESPACE}" get pods -o wide

    trap - EXIT

    echo ""
    if [[ ${rollout_ok} -eq 1 ]]; then
        info "===== DEPLOY COMPLETE ====="
    else
        warn "===== DEPLOY FINISHED WITH UNREADY DEPLOYMENTS ====="
        warn "Check: kubectl -n ${NAMESPACE} get pods; kubectl -n ${NAMESPACE} describe pod <pod>"
    fi
    echo ""
    info "IMAGE MAPPING (bundled -> mirror):"
    local image path
    while IFS= read -r image; do
        [[ -z "${image}" ]] && continue
        path="${image#*/}"
        info "  ${image}  ->  $(mirror_registry)/${path}"
    done < "${BUNDLES_DIR}/${IMAGES_LIST}"
    echo ""
    info "Images running in ${NAMESPACE}:"
    kubectl -n "${NAMESPACE}" get pods -o jsonpath='{range .items[*]}{range .spec.containers[*]}{"  "}{.image}{"\n"}{end}{end}' | sort -u
    echo ""
    info "Reach the API/UI with your Service/Ingress, or for a quick check:"
    info "  kubectl -n ${NAMESPACE} port-forward svc/${RELEASE_NAME}-enterprise-api 8228:8228"
    info "  kubectl -n ${NAMESPACE} port-forward svc/${RELEASE_NAME}-enterprise-ui 8080:80"
    echo ""
    print_feed_warning
    [[ ${rollout_ok} -eq 1 ]]
}

# ---------------------------------------------------------------------------
# --status / --uninstall
# ---------------------------------------------------------------------------

do_status() {
    check_prereqs helm kubectl
    helm status "${RELEASE_NAME}" --namespace "${NAMESPACE}" || true
    kubectl -n "${NAMESPACE}" get pods
    if [[ -f "${HAULER_REGISTRY_PID_FILE}" ]] && kill -0 "$(cat "${HAULER_REGISTRY_PID_FILE}")" 2>/dev/null; then
        info "Hauler registry running (PID $(cat "${HAULER_REGISTRY_PID_FILE}")) on port ${REGISTRY_PORT}."
    fi
}

do_uninstall() {
    check_prereqs helm kubectl
    local purge=0 arg
    for arg in "$@"; do
        [[ "${arg}" == "--purge" ]] && purge=1
    done

    if helm status "${RELEASE_NAME}" --namespace "${NAMESPACE}" &>/dev/null; then
        info "Uninstalling release ${RELEASE_NAME} from ${NAMESPACE}..."
        helm uninstall "${RELEASE_NAME}" --namespace "${NAMESPACE}" --wait
    else
        info "Release ${RELEASE_NAME} not found in ${NAMESPACE}."
    fi

    if [[ ${purge} -eq 1 ]]; then
        warn "Deleting namespace ${NAMESPACE} (license and pull secrets included)..."
        kubectl delete namespace "${NAMESPACE}" --ignore-not-found --wait=true
    fi

    stop_served_registry
    info "Done. Your external PostgreSQL database was not touched. Drop/recreate it yourself"
    info "if you want a clean reinstall."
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
    -h|--help)   print_usage ;;
    --prep)      do_prep ;;
    --deploy)    do_deploy ;;
    --status)    do_status ;;
    --uninstall) do_uninstall "$@" ;;
    *)
        error "Unknown mode: ${MODE}"
        print_usage
        exit 1
        ;;
esac

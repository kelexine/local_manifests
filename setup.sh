#!/usr/bin/env bash
#
# File: setup.sh
# Author: kelexine <https://github.com/kelexine>
# SPDX-FileCopyrightText: 2026 kelexine
# SPDX-License-Identifier: Apache-2.0
#
# Usage: ./setup.sh <rom> [branch] [workspace_dir]
# Run ./setup.sh --help for details.

set -euo pipefail

readonly SCRIPT_NAME="$(basename "${0}")"
readonly LOCAL_MANIFESTS_REPO="https://github.com/kelexine/local_manifests"
readonly OTA_RELEASES_REPO="${OTA_RELEASES_REPO:-kelexine/cubot-marlon-rom-releases}"
readonly OTA_RELEASES_DIR="${OTA_RELEASES_DIR:-${HOME}/cubot-marlon-rom-releases}"
readonly CERTS_REPO="${ANDROID_CERTS_REPO:-kelexine/android-certs}"
readonly SF_HOST="${OTA_SF_HOST:-frs.sourceforge.net}"
readonly SF_USER="${OTA_SF_USER:-kelexine}"
readonly TOTAL_CORES="$(nproc 2>/dev/null || echo 4)"
readonly REPO_SYNC_JOBS="${REPO_SYNC_JOBS:-$(( TOTAL_CORES > 24 ? 24 : TOTAL_CORES ))}"

declare -A ROM_DEFAULT_BRANCH=(
    [lineage]="23.2"
    [axion]="axion"
    [twrp]="12.1"
    [ofrp]="12.1"
)

declare -A ROM_UPSTREAM_URL=(
    [lineage]="https://github.com/LineageOS/android"
    [axion]="https://github.com/AxionAOSP/android"
    [twrp]="https://github.com/minimal-manifest-twrp/platform_manifest_twrp_aosp"
    [ofrp]="https://gitlab.com/OrangeFox/manifest.git"
)

# rom:branch -> upstream manifest branch name
declare -A ROM_UPSTREAM_BRANCH=(
    [lineage:23.2]="lineage-23.2"
    [lineage:lineage-23.2]="lineage-23.2"
    [lineage:19.1]="lineage-19.1"
    [lineage:lineage-19.1]="lineage-19.1"
    [axion:axion]="lineage-23.2"
    [axion:23.2]="lineage-23.2"
    [axion:lineage-23.2]="lineage-23.2"
    [twrp:12.1]="twrp-12.1"
    [twrp:twrp-12.1]="twrp-12.1"
    [twrp:twrp]="twrp-12.1"
    [ofrp:12.1]="fox_12.1"
    [ofrp:fox_12.1]="fox_12.1"
    [ofrp:fox]="fox_12.1"
)

# rom:branch -> local_manifests xml filename (no extension)
declare -A LOCAL_MANIFEST_FILE=(
    [lineage:23.2]="lineage-23.2"
    [lineage:lineage-23.2]="lineage-23.2"
    [lineage:19.1]="lineage-19.1"
    [lineage:lineage-19.1]="lineage-19.1"
    [axion:axion]="axion"
    [axion:23.2]="axion"
    [axion:lineage-23.2]="axion"
    [twrp:12.1]="twrp-12.1"
    [twrp:twrp-12.1]="twrp-12.1"
    [twrp:twrp]="twrp-12.1"
    [ofrp:12.1]="ofrp-12.1"
    [ofrp:fox_12.1]="ofrp-12.1"
    [ofrp:fox]="ofrp-12.1"
)

log()   { printf '\033[1;32m[setup]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[setup]\033[0m %s\n' "$*" >&2; }
error() { printf '\033[1;31m[setup]\033[0m %s\n' "$*" >&2; }
die()   { error "$*"; exit 1; }

install_workspace_script() {
    local src="$1"
    local dst="$2"
    local label="$3"

    if [[ -f "${src}" ]]; then
        cp -f "${src}" "${dst}"
        chmod +x "${dst}"
        log "Installed ${label}: ${dst}"
    elif [[ -f "${dst}" ]]; then
        chmod +x "${dst}"
        log "Ensured executable bit on existing ${label}: ${dst}"
    else
        log "No ${label} found at ${src}; leaving ${dst} untouched."
    fi
}

setup_logging() {
    local log_dir="${WORKSPACE_DIR}/logs"
    local timestamp="$(date +'%Y%m%d_%H%M%S')"
    local log_file="${log_dir}/setup_${ROM}_${timestamp}.log"
    local latest_log="${log_dir}/setup_${ROM}_latest.log"
    local root_log="${WORKSPACE_DIR}/setup.log"

    mkdir -p "${log_dir}"
    touch "${log_file}"
    ln -sfn "$(basename "${log_file}")" "${latest_log}" 2>/dev/null || true
    ln -sfn "logs/$(basename "${log_file}")" "${root_log}" 2>/dev/null || true

    log "Logging setup output to: ${log_file} (symlink: ${root_log})"

    exec 3>&1 4>&2
    exec > >(tee -a "${log_file}") 2>&1
    trap 'local_exit_status=$?; exec 1>&3 2>&4; wait; exit ${local_exit_status}' EXIT
}

download_ndk() {
    local ndk_version="r30"
    local ndk_zip="android-ndk-${ndk_version}-linux.zip"
    local ndk_url="https://dl.google.com/android/repository/${ndk_zip}"
    local ndk_dir="${HOME}/Android/Ndk/android-ndk-${ndk_version}"

    if [[ -d "${ndk_dir}" ]]; then
        log "NDK ${ndk_version} already installed at ${ndk_dir}"
        return 0
    fi

    log "Downloading NDK ${ndk_version}..."
    mkdir -p "${HOME}/Android/Ndk"
    if ! curl -L -o "${HOME}/Android/Ndk/${ndk_zip}" "${ndk_url}"; then
        error "Failed to download NDK from ${ndk_url}"
        return 1
    fi

    log "Extracting NDK..."
    if ! unzip -q "${HOME}/Android/Ndk/${ndk_zip}" -d "${HOME}/Android/Ndk"; then
        error "Failed to extract NDK"
        return 1
    fi
    rm -f "${HOME}/Android/Ndk/${ndk_zip}"

    log "NDK ${ndk_version} installed at ${ndk_dir}"
}

configure_ndk_env() {
    local env_script="${WORKSPACE_DIR}/kernel-env.sh"
    local clang_bin clang_root rustc_bin bindgen_bin

    clang_bin="$(command -v clang || true)"
    rustc_bin="$(command -v rustc || true)"
    bindgen_bin="$(command -v bindgen || true)"
    if [[ -z "${clang_bin}" || -z "${rustc_bin}" || -z "${bindgen_bin}" ]]; then
        error "Missing system kernel toolchain binaries (need clang, rustc, bindgen in PATH)."
        return 1
    fi
    clang_root="$(dirname "$(dirname "${clang_bin}")")"

    log "Configuring system LLVM + Rust kernel build environment in ${env_script}..."
    cat <<EOF > "${env_script}"
#!/usr/bin/env bash
# Kernel build environment using system LLVM + Rust
export TARGET_KERNEL_CLANG_PATH="${clang_root}"
export CLANG_TRIPLE="aarch64-linux-gnu-"
export CROSS_COMPILE="aarch64-linux-gnu-"
export LLVM=1
export LLVM_IAS=1
export RUSTC="${rustc_bin}"
export BINDGEN="${bindgen_bin}"
EOF
    chmod +x "${env_script}"
    log "Environment script created: ${env_script}"
}

apply_rom_patches() {
    local -a patch_roots=()
    [[ -d "${WORKSPACE_DIR}/device/cubot/marlon/patches" ]] && patch_roots+=("${WORKSPACE_DIR}/device/cubot/marlon/patches")
    [[ -d "${LOCAL_MANIFESTS_CACHE}/patches" ]] && patch_roots+=("${LOCAL_MANIFESTS_CACHE}/patches")

    if [[ ${#patch_roots[@]} -eq 0 ]]; then
        log "No ROM patches directory found, skipping patch application."
        return 0
    fi

    local patches_dir patch_file rel_dir target_repo
    for patches_dir in "${patch_roots[@]}"; do
        log "Applying ROM patches from: ${patches_dir}"
        while IFS= read -r patch_file; do
            [[ -n "${patch_file}" ]] || continue
            rel_dir="$(dirname "${patch_file#"${patches_dir}/"}")"
            target_repo="${WORKSPACE_DIR}/${rel_dir}"

            if [[ ! -d "${target_repo}" ]]; then
                log "Target repository ${target_repo} does not exist, skipping $(basename "${patch_file}")"
                continue
            fi

            log "Checking patch $(basename "${patch_file}") for ${rel_dir}..."
            if git -C "${target_repo}" apply --check --reverse "${patch_file}" >/dev/null 2>&1; then
                log "Patch $(basename "${patch_file}") already applied in ${rel_dir}, skipping."
            elif git -C "${target_repo}" apply --check "${patch_file}" >/dev/null 2>&1; then
                log "Applying $(basename "${patch_file}") to ${rel_dir}..."
                git -C "${target_repo}" am "${patch_file}" 2>/dev/null || git -C "${target_repo}" apply "${patch_file}"
            else
                log "Patch $(basename "${patch_file}") cannot be applied cleanly to ${rel_dir} (may already be merged), skipping."
            fi
        done < <(find "${patches_dir}" -type f -name '*.patch' | sort)
    done
}

configure_signing_keys() {
    local keys_dir="${WORKSPACE_DIR}/vendor/lineage-priv/keys"
    local external_certs="${HOME}/android-certs"

    if [[ ! -d "${external_certs}/.git" && ! -f "${external_certs}/releasekey.pk8" ]]; then
        if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
            log "Cloning private signing keys repository (${CERTS_REPO}) -> ${external_certs}..."
            rm -rf "${external_certs}"
            git -c "credential.helper=!gh auth git-credential" clone "https://github.com/${CERTS_REPO}.git" "${external_certs}" || \
                warn "Could not clone ${CERTS_REPO}; proceeding without remote certs."
        fi
    elif [[ -d "${external_certs}/.git" ]]; then
        if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
            git -C "${external_certs}" -c "credential.helper=!gh auth git-credential" pull --ff-only origin main >/dev/null 2>&1 || true
        fi
    fi

    if [[ -f "${external_certs}/releasekey.pk8" ]]; then
        chmod 700 "${external_certs}" 2>/dev/null || true
        chmod 600 "${external_certs}"/*.pk8 2>/dev/null || true
        log "Staging signing keys from ${external_certs} into ${keys_dir}..."
        mkdir -p "${keys_dir}"
        cp -af "${external_certs}"/*.pk8 "${external_certs}"/*.pem "${keys_dir}/"
        chmod 600 "${keys_dir}"/*.pk8 2>/dev/null || true
    fi

    if [[ -d "${keys_dir}" ]]; then
        log "Ensuring signing keys configuration exists in ${keys_dir}..."
        cat <<'EOF' > "${keys_dir}/keys.mk"
PRODUCT_DEFAULT_DEV_CERTIFICATE := vendor/lineage-priv/keys/releasekey
PRODUCT_MAINLINE_SEPOLICY_DEV_CERTIFICATES := $(dir $(PRODUCT_DEFAULT_DEV_CERTIFICATE))
PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES := $(dir $(PRODUCT_DEFAULT_DEV_CERTIFICATE))
EOF
        cat <<'EOF' > "${keys_dir}/BUILD.bazel"
filegroup(
    name = "android_certificate_directory",
    srcs = glob([
        "*.pk8",
        "*.pem",
    ]),
    visibility = ["//visibility:public"],
)
EOF
        log "Signing keys configured: ${keys_dir}/keys.mk and BUILD.bazel"
    fi
}

configure_git_and_gh() {
    local gh_ok=false
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        gh_ok=true
        gh auth setup-git >/dev/null 2>&1 || true
    fi

    local cur_name cur_email
    cur_name="$(git config --global --get user.name 2>/dev/null || true)"
    cur_email="$(git config --global --get user.email 2>/dev/null || true)"

    if [[ ( -z "${cur_name}" || -z "${cur_email}" ) && "${gh_ok}" == "true" ]]; then
        local gh_user gh_emails resolved_name resolved_email
        gh_user="$(gh api user 2>/dev/null || true)"
        gh_emails="$(gh api user/emails 2>/dev/null || true)"
        if [[ -n "${gh_user}" ]]; then
            {
                IFS= read -r resolved_name
                IFS= read -r resolved_email
            } < <(python3 - "${gh_user}" "${gh_emails}" <<'PY'
import json, sys
u = json.loads(sys.argv[1]) if sys.argv[1].strip() else {}
emails = json.loads(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].strip().startswith("[") else []
name = (u.get("name") or u.get("login") or "").strip()
email = (u.get("email") or "").strip()
if not email:
    for item in emails:
        if item.get("primary") and item.get("verified"):
            email = (item.get("email") or "").strip()
            break
if not email and u.get("id") and u.get("login"):
    email = f"{u['id']}+{u['login']}@users.noreply.github.com"
print(name)
print(email)
PY
)
            if [[ -z "${cur_name}" && -n "${resolved_name}" ]]; then
                git config --global user.name "${resolved_name}"
                log "Configured global git user.name: ${resolved_name}"
            fi
            if [[ -z "${cur_email}" && -n "${resolved_email}" ]]; then
                git config --global user.email "${resolved_email}"
                log "Configured global git user.email: ${resolved_email}"
            fi
        fi
    fi

    cur_name="$(git config --global --get user.name 2>/dev/null || true)"
    cur_email="$(git config --global --get user.email 2>/dev/null || true)"
    if [[ -z "${cur_name}" || -z "${cur_email}" ]]; then
        warn "Git user.name/user.email still unset; run 'git config --global user.name/email' or 'gh auth login'."
    fi
}

sync_ota_releases_repo() {
    mkdir -p "${HOME}/ota-baselines"
    if [[ -d "${OTA_RELEASES_DIR}/.git" ]]; then
        if [[ -z "$(git -C "${OTA_RELEASES_DIR}" status --porcelain 2>/dev/null)" ]]; then
            log "Updating OTA release hub repo at ${OTA_RELEASES_DIR}..."
            git -C "${OTA_RELEASES_DIR}" fetch origin main >/dev/null 2>&1 && \
            git -C "${OTA_RELEASES_DIR}" pull --ff-only origin main >/dev/null 2>&1 || \
                warn "Could not fast-forward ${OTA_RELEASES_DIR}; continuing."
        else
            warn "OTA release hub repo at ${OTA_RELEASES_DIR} has uncommitted changes; skipping pull."
        fi
        return 0
    fi

    log "Cloning ${OTA_RELEASES_REPO} -> ${OTA_RELEASES_DIR}..."
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        gh repo clone "${OTA_RELEASES_REPO}" "${OTA_RELEASES_DIR}" || \
            warn "Failed to clone ${OTA_RELEASES_REPO} (push-release.sh will retry on publish)."
    else
        git clone "https://github.com/${OTA_RELEASES_REPO}.git" "${OTA_RELEASES_DIR}" || \
            warn "Failed to clone ${OTA_RELEASES_REPO} (push-release.sh will retry on publish)."
    fi
}

check_release_readiness() {
    log "Checking release automation readiness..."
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        log "  [ready] GitHub CLI authenticated"
    else
        warn "  [missing] GitHub CLI not authenticated ('gh auth login' needed for -r / push-release.sh)"
    fi

    if command -v rsync >/dev/null 2>&1 && command -v sftp >/dev/null 2>&1; then
        local -a sftp_opts=(-b /dev/null -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=no)
        [[ -f "${HOME}/.ssh/sf_key" ]] && sftp_opts+=(-i "${HOME}/.ssh/sf_key")
        if sftp "${sftp_opts[@]}" "${SF_USER}@${SF_HOST}:/home/frs/project/cubot-marlon-rom-releases/" >/dev/null 2>&1; then
            log "  [ready] SourceForge FRS SSH (${SF_USER}@${SF_HOST})"
        else
            warn "  [note] SourceForge FRS SSH not active in this shell (connect with 'ssh -A' before ./build.sh -r or ./push-release.sh)"
        fi
    else
        warn "  [missing] rsync/sftp required for SourceForge baseline upload"
    fi

    if [[ -f "${WORKSPACE_DIR}/vendor/lineage-priv/keys/releasekey.pk8" ]]; then
        log "  [ready] Android release signing keys staged"
    else
        warn "  [missing] ${WORKSPACE_DIR}/vendor/lineage-priv/keys/releasekey.pk8 (stage keys in ~/android-certs before signed builds/OTAs)"
    fi
}

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} <rom> [branch] [workspace_dir]

Supported ROMs and their default branches:
$(for rom in "${!ROM_DEFAULT_BRANCH[@]}"; do printf '  %-10s default branch: %s\n' "${rom}" "${ROM_DEFAULT_BRANCH[${rom}]}"; done | sort)

Supported branches per ROM:
$(for key in "${!LOCAL_MANIFEST_FILE[@]}"; do printf '  %s\n' "${key}"; done | sort)

Examples:
  ${SCRIPT_NAME} lineage
  ${SCRIPT_NAME} lineage 19.1
  ${SCRIPT_NAME} axion
  ${SCRIPT_NAME} axion axion ~/rom/axion
  ${SCRIPT_NAME} twrp
  ${SCRIPT_NAME} ofrp

Options:
  -h, --help    Show this help message and exit.
EOF
}

require_command() {
    command -v "${1}" >/dev/null 2>&1 || die "Required command '${1}' not found in PATH. Please install it first."
}

if [[ $# -eq 0 ]] || [[ "${1}" == "-h" ]] || [[ "${1}" == "--help" ]]; then
    usage
    exit 0
fi

readonly ROM="${1}"
shift || true

BRANCH=""
WORKSPACE_DIR=""

if [[ $# -gt 0 ]]; then
    # If the next argument looks like a path (contains '/'), treat it as WORKSPACE_DIR
    if [[ "${1}" == */* ]]; then
        WORKSPACE_DIR="${1}"
        shift || true
    else
        # Strip optional "<rom>:" prefix if user passed e.g. "twrp:12.1"
        BRANCH="${1#${ROM}:}"
        if [[ -n "${BRANCH}" && ! "${BRANCH}" =~ ^[A-Za-z0-9._-]+$ ]]; then
            die "Invalid branch '${1}'."
        fi
        shift || true
    fi
fi

if [[ -z "${WORKSPACE_DIR}" ]]; then
    WORKSPACE_DIR="${1:-${PWD}/${ROM}}"
    [[ $# -gt 0 ]] && shift || true
fi

if [[ -z "${ROM_DEFAULT_BRANCH[${ROM}]+set}" ]]; then
    die "Unknown ROM '${ROM}'. Supported: ${!ROM_DEFAULT_BRANCH[*]}"
fi

if [[ -z "${BRANCH}" ]]; then
    BRANCH="${ROM_DEFAULT_BRANCH[${ROM}]}"
    log "No branch specified, defaulting to '${BRANCH}' for '${ROM}'."
fi

readonly ROM_BRANCH_KEY="${ROM}:${BRANCH}"

if [[ -z "${ROM_UPSTREAM_BRANCH[${ROM_BRANCH_KEY}]+set}" ]]; then
    die "Unsupported branch '${BRANCH}' for ROM '${ROM}'. Run '${SCRIPT_NAME} --help' to see supported combinations."
fi

if [[ -z "${LOCAL_MANIFEST_FILE[${ROM_BRANCH_KEY}]+set}" ]]; then
    die "Internal error: no local manifest mapping for '${ROM_BRANCH_KEY}'."
fi

readonly UPSTREAM_URL="${ROM_UPSTREAM_URL[${ROM}]}"
readonly UPSTREAM_BRANCH="${ROM_UPSTREAM_BRANCH[${ROM_BRANCH_KEY}]}"
readonly LOCAL_MANIFEST_XML="${LOCAL_MANIFEST_FILE[${ROM_BRANCH_KEY}]}.xml"

require_command git
require_command repo
require_command curl
require_command unzip
require_command python3

log "ROM:              ${ROM}"
log "Branch:           ${BRANCH}"
log "Upstream manifest: ${UPSTREAM_URL} (${UPSTREAM_BRANCH})"
log "Local manifest:   ${LOCAL_MANIFEST_XML}"
log "Workspace:        ${WORKSPACE_DIR}"

mkdir -p "${WORKSPACE_DIR}"
cd "${WORKSPACE_DIR}"
setup_logging
configure_git_and_gh

readonly LOCAL_MANIFESTS_DIR=".repo/local_manifests"
readonly LOCAL_MANIFESTS_CACHE=".repo/.local_manifests_repo"
readonly OFOX_SYNC_CACHE=".repo/.orangefox_sync"

# Migrate legacy setups where .repo/local_manifests was itself the git clone
if [[ -d "${LOCAL_MANIFESTS_DIR}/.git" ]]; then
    log "Migrating legacy .repo/local_manifests git clone to cache directory."
    rm -rf "${LOCAL_MANIFESTS_CACHE}"
    mv -f "${LOCAL_MANIFESTS_DIR}" "${LOCAL_MANIFESTS_CACHE}"
fi

if [[ "${ROM}" == "ofrp" && "${UPSTREAM_BRANCH}" != "fox_16.0" ]]; then
    ofox_branch="${UPSTREAM_BRANCH#fox_}"
    if [[ -d "${OFOX_SYNC_CACHE}/.git" ]]; then
        log "Updating OrangeFox sync engine in ${OFOX_SYNC_CACHE}..."
        git -C "${OFOX_SYNC_CACHE}" fetch origin master >/dev/null 2>&1 || true
        git -C "${OFOX_SYNC_CACHE}" reset --hard origin/master >/dev/null 2>&1 || true
    else
        rm -rf "${OFOX_SYNC_CACHE}"
        log "Cloning OrangeFox sync engine (https://gitlab.com/OrangeFox/sync.git)..."
        git clone --depth=1 https://gitlab.com/OrangeFox/sync.git "${OFOX_SYNC_CACHE}"
    fi
    log "Running OrangeFox sync engine (--branch ${ofox_branch})..."
    (cd "${OFOX_SYNC_CACHE}" && yes n | ./orangefox_sync.sh --branch "${ofox_branch}" --path "${WORKSPACE_DIR}")
else
    if [[ -d .repo ]]; then
        log ".repo already exists in ${WORKSPACE_DIR}; re-running repo init to update manifest settings."
    else
        log "Initializing new repo workspace."
    fi

    repo init -u "${UPSTREAM_URL}" -b "${UPSTREAM_BRANCH}" --git-lfs
fi

if [[ -d "${LOCAL_MANIFESTS_CACHE}/.git" ]]; then
    log "local_manifests repo already cloned; fetching latest main."
    git -C "${LOCAL_MANIFESTS_CACHE}" fetch origin main
    git -C "${LOCAL_MANIFESTS_CACHE}" checkout main
    git -C "${LOCAL_MANIFESTS_CACHE}" reset --hard origin/main
else
    rm -rf "${LOCAL_MANIFESTS_CACHE}"
    log "Cloning local_manifests (main) to cache."
    git clone -b main "${LOCAL_MANIFESTS_REPO}" "${LOCAL_MANIFESTS_CACHE}"
fi

if [[ ! -f "${LOCAL_MANIFESTS_CACHE}/${LOCAL_MANIFEST_XML}" ]]; then
    die "Expected manifest '${LOCAL_MANIFEST_XML}' not found in local_manifests repo."
fi

mkdir -p "${LOCAL_MANIFESTS_DIR}"

log "Clearing previously-selected manifest XML files in ${LOCAL_MANIFESTS_DIR}."
find "${LOCAL_MANIFESTS_DIR}" -maxdepth 1 -name '*.xml' -exec rm -f {} +

log "Installing manifest: ${LOCAL_MANIFEST_XML} -> ${LOCAL_MANIFESTS_DIR}/${ROM}.xml"
cp -f "${LOCAL_MANIFESTS_CACHE}/${LOCAL_MANIFEST_XML}" "${LOCAL_MANIFESTS_DIR}/${ROM}.xml"

if [[ "${ROM}" == "ofrp" && "${UPSTREAM_BRANCH}" != "fox_16.0" ]]; then
    log "Syncing OrangeFox local manifest projects (device/kernel) without clobbering OFRP patches..."
    mapfile -t ofrp_local_paths < <(python3 -c 'import xml.etree.ElementTree as ET, sys
root = ET.parse(sys.argv[1]).getroot()
for p in root.findall("project"):
    path = p.get("path") or p.get("name")
    if path:
        print(path)' "${LOCAL_MANIFESTS_DIR}/${ROM}.xml")
    if [[ ${#ofrp_local_paths[@]} -gt 0 ]]; then
        repo sync -c --no-clone-bundle --no-tags --optimized-fetch -j"${REPO_SYNC_JOBS}" "${ofrp_local_paths[@]}"
    fi
else
    log "Starting repo sync with ${REPO_SYNC_JOBS} jobs. This will take a while."
    repo sync -c --no-clone-bundle --no-tags --optimized-fetch --prune -j"${REPO_SYNC_JOBS}"
fi

apply_rom_patches

if [[ -d "${WORKSPACE_DIR}/kernel/cubot/marlon" ]]; then
    log "Initializing kernel submodules (MySU)..."
    git -C "${WORKSPACE_DIR}/kernel/cubot/marlon" submodule update --init --recursive || true
    configure_ndk_env
elif [[ "${ROM}" != "twrp" ]]; then
    configure_ndk_env
fi

configure_signing_keys

install_workspace_script "${LOCAL_MANIFESTS_CACHE}/build-${ROM}.sh" "${WORKSPACE_DIR}/build.sh" "build script"
install_workspace_script "${LOCAL_MANIFESTS_CACHE}/push-release.sh" "${WORKSPACE_DIR}/push-release.sh" "release script"

sync_ota_releases_repo
check_release_readiness

log "Done. Workspace ready at: ${WORKSPACE_DIR}"
log "Setup log saved to: ${WORKSPACE_DIR}/setup.log"
if [[ "${ROM}" == "twrp" ]]; then
    log "Next: cd ${WORKSPACE_DIR} && ./build.sh [eng|userdebug|user] [-r|--release]"
else
    log "Next:"
    log "  Build only:    cd ${WORKSPACE_DIR} && ./build.sh"
    log "  Build+Release: cd ${WORKSPACE_DIR} && ./build.sh -r"
    log "  Publish later: cd ${WORKSPACE_DIR} && ./push-release.sh"
fi

#!/usr/bin/env bash
#
# entrypoint.sh — build Arch Linux packages from local PKGBUILD directories or
# from the AUR (via paru), and assemble a pacman repository from built packages.
# Packages and repository databases are GPG-signed whenever a signing key is
# available (via $GPG_SIGNING_KEY or --key-id).
#
# Usage: entrypoint.sh [options] <command> [command args...]

set -euo pipefail

BUILDER_USER="${BUILDER_USER:-builder}"
PACKAGER="${PACKAGER:-GitHub Actions Packager <github@example.com>}"
ARTIFACTS_DIR="output"
AUR_URL="${AUR_URL:-https://aur.archlinux.org}"
CLONE_DIR="${HOME}/.cache/paru/clone"

MAKEPKG_FLAGS=(-c -C -f)
REPO_ADD_FLAGS=()
KEY_ID=""

log() { printf '[entrypoint] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
    cat >&2 <<'EOF'
Usage: entrypoint.sh [options] <command> [args]

Options:
  --artifacts DIR   Directory where package files are collected (default: output)
  --packager WHO    PACKAGER recorded in built packages (default: env PACKAGER)
  --key-id ID       Sign with an already available GPG key (fingerprint or
                    key ID) instead of importing $GPG_SIGNING_KEY

Signing: if $GPG_SIGNING_KEY contains an armored private key (and neither
--key-id was given nor a key imported yet), it is imported and used to sign
packages and repository databases. Without a key, artifacts stay unsigned.
The exported public key is written to <artifacts>/pubkey.asc.

Commands:
  build-package DIR...   Build one or more directories containing a PKGBUILD
                         (dependencies, including AUR packages, are resolved
                         by paru)
  build-aur NAME...      Build AUR packages using paru. Entries may optionally
                         be pinned to a commit of the AUR package repository
                         as NAME@COMMIT (e.g. foo@a2d92f2...); pinned packages
                         are built first, in list order. Dependencies are not
                         pinned – they resolve against the current state of
                         the repositories and the AUR – but AUR dependencies
                         built along the way are published as well, keeping
                         the repository self-contained.
                         Every built package's commit is reported as
                         "COMMIT <pkg> <sha>"; outdated pins produce a WARNING
                         naming the latest commit.
  build-repo DIR NAME    Create repository database NAME from packages in DIR
EOF
}

# The workspace is usually owned by the CI host user; take it over so that
# makepkg/paru/repo-add (running as ${BUILDER_USER}) can write to it.
ensure_writable() {
    sudo chown -R "${BUILDER_USER}:${BUILDER_USER}" .
}

init_signing() {
    if [[ -z ${KEY_ID} && -n ${GPG_SIGNING_KEY:-} ]]; then
        log "Importing signing key from GPG_SIGNING_KEY"
        rm -rf "${HOME}/.gnupg"
        install -d -m 700 "${HOME}/.gnupg"
        gpg --batch --quiet --import <<<"${GPG_SIGNING_KEY}"
        # Use the full primary-key fingerprint (short IDs are rejected by
        # newer gpg versions for --import-ownertrust).
        KEY_ID="$(gpg --batch --with-colons --list-secret-keys |
            awk -F: '$1 == "sec" { getline; if ($1 == "fpr") { print $10; exit } }')"
        [[ -n ${KEY_ID} ]] || die "Could not determine key ID of imported key"
    fi

    if [[ -z ${KEY_ID} ]]; then
        log "No signing key configured – artifacts will be unsigned"
        return 0
    fi

    # Normalize the key reference (key ID, fingerprint, uid, ...) to the full
    # primary-key fingerprint, which gpg requires for --import-ownertrust.
    KEY_ID="$(gpg --batch --with-colons --list-keys "${KEY_ID}" |
        awk -F: '$1 == "fpr" { print $10; exit }')"
    [[ -n ${KEY_ID} ]] || die "Signing key not found in keyring"
    log "Signing enabled (key ${KEY_ID})"

    MAKEPKG_FLAGS+=(--sign --key "${KEY_ID}")
    REPO_ADD_FLAGS+=(--sign --key "${KEY_ID}")

    # Trust the key ultimately in the builder keyring (needed for signing
    # without interactive confirmation).
    printf '%s:6:\n' "${KEY_ID}" | gpg --batch --import-ownertrust

    mkdir -p "${ARTIFACTS_DIR}"
    gpg --armor --export "${KEY_ID}" >"${ARTIFACTS_DIR}/pubkey.asc"

    # Make pacman's keyring trust this key so that installing freshly built
    # (signed) packages below succeeds. Failures here must not abort the run,
    # e.g. when the key is already known from an earlier invocation.
    if [[ -d /etc/pacman.d/gnupg ]]; then
        sudo env GNUPGHOME=/etc/pacman.d/gnupg gpg --batch --import "${ARTIFACTS_DIR}/pubkey.asc" || true
        printf '%s:6:\n' "${KEY_ID}" |
            sudo env GNUPGHOME=/etc/pacman.d/gnupg gpg --batch --import-ownertrust || true
    fi
}

# Build one directory containing a PKGBUILD via paru. Paru performs full
# dependency resolution – repository AND recursive AUR dependencies – and,
# with -i, installs what was built so later builds can resolve it as a
# dependency. Built package files are collected into ${FULL_ARTIFACTS}.
build_pkgbuild_dir() {
    local dir=$1
    cd "${dir}"
    log "Building package in ${dir}"

    if [[ -x ./prepare.sh ]]; then
        log "Running prepare.sh"
        ./prepare.sh
    fi

    # GIT_PAGER: some PKGBUILDs (e.g. grub) invoke git log, which would open a pager.
    local mflags="${MAKEPKG_FLAGS[*]}"
    GIT_PAGER=cat PACKAGER="${PACKAGER}" \
        paru --noconfirm --skipreview --mflags "${mflags}" -Bi "${PWD}"

    mv -v ./*.pkg.tar.* "${FULL_ARTIFACTS}/"
}

# AUR dependency packages (e.g. libselinux/libsepol for a locally built bootc)
# remain in the paru clone tree after a build: publish those too – a repository
# must be self-contained, otherwise its packages could not be installed at all
# – and report their commits for the pinning ledger.
#
# Arguments: names of packages whose artifacts were already collected (so the
# clone directories of explicitly listed targets are not moved a second time).
collect_aur_dependency_packages() {
    local -A handled=()
    local name dep_dir base
    for name in "$@"; do
        handled["${name}"]=1
    done
    shopt -s nullglob
    for dep_dir in "${CLONE_DIR}"/*/; do
        [[ -d ${dep_dir}.git ]] || continue
        base=${dep_dir%/}
        base=${base##*/}
        [[ -z ${handled[${base}]:-} ]] || continue
        find "${dep_dir}" -maxdepth 1 -type f \
            \( -name '*.pkg.tar.zst' -o -name '*.pkg.tar.zst.sig' \) \
            -exec mv -vt "${FULL_ARTIFACTS}" {} +
        report_pkg_commit "${base}" "${dep_dir%/}"
    done
    shopt -u nullglob
}

cmd_build_package() {
    (($#)) || die "build-package requires at least one directory"
    local dir
    for dir in "$@"; do
        [[ -f ${dir}/PKGBUILD ]] || die "No PKGBUILD found in ${dir}"
        (
            build_pkgbuild_dir "${dir}"
        )
    done
    # Dependencies paru resolved from the AUR (e.g. libselinux/libsepol for
    # bootc) were built along the way – publish them so the repository stays
    # self-contained.
    collect_aur_dependency_packages
}

# Split a build-aur entry into PKG_NAME / PKG_COMMIT (empty if unpinned).
# Entries look like "name" or "name@<git commit>", e.g. foo@a2d92f21dec9...
parse_pkg_spec() {
    local spec=$1
    PKG_NAME=${spec%@*}
    PKG_COMMIT=""
    if [[ ${spec} == *@* ]]; then
        PKG_COMMIT=${spec##*@}
        [[ -n ${PKG_NAME} ]] ||
            die "Malformed package spec '${spec}': empty package name"
        [[ ${PKG_COMMIT} =~ ^[0-9a-fA-F]{7,64}$ ]] ||
            die "Malformed commit in '${spec}': '${PKG_COMMIT}' is not a git commit hash (expected hex, 7-64 characters, e.g. foo@a2d92f21dec9d466b9e1b473364aab142e24da11)"
    fi
}

# Report which commit of an AUR package was built, so that it can be pinned
# in AUR_PACKAGES later, and warn when a pinned package is no longer at the
# current head of its repository (making updates visible in the build log).
report_pkg_commit() {
    local pkg=$1 dir=$2 pinned_commit=${3:-}
    local built latest
    built=$(git -C "${dir}" rev-parse HEAD)
    log "COMMIT ${pkg} ${built}"

    # The AUR advertises HEAD twice, so only look at the first line.
    latest=$(git ls-remote "${AUR_URL}/${pkg}.git" HEAD | awk 'NR == 1 { print $1 }') || true
    if [[ -z ${latest} ]]; then
        log "WARNING: could not determine latest commit of ${pkg} – freshness not verified"
    elif [[ -n ${pinned_commit} && ${built} != "${latest}" ]]; then
        log "WARNING: ${pkg} was pinned to ${built}, but commit ${latest} is available – consider updating AUR_PACKAGES"
    fi
}

# Build an AUR package at a fixed git commit instead of current master.
build_pinned_aur_package() {
    local pkg=$1 commit=$2
    local dir="${CLONE_DIR}/${pkg}"

    log "Fetching AUR package ${pkg} at pinned commit ${commit}"
    rm -rf "${dir}"
    git clone --quiet "${AUR_URL}/${pkg}.git" "${dir}" ||
        die "Failed to clone AUR repository of ${pkg} (does the package exist?)"

    (
        cd "${dir}"
        git checkout --quiet --detach "${commit}" ||
            die "Could not check out ${commit} for ${pkg} (commit unknown to the repository?)"
        # Guard against unexpected resolution: HEAD must really be the wanted commit.
        [[ $(git rev-parse HEAD) == "${commit}"* ]] ||
            die "Checked out $(git rev-parse HEAD) but expected ${commit} for ${pkg}"
        report_pkg_commit "${pkg}" . "${commit}"
        build_pkgbuild_dir .
    )
}

cmd_build_aur() {
    (($#)) || die "build-aur requires at least one package name"

    sudo pacman -Syu --noconfirm

    # Pinned entries are built immediately (list order), so that later builds
    # can resolve them as dependencies. Unpinned entries keep using paru,
    # which sorts them and their dependencies among themselves.
    local -A handled=()
    local -a unpinned=()
    local spec
    for spec in "$@"; do
        parse_pkg_spec "${spec}"
        if [[ -n ${PKG_COMMIT} ]]; then
            build_pinned_aur_package "${PKG_NAME}" "${PKG_COMMIT}"
        else
            unpinned+=("${spec}")
            log "Building AUR package ${spec}"
        fi
        handled["${PKG_NAME}"]=1
    done

    if ((${#unpinned[@]})); then
        # paru wants all makepkg flags in one comma/space separated string.
        local mflags="${MAKEPKG_FLAGS[*]}"
        GIT_PAGER=cat PACKAGER="${PACKAGER}" \
            paru --noconfirm --skipreview --mflags "${mflags}" -Sa "${unpinned[@]}"
    fi

    # Collect the artifacts of every explicitly listed target and report the
    # commits they were built from.
    local pkg dir
    for pkg in "${unpinned[@]}"; do
        dir="${CLONE_DIR}/${pkg}"
        if [[ ! -d ${dir} ]]; then
            log "WARNING: ${pkg}: expected clone ${dir} not found (split package?)"
            continue
        fi
        find "${dir}" -maxdepth 1 -type f \
            \( -name '*.pkg.tar.zst' -o -name '*.pkg.tar.zst.sig' \) \
            -exec mv -vt "${FULL_ARTIFACTS}" {} +
        report_pkg_commit "${pkg}" "${dir}"
    done

    collect_aur_dependency_packages "${!handled[@]}"
}

sanitize_repo_files() {
    # Sanitize file names: colons etc. break consumers like GH Releases (which
    # replace them), leaving the database referencing non-existent files.
    shopt -s nullglob
    local pkg name sane
    for pkg in ./*.pkg.tar.zst; do
        name=${pkg##*/}
        sane=${name//[^A-Za-z0-9._-]/.}
        if [[ ${name} != "${sane}" ]]; then
            mv -v "${name}" "${sane}"
        fi
        # Keep signatures next to their renamed package.
        if [[ -e ${name}.sig && ${name} != "${sane}" ]]; then
            mv -v "${name}.sig" "${sane}.sig"
        fi
    done
}

cmd_build_repo() {
    local repo_dir=$1 db_name=$2
    [[ -d ${repo_dir} ]] || die "Repository directory not found: ${repo_dir}"
    [[ -n ${db_name} ]] || die "build-repo requires a database name"

    cd "${repo_dir}"
    sanitize_repo_files

    shopt -s nullglob
    local -a packages=(./*.pkg.tar.zst)
    ((${#packages[@]})) || die "No package files found in ${repo_dir}"

    log "Creating repository database ${db_name} with ${#packages[@]} packages"
    repo-add "${REPO_ADD_FLAGS[@]}" "${db_name}.db.tar.zst" "${packages[@]}"

    if ((${#REPO_ADD_FLAGS[@]})); then
        [[ -f ${db_name}.db.tar.zst.sig ]] || die "Database was not signed"
    fi
}

main() {
    while (($#)); do
        case $1 in
            --artifacts)
                ARTIFACTS_DIR=$2
                shift 2
                ;;
            --packager)
                PACKAGER=$2
                shift 2
                ;;
            --key-id)
                KEY_ID=$2
                shift 2
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            --* | -*)
                die "Unknown option: $1 (see --help)"
                ;;
            *)
                break
                ;;
        esac
    done

    (($#)) || die "No command given (see --help)"
    local command=$1
    shift

    ensure_writable
    ROOT=$(pwd)
    FULL_ARTIFACTS="${ROOT}/${ARTIFACTS_DIR}"
    init_signing

    case ${command} in
        build-package)
            sudo mkdir -p "${FULL_ARTIFACTS}"
            sudo chown "${BUILDER_USER}:${BUILDER_USER}" "${FULL_ARTIFACTS}"
            cmd_build_package "$@"
            ;;
        build-aur)
            sudo mkdir -p "${FULL_ARTIFACTS}"
            sudo chown "${BUILDER_USER}:${BUILDER_USER}" "${FULL_ARTIFACTS}"
            cmd_build_aur "$@"
            ;;
        build-repo)
            (($# == 2)) || die "build-repo requires exactly two arguments: DIR NAME"
            cmd_build_repo "$@"
            ;;
        *)
            usage
            die "Unknown command: ${command}"
            ;;
    esac
}

# Allow sourcing this script for testing individual functions.
if [[ ${BASH_SOURCE[0]} == "${0}" ]]; then
    main "$@"
fi

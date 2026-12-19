#!/usr/bin/env bash

set -euo pipefail

###############################################################################
# Image identity
###############################################################################
# This is the first mutable image phase. It writes the identity consumed by
# bootc tooling and makes the installed operating system identify itself as
# this image rather than as its upstream base.
#
# The Containerfile is the source of truth for IMAGE_NAME, IMAGE_VENDOR and
# UBLUE_IMAGE_TAG. BASE_IMAGE_NAME and FEDORA_MAJOR_VERSION both describe the
# base image, whose FROM line is their source of truth. A normal downstream fork
# only needs to change its image name and vendor.
###############################################################################

: "${IMAGE_NAME:?IMAGE_NAME must be set}"
: "${IMAGE_VENDOR:?IMAGE_VENDOR must be set}"
: "${UBLUE_IMAGE_TAG:?UBLUE_IMAGE_TAG must be set}"
: "${BASE_IMAGE_NAME:?BASE_IMAGE_NAME must be set}"

VERSION="${VERSION:-${UBLUE_IMAGE_TAG}}"
HOME_URL="${HOME_URL:-https://github.com/${IMAGE_VENDOR}/${IMAGE_NAME}}"
DOCUMENTATION_URL="${DOCUMENTATION_URL:-${HOME_URL}/blob/main/README.md}"
SUPPORT_URL="${SUPPORT_URL:-${HOME_URL}/issues}"
BUG_REPORT_URL="${BUG_REPORT_URL:-${SUPPORT_URL}/new}"

# ROOT_DIR is a test seam. It is empty in the Containerfile build, where these
# paths correctly resolve to the image root.
ROOT_DIR="${ROOT_DIR:-}"
IMAGE_INFO="${ROOT_DIR}/usr/share/ublue-os/image-info.json"
OS_RELEASE="${ROOT_DIR}/usr/lib/os-release"

# The base image owns the Fedora major; the Containerfile declares no ARG for
# it. VERSION_ID is never rewritten below, so a repeat run agrees. An explicit
# FEDORA_MAJOR_VERSION still wins, matching the URL overrides above.
if [[ -z "${FEDORA_MAJOR_VERSION:-}" && -r "${OS_RELEASE}" ]]; then
    FEDORA_MAJOR_VERSION="$(sed -n 's/^VERSION_ID="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${OS_RELEASE}")"
fi
: "${FEDORA_MAJOR_VERSION:?FEDORA_MAJOR_VERSION must be set or derivable from ${OS_RELEASE}}"

# The update source, and deliberately an *unverified* transport: nothing on an
# installed system can check this image's signature, so claiming otherwise would
# be decorative.
#
# `ostree-image-signed:` means "verify against /etc/containers/policy.json
# first". That policy comes from Common's shared overlay (10-overlay.sh), whose
# only sigstore scopes are ghcr.io/ublue-os and quay.io/toolbx-images; this
# namespace falls through to the `""` catch-all, which is
# insecureAcceptAnything. A signed transport would therefore report success
# without checking anything.
#
# Adding a scope would not fix it either, because the image is signed keyless:
# the identity lives in a URI SAN
# (https://github.com/${IMAGE_VENDOR}/${IMAGE_NAME}/.github/workflows/...), and
# containers/image matches a Fulcio certificate on `subjectEmail` alone —
# mandatory, exact, with an explicit FIXME for URI SANs in
# signature/fulcio_cert.go. A GitHub Actions certificate carries no email SAN,
# so no policy entry can match one. Device-side enforcement needs key-based
# signing first; see README "Image signing".
#
# Keep the docker:// spelling: the ISO path in the Justfile strips the transport
# with `sed 's|.*docker://||'` to recover the published reference.
IMAGE_REF="ostree-unverified-image:docker://ghcr.io/${IMAGE_VENDOR}/${IMAGE_NAME}"

json_escape() {
    local value=$1

    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\n'/\\n}
    value=${value//$'\r'/\\r}
    value=${value//$'\t'/\\t}
    printf '%s' "${value}"
}

set_os_release_value() {
    local key=$1
    local value=$2
    local escaped_value

    if grep -q "^${key}=" "${OS_RELEASE}"; then
        # These escapes are for the sed replacement only. The append branch
        # writes the value verbatim, so it must not see them.
        escaped_value=${value//\\/\\\\}
        escaped_value=${escaped_value//\"/\\\"}
        escaped_value=${escaped_value//&/\\&}
        escaped_value=${escaped_value//|/\\|}
        sed -i "s|^${key}=.*|${key}=\"${escaped_value}\"|" "${OS_RELEASE}"
    else
        printf '%s="%s"\n' "${key}" "${value}" >>"${OS_RELEASE}"
    fi
}

###############################################################################
# /usr/share/ublue-os/image-info.json
###############################################################################
# Preserve Bluefin's generic schema: bootc image builders and ISO tooling read
# image-ref, while UBlue-aware runtime tools use the remaining identity fields.
install -d "$(dirname "${IMAGE_INFO}")"
cat >"${IMAGE_INFO}" <<EOF
{
  "image-name": "$(json_escape "${IMAGE_NAME}")",
  "image-vendor": "$(json_escape "${IMAGE_VENDOR}")",
  "image-ref": "$(json_escape "${IMAGE_REF}")",
  "image-tag": "$(json_escape "${UBLUE_IMAGE_TAG}")",
  "base-image-name": "$(json_escape "${BASE_IMAGE_NAME}")",
  "fedora-version": "$(json_escape "${FEDORA_MAJOR_VERSION}")"
}
EOF

###############################################################################
# /usr/lib/os-release
###############################################################################
# Unlike the previous append-only implementation, replace existing base-image
# values. Fedora Silverblue already has VARIANT_ID, so appending only when it
# was absent left installed Finpilot images reporting themselves as Fedora.
if [[ -f "${OS_RELEASE}" ]]; then
    # Read the base image's derivation chain before ID is overwritten below.
    # Taking ID for this image drops the base distro out of the chain, and
    # ID_LIKE is where a well-behaved script looks once ID is unfamiliar.
    BASE_ID="$(sed -n 's/^ID="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${OS_RELEASE}")"
    BASE_ID_LIKE="$(sed -n 's/^ID_LIKE="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${OS_RELEASE}")"

    # Closest ancestor first, per the os-release spec. Dropping IMAGE_NAME
    # keeps a repeat run from listing this image as its own ancestor.
    ID_LIKE_VALUE=""
    for ancestor in ${BASE_ID} ${BASE_ID_LIKE}; do
        [[ "${ancestor}" == "${IMAGE_NAME}" ]] && continue
        [[ " ${ID_LIKE_VALUE} " == *" ${ancestor} "* ]] && continue
        ID_LIKE_VALUE="${ID_LIKE_VALUE:+${ID_LIKE_VALUE} }${ancestor}"
    done

    set_os_release_value "VARIANT_ID" "${IMAGE_NAME}"
    set_os_release_value "PRETTY_NAME" "${IMAGE_NAME} (Version: ${VERSION})"
    set_os_release_value "NAME" "${IMAGE_NAME}"

    # ID is the machine-readable identity. Leaving the base's value here is
    # what makes an installed image keep introducing itself as its base:
    # systemd falls back to DEFAULT_HOSTNAME for an unconfigured hostname, and
    # bootc installers derive the ostree stateroot name from ID. Neither is
    # retroactive -- an existing install keeps the stateroot and hostname it
    # was given.
    set_os_release_value "ID" "${IMAGE_NAME}"
    if [[ -n "${ID_LIKE_VALUE}" ]]; then
        set_os_release_value "ID_LIKE" "${ID_LIKE_VALUE}"
    fi
    set_os_release_value "DEFAULT_HOSTNAME" "${IMAGE_NAME}"

    # No CPE vendor here is registered with NIST, so this string matches no CVE
    # feed either way. It is still worth owning: leaving it is a claim to be
    # the base image, which is the one reading a scanner would act on.
    set_os_release_value "CPE_NAME" "cpe:/o:${IMAGE_VENDOR}:${IMAGE_NAME}:${FEDORA_MAJOR_VERSION}"
    set_os_release_value "HOME_URL" "${HOME_URL}"
    set_os_release_value "DOCUMENTATION_URL" "${DOCUMENTATION_URL}"
    set_os_release_value "SUPPORT_URL" "${SUPPORT_URL}"
    set_os_release_value "BUG_REPORT_URL" "${BUG_REPORT_URL}"
    set_os_release_value "VERSION" "${VERSION} (${BASE_IMAGE_NAME})"
    set_os_release_value "OSTREE_VERSION" "${VERSION}"
    set_os_release_value "IMAGE_ID" "${IMAGE_NAME}"
    set_os_release_value "IMAGE_VERSION" "${VERSION}"

    # The build commit is deliberately not written here. SHA_HEAD_SHORT is
    # declared late in the Containerfile so a new commit only invalidates the
    # label layer, and this phase runs first, so the value is not available.
    # The commit ships as org.opencontainers.image.revision instead.
fi

###############################################################################
# /usr/share/ublue-os/motd/template.md
###############################################################################
# The terminal banner /etc/profile.d/ublue-motd.sh prints. Unlike uwelcome,
# which reads NAME from os-release, it hard-codes Bluefin: a "Welcome to
# Bluefin" heading and links to Bluefin's issues, forum and docs. Rewrite the
# name (keeping the icon) and point the links at this image's os-release URLs;
# the forum has no counterpart here, so its line goes. Fail when any Bluefin
# reference survives, so an upstream template change can't silently bring it
# back.
MOTD_TEMPLATE="${ROOT_DIR}/usr/share/ublue-os/motd/template.md"
sed_replacement() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//&/\\&}
    value=${value//|/\\|}
    printf '%s' "${value}"
}
if [[ -f "${MOTD_TEMPLATE}" ]]; then
    DISPLAY_NAME="${IMAGE_NAME^}"
    sed -i \
        -e "1,/^# / s|^\(# .*Welcome to \).*$|\1$(sed_replacement "${DISPLAY_NAME}")|" \
        -e "s|https://issues\.projectbluefin\.io/\{0,1\}|$(sed_replacement "${SUPPORT_URL}")|g" \
        -e "s|https://docs\.projectbluefin\.io/\{0,1\}|$(sed_replacement "${DOCUMENTATION_URL}")|g" \
        -e '/ask\.projectbluefin\.io/d' \
        "${MOTD_TEMPLATE}"
    grep -q "^# .*Welcome to ${DISPLAY_NAME}$" "${MOTD_TEMPLATE}" || {
        printf 'No "Welcome to" heading in %s\n' "${MOTD_TEMPLATE}" >&2
        exit 1
    }
    if grep -n 'projectbluefin\.io' "${MOTD_TEMPLATE}" >&2; then
        printf 'Unhandled Bluefin link in %s\n' "${MOTD_TEMPLATE}" >&2
        exit 1
    fi
fi

###############################################################################
# /usr/share/ublue-os/fastfetch.jsonc
###############################################################################
# Bluefin's fastfetch shows its own weekly counts: "Murder Chickens" (Bluefin
# users) and "Bazaar Installs". They describe Bluefin, not this image, so drop
# both modules, matched on the count files they read rather than their labels,
# then collapse the doubled "break" they leave behind. The logo is swapped in
# custom/files/etc/ublue-os/fastfetch.json, not here.
#
# The file is JSON in practice despite the .jsonc name; should upstream add
# comments, jq fails and so does the build, which is the right outcome.
FASTFETCH_CONFIG="${ROOT_DIR}/usr/share/ublue-os/fastfetch.jsonc"
if [[ -f "${FASTFETCH_CONFIG}" ]]; then
    jq '.modules |= (
            map(select(
                (type == "object" and ((.text // "") | test("fastfetch-user-count|bazaar-install-count")))
                | not
            ))
            | reduce .[] as $m ([]; if $m == "break" and (.[-1] == "break") then . else . + [$m] end)
        )' "${FASTFETCH_CONFIG}" >"${FASTFETCH_CONFIG}.new"
    mv "${FASTFETCH_CONFIG}.new" "${FASTFETCH_CONFIG}"
    if grep -nE 'Murder Chickens|Bazaar Installs' "${FASTFETCH_CONFIG}" >&2; then
        printf 'Unhandled Bluefin count in %s\n' "${FASTFETCH_CONFIG}" >&2
        exit 1
    fi
fi

printf 'Wrote %s\n' "${IMAGE_INFO}"
printf '  image-name: %s\n' "${IMAGE_NAME}"
printf '  image-vendor: %s\n' "${IMAGE_VENDOR}"

#!/usr/bin/env bash
# Auto-upgrade script for aliyun-cli (lenik/mod-aliyun-cli, branch lenik).
# Invoked standalone or by /home/redist/scripts/upgrade-all.py (monthly cron).
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PARENT_DIR="$(dirname "$REPO_DIR")"
BRANCH="lenik"
UPSTREAM_BRANCH="master"
DPUT_HOST="${DPUT_HOST:-s1}"
DRY_RUN=0
FORCE=0
BUILD_ONLY=0
NO_PUSH=0
NO_UPLOAD=0
NO_RELEASE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)    DRY_RUN=1 ;;
        --force)      FORCE=1 ;;
        --build-only) BUILD_ONLY=1 ;;
        --no-push)    NO_PUSH=1 ;;
        --no-upload)  NO_UPLOAD=1 ;;
        --no-release) NO_RELEASE=1 ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/upgrade.sh [OPTIONS]

Options:
  --dry-run     Check upstream version and report whether an upgrade is needed
  --force       Rebuild/republish even if already at the latest upstream version
  --build-only  Only build orig tarball and .deb packages for the current changelog version
  --no-push     Skip git push to origin
  --no-upload   Skip dput upload to private APT repository
  --no-release  Skip GitHub Release creation
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$*"
}

setup_proxy() {
    if [[ -z "${http_proxy:-}" && -z "${HTTP_PROXY:-}" ]]; then
        if (echo >/dev/tcp/127.0.0.1/8118) >/dev/null 2>&1; then
            export http_proxy="http://localhost:8118"
            export https_proxy="http://localhost:8118"
            export HTTP_PROXY="http://localhost:8118"
            export HTTPS_PROXY="http://localhost:8118"
            export no_proxy="localhost,127.0.0.1,::1,192.168.0.0/16,10.0.0.0/8,s1"
            export NO_PROXY="$no_proxy"
        fi
    fi
    export GOPROXY="${GOPROXY:-https://proxy.golang.org,direct}"
    export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"
}

resolve_gpg_identity() {
    local login uid_line
    login="$(id -un)"
    uid_line="$(gpg --list-secret-keys --with-colons 2>/dev/null \
        | awk -F: -v u="$(echo "$login" | tr '[:upper:]' '[:lower:]')" '
            $1=="uid" {
                name=$10
                sub(/[ (<].*$/, "", name)
                if (tolower(name) == u) { print $10; exit }
            }')"
    if [[ -n "$uid_line" ]]; then
        DEBFULLNAME="$(printf '%s' "$uid_line" | sed -E 's/[[:space:]]*<[^>]+>$//')"
        DEBEMAIL="$(printf '%s' "$uid_line" | sed -nE 's/.*<([^>]+)>.*/\1/p')"
        export DEBFULLNAME DEBEMAIL
    fi
}

build_orig_tarball() {
    local up_ver="$1"
    local orig="${PARENT_DIR}/aliyun-cli_${up_ver}+ds.orig.tar.xz"
    log "Building orig tarball: ${orig}"
    XZ_OPT="-T0 -6" tar -C "$REPO_DIR" \
        --exclude='.git' \
        --exclude='.git/*' \
        --exclude='aliyun-openapi-meta/.git' \
        --exclude='debian' \
        --exclude='scripts' \
        --exclude='.pc' \
        --exclude='bundledmeta/.generated' \
        --transform="s,^\\.,aliyun-cli-${up_ver}+ds," \
        -cJf "$orig" .
}

build_packages() {
    local up_ver="$1"
    log "Ensuring Go module cache is populated..."
    go mod download
    build_orig_tarball "$up_ver"
    log "Running dpkg-buildpackage (3.0 quilt)..."
    dpkg-buildpackage -us -uc -j"$(nproc)"
}

cd "$REPO_DIR"
setup_proxy

if [[ "$BUILD_ONLY" -eq 1 ]]; then
    CUR_DEB_VER="$(dpkg-parsechangelog -SVersion)"
    CUR_UP_VER="$(printf '%s' "$CUR_DEB_VER" | sed 's/+ds.*//; s/-.*//')"
    log "Build-only mode for ${CUR_DEB_VER} (upstream ${CUR_UP_VER})"
    build_packages "$CUR_UP_VER"
    exit 0
fi

# Guard against concurrent runs
exec 9>"${PARENT_DIR}/.aliyun-cli-upgrade.lock"
if ! flock -n 9; then
    log "Another upgrade.sh instance is running; exiting."
    exit 0
fi

if [[ -n "$(git status --porcelain)" ]]; then
    log "ERROR: Working tree is dirty; aborting automated upgrade."
    git status -sb
    exit 1
fi

log "Fetching upstream tags and branches..."
git fetch upstream --tags

LATEST_TAG="$(git tag -l --sort=-v:refname 'v*' | head -n1)"
if [[ -z "$LATEST_TAG" ]]; then
    log "ERROR: Could not find any upstream v* tag."
    exit 1
fi
LATEST_VER="${LATEST_TAG#v}"

CUR_DEB_VER="$(dpkg-parsechangelog -SVersion)"
CUR_UP_VER="$(printf '%s' "$CUR_DEB_VER" | sed 's/+ds.*//; s/-.*//')"

log "Current packaged upstream: ${CUR_UP_VER} (deb ${CUR_DEB_VER}); latest upstream: ${LATEST_VER} (${LATEST_TAG})"

if [[ "$LATEST_VER" == "$CUR_UP_VER" && "$FORCE" -eq 0 ]]; then
    log "Already up to date at ${LATEST_VER}."
    exit 0
fi

NEW_DEB_VER="${LATEST_VER}+ds-1"
if [[ "$LATEST_VER" == "$CUR_UP_VER" && "$FORCE" -eq 1 ]]; then
    # Increment Debian revision on forced rebuild of same upstream version
    CUR_REV="${CUR_DEB_VER##*-}"
    NEW_DEB_VER="${LATEST_VER}+ds-$((CUR_REV + 1))"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "[dry-run] Would upgrade aliyun-cli from ${CUR_DEB_VER} to ${NEW_DEB_VER} (${LATEST_TAG})."
    exit 0
fi

# Fast-forward local master branch to upstream/master
git branch -f "$UPSTREAM_BRANCH" "upstream/${UPSTREAM_BRANCH}"

# Ensure we are on lenik branch
git checkout "$BRANCH"

if [[ "$LATEST_VER" != "$CUR_UP_VER" ]]; then
    log "Merging upstream tag ${LATEST_TAG} into ${BRANCH}..."
    git merge --no-edit "$LATEST_TAG"
    log "Updating aliyun-openapi-meta submodule..."
    git submodule update --init --recursive --depth 1 aliyun-openapi-meta
fi

log "Verifying Debian quilt patches apply cleanly..."
QUILT_PATCHES=debian/patches quilt push -a
QUILT_PATCHES=debian/patches quilt pop -a
rm -rf .pc

resolve_gpg_identity
log "Updating debian/changelog to ${NEW_DEB_VER}..."
dch --newversion "${NEW_DEB_VER}" --distribution testing \
    "Upgrade to upstream Alibaba Cloud CLI ${LATEST_TAG} and refresh Debian build."

git add debian/changelog
git commit -m "Upgrade Debian packaging to ${NEW_DEB_VER} (upstream ${LATEST_TAG})" \
    -m "Automated monthly upgrade from upstream aliyun/aliyun-cli ${LATEST_TAG}."

build_packages "$LATEST_VER"

ARCH="$(dpkg --print-architecture)"
CHANGES_FILE="${PARENT_DIR}/aliyun-cli_${NEW_DEB_VER}_${ARCH}.changes"
DEB_BIN="${PARENT_DIR}/aliyun-cli_${NEW_DEB_VER}_${ARCH}.deb"
DEB_DATA="${PARENT_DIR}/aliyun-cli-data_${NEW_DEB_VER}_all.deb"
TAG_NAME="debian/${NEW_DEB_VER}"

git tag -f "$TAG_NAME" -m "Debian package release ${NEW_DEB_VER}"

if [[ "$NO_PUSH" -eq 0 ]]; then
    log "Pushing ${UPSTREAM_BRANCH}, ${BRANCH}, and ${TAG_NAME} to origin..."
    git push origin "$UPSTREAM_BRANCH" "$BRANCH"
    git push -f origin "$TAG_NAME"
fi

if [[ "$NO_UPLOAD" -eq 0 ]]; then
    log "Uploading ${CHANGES_FILE} to ${DPUT_HOST}..."
    dput -f "$DPUT_HOST" "$CHANGES_FILE"
fi

if [[ "$NO_RELEASE" -eq 0 ]] && command -v gh >/dev/null 2>&1; then
    log "Publishing GitHub Release ${TAG_NAME}..."
    if gh release view "$TAG_NAME" >/dev/null 2>&1; then
        gh release upload "$TAG_NAME" "$DEB_BIN" "$DEB_DATA" --clobber
    else
        gh release create "$TAG_NAME" "$DEB_BIN" "$DEB_DATA" \
            --target "$BRANCH" \
            --title "aliyun-cli ${NEW_DEB_VER} (Debian)" \
            --notes "Optimized Debian build of upstream [aliyun/aliyun-cli ${LATEST_TAG}](https://github.com/aliyun/aliyun-cli/releases/tag/${LATEST_TAG}) with shared \`libzstd1\` and external \`aliyun-cli-data\` (\`ALIMETA2\`)."
    fi
fi

log "Upgrade to ${NEW_DEB_VER} completed successfully."

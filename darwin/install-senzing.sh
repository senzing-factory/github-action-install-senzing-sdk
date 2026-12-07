#!/usr/bin/env bash
set -eo pipefail

# Clean up temp files on exit
trap 'rm -f /tmp/staging-versions /tmp/senzingsdk.dmg /tmp/senzingsdk.pkg; rm -rf /tmp/senzingsdk-expanded' EXIT

############################################
# configure-vars
# GLOBALS:
#   SENZING_INSTALL_VERSION
#     one of: production-v<X>, staging-v<X>
#             X.Y.Z, X.Y.Z.ABCDE
#   SENZINGSDK_REPOSITORY (optional)
#   SENZINGSDK_REPOSITORY_PATH (optional)
#   DARWIN_INSTALLER (optional: native, homebrew)
#   SENZINGSDK_TOKEN (optional, required for homebrew + staging)
############################################
configure-vars() {

  PRODUCTION_URI="s3://senzing-production-osx/"
  PRODUCTION_URL="https://senzing-production-osx.s3.amazonaws.com/"
  STAGING_URI="s3://senzing-staging-osx/"
  STAGING_URL="https://senzing-staging-osx.s3.amazonaws.com/"

  PRODUCTION_TAP="Senzing/senzingsdk"
  PRODUCTION_CASK="senzingsdk"
  STAGING_TAP="senzing-factory/senzingsdk-staging"
  STAGING_TAP_REPO="senzing-factory/homebrew-senzingsdk-staging"
  STAGING_CASK="senzingsdk-staging"

  # Phase 1: Determine repository
  if [ -n "$SENZINGSDK_REPOSITORY_PATH" ]; then

    echo "[INFO] install senzingsdk from supplied repository"
    SENZINGSDK_URI="s3://$SENZINGSDK_REPOSITORY_PATH/"
    SENZINGSDK_URL="https://$SENZINGSDK_REPOSITORY_PATH.s3.amazonaws.com/"
    REPO_KIND="custom"

  elif [[ "$SENZING_INSTALL_VERSION" =~ ^production-v[0-9]+$ ]]; then

    echo "[INFO] install senzingsdk from production"
    SENZINGSDK_URI="$PRODUCTION_URI"
    SENZINGSDK_URL="$PRODUCTION_URL"
    REPO_KIND="production"

  elif [[ "$SENZING_INSTALL_VERSION" =~ ^staging-v[0-9]+$ ]]; then

    echo "[INFO] install senzingsdk from staging"
    SENZINGSDK_URI="$STAGING_URI"
    SENZINGSDK_URL="$STAGING_URL"
    REPO_KIND="staging"

  elif [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then

    REPO="${SENZINGSDK_REPOSITORY:-staging}"
    echo "[INFO] install senzingsdk version $SENZING_INSTALL_VERSION from $REPO"
    if [[ "$REPO" == "production" ]]; then
      SENZINGSDK_URI="$PRODUCTION_URI"
      SENZINGSDK_URL="$PRODUCTION_URL"
      REPO_KIND="production"
    else
      SENZINGSDK_URI="$STAGING_URI"
      SENZINGSDK_URL="$STAGING_URL"
      REPO_KIND="staging"
    fi

  else
    echo "[ERROR] senzingsdk install version $SENZING_INSTALL_VERSION is unsupported"
    exit 1
  fi

  # Phase 2: Determine major version
  if [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    MAJOR_VERSION="${SENZING_INSTALL_VERSION%%.*}"
  else
    MAJOR_VERSION=$(echo "$SENZING_INSTALL_VERSION" | grep -Eo '[0-9]+$')
  fi
  export MAJOR_VERSION
  echo "[INFO] major version is: $MAJOR_VERSION"
  is-major-version-greater-than-3

  # Phase 3: Determine installer (native vs homebrew)
  determine-installer

  # Phase 4: Determine artifact / pin version
  if [[ "$DARWIN_INSTALLER" == "native" ]]; then
    if [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]{5}$ ]]; then
      determine-build-for-version
    elif [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      determine-latest-build-for-semver
    else
      determine-latest-build-for-major-version
    fi
  else
    determine-homebrew-version
  fi

}

############################################
# determine-installer
# GLOBALS:
#   DARWIN_INSTALLER (input/output)
#   SENZING_INSTALL_VERSION
#   SENZINGSDK_REPOSITORY_PATH
############################################
determine-installer() {

  if [[ -n "$DARWIN_INSTALLER" && "$DARWIN_INSTALLER" != "homebrew" && "$DARWIN_INSTALLER" != "native" ]]; then
    echo "[ERROR] invalid darwin-installer '$DARWIN_INSTALLER'; must be 'homebrew' or 'native'"
    exit 1
  fi

  local detected
  if [[ "$SENZING_INSTALL_VERSION" =~ ^([0-9]+)\.([0-9]+)\.[0-9]+ ]]; then
    local major="${BASH_REMATCH[1]}"
    local minor="${BASH_REMATCH[2]}"
    if [[ "$major" -gt 4 ]] || { [[ "$major" -eq 4 ]] && [[ "$minor" -ge 3 ]]; }; then
      detected="homebrew"
    else
      detected="native"
    fi
  else
    # Floating tag (staging-vN / production-vN). 4.3.0 is now live on
    # the prod Homebrew tap, so float defaults to homebrew. Callers
    # who need the legacy DMG flow can opt out via darwin-installer=native.
    detected="homebrew"
  fi

  if [[ -z "$DARWIN_INSTALLER" ]]; then
    DARWIN_INSTALLER="$detected"
    echo "[INFO] auto-detected darwin-installer: $DARWIN_INSTALLER"
  elif [[ "$DARWIN_INSTALLER" == "homebrew" && "$detected" == "native" && "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    echo "::warning::darwin-installer=homebrew requested but version $SENZING_INSTALL_VERSION is pre-4.3.0; homebrew install is supported for SDK 4.3.0+ only, falling back to native"
    DARWIN_INSTALLER="native"
  else
    echo "[INFO] darwin-installer: $DARWIN_INSTALLER"
  fi

  if [[ "$DARWIN_INSTALLER" == "homebrew" && -n "$SENZINGSDK_REPOSITORY_PATH" ]]; then
    echo "[ERROR] senzingsdk-repository-path is not supported with darwin-installer=homebrew; use darwin-installer=native"
    exit 1
  fi

  export DARWIN_INSTALLER

}

############################################
# is-major-version-greater-than-3
# GLOBALS:
#   MAJOR_VERSION
############################################
is-major-version-greater-than-3() {

  if [[ $MAJOR_VERSION -gt 3 ]]; then
    return 0
  else
    echo "[ERROR] this action only supports senzing major versions 4 and higher"
    echo "[ERROR] please refer to https://github.com/senzing-factory/github-action-install-senzing-api"
    echo "[ERROR] for installing senzing versions 3 and lower"
    exit 1
  fi

}

############################################
# is-modern-build-format
# Returns 0 if $1 >= 4.3.2 (artifact is .pkg), 1 otherwise (artifact is
# .dmg). 4.3.2 is the first SDK release published only in the new format;
# 4.3.1 and earlier still have a .dmg in S3 alongside any .pkg.
# ARGS:
#   $1 - version in X.Y.Z or X.Y.Z.BUILD form
############################################
is-modern-build-format() {

  local v="$1"
  local major minor patch
  IFS='.' read -r major minor patch _ <<< "$v"
  (( major > 4 || (major == 4 && minor > 3) || (major == 4 && minor == 3 && patch >= 2) ))

}

############################################
# list-latest-build
# Lists $SENZINGSDK_URI on S3 and returns the
# latest build (lexicographic sort) whose name
# contains the supplied filter pattern. Accepts
# both .dmg (legacy) and .pkg (4.3.2+) artifacts.
#
# Sort ambiguity for transitional versions:
# 4.3.0 and 4.3.1 have BOTH .dmg and .pkg present
# in S3. sort -r picks .pkg (p > d), so a
# semver lookup for those versions returns the
# .pkg. Both formats contain the same SDK build,
# so install-senzing's .pkg dispatch handles it
# correctly. 4.3.2+ has .pkg only; pre-4.3.0 has
# .dmg only — no ambiguity in those ranges.
#
# ARGS:
#   $1 - filter pattern passed to grep
# GLOBALS:
#   SENZINGSDK_URI
# OUTPUTS:
#   echoes the S3 key (may include subdir
#   prefix) to stdout, or empty if no match
############################################
list-latest-build() {

  local pattern="$1"
  # Top level only -- NOT --recursive. A recursive listing returns keys
  # under any prefix, and a prefix that sorts after the plain key wins the
  # `sort -r` below, resolving a pin to a copy nobody asked for.
  #
  # `|| true` only on the two greps: a "no match" (exit 1) is a
  # legitimate empty result that callers handle. Errors from
  # `aws s3 ls` (network, credentials) propagate via pipefail.
  aws s3 ls "$SENZINGSDK_URI" --no-sign-request \
    | { grep -o -E '[^ ]+\.(dmg|pkg)$' || true; } \
    | { grep "$pattern" || true; } \
    | sort -r \
    | head -n 1

}

############################################
# determine-latest-build-for-major-version
# GLOBALS:
#   MAJOR_VERSION
#   SENZINGSDK_URL
############################################
determine-latest-build-for-major-version() {

  local latest
  latest=$(list-latest-build "_${MAJOR_VERSION}")
  if [ -z "$latest" ]; then
    echo "[ERROR] no build found for major version $MAJOR_VERSION"
    exit 1
  fi
  echo "[INFO] latest version for major version $MAJOR_VERSION is: $latest"

  SENZINGSDK_BUILD_URL="$SENZINGSDK_URL$latest"

}

############################################
# determine-latest-build-for-semver
# GLOBALS:
#   SENZING_INSTALL_VERSION
#   SENZINGSDK_URL
############################################
determine-latest-build-for-semver() {

  local latest
  latest=$(list-latest-build "_${SENZING_INSTALL_VERSION}\.")
  if [ -z "$latest" ]; then
    echo "[ERROR] no build found for version $SENZING_INSTALL_VERSION"
    exit 1
  fi
  echo "[INFO] latest build for $SENZING_INSTALL_VERSION is: $latest"

  SENZINGSDK_BUILD_URL="$SENZINGSDK_URL$latest"

}

############################################
# determine-build-for-version
# Constructs the artifact URL for an exact X.Y.Z.BUILD version. Extension
# is derived from the version: .pkg for 4.3.2+ (modern), .dmg otherwise
# (legacy). No S3 lookup needed.
# GLOBALS:
#   SENZING_INSTALL_VERSION  (X.Y.Z.BUILD)
#   SENZINGSDK_URL           (output prefix)
#   SENZINGSDK_BUILD_URL     (output)
############################################
determine-build-for-version() {

  local ext
  if is-modern-build-format "$SENZING_INSTALL_VERSION"; then
    ext="pkg"
  else
    ext="dmg"
  fi
  SENZINGSDK_BUILD_URL="${SENZINGSDK_URL}senzingsdk_${SENZING_INSTALL_VERSION}.${ext}"

}

############################################
# determine-homebrew-version
# GLOBALS:
#   SENZING_INSTALL_VERSION
#   HOMEBREW_PIN_VERSION (output)
#     empty for floating tags (cask resolves latest itself)
#     X.Y.Z.BUILD otherwise (exported via HOMEBREW_SENZING_SDK_VERSION)
############################################
determine-homebrew-version() {

  if [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]{5}$ ]]; then
    HOMEBREW_PIN_VERSION="$SENZING_INSTALL_VERSION"
    echo "[INFO] pinning homebrew install to $HOMEBREW_PIN_VERSION"
  elif [[ "$SENZING_INSTALL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    local latest filename
    latest=$(list-latest-build "_${SENZING_INSTALL_VERSION}\.")
    if [ -z "$latest" ]; then
      echo "[ERROR] no build found for semantic version $SENZING_INSTALL_VERSION"
      exit 1
    fi
    # The listing is top level only, so this is belt and braces: strip
    # anything up to the basename, then peel off the prefix/suffix via
    # parameter expansion (no sed regex required).
    filename="${latest##*/}"
    HOMEBREW_PIN_VERSION="${filename#senzingsdk_}"
    HOMEBREW_PIN_VERSION="${HOMEBREW_PIN_VERSION%.dmg}"
    HOMEBREW_PIN_VERSION="${HOMEBREW_PIN_VERSION%.pkg}"
    if [[ ! "$HOMEBREW_PIN_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "[ERROR] could not parse build version from S3 filename '$filename' (expected senzingsdk_X.Y.Z.BUILD.{dmg,pkg})"
      exit 1
    fi
    echo "[INFO] resolved $SENZING_INSTALL_VERSION to homebrew pin version $HOMEBREW_PIN_VERSION"
  else
    HOMEBREW_PIN_VERSION=""
    echo "[INFO] no homebrew pin version; cask will resolve latest"
  fi

}

############################################
# homebrew-cask-ref
# Echoes the fully-qualified "<tap>/<cask>" reference for the current
# REPO_KIND. Installing by this fully-qualified name is an explicit request
# for that exact cask, so Homebrew 6.0 trusts just that item — instead of
# refusing the auto-migrated bare short name `senzingsdk`, which redirects
# (via Homebrew's cask_tap_migrations) into the untrusted third-party tap.
# GLOBALS:
#   REPO_KIND
#   PRODUCTION_TAP / PRODUCTION_CASK
#   STAGING_TAP / STAGING_CASK
############################################
homebrew-cask-ref() {

  case "$REPO_KIND" in
    production) echo "$PRODUCTION_TAP/$PRODUCTION_CASK" ;;
    staging) echo "$STAGING_TAP/$STAGING_CASK" ;;
    *)
      echo "[ERROR] unsupported repository '$REPO_KIND' for homebrew install" >&2
      return 1
      ;;
  esac

}

############################################
# install-via-homebrew
# GLOBALS:
#   REPO_KIND
#   HOMEBREW_PIN_VERSION
#   SENZINGSDK_TOKEN
############################################
install-via-homebrew() {

  case "$REPO_KIND" in
    production)
      echo "[INFO] brew tap $PRODUCTION_TAP"
      brew tap "$PRODUCTION_TAP"
      ;;
    staging)
      if [ -z "$SENZINGSDK_TOKEN" ]; then
        echo "[ERROR] senzingsdk-token is required for homebrew installs from the staging tap (private repo $STAGING_TAP_REPO)"
        exit 1
      fi
      echo "[INFO] brew tap $STAGING_TAP (with token)"
      tap-with-token "$STAGING_TAP"
      ;;
    *)
      echo "[ERROR] unsupported repository '$REPO_KIND' for homebrew install"
      exit 1
      ;;
  esac

  # Fully-qualified ref (tap/cask) so Homebrew 6.0 tap-trust accepts it.
  local cask_ref
  cask_ref="$(homebrew-cask-ref)"

  export HOMEBREW_SENZING_ACCEPT_EULA="i_accept_the_senzing_eula"
  if [ -n "$HOMEBREW_PIN_VERSION" ]; then
    export HOMEBREW_SENZING_SDK_VERSION="$HOMEBREW_PIN_VERSION"
    echo "[INFO] brew install --cask $cask_ref (pinned to $HOMEBREW_PIN_VERSION)"
  else
    echo "[INFO] brew install --cask $cask_ref (latest)"
  fi
  brew install --cask "$cask_ref"

  link-homebrew-prefix
  publish-homebrew-env

}

############################################
# tap-with-token
# Tap a private Homebrew tap with auth.
#
# `brew tap` spawns git as a subprocess, and brew filters its child
# process environment (anything not in HOMEBREW_* tends to get dropped),
# so GIT_ASKPASS doesn't survive the trip. The pattern that does survive
# is `git config --global url.<auth>.insteadOf <public>`: git reads
# ~/.gitconfig from disk, which brew can't strip.
#
# Set the insteadOf rewrite immediately before `brew tap` and unset
# immediately after. The token lives in ~/.gitconfig only for the
# duration of the tap call. On ephemeral CI runners with a ~1-hour
# app token, the exposure window is small.
#
# ARGS:
#   $1 - tap name (user/name)
# GLOBALS:
#   SENZINGSDK_TOKEN
############################################
tap-with-token() {

  local tap_name="$1"
  local match_url="https://github.com/"
  local auth_url="https://x-access-token:${SENZINGSDK_TOKEN}@github.com/"
  local cleanup="git config --global --unset \"url.${auth_url}.insteadOf\" 2>/dev/null || true"

  # Make sure the credential is removed from ~/.gitconfig even if brew tap
  # is killed mid-flight by SIGINT/SIGTERM (Ctrl-C on a dev machine). RETURN
  # handles normal exit from the function; the explicit INT/TERM unset at
  # the bottom prevents the signal traps from leaking into later functions.
  # shellcheck disable=SC2064  # intentional: capture $cleanup expansion now,
  # so the trap fires with the right url even if locals have gone out of scope.
  trap "$cleanup" RETURN INT TERM

  git config --global "url.${auth_url}.insteadOf" "$match_url"
  local status=0
  brew tap "$tap_name" || status=$?

  trap - INT TERM

  if [ "$status" -ne 0 ]; then
    # `exit` skips RETURN traps, so unset the insteadOf entry explicitly
    # before bailing — otherwise the auth URL stays in ~/.gitconfig.
    eval "$cleanup"
    echo "[ERROR] brew tap failed (exit $status)"
    exit "$status"
  fi

}

############################################
# link-homebrew-prefix
# Symlink $HOME/senzing -> $(brew --prefix)/opt/senzing so that
# verify-installation and downstream consumers expecting the
# native install path keep working.
############################################
link-homebrew-prefix() {

  local brew_prefix brew_senzing
  brew_prefix="$(brew --prefix)"
  brew_senzing="$brew_prefix/opt/senzing"

  if [ ! -d "$brew_senzing" ]; then
    echo "[ERROR] expected homebrew install target $brew_senzing not found"
    exit 1
  fi

  if [ -e "$HOME/senzing" ] || [ -L "$HOME/senzing" ]; then
    rm -rf "$HOME/senzing"
  fi
  ln -s "$brew_senzing" "$HOME/senzing"
  echo "[INFO] symlinked $HOME/senzing -> $brew_senzing"

}

############################################
# publish-homebrew-env
# Forward SDK env vars to subsequent workflow steps.
# libSz.dylib loads @rpath/libssl.3.dylib and @rpath/libcrypto.3.dylib
# at runtime; the cask's `depends_on openssl@3` installs them but
# libSz's rpath doesn't include Homebrew's openssl@3 prefix. Add it to
# DYLD_LIBRARY_PATH so consumers don't have to wire it up themselves.
############################################
publish-homebrew-env() {

  local senzing_root="$HOME/senzing/er"
  local openssl_lib
  openssl_lib="$(brew --prefix openssl@3)/lib"
  {
    echo "SENZING_ROOT=$senzing_root"
    echo "DYLD_LIBRARY_PATH=${senzing_root}/lib:${openssl_lib}${DYLD_LIBRARY_PATH:+:${DYLD_LIBRARY_PATH}}"
  } >> "${GITHUB_ENV:-/dev/null}"
  # PATH additions belong in $GITHUB_PATH (one dir per line). Writing
  # PATH=... to $GITHUB_ENV would freeze a snapshot of $PATH and clobber
  # any modifications other steps (or the runner) make in between.
  echo "${senzing_root}/bin" >> "${GITHUB_PATH:-/dev/null}"

}

############################################
# download-build
# Downloads the SDK build artifact to /tmp/senzingsdk.<ext>, where <ext>
# is taken from the URL (currently `pkg` for v4+, `dmg` for legacy v3).
# GLOBALS:
#   SENZINGSDK_BUILD_URL    (input)
#   SENZINGSDK_LOCAL_FILE   (output: absolute path to downloaded artifact)
############################################
download-build() {

  local ext
  ext="${SENZINGSDK_BUILD_URL##*.}"
  SENZINGSDK_LOCAL_FILE="/tmp/senzingsdk.${ext}"

  echo "[INFO] curl --fail --output ${SENZINGSDK_LOCAL_FILE} SENZINGSDK_BUILD_URL_REDACTED"
  curl --fail --output "$SENZINGSDK_LOCAL_FILE" "$SENZINGSDK_BUILD_URL"

}

############################################
# install-openssl
# Temporary workaround for native installs: SDK
# DMG no longer bundles OpenSSL 3. The Homebrew
# cask declares openssl@3 as a formula
# dependency, so this is only needed on the
# native path.
############################################
install-openssl() {

  local version
  version=$(grep -o '"VERSION": "[^"]*"' "$HOME"/senzing/er/szBuildVersion.json | cut -d'"' -f4)
  local major minor _patch
  IFS='.' read -r major minor _patch <<< "$version"

  if [[ "$major" -gt 4 ]] || { [[ "$major" -eq 4 ]] && [[ "$minor" -ge 3 ]]; }; then
    echo "[INFO] SDK version $version requires OpenSSL 3, installing via Homebrew (temporary workaround)"
    brew install openssl@3
    local openssl_lib
    openssl_lib="$(brew --prefix openssl@3)/lib"
    echo "[INFO] adding $openssl_lib to DYLD_LIBRARY_PATH"
    echo "DYLD_LIBRARY_PATH=${openssl_lib}${DYLD_LIBRARY_PATH:+:${DYLD_LIBRARY_PATH}}" >> "$GITHUB_ENV"
  else
    echo "[INFO] SDK version $version bundles OpenSSL, skipping Homebrew install"
  fi

}

############################################
# install-senzing
# Extracts the downloaded SDK artifact into $HOME/senzing/. Dispatches on
# the file extension:
#   .dmg  — mount via hdiutil, copy senzing/, unmount  (legacy v3)
#   .pkg  — expand via pkgutil, copy Payload/senzing/  (v4+)
# GLOBALS:
#   SENZINGSDK_LOCAL_FILE  (set by download-build)
############################################
install-senzing() {

  ls -tlc /tmp/
  case "$SENZINGSDK_LOCAL_FILE" in
    *.dmg)
      hdiutil attach "$SENZINGSDK_LOCAL_FILE"
      sudo mkdir -p "$HOME"/senzing
      sudo cp -R /Volumes/SenzingSDK/senzing/* "$HOME"/senzing/
      hdiutil detach /Volumes/SenzingSDK
      ;;
    *.pkg)
      local expanded=/tmp/senzingsdk-expanded
      rm -rf "$expanded"
      /usr/sbin/pkgutil --expand-full "$SENZINGSDK_LOCAL_FILE" "$expanded"
      local payload
      payload=$(find "$expanded" -type d -path '*/Payload/senzing' | head -n 1)
      if [ -z "$payload" ]; then
        echo "[ERROR] no senzing payload found inside $SENZINGSDK_LOCAL_FILE"
        echo "[ERROR] pkg may have a layout we don't recognize"
        find "$expanded" -maxdepth 3 -type d | head -n 20
        rm -rf "$expanded"
        exit 1
      fi
      sudo mkdir -p "$HOME"/senzing
      sudo cp -R "$payload"/* "$HOME"/senzing/
      rm -rf "$expanded"
      ;;
    *)
      echo "[ERROR] unsupported build artifact extension: $SENZINGSDK_LOCAL_FILE"
      exit 1
      ;;
  esac

}

############################################
# json-string-field
# Echoes one top-level string value from a flat JSON file. Hand-rolled
# rather than jq so the three runner images need no extra tool.
# ARGUMENTS:
#   $1  file
#   $2  key
############################################
json-string-field() {

  { grep -o "\"$2\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$1" || true; } \
    | head -n 1 \
    | sed 's/.*:[[:space:]]*"\([^"]*\)".*/\1/'

}

############################################
# assert-installed-version
# Fails when the installed build is not the one that was asked for. Every
# install path resolves a version indirectly -- an apt glob, a cask, a scoop
# manifest, an S3 listing -- and a pin that is silently ignored would
# otherwise leave the job GREEN having installed something else.
# GLOBALS:
#   SENZING_INSTALL_VERSION
#   MAJOR_VERSION
# ARGUMENTS:
#   $1  path to szBuildVersion.json
############################################
assert-installed-version() {

  local build_file="$1"
  local installed_version installed_build expected

  installed_version=$(json-string-field "$build_file" "VERSION")
  installed_build=$(json-string-field "$build_file" "BUILD_VERSION")

  if [ -z "$installed_version" ] || [ -z "$installed_build" ]; then
    echo "[ERROR] no VERSION/BUILD_VERSION in $build_file"
    exit 1
  fi

  if [[ "$SENZING_INSTALL_VERSION" =~ -v[0-9]+$ ]]; then
    if [ "${installed_version%%.*}" != "$MAJOR_VERSION" ]; then
      echo "[ERROR] requested major version $MAJOR_VERSION, installed $installed_version"
      exit 1
    fi
    echo "[INFO] installed $installed_version (build $installed_build), major version $MAJOR_VERSION as requested"
    return 0
  fi

  # A pin carries the build number after '-' on linux and '.' elsewhere,
  # and never more than one '-'; BUILD_VERSION always uses '.'.
  expected="${SENZING_INSTALL_VERSION/-/.}"
  if [ "$expected" != "$installed_version" ] && [ "$expected" != "$installed_build" ]; then
    echo "[ERROR] requested $SENZING_INSTALL_VERSION, installed $installed_version (build $installed_build)"
    exit 1
  fi
  echo "[INFO] installed $installed_version (build $installed_build) matches $SENZING_INSTALL_VERSION"

}

############################################
# verify-installation
############################################
verify-installation() {

  echo "[INFO] verify senzing installation"
  if [ ! -f "$HOME"/senzing/er/szBuildVersion.json ]; then
    echo "[ERROR] $HOME/senzing/er/szBuildVersion.json not found."
    exit 1
  else
    echo "[INFO] cat $HOME/senzing/er/szBuildVersion.json"
    cat "$HOME"/senzing/er/szBuildVersion.json
  fi

  assert-installed-version "$HOME"/senzing/er/szBuildVersion.json

}

############################################
# Main
############################################
main() {

  configure-vars

  if [[ "$DARWIN_INSTALLER" == "homebrew" ]]; then
    install-via-homebrew
  else
    download-build
    install-senzing
    install-openssl
  fi

  verify-installation

}

# Only run main when executed directly; allows the script to be sourced
# from tests (e.g. bats) to exercise individual functions.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi

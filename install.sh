#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || pwd)"
if [ -f "${SCRIPT_DIR}/Makefile" ]; then
    PKG_VERSION_DEFAULT="$(sed -n 's/^PKG_VERSION:=//p' "${SCRIPT_DIR}/Makefile" | head -n 1 | tr -d '[:space:]')"
fi
PKG_VERSION_DEFAULT="${PKG_VERSION_DEFAULT:-0.3.2}"
REPO="${REPO:-hxzl666/luci-app-dashboard}"
VERSION="${VERSION:-latest}"
INSTALL_DIR="${INSTALL_DIR:-}"
CORE_BIN="/usr/bin/dashboard-core"
CORE_SERVICE="/etc/init.d/dashboard-core"
CORE_LISTEN="${CORE_LISTEN:-127.0.0.1:19090}"
case "$CORE_LISTEN" in
    *[!A-Za-z0-9.:_-]*|*:*:*|*:|*::*)
        echo "Invalid CORE_LISTEN: $CORE_LISTEN (expected host:port)" >&2
        exit 1
        ;;
esac

if [ "$(id -u)" != "0" ]; then
    echo "This installer must run as root." >&2
    exit 1
fi

if [ -n "${BASE_URL_OVERRIDE:-}" ]; then
    BASE_URL="${BASE_URL_OVERRIDE%/}"
elif [ "$VERSION" = "latest" ]; then
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
    BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

PKG_MGR="opkg"
if ! command -v opkg >/dev/null 2>&1 && command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
fi

compute_sha256() {
    target_file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$target_file" | awk '{print tolower($1)}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$target_file" | awk '{print tolower($NF)}'
    else
        echo "Missing SHA256 verifier: install sha256sum or openssl." >&2
        exit 1
    fi
}

lookup_expected_sha256() {
    asset_name="$1"
    sums_file="$2"
    awk -v asset="$asset_name" '
        NF >= 2 {
            hash = tolower($1)
            name = $2
            sub(/^\*/, "", name)
            sub(/^\.\//, "", name)
            if (name == asset && hash ~ /^[0-9a-f]{64}$/) {
                print hash
                exit
            }
        }
    ' "$sums_file"
}

verify_asset_sha256() {
    asset_name="$1"
    file_path="$2"
    sums_file="${INSTALL_DIR}/SHA256SUMS"

    if [ ! -s "$sums_file" ]; then
        rm -f "$file_path"
        echo "SHA256 verification failed: missing SHA256SUMS manifest." >&2
        exit 1
    fi

    expected_hash="$(lookup_expected_sha256 "$asset_name" "$sums_file")"
    if [ -z "$expected_hash" ]; then
        rm -f "$file_path"
        echo "SHA256 verification failed: ${asset_name} not found in SHA256SUMS." >&2
        exit 1
    fi

    actual_hash="$(compute_sha256 "$file_path")"
    if [ "$actual_hash" != "$expected_hash" ]; then
        rm -f "$file_path"
        echo "SHA256 mismatch for ${asset_name}: expected ${expected_hash}, got ${actual_hash}" >&2
        exit 1
    fi
    echo "SHA256 verified: ${asset_name} (${actual_hash})"
}

download() {
    url="$1"
    dest="$2"
    allow_fail="${3:-0}"
    rm -f "$dest"

    case "$url" in
        file://*)
            src_path="${url#file://}"
            if ! cp -f "$src_path" "$dest" 2>/dev/null; then
                rm -f "$dest"
                [ "$allow_fail" = "1" ] && return 1
                echo "Download failed: $url" >&2
                exit 1
            fi
            ;;
        *)
            if command -v curl >/dev/null 2>&1; then
                if ! curl -fL --connect-timeout 15 --retry 2 -o "$dest" "$url"; then
                    rm -f "$dest"
                    [ "$allow_fail" = "1" ] && return 1
                    echo "Download failed: $url" >&2
                    exit 1
                fi
            elif command -v wget >/dev/null 2>&1; then
                if ! wget -T 30 -O "$dest" "$url"; then
                    rm -f "$dest"
                    [ "$allow_fail" = "1" ] && return 1
                    echo "Download failed: $url" >&2
                    exit 1
                fi
            elif command -v uclient-fetch >/dev/null 2>&1; then
                if ! uclient-fetch -O "$dest" "$url"; then
                    rm -f "$dest"
                    [ "$allow_fail" = "1" ] && return 1
                    echo "Download failed: $url" >&2
                    exit 1
                fi
            else
                echo "Missing downloader: install curl, wget, or uclient-fetch." >&2
                exit 1
            fi
            ;;
    esac

    if [ ! -s "$dest" ]; then
        rm -f "$dest"
        [ "$allow_fail" = "1" ] && return 1
        echo "Download failed or empty file: $url" >&2
        exit 1
    fi
}

download_verified() {
    asset_name="$1"
    dest_path="$2"
    allow_fail="${3:-0}"

    if [ "$allow_fail" = "1" ]; then
        expected_check="$(lookup_expected_sha256 "$asset_name" "${INSTALL_DIR}/SHA256SUMS")"
        if [ -z "$expected_check" ]; then
            return 1
        fi
    fi

    if ! download "${BASE_URL}/${asset_name}" "$dest_path" "$allow_fail"; then
        return 1
    fi
    verify_asset_sha256 "$asset_name" "$dest_path"
}

apk_add_local() {
    if apk add --no-network --allow-untrusted --force-non-repository "$@"; then
        return 0
    fi
    if apk add --allow-untrusted --force-non-repository "$@"; then
        return 0
    fi
    apk add --allow-untrusted "$@"
}

pkg_install() {
    if [ "$PKG_MGR" = "apk" ]; then
        apk_add_local "$@"
    else
        if ! opkg install --force-reinstall "$@"; then
            opkg install "$@"
        fi
    fi
}

install_luci_compat_dependencies() {
    if [ "$PKG_MGR" = "apk" ]; then
        echo "Checking LuCI Lua compatibility dependencies via apk..."
        apk update || true
        apk add luci-lua-runtime luci-compat || {
            echo "Error: failed to install luci-lua-runtime / luci-compat via apk." >&2
            exit 1
        }
        return 0
    fi

    need_update=0
    for dep in luci-lua-runtime luci-compat; do
        if ! opkg status "$dep" 2>/dev/null | grep -q "Status: install ok installed"; then
            need_update=1
        fi
    done

    if [ "$need_update" = "0" ]; then
        echo "Dependencies luci-lua-runtime and luci-compat are already installed."
        return 0
    fi

    echo "Updating opkg package database..."
    opkg update || true

    for dep in luci-lua-runtime luci-compat; do
        if opkg status "$dep" 2>/dev/null | grep -q "Status: install ok installed"; then
            continue
        fi
        echo "Installing dependency: ${dep}..."
        if ! opkg install "$dep"; then
            echo "Error: failed to install required dependency '${dep}'." >&2
            echo "Please run: opkg update && opkg install luci-lua-runtime luci-compat" >&2
            exit 1
        fi
    done
}

detect_arch() {
    if [ -n "${DASHBOARD_CORE_ARCH:-}" ]; then
        printf '%s\n' "$DASHBOARD_CORE_ARCH"
        return
    fi

    if [ "$PKG_MGR" = "opkg" ] && command -v opkg >/dev/null 2>&1; then
        arch="$(opkg print-architecture 2>/dev/null | awk '$2 != "all" { value=$2 } END { print value }')"
        if [ -n "$arch" ]; then
            printf '%s\n' "$arch"
            return
        fi
    elif [ "$PKG_MGR" = "apk" ] && command -v apk >/dev/null 2>&1; then
        arch="$(apk --print-arch 2>/dev/null || true)"
        if [ -n "$arch" ]; then
            printf '%s\n' "$arch"
            return
        fi
    fi

    case "$(uname -m 2>/dev/null || true)" in
        aarch64|arm64) printf '%s\n' "aarch64_cortex-a53" ;;
        armv7l) printf '%s\n' "arm_cortex-a7_neon-vfpv4" ;;
        mips) printf '%s\n' "mips_24kc" ;;
        mipsel) printf '%s\n' "mipsel_24kc" ;;
        x86_64) printf '%s\n' "x86_64" ;;
        *)
            echo "Cannot detect backend architecture. Set DASHBOARD_CORE_ARCH and retry." >&2
            exit 1
            ;;
    esac
}

detect_arch_candidates() {
    primary_arch="$(detect_arch)"
    candidates=""

    append_candidate() {
        candidate="$1"
        [ -n "$candidate" ] || return
        case " $candidates " in
            *" $candidate "*) ;;
            *) candidates="${candidates}${candidates:+ }${candidate}" ;;
        esac
    }

    append_candidate "$primary_arch"

    case "$primary_arch" in
        aarch64*|arm64|armv8)
            append_candidate "aarch64_generic"
            append_candidate "aarch64_cortex-a53"
            append_candidate "aarch64"
            append_candidate "armv8"
            ;;
        arm_cortex-a7*|arm_cortex-a8*|arm_cortex-a9*|arm_cortex-a15*|armv7*|armhf)
            append_candidate "arm_cortex-a7_neon-vfpv4"
            append_candidate "arm_cortex-a9_vfpv3-d16"
            append_candidate "armv7"
            ;;
        x86_64|amd64)
            append_candidate "x86_64"
            append_candidate "x86"
            ;;
        i386*|i686*|x86)
            append_candidate "x86"
            append_candidate "i386_pentium4"
            ;;
    esac

    printf '%s\n' "$candidates" | tr ' ' '\n'
}

write_service_file() {
    target_service="$1"
    mkdir -p "$(dirname "$target_service")"
    cat > "$target_service" <<EOF
#!/bin/sh /etc/rc.common

START=90
STOP=10
USE_PROCD=1

start_service() {
	procd_open_instance
	procd_set_param command $CORE_BIN --listen $CORE_LISTEN
	procd_set_param respawn 3600 5 5
	procd_set_param limits core="0 0" nofile="1024 1024"
	procd_set_param nice 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
EOF
    chmod 755 "$target_service"
}

write_service() {
    write_service_file "$CORE_SERVICE"
}

install_apk_with_repacked_core() {
    raw_core_path="$1"
    app_pkg_path="$2"
    i18n_pkg_path="$3"

    host_apk_arch="$(apk --print-arch 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -z "$host_apk_arch" ]; then
        host_apk_arch="$ARCH"
    fi
    if [ -z "$host_apk_arch" ]; then
        echo "Error: cannot determine target apk architecture ('apk --print-arch' returned empty)." >&2
        echo "Aborted before writing ${CORE_BIN} or ${CORE_SERVICE} (no partial installation)." >&2
        exit 1
    fi

    stage_root="${INSTALL_DIR}/apk-core-stage"
    local_core_apk="${INSTALL_DIR}/dashboard-core-local-${host_apk_arch}.apk"
    rm -rf "$stage_root" "$local_core_apk"
    mkdir -p "$(dirname "${stage_root}${CORE_BIN}")" "$(dirname "${stage_root}${CORE_SERVICE}")"

    cp -f "$raw_core_path" "${stage_root}${CORE_BIN}"
    chmod 755 "${stage_root}${CORE_BIN}"
    write_service_file "${stage_root}${CORE_SERVICE}"

    echo "Repacking verified ${CORE_ASSET} into local dashboard-core apk (arch: ${host_apk_arch})..."
    if ! apk mkpkg \
        --info "name:dashboard-core" \
        --info "version:${PKG_VERSION_DEFAULT}-r1" \
        --info "arch:${host_apk_arch}" \
        --info "description:Local telemetry collector for luci-app-dashboard (repacked from ${CORE_ASSET})" \
        --files "$stage_root" \
        --output "$local_core_apk" 2>/dev/null || [ ! -s "$local_core_apk" ]; then
        echo "Error: failed to build local dashboard-core apk via 'apk mkpkg' for '${host_apk_arch}'." >&2
        echo "${APP_ASSET} declares hard dependency 'dashboard-core'; installation aborted cleanly without modifying ${CORE_BIN} or ${CORE_SERVICE} (no partial installation)." >&2
        echo "Hint: set DASHBOARD_CORE_ARCH to a matching release apk architecture or build with your target OpenWrt 25.x SDK." >&2
        exit 1
    fi

    echo "Installing local repacked dashboard-core + LuCI apk bundle atomically..."
    if ! apk_add_local "$local_core_apk" "$app_pkg_path" "$i18n_pkg_path"; then
        echo "Error: apk failed to install repacked dashboard-core and ${APP_ASSET}." >&2
        echo "Aborted cleanly without half-installed binary or init service." >&2
        exit 1
    fi

    if [ ! -x "$CORE_BIN" ]; then
        echo "Error: apk completed without installing ${CORE_BIN}; check apk world/dependency constraints." >&2
        exit 1
    fi
}

cleanup_legacy_kmod() {
    [ "$PKG_MGR" = "opkg" ] || return 0
    legacy_pkg="kmod-dashboard-monitor"
    info_dir="/usr/lib/opkg/info"
    postinst="${info_dir}/${legacy_pkg}.postinst"

    if opkg status "$legacy_pkg" >/dev/null 2>&1 || [ -e "$postinst" ]; then
        echo "Detected legacy package: ${legacy_pkg}, attempting cleanup."
        [ -e "$postinst" ] && chmod 755 "$postinst" 2>/dev/null || true
        opkg configure "$legacy_pkg" >/dev/null 2>&1 || true
        opkg remove "$legacy_pkg" >/dev/null 2>&1 || true
    fi
}

ARCH=""
CORE_ASSET=""
CORE_MODE=""

echo "Using release: ${VERSION} (default schema ${PKG_VERSION_DEFAULT}, pkg manager: ${PKG_MGR})"

if [ -z "$INSTALL_DIR" ]; then
    INSTALL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/luci-app-dashboard-install.XXXXXXXXXX") || {
        echo "Failed to create temporary directory" >&2
        exit 1
    }
    trap 'rm -rf "$INSTALL_DIR"' EXIT
else
    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
fi

echo "Downloading SHA256SUMS manifest..."
download "${BASE_URL}/SHA256SUMS" "${INSTALL_DIR}/SHA256SUMS"
if ! awk 'NF >= 2 && tolower($1) ~ /^[0-9a-f]{64}$/ { ok=1 } END { exit(ok ? 0 : 1) }' "${INSTALL_DIR}/SHA256SUMS"; then
    echo "Invalid SHA256SUMS format downloaded from ${BASE_URL}/SHA256SUMS" >&2
    exit 1
fi

if [ "$PKG_MGR" = "apk" ]; then
    APP_ASSET="luci-app-dashboard-25.12.apk"
    I18N_ASSET="luci-i18n-dashboard-zh-cn-25.12.apk"
    PKG_EXT="apk"
    PKG_SUFFIX="-25.12"
else
    APP_ASSET="luci-app-dashboard.ipk"
    I18N_ASSET="luci-i18n-dashboard-zh-cn.ipk"
    PKG_EXT="ipk"
    PKG_SUFFIX=""
fi

download_verified "$APP_ASSET" "${INSTALL_DIR}/${APP_ASSET}"
download_verified "$I18N_ASSET" "${INSTALL_DIR}/${I18N_ASSET}"

cleanup_legacy_kmod
install_luci_compat_dependencies

CANDIDATE_ARCHES="$(detect_arch_candidates)"
echo "Backend architecture candidates: $(printf '%s' "$CANDIDATE_ARCHES" | tr '\n' ' ')"

for candidate in $CANDIDATE_ARCHES; do
    candidate_pkg_asset="dashboard-core-${candidate}${PKG_SUFFIX}.${PKG_EXT}"
    candidate_pkg_file="${INSTALL_DIR}/${candidate_pkg_asset}"
    if download_verified "$candidate_pkg_asset" "$candidate_pkg_file" 1; then
        echo "Using backend package asset: ${candidate_pkg_asset}"
        if pkg_install "$candidate_pkg_file"; then
            ARCH="$candidate"
            CORE_MODE="pkg"
            break
        fi
        echo "Backend package ${candidate_pkg_asset} is not compatible, trying next candidate." >&2
    fi
done

for candidate in $CANDIDATE_ARCHES; do
    [ "$CORE_MODE" = "pkg" ] && break
    candidate_asset="dashboard-core-${candidate}${PKG_SUFFIX}"
    if download_verified "$candidate_asset" "${INSTALL_DIR}/${candidate_asset}" 1; then
        ARCH="$candidate"
        CORE_ASSET="$candidate_asset"
        CORE_MODE="binary"
        break
    fi
done

if [ "$CORE_MODE" = "binary" ]; then
    echo "Using backend architecture (binary fallback): ${ARCH}"
    if [ "$PKG_MGR" = "apk" ]; then
        install_apk_with_repacked_core \
            "${INSTALL_DIR}/${CORE_ASSET}" \
            "${INSTALL_DIR}/${APP_ASSET}" \
            "${INSTALL_DIR}/${I18N_ASSET}"
    else
        echo "Installing packages with --force-depends (binary-mode backend)..."
        if ! opkg install --force-reinstall --force-depends "${INSTALL_DIR}/${APP_ASSET}" "${INSTALL_DIR}/${I18N_ASSET}"; then
            if ! opkg install --force-depends "${INSTALL_DIR}/${APP_ASSET}" "${INSTALL_DIR}/${I18N_ASSET}"; then
                echo "Error: opkg failed to install ${APP_ASSET}. Aborted before writing ${CORE_BIN} (no partial installation)." >&2
                exit 1
            fi
        fi
        cp -f "${INSTALL_DIR}/${CORE_ASSET}" "$CORE_BIN"
        chmod 755 "$CORE_BIN"
    fi
elif [ "$CORE_MODE" = "pkg" ]; then
    pkg_install "${INSTALL_DIR}/${APP_ASSET}" "${INSTALL_DIR}/${I18N_ASSET}"
    chmod 755 "$CORE_BIN" 2>/dev/null || true
else
    echo "No compatible dashboard-core asset found for candidates: ${CANDIDATE_ARCHES}" >&2
    echo "Set DASHBOARD_CORE_ARCH explicitly, then rerun installer." >&2
    exit 1
fi

write_service
"$CORE_SERVICE" enable
"$CORE_SERVICE" restart

# Verify backend actually answers; a dead core must fail loudly, not silently.
core_ok=0
for _try in 1 2 3 4 5; do
    _body=""
    if command -v uclient-fetch >/dev/null 2>&1; then
        _body="$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY uclient-fetch -q -T 2 -O - "http://${CORE_LISTEN}/databus" 2>/dev/null || true)"
    fi
    if [ -z "$_body" ] && command -v wget >/dev/null 2>&1; then
        _body="$(wget -Y off -q -T 2 -O - "http://${CORE_LISTEN}/databus" 2>/dev/null || true)"
    fi
    if [ -z "$_body" ] && command -v curl >/dev/null 2>&1; then
        _body="$(curl -s --noproxy '*' -m 2 "http://${CORE_LISTEN}/databus" 2>/dev/null || true)"
    fi
    case "$_body" in
        *'"code":0'*|*'"code": 0'*) core_ok=1; break ;;
    esac
    sleep 1
done
if [ "$core_ok" != "1" ]; then
    echo "Error: dashboard-core installed but not answering on ${CORE_LISTEN}." >&2
    echo "Check: $CORE_SERVICE status; logread | grep dashboard-core" >&2
    exit 1
fi
echo "dashboard-core verified answering on ${CORE_LISTEN}."

if command -v /etc/init.d/rpcd >/dev/null 2>&1 || [ -x /etc/init.d/rpcd ]; then
    /etc/init.d/rpcd reload 2>/dev/null || true
fi

rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true

echo "luci-app-dashboard installed."
echo "dashboard-core is listening on ${CORE_LISTEN}."

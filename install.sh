#!/bin/sh
# shellcheck shell=dash

REPO_OWNER="m-bezrukoff"
REPO_NAME="AnticheburNET"
INSTALL_MODE="full"
INSTALL_MODE_EXPLICIT=0
FULL_COMPONENT_FILES=""
FULL_REMOVE_PACKAGES=""
FULL_BACKUP_DIR=""
FULL_REPLACEMENT_STARTED=0
FULL_INSTALL_COMPLETE=0

REQUIRED_SPACE_KB=15360
CONNECT_TIMEOUT_SECONDS=15
METADATA_TIMEOUT_SECONDS=60
DOWNLOAD_TIMEOUT_SECONDS=600

PKG_IS_APK=0
FETCHER=""
TMP_DIR=""
ANTICHEBURNET_WAS_ENABLED=0
ANTICHEBURNET_WAS_RUNNING=0
ANTICHEBURNET_LEGACY_DETECTED=0
ANTICHEBURNET_I18N_REQUESTED=0
INSTALLER_LANG="en"
SING_BOX_INSTALL_VARIANT=""

ANTICHEBURNET_RELEASE_JSON=""
ANTICHEBURNET_RELEASE_TAG=""
ANTICHEBURNET_BACKEND_URL=""
ANTICHEBURNET_BACKEND_NAME=""
ANTICHEBURNET_BACKEND_FILE=""
ANTICHEBURNET_APP_URL=""
ANTICHEBURNET_APP_NAME=""
ANTICHEBURNET_APP_FILE=""
ANTICHEBURNET_I18N_URL=""
ANTICHEBURNET_I18N_NAME=""
ANTICHEBURNET_I18N_FILE=""
ANTICHEBURNET_PACKAGE_VERSION=""
LEGACY_BRAND="$(printf '\160\157\144\153\157\160')"
LEGACY_BACKEND_PACKAGE="${LEGACY_BRAND}-plus"
LEGACY_CONFIG_PACKAGE_ALT="${LEGACY_BRAND}_plus"
LEGACY_CONFIG_BACKUP=""

command -v apk >/dev/null 2>&1 && PKG_IS_APK=1

msg() {
    printf '\033[32;1m%s\033[0m\n' "$1"
}

warn() {
    printf '\033[33;1m%s\033[0m\n' "$1"
}

fail() {
    printf '\033[31;1m%s\033[0m\n' "$1" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [--install | --generic | --uninstall]

Without arguments, asks whether to install or uninstall AnticheburNET.
--install installs the complete AnticheburNET suite from one GitHub release:
  anticheburnet, LuCI, Russian translation, sing-box extended and AmneziaWG.
  Local Xray is optional; previously installed Xray is removed after backup.
Requires OpenWrt 25.12, mediatek/filogic or mediatek/mt7622, aarch64_cortex-a53 and apk.
Downloads and verifies SHA256SUMS before replacing installed packages.
Explicit mode options skip the install/uninstall question.
Installation asks for the interface language: 1) English (default), 2) Russian.
Empty input or EOF selects English. The selection is saved as the LuCI language.
Configure your connections in LuCI after installation.

--generic retains the older, interactive installation for other OpenWrt targets.
--uninstall removes the AnticheburNET suite on OpenWrt with apk, without package downloads.
  Backs up settings, restores DNS and keeps engines used by other applications.

Installs or updates AnticheburNET packages:
  - anticheburnet
  - luci-app-anticheburnet
  - luci-i18n-anticheburnet-ru when Russian is selected or its package needs updating

Can also install or switch sing-box variant:
  - stable sing-box from OpenWrt feeds
  - sing-box-extended from GitHub OpenWrt packages (for xHTTP support)
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --install|--generic|--uninstall)
                case "$1" in
                    --install) requested_mode="full" ;;
                    --generic) requested_mode="generic" ;;
                    --uninstall) requested_mode="uninstall" ;;
                esac
                if [ "$INSTALL_MODE_EXPLICIT" -eq 1 ] && [ "$INSTALL_MODE" != "$requested_mode" ]; then
                    fail "--install, --generic and --uninstall cannot be combined"
                fi
                INSTALL_MODE="$requested_mode"
                INSTALL_MODE_EXPLICIT=1
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "Unknown installer option: $1"
                ;;
        esac
        shift
    done
}

select_install_mode() {
    [ "$INSTALL_MODE_EXPLICIT" -eq 0 ] || return 0

    printf '\nAnticheburNET: install or uninstall?\n'
    printf '  1) install\n  2) uninstall\n'
    while :; do
        printf 'Select [1/2]: '
        read -r mode_answer || fail "No action selected. Use --install or --uninstall for non-interactive execution."
        case "$mode_answer" in
            1|install) INSTALL_MODE="full"; return 0 ;;
            2|uninstall) INSTALL_MODE="uninstall"; return 0 ;;
            *) warn "Enter 1 (install) or 2 (uninstall)." ;;
        esac
    done
}

select_install_language() {
    printf '\nSelect interface language / Выберите язык интерфейса:\n'
    printf '  1) English (default)\n  2) Русский\n'
    while :; do
        printf 'Select / Выберите [1]: '
        read -r language_answer || language_answer=""
        case "$language_answer" in
            1|"") INSTALLER_LANG="en"; return 0 ;;
            2) INSTALLER_LANG="ru"; return 0 ;;
            *) warn "Enter 1 or 2 / Введите 1 или 2." ;;
        esac
    done
}

cleanup() {
    if [ "$FULL_REPLACEMENT_STARTED" -eq 1 ] && [ "$FULL_INSTALL_COMPLETE" -ne 1 ]; then
        if [ "$INSTALL_MODE" = "uninstall" ]; then
            warn "Uninstallation interrupted. Configuration backup: $FULL_BACKUP_DIR"
            warn "Temporary files retained for recovery: $TMP_DIR"
        else
            warn "Installation interrupted. Configuration backup: $FULL_BACKUP_DIR"
            warn "Verified packages retained for recovery: $TMP_DIR"
        fi
        return 0
    fi
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    return 0
}

read_openwrt_release_value() {
    key="$1"

    [ -f /etc/openwrt_release ] || return 0
    sed -n "s/^${key}='\(.*\)'/\1/p" /etc/openwrt_release 2>/dev/null | head -n 1
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

init_tmp_dir() {
    TMP_DIR="$(mktemp -d /tmp/anticheburnet.XXXXXX 2>/dev/null || true)"

    if [ -z "$TMP_DIR" ]; then
        TMP_DIR="/tmp/anticheburnet.$$"
        mkdir -p "$TMP_DIR" || fail "Failed to create temporary directory: $TMP_DIR"
    fi
}

detect_fetcher() {
    if command_exists wget; then
        FETCHER="wget"
        return 0
    fi

    if command_exists curl; then
        FETCHER="curl"
        return 0
    fi

    fail "wget or curl is required to download AnticheburNET"
}

run_with_deadline() {
    anticheburnet_deadline_seconds="$1"
    shift

    anticheburnet_deadline_helper="${ANTICHEBURNET_DEADLINE_HELPER_PATH:-}"
    if [ -z "$anticheburnet_deadline_helper" ]; then
        anticheburnet_deadline_helper="$(install_deadline_helper_path)" || return 1
    fi

    anticheburnet_deadline_result="$TMP_DIR/deadline-result.$$"
    "$anticheburnet_deadline_helper" run "$anticheburnet_deadline_seconds" "$anticheburnet_deadline_result" "$@"
    anticheburnet_deadline_status=$?
    rm -f "$anticheburnet_deadline_result.output" "$anticheburnet_deadline_result.error" \
        "$anticheburnet_deadline_result.status" "$anticheburnet_deadline_result.timeout"
    return "$anticheburnet_deadline_status"
}

install_deadline_helper_path() {
    deadline_helper_path="$TMP_DIR/install-deadline.sh"

    if [ ! -s "$deadline_helper_path" ]; then
        cat > "$deadline_helper_path" <<'EOF'
#!/bin/sh

process_starttime() {
    local pid="$1"
    local stat rest

    [ -r "/proc/$pid/stat" ] || return 1
    IFS= read -r stat < "/proc/$pid/stat" || return 1
    rest="${stat##*) }"
    set -- $rest
    [ "$#" -ge 20 ] || return 1
    shift 19
    printf '%s\n' "$1"
}

child_pids() {
    local parent="$1"
    local status key value pid ppid

    for status in /proc/[0-9]*/status; do
        [ -r "$status" ] || continue
        pid=""
        ppid=""
        while IFS=: read -r key value; do
            case "$key" in
                Pid)
                    set -- $value
                    pid="${1:-}"
                    ;;
                PPid)
                    set -- $value
                    ppid="${1:-}"
                    ;;
            esac
        done < "$status"
        [ "$ppid" = "$parent" ] && [ -n "$pid" ] && printf '%s\n' "$pid"
    done
}

kill_descendants() {
    local parent="$1"
    local signal="$2"
    local child

    for child in $(child_pids "$parent"); do
        kill_descendants "$child" "$signal"
        kill "-$signal" "$child" 2>/dev/null || true
    done
}

kill_process_tree() {
    local root="$1"
    local expected_starttime="$2"
    local current_starttime

    current_starttime="$(process_starttime "$root" 2>/dev/null || true)"
    [ -n "$current_starttime" ] && [ "$current_starttime" = "$expected_starttime" ] || return 0

    kill -STOP "$root" 2>/dev/null || return 0
    kill_descendants "$root" TERM
    sleep 1
    kill_descendants "$root" KILL
    kill -KILL "$root" 2>/dev/null || true
}

run_command() {
    local seconds="$1"
    local result="$2"
    local command_pid command_starttime watchdog_pid status
    shift 2

    rm -f "$result.output" "$result.error" "$result.status" "$result.timeout"
    umask 077
    "$@" >"$result.output" 2>"$result.error" &
    command_pid=$!
    command_starttime="$(process_starttime "$command_pid" 2>/dev/null || true)"

    (
        local sleep_pid current_starttime
        trap 'kill "$sleep_pid" 2>/dev/null || true; wait "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
        sleep "$seconds" &
        sleep_pid=$!
        wait "$sleep_pid" || exit 0
        current_starttime="$(process_starttime "$command_pid" 2>/dev/null || true)"
        [ -n "$command_starttime" ] && [ "$current_starttime" = "$command_starttime" ] || exit 0
        : > "$result.timeout"
        kill_process_tree "$command_pid" "$command_starttime"
    ) >/dev/null 2>&1 &
    watchdog_pid=$!

    wait "$command_pid"
    status=$?
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    [ ! -e "$result.timeout" ] || status=124
    printf '%s\n' "$status" > "$result.status"
    cat "$result.output"
    cat "$result.error" >&2
    return "$status"
}

case "${1:-}" in
    run)
        shift
        run_command "$@"
        ;;
    kill-tree)
        shift
        kill_process_tree "$1" "$2"
        ;;
    *)
        exit 2
        ;;
esac
EOF
        chmod 0700 "$deadline_helper_path" || return 1
    fi

    printf '%s\n' "$deadline_helper_path"
}

http_get() {
    case "$FETCHER" in
        wget)
            run_with_deadline "$METADATA_TIMEOUT_SECONDS" wget -T "$CONNECT_TIMEOUT_SECONDS" -qO- "$1"
            ;;
        curl)
            curl --connect-timeout "$CONNECT_TIMEOUT_SECONDS" --max-time "$METADATA_TIMEOUT_SECONDS" -fsSL "$1"
            ;;
        *)
            return 1
            ;;
    esac
}

install_json_helper_path() {
    helper_path="$TMP_DIR/install-json.uc"

    if [ ! -s "$helper_path" ]; then
        cat > "$helper_path" <<'EOF'
#!/usr/bin/env ucode

let fs = require("fs");

function as_string(value) {
    return value == null ? "" : "" + value;
}

function read_stdin() {
    let input = fs.open("/dev/stdin", "r");
    if (!input)
        return "";
    let data = input.read("all");
    input.close();
    return data == null ? "" : data;
}

function read_stdin_json() {
    try {
        return json(read_stdin());
    }
    catch (e) {
        return null;
    }
}

function starts_with(value, prefix) {
    value = as_string(value);
    prefix = as_string(prefix);
    return substr(value, 0, length(prefix)) == prefix;
}

function ends_with(value, suffix) {
    value = as_string(value);
    suffix = as_string(suffix);
    return length(value) >= length(suffix) && substr(value, length(value) - length(suffix)) == suffix;
}

let uci_cursor_state = false;

function words(value) {
    value = trim(as_string(value));
    return value == "" ? [] : split(value, /[ \t\r\n]+/);
}

function truthy(value) {
    value = lc(as_string(value));
    return value == "1" || value == "true" || value == "yes" || value == "on";
}

function path_parts(path) {
    path = as_string(path);
    let first = index(path, ".");
    if (first < 0)
        return null;

    let package_name = substr(path, 0, first);
    let rest = substr(path, first + 1);
    let second = index(rest, ".");
    if (second < 0)
        return { package: package_name, section: rest, option: "" };

    return {
        package: package_name,
        section: substr(rest, 0, second),
        option: substr(rest, second + 1)
    };
}

function uci_cursor() {
    if (uci_cursor_state !== false)
        return uci_cursor_state;

    try {
        uci_cursor_state = require("uci").cursor();
    }
    catch (e) {
        uci_cursor_state = null;
    }

    return uci_cursor_state;
}

function uci_available() {
    return uci_cursor() != null;
}

function uci_load(package_name) {
    let c = uci_cursor();
    if (c == null)
        return false;

    try {
        c.load(as_string(package_name));
        return true;
    }
    catch (e) {
        return false;
    }
}

function uci_value_to_string(value) {
    if (value == null)
        return "";
    if (type(value) == "array")
        return join(" ", value);
    return as_string(value);
}

function uci_value_to_list(value) {
    if (value == null)
        return [];
    if (type(value) == "array")
        return value;
    return words(value);
}

function uci_get(path) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null || parts.option == "")
        return "";
    if (!uci_load(parts.package))
        return "";

    return uci_value_to_string(c.get(parts.package, parts.section, parts.option));
}

function uci_exists(path) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null)
        return false;
    if (!uci_load(parts.package))
        return false;

    if (parts.option == "")
        return c.get_all(parts.package, parts.section) != null;
    return c.get(parts.package, parts.section, parts.option) != null;
}

function uci_delete(path) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null)
        return false;

    try {
        if (parts.option == "")
            c.delete(parts.package, parts.section);
        else
            c.delete(parts.package, parts.section, parts.option);
        return true;
    }
    catch (e) {
        return false;
    }
}

function uci_set(path, value) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null || parts.option == "")
        return false;

    try {
        c.set(parts.package, parts.section, parts.option, type(value) == "array" ? value : as_string(value));
        return true;
    }
    catch (e) {
        return false;
    }
}

function uci_add_list(path, value) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null || parts.option == "")
        return false;

    try {
        let values = uci_value_to_list(c.get(parts.package, parts.section, parts.option));
        push(values, as_string(value));
        c.set(parts.package, parts.section, parts.option, values);
        return true;
    }
    catch (e) {
        return false;
    }
}

function uci_del_list(path, value) {
    let parts = path_parts(path);
    let c = uci_cursor();
    if (c == null || parts == null || parts.option == "")
        return false;

    let values = [];
    let removed = false;
    for (let item in uci_value_to_list(c.get(parts.package, parts.section, parts.option))) {
        if (item == value) {
            removed = true;
            continue;
        }
        push(values, item);
    }

    if (!removed)
        return false;

    try {
        if (length(values) == 0)
            c.delete(parts.package, parts.section, parts.option);
        else
            c.set(parts.package, parts.section, parts.option, values);
        return true;
    }
    catch (e) {
        return false;
    }
}

function uci_commit(package_name) {
    let c = uci_cursor();
    if (c == null)
        return false;

    try {
        return c.commit(package_name) != false;
    }
    catch (e) {
        return false;
    }
}

function run(command) {
    return system(command) == 0;
}

function shell_quote(value) {
    return "'" + replace(as_string(value), /'/g, "'\\''") + "'";
}

function command_from_args(args) {
    let parts = [];
    for (let arg in args)
        push(parts, shell_quote(arg));
    return join(" ", parts);
}

function normalize_status(status) {
    status = int(status);
    return status > 255 ? int(status / 256) : status;
}

function run_args(args) {
    return normalize_status(system(command_from_args(args) + " >/dev/null 2>&1")) == 0;
}

function command_output(args) {
    let pipe = fs.popen(command_from_args(args) + " 2>/dev/null", "r");
    if (!pipe)
        return "";

    let data = pipe.read("all");
    pipe.close();
    return data == null ? "" : data;
}

function read_text_file(path) {
    let handle = fs.open(as_string(path), "r");
    if (!handle)
        return "";

    let data = handle.read("all");
    handle.close();
    return data == null ? "" : data;
}

function unlink_file(path) {
    try {
        fs.unlink(as_string(path));
    }
    catch (e) {
    }
}

function env(name, fallback) {
    let value = getenv(name);
    if (value == null || value == "")
        return as_string(fallback);
    return as_string(value);
}

const INSTALLER_ANTICHEBURNET_INIT = env("ANTICHEBURNET_INSTALLER_INIT", "/etc/init.d/anticheburnet");
const INSTALLER_ANTICHEBURNET_BIN = env("ANTICHEBURNET_INSTALLER_BIN", "/usr/bin/anticheburnet");
const INSTALLER_ANTICHEBURNET_LIB = env("ANTICHEBURNET_INSTALLER_LIB", "/usr/lib/anticheburnet");
const INSTALLER_ANTICHEBURNET_PERSISTENT_DIR = env("ANTICHEBURNET_INSTALLER_PERSISTENT_DIR", "/etc/anticheburnet");
const INSTALLER_ANTICHEBURNET_UCI_DEFAULTS = env("ANTICHEBURNET_INSTALLER_UCI_DEFAULTS", "/etc/uci-defaults/50_luci-anticheburnet");
const INSTALLER_ANTICHEBURNET_LUCI_VIEW = env("ANTICHEBURNET_INSTALLER_LUCI_VIEW", "/www/luci-static/resources/view/anticheburnet");
const INSTALLER_MENU_JSON = env("ANTICHEBURNET_INSTALLER_MENU_JSON", "/usr/share/luci/menu.d/luci-app-anticheburnet.json");
const INSTALLER_ACL_JSON = env("ANTICHEBURNET_INSTALLER_ACL_JSON", "/usr/share/rpcd/acl.d/luci-app-anticheburnet.json");
const INSTALLER_RU_LMO = env("ANTICHEBURNET_INSTALLER_RU_LMO", "/usr/lib/lua/luci/i18n/anticheburnet.ru.lmo");
const INSTALLER_EN_LMO = env("ANTICHEBURNET_INSTALLER_EN_LMO", "/usr/lib/lua/luci/i18n/anticheburnet.en.lmo");
const INSTALLER_RU_LUA = env("ANTICHEBURNET_INSTALLER_RU_LUA", "/usr/lib/lua/luci/i18n/anticheburnet.ru.lua");
const INSTALLER_EN_LUA = env("ANTICHEBURNET_INSTALLER_EN_LUA", "/usr/lib/lua/luci/i18n/anticheburnet.en.lua");
const INSTALLER_RPCD_INIT = env("ANTICHEBURNET_INSTALLER_RPCD_INIT", "/etc/init.d/rpcd");
const LEGACY_BRAND = env("ANTICHEBURNET_INSTALLER_LEGACY_BRAND", "");
const LEGACY_BACKEND_PACKAGE = env("ANTICHEBURNET_INSTALLER_LEGACY_BACKEND", LEGACY_BRAND + "-plus");
const LEGACY_CONFIG_PACKAGE_ALT = env("ANTICHEBURNET_INSTALLER_LEGACY_CONFIG_ALT", LEGACY_BRAND + "_plus");
const INSTALLER_LEGACY_INIT = env("ANTICHEBURNET_INSTALLER_LEGACY_INIT", "/etc/init.d/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_BASE_INIT = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_INIT", "/etc/init.d/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_BIN = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_BIN", "/usr/bin/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_LIB = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_LIB", "/usr/lib/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_UCI_DEFAULTS = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_UCI_DEFAULTS", "/etc/uci-defaults/50_luci-" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_LUCI_VIEW = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_LUCI_VIEW", "/www/luci-static/resources/view/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_MENU_JSON = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_MENU_JSON", "/usr/share/luci/menu.d/luci-app-" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_ACL_JSON = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_ACL_JSON", "/usr/share/rpcd/acl.d/luci-app-" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_I18N = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_I18N", "/usr/lib/lua/luci/i18n/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_CONFIG = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_CONFIG", "/etc/config/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_PERSISTENT_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_PERSISTENT_DIR", "/etc/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_RUNTIME_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_RUNTIME_DIR", "/var/run/" + LEGACY_BRAND);
const INSTALLER_LEGACY_BASE_TMP_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_BASE_TMP_DIR", "/tmp/" + LEGACY_BRAND);
const INSTALLER_LEGACY_TMP_PACKAGE_GLOB = env("ANTICHEBURNET_INSTALLER_LEGACY_TMP_PACKAGE_GLOB", "/tmp/*" + LEGACY_BRAND + "*");
const INSTALLER_LEGACY_SCAN_ROOTS = env("ANTICHEBURNET_INSTALLER_LEGACY_SCAN_ROOTS", "/tmp /var/run /etc /usr/lib /usr/share/luci /usr/share/rpcd /www/luci-static/resources/view");
const INSTALLER_LEGACY_BIN = env("ANTICHEBURNET_INSTALLER_LEGACY_BIN", "/usr/bin/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_LIB = env("ANTICHEBURNET_INSTALLER_LEGACY_LIB", "/usr/lib/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_UCI_DEFAULTS = env("ANTICHEBURNET_INSTALLER_LEGACY_UCI_DEFAULTS", "/etc/uci-defaults/50_luci-" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_LUCI_VIEW = env("ANTICHEBURNET_INSTALLER_LEGACY_LUCI_VIEW", "/www/luci-static/resources/view/" + LEGACY_CONFIG_PACKAGE_ALT);
const INSTALLER_LEGACY_MENU_JSON = env("ANTICHEBURNET_INSTALLER_LEGACY_MENU_JSON", "/usr/share/luci/menu.d/luci-app-" + LEGACY_BACKEND_PACKAGE + ".json");
const INSTALLER_LEGACY_ACL_JSON = env("ANTICHEBURNET_INSTALLER_LEGACY_ACL_JSON", "/usr/share/rpcd/acl.d/luci-app-" + LEGACY_BACKEND_PACKAGE + ".json");
const INSTALLER_LEGACY_CONFIG = env("ANTICHEBURNET_INSTALLER_LEGACY_CONFIG", "/etc/config/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_CONFIG_ALT = env("ANTICHEBURNET_INSTALLER_LEGACY_CONFIG_FILE_ALT", "/etc/config/" + LEGACY_CONFIG_PACKAGE_ALT);
const INSTALLER_LEGACY_PERSISTENT_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_PERSISTENT_DIR", "/etc/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_RUNTIME_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_RUNTIME_DIR", "/var/run/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_TMP_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_TMP_DIR", "/tmp/" + LEGACY_BACKEND_PACKAGE);
const INSTALLER_LEGACY_TMP_ALT_DIR = env("ANTICHEBURNET_INSTALLER_LEGACY_TMP_ALT_DIR", "/tmp/" + LEGACY_CONFIG_PACKAGE_ALT);
const INSTALLER_DEADLINE_HELPER = env("ANTICHEBURNET_INSTALLER_DEADLINE_HELPER", "");
const INSTALLER_COMMAND_RESULT = env("ANTICHEBURNET_INSTALLER_COMMAND_RESULT", "/tmp/anticheburnet-installer-command");
const INSTALLER_RC_DIR = env("ANTICHEBURNET_INSTALLER_RC_DIR", "/etc/rc.d");
const INSTALLER_START_RETRY_FILE = env("ANTICHEBURNET_INSTALLER_START_RETRY_FILE", "/var/run/anticheburnet/start.retry");
const INSTALLER_START_RETRY_PID_FILE = env("ANTICHEBURNET_INSTALLER_START_RETRY_PID_FILE", "/var/run/anticheburnet/start-retry.pid");
const INSTALLER_ORPHAN_PPID = env("ANTICHEBURNET_INSTALLER_ORPHAN_PPID", "1");
const INSTALLER_SERVICE_PROBE_TIMEOUT = int(env("ANTICHEBURNET_INSTALLER_SERVICE_PROBE_TIMEOUT", "6")) || 6;
const INSTALLER_SERVICE_ACTION_TIMEOUT = int(env("ANTICHEBURNET_INSTALLER_SERVICE_ACTION_TIMEOUT", "60")) || 60;

let installer_command_sequence = 0;

function installer_command_result(args, timeout_seconds) {
    installer_command_sequence++;
    let result = INSTALLER_COMMAND_RESULT + "." + installer_command_sequence;
    let helper_args = [
        INSTALLER_DEADLINE_HELPER,
        "run",
        as_string(timeout_seconds),
        result
    ];
    for (let arg in args)
        push(helper_args, arg);

    let shell_status = normalize_status(system(command_from_args(helper_args) + " >/dev/null 2>&1"));
    let status_text = trim(read_text_file(result + ".status"));
    let complete = match(status_text, /^[0-9]+$/) != null;
    let status = complete ? int(status_text) : shell_status;
    let output = read_text_file(result + ".output");
    for (let suffix in [ ".output", ".error", ".status", ".timeout" ])
        unlink_file(result + suffix);

    return {
        status,
        output,
        complete,
        timed_out: status == 124
    };
}

let dns_owner_config = "anticheburnet";
let dns_owner_section = "anticheburnet";
let dns_owner_option_prefix = "anticheburnet_";

function path_exists(path) {
    return fs.stat(as_string(path)) != null;
}

function path_executable(path) {
    return run_args([ "test", "-x", path ]);
}

function remove_path(path) {
    if (as_string(path) == "" || !path_exists(path))
        return true;
    return run_args([ "rm", "-rf", path ]);
}

function remove_glob(pattern) {
    pattern = as_string(pattern);
    if (pattern == "")
        return true;
    let removed = true;
    for (let path in fs.glob(pattern))
        if (!remove_path(path))
            removed = false;
    return removed;
}

function remove_globs(patterns) {
    let removed = true;
    for (let pattern in words(patterns))
        if (!remove_glob(pattern))
            removed = false;
    return removed;
}

function remove_legacy_named_children(root) {
    root = as_string(root);
    if (root == "" || LEGACY_BRAND == "")
        return true;

    let entries = fs.lsdir(root);
    if (type(entries) != "array")
        return true;

    let removed = true;
    let brand = lc(LEGACY_BRAND);
    for (let entry in entries) {
        entry = as_string(entry);
        let path = root + "/" + entry;
        if (index(lc(entry), brand) >= 0) {
            if (!remove_path(path))
                removed = false;
            continue;
        }

        let stat = fs.stat(path);
        if (stat != null && stat.type == "directory" && !remove_legacy_named_children(path))
            removed = false;
    }
    return removed;
}

function restart_dnsmasq() {
    return run("[ -x /etc/init.d/dnsmasq ] && /etc/init.d/dnsmasq restart");
}

function installer_package_manager() {
    return run_args([ "apk", "--version" ]) ? "apk" : "opkg";
}

function installer_installed_package_names() {
    let manager = installer_package_manager();
    let output = manager == "apk" ?
        command_output([ "apk", "info" ]) :
        command_output([ "opkg", "list-installed" ]);
    let names = [];

    for (let line in split(output, "\n")) {
        line = trim(as_string(line));
        if (line == "")
            continue;
        if (manager == "opkg") {
            let parts = split(line, /[ \t]+/);
            line = parts[0] || "";
        }
        if (line != "")
            push(names, line);
    }

    return names;
}

function installer_package_installed(name) {
    name = as_string(name);
    if (name == "")
        return false;

    if (installer_package_manager() == "apk")
        return run_args([ "apk", "info", "-e", name ]);

    for (let installed in installer_installed_package_names())
        if (installed == name)
            return true;
    return false;
}

function installer_remove_package(name) {
    name = as_string(name);
    if (name == "" || !installer_package_installed(name))
        return true;

    if (installer_package_manager() == "apk")
        return run_args([ "apk", "del", name ]);
    return run_args([ "opkg", "remove", "--force-depends", name ]);
}

function installer_remove_package_prefix(prefix) {
    prefix = as_string(prefix);
    if (prefix == "")
        return true;

    let removed = true;
    for (let name in installer_installed_package_names())
        if (starts_with(name, prefix) && !installer_remove_package(name))
            removed = false;
    return removed;
}

function installer_confirm_remove_https_dns_proxy() {
    if (!installer_package_installed("https-dns-proxy"))
        return true;

    warn("Detected conflicting package: https-dns-proxy\n");

    if (run("[ ! -t 0 ]")) {
        warn("Remove the conflicting https-dns-proxy package and continue?: 1 (yes, non-interactive)\n");
        return true;
    }

    while (true) {
        warn("\nRemove the conflicting https-dns-proxy package and continue?\n");
        warn("  1) yes\n");
        warn("  2) no\n");
        warn("Select [2]: ");

        let input = fs.open("/dev/stdin", "r");
        let answer = input ? trim(as_string(input.read("line"))) : "";
        if (input)
            input.close();

        if (answer == "1")
            return true;
        if (answer == "" || answer == "2")
            return false;
        warn("Invalid choice\n");
    }
}

function path_basename(path) {
    let parts = split(as_string(path), "/");
    return length(parts) > 0 ? parts[length(parts) - 1] : "";
}

function installer_process_starttime(pid) {
    let stat = read_text_file("/proc/" + as_string(pid) + "/stat");
    let matched = match(stat, /^[0-9]+ \(.*\) [^ ]+ (.*)$/);
    if (!matched)
        return "";

    let fields = words(matched[1]);
    return length(fields) > 18 ? as_string(fields[18]) : "";
}

function installer_process_ppid(pid) {
    let matched = match(read_text_file("/proc/" + as_string(pid) + "/status"), /(^|\n)PPid:[ \t]*([0-9]+)/);
    return matched ? as_string(matched[2]) : "";
}

function installer_process_args(pid) {
    let args = [];
    for (let arg in split(read_text_file("/proc/" + as_string(pid) + "/cmdline"), "\0"))
        if (arg != "")
            push(args, arg);
    return args;
}

function installer_args_have_exact(args, value) {
    for (let arg in args)
        if (arg == value)
            return true;
    return false;
}

function installer_args_contain(args, value) {
    for (let arg in args)
        if (index(arg, value) >= 0)
            return true;
    return false;
}

function installer_kill_process_tree(pid) {
    let starttime = installer_process_starttime(pid);
    if (starttime == "" || INSTALLER_DEADLINE_HELPER == "")
        return false;
    return normalize_status(system(command_from_args([
        INSTALLER_DEADLINE_HELPER,
        "kill-tree",
        as_string(pid),
        starttime
    ]) + " >/dev/null 2>&1")) == 0;
}

function installer_cancel_stale_start_retry() {
    let pid = trim(read_text_file(INSTALLER_START_RETRY_PID_FILE));
    if (match(pid, /^[0-9]+$/)) {
        let args = installer_process_args(pid);
        if (installer_args_contain(args, INSTALLER_ANTICHEBURNET_INIT) &&
            installer_args_contain(args, "retry_start_on_wan_up"))
            installer_kill_process_tree(pid);
    }
    unlink_file(INSTALLER_START_RETRY_PID_FILE);
    unlink_file(INSTALLER_START_RETRY_FILE);
}

function installer_recover_interrupted_cleanup(init_scripts) {
    installer_cancel_stale_start_retry();

    for (let status_path in fs.glob("/proc/[0-9]*/status")) {
        let parts = split(status_path, "/");
        let pid = length(parts) > 2 ? parts[2] : "";
        if (pid == "" || installer_process_ppid(pid) != INSTALLER_ORPHAN_PPID)
            continue;

        let args = installer_process_args(pid);
        if (length(args) == 0)
            continue;
        let action = args[length(args) - 1];
        let stale = false;

        if (action == "installer-cleanup-legacy") {
            for (let arg in args)
                if (ends_with(arg, "/install-json.uc") || arg == "install-json.uc")
                    stale = true;
        }
        else if (action == "enabled" || action == "status" || action == "running") {
            for (let init_script in init_scripts)
                if (init_script != "" && installer_args_have_exact(args, init_script))
                    stale = true;
        }

        if (stale)
            installer_kill_process_tree(pid);
    }
}

function installer_service_enabled_state(init_script) {
    if (!path_executable(init_script))
        return { known: true, value: false };

    let result = installer_command_result([ init_script, "enabled" ], INSTALLER_SERVICE_PROBE_TIMEOUT);
    if (result.complete && !result.timed_out)
        return { known: true, value: result.status == 0 };

    let service_name = path_basename(init_script);
    if (service_name != "" && length(fs.glob(INSTALLER_RC_DIR + "/S??" + service_name)) > 0)
        return { known: true, value: true };

    return { known: false, value: false };
}

function installer_service_running_state(init_script) {
    if (!path_executable(init_script))
        return { known: true, value: false };

    let status = installer_command_result([ init_script, "status" ], INSTALLER_SERVICE_PROBE_TIMEOUT);
    if (status.complete && !status.timed_out && trim(status.output) == "running")
        return { known: true, value: true };

    let running = installer_command_result([ init_script, "running" ], INSTALLER_SERVICE_PROBE_TIMEOUT);
    if (running.complete && !running.timed_out)
        return { known: true, value: running.status == 0 };

    return { known: false, value: false };
}

function installer_backend_status_running_state(bin_path) {
    if (!path_executable(bin_path))
        return { known: true, value: false };

    let result = installer_command_result([ bin_path, "get_status" ], INSTALLER_SERVICE_PROBE_TIMEOUT);
    if (!result.complete || result.timed_out)
        return { known: false, value: false };
    return { known: true, value: index(result.output, "\"running\":1") >= 0 };
}

function installer_service_action(init_script, action) {
    let result = installer_command_result([ init_script, action ], INSTALLER_SERVICE_ACTION_TIMEOUT);
    if (!result.complete || result.timed_out) {
        warn("Timed out while running " + init_script + " " + action + ".\n");
        return false;
    }
    return true;
}

function select_dns_owner(legacy) {
    if (legacy) {
        dns_owner_config = LEGACY_BACKEND_PACKAGE;
        dns_owner_section = LEGACY_CONFIG_PACKAGE_ALT;
        dns_owner_option_prefix = LEGACY_BRAND + "_";
    }
    else {
        dns_owner_config = "anticheburnet";
        dns_owner_section = "anticheburnet";
        dns_owner_option_prefix = "anticheburnet_";
    }
}

let dnsmasq_failsafe_restore;

function installer_restore_dnsmasq(bin_path, legacy) {
    if (path_executable(bin_path) && run_args([ bin_path, "restore_dnsmasq" ]))
        return true;

    select_dns_owner(legacy);
    return dnsmasq_failsafe_restore();
}

function installer_deactivate_legacy_base() {
    if (!path_executable(INSTALLER_LEGACY_BASE_INIT))
        return true;

    let running = installer_service_running_state(INSTALLER_LEGACY_BASE_INIT);
    let enabled = installer_service_enabled_state(INSTALLER_LEGACY_BASE_INIT);
    if (!running.known || !enabled.known) {
        warn("Unable to determine the legacy service state before installation.\n");
        return false;
    }

    if (running.value) {
        warn("Detected a running legacy service. Stopping it before installing AnticheburNET.\n");
        if (!installer_service_action(INSTALLER_LEGACY_BASE_INIT, "stop"))
            return false;
    }

    if (enabled.value) {
        warn("Detected an enabled legacy autostart. Disabling it before installing AnticheburNET.\n");
        if (!installer_service_action(INSTALLER_LEGACY_BASE_INIT, "disable"))
            return false;
    }
    return true;
}

function installer_cleanup_legacy() {
    let anticheburnet_installed = installer_package_installed("anticheburnet");
    let legacy_installed = LEGACY_BRAND != "" && installer_package_installed(LEGACY_BACKEND_PACKAGE);
    let active_init = legacy_installed ? INSTALLER_LEGACY_INIT : INSTALLER_ANTICHEBURNET_INIT;
    let active_bin = legacy_installed ? INSTALLER_LEGACY_BIN : INSTALLER_ANTICHEBURNET_BIN;

    installer_recover_interrupted_cleanup([
        active_init,
        INSTALLER_ANTICHEBURNET_INIT,
        INSTALLER_LEGACY_INIT,
        INSTALLER_LEGACY_BASE_INIT
    ]);

    let enabled = installer_service_enabled_state(active_init);
    let running = installer_service_running_state(active_init);
    let backend_running = running.known && running.value ?
        { known: true, value: false } :
        installer_backend_status_running_state(active_bin);
    if (!enabled.known || (!running.known && !backend_running.known)) {
        warn("Unable to determine the AnticheburNET service state before installation.\n");
        return false;
    }
    let was_enabled = enabled.value;
    let was_running = running.value || backend_running.value;

    if (!installer_confirm_remove_https_dns_proxy())
        return false;

    if (legacy_installed && !installer_deactivate_legacy_base())
        return false;

    if (path_executable(active_init)) {
        if (!installer_service_action(active_init, "stop"))
            return false;
        if (!installer_restore_dnsmasq(active_bin, legacy_installed))
            return false;
        if (!installer_service_action(active_init, "disable"))
            return false;
    }

    let packages_removed = true;
    for (let package_name in [ "luci-app-https-dns-proxy", "https-dns-proxy" ])
        if (!installer_remove_package(package_name))
            packages_removed = false;
    if (!installer_remove_package_prefix("luci-i18n-https-dns-proxy"))
        packages_removed = false;

    if (legacy_installed) {
        if (!installer_remove_package_prefix("luci-i18n-" + LEGACY_BACKEND_PACKAGE))
            packages_removed = false;
        if (!installer_remove_package("luci-app-" + LEGACY_BACKEND_PACKAGE))
            packages_removed = false;
        if (!installer_remove_package(LEGACY_BACKEND_PACKAGE))
            packages_removed = false;
    }

    if (!installer_remove_package_prefix("luci-i18n-anticheburnet"))
        packages_removed = false;
    if (!installer_remove_package("luci-app-anticheburnet"))
        packages_removed = false;

    if (!packages_removed) {
        warn("Failed to remove one or more conflicting or legacy packages.\n");
        return false;
    }

    if (legacy_installed) {
        remove_path(INSTALLER_LEGACY_LIB);
        remove_path(INSTALLER_LEGACY_INIT);
        remove_path(INSTALLER_LEGACY_BIN);
        for (let path in [
            INSTALLER_LEGACY_LUCI_VIEW,
            INSTALLER_LEGACY_MENU_JSON,
            INSTALLER_LEGACY_ACL_JSON,
            INSTALLER_LEGACY_UCI_DEFAULTS
        ])
            remove_path(path);
    }

    if (!anticheburnet_installed) {
        remove_path(INSTALLER_ANTICHEBURNET_LIB);
        remove_path(INSTALLER_ANTICHEBURNET_INIT);
        remove_path(INSTALLER_ANTICHEBURNET_BIN);
    }

    for (let path in [
        INSTALLER_ANTICHEBURNET_LUCI_VIEW,
        INSTALLER_MENU_JSON,
        INSTALLER_ACL_JSON,
        INSTALLER_ANTICHEBURNET_UCI_DEFAULTS,
        INSTALLER_RU_LMO,
        INSTALLER_EN_LMO,
        INSTALLER_RU_LUA,
        INSTALLER_EN_LUA
    ])
        remove_path(path);

    print("ANTICHEBURNET_WAS_ENABLED=", was_enabled ? "1" : "0", "\n");
    print("ANTICHEBURNET_WAS_RUNNING=", was_running ? "1" : "0", "\n");
    print("ANTICHEBURNET_LEGACY_DETECTED=", legacy_installed ? "1" : "0", "\n");
    return true;
}

function installer_finalize_legacy() {
    if (LEGACY_BRAND == "")
        return false;

    let legacy_tailscale_dir = INSTALLER_LEGACY_PERSISTENT_DIR + "/tailscale";
    if (path_exists(legacy_tailscale_dir)) {
        let entries = fs.lsdir(legacy_tailscale_dir);
        let anticheburnet_tailscale_dir = INSTALLER_ANTICHEBURNET_PERSISTENT_DIR + "/tailscale";
        if (type(entries) != "array" || !run_args([ "mkdir", "-p", anticheburnet_tailscale_dir ])) {
            warn("Failed to prepare legacy Tailscale state migration; the legacy directory was preserved.\n");
            return false;
        }

        for (let entry in entries) {
            entry = as_string(entry);
            let source = legacy_tailscale_dir + "/" + entry;
            let target = anticheburnet_tailscale_dir + "/" + entry;
            if (path_exists(target))
                continue;

            let temporary = anticheburnet_tailscale_dir + "/." + entry + ".anticheburnet-migrate";
            if (!remove_path(temporary) ||
                !run_args([ "cp", "-a", source, temporary ]) ||
                !run_args([ "mv", temporary, target ])) {
                remove_path(temporary);
                warn("Failed to migrate legacy Tailscale state; the legacy directory was preserved.\n");
                return false;
            }
        }
    }

    let cleaned = true;
    for (let path in [
        INSTALLER_LEGACY_CONFIG,
        INSTALLER_LEGACY_CONFIG_ALT,
        INSTALLER_LEGACY_PERSISTENT_DIR,
        INSTALLER_LEGACY_RUNTIME_DIR,
        INSTALLER_LEGACY_TMP_DIR,
        INSTALLER_LEGACY_TMP_ALT_DIR
    ])
        if (!remove_path(path))
            cleaned = false;

    for (let prefix in [
        INSTALLER_LEGACY_CONFIG,
        INSTALLER_LEGACY_CONFIG_ALT,
        INSTALLER_LEGACY_PERSISTENT_DIR,
        INSTALLER_LEGACY_RUNTIME_DIR,
        INSTALLER_LEGACY_TMP_DIR,
        INSTALLER_LEGACY_TMP_ALT_DIR,
        INSTALLER_LEGACY_INIT,
        INSTALLER_LEGACY_BIN,
        INSTALLER_LEGACY_LIB,
        INSTALLER_LEGACY_UCI_DEFAULTS,
        INSTALLER_LEGACY_LUCI_VIEW,
        INSTALLER_LEGACY_MENU_JSON,
        INSTALLER_LEGACY_ACL_JSON,
        INSTALLER_LEGACY_BASE_CONFIG,
        INSTALLER_LEGACY_BASE_PERSISTENT_DIR,
        INSTALLER_LEGACY_BASE_RUNTIME_DIR,
        INSTALLER_LEGACY_BASE_TMP_DIR,
        INSTALLER_LEGACY_BASE_INIT,
        INSTALLER_LEGACY_BASE_BIN,
        INSTALLER_LEGACY_BASE_LIB,
        INSTALLER_LEGACY_BASE_UCI_DEFAULTS,
        INSTALLER_LEGACY_BASE_LUCI_VIEW,
        INSTALLER_LEGACY_BASE_MENU_JSON,
        INSTALLER_LEGACY_BASE_ACL_JSON,
        INSTALLER_LEGACY_BASE_I18N
    ])
        if (!remove_glob(prefix + "*"))
            cleaned = false;

    if (!remove_glob(INSTALLER_LEGACY_TMP_PACKAGE_GLOB))
        cleaned = false;

    for (let root in words(INSTALLER_LEGACY_SCAN_ROOTS))
        if (!remove_legacy_named_children(root))
            cleaned = false;

    return cleaned;
}

function installer_standalone_xray() {
    return index(["1", "true", "yes", "on"], uci_get("anticheburnet_xray.settings.enabled")) >= 0;
}

function installer_post_install() {
    let language = env("ANTICHEBURNET_INSTALLER_LANG", "");
    if (language != "") {
        if (language != "en" && language != "ru")
            return false;
        let c = uci_cursor();
        if (c == null || c.set("luci", "main", "lang", language) == false || !uci_commit("luci"))
            return false;
    }

    remove_globs(env("ANTICHEBURNET_INSTALLER_LUCI_CACHE_GLOBS", "/var/luci-indexcache* /tmp/luci-indexcache*"));
    for (let path in [
        env("ANTICHEBURNET_INSTALLER_LATEST_VERSION_CACHE", "/tmp/anticheburnet.latest-version.cache"),
        env("ANTICHEBURNET_INSTALLER_SYSTEM_INFO_CACHE", "/var/run/anticheburnet/system-info.json"),
        env("ANTICHEBURNET_INSTALLER_SERVER_COUNTRY_CACHE", "/var/run/anticheburnet/server-country-cache.json"),
        env("ANTICHEBURNET_INSTALLER_SING_BOX_VERSION_CACHE", "/var/run/anticheburnet/ui-state/sing-box-version"),
        env("ANTICHEBURNET_INSTALLER_TMP_SYSTEM_INFO_CACHE", "/tmp/anticheburnet/system-info.json")
    ])
        remove_path(path);

    if (path_executable(INSTALLER_RPCD_INIT))
        run_args([ INSTALLER_RPCD_INIT, "reload" ]);

    let xray_init = env("ANTICHEBURNET_INSTALLER_XRAY_INIT", "/etc/init.d/anticheburnet-xray");
    if (installer_standalone_xray() && path_executable(xray_init) &&
        (!run_args([ xray_init, "enable" ]) || !run_args([ xray_init, "start" ])))
        return false;

    if (path_executable(INSTALLER_ANTICHEBURNET_INIT)) {
        if (!run_args([ INSTALLER_ANTICHEBURNET_INIT, "enable" ]))
            return false;
        if (!run_args([ INSTALLER_ANTICHEBURNET_INIT, "start" ]) &&
            !run_args([ INSTALLER_ANTICHEBURNET_INIT, "restart" ]))
            warn("AnticheburNET autostart enabled, but service startup failed. Add an enabled tunnel connection in LuCI and apply the configuration.\n");
    }

    return true;
}

function installer_remove_selected_packages() {
    let names = words(env("ANTICHEBURNET_INSTALLER_REMOVE_PACKAGES", ""));
    if (length(names) == 0)
        return true;
    let args = [ "apk", "del" ];
    for (let name in names) {
        if (match(name, /^[A-Za-z0-9][A-Za-z0-9+_.-]*$/) == null)
            return false;
        if (installer_package_installed(name))
            push(args, name);
    }
    if (length(args) > 2 && !run_args(args))
        return false;
    for (let name in names) {
        if (installer_package_installed(name)) {
            warn("Package still required by another application: " + name + "\n");
            return false;
        }
    }
    return true;
}

function installer_prepare_full_suite() {
    // Stop every managed engine before removing its executable. APK will keep
    // shared dependencies; never use --rdepends or --force-broken-world here.
    for (let init_script in [
        env("ANTICHEBURNET_INSTALLER_SING_BOX_INIT", "/etc/init.d/sing-box"),
        env("ANTICHEBURNET_INSTALLER_XRAY_INIT", "/etc/init.d/anticheburnet-xray"),
        env("ANTICHEBURNET_INSTALLER_AWG_INIT", "/etc/init.d/anticheburnet-awg"),
        "/etc/init.d/anticheburnet-awg-subscriptions",
        "/etc/init.d/xray", "/etc/init.d/nextdns",
        "/etc/init.d/passwall", "/etc/init.d/passwall2"
    ]) {
        if (path_executable(init_script)) {
            let result = installer_command_result([ init_script, "stop" ], INSTALLER_SERVICE_ACTION_TIMEOUT);
            if (!result.complete || result.status != 0)
                return false;
            if ((init_script == env("ANTICHEBURNET_INSTALLER_XRAY_INIT", "/etc/init.d/anticheburnet-xray") ||
                 init_script == "/etc/init.d/xray") && !run_args([ init_script, "disable" ]))
                return false;
        }
    }

    if (!installer_remove_selected_packages())
        return false;

    // A manually installed or interrupted-upgrade binary can survive without
    // an APK owner. Unlink only this path, never its symlink target or configs.
    let binary = env("ANTICHEBURNET_INSTALLER_SING_BOX_BIN", "/usr/bin/sing-box");
    if (fs.lstat(binary) != null && !fs.unlink(binary)) {
        warn("Failed to remove the existing sing-box binary: " + binary + "\n");
        return false;
    }
    if (fs.lstat(binary) != null) {
        warn("The existing sing-box binary is still present: " + binary + "\n");
        return false;
    }
    return true;
}

function installer_xray_required() {
    if (installer_standalone_xray()) return true;
    let cursor = uci_cursor();
    if (cursor == null || !uci_load("anticheburnet")) return false;
    let required = false;
    cursor.foreach("anticheburnet", "section", function(section) {
        if ((section.enabled != null && index([ "1", "true", "yes", "on" ], as_string(section.enabled)) < 0) ||
            index([ "connection", "proxy", "outbound", "vpn" ], as_string(section.action)) < 0) return;
        let values = section.outbound_jsons || section.outbound_json || [];
        if (type(values) != "array") values = [ values ];
        for (let text in values) {
            let item;
            try { item = json(text); } catch (error) { continue; }
            if (type(item) == "object" && item.type == "xray") required = true;
        }
    });
    return required;
}

function installer_full_suite_plan(uninstall) {
    let installed = installer_installed_package_names();
    let roots = [
        "anticheburnet", "luci-app-anticheburnet", "anticheburnet-xray", "anticheburnet-amneziawg",
        "sing-box", "sing-box-tiny", "sing-box-extended", "xray-core",
        "nextdns", "luci-app-nextdns", "https-dns-proxy", "luci-app-https-dns-proxy",
        "luci-app-passwall", "luci-app-passwall2",
        LEGACY_BRAND, LEGACY_BACKEND_PACKAGE,
        "luci-app-" + LEGACY_BRAND, "luci-app-" + LEGACY_BACKEND_PACKAGE
    ];
    let prefixes = [
        "luci-i18n-anticheburnet-", "luci-i18n-nextdns-", "luci-i18n-https-dns-proxy-",
        "luci-i18n-passwall-", "luci-i18n-passwall2-",
        "luci-i18n-" + LEGACY_BRAND + "-",
        "luci-i18n-" + LEGACY_BACKEND_PACKAGE + "-"
    ];
    if (uninstall) {
        // Uninstall AnticheburNET itself, not the unrelated VPNs that conflict with
        // installing it. Only associate sing-box with an installed backend.
        roots = [ "anticheburnet", "luci-app-anticheburnet", "anticheburnet-xray", "anticheburnet-amneziawg" ];
        prefixes = [ "luci-i18n-anticheburnet-" ];
        for (let name in installed) {
            if (name == "anticheburnet" || name == "anticheburnet-xray" || name == "anticheburnet-amneziawg") {
                for (let engine in [ "sing-box", "sing-box-tiny", "sing-box-extended" ])
                    push(roots, engine);
                break;
            }
        }
    }
    let names = [];
    for (let name in installed) {
        let selected = false;
        for (let root in roots)
            if (name == root)
                selected = true;
        for (let prefix in prefixes)
            if (starts_with(name, prefix))
                selected = true;
        if (selected)
            push(names, name);
    }

    // Refuse to remove an engine still used by an application outside this
    // replacement. Read reverse dependencies before stopping any service.
    let kept = [];
    for (let name in names) {
        let result = installer_command_result([ "apk", "info", "-r", name ], INSTALLER_SERVICE_PROBE_TIMEOUT);
        if (!result.complete || result.status != 0)
            return false;
        for (let line in split(result.output, "\n")) {
            line = trim(line);
            if (line == "" || match(line, /[ \t:]/) != null)
                continue;
            for (let candidate in installed) {
                if (line != candidate && !starts_with(line, candidate + "-"))
                    continue;
                // A longer package name must not be mistaken for its prefix.
                let suffix = substr(line, length(candidate) + 1);
                if (line != candidate && match(suffix, /^[0-9]/) == null)
                    continue;
                let selected = false;
                for (let target in names)
                    if (target == candidate)
                        selected = true;
                if (!selected) {
                    if (uninstall && (name == "sing-box" || name == "sing-box-tiny" || name == "sing-box-extended")) {
                        push(kept, name);
                        warn("Keeping " + name + ": required by " + candidate + ".\n");
                        continue;
                    }
                    warn("Cannot replace " + name + ": required by " + candidate + ".\n");
                    return false;
                }
            }
        }
    }
    if (length(kept) > 0) {
        let removable = [];
        for (let name in names) {
            let keep = false;
            for (let engine in kept)
                if (engine == name)
                    keep = true;
            if (!keep)
                push(removable, name);
        }
        names = removable;
    }
    if (length(names) > 0) {
        let args = [ "apk", "del", "--simulate" ];
        for (let name in names)
            push(args, name);
        if (!run_args(args))
            return false;
    }
    for (let name in names)
        print(name, "\n");
    return true;
}

function installer_uninstall_suite() {
    let names = words(env("ANTICHEBURNET_INSTALLER_REMOVE_PACKAGES", ""));
    installer_recover_interrupted_cleanup([ INSTALLER_ANTICHEBURNET_INIT ]);
    if (path_executable(INSTALLER_ANTICHEBURNET_INIT)) {
        let stop = installer_command_result([ INSTALLER_ANTICHEBURNET_INIT, "stop" ], INSTALLER_SERVICE_ACTION_TIMEOUT);
        if (!stop.complete || stop.status != 0)
            return false;
    }
    if (!installer_restore_dnsmasq(INSTALLER_ANTICHEBURNET_BIN, false))
        return false;
    if (path_executable(INSTALLER_ANTICHEBURNET_INIT)) {
        let disable = installer_command_result([ INSTALLER_ANTICHEBURNET_INIT, "disable" ], INSTALLER_SERVICE_ACTION_TIMEOUT);
        if (!disable.complete || disable.status != 0)
            return false;
    }

    let engines = [
        [ "anticheburnet-xray", env("ANTICHEBURNET_INSTALLER_XRAY_INIT", "/etc/init.d/anticheburnet-xray") ],
        [ "anticheburnet-amneziawg", env("ANTICHEBURNET_INSTALLER_AWG_INIT", "/etc/init.d/anticheburnet-awg") ],
        [ "sing-box", env("ANTICHEBURNET_INSTALLER_SING_BOX_INIT", "/etc/init.d/sing-box") ],
        [ "sing-box-tiny", env("ANTICHEBURNET_INSTALLER_SING_BOX_INIT", "/etc/init.d/sing-box") ],
        [ "sing-box-extended", env("ANTICHEBURNET_INSTALLER_SING_BOX_INIT", "/etc/init.d/sing-box") ]
    ];
    for (let engine in engines) {
        let selected = false;
        for (let name in names)
            if (name == engine[0])
                selected = true;
        if (!selected || !path_executable(engine[1]))
            continue;
        for (let action in [ "stop", "disable" ]) {
            let result = installer_command_result([ engine[1], action ], INSTALLER_SERVICE_ACTION_TIMEOUT);
            if (!result.complete || result.status != 0)
                return false;
        }
    }
    if (!installer_remove_selected_packages())
        return false;

    // The backup lives in /root. Remove only AnticheburNET-owned settings and caches;
    // preserve standalone sing-box settings when another application uses it.
    for (let path in [
        "/etc/config/anticheburnet", "/etc/config/anticheburnet_xray", "/etc/config/anticheburnet_awg",
        INSTALLER_ANTICHEBURNET_PERSISTENT_DIR, "/var/run/anticheburnet", "/var/run/anticheburnet-xray",
        "/var/run/anticheburnet-awg", "/tmp/anticheburnet", "/tmp/anticheburnet.latest-version.cache"
    ])
        if (!remove_path(path))
            return false;
    if (!remove_globs("/tmp/anticheburnet-happ-* /tmp/luci-indexcache* /var/luci-indexcache*"))
        return false;
    if (path_executable(INSTALLER_RPCD_INIT) && !run_args([ INSTALLER_RPCD_INIT, "reload" ]))
        return false;
    return true;
}

function list_has(values, needle) {
    for (let value in words(values))
        if (value == needle)
            return true;
    return false;
}

function dnsmasq_managed_instance_exists() {
    return uci_exists("dhcp." + dns_owner_section);
}

function dnsmasq_default_servers() {
    return uci_get("dhcp.@dnsmasq[0].server");
}

function dnsmasq_default_has_managed_dns() {
    return list_has(dnsmasq_default_servers(), "127.0.0.42");
}

function dnsmasq_has_managed_dns() {
    return dnsmasq_default_has_managed_dns() || dnsmasq_managed_instance_exists();
}

function dnsmasq_has_managed_state() {
    return uci_get("dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "server") != "" ||
        uci_get("dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "noresolv") != "" ||
        uci_get("dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "cachesize") != "" ||
        uci_get("dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "notinterface") != "" ||
        dnsmasq_managed_instance_exists();
}

function dnsmasq_management_disabled() {
    return truthy(uci_get(dns_owner_config + ".settings.dont_touch_dhcp"));
}

function dnsmasq_managed_interfaces() {
    let interfaces = uci_get("dhcp." + dns_owner_section + ".interface");
    if (interfaces == "")
        interfaces = uci_get(dns_owner_config + ".settings.source_network_interfaces");
    if (interfaces == "")
        interfaces = "br-lan";

    return interfaces;
}

function dnsmasq_cleanup_managed_instance() {
    let managed_instance_present = dnsmasq_managed_instance_exists();
    let managed_interfaces = managed_instance_present ? dnsmasq_managed_interfaces() : "";

    uci_delete("dhcp." + dns_owner_section);

    let backup_option = "dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "notinterface";
    let backup_notinterfaces = uci_get(backup_option);
    if (backup_notinterfaces != "") {
        uci_delete("dhcp.@dnsmasq[0].notinterface");
        for (let value in words(backup_notinterfaces))
            uci_add_list("dhcp.@dnsmasq[0].notinterface", value);
        uci_delete(backup_option);
        return;
    }

    if (managed_instance_present) {
        for (let value in words(managed_interfaces))
            uci_del_list("dhcp.@dnsmasq[0].notinterface", value);
    }

    uci_delete(backup_option);
}

function dnsmasq_restore_default_instance() {
    let server_list = dnsmasq_default_servers();
    let server_backup_option = "dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "server";
    let backup_servers = uci_get(server_backup_option);
    let managed_global_dns = list_has(server_list, "127.0.0.42");

    uci_delete("dhcp.@dnsmasq[0].server");
    if (backup_servers != "") {
        for (let value in words(backup_servers))
            uci_add_list("dhcp.@dnsmasq[0].server", value);
        uci_delete(server_backup_option);
    }
    else {
        for (let value in words(server_list)) {
            if (value != "127.0.0.42")
                uci_add_list("dhcp.@dnsmasq[0].server", value);
        }
    }
    uci_delete(server_backup_option);

    let noresolv_backup_option = "dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "noresolv";
    let noresolv = uci_get(noresolv_backup_option);
    if (noresolv != "") {
        uci_set("dhcp.@dnsmasq[0].noresolv", noresolv);
        uci_delete(noresolv_backup_option);
    }
    else if (managed_global_dns) {
        uci_set("dhcp.@dnsmasq[0].noresolv", "0");
    }

    let cachesize_backup_option = "dhcp.@dnsmasq[0]." + dns_owner_option_prefix + "cachesize";
    let cachesize = uci_get(cachesize_backup_option);
    if (cachesize != "") {
        uci_set("dhcp.@dnsmasq[0].cachesize", cachesize);
        uci_delete(cachesize_backup_option);
    }
    else if (managed_global_dns) {
        uci_set("dhcp.@dnsmasq[0].cachesize", "150");
    }
}

dnsmasq_failsafe_restore = function() {
    if (!uci_available())
        return true;

    if (dnsmasq_management_disabled() && !dnsmasq_has_managed_state())
        return true;

    if (!dnsmasq_has_managed_dns() && !dnsmasq_has_managed_state())
        return true;

    dnsmasq_cleanup_managed_instance();
    dnsmasq_restore_default_instance();
    uci_commit("dhcp");
    restart_dnsmasq();
    return true;
};

function release_version_valid(value) {
    return match(as_string(value), /^[0-9]+[.][0-9]+[.][0-9]+$/) != null;
}

function asset_matches(name, kind, ext, version) {
    if (!release_version_valid(version))
        return false;

    if (kind == "backend")
        return name == "anticheburnet_" + version + "." + ext;
    if (kind == "app")
        return name == "luci-app-anticheburnet_" + version + "." + ext;
    if (kind == "i18n")
        return name == "luci-i18n-anticheburnet-ru_" + version + "." + ext;
    if (kind == "checksums")
        return name == "SHA256SUMS";
    if (ext == "apk" && kind == "sing-box")
        return match(as_string(name), /^sing-box-extended_[A-Za-z0-9.+_-]+_openwrt_aarch64_cortex-a53[.]apk$/) != null;
    if (ext == "apk" && kind == "xray")
        return match(as_string(name), /^anticheburnet-xray_[A-Za-z0-9.+_-]+_aarch64_cortex-a53[.]apk$/) != null;
    if (ext == "apk" && kind == "awg")
        return match(as_string(name), /^anticheburnet-amneziawg_[A-Za-z0-9.+_-]+_aarch64_cortex-a53[.]apk$/) != null;
    return false;
}

function github_message() {
    let value = read_stdin_json();
    if (value == null)
        exit(2);
    if (type(value) == "object" && value.message != null)
        print(as_string(value.message), "\n");
}

function release_tag() {
    let release = read_stdin_json();
    if (type(release) == "object" && release.tag_name != null)
        print(as_string(release.tag_name), "\n");
}

function release_asset_url(kind, ext) {
    let release = read_stdin_json();
    if (type(release) != "object" || type(release.assets) != "array")
        return;
    let version = as_string(release.tag_name || "");
    if (!release_version_valid(version))
        return;
    let urls = [];
    for (let asset in release.assets) {
        if (type(asset) == "object" && asset_matches(asset.name, kind, ext, version)) {
            push(urls, as_string(asset.browser_download_url || ""));
        }
    }
    if (length(urls) == 1)
        print(urls[0], "\n");
}

let mode = ARGV[0] || "";

if (mode == "github-message")
    github_message();
else if (mode == "release-tag")
    release_tag();
else if (mode == "release-asset-url")
    release_asset_url(ARGV[1], ARGV[2]);
else if (mode == "uci-get") {
    let value = uci_get(ARGV[1]);
    if (value != "")
        print(value, "\n");
}
else if (mode == "dnsmasq-failsafe-restore")
    exit(dnsmasq_failsafe_restore() ? 0 : 1);
else if (mode == "installer-cleanup-legacy")
    exit(installer_cleanup_legacy() ? 0 : 1);
else if (mode == "installer-finalize-legacy")
    exit(installer_finalize_legacy() ? 0 : 1);
else if (mode == "installer-post-install")
    exit(installer_post_install() ? 0 : 1);
else if (mode == "installer-prepare-full-suite")
    exit(installer_prepare_full_suite() ? 0 : 1);
else if (mode == "installer-xray-required") {
    let required = installer_xray_required();
    if (required && fs.stat(INSTALLER_ANTICHEBURNET_LIB + "/core/xray.uc")) {
        push(REQUIRE_SEARCH_PATH, INSTALLER_ANTICHEBURNET_LIB + "/*.uc");
        let native = require("core.xray");
        // Earlier installations may predate the structural preflight.
        if (native.check_migration) native.check_migration();
    }
    print(required ? "1\n" : "0\n");
}
else if (mode == "installer-full-suite-plan")
    exit(installer_full_suite_plan() ? 0 : 1);
else if (mode == "installer-uninstall-plan")
    exit(installer_full_suite_plan(true) ? 0 : 1);
else if (mode == "installer-uninstall-suite")
    exit(installer_uninstall_suite() ? 0 : 1);
else
    exit(1);
EOF
    fi

    printf '%s\n' "$helper_path"
}


install_json_ucode() {
    ANTICHEBURNET_INSTALLER_LEGACY_BRAND="$LEGACY_BRAND" \
    ANTICHEBURNET_INSTALLER_LEGACY_BACKEND="$LEGACY_BACKEND_PACKAGE" \
    ANTICHEBURNET_INSTALLER_LEGACY_CONFIG_ALT="$LEGACY_CONFIG_PACKAGE_ALT" \
    ANTICHEBURNET_INSTALLER_DEADLINE_HELPER="$(install_deadline_helper_path)" \
    ANTICHEBURNET_INSTALLER_COMMAND_RESULT="$TMP_DIR/installer-command" \
        ucode "$(install_json_helper_path)" "$@"
}

download_file_once() {
    case "$FETCHER" in
        wget)
            run_with_deadline "$DOWNLOAD_TIMEOUT_SECONDS" wget -T "$CONNECT_TIMEOUT_SECONDS" -q -O "$2" "$1"
            ;;
        curl)
            curl --connect-timeout "$CONNECT_TIMEOUT_SECONDS" --max-time "$DOWNLOAD_TIMEOUT_SECONDS" -fsSL "$1" -o "$2"
            ;;
        *)
            return 1
            ;;
    esac
}

download_with_retry() {
    url="$1"
    output_path="$2"
    label="$3"
    attempt=1
    max_attempts=3

    while [ "$attempt" -le "$max_attempts" ]; do
        msg "Downloading $label ($attempt/$max_attempts)"

        if download_file_once "$url" "$output_path" && [ -s "$output_path" ]; then
            return 0
        fi

        rm -f "$output_path"
        warn "Retrying $label"
        attempt=$((attempt + 1))
    done

    return 1
}

pkg_is_installed() {
    pkg_name="$1"

    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk info -e "$pkg_name" >/dev/null 2>&1
    else
        opkg list-installed 2>/dev/null | awk -v pkg="$pkg_name" '$1 == pkg { found = 1 } END { exit(found ? 0 : 1) }'
    fi
}

pkg_list_update() {
    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk update </dev/null
    else
        opkg update </dev/null
    fi
}

pkg_install_name() {
    pkg_name="$1"

    if [ "$PKG_IS_APK" -eq 1 ]; then
        apk add "$pkg_name" </dev/null
    else
        opkg install "$pkg_name" </dev/null
    fi
}

pkg_install_files() {
    if [ "$PKG_IS_APK" -eq 1 ]; then
        # APK 3 sanitizes hook environments by default. Keep the deferred-start
        # flag available to backend and engine hooks during the suite transaction.
        if [ "${ANTICHEBURNET_DEFER_PACKAGE_RESTART:-}" = 1 ]; then
            apk --preserve-env add --allow-untrusted "$@" </dev/null
        else
            apk add --allow-untrusted "$@" </dev/null
        fi
    else
        opkg install --force-overwrite --force-downgrade "$@" </dev/null
    fi
}

ensure_bootstrap_tool() {
    tool_name="$1"
    package_name="$2"

    if command_exists "$tool_name"; then
        return 0
    fi

    msg "Installing bootstrap dependency: $package_name"
    pkg_install_name "$package_name" || fail "Failed to install $package_name"
}

ensure_bootstrap_package() {
    package_name="$1"

    if pkg_is_installed "$package_name"; then
        return 0
    fi

    msg "Installing bootstrap dependency: $package_name"
    pkg_install_name "$package_name" || fail "Failed to install $package_name"
}

ensure_bootstrap_ucode_runtime() {
    ensure_bootstrap_tool "ucode" "ucode"
    ensure_bootstrap_package "ucode-mod-fs"
    ensure_bootstrap_package "ucode-mod-uci"
}

sync_time() {
    current_year=""

    if ! command_exists ntpd; then
        return 0
    fi

    current_year="$(date +%Y 2>/dev/null || true)"
    case "$current_year" in
        ''|*[!0-9]*) current_year=0 ;;
    esac

    if [ "$current_year" -ge 2024 ]; then
        return 0
    fi

    ntpd -q \
        -p 194.190.168.1 \
        -p 216.239.35.0 \
        -p 216.239.35.4 \
        -p 162.159.200.1 \
        -p 162.159.200.123 >/dev/null 2>&1 || true
}

check_root() {
    if command_exists id && [ "$(id -u)" != "0" ]; then
        fail "Please run this installer as root"
    fi
}

check_system() {
    release=""
    major=""
    model=""
    available_space=""

    [ -f /etc/openwrt_release ] || fail "This installer supports OpenWrt only"

    if [ "$INSTALL_MODE" = "full" ]; then
        check_full_suite_platform
        REQUIRED_SPACE_KB=39063
        tmp_available="$(df -Pk /tmp 2>/dev/null | awk 'NR==2 {print $4}')"
        case "$tmp_available" in
            ''|*[!0-9]*) fail "Failed to determine free space in /tmp" ;;
        esac
        [ "$tmp_available" -ge 65536 ] || fail "The complete suite requires 64 MB free in /tmp for downloads"
    fi

    model="$(cat /tmp/sysinfo/model 2>/dev/null || true)"
    [ -n "$model" ] && msg "Router model: $model"

    release="$(read_openwrt_release_value "DISTRIB_RELEASE")"
    major="$(printf '%s' "$release" | sed 's/[^0-9].*$//' | cut -d. -f1)"

    if [ -n "$major" ] && [ "$major" -lt 24 ]; then
        fail "AnticheburNET requires OpenWrt 24.10 or newer"
    fi

    if [ "$INSTALL_MODE" = "full" ]; then
        # Downloads use RAM. Check flash after verified replacement packages
        # have freed the old engines, not before (stock sing-box is ~20 MiB).
        return 0
    fi
    check_flash_space
}

check_flash_space() {
    available_space="$(df -Pk /overlay 2>/dev/null | awk 'NR==2 {print $4}')"
    [ -n "$available_space" ] || available_space="$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')"

    case "$available_space" in
        ''|*[!0-9]*) fail "Failed to determine free flash space" ;;
    esac

    if [ -n "$available_space" ] && [ "$available_space" -lt "$REQUIRED_SPACE_KB" ]; then
        fail "Not enough free flash space. Available: $((available_space / 1024)) MB, required: $((REQUIRED_SPACE_KB / 1024)) MB"
    fi
}

check_full_suite_platform() {
    suite_release="$(read_openwrt_release_value DISTRIB_RELEASE)"
    suite_target="$(read_openwrt_release_value DISTRIB_TARGET)"
    suite_arch="$(read_openwrt_release_value DISTRIB_ARCH)"
    case "$suite_release" in
        25.12|25.12.*) ;;
        *) fail "The complete suite requires OpenWrt 25.12; detected: $suite_release" ;;
    esac
    case "$suite_target:$suite_arch" in
        mediatek/filogic:aarch64_cortex-a53|mediatek/mt7622:aarch64_cortex-a53) ;;
        *) fail "The complete suite requires mediatek/filogic or mediatek/mt7622, aarch64_cortex-a53; detected: $suite_target, $suite_arch" ;;
    esac
    [ "$PKG_IS_APK" -eq 1 ] || fail "The complete suite requires the OpenWrt apk package manager"
}

download_full_suite() {
    FULL_COMPONENT_FILES=""
    suite_kinds="sing-box awg checksums"
    suite_xray_required="$(install_json_ucode installer-xray-required)" || fail "Failed to check native Xray profiles"
    [ "$suite_xray_required" != "1" ] || suite_kinds="sing-box awg xray checksums"
    for suite_kind in $suite_kinds; do
        suite_url="$(printf '%s' "$ANTICHEBURNET_RELEASE_JSON" | install_json_ucode release-asset-url "$suite_kind" apk)" ||
            fail "Failed to read the $suite_kind release asset"
        case "$suite_url" in
            "https://github.com/$REPO_OWNER/$REPO_NAME/releases/download/$ANTICHEBURNET_RELEASE_TAG/"*) ;;
            *) fail "The release has no unique $suite_kind asset from $REPO_OWNER/$REPO_NAME" ;;
        esac
        suite_name="$(basename "$suite_url")"
        case "$suite_name" in
            ''|*[!A-Za-z0-9._+-]*) fail "Invalid release asset name: $suite_name" ;;
        esac
        download_with_retry "$suite_url" "$TMP_DIR/$suite_name" "$suite_name" || fail "Failed to download $suite_name"
        [ "$suite_kind" = "checksums" ] || FULL_COMPONENT_FILES="$FULL_COMPONENT_FILES $TMP_DIR/$suite_name"
    done
    download_anticheburnet_packages
    verify_full_suite
}

verify_full_suite() {
    # Only accept one checksum for each selected APK, with no paths
    # outside the temporary directory. sha256sum -c alone allows omitted files.
    suite_names="$(basename "$ANTICHEBURNET_BACKEND_FILE") $(basename "$ANTICHEBURNET_APP_FILE") $(basename "$ANTICHEBURNET_I18N_FILE")"
    for suite_file in $FULL_COMPONENT_FILES; do
        suite_names="$suite_names $(basename "$suite_file")"
    done
    awk -v names="$suite_names" '
        BEGIN { n = split(names, files, " "); for (i = 1; i <= n; i++) expected[files[i]] = 1 }
        {
            name = $2; sub(/^\*/, "", name); sub(/^\.\//, "", name)
            if (NF != 2 || length($1) != 64 || $1 ~ /[^0-9a-fA-F]/ || name ~ /[^A-Za-z0-9._+-]/ || seen[name]++) exit 1
            if (!(name in expected)) {
                if (name ~ /^anticheburnet-xray_[A-Za-z0-9.+_-]+_aarch64_cortex-a53[.]apk$/) next
                exit 1
            }
            count++
            print $0
        }
        END { if (count != n) exit 1 }
    ' "$TMP_DIR/SHA256SUMS" > "$TMP_DIR/SELECTED-SHA256SUMS" || fail "SHA256SUMS must cover each selected APK exactly once"
    (cd "$TMP_DIR" && sha256sum -c SELECTED-SHA256SUMS) || fail "Package checksum verification failed; installation stopped"
}

install_full_suite() {
    command_exists sha256sum || fail "sha256sum is required to verify the complete suite"
    pkg_list_update || fail "Failed to update package lists"
    ensure_bootstrap_ucode_runtime
    ANTICHEBURNET_I18N_REQUESTED=1
    resolve_anticheburnet_release
    download_full_suite
    FULL_REMOVE_PACKAGES="$(install_json_ucode installer-full-suite-plan)" ||
        fail "Failed to plan component replacement; installed services were not stopped"
    # An unregistered sing-box binary also needs replacement before measuring
    # flash. Include dangling symlinks, which -e alone does not detect.
    if [ -z "$FULL_REMOVE_PACKAGES" ] &&
        [ ! -e "${ANTICHEBURNET_INSTALLER_SING_BOX_BIN:-/usr/bin/sing-box}" ] &&
        [ ! -L "${ANTICHEBURNET_INSTALLER_SING_BOX_BIN:-/usr/bin/sing-box}" ]; then
        check_flash_space
    fi
    backup_full_suite_configuration
    apk add --upgrade ca-bundle </dev/null || fail "Failed to update trusted CA certificates"
    # Keep the helper available even when APK collects dependencies orphaned
    # by legacy-package removal. A plain add retains the installed versions;
    # --no-upgrade is not supported by OpenWrt's apk-tools 3.0.5.
    apk add ucode ucode-mod-fs ucode-mod-uci </dev/null ||
        fail "Failed to retain the installer runtime"
    detect_legacy_installation
    FULL_REPLACEMENT_STARTED=1
    cleanup_legacy_installation </dev/null
    ANTICHEBURNET_INSTALLER_REMOVE_PACKAGES="$FULL_REMOVE_PACKAGES" \
        install_json_ucode installer-prepare-full-suite || fail "Failed to remove replaced components; backup: $FULL_BACKUP_DIR"
    restore_full_suite_configuration
    sync || fail "Failed to synchronize flash before the space check; backup: $FULL_BACKUP_DIR"
    check_flash_space
    # Package names are validated above and TMP_DIR is created by mktemp.
    # Keep migrations and LuCI hooks active, but let post_install restore the
    # parent service after all engines are installed and configs can be rebuilt.
    # shellcheck disable=SC2086
    ANTICHEBURNET_DEFER_PACKAGE_RESTART=1 \
        pkg_install_files "$ANTICHEBURNET_BACKEND_FILE" "$ANTICHEBURNET_APP_FILE" "$ANTICHEBURNET_I18N_FILE" $FULL_COMPONENT_FILES ||
        fail "Complete suite installation failed"
    migrate_legacy_configuration
    post_install
    FULL_INSTALL_COMPLETE=1
    msg "AnticheburNET $ANTICHEBURNET_PACKAGE_VERSION: AnticheburNET, LuCI ($INSTALLER_LANG), sing-box extended and AmneziaWG installed; Xray is optional"
    msg "Source release: ${REPO_OWNER}/${REPO_NAME}@${ANTICHEBURNET_RELEASE_TAG}"
    msg "AnticheburNET autostart enabled; service startup requested. Open LuCI to add connections if needed."
}

backup_full_suite_configuration() {
    FULL_BACKUP_DIR="/root/anticheburnet-backups/$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -p "$FULL_BACKUP_DIR" || fail "Failed to create the configuration backup directory"
    chmod 700 "$FULL_BACKUP_DIR" || fail "Failed to protect the configuration backup directory"
    (
        umask 077
        apk info > "$FULL_BACKUP_DIR/packages.txt" || exit 1
        [ ! -f /etc/apk/world ] || cp /etc/apk/world "$FULL_BACKUP_DIR/world" || exit 1
        set --
        for backup_path in etc/config etc/anticheburnet etc/sing-box etc/xray \
            "etc/$LEGACY_BACKEND_PACKAGE" "etc/$LEGACY_BRAND"; do
            [ ! -e "/$backup_path" ] || set -- "$@" "$backup_path"
        done
        [ "$#" -eq 0 ] || tar -czf "$FULL_BACKUP_DIR/config.tar.gz" -C / "$@" || exit 1
        # Preserve managed UCI configs even when APK removes an unmodified
        # conffile. Restore before the new package's migration/postinst runs.
        mkdir "$TMP_DIR/suite-configs" || exit 1
        for config_name in anticheburnet anticheburnet_xray anticheburnet_awg sing-box; do
            [ ! -f "/etc/config/$config_name" ] ||
                cp -p "/etc/config/$config_name" "$TMP_DIR/suite-configs/$config_name" || exit 1
        done
    ) || fail "Failed to back up configuration; packages were not removed"
    msg "Configuration backup: $FULL_BACKUP_DIR"
    [ -z "$FULL_REMOVE_PACKAGES" ] || msg "Replacing packages: $FULL_REMOVE_PACKAGES"
}

restore_full_suite_configuration() {
    for config_name in anticheburnet anticheburnet_xray anticheburnet_awg sing-box; do
        [ ! -f "$TMP_DIR/suite-configs/$config_name" ] ||
            cp -p "$TMP_DIR/suite-configs/$config_name" "/etc/config/$config_name" ||
            fail "Failed to restore $config_name; backup: $FULL_BACKUP_DIR"
    done
}

check_uninstall_system() {
    [ -f /etc/openwrt_release ] || fail "This uninstaller supports OpenWrt only"
    [ "$PKG_IS_APK" -eq 1 ] || fail "Suite uninstallation requires the OpenWrt apk package manager"
    command_exists ucode || fail "ucode is required to restore DNS before uninstalling"
    ucode -e 'require("fs"); require("uci");' >/dev/null 2>&1 ||
        fail "ucode-mod-fs and ucode-mod-uci are required to restore DNS before uninstalling"
}

uninstall_full_suite() {
    check_uninstall_system
    FULL_REMOVE_PACKAGES="$(install_json_ucode installer-uninstall-plan)" ||
        fail "Failed to plan uninstallation; installed services were not stopped"
    if [ -z "$FULL_REMOVE_PACKAGES" ]; then
        msg "AnticheburNET packages are already absent"
        return 0
    fi
    backup_full_suite_configuration
    FULL_REPLACEMENT_STARTED=1
    ANTICHEBURNET_INSTALLER_REMOVE_PACKAGES="$FULL_REMOVE_PACKAGES" \
        install_json_ucode installer-uninstall-suite || fail "Failed to uninstall AnticheburNET; backup: $FULL_BACKUP_DIR"
    FULL_INSTALL_COMPLETE=1
    msg "AnticheburNET uninstalled. Configuration backup: $FULL_BACKUP_DIR"
}

installer_is_ru() {
    [ "$INSTALLER_LANG" = "ru" ]
}

installer_text() {
    key="$1"

    if installer_is_ru; then
        case "$key" in
            yes) printf '%s\n' "Да" ;;
            no) printf '%s\n' "Нет" ;;
            select) printf '%s\n' "Выберите номер" ;;
            invalid_choice) printf '%s\n' "Введите номер из списка." ;;
            sing_box_prompt) printf '%s\n' "Какую сборку singbox ставить?" ;;
            sing_box_stable) printf '%s\n' "singbox stable" ;;
            sing_box_extended) printf '%s\n' "singbox extended (если нужен xhttp)" ;;
            sing_box_skip_msg) printf '%s\n' "Пропускаю установку sing-box." ;;
            *) printf '%s\n' "$key" ;;
        esac
        return 0
    fi

    case "$key" in
        yes) printf '%s\n' "Yes" ;;
        no) printf '%s\n' "No" ;;
        select) printf '%s\n' "Select a number" ;;
        invalid_choice) printf '%s\n' "Enter a number from the list." ;;
        sing_box_prompt) printf '%s\n' "Which singbox build should be installed?" ;;
        sing_box_stable) printf '%s\n' "singbox stable" ;;
        sing_box_extended) printf '%s\n' "singbox extended (if xhttp is needed)" ;;
        sing_box_skip_msg) printf '%s\n' "Skipping sing-box installation." ;;
        *) printf '%s\n' "$key" ;;
    esac
}

numbered_yes_no_prompt() {
    prompt_text="$1"
    answer=""

    if [ ! -t 0 ]; then
        msg "$prompt_text: 1 ($(installer_text yes), non-interactive)"
        return 0
    fi

    while :; do
        printf '\n%s\n' "$prompt_text"
        printf '  1) %s\n' "$(installer_text yes)"
        printf '  2) %s\n' "$(installer_text no)"
        printf '%s [2]: ' "$(installer_text select)"
        read -r answer || return 1

        case "$answer" in
            1)
                return 0
                ;;
            2|"")
                return 1
                ;;
            *)
                warn "$(installer_text invalid_choice)"
                ;;
        esac
    done
}

fetch_github_latest_release_json() {
    owner="$1"
    repo="$2"
    response=""
    message=""
    url="https://api.github.com/repos/${owner}/${repo}/releases/latest"

    response="$(http_get "$url" 2>/dev/null || true)"
    [ -n "$response" ] || fail "Failed to query GitHub latest release metadata for ${owner}/${repo}"

    message="$(printf '%s' "$response" | install_json_ucode github-message 2>/dev/null)" ||
        fail "GitHub returned an invalid latest release response for ${owner}/${repo}"
    case "$message" in
        *"API rate limit"*|*"rate limit exceeded"*)
            fail "GitHub API rate limit reached. Try again later."
            ;;
        "Not Found")
            fail "No published latest release found for ${owner}/${repo}"
            ;;
    esac

    printf '%s' "$response"
}

resolve_anticheburnet_release() {
    asset_ext="ipk"

    [ "$PKG_IS_APK" -eq 1 ] && asset_ext="apk"

    ANTICHEBURNET_RELEASE_JSON="$(fetch_github_latest_release_json "$REPO_OWNER" "$REPO_NAME")"
    ANTICHEBURNET_RELEASE_TAG="$(printf '%s' "$ANTICHEBURNET_RELEASE_JSON" | install_json_ucode release-tag 2>/dev/null)"
    [ -n "$ANTICHEBURNET_RELEASE_TAG" ] || fail "Failed to detect the AnticheburNET release tag"

    ANTICHEBURNET_BACKEND_URL="$(printf '%s' "$ANTICHEBURNET_RELEASE_JSON" | install_json_ucode release-asset-url backend "$asset_ext" 2>/dev/null)"
    [ -n "$ANTICHEBURNET_BACKEND_URL" ] || fail "The AnticheburNET release does not contain a anticheburnet .$asset_ext package"

    ANTICHEBURNET_APP_URL="$(printf '%s' "$ANTICHEBURNET_RELEASE_JSON" | install_json_ucode release-asset-url app "$asset_ext" 2>/dev/null)"
    [ -n "$ANTICHEBURNET_APP_URL" ] || fail "The AnticheburNET release does not contain a luci-app-anticheburnet .$asset_ext package"

    ANTICHEBURNET_BACKEND_NAME="$(basename "$ANTICHEBURNET_BACKEND_URL")"
    ANTICHEBURNET_APP_NAME="$(basename "$ANTICHEBURNET_APP_URL")"
    ANTICHEBURNET_PACKAGE_VERSION="$(printf '%s\n' "$ANTICHEBURNET_BACKEND_NAME" | sed 's/^anticheburnet_//;s/\.ipk$//;s/\.apk$//')"

    ANTICHEBURNET_I18N_URL=""
    ANTICHEBURNET_I18N_NAME=""

    if [ "$ANTICHEBURNET_I18N_REQUESTED" -eq 1 ]; then
        ANTICHEBURNET_I18N_URL="$(printf '%s' "$ANTICHEBURNET_RELEASE_JSON" | install_json_ucode release-asset-url i18n "$asset_ext" 2>/dev/null)"
        [ -n "$ANTICHEBURNET_I18N_URL" ] || fail "The AnticheburNET release does not contain a luci-i18n-anticheburnet-ru .$asset_ext package"
        ANTICHEBURNET_I18N_NAME="$(basename "$ANTICHEBURNET_I18N_URL")"
    fi
}

sing_box_is_present() {
    command_exists sing-box ||
        pkg_is_installed "sing-box" ||
        pkg_is_installed "sing-box-tiny" ||
        pkg_is_installed "sing-box-extended"
}

select_sing_box_installation() {
    answer=""
    default_choice=1

    if [ "$ANTICHEBURNET_LEGACY_DETECTED" -eq 1 ] &&
        [ -r /etc/init.d/sing-box ] &&
        grep -Fq 'managed sing-box service for binary variants' /etc/init.d/sing-box; then
        SING_BOX_INSTALL_VARIANT="extended-compressed"
        msg "The legacy binary-managed sing-box variant will be reinstalled for AnticheburNET"
        return 0
    fi

    if sing_box_is_present; then
        SING_BOX_INSTALL_VARIANT=""
        return 0
    fi

    if [ ! -t 0 ]; then
        SING_BOX_INSTALL_VARIANT="stable"
        msg "$(installer_text sing_box_prompt): $default_choice ($(installer_text sing_box_stable), non-interactive)"
        return 0
    fi

    while :; do
        printf '\n%s\n' "$(installer_text sing_box_prompt)"
        printf '  1) %s\n' "$(installer_text sing_box_stable)"
        printf '  2) %s\n' "$(installer_text sing_box_extended)"
        printf '%s [%s]: ' "$(installer_text select)" "$default_choice"
        read -r answer || return 1
        [ -n "$answer" ] || answer="$default_choice"

        if [ "$answer" = "1" ]; then
            SING_BOX_INSTALL_VARIANT="stable"
            return 0
        fi
        if [ "$answer" = "2" ]; then
            SING_BOX_INSTALL_VARIANT="extended"
            return 0
        fi

        warn "$(installer_text invalid_choice)"
    done
}

install_selected_sing_box() {
    action=""
    output_file="$TMP_DIR/sing-box-component-action.json"

    case "$SING_BOX_INSTALL_VARIANT" in
        "")
            msg "$(installer_text sing_box_skip_msg)"
            return 0
            ;;
        stable)
            action="install_stable"
            ;;
        extended)
            action="install_extended"
            ;;
        extended-compressed)
            action="install_extended_compressed"
            ;;
        *)
            fail "Unknown sing-box installation variant: $SING_BOX_INSTALL_VARIANT"
            ;;
    esac

    [ -x /usr/bin/anticheburnet ] || fail "anticheburnet backend must be installed before sing-box component action"
    msg "Installing selected sing-box variant through AnticheburNET ucode backend"
    if ! /usr/bin/anticheburnet component_action sing_box "$action" >"$output_file" 2>&1; then
        cat "$output_file" >&2 2>/dev/null || true
        fail "Failed to install selected sing-box variant"
    fi
}

cleanup_legacy_installation() {
    state_file="$TMP_DIR/install-state.env"

    install_json_ucode installer-cleanup-legacy >"$state_file" ||
        fail "Failed to prepare the system before AnticheburNET package installation"

    # shellcheck disable=SC1090
    . "$state_file"
}

detect_legacy_installation() {
    ANTICHEBURNET_LEGACY_DETECTED=0
    LEGACY_CONFIG_BACKUP=""

    if ! pkg_is_installed "$LEGACY_BACKEND_PACKAGE"; then
        legacy_config_present=0
        for legacy_config_path in \
            "/etc/config/$LEGACY_BACKEND_PACKAGE" \
            "/etc/config/$LEGACY_CONFIG_PACKAGE_ALT"; do
            if [ -r "$legacy_config_path" ]; then
                legacy_config_present=1
                break
            fi
        done
        [ "$legacy_config_present" -eq 1 ] || return 0
    fi

    ANTICHEBURNET_LEGACY_DETECTED=1
    for legacy_config_path in \
        "/etc/config/$LEGACY_BACKEND_PACKAGE" \
        "/etc/config/$LEGACY_CONFIG_PACKAGE_ALT"; do
        if [ -r "$legacy_config_path" ]; then
            LEGACY_CONFIG_BACKUP="$TMP_DIR/legacy-config.backup"
            cp "$legacy_config_path" "$LEGACY_CONFIG_BACKUP" ||
                fail "Failed to back up the legacy configuration"
            break
        fi
    done

    msg "Legacy installation detected; its packages will be removed and its configuration will be upgraded"
}

decide_i18n_installation() {
    ANTICHEBURNET_I18N_REQUESTED=0
    # Keep an existing translation up to date without overriding the choice.
    if installer_is_ru || pkg_is_installed "luci-i18n-anticheburnet-ru" ||
        { [ "$ANTICHEBURNET_LEGACY_DETECTED" -eq 1 ] &&
          pkg_is_installed "luci-i18n-${LEGACY_BACKEND_PACKAGE}-ru"; }; then
        ANTICHEBURNET_I18N_REQUESTED=1
    fi
}

download_anticheburnet_packages() {
    ANTICHEBURNET_BACKEND_FILE="$TMP_DIR/$ANTICHEBURNET_BACKEND_NAME"
    ANTICHEBURNET_APP_FILE="$TMP_DIR/$ANTICHEBURNET_APP_NAME"
    ANTICHEBURNET_I18N_FILE=""

    download_with_retry "$ANTICHEBURNET_BACKEND_URL" "$ANTICHEBURNET_BACKEND_FILE" "$ANTICHEBURNET_BACKEND_NAME" || fail "Failed to download $ANTICHEBURNET_BACKEND_NAME"
    download_with_retry "$ANTICHEBURNET_APP_URL" "$ANTICHEBURNET_APP_FILE" "$ANTICHEBURNET_APP_NAME" || fail "Failed to download $ANTICHEBURNET_APP_NAME"

    if [ -n "$ANTICHEBURNET_I18N_URL" ]; then
        ANTICHEBURNET_I18N_FILE="$TMP_DIR/$ANTICHEBURNET_I18N_NAME"
        download_with_retry "$ANTICHEBURNET_I18N_URL" "$ANTICHEBURNET_I18N_FILE" "$ANTICHEBURNET_I18N_NAME" || fail "Failed to download $ANTICHEBURNET_I18N_NAME"
    fi
}

install_backend_package() {
    pkg_install_files "$ANTICHEBURNET_BACKEND_FILE" || fail "anticheburnet installation failed"
}

migrate_legacy_configuration() {
    [ "$ANTICHEBURNET_LEGACY_DETECTED" -eq 1 ] || return 0

    if [ -n "$LEGACY_CONFIG_BACKUP" ]; then
        cp "$LEGACY_CONFIG_BACKUP" /etc/config/anticheburnet ||
            fail "Failed to restore the legacy configuration for migration"
        chmod 0644 /etc/config/anticheburnet ||
            fail "Failed to set permissions on the AnticheburNET configuration"

        msg "Migrating the legacy configuration to AnticheburNET"
        if ! ANTICHEBURNET_CONFIG_NAME="anticheburnet" \
            ANTICHEBURNET_LIB="/usr/lib/anticheburnet" \
            ucode -L /usr/lib/anticheburnet /usr/lib/anticheburnet/config/migration.uc migrate-podkop; then
            cp "$LEGACY_CONFIG_BACKUP" /etc/config/anticheburnet 2>/dev/null || true
            fail "Legacy configuration migration failed; the original configuration was restored"
        fi
    else
        warn "The legacy package had no readable configuration; AnticheburNET defaults will be used"
    fi

    install_json_ucode installer-finalize-legacy ||
        fail "Failed to remove legacy configuration and cache files after migration"
}

install_ui_packages() {
    pkg_install_files "$ANTICHEBURNET_APP_FILE" || fail "luci-app-anticheburnet installation failed"

    if [ -n "$ANTICHEBURNET_I18N_FILE" ]; then
        pkg_install_files "$ANTICHEBURNET_I18N_FILE" || fail "luci-i18n-anticheburnet-ru installation failed"
    fi
}

post_install() {
    ANTICHEBURNET_INSTALLER_LANG="$INSTALLER_LANG" \
    ANTICHEBURNET_WAS_ENABLED="$ANTICHEBURNET_WAS_ENABLED" ANTICHEBURNET_WAS_RUNNING="$ANTICHEBURNET_WAS_RUNNING" \
        install_json_ucode installer-post-install ||
        fail "Failed to complete AnticheburNET post-install actions"
}

main() {
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    parse_args "$@"
    check_root
    select_install_mode
    [ "$INSTALL_MODE" = "uninstall" ] || select_install_language
    init_tmp_dir
    if [ "$INSTALL_MODE" = "uninstall" ]; then
        uninstall_full_suite
        return
    fi
    detect_fetcher
    sync_time
    check_system

    if [ "$INSTALL_MODE" = "full" ]; then
        install_full_suite
        return
    fi

    detect_legacy_installation
    decide_i18n_installation
    select_sing_box_installation

    pkg_list_update || fail "Failed to update package lists"
    ensure_bootstrap_ucode_runtime

    resolve_anticheburnet_release
    download_anticheburnet_packages

    cleanup_legacy_installation
    install_backend_package
    migrate_legacy_configuration
    install_ui_packages
    install_selected_sing_box
    post_install

    msg "AnticheburNET $ANTICHEBURNET_PACKAGE_VERSION has been installed successfully"
    msg "Source release: ${REPO_OWNER}/${REPO_NAME}@${ANTICHEBURNET_RELEASE_TAG}"
    msg "AnticheburNET autostart enabled; service startup requested. Open LuCI to review your connections and routing settings."
}

main "$@"

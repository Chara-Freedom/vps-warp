#!/bin/bash

# ==============================================================================
#  VPS-WARP PRO (Xray Edition) - Ultimate Production Installer (v5.8)
# ==============================================================================
#
#  Deliberately NOT using `set -euo pipefail`: the flow depends on many probes
#  failing quietly (`systemctl disable ... || true`, `command -v`, optional
#  cleanups). Errors that matter are handled explicitly via fail().
# ==============================================================================

APP_DIR="/opt/vps-warp"
SCRIPT_LANG="en"

# Bump on every release, together with the version in the header at the top of
# this file. Used by `vps-warp update` for version comparison.
SCRIPT_VERSION="5.8"

# Persistent state dir — NOT wiped by the cleanup step. Holds installed version,
# the wgcf working directory and the watchdog's backoff state.
STATE_DIR="/etc/vps-warp"
VERSION_FILE="${STATE_DIR}/version"
LICENSE_FILE="${STATE_DIR}/license"
WGCF_DIR="${STATE_DIR}/wgcf"
WATCHDOG_STATE="${STATE_DIR}/watchdog.state"
# Marker: the egress country check is ON (installer flag --egress-check; off
# by default since 5.7). Read at run time by the watchdog and the CLI, so
# creating or removing it by hand takes effect without a reinstall. Up to 5.6
# the check was on by default and the marker meant the opposite; the installer
# removes that old one (EGRESS_OFF_LEGACY).
EGRESS_ON_FILE="${STATE_DIR}/egress-check"
EGRESS_OFF_LEGACY="${STATE_DIR}/no-egress-check"
# Number of WARP accounts (installer flag --accounts N). Kept here because
# `vps-warp update` re-runs this script with no arguments. There is no upper
# bound (since 5.6): the 10 of 5.0–5.5 had no measurement behind it, and a
# loaded server can need more — see the note on measurements in the
# watchdog for what grows with the number.
ACCOUNTS_FILE="${STATE_DIR}/accounts"
# Marker: IPv6 through WARP is off (installer flag --no-ipv6). Read by the
# installer only — the interface config changes, so it takes a reinstall.
NO_IPV6_FILE="${STATE_DIR}/no-ipv6"
# Packages this installer added to the system, one per line, so that
# `vps-warp uninstall` can remove exactly them (see install_deps).
PKG_FILE="${STATE_DIR}/packages"

# Routing knobs. WARP_FWMARK must match what Xray marks its packets with
# (sockopt.mark), otherwise the ip rule below never matches and traffic
# silently leaves the box unencapsulated.
WARP_IFACE="warp"
WARP_FWMARK=255
WARP_TABLE=51820
WARP_MTU=1280
WARP_MSS=$((WARP_MTU - 40))
WARP_MSS6=$((WARP_MTU - 60))

# Several accounts (--accounts N). Cloudflare limits how many new connections
# one WARP device accepts: past that it stops answering SYNs, and a second
# account on the same server, endpoint and egress address is answered at once.
# So account k gets its own interface (warp, warp2, ...), and the default route
# of $WARP_TABLE becomes a multipath route over all of them: the kernel pins
# every connection to one interface by a hash of its addresses and ports. The
# route and the fwmark rule are built by ROUTES_HELPER from each interface's
# PostUp / PreDown — PreDown, because deleting an interface that a multipath
# route points at makes the kernel drop the whole route. The watchdog takes a
# dead interface out of the route by putting a marker into DRAIN_DIR.
ROUTES_HELPER="${APP_DIR}/routes.sh"
# Runs ROUTES_HELPER at boot, before the network: see where it is written.
GUARD_UNIT="/etc/systemd/system/vps-warp-guard.service"
DRAIN_DIR="/run/vps-warp"
MP_SYSCTL_FILE="/etc/sysctl.d/99-vps-warp-multipath.conf"

# The accounts' ListenPorts are reserved in the kernel
# (net.ipv4.ip_local_reserved_ports), so that no outgoing connection is ever
# given one as its local port. The kernel hands out ports from
# net.ipv4.ip_local_port_range (32768–60999 by default) to outgoing sockets;
# when an account's port lies in that range, such a socket can hold it at the
# moment the interface binds it — at install or at any restart — and the
# interface fails with "Address already in use" (5.4.1 on a busy exit, a new
# account's port). PORTS_FILE lists the ports we added, so that a later run or
# `vps-warp uninstall` takes back exactly ours: the kernel value is shared with
# other software, and its reservations stay.
PORTS_SYSCTL_FILE="/etc/sysctl.d/99-vps-warp-ports.conf"
PORTS_FILE="${STATE_DIR}/reserved-ports"

# Our own nftables table, loaded by every interface's PreUp from NFT_FILE and
# dropped when the last interface goes down. It holds two things:
#
# 1. The TCP MSS clamp on SYNs leaving through the WARP interfaces (MTU 1280).
#    Up to 5.3 this was an iptables rule in `mangle POSTROUTING`; with the
#    nf_tables backend iptables created the `mangle` tables for it and never
#    removed them, and it made iptables a dependency.
#
# 2. The Cloudflare client_id. The WARP API gives every device a 3-byte
#    client_id, and the official client puts it into the three reserved bytes
#    of every WireGuard message header. Most Cloudflare locations answer
#    without it, but not all: from Tallinn (TLL) a device that sends zeros
#    there gets no reply at all, handshake or data, on every endpoint — and
#    Cloudflare's replies carry the client_id back. Kernel WireGuard always
#    sends zeros and drops messages whose reserved bytes are not zero, so the
#    table writes the client_id into the outgoing messages of each account and
#    zeroes it in the incoming ones. The rules match the account's ListenPort,
#    which is pinned (see build_conf), so an endpoint rotation never misses
#    them. Only IPv4: every endpoint of the pool is IPv4, and zeroing the UDP
#    checksum of an incoming message — needed because the bytes change after
#    the NIC verified it — is allowed only in IPv4. The outgoing checksum is
#    left alone: WireGuard sends its packets with the checksum still to be
#    computed (CHECKSUM_PARTIAL), so the NIC or the kernel computes it over
#    the bytes as they leave, client_id included.
NFT_TABLE="vps_warp"
NFT_FILE="${APP_DIR}/vps-warp.nft"
# Where the client_id comes from: the device record in the WARP API, the same
# API wgcf talks to (version and client headers as in wgcf 2.3).
CF_API="https://api.cloudflareclient.com/v0a5641"
CF_API_UA="1.1.1.1/6.38.9-5641 (Android 16.0.0)"
CF_API_CLIENT="a-6.38.9-5641"

# Endpoint pool (TSPU/DPI evasion: what matters is entropy, not the lowest RTT).
CF_SUBNETS=("188.114.96" "188.114.97")
CF_PORTS=(2408 500 4500 1701)

# How many endpoint re-rolls the installer tries to bring the egress country
# in line with the server's (see cf_country). The watchdog keeps
# trying afterwards, so this only bounds the install time.
GEO_TRIES=10

# Self-update source of truth. MUST point at YOUR repo — `vps-warp update`
# downloads and runs this as root.
RAW_URL="https://raw.githubusercontent.com/Chara-Freedom/vps-warp/main/warp_install.sh"

# Persist WARP+ license to disk (0600) so `vps-warp update` keeps it without
# re-entry. OFF by default: on a seized/compromised node the plaintext key is
# an extra leak point. Set to 1 only if you accept that trade-off.
PERSIST_LICENSE=0

# --- Colors & Styling ---
C_RST="\e[0m"
C_BLD="\e[1m"
C_CYN="\e[36m"
C_GRN="\e[32m"
C_YLW="\e[33m"
C_RED="\e[31m"
C_GRY="\e[90m"

# --- Helpers ---
function step()  { echo -e "\n${C_CYN}▶${C_RST} ${C_BLD}$1${C_RST}"; }
function done_() { echo -e "  ${C_GRN}✔${C_RST} ${C_GRY}$1${C_RST}"; }
function fail()  { echo -e "\n  ${C_RED}✖ Error:${C_RST} $1\n"; exit 1; }
function warn()  { echo -e "  ${C_YLW}⚠${C_RST} ${C_YLW}$1${C_RST}"; }

# Read a single line, preferring the controlling terminal so `curl ... | bash`
# (where stdin is the pipe) can still prompt. `[[ -e /dev/tty ]]` is not enough:
# the device node exists even with no controlling tty (setsid/cron/systemd),
# where opening it fails. So actually probe that /dev/tty is openable; otherwise
# fall back to stdin. Returns read's exit status so callers can detect EOF and
# bail instead of spinning (see select_language).
function ask() {
    local __var="$1" __prompt="$2" __reply __rc
    if { true </dev/tty; } 2>/dev/null; then
        read -r -p "$__prompt" __reply </dev/tty; __rc=$?
    else
        read -r -p "$__prompt" __reply; __rc=$?
    fi
    printf -v "$__var" '%s' "$__reply"
    return $__rc
}

function print_logo() {
    clear
    echo -e "${C_CYN}"
    echo '  ██╗    ██╗ █████╗ ██████╗ ██████╗ '
    echo '  ██║    ██║██╔══██╗██╔══██╗██╔══██╗'
    echo '  ██║ █╗ ██║███████║██████╔╝██████╔╝'
    echo '  ██║███╗██║██╔══██║██╔══██╗██╔═══╝ '
    echo '  ╚███╔███╔╝██║  ██║██║  ██║██║     '
    echo '   ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     '
    echo -e "${C_GRN}    P R O   E D I T I O N  (Xray)   ${C_RST}"
    echo -e "${C_GRY}  ─────────────── v${SCRIPT_VERSION} ───────────${C_RST}\n"
}

# --- Language Selection ---
function select_language {
    print_logo
    echo -e "  🌍 ${C_BLD}Choose language / Выберите язык:${C_RST}"
    echo -e "     ${C_CYN}[1]${C_RST} English"
    echo -e "     ${C_CYN}[2]${C_RST} Русский\n"

    while true; do
        # On EOF / no controlling tty (e.g. a non-interactive `vps-warp update`
        # re-run) fall back to English rather than busy-looping the prompt.
        ask choice "  > " || { SCRIPT_LANG="en"; break; }
        # shellcheck disable=SC2154  # `choice` is set indirectly by ask() via printf -v
        case $choice in
            1) SCRIPT_LANG="en"; break ;;
            2) SCRIPT_LANG="ru"; break ;;
            *) warn "Please enter 1 or 2" ;;
        esac
    done
}

function t() {
    local key="$1"
    if [[ "$SCRIPT_LANG" == "ru" ]]; then
        case "$key" in
            "root_req") echo "Требуются права root (sudo)" ;;
            "clean") echo "Очистка старых версий..." ;;
            "clean_ok") echo "Система очищена" ;;
            "deps") echo "Установка зависимостей (WireGuard, nftables, ping)..." ;;
            "deps_ok") echo "Зависимости установлены" ;;
            "deps_err") echo "Ошибка установки зависимостей" ;;
            "no_curl") echo "Нужен curl: им пользуются установщик, watchdog и vps-warp update. Установите curl и повторите" ;;
            "no_pm") echo "Не найден поддерживаемый пакетный менеджер (apt/dnf/yum/zypper/pacman/apk/emerge)" ;;
            "no_systemd") echo "systemd не обнаружен — автозапуск туннеля и watchdog работать не будут (нужен ручной запуск/другой init)" ;;
            "wgcf") echo "Загрузка ядра wgcf..." ;;
            "wgcf_ok") echo "Ядро установлено" ;;
            "wgcf_resolve_err") echo "Не удалось узнать последнюю версию wgcf: GitHub не ответил. Текущая установка WARP не тронута, попробуйте позже." ;;
            "reg") echo "Регистрация в сети Cloudflare..." ;;
            "reg_ok") echo "Профиль готов" ;;
            "reg_wait") echo "Cloudflare отклонил регистрацию (ограничение частоты), повтор через" ;;
            "reg_err") echo "Регистрация не удалась: Cloudflare отклонил запросы (rate-limit или блокировка IP хостинга). Попробуйте позже или с другого IP." ;;
            "cid_ok") echo "client_id устройства:" ;;
            "cid_err") echo "Не удалось получить client_id у Cloudflare — без него туннель работает не во всех локациях Cloudflare; повторная установка или vps-warp update попробуют снова" ;;
            "nft_err") echo "nftables не принял таблицу vps-warp, на сервере ничего не изменено:" ;;
            "plus_ask") echo "🔑 Введите ключ WARP+ (или нажмите Enter для бесплатной версии):" ;;
            "plus_keep_hint") echo "(Enter — оставить сохранённый ключ)" ;;
            "plus_apply") echo "Активация WARP+..." ;;
            "plus_ok") echo "Лицензия активирована!" ;;
            "plus_err") echo "Ошибка ключа, используем базовый тариф." ;;
            "opt") echo "Глубокая оптимизация Xray (MTU, MSS Clamping, IPv4)..." ;;
            "rp_ok") echo "rp_filter не строгий — обратный трафик WARP пройдёт" ;;
            "rp_fixed") echo "rp_filter переведён из strict в loose и закреплён:" ;;
            "opt_ok") echo "Сетевой стек настроен" ;;
            "start") echo "Запуск туннеля..." ;;
            "start_ok") echo "Интерфейс поднят" ;;
            "start_err") echo "Не удалось поднять интерфейс. Смотрите: journalctl -u" ;;
            "start_some_err") echo "Не поднялись:" ;;
            "start_some_hint") echo "Остальное установлено, watchdog будет перезапускать их сам; причина — journalctl -u wg-quick@<имя>" ;;
            "ports_ok") echo "Порты аккаунтов зарезервированы в ядре, исходящие соединения их не займут:" ;;
            "ports_warn") echo "Не удалось зарезервировать порты аккаунтов в ядре (net.ipv4.ip_local_reserved_ports); новые порты выбраны ниже диапазона исходящих" ;;
            "handshake") echo "Ожидание ответа сети (Handshake)..." ;;
            "hs_ok") echo "Соединение установлено! Задержка:" ;;
            "geo") echo "Проверка страны выхода WARP..." ;;
            "geo_ok") echo "Страна выхода совпадает со страной сервера:" ;;
            "geo_rerolls") echo "перебросов endpoint:" ;;
            "tuple_kept") echo "Порт и endpoint сохранены, выход прежний:" ;;
            "tuple_new") echo "Порт и endpoint:" ;;
            "geo_skip") echo "Не удалось определить страну сервера или выхода — проверка пропущена, её повторит watchdog" ;;
            "geo_fail") echo "Страна выхода не совпала со страной сервера (выход / сервер), watchdog продолжит попытки:" ;;
            "geo_off") echo "Проверка выключена (так по умолчанию), включить: --egress-check" ;;
            "v6_on") echo "IPv6 через WARP включён (выключить: --no-ipv6)" ;;
            "v6_off") echo "IPv6 через WARP выключен (--no-ipv6), включить: --ipv6" ;;
            "v6_kernel") echo "IPv6 в ядре выключен (disable_ipv6) — WARP только по IPv4" ;;
            "watchdog") echo "Установка Smart Watchdog (Systemd)..." ;;
            "watchdog_ok") echo "Watchdog активирован" ;;
            "finish") echo "Установка завершена!" ;;
            "help") echo "Используйте команду vps-warp для управления" ;;
            *) echo "$key" ;;
        esac
    else
        case "$key" in
            "root_req") echo "Root privileges required (sudo)" ;;
            "clean") echo "Cleaning up old versions..." ;;
            "clean_ok") echo "System cleaned" ;;
            "deps") echo "Installing dependencies (WireGuard, nftables, ping)..." ;;
            "deps_ok") echo "Dependencies installed" ;;
            "deps_err") echo "Dependency installation failed" ;;
            "no_curl") echo "curl is required: the installer, the watchdog and vps-warp update use it. Install curl and retry" ;;
            "no_pm") echo "No supported package manager found (apt/dnf/yum/zypper/pacman/apk/emerge)" ;;
            "no_systemd") echo "systemd not detected — tunnel autostart and watchdog will not work (manual start / other init needed)" ;;
            "wgcf") echo "Downloading wgcf core..." ;;
            "wgcf_ok") echo "Core installed" ;;
            "wgcf_resolve_err") echo "Could not resolve the latest wgcf version: GitHub did not answer. The current WARP setup is untouched; retry later." ;;
            "reg") echo "Registering Cloudflare account..." ;;
            "reg_ok") echo "Profile ready" ;;
            "reg_wait") echo "Cloudflare refused the registration (rate limit), retrying in" ;;
            "reg_err") echo "Registration failed: Cloudflare rejected the requests (rate limit or host IP block). Retry later or from another IP." ;;
            "cid_ok") echo "Device client_id:" ;;
            "cid_err") echo "Could not get the client_id from Cloudflare — without it the tunnel works only where Cloudflare does not require it; a reinstall or vps-warp update retries" ;;
            "nft_err") echo "nftables rejected the vps-warp table, nothing on the server was changed:" ;;
            "plus_ask") echo "🔑 Enter WARP+ key (or press Enter for free tier):" ;;
            "plus_keep_hint") echo "(Enter — keep the saved key)" ;;
            "plus_apply") echo "Activating WARP+..." ;;
            "plus_ok") echo "License activated!" ;;
            "plus_err") echo "Key error, using free tier." ;;
            "opt") echo "Deep Xray Optimization (MTU, MSS Clamping, IPv4)..." ;;
            "rp_ok") echo "rp_filter is not strict — WARP return traffic will pass" ;;
            "rp_fixed") echo "rp_filter lowered from strict to loose and persisted:" ;;
            "opt_ok") echo "Network stack optimized" ;;
            "start") echo "Starting tunnel..." ;;
            "start_ok") echo "Interface is up" ;;
            "start_err") echo "Interface failed to come up. See: journalctl -u" ;;
            "start_some_err") echo "Failed to come up:" ;;
            "start_some_hint") echo "Everything else is installed, and the watchdog will keep restarting them; the reason: journalctl -u wg-quick@<name>" ;;
            "ports_ok") echo "Account ports reserved in the kernel, outgoing connections won't take them:" ;;
            "ports_warn") echo "Could not reserve the account ports in the kernel (net.ipv4.ip_local_reserved_ports); new ports are picked below the outgoing range" ;;
            "handshake") echo "Waiting for network handshake..." ;;
            "hs_ok") echo "Connection established! Latency:" ;;
            "geo") echo "Checking WARP egress country..." ;;
            "geo_ok") echo "Egress country matches the server:" ;;
            "geo_rerolls") echo "endpoint re-rolls:" ;;
            "tuple_kept") echo "Port and endpoint kept, the exit stays the same:" ;;
            "tuple_new") echo "Port and endpoint:" ;;
            "geo_skip") echo "Could not determine the server or egress country — check skipped, the watchdog will retry it" ;;
            "geo_fail") echo "Egress country does not match the server (egress / server), the watchdog will keep trying:" ;;
            "geo_off") echo "Check is off (the default), turn it on with --egress-check" ;;
            "v6_on") echo "IPv6 through WARP is on (turn off: --no-ipv6)" ;;
            "v6_off") echo "IPv6 through WARP is off (--no-ipv6), turn it on with --ipv6" ;;
            "v6_kernel") echo "IPv6 is disabled in the kernel (disable_ipv6) — WARP stays IPv4-only" ;;
            "watchdog") echo "Installing Smart Watchdog (Systemd)..." ;;
            "watchdog_ok") echo "Watchdog activated" ;;
            "finish") echo "Installation complete!" ;;
            "help") echo "Use vps-warp command to manage" ;;
            *) echo "$key" ;;
        esac
    fi
}

# --- Dependencies (distro-agnostic) ---
# Presence is verified with `command -v` (works on any distro), so only the
# commands that are actually missing get installed — through whichever package
# manager the system ships with (apt / dnf / yum / zypper / pacman / apk / emerge).

# Echo the first supported package manager found, or return 1 if none.
function detect_pm() {
    local pm
    for pm in apt-get dnf yum zypper pacman apk emerge; do
        command -v "$pm" &>/dev/null && { echo "$pm"; return 0; }
    done
    return 1
}

# Translate a required command into the package that provides it for $pm.
function pkg_name() {
    local cmd="$1" pm="$2"
    case "$pm" in
        emerge)  # Gentoo (Portage atoms)
            case "$cmd" in
                wg-quick) echo "net-vpn/wireguard-tools" ;;
                nft)      echo "net-firewall/nftables" ;;
                ip)       echo "sys-apps/iproute2" ;;
                ping)     echo "net-misc/iputils" ;;
            esac ;;
        dnf|yum) # Fedora / RHEL family
            case "$cmd" in
                wg-quick) echo "wireguard-tools" ;;
                nft)      echo "nftables" ;;
                ip)       echo "iproute" ;;
                ping)     echo "iputils" ;;
            esac ;;
        pacman|zypper) # Arch/Manjaro, openSUSE (identical names)
            case "$cmd" in
                wg-quick) echo "wireguard-tools" ;;
                nft)      echo "nftables" ;;
                ip)       echo "iproute2" ;;
                ping)     echo "iputils" ;;
            esac ;;
        apk)     # Alpine — ping ships in its own package, busybox's lacks -m
            case "$cmd" in
                wg-quick) echo "wireguard-tools" ;;
                nft)      echo "nftables" ;;
                ip)       echo "iproute2" ;;
                ping)     echo "iputils-ping" ;;
            esac ;;
        *)       # apt-get (Debian / Ubuntu) — wireguard metapackage keeps the
                 # kernel-module fallback for older kernels, as the original did.
            case "$cmd" in
                wg-quick) echo "wireguard" ;;
                nft)      echo "nftables" ;;
                ip)       echo "iproute2" ;;
                ping)     echo "iputils-ping" ;;
            esac ;;
    esac
}

# Install the given packages quietly with the detected package manager.
function pm_install() {
    local pm="$1"; shift
    case "$pm" in
        apt-get) apt-get update -qq &>/dev/null
                 DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" &>/dev/null ;;
        dnf)     dnf install -y "$@" &>/dev/null ;;
        yum)     yum install -y "$@" &>/dev/null ;;
        # --needed skips already-present packages; these are leaf deps, so the
        # -Sy partial-upgrade caveat is low risk here.
        pacman)  pacman -Sy --needed --noconfirm "$@" &>/dev/null ;;
        zypper)  zypper --non-interactive --quiet install "$@" &>/dev/null ;;
        apk)     apk add --no-cache "$@" &>/dev/null ;;
        emerge)  emerge --quiet --noreplace "$@" &>/dev/null ;;
        *)       return 1 ;;
    esac
}

# Installed package names, one per line, sorted. Empty for a package manager
# without a quick listing (Portage): nothing is recorded there, and uninstall
# leaves its packages alone.
function pkg_list() {
    case "$1" in
        apt-get)        dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 == "ii" { print $2 }' ;;
        dnf|yum|zypper) rpm -qa --qf '%{NAME}\n' 2>/dev/null ;;
        pacman)         pacman -Qq 2>/dev/null ;;
        apk)            apk info 2>/dev/null ;;
    esac | sort -u
}

# Verify required commands and install only what is missing.
#
# `ping` is a hard requirement, not a nicety: the watchdog's health check IS a
# ping through the tunnel. Without the binary every check reports failure, so
# the watchdog rotates the endpoint and restarts wg-quick every 3 minutes
# forever on an otherwise healthy link.
#
# curl is checked, not installed: the documented way to run this script is
# `bash <(curl …)`, so it is there already; without it the script stops with
# a clear message instead of pulling it in.
#
# Every package that appears between the listings before and after the install
# — the ones asked for and whatever they pulled in — goes into PKG_FILE, and
# `vps-warp uninstall` removes exactly those. The file only grows across
# reinstalls; a package that was already on the system is never in it.
function install_deps() {
    local required=(wg-quick ip nft ping)
    local cmd pm pkg before after added
    local missing_cmds=() missing_pkgs=()

    command -v curl &>/dev/null || fail "$(t "no_curl")"
    for cmd in "${required[@]}"; do
        command -v "$cmd" &>/dev/null || missing_cmds+=("$cmd")
    done
    [[ ${#missing_cmds[@]} -eq 0 ]] && return 0   # already satisfied

    pm=$(detect_pm) || fail "$(t "no_pm")"

    for cmd in "${missing_cmds[@]}"; do
        pkg=$(pkg_name "$cmd" "$pm")
        [[ -n "$pkg" ]] && missing_pkgs+=("$pkg")
    done

    before=$(pkg_list "$pm")
    pm_install "$pm" "${missing_pkgs[@]}" || fail "$(t "deps_err") ($pm)"
    after=$(pkg_list "$pm")
    if [[ -n "$before" ]]; then
        added=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))
        if [[ -n "$added" ]]; then
            mkdir -p "$STATE_DIR"
            { cat "$PKG_FILE" 2>/dev/null; printf '%s\n' "$added"; } | sort -u > "${PKG_FILE}.new" \
                && mv -f "${PKG_FILE}.new" "$PKG_FILE"
        fi
    fi

    # Re-verify: a package manager can exit 0 and still not provide the binary
    # (wrong package name on an exotic distro, busybox-only image).
    for cmd in "${missing_cmds[@]}"; do
        command -v "$cmd" &>/dev/null || fail "$(t "deps_err") — '$cmd' still missing"
    done
}

# --- Reverse-path filter ---
# This tunnel is asymmetric by construction: Xray's marked packets leave via
# $WARP_IFACE (table $WARP_TABLE) while the box's default route stays on the
# main NIC. Decrypted replies arrive back on $WARP_IFACE carrying no fwmark, so
# the reverse-path lookup misses our `fwmark` rule, lands in the main table,
# resolves to the default route — and strict rp_filter (=1) drops them. Symptom
# is nasty precisely because nothing looks broken: handshake fresh, interface
# ACTIVE, zero traffic through the tunnel.
#
# wg-quick does not cover this for us. Its src_valid_mark=1 lives in
# add_default(), which add_route() only reaches when Table is auto/unset — with
# an explicit `Table = <number>` that branch is never taken.
#
# Xray-core >= 26.6.27 writes rp_filter itself on startup, but that fails
# inside a containerised node with read-only /proc/sys, so it cannot be relied
# on either.
#
# Loose (=2), not 0: still drops martian/unroutable sources, only permits the
# asymmetric path. Strict (=1) is the sole value we touch — an operator who
# deliberately set 0 keeps it. Effective value is max(conf.all, conf.<iface>),
# so `all` must come down too; setting just the interface is a no-op.
RP_SYSCTL_FILE="/etc/sysctl.d/99-vps-warp.conf"
function relax_rp_filter() {
    local scope cur touched=()
    for scope in all default; do
        cur=$(cat "/proc/sys/net/ipv4/conf/${scope}/rp_filter" 2>/dev/null) || continue
        [[ "$cur" == "1" ]] || continue
        sysctl -qw "net.ipv4.conf.${scope}.rp_filter=2" 2>/dev/null && touched+=("$scope")
    done

    if [[ ${#touched[@]} -eq 0 ]]; then
        rp_status="$(t "rp_ok")"
        return 0
    fi

    # Persist, or a reboot silently reinstates strict mode and the tunnel goes
    # dark with a perfectly healthy-looking handshake.
    {
        echo "# Added by vps-warp: policy-routed WARP needs a non-strict"
        echo "# reverse-path filter. Removed by 'vps-warp uninstall'."
        for scope in "${touched[@]}"; do
            echo "net.ipv4.conf.${scope}.rp_filter = 2"
        done
    } > "$RP_SYSCTL_FILE"
    chmod 644 "$RP_SYSCTL_FILE"
    rp_status="$(t "rp_fixed") (${touched[*]})"
}

# --- Egress country ---
# Cloudflare hands each WARP session to one of the machines in the nearest data
# centre, chosen by a hash of the OUTER tuple (our ip:port -> endpoint:port).
# Some of those machines egress from addresses that Cloudflare itself
# geolocates to another country: from a server in Tokyo, about half of the
# tuples came out of 104.28.x addresses labelled DE, the rest JP. The same
# tuple lands on the same machine every time; a new tuple is a new draw. The
# WARP account plays no part — one account gave JP and DE on different tuples.
#
# Hence the local port is picked ONCE, at the first install, and never changes
# afterwards: every rotation (the watchdog, `vps-warp rotate`, the re-rolls
# below) changes only the endpoint, and a reinstall or `vps-warp update` keeps
# both. With the port fixed the endpoint alone is the key to the exit: the same
# endpoint brings back the same exit, a new one is a new draw. Changing the port
# as well reaches no exit the endpoint cannot — the data centre's pool is the
# same, and 2 x 254 x 4 endpoints already outnumber its exits — it would only
# scramble every endpoint -> exit pairing seen so far. Unpinned, the kernel
# picks a fresh port on every `wg-quick up`, so each restart or reboot would
# silently move the exit.

# Two-letter country Cloudflare assigns to the source of this request. Extra
# curl arguments pick the path (`--interface warp` = through the tunnel).
# Prints nothing on any failure — callers treat empty as "unknown", never as
# a mismatch.
function cf_country() {
    curl -4 -s -m 8 "$@" https://1.1.1.1/cdn-cgi/trace 2>/dev/null \
        | awk -F= '$1 == "loc" { print $2; exit }'
}

# A random UDP port for a new account: from 20000 up to just below the range
# the kernel gives to outgoing connections (see PORTS_SYSCTL_FILE), so it does
# not depend on the reservation alone — that one may be impossible in a
# container. Checked against every UDP socket, connected ones included: `ss -l`
# lists only the unconnected, and an outgoing UDP socket is connected. `ss` may
# be missing on minimal images; then the reservation keeps the port free. With
# an unusual local port range that leaves less than 1000 ports below it, the
# old 20000–49999 is used.
function random_free_port() {
    local p lo=20000 hi=49999 eph
    eph=$(awk '{ print $1 }' /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null)
    if [[ "$eph" =~ ^[0-9]+$ ]] && (( eph - 1 < hi && eph - 1 - lo >= 1000 )); then
        hi=$(( eph - 1 ))
    fi
    for _ in {1..20}; do
        p=$(( lo + RANDOM % (hi - lo + 1) ))
        command -v ss &>/dev/null && ss -Hanu "sport = :$p" 2>/dev/null | grep -q . && continue
        break
    done
    echo "$p"
}

# Reserve the given ports (the accounts' ListenPorts) in the kernel and keep
# them reserved across reboots (see PORTS_SYSCTL_FILE). Ports we added before
# (PORTS_FILE) are taken out first, so an account that is gone frees its port;
# everything else in the shared value stays. With no arguments it only takes
# ours out. Returns 1 where the setting is read-only (some containers).
function reserve_ports() {
    local key=/proc/sys/net/ipv4/ip_local_reserved_ports tok val old=() keep=()
    [[ -w "$key" ]] || return 1
    mapfile -t old < <(grep -E '^[0-9]+$' "$PORTS_FILE" 2>/dev/null)
    for tok in $(tr ',' ' ' < "$key"); do
        [[ " ${old[*]} " == *" ${tok} "* ]] || keep+=("$tok")
    done
    val=$(printf '%s\n' "${keep[@]}" "$@" | grep . | sort -u | paste -sd, -)
    printf '%s\n' "$val" > "$key" 2>/dev/null || return 1
    mkdir -p "$STATE_DIR"
    if [[ $# -gt 0 ]]; then
        printf '%s\n' "$@" > "$PORTS_FILE"
        {
            echo "# Added by vps-warp: the WARP accounts' ports, kept out of the local ports"
            echo "# the kernel gives to outgoing connections. Removed by 'vps-warp uninstall'."
            echo "net.ipv4.ip_local_reserved_ports = ${val}"
        } > "$PORTS_SYSCTL_FILE"
        chmod 644 "$PORTS_SYSCTL_FILE"
    else
        rm -f "$PORTS_FILE" "$PORTS_SYSCTL_FILE"
    fi
}

# A random endpoint from the pool. $RANDOM instead of shuf: minimal/busybox
# images don't always ship shuf, and a silently-empty part would write a
# malformed Endpoint line.
function random_endpoint() {
    echo "${CF_SUBNETS[RANDOM % ${#CF_SUBNETS[@]}]}.$(( RANDOM % 254 + 1 )):${CF_PORTS[RANDOM % ${#CF_PORTS[@]}]}"
}

# Re-roll the exit on the LIVE interface: a random endpoint (the local port
# stays, see above), applied by dropping and re-adding the peer. Dropping the
# peer resets the session, so the next packet does a fresh handshake on the
# new tuple — traffic is back in ~0.2 s. Changing the tuple without that reset
# keeps the old session, which the new Cloudflare machine does not know:
# traffic then stalls for 5+ s until WireGuard re-handshakes on its own.
#
# Deliberately NOT `systemctl restart`: while the tunnel is down no connection
# through WARP opens (since 5.8 they are refused; before, the last PreDown took
# the fwmark rule away and marked traffic left the box unencapsulated), and
# several draws back to back trip systemd's start rate limit
# (5 starts / 10 s) and leave the unit failed — tunnel gone until a human
# steps in. The peer swap keeps the interface and the rule in place.
# The new endpoint goes into the config as well, so it survives a restart.
# The peer is re-added with the allowed IPs its config has: with IPv6 on that
# includes ::/0, and a bare 0.0.0.0/0 here cut the account's IPv6 until the
# next restart (5.1–5.2).
function reroll_endpoint() {
    local iface="$1" conf="/etc/wireguard/$1.conf" ep pub aips
    pub=$(wg show "$iface" peers 2>/dev/null | head -1)
    [[ -n "$pub" ]] || return 1
    ep=$(random_endpoint)
    aips=$(awk -F'=' '/^AllowedIPs/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$conf")
    wg set "$iface" peer "$pub" remove 2>/dev/null
    wg set "$iface" peer "$pub" endpoint "$ep" allowed-ips "${aips:-0.0.0.0/0}" persistent-keepalive 15
    sed -i "s/^Endpoint = .*/Endpoint = ${ep}/" "$conf"
}

# Per-account names. Account 1 keeps the paths every earlier version used, so
# an upgrade with one account changes nothing on disk.
function iface_of()    { [[ $1 -eq 1 ]] && echo "$WARP_IFACE"     || echo "${WARP_IFACE}$1"; }
function wgcf_dir_of() { [[ $1 -eq 1 ]] && echo "$WGCF_DIR"       || echo "${WGCF_DIR}-$1"; }
function state_of()    { [[ $1 -eq 1 ]] && echo "$WATCHDOG_STATE" || echo "${STATE_DIR}/watchdog-$(iface_of "$1").state"; }

# Remove what the iptables MSS clamp of 5.3 and older leaves behind (see
# NFT_TABLE at the top), for interfaces 1..max_k (set by the cleanup step, the
# only caller). Their PostDown deletes the rules, but a hard reboot or
# a crashed wg-quick can leave copies, so they are deleted until none is left.
# With the nf_tables backend iptables also created the `mangle` tables for
# them and never removed them; a table is dropped only when it is exactly that
# leftover — its one chain is POSTROUTING and it holds no rules.
function drop_legacy_mss() {
    local fam j i cmd mss chains
    for (( j = 1; j <= max_k; j++ )); do
        i=$(iface_of "$j")
        for cmd in "iptables $WARP_MSS" "ip6tables $WARP_MSS6"; do
            mss=${cmd#* }; cmd=${cmd% *}
            command -v "$cmd" &>/dev/null || continue
            while "$cmd" -t mangle -D POSTROUTING -o "$i" -p tcp -m tcp \
                --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
        done
    done
    command -v nft &>/dev/null || return 0
    for fam in ip ip6; do
        nft list table "$fam" mangle &>/dev/null || continue
        chains=$(nft list table "$fam" mangle | awk '$1 == "chain" { print $2 }' | sort -u | tr '\n' ' ')
        [[ "$chains" == "POSTROUTING " ]] || continue
        nft list table "$fam" mangle | grep -qvE '^[[:space:]]*(table|chain|type|policy|\}|$)' && continue
        nft delete table "$fam" mangle 2>/dev/null
    done
}

# The client_id of the account in directory $1 (see NFT_TABLE at the top) as
# six hex digits, or nothing on failure. It belongs to the device and never
# changes, so it is asked once and kept next to the account as `client_id`;
# it goes with the account when the account is re-registered. The access token
# goes to curl through its config on stdin, so it never shows in the process
# list.
function client_id_of() {
    local dir="$1" id tok cid
    cid=$(cat "$dir/client_id" 2>/dev/null)
    [[ "$cid" =~ ^[0-9a-f]{6}$ ]] && { echo "$cid"; return 0; }
    id=$(sed -n "s/^device_id *= *['\"]\(.*\)['\"] *$/\1/p" "$dir/wgcf-account.toml" 2>/dev/null)
    tok=$(sed -n "s/^access_token *= *['\"]\(.*\)['\"] *$/\1/p" "$dir/wgcf-account.toml" 2>/dev/null)
    [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$tok" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    cid=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" \
        | curl -fsS -m 15 -K - -H "User-Agent: ${CF_API_UA}" -H "CF-Client-Version: ${CF_API_CLIENT}" \
            "${CF_API}/reg/${id}" 2>/dev/null \
        | grep -oE '"client_id"[[:space:]]*:[[:space:]]*"[A-Za-z0-9+/=]+"' | head -1 \
        | sed -E 's|.*"([A-Za-z0-9+/=]+)"$|\1|' \
        | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [[ "$cid" =~ ^[0-9a-f]{6}$ ]] || return 1
    printf '%s\n' "$cid" > "$dir/client_id"
    chmod 600 "$dir/client_id"
    echo "$cid"
}

# --- Pre-flight Checks ---
[[ $EUID -ne 0 ]] && fail "$(t "root_req")"

# --- Options ---
# --egress-check turns the egress country check on (installer and watchdog),
# --no-egress-check turns it off; without either, the previous choice stands.
# It lives in STATE_DIR because `vps-warp update` re-runs this script with no
# arguments. Off by default since 5.7: a mismatch turned out to be rare and
# temporary — on a Tokyo server about half the tuples came out as DE while its
# address block was eight days old, and none of 60 three weeks later — and the
# check costs a request per account on every watchdog run. Up to 5.6 it was on
# by default, and an upgrade turns it off unless --egress-check is given.
# Off also suits setups where a different country is the very point of WARP
# (often WARP chained into WARP, mostly on Russian hosts).
#
# --accounts N (1 or more, no upper bound) sets how many WARP accounts share
# the traffic; without it the previous number stands (1 on a first install).
# Both flags are validated before anything on the box changes.
#
# --no-ipv6 keeps WARP IPv4-only, as every version before 5.1 did; --ipv6 turns
# IPv6 back on. Without either, the previous choice stands (on by default).
EGRESS_ARG=""
IPV6_ARG=""
ACCOUNTS_ARG=""
ACCOUNTS_SET=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-egress-check|--egress-check) EGRESS_ARG="$1" ;;
        --no-ipv6|--ipv6) IPV6_ARG="$1" ;;
        --accounts)   ACCOUNTS_SET=1; ACCOUNTS_ARG="${2:-}"; [[ $# -ge 2 ]] && shift ;;
        --accounts=*) ACCOUNTS_SET=1; ACCOUNTS_ARG="${1#*=}" ;;
        *) fail "Unknown option: $1 (supported: --no-egress-check, --egress-check, --no-ipv6, --ipv6, --accounts N)" ;;
    esac
    shift
done
# A positive whole number without leading zeros: bash arithmetic reads "010"
# as octal and "08" as an error.
if [[ $ACCOUNTS_SET -eq 1 ]]; then
    [[ "$ACCOUNTS_ARG" =~ ^[1-9][0-9]*$ ]] \
        || fail "--accounts takes a whole number from 1 up, got '${ACCOUNTS_ARG}'"
fi
OLD_ACCOUNTS=$(cat "$ACCOUNTS_FILE" 2>/dev/null)
[[ "$OLD_ACCOUNTS" =~ ^[1-9][0-9]*$ ]] || OLD_ACCOUNTS=1
ACCOUNTS=${ACCOUNTS_ARG:-$OLD_ACCOUNTS}
IFACES=()
for (( k = 1; k <= ACCOUNTS; k++ )); do IFACES+=("$(iface_of "$k")"); done
case "$EGRESS_ARG" in
    --egress-check)    mkdir -p "$STATE_DIR" && touch "$EGRESS_ON_FILE" ;;
    --no-egress-check) rm -f "$EGRESS_ON_FILE" ;;
esac
rm -f "$EGRESS_OFF_LEGACY"
case "$IPV6_ARG" in
    --no-ipv6) mkdir -p "$STATE_DIR" && touch "$NO_IPV6_FILE" ;;
    --ipv6)    rm -f "$NO_IPV6_FILE" ;;
esac

# IPv6 through WARP. wgcf hands every device its own IPv6 address next to the
# shared 172.16.0.2, and Cloudflare carries it fine: in our tests IPv6 lost
# nothing and matched IPv4 on speed, and it reaches IPv6-only sites, which an
# IPv4-only tunnel cannot. Google also judges the two protocols separately, so
# IPv6 can pass where IPv4 is refused. The original stripped it citing
# "blackhole routing at providers"; that never showed up, so 5.1 keeps it on.
# Off with --no-ipv6, and off when the kernel has IPv6 disabled: wg-quick
# could not even add the address there, and the interface would not come up.
USE_IPV6=1
V6_STATUS="v6_on"
if [[ -f "$NO_IPV6_FILE" ]]; then
    USE_IPV6=0; V6_STATUS="v6_off"
elif [[ ! -d /proc/sys/net/ipv6 ]] \
     || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]] \
     || [[ "$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)" == "1" ]]; then
    USE_IPV6=0; V6_STATUS="v6_kernel"
fi

# --- Start ---
select_language
print_logo

# Steps 7–9 (start/watchdog) rely on systemctl — warn upfront on non-systemd
# inits (Alpine, OpenRC Gentoo, …). `/run/systemd/system` exists only when
# systemd is the running init, so this catches more than `command -v systemctl`.
[[ -d /run/systemd/system ]] || warn "$(t "no_systemd")"

# 2. Dependencies (distro-agnostic — see install_deps)
step "📦 $(t "deps")"
install_deps
done_ "$(t "deps_ok")"

# 3. WGCF Download
# Fetches the current "latest" (auto-updates are the point; a frozen wgcf can
# break compat). No checksum verification: wgcf ships no signatures, and a hash
# pulled from the same GitHub release over the same HTTPS as the binary adds no
# real integrity guarantee — an attacker able to swap the binary swaps the hash
# too. HTTPS already covers transport MITM. The only residual risk (an upstream
# release compromise) would require pinning a known-good hash in *this* repo,
# which is deliberately not done here (it freezes wgcf). Kept from PR #2, not as
# security but as hygiene: `-f` (never land a 404/5xx page as an executable) and
# tmp + `install` (no half-written binary at the live path if curl dies).
step "⚙️  $(t "wgcf")"
LATEST_URL=$(curl -Ls -m 20 -w "%{url_effective}" -o /dev/null "https://github.com/ViRb3/wgcf/releases/latest")
WGCF_VERSION=$(basename "$LATEST_URL")
# No pinned fallback tag: this lookup and the download below both go to
# github.com over HTTPS, so whatever breaks one (a censor, a rate limit, no
# route) breaks the other too. Stopping here is harmless: the previous install
# is cleaned up only once the new config is ready (just before step 7).
[[ "$WGCF_VERSION" == v* ]] || fail "$(t "wgcf_resolve_err")"
ARCH=$(uname -m)
[[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]] && WGCF_ARCH="arm64" || WGCF_ARCH="amd64"
WGCF_DL="https://github.com/ViRb3/wgcf/releases/download/${WGCF_VERSION}/wgcf_${WGCF_VERSION#v}_linux_${WGCF_ARCH}"

WGCF_TMP=$(mktemp) || fail "mktemp failed"
curl -fsSL "$WGCF_DL" -o "$WGCF_TMP" || { rm -f "$WGCF_TMP"; fail "Download failed: $WGCF_DL"; }
install -m 0755 "$WGCF_TMP" /usr/local/bin/wgcf || { rm -f "$WGCF_TMP"; fail "Install failed"; }
rm -f "$WGCF_TMP"
done_ "$(t "wgcf_ok") (v${WGCF_VERSION#v})"

# 4. Registration (Protected from Rate Limits)
#
# Working directory is $WGCF_DIR, not $HOME: sudo's env_reset makes $HOME
# unpredictable, and a stray wgcf-account.toml in an operator's home directory
# is easy to lose track of. Existing installs are migrated in place.
#
# One working directory per account; an account that already exists is reused,
# so a reinstall or `vps-warp update` keeps every account it had. New accounts
# are registered a few seconds apart: Cloudflare rate-limits registrations.
# The limit is a short window, not a block: on a test server Cloudflare took
# seven registrations in a row 5 s apart, refused the eighth three times within
# ten seconds, and took it a minute later. So a refused registration is retried
# after growing pauses (3, 15, 30, 60 s) before the run gives up. Up to 5.5 it
# was tried three times 3 s apart, which was enough only while ten accounts
# were the most. A run that gives up has changed nothing on the box yet, and
# the accounts it did register are kept for the next run.
REG_WAITS=(3 15 30 60)
step "🛡️  $(t "reg")"
mkdir -p "$WGCF_DIR"
chmod 700 "$STATE_DIR" "$WGCF_DIR"
[[ -f "$HOME/wgcf-account.toml" && ! -f "$WGCF_DIR/wgcf-account.toml" ]] \
    && mv "$HOME/wgcf-account.toml" "$WGCF_DIR/wgcf-account.toml"

registered=0
for (( k = 1; k <= ACCOUNTS; k++ )); do
    dir=$(wgcf_dir_of "$k")
    mkdir -p "$dir" && chmod 700 "$dir"
    cd "$dir" || fail "Cannot enter $dir"
    if [[ ! -f wgcf-account.toml ]]; then
        [[ $registered -gt 0 ]] && sleep 5
        for w in "${REG_WAITS[@]}" 0; do
            timeout 40 bash -c 'yes | wgcf register' &>/dev/null && break
            [[ $w -gt 0 ]] || break
            [[ $w -ge 15 ]] && warn "$(t "reg_wait") ${w}s ($(iface_of "$k"))"
            sleep "$w"
        done
        registered=$(( registered + 1 ))
    fi
    # Distinguish "registration never succeeded" from "generate itself broke" — the
    # original reported both as the same opaque message.
    [[ -f wgcf-account.toml ]] || fail "$(t "reg_err")"
    chmod 600 wgcf-account.toml
    wgcf generate &>/dev/null || fail "Config generation failed (wgcf generate, $dir)."
done
cd "$WGCF_DIR" || fail "Cannot enter $WGCF_DIR"
done_ "$(t "reg_ok")$([[ $ACCOUNTS -gt 1 ]] && echo " (${ACCOUNTS})")"

# client_id of every account (see NFT_TABLE at the top). Without it the account
# still works wherever Cloudflare does not ask for it, so a failure is a warning.
CLIENT_IDS=()
for (( k = 1; k <= ACCOUNTS; k++ )); do
    tag=""
    [[ $ACCOUNTS -gt 1 ]] && tag="$(iface_of "$k"): "
    if cid=$(client_id_of "$(wgcf_dir_of "$k")"); then
        done_ "$(t "cid_ok") ${tag}${cid}"
    else
        cid=""
        warn "$(t "cid_err")${tag:+ (${tag%: })}"
    fi
    CLIENT_IDS+=("$cid")
done

# 5. WARP+
# Reuse a previously saved license (if PERSIST_LICENSE=1) so WARP+ survives an
# update re-run without re-entry.
SAVED_LICENSE=""
[[ "$PERSIST_LICENSE" == "1" && -f "$LICENSE_FILE" ]] && SAVED_LICENSE=$(tr -cd 'a-zA-Z0-9-' < "$LICENSE_FILE")
echo ""
echo -e "  $(t "plus_ask")"
[[ -n "$SAVED_LICENSE" ]] && echo -e "  ${C_GRY}$(t "plus_keep_hint")${C_RST}"
ask WARP_LICENSE "  > "
# Empty input + a saved key => keep the existing WARP+ license.
[[ -z "$WARP_LICENSE" && -n "$SAVED_LICENSE" ]] && WARP_LICENSE="$SAVED_LICENSE"
if [[ -n "$WARP_LICENSE" ]]; then
    # Security: input sanitisation (letters, digits and dashes only)
    WARP_LICENSE=$(printf '%s' "$WARP_LICENSE" | tr -cd 'a-zA-Z0-9-')
    step "💎 $(t "plus_apply")"
    if wgcf update --license-key "$WARP_LICENSE" &>/dev/null; then
        wgcf generate &>/dev/null
        if [[ "$PERSIST_LICENSE" == "1" ]]; then
            mkdir -p "$STATE_DIR"
            printf '%s\n' "$WARP_LICENSE" > "$LICENSE_FILE"
            chmod 600 "$LICENSE_FILE"
        fi
        done_ "$(t "plus_ok")"
    else
        warn "$(t "plus_err")"
    fi
fi

# 6. Ultimate Xray Tweaks (Production Grade Injection)
step "🛠️  $(t "opt")"

# Turn account $1's wgcf profile into its final WireGuard config.
#
# Table = off: wg-quick installs no routes and no rules of its own. The default
# route of $WARP_TABLE (one interface, or a multipath route over several) and
# the fwmark rule come from ROUTES_HELPER, which every interface runs in PostUp
# and in PreDown. Only packets carrying fwmark $WARP_FWMARK (i.e. Xray's) are
# steered into the tunnel, so the host's default route is untouched.
#
# PreDown, not PostDown: by PostDown the interface is gone, and deleting an
# interface that a multipath route points at makes the kernel drop the whole
# route, the other accounts' share included. PreDown rebuilds the route without
# this interface first. When the last interface goes down the helper puts an
# unreachable route in the table and removes our nftables table; the fwmark
# rules stay (until 5.7 it removed them, and marked traffic then left from the
# server's own address).
#
# PreUp loads the nftables table (MSS clamp and client_id, see NFT_TABLE at the
# top) from NFT_FILE before the interface exists, so the very first handshake
# already carries the client_id. The file replaces the whole table in one
# transaction, so loading it again — every interface does, and a hard reboot
# or a crashed wg-quick may have left the table behind — never stacks rules.
#
# Local port and endpoint. The outer tuple decides which Cloudflare machine the
# account egresses from, i.e. the exit address and country (see the note above
# cf_country). A reinstall or `vps-warp update` keeps the pair each account
# already has, so an update does not silently move an exit; a new account picks
# both at random from the pool (CF_SUBNETS / CF_PORTS at the top) — for anti-DPI
# what matters is endpoint entropy, not the lowest ICMP RTT, hence no
# scan_endpoints pass. The port is pinned whether the egress check is on or off:
# the check relies on it, and with the check off it keeps an exit chosen by
# `vps-warp rotate`. Only well-formed old values are reused (they go into sed).
USED_PORTS=()
function build_conf() {
    local k="$1" iface conf old_port old_ep port ep tag=""
    iface=$(iface_of "$k")
    conf="$(wgcf_dir_of "$k")/wgcf-profile.conf"
    [[ -f "$conf" ]] || fail "$conf not found"
    [[ $ACCOUNTS -gt 1 ]] && tag="${iface}: "

    # Strip wgcf's defaults so only our values remain
    sed -i '/^DNS =/d'   "$conf"
    sed -i '/^MTU =/d'   "$conf"
    sed -i '/^Table =/d' "$conf"

    # IPv4-only on --no-ipv6 (see USE_IPV6): drop the IPv6 address and route
    if [[ $USE_IPV6 -eq 0 ]]; then
        sed -i 's/,\s*[0-9a-fA-F:]\+\/128//' "$conf"
        sed -i '/Address = [0-9a-fA-F:]\+\/128/d' "$conf"
        sed -i 's/,\s*::\/0//' "$conf"
        sed -i '/AllowedIPs = ::\/0/d' "$conf"
    fi

    # Inject routing into [Interface] (see the note above build_conf).
    sed -i "/^\[Interface\]/a\\
MTU = ${WARP_MTU}\\
Table = off\\
PreUp = nft -f ${NFT_FILE} || true\\
PostUp = ${ROUTES_HELPER} || true\\
PreDown = ${ROUTES_HELPER} --without ${iface} || true\\
" "$conf"

    # Inject Keepalive into [Peer]
    sed -i '/^\[Peer\]/a\
PersistentKeepalive = 15\
' "$conf"

    old_port=$(awk '$1 == "ListenPort" { print $3; exit }' "/etc/wireguard/${iface}.conf" 2>/dev/null)
    old_ep=$(awk '$1 == "Endpoint" { print $3; exit }' "/etc/wireguard/${iface}.conf" 2>/dev/null)
    [[ "$old_port" =~ ^[0-9]{1,5}$ && "$old_port" -ge 1 && "$old_port" -le 65535 ]] || old_port=""
    [[ "$old_ep" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || old_ep=""
    port=$old_port
    while [[ -z "$port" || " ${USED_PORTS[*]} " == *" ${port} "* ]]; do port=$(random_free_port); done
    USED_PORTS+=("$port")
    ep=${old_ep:-$(random_endpoint)}
    sed -i "s/^Endpoint = .*/Endpoint = ${ep}/" "$conf"
    sed -i "/^\[Interface\]/a ListenPort = ${port}" "$conf"

    if [[ "$port" == "$old_port" && -n "$old_ep" ]]; then
        done_ "$(t "tuple_kept") ${tag}${port} -> ${ep}"
    else
        done_ "$(t "tuple_new") ${tag}${port} -> ${ep}"
    fi
}
for (( k = 1; k <= ACCOUNTS; k++ )); do build_conf "$k"; done
# Right after the pick: from here on the kernel gives these ports to nobody.
if reserve_ports "${USED_PORTS[@]}"; then
    done_ "$(t "ports_ok") ${USED_PORTS[*]}"
else
    warn "$(t "ports_warn")"
fi

# The nftables table (see NFT_TABLE at the top), as loaded by every PreUp.
# `table` + `delete table` + the definition replace it in one transaction,
# whether it existed or not. Priorities are numbers (-150 = mangle, -300 = raw)
# for older nft that lacks the names. The MSS rule only lowers the value, as
# iptables' TCPMSS --set-mss did. Validated here, before the cleanup step
# touches the running setup, and written to NFT_FILE after it.
#
# Every packet of the host passes these chains, not only WARP's, so each
# chain is one lookup per packet: the outgoing client_id is a verdict map from
# the local port to the account's own chain, the incoming one a set of ports,
# and the prerouting chain exists only when some account has a client_id. On a
# loopback benchmark with 8 accounts (a slow KVM guest) one rule per account
# cost 0.5–0.9 µs a packet over the 5.3 iptables rules, this layout ~0.3 µs.
ifset=$(printf '"%s", ' "${IFACES[@]}")
ifset="{ ${ifset%, } }"
cid_vmap=""; cid_ports=""
for (( k = 1; k <= ACCOUNTS; k++ )); do
    [[ -n "${CLIENT_IDS[k-1]}" ]] || continue
    cid_vmap+="${USED_PORTS[k-1]} : jump client_id_$(iface_of "$k"), "
    cid_ports+="${USED_PORTS[k-1]}, "
done
NFT_TEXT=$(
    echo "# Generated by the vps-warp installer — edits are lost on update."
    echo "table inet ${NFT_TABLE}"
    echo "delete table inet ${NFT_TABLE}"
    echo "table inet ${NFT_TABLE} {"
    for (( k = 1; k <= ACCOUNTS; k++ )); do
        [[ -n "${CLIENT_IDS[k-1]}" ]] || continue
        echo "    chain client_id_$(iface_of "$k") {"
        echo "        @th,72,24 set 0x${CLIENT_IDS[k-1]}"
        echo "    }"
    done
    echo "    chain postrouting {"
    echo "        type filter hook postrouting priority -150; policy accept;"
    echo "        meta nfproto ipv4 oifname ${ifset} tcp flags & (syn | rst) == syn tcp option maxseg size > ${WARP_MSS} tcp option maxseg size set ${WARP_MSS}"
    [[ $USE_IPV6 -eq 1 ]] && echo "        meta nfproto ipv6 oifname ${ifset} tcp flags & (syn | rst) == syn tcp option maxseg size > ${WARP_MSS6} tcp option maxseg size set ${WARP_MSS6}"
    [[ -n "$cid_vmap" ]] && echo "        meta nfproto ipv4 udp sport vmap { ${cid_vmap%, } }"
    echo "    }"
    if [[ -n "$cid_ports" ]]; then
        echo "    chain prerouting {"
        echo "        type filter hook prerouting priority -300; policy accept;"
        echo "        meta nfproto ipv4 udp dport { ${cid_ports%, } } @th,72,24 set 0 udp checksum set 0"
        echo "    }"
    fi
    echo "}"
)
nft_check=$(mktemp) || fail "mktemp failed"
printf '%s\n' "$NFT_TEXT" > "$nft_check"
nft_err=$(nft -c -f "$nft_check" 2>&1) || { rm -f "$nft_check"; fail "$(t "nft_err") ${nft_err}"; }
rm -f "$nft_check"

# Must happen before the interfaces come up: `default` is the template new
# interfaces inherit from, so they pick up the relaxed value at creation.
rp_status=""
relax_rp_filter
done_ "$(t "opt_ok")"
[[ -n "$rp_status" ]] && done_ "$rp_status"
if [[ "$V6_STATUS" == "v6_kernel" ]]; then warn "$(t "$V6_STATUS")"; else done_ "$(t "$V6_STATUS")"; fi

# Cleanup of the previous install — deliberately only HERE, once the new
# configs are ready. It used to run first, so any failure in between (wgcf
# download, registration, `wgcf generate`) left the box with the tunnel down
# and the watchdog deleted. While wg-quick is down Xray's marked traffic is
# refused (the fwmark rules stay and the table holds an unreachable route; until
# 5.7 the rules went, and that traffic left from the server's real IP); from
# here to step 7 that window is well under a second.
step "🗑️  $(t "clean")"
max_k=$(( ACCOUNTS > OLD_ACCOUNTS ? ACCOUNTS : OLD_ACCOUNTS ))
for (( k = 1; k <= max_k; k++ )); do
    systemctl disable "wg-quick@$(iface_of "$k")" --now &>/dev/null || true
done
# Accounts beyond the new number go away with everything they owned.
for (( k = ACCOUNTS + 1; k <= OLD_ACCOUNTS; k++ )); do
    rm -rf "/etc/wireguard/$(iface_of "$k").conf" "$(wgcf_dir_of "$k")" "$(state_of "$k")"
done
systemctl disable warp-watchdog.timer --now &>/dev/null || true
rm -rf /opt/warp-native /opt/vps-warp /etc/cron.d/warp-native /usr/local/bin/warp /etc/systemd/system/warp-watchdog.* "$DRAIN_DIR" &>/dev/null
systemctl daemon-reload
drop_legacy_mss
done_ "$(t "clean_ok")"

# Routes helper (see ROUTES_HELPER at the top). Written before any interface
# starts, because their PostUp runs it. Same two-part generation as the
# watchdog below: a header of values injected with printf %q (safe quoting)
# followed by a *quoted* heredoc, so nothing in the body needs escaping.
mkdir -p "$APP_DIR"
chmod 700 "$APP_DIR" # Security: blocks local privilege escalation via the scripts
{
    printf '%s\n' '#!/bin/bash'
    printf '%s\n' '# Generated by the vps-warp installer — edits are lost on update.'
    printf 'IFACES=(%s)\n'  "$(printf '%q ' "${IFACES[@]}")"
    printf 'FWMARK=%q\n'    "$WARP_FWMARK"
    printf 'TABLE=%q\n'     "$WARP_TABLE"
    printf 'DRAIN_DIR=%q\n' "$DRAIN_DIR"
    printf 'IPV6=%q\n'      "$USE_IPV6"
    printf 'NFT_TABLE=%q\n' "$NFT_TABLE"
} > "$ROUTES_HELPER"

cat >> "$ROUTES_HELPER" << 'RTEOF'
# Point the default route of $TABLE at the WARP interfaces that are up and not
# drained by the watchdog. `--without IFACE` leaves that interface out (it runs
# from PreDown). The fwmark rules stay, in both families, for as long as
# vps-warp is installed: a mark routes nothing by itself, so without its rule a
# marked packet falls through to the main table and leaves from the server's
# own address. When no tunnel is left, or IPv6 is off, the table holds an
# unreachable route instead, and marked traffic is refused rather than sent
# around the tunnel. When none is left, our nftables table goes too (each PreUp
# loads it again).
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
without=""
[[ "$1" == "--without" ]] && without="$2"

# Interfaces come up in parallel at boot, and each one runs this from PostUp.
# Under the lock the last run sees every interface that is up, so the last
# write is the right one.
if command -v flock &>/dev/null; then
    exec 9>"${DRAIN_DIR}.lock"
    flock -w 10 9
fi

up=(); live=()
for i in "${IFACES[@]}"; do
    [[ "$i" == "$without" ]] && continue
    [[ -n "$(ip link show dev "$i" up 2>/dev/null)" ]] || continue
    up+=("$i")
    [[ -f "${DRAIN_DIR}/${i}" ]] || live+=("$i")
done
# Never drain down to nothing: if every interface that is up is drained, keep
# them all, the way a single tunnel that is down keeps its route.
[[ ${#live[@]} -eq 0 ]] && live=("${up[@]}")

rule_present() { ip "$@" rule show 2>/dev/null | grep -q "fwmark 0x$(printf '%x' "$FWMARK") lookup ${TABLE}"; }
# A kernel without IPv6 has no IPv6 route to leak through, and no rule to set.
v6_kernel=0
[[ -e /proc/net/if_inet6 ]] && v6_kernel=1
rule_present -4 || ip rule add fwmark "$FWMARK" table "$TABLE"
[[ $v6_kernel -eq 1 ]] && { rule_present -6 || ip -6 rule add fwmark "$FWMARK" table "$TABLE"; }

# `replace` swaps a route for another with the same destination and metric, so
# the unreachable one and the tunnel's take each other's place.
if [[ ${#live[@]} -eq 0 ]]; then
    ip route replace unreachable default table "$TABLE"
    [[ $v6_kernel -eq 1 ]] && ip -6 route replace unreachable default table "$TABLE"
    nft delete table inet "$NFT_TABLE" 2>/dev/null
    exit 0
fi

if [[ ${#live[@]} -eq 1 ]]; then
    ip route replace default dev "${live[0]}" table "$TABLE"
else
    hops=()
    for i in "${live[@]}"; do hops+=(nexthop dev "$i" weight 1); done
    ip route replace default table "$TABLE" "${hops[@]}"
fi

# IPv6 goes through ONE account, the first live one, and names its source
# address. Unlike the shared 172.16.0.2, every WARP device has its own IPv6
# address and Cloudflare takes packets only from it, so an IPv6 connection
# hashed onto another account — after any rebuild of a multipath route — would
# leave with the wrong source and die. IPv6 traffic is the small part anyway.
if [[ "$IPV6" == 1 ]]; then
    src=$(ip -6 -o addr show dev "${live[0]}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
    ip -6 route replace default dev "${live[0]}" table "$TABLE" ${src:+src "$src"} 2>/dev/null \
        || ip -6 route replace default dev "${live[0]}" table "$TABLE"
elif [[ $v6_kernel -eq 1 ]]; then
    # --no-ipv6: a connection to an IPv6 address is refused here. Without this
    # it would leave from the server's own IPv6 — ForceIPv4 in Xray does not
    # stop it, it acts on names, not on a destination that is an address. With
    # sniffing "routeOnly": true on the inbound the destination stays the
    # address the client sent, so every client that resolves names itself
    # brings such connections; without routeOnly Xray puts the sniffed name in
    # place of the address.
    ip -6 route replace unreachable default table "$TABLE"
fi
exit 0
RTEOF
chmod 700 "$ROUTES_HELPER"

# At boot the rules do not exist until the first interface runs the helper, and
# meanwhile a marked packet would leave from the server's own address. This unit
# runs the helper before the network and before docker: with no tunnel up yet it
# sets the rules and the unreachable route, and Xray's traffic waits refused.
cat > "$GUARD_UNIT" << EOF
[Unit]
Description=vps-warp: refuse Xray's marked traffic until a WARP tunnel is up
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target docker.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${ROUTES_HELPER}

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$GUARD_UNIT"
systemctl daemon-reload
systemctl enable "$(basename "$GUARD_UNIT")" &>/dev/null

# The nftables table every PreUp loads (validated before the cleanup step).
printf '%s\n' "$NFT_TEXT" > "$NFT_FILE"
chmod 600 "$NFT_FILE"

# With several accounts the kernel has to hash on ports as well: by addresses
# alone every connection to one destination would land on the same account.
if [[ $ACCOUNTS -gt 1 ]]; then
    sysctl -qw net.ipv4.fib_multipath_hash_policy=1
    {
        echo "# Added by vps-warp (--accounts): spread connections over the WARP"
        echo "# accounts by an L4 hash. Removed by 'vps-warp uninstall' or --accounts 1."
        echo "net.ipv4.fib_multipath_hash_policy = 1"
    } > "$MP_SYSCTL_FILE"
    chmod 644 "$MP_SYSCTL_FILE"
elif [[ -f "$MP_SYSCTL_FILE" ]]; then
    rm -f "$MP_SYSCTL_FILE"
    sysctl -qw net.ipv4.fib_multipath_hash_policy=0
fi

mkdir -p /etc/wireguard
for (( k = 1; k <= ACCOUNTS; k++ )); do
    install -m 600 "$(wgcf_dir_of "$k")/wgcf-profile.conf" "/etc/wireguard/$(iface_of "$k").conf"
    rm -f "$(wgcf_dir_of "$k")/wgcf-profile.conf"
done

WARP_LOCAL_IP=$(grep -oP '(?<=Address = )[0-9.]+' "/etc/wireguard/${WARP_IFACE}.conf" | head -1)

# 7. Start Services
# An interface that fails to come up does not stop the run. The cleanup step
# has removed the watchdog by now, and stopping here (5.4.1) left the box with
# the other tunnels up and nothing watching them. The run goes on without the
# failed interfaces — the handshake and country checks skip them rather than
# blame the network for a config error — installs the watchdog, which keeps
# restarting them like any tunnel that is down, and ends with an error naming
# them.
step "🚀 $(t "start")"
START_FAILED=()
for iface in "${IFACES[@]}"; do
    systemctl enable "wg-quick@${iface}" &>/dev/null
    if ! systemctl restart "wg-quick@${iface}" &>/dev/null; then
        warn "$(t "start_err") wg-quick@${iface}"
        START_FAILED+=("$iface")
    fi
done
[[ ${#START_FAILED[@]} -eq 0 ]] && done_ "$(t "start_ok")"
function start_failed() { [[ " ${START_FAILED[*]} " == *" $1 "* ]]; }

# 8. Handshake Check
step "📡 $(t "handshake")"
for iface in "${IFACES[@]}"; do
    start_failed "$iface" && continue
    hs_ok=0
    for _ in {1..15}; do
        hs_ts=$(wg show "$iface" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
        if [[ -n "$hs_ts" && "$hs_ts" -gt 0 ]]; then
            age=$(( $(date +%s) - hs_ts ))
            done_ "$(t "hs_ok") ${age}s$([[ $ACCOUNTS -gt 1 ]] && echo " (${iface})")"
            hs_ok=1
            break
        fi
        sleep 1
    done
    [[ $hs_ok -eq 0 ]] && warn "Handshake timeout on ${iface}. Interface is up, but connection might be blocked."
done

# 8b. Egress country (see the note above cf_country), for every account
step "🌍 $(t "geo")"
if [[ ! -f "$EGRESS_ON_FILE" ]]; then
    done_ "$(t "geo_off")"
else
    SERVER_CC=$(cf_country)
    for iface in "${IFACES[@]}"; do
        start_failed "$iface" && continue
        tag=""
        [[ $ACCOUNTS -gt 1 ]] && tag=" (${iface})"
        WARP_CC=$(cf_country --interface "$iface")
        if [[ -z "$SERVER_CC" || -z "$WARP_CC" ]]; then
            warn "$(t "geo_skip")${tag}"
            continue
        fi
        geo_rerolls=0
        while [[ "$WARP_CC" != "$SERVER_CC" && $geo_rerolls -lt $GEO_TRIES ]]; do
            geo_rerolls=$(( geo_rerolls + 1 ))
            reroll_endpoint "$iface"
            WARP_CC=$(cf_country --interface "$iface")
        done
        if [[ "$WARP_CC" == "$SERVER_CC" ]]; then
            done_ "$(t "geo_ok") ${WARP_CC}$([[ $geo_rerolls -gt 0 ]] && echo " ($(t "geo_rerolls") ${geo_rerolls})")${tag}"
        else
            warn "$(t "geo_fail") ${WARP_CC:-?} / ${SERVER_CC}${tag}"
        fi
    done
fi

# 9. Systemd Watchdog (Triple Ping + Test Connections + Rotation Backoff)
step "🤖 $(t "watchdog")"
STATES=()
for (( k = 1; k <= ACCOUNTS; k++ )); do STATES+=("$(state_of "$k")"); done

# Two-part generation: a header of values injected with printf %q (safe quoting)
# followed by a *quoted* heredoc, so nothing in the body needs escaping.
{
    printf '%s\n' '#!/bin/bash'
    printf '%s\n' '# Generated by the vps-warp installer — edits are lost on update.'
    printf 'IFACES=(%s)\n'   "$(printf '%q ' "${IFACES[@]}")"
    printf 'STATES=(%s)\n'   "$(printf '%q ' "${STATES[@]}")"
    printf 'FWMARK=%q\n'     "$WARP_FWMARK"
    printf 'TABLE=%q\n'      "$WARP_TABLE"
    printf 'EGRESS_ON=%q\n'  "$EGRESS_ON_FILE"
    printf 'ROUTES=%q\n'     "$ROUTES_HELPER"
    printf 'DRAIN_DIR=%q\n'  "$DRAIN_DIR"
    printf 'IPV6=%q\n'       "$USE_IPV6"
} > "$APP_DIR/watchdog.sh"

cat >> "$APP_DIR/watchdog.sh" << 'WDEOF'
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Two-letter country Cloudflare assigns to the source of this request; extra
# curl arguments pick the path. Empty on any failure.
cf_country() {
    curl -4 -s -m 8 "$@" https://1.1.1.1/cdn-cgi/trace 2>/dev/null \
        | awk -F= '$1 == "loc" { print $2; exit }'
}

# A new endpoint = a new draw of the egress machine. The local port is NOT
# changed: it was picked once, at install, and with it fixed the endpoint alone
# is the key to the exit (see the installer's note on the egress country).
SUBNETS=("188.114.96" "188.114.97")
PORTS=(2408 500 4500 1701)
pick_endpoint() {
    NEW_EP="${SUBNETS[RANDOM % ${#SUBNETS[@]}]}.$(( RANDOM % 254 + 1 )):${PORTS[RANDOM % ${#PORTS[@]}]}"
}

# Put a new endpoint on the LIVE interface: drop and re-add the peer, which
# resets the session so the next packet handshakes on the new tuple (~0.2 s),
# and write it into the config. No systemctl restart — the tunnel would be down
# meanwhile. The peer gets back the allowed IPs its
# config has: with IPv6 on that includes ::/0, and re-adding it with a bare
# 0.0.0.0/0 cut the account's IPv6 until the next restart (5.1–5.2).
swap_endpoint() {   # iface, config, endpoint
    local pub aips
    pub=$(wg show "$1" peers 2>/dev/null | head -1)
    [[ -n "$pub" ]] || return 1
    aips=$(awk -F'=' '/^AllowedIPs/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$2")
    wg set "$1" peer "$pub" remove 2>/dev/null
    wg set "$1" peer "$pub" endpoint "$3" allowed-ips "${aips:-0.0.0.0/0}" persistent-keepalive 15
    sed -i "s/^Endpoint = .*/Endpoint = $3/" "$2"
}

# Set when an interface was drained or came back; the shared route is rebuilt
# once, after all of them are checked.
changed=0

# --- Test connections (several accounts only) ---
# Handshake and ping can both be fine on an account that loses most of its TCP
# connections — the per-device limit, on one account of several. So every
# account also opens a few real TCP connections through its own interface:
# up to 8 HTTP requests to connectivity-check URLs, stopping at the 3rd failure.
# Plain HTTP since 5.7, as connectivity checks commonly are (Throne's latency
# test, for one, defaults to http://cp.cloudflare.com/): what is judged is the
# TCP connect and that an answer comes back, and TLS added nothing to that but
# ~8 KB of handshake per request. Watchdog traffic at 30 accounts (bench):
# ~45 GB a month in 5.6 (HTTPS, country check on), ~12.6 GB over HTTP with
# the check on, ~7.6 GB with it off, the default since 5.7. The price is that
# a node on the path could answer in the server's place and make a broken
# account look healthy; checks of this kind accept that.
# A connection that took a second or more to open counts as a failure too:
# through WARP the nearest Cloudflare machine accepts TCP within milliseconds,
# so a second means the first SYN went unanswered and the kernel resent it —
# exactly how the limit looks, while the retry still gets most connections
# open within the timeout.
# The verdict is relative: an account is "slow" only while another account gets
# through (at most 1 failure), so an outage of the URLs or of the server's own
# network drains nobody. A run is "slow" (3+ failures while another account is
# clean), "clean" (at most 1 failure) or in between; an in-between run changes
# nothing, because a half-working account produces those too. Two slow runs
# with no clean run between them = out of the route; back after two clean runs
# with no slow run between them, so it does not flap in and out. With one
# account there is nowhere to move its connections, so nothing is probed.
PROBE_URLS=(
    http://www.google.com/generate_204
    http://connectivitycheck.gstatic.com/generate_204
    http://cp.cloudflare.com/generate_204
    http://www.apple.com/library/test/success.html
)
probe_fails() {
    local i out code tc fails=0
    for (( i = 0; i < 8; i++ )); do
        out=$(curl -4 -s -o /dev/null -m 5 --interface "$1" -w '%{http_code} %{time_connect}' \
            "${PROBE_URLS[i % ${#PROBE_URLS[@]}]}" 2>/dev/null)
        code=${out%% *}; tc=${out##* }; tc=${tc%%.*}
        if [[ -z "$code" || "$code" == "000" || ${tc:-0} -ge 1 ]]; then
            fails=$(( fails + 1 ))
        fi
        [[ $fails -ge 3 ]] && break
    done
    echo "$fails"
}

# --- Measurements: every account at the same time ---
# Every network check of a run — the test connections above, the ping and the
# egress country below — goes through the account's own interface and depends
# on nothing but that account. So all accounts are measured at once, and only
# the verdicts are taken one account after another: a run lasts as long as its
# slowest account instead of the sum of all of them. Up to 5.5 the accounts
# went one by one — on a loaded server with four accounts, all at the limit, a
# run took 44–81 s, and each account adds up to 40 s of test connections alone,
# so with many accounts a run would outgrow the 3-minute timer and a dead
# account would wait its turn. Measured in the same seconds, the accounts are
# also compared under the same conditions, which the relative verdict assumes.
# The server's own country is asked once per run, not once per account. Only
# the re-rolls after a wrong country (rare) still go one account at a time.
RUN_DIR=$(mktemp -d /run/vps-warp-watchdog.XXXXXX) || exit 1
trap 'rm -rf "$RUN_DIR"' EXIT

# One line per account: ping (1 or 0), egress country (- when not asked or
# unknown), failed test connections (- when not probed). Test connections only
# with several accounts and only on a tunnel that is up, as before.
measure() {   # iface
    local dst ping_ok=0 cc="" fails=""
    for dst in 1.1.1.1 8.8.8.8 9.9.9.9; do
        if ping -I "$1" -c 1 -W 2 "$dst" &>/dev/null; then
            ping_ok=1
            break
        fi
    done
    [[ -f "$EGRESS_ON" ]] && cc=$(cf_country --interface "$1")
    if [[ ${#IFACES[@]} -gt 1 ]] && systemctl is-active --quiet "wg-quick@$1"; then
        fails=$(probe_fails "$1")
    fi
    printf '%s %s %s\n' "$ping_ok" "${cc:--}" "${fails:--}" > "${RUN_DIR}/if-$1"
}

for i in "${IFACES[@]}"; do measure "$i" & done
if [[ -f "$EGRESS_ON" ]]; then cf_country > "${RUN_DIR}/server" & fi
wait

SERVER_CC=$(cat "${RUN_DIR}/server" 2>/dev/null)
declare -A PING_OK=() WARP_CC=() PROBE=() SLOW=()
for i in "${IFACES[@]}"; do
    p=""; c=""; f=""
    [[ -f "${RUN_DIR}/if-$i" ]] && read -r p c f < "${RUN_DIR}/if-$i"
    PING_OK[$i]=${p:-0}
    [[ -n "$c" && "$c" != "-" ]] && WARP_CC[$i]=$c
    [[ "$f" =~ ^[0-9]+$ ]] && PROBE[$i]=$f
done

if [[ ${#IFACES[@]} -gt 1 ]]; then
    best=9
    for i in "${!PROBE[@]}"; do
        [[ ${PROBE[$i]} -lt $best ]] && best=${PROBE[$i]}
    done
    mkdir -p "$DRAIN_DIR"
    for i in "${!PROBE[@]}"; do
        bad_file="${DRAIN_DIR}/${i}.slow"   # slow runs since the last clean one
        ok_file="${DRAIN_DIR}/${i}.ok"      # clean runs since the last slow one
        bad=$(cat "$bad_file" 2>/dev/null); ok=$(cat "$ok_file" 2>/dev/null)
        bad=${bad:-0}; ok=${ok:-0}
        if [[ ${PROBE[$i]} -ge 3 && $best -le 1 ]]; then
            bad=$(( bad + 1 )); ok=0
        elif [[ ${PROBE[$i]} -le 1 ]]; then
            bad=0; ok=$(( ok + 1 ))
        fi
        echo "$bad" > "$bad_file"; echo "$ok" > "$ok_file"
        if [[ "$(cat "${DRAIN_DIR}/${i}" 2>/dev/null)" == slow ]]; then
            [[ $ok -ge 2 ]] || SLOW[$i]=1
        else
            [[ $bad -ge 2 ]] && SLOW[$i]=1
        fi
    done
fi

# Every account is checked on its own: handshake age and a ping bound to its
# interface (measured above). The ping does not go by fwmark: with several
# accounts the marked path is a multipath route, and a probe on it tests
# whichever interface the hash picks. A dead interface is drained — taken out
# of the shared route via a marker in DRAIN_DIR — until it is healthy again,
# so its share of connections does not vanish into it meanwhile. The routes
# helper never drains the last interface, so with one account the route stays
# as it is.
check_iface() {
    local IFACE="$1" STATE_FILE="$2" CONF="/etc/wireguard/$1.conf" P="WARP Watchdog"
    local hs_ts now age ping_ok healthy mark fails last_rot reason server_cc warp_cc
    local exp backoff try got rot
    [[ ${#IFACES[@]} -gt 1 ]] && P="WARP Watchdog [${IFACE}]"

    # Silent by design when the operator stopped the tunnel on purpose. A unit
    # that FAILED to come up is another matter — its port was taken, say — and
    # is handled below like any tunnel that is down. Up to 5.4.1 it was skipped
    # as well, so an interface that failed at install or at boot stayed down
    # until a human came.
    if ! systemctl is-active --quiet "wg-quick@${IFACE}"; then
        systemctl is-failed --quiet "wg-quick@${IFACE}" || return 0
    fi
    [[ -f "$CONF" ]] || { echo "${P}: $CONF missing, nothing to do"; return 0; }

    # Default to 0 *before* the arithmetic. `wg show` prints nothing when the
    # interface exists but has no peer yet, and $(( now -  )) is a syntax error,
    # not a zero — so the old code aborted right here instead of treating it as
    # "no handshake", which is exactly the state the watchdog exists to repair.
    hs_ts=$(wg show "$IFACE" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
    hs_ts=${hs_ts:-0}
    now=$(date +%s)
    age=$(( now - hs_ts ))
    ping_ok=${PING_OK[$IFACE]:-0}

    healthy=1
    [[ "$hs_ts" -eq 0 || $age -gt 180 ]] && healthy=0
    [[ $ping_ok -eq 0 ]] && healthy=0

    mark="${DRAIN_DIR}/${IFACE}"

    # Alive by handshake and ping, but its test connections keep failing (see
    # "Test connections" above): take it out of the route AND give it a new
    # endpoint. Out of the route alone it recovers and breaks again as soon as
    # it is back: in one case an account went out and back about 150 times in
    # 2.5 days on the same endpoint, and the first new endpoint cured it — a
    # stale path that only a new endpoint rebuilds. One new endpoint did not
    # help in another case, so every new drain draws again instead of trusting
    # a single draw. Live swap, no restart (see swap_endpoint).
    if [[ $healthy -eq 1 && -n "${SLOW[$IFACE]:-}" ]]; then
        if [[ "$(cat "$mark" 2>/dev/null)" != slow ]]; then
            echo slow > "$mark"
            changed=1
            pick_endpoint
            if swap_endpoint "$IFACE" "$CONF" "$NEW_EP"; then
                rot="endpoint rotated to ${NEW_EP}"
            else
                rot="endpoint NOT rotated (no peer)"
            fi
            echo "${P}: handshake and ping are fine, but ${PROBE[$IFACE]}+ of 8 test connections failed in two runs with no clean run between, while another account had at most 1 — out of the route until two clean runs, ${rot}. If it keeps coming back out after several rotations, re-register the account (README: «Несколько аккаунтов»)"
        fi
        return 0
    fi

    if [[ $healthy -eq 1 ]]; then
        if [[ -f "$mark" ]]; then
            rm -f "$mark"
            changed=1
            [[ ${#IFACES[@]} -gt 1 ]] && echo "${P}: healthy again, back in the route"
        fi
    elif [[ ! -f "$mark" ]]; then
        mkdir -p "$DRAIN_DIR" && touch "$mark"
        changed=1
    fi

    # --- Rotation backoff ---
    # When Cloudflare is blocked wholesale rather than at one endpoint, rotating
    # cannot help, and a fixed 3-minute retry means restarting WireGuard 480 times
    # a day — which is itself a signature worth flagging. Back off exponentially,
    # capped at 30 min, and reset the moment the link recovers. A wrong egress
    # country (below) counts as a failure too, so a country Cloudflare cannot
    # serve from this data centre backs off the same way instead of churning.
    fails=0; last_rot=0
    [[ -f "$STATE_FILE" ]] && read -r fails last_rot < "$STATE_FILE" 2>/dev/null
    fails=${fails:-0}; last_rot=${last_rot:-0}

    # --- Egress country ---
    # Cloudflare picks the egress machine by a hash of the outer tuple (our
    # ip:port -> endpoint:port), and some machines egress from addresses it
    # geolocates to another country. A healthy tunnel can therefore still come out
    # in the wrong country. Unknown on either side is NOT a mismatch: a failed
    # probe must never churn the tunnel. With the check turned off
    # (the default since 5.7) nothing is probed and both stay unknown.
    reason="down"
    if [[ $healthy -eq 1 ]]; then
        # Both measured above, and empty while the check is off.
        server_cc="$SERVER_CC"; warp_cc="${WARP_CC[$IFACE]:-}"
        if [[ -z "$server_cc" || -z "$warp_cc" || "$warp_cc" == "$server_cc" ]]; then
            [[ $fails -ne 0 ]] && printf '0 %s\n' "$last_rot" > "$STATE_FILE"
            return 0
        fi
        reason="country"
    fi

    exp=$(( fails > 4 ? 4 : fails ))
    backoff=$(( 180 * (2 ** exp) ))
    [[ $backoff -gt 1800 ]] && backoff=1800
    if [[ $(( now - last_rot )) -lt $backoff ]]; then
        if [[ "$reason" == "country" ]]; then
            echo "${P}: egress country ${warp_cc} != server ${server_cc} (fail #${fails}), next re-roll in $(( backoff - (now - last_rot) ))s"
        else
            echo "${P}: still down (fail #${fails}), next rotation in $(( backoff - (now - last_rot) ))s"
        fi
        return 0
    fi

    if [[ "$reason" == "country" ]]; then
        # The tunnel is healthy, so re-roll it LIVE: drop and re-add the peer with
        # a new endpoint. That resets the session and the next packet handshakes
        # on the new tuple (~0.2 s). No systemctl restart here — five restarts
        # in a row trip systemd's start limit and leave the unit failed.
        # An endpoint is a coin toss, so several draws per run usually settle it
        # within one pass instead of leaving the wrong country up for backoff periods.
        for try in 1 2 3 4 5; do
            pick_endpoint
            swap_endpoint "$IFACE" "$CONF" "$NEW_EP"
            got=$(cf_country --interface "$IFACE")
            if [[ "$got" == "$server_cc" ]]; then
                printf '0 %s\n' "$now" > "$STATE_FILE"
                echo "${P}: egress country was ${warp_cc}, server is ${server_cc}. Re-rolled to ${NEW_EP}, egress now ${got} (try ${try})"
                return 0
            fi
        done
        printf '%s %s\n' "$(( fails + 1 ))" "$now" > "$STATE_FILE"
        echo "${P}: egress country ${warp_cc} != server ${server_cc}, still ${got:-unknown} after 5 re-rolls. Backing off"
        return 0
    fi

    # The tunnel is down: rotate the endpoint and restart, as before. The backoff
    # above keeps restarts at least 3 minutes apart. Its drain marker stays until
    # a later run finds it healthy, so the restart does not put it back in the
    # route before it has proven itself.
    pick_endpoint
    sed -i "s/^Endpoint = .*/Endpoint = ${NEW_EP}/" "$CONF"
    systemctl restart "wg-quick@${IFACE}"
    printf '%s %s\n' "$(( fails + 1 ))" "$now" > "$STATE_FILE"
    echo "${P}: connection lost (hs age ${age}s, ping_ok ${ping_ok}). Rotated to ${NEW_EP}"
}

for i in "${!IFACES[@]}"; do
    check_iface "${IFACES[$i]}" "${STATES[$i]}"
done

# Rebuild the shared route when an interface was drained or came back, and heal
# it when the rule or the route went missing while a tunnel is up — without
# them Xray's marked traffic leaves from the server's real IP.
if [[ $changed -eq 0 ]]; then
    for i in "${IFACES[@]}"; do
        [[ -n "$(ip link show dev "$i" up 2>/dev/null)" ]] || continue
        ip rule show 2>/dev/null | grep -q "fwmark 0x$(printf '%x' "$FWMARK") lookup ${TABLE}" || changed=1
        ip route show table "$TABLE" 2>/dev/null | grep -q '^default' || changed=1
        if [[ "$IPV6" == 1 ]]; then
            ip -6 rule show 2>/dev/null | grep -q "fwmark 0x$(printf '%x' "$FWMARK") lookup ${TABLE}" || changed=1
            ip -6 route show table "$TABLE" 2>/dev/null | grep -q '^default' || changed=1
        fi
        [[ $changed -eq 1 ]] && echo "WARP Watchdog: fwmark rule or route was missing, rebuilt"
        break
    done
fi
[[ $changed -eq 1 ]] && "$ROUTES"
exit 0
WDEOF
chmod 700 "$APP_DIR/watchdog.sh"

cat > /etc/systemd/system/warp-watchdog.service << EOF
[Unit]
Description=VPS-WARP Smart Watchdog
After=wg-quick@${WARP_IFACE}.service

[Service]
Type=oneshot
ExecStart=$APP_DIR/watchdog.sh
EOF

cat > /etc/systemd/system/warp-watchdog.timer << 'EOF'
[Unit]
Description=Run VPS-WARP Watchdog every 3 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=3min

[Install]
WantedBy=timers.target
EOF

chmod 644 /etc/systemd/system/warp-watchdog.service
chmod 644 /etc/systemd/system/warp-watchdog.timer

systemctl daemon-reload
systemctl enable warp-watchdog.timer --now &>/dev/null
done_ "$(t "watchdog_ok")"

# 10. CLI Dashboard
# Same two-part generation as the watchdog. The old single unquoted heredoc
# needed a backslash before every `$` across ~100 lines of shell, where one
# missed escape expands silently at install time and ships a broken CLI.
{
    printf '%s\n' '#!/bin/bash'
    printf 'RAW_URL=%q\n'        "$RAW_URL"
    printf 'VERSION_FILE=%q\n'   "$VERSION_FILE"
    printf 'STATE_DIR=%q\n'      "$STATE_DIR"
    printf 'EGRESS_ON=%q\n'      "$EGRESS_ON_FILE"
    printf 'APP_DIR=%q\n'        "$APP_DIR"
    printf 'IFACES=(%s)\n'       "$(printf '%q ' "${IFACES[@]}")"
    printf 'STATES=(%s)\n'       "$(printf '%q ' "${STATES[@]}")"
    printf 'FWMARK=%q\n'         "$WARP_FWMARK"
    printf 'WTABLE=%q\n'         "$WARP_TABLE"
    printf 'GUARD_UNIT=%q\n'     "$GUARD_UNIT"
    printf 'WMSS=%q\n'           "$WARP_MSS"
    printf 'WMSS6=%q\n'          "$WARP_MSS6"
    printf 'IPV6=%q\n'           "$USE_IPV6"
    printf 'DRAIN_DIR=%q\n'      "$DRAIN_DIR"
    printf 'RP_SYSCTL_FILE=%q\n' "$RP_SYSCTL_FILE"
    printf 'MP_SYSCTL_FILE=%q\n' "$MP_SYSCTL_FILE"
    printf 'PORTS_SYSCTL_FILE=%q\n' "$PORTS_SYSCTL_FILE"
    printf 'PORTS_FILE=%q\n'     "$PORTS_FILE"
    printf 'NFT_TABLE=%q\n'      "$NFT_TABLE"
    printf 'PKG_FILE=%q\n'       "$PKG_FILE"
} > /usr/local/bin/vps-warp

cat >> /usr/local/bin/vps-warp << 'CLIEOF'
if [[ $EUID -ne 0 ]]; then
    echo -e "\e[31m✖ Error:\e[0m This command must be run as root or with sudo."
    exit 1
fi
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
C_RST="\e[0m"; C_BLD="\e[1m"; C_CYN="\e[36m"; C_GRN="\e[32m"; C_RED="\e[31m"; C_GRY="\e[90m"; C_YLW="\e[33m"

format_bytes() {
    local b=$1
    if [[ -z "$b" || "$b" == "0" ]]; then echo "0 KB"; return; fi
    if   [[ $b -lt 1048576 ]];    then echo "$((b / 1024)) KB"
    elif [[ $b -lt 1073741824 ]]; then echo "$((b / 1048576)) MB"
    else echo "$(awk "BEGIN {printf \"%.1f\", $b/1073741824}") GB"
    fi
}

random_endpoint() {
    local subnets=("188.114.96" "188.114.97") ports=(2408 500 4500 1701)
    echo "${subnets[RANDOM % ${#subnets[@]}]}.$(( RANDOM % 254 + 1 )):${ports[RANDOM % ${#ports[@]}]}"
}

# Two-letter country Cloudflare assigns to the source of this request; extra
# curl arguments pick the path. Empty on any failure.
cf_country() {
    curl -4 -s -m 5 "$@" https://1.1.1.1/cdn-cgi/trace 2>/dev/null \
        | awk -F= '$1 == "loc" { print $2; exit }'
}

# The interfaces a command acts on: all of them, or the one named (must be ours).
targets() {
    local i
    if [[ -z "$1" ]]; then printf '%s\n' "${IFACES[@]}"; return; fi
    for i in "${IFACES[@]}"; do [[ "$i" == "$1" ]] && { echo "$i"; return; }; done
    echo -e "  ${C_RED}✖ Error:${C_RST} unknown interface '$1' (have: ${IFACES[*]})" >&2
}

function show_status {
    local version server_cc i n=${#IFACES[@]} lines=()
    local c_stat t_stat tunnel_ip endpoint raw_stats rx_fmt tx_fmt hs_ts c_hs t_hs warp_cc c_geo t_geo
    local c_rule t_rule c_v6 t_v6 hops rp_all rp_if rp_eff c_rp t_rp

    # `clear` comes after the probes below (the country check can take a few
    # seconds), so the previous screen stays up instead of a blank one.
    version=$(cat "$VERSION_FILE" 2>/dev/null || echo "?")
    server_cc=$(cf_country)

    for i in "${IFACES[@]}"; do
        if systemctl is-active --quiet "wg-quick@${i}"; then
            c_stat="${C_GRN}"; t_stat="● ACTIVE"
            if [[ $n -gt 1 && -f "${DRAIN_DIR}/${i}" ]]; then
                c_stat="${C_YLW}"; t_stat="● ACTIVE, out of the route (the watchdog found it dead)"
                [[ "$(cat "${DRAIN_DIR}/${i}" 2>/dev/null)" == slow ]] \
                    && t_stat="● ACTIVE, out of the route (its test connections keep failing)"
            fi
        else
            c_stat="${C_RED}"; t_stat="○ INACTIVE"
        fi

        tunnel_ip=$(ip -4 addr show "$i" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
        endpoint=$(grep "^Endpoint" "/etc/wireguard/${i}.conf" 2>/dev/null | awk '{print $3}')

        raw_stats=$(wg show "$i" transfer 2>/dev/null | head -1)
        rx_fmt=$(format_bytes "$(awk '{print $2}' <<< "$raw_stats")")
        tx_fmt=$(format_bytes "$(awk '{print $3}' <<< "$raw_stats")")

        hs_ts=$(wg show "$i" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
        if [[ -n "$hs_ts" && "$hs_ts" -gt 0 ]]; then
            c_hs="${C_GRN}"; t_hs="$(( $(date +%s) - hs_ts ))s ago"
        else
            c_hs="${C_RED}"; t_hs="No connection"
        fi

        # Egress country vs the server's own, as Cloudflare sees both. A mismatch
        # is what the watchdog re-rolls; `vps-warp rotate` re-rolls it by hand.
        # With the check off (the default since 5.7) the line is informational only.
        warp_cc=$(cf_country --interface "$i")
        if [[ -z "$server_cc" || -z "$warp_cc" ]]; then
            c_geo="${C_GRY}"; t_geo="${warp_cc:-?} (server ${server_cc:-?})"
        elif [[ "$warp_cc" == "$server_cc" ]]; then
            c_geo="${C_GRN}"; t_geo="${warp_cc} (matches the server)"
        elif [[ ! -f "$EGRESS_ON" ]]; then
            c_geo="${C_GRY}"; t_geo="${warp_cc} — server is ${server_cc}"
        else
            c_geo="${C_YLW}"; t_geo="${warp_cc} — server is ${server_cc}, the watchdog will re-roll"
        fi
        [[ -f "$EGRESS_ON" ]] || t_geo+=", check off"

        [[ $n -gt 1 ]] && lines+=("  ${C_BLD}${i}${C_RST}")
        lines+=("   ${C_GRY}Status:${C_RST}       ${c_stat}${t_stat}${C_RST}")
        lines+=("   ${C_GRY}Local IP:${C_RST}     ${C_CYN}${tunnel_ip:-"--"}${C_RST}")
        lines+=("   ${C_GRY}Cloudflare:${C_RST}   ${C_CYN}${endpoint:-"--"}${C_RST}")
        lines+=("   ${C_GRY}Egress:${C_RST}       ${c_geo}${t_geo}${C_RST}")
        lines+=("   ${C_GRY}Handshake:${C_RST}    ${c_hs}${t_hs}${C_RST}")
        lines+=("   ${C_GRY}Traffic:${C_RST}      ${C_YLW}↓ ${rx_fmt}${C_RST}  ${C_GRY}|${C_RST}  ${C_YLW}↑ ${tx_fmt}${C_RST}")
        [[ $n -gt 1 ]] && lines+=("")
    done

    # Surface the routing state: if the ip rule or the route is gone, Xray's
    # marked packets fall back to the default route and everything "works" from
    # the wrong IP. With several accounts the line lists the interfaces the
    # route currently spreads connections over.
    if ! ip rule show 2>/dev/null | grep -q "fwmark 0x$(printf '%x' "$FWMARK") lookup ${WTABLE}"; then
        c_rule="${C_RED}"; t_rule="MISSING (fwmark ${FWMARK} → table ${WTABLE})"
    elif ip route show table "$WTABLE" 2>/dev/null | grep -q '^unreachable default'; then
        c_rule="${C_YLW}"; t_rule="closed (no tunnel up: marked traffic is refused, not sent around WARP)"
    elif ! ip route show table "$WTABLE" 2>/dev/null | grep -q '^default'; then
        c_rule="${C_RED}"; t_rule="NO ROUTE in table ${WTABLE}"
    else
        hops=$(ip route show table "$WTABLE" 2>/dev/null | grep -oP '\bdev \K\S+' | paste -sd, - | sed 's/,/, /g')
        c_rule="${C_GRN}"; t_rule="ok (fwmark ${FWMARK} → table ${WTABLE}$([[ $n -gt 1 ]] && echo ": ${hops}"))"
    fi

    # IPv6 through WARP: the same rule and table, one account at a time.
    if [[ ! -e /proc/net/if_inet6 ]]; then
        c_v6="${C_GRY}"; t_v6="off (no IPv6 in the kernel)"
    elif [[ "$IPV6" != 1 ]] && ip -6 route show table "$WTABLE" 2>/dev/null | grep -q '^unreachable default'; then
        c_v6="${C_GRY}"; t_v6="off (IPv4 only; a connection to an IPv6 address is refused)"
    elif [[ "$IPV6" != 1 ]]; then
        c_v6="${C_RED}"; t_v6="off, and NO unreachable route in table ${WTABLE}: IPv6 leaves from the server's own address"
    elif ip -6 route show table "$WTABLE" 2>/dev/null | grep -q '^unreachable default'; then
        c_v6="${C_YLW}"; t_v6="closed (no tunnel up: refused)"
    elif ! ip -6 rule show 2>/dev/null | grep -q "fwmark 0x$(printf '%x' "$FWMARK") lookup ${WTABLE}"; then
        c_v6="${C_RED}"; t_v6="MISSING (fwmark ${FWMARK} → table ${WTABLE})"
    elif ! ip -6 route show table "$WTABLE" 2>/dev/null | grep -q '^default'; then
        c_v6="${C_RED}"; t_v6="NO ROUTE in table ${WTABLE}"
    else
        c_v6="${C_GRN}"; t_v6="ok (via $(ip -6 route show table "$WTABLE" 2>/dev/null | grep -oP '\bdev \K\S+' | head -1))"
    fi

    # Kernel uses max(conf.all, conf.<iface>); reporting either one alone would
    # be misleading, so compute the value the kernel actually enforces on each
    # interface and show the worst: strict anywhere, else loose anywhere, else off.
    rp_all=$(cat /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null || echo 0)
    rp_eff=0
    for i in "${IFACES[@]}"; do
        rp_if=$(cat "/proc/sys/net/ipv4/conf/${i}/rp_filter" 2>/dev/null || echo 0)
        rp_if=$(( rp_all > rp_if ? rp_all : rp_if ))
        if [[ $rp_if -eq 1 ]]; then rp_eff=1; break; fi
        [[ $rp_if -eq 2 ]] && rp_eff=2
    done
    if [[ $rp_eff -eq 1 ]]; then
        c_rp="${C_RED}"; t_rp="STRICT (=1) — return traffic will be dropped"
    else
        c_rp="${C_GRN}"; t_rp="$([[ $rp_eff -eq 0 ]] && echo "off (=0)" || echo "loose (=2)")"
    fi

    clear
    echo -e "\n  ${C_BLD}⚡ VPS-WARP STATUS${C_RST} ${C_GRY}v${version}$([[ $n -gt 1 ]] && echo ", ${n} accounts")${C_RST}"
    echo -e "  ${C_GRY}───────────────────────────────────${C_RST}\n"
    for i in "${lines[@]}"; do echo -e "$i"; done
    echo -e "   ${C_GRY}Routing:${C_RST}      ${c_rule}${t_rule}${C_RST}"
    echo -e "   ${C_GRY}IPv6:${C_RST}         ${c_v6}${t_v6}${C_RST}"
    echo -e "   ${C_GRY}rp_filter:${C_RST}    ${c_rp}${t_rp}${C_RST}"
    echo -e "\n  ${C_GRY}───────────────────────────────────${C_RST}"
    echo -e "   ${C_GRY}Commands:${C_RST} start | stop | restart | rotate | log | update | uninstall\n"
}

# Force a new Cloudflare endpoint, i.e. a new draw of the egress machine, for
# every account or the one named. The local port stays: picked once at install,
# it makes the endpoint the key to the exit (same endpoint = same exit).
# `restart` deliberately does NOT rotate — keeping a working endpoint across
# restarts is usually what you want.
function rotate_endpoint {
    local i ep pub conf k aips
    local -a list
    mapfile -t list < <(targets "$1")
    [[ ${#list[@]} -gt 0 ]] || exit 1
    for i in "${list[@]}"; do
        conf="/etc/wireguard/${i}.conf"
        ep=$(random_endpoint)
        pub=$(wg show "$i" peers 2>/dev/null | head -1)
        if [[ -n "$pub" ]]; then
            # Tunnel is up: swap the endpoint live (drop and re-add the peer)
            # instead of restarting, so the route and the fwmark rule never go
            # away (see the watchdog). The allowed IPs come from the config: a
            # bare 0.0.0.0/0 here cut the account's IPv6 until the next restart
            # (5.1–5.2).
            aips=$(awk -F'=' '/^AllowedIPs/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$conf")
            wg set "$i" peer "$pub" remove 2>/dev/null
            wg set "$i" peer "$pub" endpoint "$ep" allowed-ips "${aips:-0.0.0.0/0}" persistent-keepalive 15
        fi
        sed -i "s/^Endpoint = .*/Endpoint = ${ep}/" "$conf" || {
            echo -e "  ${C_RED}✖ Error:${C_RST} cannot write $conf"; exit 1; }
        [[ -n "$pub" ]] || systemctl restart "wg-quick@${i}"
        # A manual rotation means the operator is intervening; clear the backoff
        # so the watchdog isn't still sitting in a 30-minute cooldown afterwards.
        for k in "${!IFACES[@]}"; do [[ "${IFACES[$k]}" == "$i" ]] && rm -f "${STATES[$k]}"; done
        echo -e "  ${C_GRN}✔${C_RST} ${i}: rotated to ${ep}"
    done
    sleep 2
    show_status
}

# Installed package names, one per line, sorted (same as the installer's).
pkg_list() {
    if   command -v dpkg-query &>/dev/null; then dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 == "ii" { print $2 }'
    elif command -v rpm        &>/dev/null; then rpm -qa --qf '%{NAME}\n' 2>/dev/null
    elif command -v pacman     &>/dev/null; then pacman -Qq 2>/dev/null
    elif command -v apk        &>/dev/null; then apk info 2>/dev/null
    fi | sort -u
}

# Remove the packages the installer added (PKG_FILE) and nothing else. They
# stay when another WireGuard tunnel still uses the tools, when nftables.service
# is enabled (then nftables is someone's firewall), or when the package manager
# would take more than them — something installed later depends on them.
# Sets PKG_MSG, the line uninstall prints about it.
remove_packages() {
    local pkgs=() extra rc=1
    [[ -s "$PKG_FILE" ]] && mapfile -t pkgs < <(comm -12 <(grep -E '^[A-Za-z0-9][A-Za-z0-9.+_-]*$' "$PKG_FILE" | sort -u) <(pkg_list))
    if [[ ${#pkgs[@]} -eq 0 ]]; then
        PKG_MSG="No packages to remove: the installer added none (it records them since v5.4)"; return
    fi
    if [[ -n "$(wg show interfaces 2>/dev/null)" ]] || compgen -G '/etc/wireguard/*.conf' >/dev/null; then
        PKG_MSG="Packages left installed — another WireGuard tunnel uses them: ${pkgs[*]}"; return
    fi
    if printf '%s\n' "${pkgs[@]}" | grep -qx nftables && [[ "$(systemctl is-enabled nftables 2>/dev/null)" == "enabled" ]]; then
        PKG_MSG="Packages left installed — nftables.service is enabled: ${pkgs[*]}"; return
    fi
    if command -v apt-get &>/dev/null; then
        extra=$(apt-get -s purge "${pkgs[@]}" 2>/dev/null \
            | awk '$1 == "Purg" || $1 == "Remv" { sub(/:.*/, "", $2); print $2 }' \
            | grep -vxF -f <(printf '%s\n' "${pkgs[@]}"))
        if [[ -n "$extra" ]]; then
            PKG_MSG="Packages left installed — removing them would also remove $(echo $extra): ${pkgs[*]}"; return
        fi
        DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkgs[@]}" &>/dev/null; rc=$?
    elif command -v rpm &>/dev/null; then
        rpm -e --test "${pkgs[@]}" &>/dev/null && { rpm -e "${pkgs[@]}" &>/dev/null; rc=$?; }
    elif command -v pacman &>/dev/null; then
        pacman -R --noconfirm "${pkgs[@]}" &>/dev/null; rc=$?   # refuses to break dependencies
    elif command -v apk &>/dev/null; then
        apk del "${pkgs[@]}" &>/dev/null; rc=$?                 # keeps what others depend on
    fi
    if [[ $rc -eq 0 ]]; then
        PKG_MSG="Removed the packages the installer added: ${pkgs[*]}"
    else
        PKG_MSG="Packages left installed — the package manager would not remove them alone: ${pkgs[*]}"
    fi
}

# Take our ports back out of net.ipv4.ip_local_reserved_ports (the installer's
# reserve_ports); reservations made by other software stay.
function release_ports {
    local key=/proc/sys/net/ipv4/ip_local_reserved_ports tok old=() keep=()
    rm -f "$PORTS_SYSCTL_FILE"
    [[ -w "$key" && -f "$PORTS_FILE" ]] || return 0
    mapfile -t old < <(grep -E '^[0-9]+$' "$PORTS_FILE")
    for tok in $(tr ',' ' ' < "$key"); do
        [[ " ${old[*]} " == *" ${tok} "* ]] || keep+=("$tok")
    done
    printf '%s\n' "$(IFS=,; echo "${keep[*]}")" > "$key" 2>/dev/null
}

function uninstall_self {
    local i fam cmd mss chains
    echo -e "\n  ${C_YLW}⚠${C_RST} This removes the tunnel, watchdog, CLI, all VPS-WARP state and the packages the installer added."
    echo -e "  ${C_YLW}⚠${C_RST} Take warp-out out of Xray first: once the fwmark rules are gone, its marked traffic leaves from the server's own address."
    read -r -p "  Type 'yes' to confirm: " reply
    [[ "$reply" == "yes" ]] || { echo -e "  ${C_GRY}Aborted.${C_RST}\n"; exit 0; }

    for i in "${IFACES[@]}"; do systemctl disable --now "wg-quick@${i}" &>/dev/null; done
    systemctl disable --now warp-watchdog.timer warp-watchdog.service &>/dev/null
    systemctl disable "$(basename "$GUARD_UNIT")" &>/dev/null
    rm -f /etc/systemd/system/warp-watchdog.service /etc/systemd/system/warp-watchdog.timer "$GUARD_UNIT"
    systemctl daemon-reload

    # Belt and braces: if an interface ever died without its hooks running, the
    # ip rule, the route and the nftables table survive and quietly misroute
    # later traffic. Also cleared: what the iptables MSS clamp of 5.3 and older
    # may have left — its rules, and its `mangle` tables when they hold nothing
    # but an empty POSTROUTING chain.
    while ip rule del fwmark "$FWMARK" table "$WTABLE" 2>/dev/null; do :; done
    ip route flush table "$WTABLE" 2>/dev/null
    while ip -6 rule del fwmark "$FWMARK" table "$WTABLE" 2>/dev/null; do :; done
    ip -6 route flush table "$WTABLE" 2>/dev/null
    nft delete table inet "$NFT_TABLE" 2>/dev/null
    for i in "${IFACES[@]}"; do
        for cmd in "iptables $WMSS" "ip6tables $WMSS6"; do
            mss=${cmd#* }; cmd=${cmd% *}
            command -v "$cmd" &>/dev/null || continue
            while "$cmd" -t mangle -D POSTROUTING -o "$i" -p tcp -m tcp \
                --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
        done
        ip link del "$i" 2>/dev/null
        rm -f "/etc/wireguard/${i}.conf"
    done
    if command -v nft &>/dev/null; then
        for fam in ip ip6; do
            nft list table "$fam" mangle &>/dev/null || continue
            chains=$(nft list table "$fam" mangle | awk '$1 == "chain" { print $2 }' | sort -u | tr '\n' ' ')
            [[ "$chains" == "POSTROUTING " ]] || continue
            nft list table "$fam" mangle | grep -qvE '^[[:space:]]*(table|chain|type|policy|\}|$)' && continue
            nft delete table "$fam" mangle 2>/dev/null
        done
    fi

    rm -f "$RP_SYSCTL_FILE"
    if [[ -f "$MP_SYSCTL_FILE" ]]; then
        rm -f "$MP_SYSCTL_FILE"
        sysctl -qw net.ipv4.fib_multipath_hash_policy=0
    fi
    release_ports
    sysctl --system &>/dev/null
    remove_packages
    rm -rf "$APP_DIR" "$STATE_DIR" "$DRAIN_DIR" "${DRAIN_DIR}.lock"
    rm -f /usr/local/bin/wgcf
    echo -e "  ${C_GRN}✔${C_RST} VPS-WARP removed."
    echo -e "  ${C_GRY}${PKG_MSG}${C_RST}\n"
    rm -f /usr/local/bin/vps-warp
}

# Self-update: fetch the latest installer, compare versions, reinstall if newer.
# `vps-warp update --force` reinstalls even when versions match.
function update_self {
    local force="$1" tmp remote local_v newest rc
    echo -e "\n  ${C_CYN}▶${C_RST} ${C_BLD}Checking for updates...${C_RST}"
    tmp=$(mktemp) || { echo -e "  ${C_RED}✖ Error:${C_RST} mktemp failed"; exit 1; }
    # -f: fail on HTTP errors so we never run an error page as a script.
    curl -fsSL -m 30 "$RAW_URL" -o "$tmp" || { rm -f "$tmp"; echo -e "  ${C_RED}✖ Error:${C_RST} download failed"; exit 1; }

    remote=$(grep -m1 -oP '^SCRIPT_VERSION="\K[^"]+' "$tmp")
    [[ -z "$remote" ]] && { rm -f "$tmp"; echo -e "  ${C_RED}✖ Error:${C_RST} cannot read remote version"; exit 1; }
    local_v=$(cat "$VERSION_FILE" 2>/dev/null || echo "0")

    newest=$(printf '%s\n%s\n' "$local_v" "$remote" | sort -V | tail -1)
    if [[ "$force" != "--force" && "$remote" == "$local_v" ]]; then
        rm -f "$tmp"
        echo -e "  ${C_GRN}✔${C_RST} Already up to date (v${local_v})"
        exit 0
    fi
    if [[ "$force" != "--force" && "$newest" == "$local_v" ]]; then
        rm -f "$tmp"
        echo -e "  ${C_YLW}⚠${C_RST} Installed v${local_v} is newer than remote v${remote}; use --force to reinstall"
        exit 0
    fi

    echo -e "  ${C_GRN}✔${C_RST} Updating v${local_v} → v${remote}"
    chmod +x "$tmp"
    bash "$tmp"
    rc=$?
    rm -f "$tmp"
    exit $rc
}

case "$1" in
    start|stop|restart)
        mapfile -t list < <(targets "$2")
        [[ ${#list[@]} -gt 0 ]] || exit 1
        for i in "${list[@]}"; do systemctl "$1" "wg-quick@${i}"; done
        sleep 1; show_status ;;
    rotate)    rotate_endpoint "$2" ;;
    log)       journalctl -u warp-watchdog.service -f ;;
    update)    update_self "$2" ;;
    uninstall) uninstall_self ;;
    status|"") show_status ;;
    *)         echo "Usage: vps-warp {status|start|stop|restart|rotate|log|update|uninstall}"
               echo "       start, stop, restart and rotate take an interface name to act on one account (default: all)"
               exit 1 ;;
esac
CLIEOF
chmod 755 /usr/local/bin/vps-warp

# Record installed version and number of accounts so `vps-warp update` can
# compare against the remote and keep the accounts.
mkdir -p "$STATE_DIR"
printf '%s\n' "$SCRIPT_VERSION" > "$VERSION_FILE"
printf '%s\n' "$ACCOUNTS" > "$ACCOUNTS_FILE"

# Everything is installed, the watchdog included; the interfaces that did not
# come up (step 7) are left to it, and the run still reports the failure.
[[ ${#START_FAILED[@]} -gt 0 ]] && fail "$(t "start_some_err") ${START_FAILED[*]}. $(t "start_some_hint")"

# Finish
echo -e "\n  🎉 ${C_GRN}${C_BLD}$(t "finish")${C_RST}"
echo -e "  📌 ${C_BLD}Xray / Remnawave Outbound IP:${C_RST} ${C_CYN}${WARP_LOCAL_IP}${C_RST} ${C_GRY}(use as 'sendThrough')${C_RST}"
echo -e "  📌 ${C_BLD}fwmark for sockopt.mark:${C_RST} ${C_CYN}${WARP_FWMARK}${C_RST} ${C_GRY}(routes into table ${WARP_TABLE})${C_RST}"
if [[ $USE_IPV6 -eq 1 ]]; then
    echo -e "  📌 ${C_BLD}IPv6:${C_RST} ${C_CYN}on${C_RST} ${C_GRY}(Xray domainStrategy \"ForceIPv4v6\" reaches IPv6-only sites too)${C_RST}"
else
    echo -e "  📌 ${C_BLD}IPv6:${C_RST} ${C_CYN}off${C_RST} ${C_GRY}(a connection to an IPv6 address is refused; keep Xray domainStrategy \"ForceIPv4\" so names are not tried over IPv6)${C_RST}"
fi
if [[ $ACCOUNTS -gt 1 ]]; then
    echo -e "  📌 ${C_BLD}WARP accounts:${C_RST} ${C_CYN}${ACCOUNTS}${C_RST} ${C_GRY}(${IFACES[*]}; only sockopt.mark spreads over them)${C_RST}"
fi
echo -e "  👉 $(t "help"): ${C_CYN}vps-warp${C_RST}\n"

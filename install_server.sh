#!/usr/bin/env bash
#
# install_server.sh - Hysteria 2 server installer, revised for Hysteria2-install.
# SPDX-License-Identifier: MIT
# Copyright (c) 2023 Aperture Internet Laboratory
#
# 以 root 运行 bash install_server.sh --help 查看用法。
set -euo pipefail
umask 077
export LC_ALL=C

BINARY=/usr/local/bin/hysteria
UNIT_DIR=/etc/systemd/system
SERVICE=hysteria-server.service
UNIT=$UNIT_DIR/$SERVICE
TEMPLATE=$UNIT_DIR/hysteria-server@.service
CONFIG=/etc/hysteria/config.yaml
RELEASES=https://github.com/HyNetworks/hysteria/releases
MANIFEST_2140=ab844879a3323b948c2fcd338c4d06a888255e44963b985ac98cd4b32e8a5627
VERSION_RE='^v2\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-?[a-zA-Z][a-zA-Z0-9.-]*)?$'

action=install
force=0
local_file=
version=
arch=${ARCHITECTURE:-}
use_systemd=1
service_user=${HYSTERIA_USER:-}
service_home=${HYSTERIA_HOME_DIR:-}
service_group=
work=
stage=
transaction=0
created_user=0
restore_boot=
restore_running=0
declare -a active_units=() changed=() created_dirs=()

die() {
    printf '错误：%s\n' "$1" >&2
    exit "${2:-1}"
}

usage() {
    cat <<'HELP'
Hysteria 2 服务安装器
  bash install_server.sh                  安装或升级到最新稳定版
  bash install_server.sh --check          检查是否有新版本（-c）
  bash install_server.sh --version v2.14.0  安装指定版本
  bash install_server.sh --local 文件     安装可信的本地内核（-l）
  bash install_server.sh --force          强制重装（-f，可与指定版本或本地文件合用）
  bash install_server.sh --remove         卸载默认服务及内核，保留配置、证书和账号
  bash install_server.sh --help           查看帮助（-h）

首次安装只生成示例配置，配置完成后再手动启动服务。
升级仅重启原来正在运行的服务。其他实例使用共享内核时停止卸载。
HELP
}

parse_arguments() {
    while (( $# )); do
        case $1 in
            -c|--check)
                [[ $action != remove ]] || die '--check 与 --remove 冲突' 22
                action=check ;;
            --remove)
                [[ $action != check ]] || die '--remove 与 --check 冲突' 22
                action=remove ;;
            -f|--force) force=1 ;;
            -h|--help) usage; exit 0 ;;
            -l|--local)
                [[ -z $local_file && -n ${2:-} && $2 != -* ]] || die '--local 需要一个本地文件路径' 22
                local_file=$2
                shift ;;
            --version)
                [[ -z $version && ${2:-} =~ $VERSION_RE ]] || die '请指定一个有效版本，例如 v2.14.0' 22
                version=$2
                shift ;;
            *) die "未知参数：$1" 22 ;;
        esac
        shift
    done
    if [[ $action != install && ( -n $version || -n $local_file || $force == 1 ) ]]; then
        die '--check 和 --remove 均不能与安装参数合用' 22
    fi
    [[ -z $version || -z $local_file ]] || die '--local 和 --version 不能合用' 22
}

require_permissions() {
    if (( EUID == 0 )) || [[ $action == check || ${FORCE_NO_ROOT:-} == 1 ]]; then
        return
    fi
    command -v sudo >/dev/null || die '请以 root 身份运行。' 13
    [[ -f $0 && -r $0 ]] || die '请保存脚本到本地，再以 root 身份运行。' 13
    local key
    local -a settings=()
    for key in ARCHITECTURE OPERATING_SYSTEM HYSTERIA_USER HYSTERIA_HOME_DIR FORCE_NO_SYSTEMD PACKAGE_MANAGEMENT_INSTALL; do
        if [[ -n ${!key:-} ]]; then
            settings+=("$key=${!key}")
        fi
    done
    exec sudo env "${settings[@]}" bash -- "$0" "$@"
}

check_environment() {
    [[ ${OPERATING_SYSTEM:-$(uname -s)} == [Ll]inux ]] || die '仅支持 Linux。'
    if [[ $action != check ]]; then
        case ${FORCE_NO_SYSTEMD:-0} in
            2) use_systemd=0 ;;
            1) ;;
            0) [[ -d /run/systemd/system ]] || die '当前系统未运行 systemd。' ;;
            *) die 'FORCE_NO_SYSTEMD 仅支持 0、1 或 2。' ;;
        esac
        if (( use_systemd )); then
            command -v systemctl >/dev/null || die '缺少 systemctl。'
        fi
        command -v flock >/dev/null || die '请安装 util-linux 以提供 flock。'
        exec 9>/run/hysteria-server-install.lock
        flock -n 9 || die '另一次安装或卸载正在运行。'
    fi
    if [[ $action == install ]]; then
        command -v sha256sum >/dev/null || die '请安装 coreutils 以提供 sha256sum。'
        if [[ -n $local_file ]]; then
            [[ -s $local_file && -f $local_file && -r $local_file ]] || die '本地内核文件不存在、为空或不可读。'
            return
        fi
        detect_arch
    fi
    if [[ $action != remove ]] && ! command -v curl >/dev/null; then
        (( EUID == 0 )) || die '请先安装 curl 和 ca-certificates。'
        if [[ -n ${PACKAGE_MANAGEMENT_INSTALL:-} ]]; then
            local -a pkg
            read -r -a pkg <<<"$PACKAGE_MANAGEMENT_INSTALL"
            "${pkg[@]}" curl ca-certificates
        elif command -v apt-get >/dev/null; then
            apt-get update
            apt-get install -y --no-install-recommends curl ca-certificates
        elif command -v dnf >/dev/null; then
            dnf install -y curl ca-certificates
        elif command -v yum >/dev/null; then
            yum install -y curl ca-certificates
        elif command -v zypper >/dev/null; then
            zypper --non-interactive install curl ca-certificates
        elif command -v pacman >/dev/null; then
            pacman -S --needed --noconfirm curl ca-certificates
        else
            die '请先安装 curl 和 ca-certificates。'
        fi
    fi
}

detect_arch() {
    case ${arch:-$(uname -m)} in
        x86_64|amd64) arch=amd64 ;;
        i386|i486|i586|i686|386) arch=386 ;;
        armv5tel|armv5) arch=armv5 ;;
        armv6l|armv7|armv7l|arm) arch=arm ;;
        armv8|arm64|aarch64) arch=arm64 ;;
        mips|mips64|mips64le|mipsel|mipsle) arch=mipsle ;;
        loongarch64|loong64) arch=loong64 ;;
        s390x|riscv64) arch=${arch:-$(uname -m)} ;;
        amd64-avx|mipsle-sf) ;;
        *) die "没有匹配的 Linux 发布包：${arch:-$(uname -m)}" 8 ;;
    esac
}

fetch() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 180 --retry 3 --retry-delay 2 "$@"
}

latest_version() {
    local url tag
    url=$(fetch -I -o /dev/null -w '%{url_effective}' "$RELEASES/latest") || die '获取最新版本失败。' 11
    if [[ $url =~ ^https://github\.com/(HyNetworks|apernet)/hysteria/releases/tag/app(/|%2[Ff])(v2\.[0-9]+\.[0-9]+)$ ]]; then
        tag=${BASH_REMATCH[3]}
        printf '%s\n' "$tag"
    else
        die '无法识别最新稳定版本，请稍后重试。' 11
    fi
}

binary_version() {
    local output tag
    output=$("$1" version 2>/dev/null) || return 1
    tag=$(awk '$1 == "Version:" {print $2}' <<<"$output")
    [[ $tag =~ $VERSION_RE ]] || return 1
    printf '%s\n' "$tag"
}

# 远端 latest 是稳定版本。相同数字版本的预发布版排在正式版之前。
is_older() {
    local current=$1 latest=$2 base first
    base=${current#v}
    base=v${base%%[a-zA-Z]*}
    base=${base%-}
    if [[ $base == "$latest" ]]; then
        [[ $current != "$latest" ]]
        return
    fi
    first=$(printf '%s\n' "$base" "$latest" | sort -V | head -n 1)
    [[ $first == "$base" ]]
}

digest() {
    local result
    result=$(sha256sum <"$1") || return 1
    printf '%s\n' "${result%% *}"
}

fetch_manifest() {
    local name="hysteria-linux-$arch" manifest="$work/hashes.txt"
    fetch -o "$manifest" "$RELEASES/download/app/$version/hashes.txt"
    if [[ $version == v2.14.0 ]]; then
        [[ $(digest "$manifest") == "$MANIFEST_2140" ]] || die 'v2.14.0 发布清单校验失败。'
    fi
    expected=$(awk -v name="$name" '
        { sub(/^\*/, "", $2); sub(/^build\//, "", $2) }
        $2 == name && NF == 2 { print $1 }
    ' "$manifest")
    [[ $expected =~ ^[a-f0-9]{64}$ ]] || die '清单中没有唯一匹配的内核摘要。'
}

check_updates() {
    local latest current
    latest=$(latest_version)
    if [[ ! -e $BINARY ]]; then
        printf '尚未安装，可用版本 %s。\n' "$latest"
        return
    fi
    current=$(binary_version "$BINARY") || die '无法读取当前版本，请检查已有内核。'
    if is_older "$current" "$latest"; then
        printf '发现更新：%s → %s\n' "$current" "$latest"
    elif [[ $current == "$latest" ]]; then
        printf '已是最新稳定版 %s。\n' "$current"
    else
        printf '本地版本 %s 高于最新稳定版 %s。\n' "$current" "$latest"
    fi
}

# 只跟踪实际修改的文件。备份失败时不改动目标，恢复失败时保留现场。
save_file() {
    local path=$1
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] || die "目标不是普通文件：$path"
    if [[ -f $path ]]; then
        mkdir -p -- "$work/backup${path%/*}"
        cp -a -- "$path" "$work/backup$path"
    fi
    changed+=("$path")
}

make_directory() {
    local path=$1 mode=$2
    if [[ ! -d $path ]]; then
        mkdir -m "$mode" -- "$path"
        created_dirs+=("$path")
    fi
}

publish() {
    local path=$1
    save_file "$path"
    mv -fT -- "$stage" "$path"
    stage=
    if command -v restorecon >/dev/null && [[ -e /sys/fs/selinux/enforce ]]; then
        restorecon "$path"
    fi
}

remove_file() {
    local path=$1
    if [[ -e $path || -L $path ]]; then
        save_file "$path"
        rm -- "$path"
    fi
}

restart_unit() {
    local unit=$1
    systemctl restart "$unit" || return 1
    sleep 1
    systemctl is-active --quiet "$unit"
}

rollback() {
    local failed=0 path i unit
    printf '操作中断，正在恢复文件和服务状态。\n' >&2
    for ((i=${#changed[@]}-1; i>=0; i--)); do
        path=${changed[i]}
        if [[ -f $work/backup$path ]]; then
            cp -a --remove-destination -- "$work/backup$path" "$path" &&
                cmp -s -- "$work/backup$path" "$path" || failed=1
        else
            rm -f -- "$path" || failed=1
        fi
    done
    if (( use_systemd )); then
        if (( ${#changed[@]} )); then
            systemctl daemon-reload || failed=1
        fi
        case $restore_boot in
            enabled) systemctl enable "$SERVICE" || failed=1 ;;
            enabled-runtime) systemctl enable --runtime "$SERVICE" || failed=1 ;;
        esac
        if (( restore_running )); then
            for unit in "${active_units[@]}"; do
                restart_unit "$unit" || failed=1
            done
        fi
    fi
    if (( created_user )); then
        userdel "$service_user" || failed=1
    fi
    for ((i=${#created_dirs[@]}-1; i>=0; i--)); do
        rmdir -- "${created_dirs[i]}" || failed=1
    done
    return "$failed"
}

finish() {
    local code=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ -n $stage ]]; then
        rm -f -- "$stage"
    fi
    if (( transaction )); then
        if (( code == 0 )); then code=1; fi
        if ! rollback; then
            printf '恢复未完成，请检查服务。备份保存在 %s\n' "$work" >&2
            exit "$code"
        fi
        printf '已回滚本次变更。\n' >&2
    fi
    if [[ -n $work ]]; then
        rm -rf -- "$work"
    fi
    exit "$code"
}

read_active_units() {
    local output unit
    output=$(systemctl list-units --type=service --state=active,activating,reloading \
        --plain --no-pager --no-legend 'hysteria-server*.service')
    while read -r unit _; do
        if [[ $unit == "$SERVICE" || $unit == hysteria-server@?*.service ]]; then
            active_units+=("$unit")
        fi
    done <<<"$output"
}

check_shared_units() {
    local unit output
    for unit in "${active_units[@]}"; do
        [[ $unit == "$SERVICE" ]] || die "实例 $unit 仍在运行，已保留共享内核和服务模板。"
    done
    output=$(systemctl list-unit-files --type=service --no-legend --no-pager 'hysteria-server@*.service')
    while read -r unit _; do
        if [[ $unit == hysteria-server@?*.service ]]; then
            die "仍有实例 $unit 使用共享服务模板，请先处理该实例。"
        fi
    done <<<"$output"
}

# 已有服务以 systemd 的有效设置为准，包含 drop-in 及独立用户组。
resolve_identity() {
    local account home
    if (( use_systemd )) && [[ -f $UNIT ]]; then
        service_user=$(systemctl show -p User --value "$SERVICE")
        service_group=$(systemctl show -p Group --value "$SERVICE")
        service_user=${service_user:-root}
    fi
    service_user=${service_user:-hysteria}
    if account=$(getent passwd "$service_user"); then
        IFS=: read -r _ _ _ _ _ home _ <<<"$account"
        service_home=${service_home:-$home}
        if [[ -z $service_group ]]; then
            service_group=$(id -gn "$service_user")
        fi
    else
        [[ ! -f $UNIT ]] || die "原服务账号 $service_user 不存在，请先恢复账号。"
        [[ $service_user =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || die '服务账号名称无效。'
        service_home=${service_home:-/var/lib/$service_user}
        service_group=$service_user
        local -a group_option=(-U)
        if getent group "$service_group" >/dev/null; then
            group_option=(-g "$service_group")
        fi
        useradd -r -M "${group_option[@]}" -d "$service_home" -s /usr/sbin/nologin "$service_user"
        created_user=1
    fi
    getent group "$service_group" >/dev/null || die "找不到服务用户组 $service_group。"
    [[ $service_home == /* && $service_home != *$'\n'* ]] || die '服务工作目录必须为绝对路径。'
    if [[ ! -d $service_home && ! -f $UNIT ]]; then
        make_directory "$service_home" 0750
        chown -- "$service_user:$service_group" "$service_home"
    fi
}

install_example() {
    if [[ -e $CONFIG || -L $CONFIG ]]; then
        [[ -f $CONFIG ]] || die "已有配置文件不可用：$CONFIG"
        return 0
    fi
    make_directory "${CONFIG%/*}" 0755
    stage=$(mktemp "$CONFIG.tmp.XXXXXXXX")
    local password
    password=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
    [[ $password =~ ^[0-9a-f]{48}$ ]] || die '随机密码生成失败。'
    cat >"$stage" <<EOF
# 启动前请将占位域名和邮箱改成自己的信息。
listen: :443
acme:
  domains:
    - your.domain.net
  email: your@email.com
auth:
  type: password
  password: "$password"
masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true
EOF
    chown "root:$service_group" "$stage"
    chmod 0640 "$stage"
    publish "$CONFIG"
}

install_unit() {
    local path=$1 name=$2
    if [[ -e $path || -L $path ]]; then
        [[ -f $path ]] || die "已有服务文件不可用：$path"
        return 0
    fi
    stage=$(mktemp "$path.tmp.XXXXXXXX")
    cat >"$stage" <<EOF
[Unit]
Description=Hysteria Server Service ($name.yaml)
After=network.target

[Service]
Type=simple
ExecStart=$BINARY server --config ${CONFIG%/*}/$name.yaml
WorkingDirectory=$service_home
User=$service_user
Group=$service_group
Environment=HYSTERIA_LOG_LEVEL=info
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$stage"
    publish "$path"
}

install_server() {
    local current='' candidate expected actual unit
    if [[ -f $BINARY ]]; then
        if ! current=$(binary_version "$BINARY"); then
            [[ $force == 1 ]] || die '已有内核版本无法识别，请检查是否为旧版，确认后可用 --force 修复。'
        fi
    fi
    if [[ -n $local_file ]]; then
        candidate=$local_file
        expected=$(digest "$candidate")
    else
        if [[ -z $version ]]; then
            version=$(latest_version)
            if [[ -n $current && $version != "$current" ]] && ! is_older "$current" "$version"; then
                printf '当前版本 %s 高于最新稳定版 %s，已保留。\n' "$current" "$version"
                return 0
            fi
        fi
        fetch_manifest
        candidate=$work/hysteria
    fi
    if [[ -n $current && $force == 0 && -f $CONFIG && ( $use_systemd == 0 || ( -f $UNIT && -f $TEMPLATE ) ) ]]; then
        if [[ $(digest "$BINARY") == "$expected" && ( -z $version || $current == "$version" ) ]]; then
            printf '内核版本 %s 和摘要均相同，已跳过重装。\n' "$current"
            return 0
        fi
    fi
    if [[ -z $local_file ]]; then
        fetch -o "$candidate" "$RELEASES/download/app/$version/hysteria-linux-$arch"
    fi
    transaction=1
    make_directory "${BINARY%/*}" 0755
    stage=$(mktemp "$BINARY.tmp.XXXXXXXX")
    install -m 0700 -- "$candidate" "$stage"
    [[ $(digest "$stage") == "$expected" ]] || die '内核 SHA-256 校验失败。'
    actual=$(binary_version "$stage") || die '无法运行新内核或版本不属于 Hysteria 2。'
    [[ -z $version || $actual == "$version" ]] || die '发布版本与实际内核版本不一致。'
    if (( use_systemd )); then
        read_active_units
    fi
    if [[ ! -f $CONFIG || ( $use_systemd == 1 && ( ! -f $UNIT || ! -f $TEMPLATE ) ) ]]; then
        resolve_identity
    fi
    chmod 0755 "$stage"
    publish "$BINARY"
    install_example
    if (( use_systemd )); then
        install_unit "$UNIT" config
        install_unit "$TEMPLATE" '%i'
        systemctl daemon-reload
        restore_running=1
        for unit in "${active_units[@]}"; do
            restart_unit "$unit" || die "服务 $unit 重启失败。"
        done
    fi
    transaction=0
    printf 'Hysteria %s 安装完成。\n' "$actual"
    if (( use_systemd && ! ${#active_units[@]} )); then
        printf '查看配置 %s，确认后可运行 systemctl start %s。\n' "$CONFIG" "$SERVICE"
    fi
}

remove_server() {
    local boot
    if (( use_systemd )); then
        read_active_units
        check_shared_units
        boot=not-found
        if [[ -e $UNIT ]]; then
            if ! boot=$(systemctl is-enabled "$SERVICE" 2>/dev/null); then
                case $boot in
                    disabled|static|indirect|masked|masked-runtime) ;;
                    *) die '无法确认开机自启状态，已中止卸载。' ;;
                esac
            fi
        fi
    fi
    transaction=1
    if (( use_systemd )); then
        case $boot in
            enabled)
                restore_boot=$boot
                systemctl disable "$SERVICE" ;;
            enabled-runtime)
                restore_boot=$boot
                systemctl disable --runtime "$SERVICE" ;;
        esac
        if (( ${#active_units[@]} )); then
            restore_running=1
            systemctl stop "$SERVICE"
        fi
        remove_file "$UNIT"
        remove_file "$TEMPLATE"
        systemctl daemon-reload
    fi
    remove_file "$BINARY"
    transaction=0
    printf '卸载完成，保留配置、证书和服务账号。\n'
}

main() {
    parse_arguments "$@"
    require_permissions "$@"
    check_environment
    if [[ $action == check ]]; then
        check_updates
        return 0
    fi
    work=$(mktemp -d /var/tmp/hysteria-install.XXXXXXXX)
    trap finish EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $action == remove ]]; then
        remove_server
    else
        install_server
    fi
}

main "$@"

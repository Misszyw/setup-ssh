#!/usr/bin/env bash
# ============================================================================
# setup-ssh.sh  v9.0  (2026-12-16)
#
# 自动识别 Linux 发行版 → 体检/自愈软件源 → 安装 openssh-server → 配置 → 启动 → 验证
#
# v9.0 相对旧版的关键改动（都来自 Debian 13 实机失败）：
#   1. apt 输出不再被吞：所有命令原始输出进日志，失败时打印 Err/E:/W: 要点 + 人的处置建议
#   2. 软件源体检 + 自愈：识别空源/CD-ROM 源/被 Enabled: no 关闭的源/坏镜像，
#      逐个镜像源试到能提供 openssh-server 为止（换源前完整备份，附 restore.sh）
#   3. 安装降级链：apt → 本地 deb → 纯 bash(/dev/tcp) 直取 .deb，三层都失败才报错
#   4. Debian 13 专属坑：needrestart 交互卡住、dpkg 锁、ssh.socket 套接字激活、
#      OpenSSH 10 不再支持 DSA（残留 DSA host key 会让 sshd 起不来）
#   5. 提权自处理：sudo 不可用时自动改走 su -，不再出现"sudo 提示 → sudo 又用不了"的死循环
#   6. 验证升级：读到 SSH-2.0 banner 才算通（socket 激活下 TCP 通不等于 sshd 起得来）
#
# 用法:
#   sudo bash setup-ssh.sh                       # 全自动
#   sudo bash setup-ssh.sh --port=2222           # 自定义端口
#   sudo bash setup-ssh.sh --diagnose            # 只体检不改动（先跑这个看 "为什么装不上"）
#   sudo bash setup-ssh.sh --mirror=http://mirrors.ustc.edu.cn/debian   # 指定源站
#   sudo bash setup-ssh.sh --deb-dir=/root/debs  # 用本地 .deb 离线装
#   sudo bash setup-ssh.sh --root-login[=密码]   # 允许 root 密码登录
#   sudo bash setup-ssh.sh --create-user=名称[:密码]
#   sudo bash setup-ssh.sh --no-firewall --no-recommends --ipv6 --keep-sources -y
#
# 需要 bash 与 root（脚本会自己提权）。日志: /var/log/setup-ssh-*.log
# ============================================================================

set -Eeuo pipefail

SCRIPT_VER="9.0"
PORT=22
SKIP_FIREWALL=0
CREATE_USER_ARG=""
ROOT_LOGIN_ARG=""
MIRROR=""
FORCE_IPV4=1
DIAGNOSE=0
DEB_DIR=""
ASSUME_YES=0
FIX_SOURCES=1
USE_RECOMMENDS=1

usage() {
    cat <<'UEOF'
setup-ssh.sh v9.0 —— Linux 一键装 OpenSSH 服务端并保证可直连

用法:
  sudo bash setup-ssh.sh                            全自动
  sudo bash setup-ssh.sh --port=2222                自定义端口
  sudo bash setup-ssh.sh --diagnose                 只体检不改动（装不上先跑这个）
  sudo bash setup-ssh.sh --mirror=http://mirrors.ustc.edu.cn/debian
  sudo bash setup-ssh.sh --deb-dir=/root/debs       用本地 .deb 离线装
  sudo bash setup-ssh.sh --root-login[=密码]        允许 root 密码登录
  sudo bash setup-ssh.sh --create-user=名称[:密码]
  sudo bash setup-ssh.sh --no-firewall --no-recommends --ipv6 --keep-sources -y

关键行为:
  * apt 的原始输出全部进日志，失败时打印 Err/E:/W: 要点 + 处置建议（不再出现假的"完成"）
  * 软件源不可用时自动体检/换源，换源前备份到 /var/backups/setup-ssh 并生成 restore.sh
  * 安装三级降级: apt → 本地 deb → 纯 bash(/dev/tcp) 直取 .deb
  * 日志: /var/log/setup-ssh-<时间>.log
UEOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --port)          [[ $# -ge 2 ]] || { echo "[!] --port 缺少参数" >&2; exit 2; }; PORT="$2"; shift 2 ;;
        --port=*)        PORT="${1#--port=}"; shift ;;
        --no-firewall)   SKIP_FIREWALL=1; shift ;;
        --no-recommends) USE_RECOMMENDS=0; shift ;;
        --ipv6)          FORCE_IPV4=0; shift ;;
        --diagnose)      DIAGNOSE=1; shift ;;
        --keep-sources)  FIX_SOURCES=0; shift ;;
        --mirror)        [[ $# -ge 2 ]] || { echo "[!] --mirror 缺少参数" >&2; exit 2; }; MIRROR="$2"; shift 2 ;;
        --mirror=*)      MIRROR="${1#--mirror=}"; shift ;;
        --deb-dir)       [[ $# -ge 2 ]] || { echo "[!] --deb-dir 缺少参数" >&2; exit 2; }; DEB_DIR="$2"; shift 2 ;;
        --deb-dir=*)     DEB_DIR="${1#--deb-dir=}"; shift ;;
        -y|--yes)        ASSUME_YES=1; shift ;;
        --root-login)    ROOT_LOGIN_ARG="auto"; shift ;;
        --root-login=*)  ROOT_LOGIN_ARG="${1#--root-login=}"; shift ;;
        --create-user=*) CREATE_USER_ARG="${1#--create-user=}"; shift ;;
        --version)       echo "setup-ssh.sh $SCRIPT_VER"; exit 0 ;;
        -h|--help)       usage; exit 0 ;;
        *) echo "[!] 未知参数: $1（--help 看用法）" >&2; exit 2 ;;
    esac
done

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_YEL=$'\033[33m'; C_GRN=$'\033[32m'; C_CYN=$'\033[36m'; C_MAG=$'\033[35m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
    C_RED=''; C_YEL=''; C_GRN=''; C_CYN=''; C_MAG=''; C_DIM=''; C_RST=''
fi

log()  { printf '%s[*]%s %s\n' "$C_CYN" "$C_RST" "$*"; }
ok()   { printf '%s[✓]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$*"; }
err()  { printf '%s[✗]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RST"; }

# ---------- 日志 ----------
LOG=""
init_log() {
    local d=/var/log
    [[ -d $d && -w $d ]] || d=/tmp
    LOG="$d/setup-ssh-$(date +%Y%m%d-%H%M%S).log"
    if ! : > "$LOG" 2>/dev/null; then LOG="/tmp/setup-ssh-$(date +%s).log"; : > "$LOG"; fi
    printf '==== setup-ssh.sh %s start %s ====\n' "$SCRIPT_VER" "$(date -Is)" >> "$LOG"
}
init_log

on_err() {
    local rc=$?
    err "脚本在第 ${1:-?} 行异常中止（rc=$rc，命令: ${2:-?}）"
    if [[ -s ${LOG:-} ]]; then
        printf '    ── 日志尾部（完整: %s）──\n' "$LOG"
        tail -n 25 "$LOG" 2>/dev/null | sed 's/^/    /' || true
    fi
    exit "$rc"
}
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

# ---------- 步骤框架 ----------
STEP_TOTAL=11
STEP_NUM=0
STEP_START=0

show_step() {
    local title="$1" expect="${2:-}" hint="${3:-}"
    STEP_NUM=$((STEP_NUM + 1))
    STEP_START=$SECONDS
    printf '\n%s============================================================%s\n' "$C_MAG" "$C_RST"
    printf '%s  步骤 %s/%s: %s%s\n' "$C_MAG" "$STEP_NUM" "$STEP_TOTAL" "$title" "$C_RST"
    [[ -n $expect ]] && printf '    - 预计: %s\n' "$expect"
    [[ -n $hint ]]   && printf '    - 说明: %s\n' "$hint"
    return 0
}

end_step() { printf '    - 耗时: %ss\n' "$(( SECONDS - STEP_START ))"; }

# 统一执行入口：输出只进日志，失败时打印要点。绝不再出现"假的完成"。
TAILN=25
run_logged() {
    local desc="$1"; shift
    local t0=$SECONDS rc=0
    printf '%s[*]%s %s ... ' "$C_CYN" "$C_RST" "$desc"
    if "$@" >>"$LOG" 2>&1; then
        printf '%s[✓]%s %ss\n' "$C_GRN" "$C_RST" "$(( SECONDS - t0 ))"
        return 0
    fi
    rc=$?
    printf '%s[✗]%s %ss (rc=%s)\n' "$C_RED" "$C_RST" "$(( SECONDS - t0 ))" "$rc"
    printf '    ── 输出尾部（完整日志: %s）──\n' "$LOG"
    tail -n "$TAILN" "$LOG" 2>/dev/null | sed 's/^/    /' >&2 || true
    return "$rc"
}

# ---------- 提权 ----------
require_root() {
    [[ ${EUID:-$((id -u))} -eq 0 ]] && return 0
    local me sudfix
    me=$(id -un 2>/dev/null || echo '<用户>')
    sudfix="su - -c 'usermod -aG sudo ${me}' && 重新登录后再执行"
    warn "当前不是 root（$me），尝试自动提权 ..."
    if command -v sudo >/dev/null 2>&1; then
        local probe
        probe=$(sudo -n -l 2>&1 || true)
        if printf '%s' "$probe" | grep -qi 'not in the sudoers'; then
            warn "$me 不在 sudoers 里（这就是上次 sudo 直接失败的原因）"
        elif sudo -n true 2>/dev/null; then
            log "用 sudo -n 重新执行"; exec sudo -n -- bash "$0" "$@"
        elif [[ -t 0 ]]; then
            log "用 sudo 重新执行（可能要输密码）"; exec sudo -- bash "$0" "$@"
        else
            warn "sudo 需要密码但当前不是交互终端"
        fi
    else
        warn "系统未安装 sudo"
    fi
    if [[ -t 0 ]] && command -v su >/dev/null 2>&1; then
        log "改用 su - 提权（输入 root 密码）"
        local cmd
        cmd=$(printf '%q ' bash "$0" "$@")
        exec su - -c "$cmd"
    fi
    err "无法自动提权。请以 root 执行，或先修好 sudo："
    err "  $sudfix"
    err "  或直接: su - 然后 bash $0"
    exit 1
}

if [[ $DIAGNOSE -eq 0 ]]; then
    require_root "$@"
else
    if [[ ${EUID:-$((id -u))} -ne 0 ]]; then
        warn "体检模式非 root，部分信息（/etc/shadow、dpkg 状态）读不到"
    fi
fi

log "setup-ssh.sh v$SCRIPT_VER，日志: $LOG"

# ============================================================
# 系统识别（静默，只设变量）
# ============================================================
DISTRO_ID="unknown"; DISTRO_LIKE=""; PRETTY_NAME=""; VERSION_ID=""; CODENAME=""; DISTRO_SPEC="other"
FAMILY=""; PM=""; PM_UPDATE=0; PKG=""

osr_get() {
    local key="$1" file=""
    for file in /etc/os-release /usr/lib/os-release; do
        [[ -r $file ]] || continue
        awk -F= -v k="$key" '$1==k{gsub(/^"|"$/,"",$2); print $2; exit}' "$file"
        return 0
    done
}

detect_os() {
    DISTRO_ID=$(osr_get ID || true)
    DISTRO_LIKE=$(osr_get ID_LIKE || true)
    PRETTY_NAME=$(osr_get PRETTY_NAME || true)
    VERSION_ID=$(osr_get VERSION_ID || true)
    CODENAME=$(osr_get VERSION_CODENAME || true)
    [[ -n $DISTRO_ID ]] || DISTRO_ID=unknown
    if [[ $DISTRO_ID == unknown ]]; then
        if   [[ -f /etc/redhat-release ]]; then DISTRO_ID=rhel
        elif [[ -f /etc/debian_version ]]; then DISTRO_ID=debian
        elif [[ -f /etc/alpine-release ]]; then DISTRO_ID=alpine
        elif [[ -f /etc/arch-release   ]]; then DISTRO_ID=arch
        fi
    fi
    case "$CODENAME" in
        "") if [[ -r /etc/debian_version ]]; then
                case "${VERSION_ID%%.*}" in
                    13) CODENAME=trixie ;;  12) CODENAME=bookworm ;;
                    11) CODENAME=bullseye ;; 10) CODENAME=buster ;;  9) CODENAME=stretch ;;
                esac
            fi ;;
    esac
    case "$DISTRO_ID" in
        debian|raspbian)                           FAMILY=debian ;;
        rhel|centos|rocky|almalinux|ol|fedora|nobara|amzn|amazon|opencloudos|openanolis|anolis|tencentos|tencentos-server)
                                                   FAMILY=rhel ;;
        opensuse*|sles|suse)                       FAMILY=suse ;;
        arch|manjaro|endeavouros|garuda)           FAMILY=arch ;;
        alpine)                                    FAMILY=alpine ;;
        *)
            case "$DISTRO_LIKE" in
                *debian*|*ubuntu*) FAMILY=debian ;;
                *rhel*|*fedora*|*centos*|*suse*) FAMILY=rhel ;;
                *suse*) FAMILY=suse ;;
                *arch*) FAMILY=arch ;;
                *alpine*) FAMILY=alpine ;;
                *) FAMILY=other ;;
            esac ;;
    esac
    case "$DISTRO_ID" in
        ubuntu|linuxmint|pop|elementary|zorin|neon|kubuntu|xubuntu) DISTRO_SPEC=ubuntu ;;
        debian|raspbian)                                           DISTRO_SPEC=debian ;;
        *)
            case "$DISTRO_LIKE" in
                *ubuntu*) DISTRO_SPEC=ubuntu ;;
                *debian*) DISTRO_SPEC=debian ;;
                *)        DISTRO_SPEC=other ;;
            esac ;;
    esac
    case "$FAMILY" in
        debian) PM="apt-get"; PM_UPDATE=1; PKG="openssh-server" ;;
        rhel)   if command -v dnf >/dev/null 2>&1; then PM=dnf; else PM=yum; fi; PM_UPDATE=0; PKG="openssh-server" ;;
        suse)   PM="zypper"; PM_UPDATE=1; PKG="openssh" ;;
        arch)   PM="pacman"; PM_UPDATE=1; PKG="openssh" ;;
        alpine) PM="apk";    PM_UPDATE=1; PKG="openssh-server" ;;
        *)      PM="";       PM_UPDATE=0; PKG="openssh-server" ;;
    esac
    [[ -n $PRETTY_NAME ]] || PRETTY_NAME="$DISTRO_ID ${VERSION_ID:-}"
}

detect_os

# ---------- apt 公共参数（Debian 13 三个坑：needrestart 交互 / dpkg 锁 / IPv6 黑洞） ----------
APT_OPTS=()
APT_OPTS+=( -y )
APT_OPTS+=( -o DPkg::Lock::Timeout=240 )
APT_OPTS+=( -o Dpkg::Options::=--force-confdef )
APT_OPTS+=( -o Dpkg::Options::=--force-confold )
APT_OPTS+=( -o Acquire::Retries=2 )
APT_OPTS+=( -o Acquire::http::Timeout=20 )
APT_OPTS+=( -o Acquire::https::Timeout=20 )
if (( FORCE_IPV4 )); then APT_OPTS+=( -o Acquire::ForceIPv4=true ); fi
export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

# ---------- 软件源工具 ----------
apt_src_files() {
    [[ -f /etc/apt/sources.list ]] && printf '%s\n' /etc/apt/sources.list
    if [[ -d /etc/apt/sources.list.d ]]; then
        find /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) -print 2>/dev/null | sort
    fi
    return 0
}

apt_candidate() {
    local out=""
    if command -v apt-cache >/dev/null 2>&1; then
        out=$(apt-cache policy "$1" 2>/dev/null | awk '/^[[:space:]]*Candidate:/{print $2; exit}' || true)
    fi
    printf '%s' "$out"
}

apt_show_policy() {
    printf '    ── apt-cache policy %s ──\n' "$1"
    if ! command -v apt-cache >/dev/null 2>&1; then
        printf '        （本机没有 apt-cache，跳过）\n'
        return 0
    fi
    apt-cache policy "$1" 2>&1 | sed 's/^/    /' | tee -a "$LOG" || true
    if [[ -d /etc/apt/preferences.d || -f /etc/apt/preferences ]]; then
        printf '    ── 存在 pin 配置（可能把候选压没了）──\n'
        { cat /etc/apt/preferences 2>/dev/null; cat /etc/apt/preferences.d/* 2>/dev/null; } | sed 's/^/    /' || true
    fi
}

apt_report_sources() {
    local f found=0
    printf '    ── 当前生效的软件源 ──\n'
    while IFS= read -r f; do
        [[ -f $f ]] || continue
        found=1
        printf '    [%s]\n' "$f"
        grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | sed 's/^/        /' || true
    done < <(apt_src_files)
    if (( found == 0 )); then
        printf '        （没有任何源文件！）\n'
    fi
    local n
    n=$(ls /var/lib/apt/lists/*_Packages 2>/dev/null | wc -l || true)
    printf '    ── 已下载的包索引: %s 个 *_Packages 文件（0 表示源从未成功拉取过）──\n' "$n"
    return 0
}

# 换源前完整备份，并在备份目录生成 restore.sh
SOURCES_BACKED=0
BK=""
backup_sources_once() {
    (( SOURCES_BACKED )) && return 0
    BK="/var/backups/setup-ssh/sources-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BK"
    [[ -f /etc/apt/sources.list ]]   && cp -a /etc/apt/sources.list "$BK/sources.list" || true
    [[ -d /etc/apt/sources.list.d ]] && cp -a /etc/apt/sources.list.d "$BK/sources.list.d" || true
    cat > "$BK/restore.sh" <<'EOS'
#!/bin/sh
set -e
B=$(cd "$(dirname "$0")" && pwd)
[ -f "$B/sources.list" ] && cp -a "$B/sources.list" /etc/apt/sources.list
if [ -d "$B/sources.list.d" ]; then
  rm -rf /etc/apt/sources.list.d
  cp -a "$B/sources.list.d" /etc/apt/sources.list.d
fi
rm -f /etc/apt/sources.list.d/*.disabled-by-setup-ssh-* 2>/dev/null || true
echo "已还原修复前的软件源，跑一次 apt-get update 生效。"
EOS
    chmod +x "$BK/restore.sh" 2>/dev/null || true
    SOURCES_BACKED=1
    log "软件源已备份到 $BK（还原: sh $BK/restore.sh）"
}

# 把除 sources.list 以外的 .list/.sources 全部停用（改名，不删）
disable_other_sources() {
    local f ts base
    ts=$(date +%Y%m%d-%H%M%S)
    [[ -d /etc/apt/sources.list.d ]] || return 0
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -f $f ]] || continue
        base=${f##*/}
        [[ $base == 00-setup-ssh.list ]] && continue
        if mv -f "$f" "$f.disabled-by-setup-ssh-$ts" 2>/dev/null; then
            dim "        停用 $base → ${base}.disabled-by-setup-ssh-$ts"
        else
            warn "停用失败（权限？）: $f"
        fi
    done
    return 0
}

write_debian_sources() {
    local base="$1" sec comps="main"
    case "$CODENAME" in
        bookworm|trixie|forky) comps="main contrib non-free-firmware" ;;
    esac
    case "$base" in
        *deb.debian.org*) sec="http://security.debian.org/debian-security" ;;
        *)                sec="${base%/debian}/debian-security" ;;
    esac
    {
        printf 'deb %s %s %s\n' "$base" "$CODENAME" "$comps"
        case "$CODENAME" in
            sid|unstable|testing) ;;
            *) printf 'deb %s %s-updates %s\n'     "$base" "$CODENAME" "$comps"
               printf 'deb %s %s-security %s\n'    "$sec"  "$CODENAME" "$comps" ;;
        esac
    } > /etc/apt/sources.list
}

write_ubuntu_sources() {
    local base="$1" sec comps="main restricted universe multiverse"
    case "$base" in
        *archive.ubuntu.com*|*security.ubuntu.com*) sec="http://security.ubuntu.com/ubuntu" ;;
        *) sec="${base%/ubuntu}/ubuntu" ;;
    esac
    {
        printf 'deb %s %s %s\n'         "$base" "$CODENAME" "$comps"
        printf 'deb %s %s-updates %s\n' "$base" "$CODENAME" "$comps"
        printf 'deb %s %s-security %s\n' "$sec" "$CODENAME" "$comps"
    } > /etc/apt/sources.list
}

rewrite_sources() {
    local base="${1%/}"
    [[ -n $CODENAME ]] || { err "拿不到发行版 codename，无法重写软件源"; return 1; }
    backup_sources_once
    disable_other_sources
    case "$DISTRO_SPEC" in
        ubuntu) write_ubuntu_sources "$base" ;;
        *)      write_debian_sources "$base" ;;
    esac
    dim "        /etc/apt/sources.list 已重写为 $base（$CODENAME）"
    return 0
}

# 非破坏性修复：被 Enabled: no 关掉的 deb822 源、cdrom 源、缺 main 组件
apt_fix_nondestructive() {
    local f changed=0
    while IFS= read -r f; do
        [[ -f $f ]] || continue
        case "$f" in
            *.sources)
                if grep -qiE '^[[:space:]]*Enabled:[[:space:]]*no' "$f" 2>/dev/null; then
                    sed -i.bak -E 's/^([[:space:]]*Enabled:[[:space:]]*)no/\1yes/I' "$f" || true
                    warn "该源被 Enabled: no 关掉了 → 已打开: $f"; changed=1
                fi ;;
            *.list)
                if grep -qE '^[[:space:]]*deb.*cdrom:' "$f" 2>/dev/null; then
                    sed -i.bak -E 's/^([[:space:]]*deb.*cdrom:.*)$/#\1/' "$f" || true
                    warn "注释掉 CD-ROM 源（安装盘已不在光驱）: $f"; changed=1
                fi ;;
        esac
    done < <(apt_src_files)
    if [[ -f /etc/apt/sources.list ]] && grep -qE '^[[:space:]]*deb.*cdrom:' /etc/apt/sources.list 2>/dev/null; then
        sed -i.bak -E 's/^([[:space:]]*deb.*cdrom:.*)$/#\1/' /etc/apt/sources.list || true
        warn "注释掉 /etc/apt/sources.list 里的 CD-ROM 源"; changed=1
    fi
    return 0
}

apt_hint_from_log() {
    local t="$1" hit=0
    hint() { printf '    %s\n' "$*"; hit=1; }
    if grep -qE 'not valid yet|is not valid until|Release file .* expired' "$t" 2>/dev/null; then
        hint "[时钟] 系统时间不对 → 已尝试开启 NTP，并用 Check-Valid-Until=false 重试"; fi
    if grep -qE 'Could not resolve|Temporary failure|Network is unreachable|Connection timed out|Failed to connect|No route to host' "$t" 2>/dev/null; then
        hint "[网络/DNS] 连不上源站 → 下一个候选镜像"; fi
    if grep -qE 'NO_PUBKEY|is not signed|GPG error|The following signatures' "$t" 2>/dev/null; then
        hint "[密钥] 归档密钥缺失/过期 → apt install debian-archive-keyring（或 debian-keyring）"; fi
    if grep -qE 'Could not get lock|Unable to acquire the dpkg frontend lock|is another process' "$t" 2>/dev/null; then
        hint "[锁] 另一个 apt/dpkg 正在跑 → 等它结束，或 kill 后 dpkg --configure -a"; fi
    if grep -qE '404|403|does not have a Release file|Unsupported file|Malformed' "$t" 2>/dev/null; then
        hint "[镜像] 该源没有 $CODENAME 或组件写错 → 换个源"; fi
    if (( hit == 0 )); then
        hint "未识别的错误，看完整日志: $LOG"; fi
    return 0
}

apt_try_update() {
    local tlog rc=0
    tlog=$(mktemp /tmp/setup-ssh-apt.XXXXXX 2>/dev/null || echo /tmp/setup-ssh-apt.log)
    apt-get "${APT_OPTS[@]}" update > "$tlog" 2>&1 || rc=$?
    cat "$tlog" >> "$LOG" 2>/dev/null || true
    if (( rc != 0 )); then
        printf '    ── apt-get update 报错要点 ──\n'
        grep -E '^(Err|E:|W:|Ign):' "$tlog" 2>/dev/null | head -n 12 | sed 's/^/    /' || true
        apt_hint_from_log "$tlog"
        if grep -qE 'not valid yet|is not valid until' "$tlog" 2>/dev/null; then
            warn "检测到时间未生效问题，开 NTP 后用 Check-Valid-Until=false 再试一次"
            timedatectl set-ntp true >/dev/null 2>&1 || true
            rc=0
            apt-get "${APT_OPTS[@]}" -o Acquire::Check-Valid-Until=false update >> "$LOG" 2>&1 || rc=$?
        fi
        rm -f "$tlog"
        return $(( rc != 0 ))
    fi
    rm -f "$tlog"
    return 0
}

build_mirrors() {
    MIRRORS=()
    local cur m
    cur=$(current_mirror || true)
    [[ -n $cur ]] && MIRRORS+=( "$cur" )
    if [[ $DISTRO_SPEC == ubuntu ]]; then
        for m in http://archive.ubuntu.com/ubuntu \
                 http://mirrors.tuna.tsinghua.edu.cn/ubuntu \
                 http://mirrors.ustc.edu.cn/ubuntu \
                 http://mirrors.aliyun.com/ubuntu \
                 http://mirrors.cloud.tencent.com/ubuntu \
                 http://mirrors.huaweicloud.com/ubuntu ; do MIRRORS+=( "$m" ); done
    else
        for m in http://deb.debian.org/debian \
                 http://mirrors.tuna.tsinghua.edu.cn/debian \
                 http://mirrors.ustc.edu.cn/debian \
                 http://mirrors.aliyun.com/debian \
                 http://mirrors.cloud.tencent.com/debian \
                 http://mirror.nju.edu.cn/debian \
                 http://mirrors.huaweicloud.com/debian ; do MIRRORS+=( "$m" ); done
    fi
}

current_mirror() {
    local f line uri
    while IFS= read -r f; do
        [[ -f $f ]] || continue
        case "$f" in
            *.list)
                line=$(grep -m1 -E '^[[:space:]]*deb[[:space:]]+(\[[^]]*\][[:space:]]+)?[a-z]+://' "$f" 2>/dev/null || true)
                [[ -z $line ]] && continue
                line=$(printf '%s' "$line" | sed -E 's/^[[:space:]]*deb[[:space:]]+//; s/^\[[^]]*\][[:space:]]*//')
                uri=${line%%[[:space:]]*}
                printf '%s\n' "${uri%/}"
                return 0 ;;
            *.sources)
                uri=$(awk 'tolower($1)=="uris:"{print $2; exit}' "$f" 2>/dev/null || true)
                [[ -z $uri ]] && continue
                uri=${uri%% *}
                printf '%s\n' "${uri%/}"
                return 0 ;;
        esac
    done < <(apt_src_files)
    return 1
}

try_repo() {
    local label="$1" cand=""
    log "尝试软件源: $label"
    if ! apt_try_update; then
        warn "apt-get update 失败（$label）"
        return 1
    fi
    cand=$(apt_candidate openssh-server || true)
    if [[ -z $cand || $cand == '(none)' ]]; then
        warn "源能更新，但 openssh-server 无候选版本（$label）"
        apt_show_policy openssh-server
        return 1
    fi
    ok "openssh-server 候选版本: $cand（$label）"
    return 0
}

acquire_repo() {
    local m
    if try_repo "当前 /etc/apt 配置"; then return 0; fi
    if (( FIX_SOURCES == 0 )); then
        err "已指定 --keep-sources，不自动改源"; return 1; fi
    if [[ $DISTRO_SPEC == other ]]; then
        err "非 Debian/Ubuntu 家族，不自动改源，请手动修好源后重试"; return 1; fi
    if [[ -n $MIRROR ]]; then
        rewrite_sources "$MIRROR"
        if try_repo "--mirror=$MIRROR"; then return 0; fi
        return 1
    fi
    apt_fix_nondestructive
    if try_repo "原地修复（启用被关闭的源 / 注释 CD-ROM 源）"; then return 0; fi
    if [[ -n $CODENAME ]]; then
        build_mirrors
        for m in "${MIRRORS[@]}"; do
            [[ -n $m ]] || continue
            rewrite_sources "$m" || continue
            if try_repo "$m"; then return 0; fi
        done
    fi
    if (( SOURCES_BACKED )); then
        err "所有候选源都失败。原始源已备份: $BK（还原: sh $BK/restore.sh）"
    fi
    return 1
}


# ============================================================
# 安装：apt → 本地 deb → 纯 bash 直取 .deb
# ============================================================
have_sshd() { command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]]; }

SSHD_BIN=""
resolve_sshd_bin() {
    SSHD_BIN=$(command -v sshd 2>/dev/null || true)
    if [[ -z $SSHD_BIN ]] && [[ -x /usr/sbin/sshd ]]; then SSHD_BIN=/usr/sbin/sshd; fi
    [[ -n $SSHD_BIN ]]
}

apt_install_pkg() {
    if (( USE_RECOMMENDS == 0 )); then
        run_logged "apt-get install openssh-server" apt-get "${APT_OPTS[@]}" --no-install-recommends install openssh-server
    else
        run_logged "apt-get install openssh-server" apt-get "${APT_OPTS[@]}" install openssh-server
    fi
}

try_local_debs() {
    local dirs=( "$SCRIPT_DIR" "$SCRIPT_DIR/debs" "/root/debs" "$SCRIPT_DIR/OpenSSH-Offline-Bundle" )
    [[ -n $DEB_DIR ]] && dirs=( "$DEB_DIR" "${dirs[@]}" )
    local d found=() f
    for d in "${dirs[@]}"; do
        [[ -d $d ]] || continue
        while IFS= read -r f; do
            [[ -n $f ]] && found+=( "$f" )
        done < <(find "$d" -maxdepth 2 -type f -name 'openssh-*.deb' 2>/dev/null | sort)
    done
    if (( ${#found[@]} == 0 )); then
        warn "本地没有找到 openssh-*.deb（--deb-dir 指定目录）"
        return 1
    fi
    ok "找到 ${#found[@]} 个本地 deb，开始 dpkg -i"
    run_logged "dpkg -i 本地 deb" dpkg -i "${found[@]}"
}

pkg_filename_from_index() {
    gzip -dc "$1" 2>/dev/null | awk -v want="$2" 'BEGIN{RS=""; FS="\n"} {
        name=""; file="";
        for (i=1;i<=NF;i++) {
            if ($i ~ /^Package: /)  name=substr($i,10);
            else if ($i ~ /^Filename: /) file=substr($i,11);
        }
        if (name==want && file!="") { print file; exit }
    }'
}

# 纯 bash(/dev/tcp) 取 HTTP 资源，零外部依赖。
# 不能用 grep 找 "\r\n\r\n" 切头部：grep 按行匹配，跨行永远匹配不到（v9.0 实测踩过）。
# 这里改成逐字节读头部，读到 CRLFCRLF 停下，剩下全是 body，天然二进制安全。
# 把「完整 HTTP 响应」拆出 body：$1=raw 文件 $2=body 输出。成功返 0。
# 组件拆开是为了能单独测：本函数只吃文件，不碰 socket。
# 把「完整 HTTP 响应」拆出 body：$1=raw 文件 $2=body 输出。成功返 0。
# 为什么不用 awk/grep：grep 按行匹配抓不到跨行 CRLFCRLF；awk 的正则 RS 在 mawk/busybox 上不一定支持。
# 这里用 bash 逐字节状态机找头部结束位置（纯 ASCII 区，天然安全），再按 Content-Length 精确取 body。
http_split_response() {
    local raw="$1" out="$2"
    [[ -s $raw ]] || return 1
    local total=0 st=0 c=""
    if ! exec 4<"$raw" 2>/dev/null; then return 1; fi
    # 注意 -d ''：默认分隔符下 read -n 1 读到换行会给空串，CRLFCRLF 就永远匹配不上。
    while IFS= read -r -n 1 -d '' -u 4 c; do
        total=$(( total + 1 ))
        if [[ $c == $'\r' ]]; then
            if   (( st == 2 )); then st=3; else st=1; fi
        elif [[ $c == $'\n' ]]; then
            if   (( st == 3 )); then break
            elif (( st == 1 )); then st=2
            else st=0; fi
        else
            st=0
        fi
        if (( total > 65536 )); then exec 4<&- 2>/dev/null || true; return 1; fi
    done
    exec 4<&- 2>/dev/null || true
    if (( st != 3 )); then return 1; fi
    local hdrlen=$total len=-1
    len=$(head -c "$hdrlen" "$raw" 2>/dev/null | tr -d '\r' | grep -ai -m1 '^content-length:' | sed 's/^[^:]*:[[:space:]]*//' || true)
    [[ -n $len && $len =~ ^[0-9]+$ ]] || len=-1
    if ! tail -c "+$(( hdrlen + 1 ))" "$raw" > "$out.part" 2>/dev/null; then
        rm -f "$out.part"; return 1
    fi
    if (( len >= 0 )); then
        head -c "$len" "$out.part" > "$out" 2>/dev/null || { rm -f "$out.part"; return 1; }
        rm -f "$out.part"
        local got; got=$(wc -c < "$out" 2>/dev/null | tr -d ' ' || true)
        [[ $got == "$len" ]] || return 1
    else
        mv -f "$out.part" "$out"
    fi
    [[ -s $out ]]
}

# 纯 bash(/dev/tcp) 取 HTTP 资源，零外部依赖。
# 两个踩过的坑：1) 不能用 grep 找 CRLFCRLF 切头（grep 按行匹配，跨行永远不中）；
#                2) 不能先 read 逐字节读头再 cat 剩下的（MSYS/部分环境里 read 会预读，body 丢失）。
# 所以：一次 cat 收全量 → 交给 http_split_response 按 Content-Length 精确切。
http_get_plain() {
    local host="$1" path="$2" out="$3" port="${4:-80}" hosthdr="$1"
    [[ $port != 80 ]] && hosthdr="$1:$port"
    local raw; raw=$(mktemp /tmp/setup-ssh-http.XXXXXX 2>/dev/null) || return 1
    if ! exec 3<>"/dev/tcp/${host}/${port}" 2>/dev/null; then
        rm -f "$raw"; return 1
    fi
    if ! printf 'GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: setup-ssh/%s\r\nAccept: */*\r\nConnection: close\r\n\r\n' "$path" "$hosthdr" "$SCRIPT_VER" >&3 2>/dev/null; then
        exec 3<&- 2>/dev/null || true; rm -f "$raw"; return 1
    fi
    if command -v timeout >/dev/null 2>&1; then
        timeout 900 cat <&3 > "$raw" 2>/dev/null || true
    else
        cat <&3 > "$raw" 2>/dev/null || true
    fi
    exec 3<&- 2>/dev/null || true
    local status=""
    status=$(head -n 1 "$raw" 2>/dev/null | tr -d '\r' || true)
    case "$status" in
        *" 200"*) : ;;
        *) printf '        HTTP 返回: %s\n' "${status:-（无响应）}" >&2; rm -f "$raw"; return 1 ;;
    esac
    local rc=0
    http_split_response "$raw" "$out" || rc=1
    rm -f "$raw"
    return $rc
}

try_direct_deb() {
    if ! command -v gzip >/dev/null 2>&1; then warn "没有 gzip，跳过直取 .deb"; return 1; fi
    if ! command -v dpkg >/dev/null 2>&1; then warn "没有 dpkg，跳过直取 .deb"; return 1; fi
    if [[ -z $CODENAME ]]; then warn "拿不到 codename，跳过直取 .deb"; return 1; fi
    local arch host path tmp idx f p got=0 debs=()
    arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
    host="deb.debian.org"; path="/debian"
    if [[ $DISTRO_SPEC == ubuntu ]]; then host="archive.ubuntu.com"; path="/ubuntu"; fi
    tmp=$(mktemp -d /tmp/setup-ssh-deb.XXXXXX 2>/dev/null) || return 1
    idx="$tmp/Packages.gz"
    log "直取包索引: http://$host$path/dists/$CODENAME/main/binary-$arch/Packages.gz"
    if ! http_get_plain "$host" "$path/dists/$CODENAME/main/binary-$arch/Packages.gz" "$idx"; then
        warn "直取索引失败（80 端口不通 / 被重定向到 HTTPS / 镜像无此索引）"
        rm -rf "$tmp"; return 1
    fi
    for p in openssh-server openssh-client openssh-sftp-server; do
        f=$(pkg_filename_from_index "$idx" "$p" || true)
        if [[ -z $f ]]; then
            if [[ $p == openssh-server ]]; then
                warn "索引里没有 $p"; rm -rf "$tmp"; return 1
            fi
            continue
        fi
        log "下载 $p → $(basename "$f")"
        if http_get_plain "$host" "$path/$f" "$tmp/$(basename "$f")"; then
            debs+=( "$tmp/$(basename "$f")" ); got=$(( got + 1 ))
        else
            warn "下载 $p 失败"
        fi
    done
    if (( got == 0 )); then rm -rf "$tmp"; return 1; fi
    if run_logged "dpkg -i 直取 deb" dpkg -i "${debs[@]}"; then
        ok "直取安装完成（deb 留在 $tmp）"
        return 0
    fi
    warn "dpkg -i 报依赖问题，尝试 apt-get -f install 收尾"
    apt-get "${APT_OPTS[@]}" -f install >>"$LOG" 2>&1 || true
    have_sshd
}

install_by_pm() {
    case "$FAMILY" in
        debian) apt_install_pkg ;;
        rhel)   run_logged "$PM install openssh-server" "$PM" -y install openssh-server ;;
        suse)   run_logged "zypper install openssh" "$PM" --non-interactive install openssh ;;
        arch)   run_logged "pacman -S openssh" "$PM" -S --needed --noconfirm openssh ;;
        alpine) run_logged "apk add openssh-server" "$PM" add openssh-server ;;
        *)      warn "未知发行版家族，无法自动安装"; return 1 ;;
    esac
}

install_openssh() {
    if have_sshd; then
        ok "已安装: $(command -v sshd || echo /usr/sbin/sshd)"
        return 0
    fi
    local done_ok=0
    if (( REPO_OK )); then
        if install_by_pm && have_sshd; then done_ok=1; fi
    fi
    # 下面这套（dpkg 修复 / 本地 deb / 直取 deb）只对 Debian 家族成立
    if (( done_ok == 0 )) && [[ $FAMILY == debian ]]; then
        warn "$PM 安装未成功，先修 dpkg 半装状态再换路子"
        run_logged "dpkg --configure -a" dpkg --configure -a || true
        if (( REPO_OK )); then
            run_logged "apt-get -f install" apt-get "${APT_OPTS[@]}" -f install || true
        fi
        if try_local_debs && have_sshd; then done_ok=1; fi
        if (( done_ok == 0 )); then
            if try_direct_deb && have_sshd; then done_ok=1; fi
        fi
        if (( done_ok == 0 )) && (( REPO_OK )); then
            warn "最后一搏：apt-get install --reinstall"
            if run_logged "apt-get install --reinstall" apt-get "${APT_OPTS[@]}" install --reinstall openssh-server && have_sshd; then
                done_ok=1
            fi
        fi
    fi
    if (( done_ok == 0 )); then
        err "openssh-server 没装上，能试的路子都试过了"
        if [[ $FAMILY == debian ]]; then
            err "手动兜底:"
            err "  1) 确认源: apt-get update 2>&1 | tail -30"
            err "  2) 看候选: apt-cache policy openssh-server"
            err "  3) 离线: 在能上网的同款机器上 apt-get download openssh-server openssh-client openssh-sftp-server"
            err "     把 .deb 拷到本机任一目录，再跑: bash $0 --deb-dir=<那个目录>"
        else
            err "请手动检查软件源后重试: $PM -y install $PKG"
        fi
        return 1
    fi
    ok "安装完成"
    return 0
}

# ============================================================
# sshd 配置（用 00- 前缀 drop-in，第一个出现的值生效；不动主配置语义）
# ============================================================
SSHD_CFG=/etc/ssh/sshd_config
SSHD_DROPIN_DIR=/etc/ssh/sshd_config.d
SSHD_DROPIN=$SSHD_DROPIN_DIR/00-setup-ssh.conf

sshd_effective() {
    [[ -n ${SSHD_BIN:-} ]] || return 1
    "$SSHD_BIN" -T 2>/dev/null | awk -v k="$1" 'tolower($1)==tolower(k){print $2; exit}'
}

cleanup_dsa() {
    local f moved=0
    local dsadir="/etc/ssh/backup-dsa-$(date +%Y%m%d-%H%M%S)"
    for f in /etc/ssh/ssh_host_dsa_key /etc/ssh/ssh_host_dsa_key.pub; do
        [[ -f $f ]] || continue
        mkdir -p "$dsadir" 2>/dev/null || true
        mv -f "$f" "$dsadir/" 2>/dev/null || true
        moved=1
    done
    if (( moved )); then
        warn "OpenSSH 10 不再支持 DSA：残留的 DSA host key 已移到 /etc/ssh/backup-dsa-*"
    fi
    local c
    for c in "$SSHD_CFG" "$SSHD_DROPIN_DIR"/*.conf; do
        [[ -f $c ]] || continue
        if grep -qE '^[[:space:]]*HostKey[[:space:]].*dsa' "$c" 2>/dev/null; then
            sed -i.bak -E 's|^([[:space:]]*HostKey[[:space:]].*dsa.*)$|#\1|' "$c" 2>/dev/null || true
            warn "注释掉 $c 里的 DSA HostKey 行"
        fi
    done
    return 0
}

ensure_include() {
    if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CFG" 2>/dev/null; then
        return 0
    fi
    cp -a "$SSHD_CFG" "$SSHD_CFG.bak.$(date +%s)" 2>/dev/null || true
    printf '\nInclude /etc/ssh/sshd_config.d/*.conf\n' >> "$SSHD_CFG"
    warn "主配置缺 Include（drop-in 不会生效）→ 已追加到 $SSHD_CFG 末尾"
    return 0
}

write_dropin() {
    mkdir -p "$SSHD_DROPIN_DIR"
    if [[ -f $SSHD_DROPIN ]]; then
        cp -a "$SSHD_DROPIN" "$SSHD_DROPIN.bak.$(date +%s)" 2>/dev/null || true
    fi
    {
        printf '# 由 setup-ssh.sh v%s 生成于 %s —— 只改这个文件，不动主配置\n' "$SCRIPT_VER" "$(date -Is)"
        printf 'Port %s\n' "$PORT"
        if (( ROOT_LOGIN )); then printf 'PermitRootLogin yes\n'; fi
        if (( ROOT_LOGIN )) || [[ -n $CREATE_USER ]]; then
            printf 'PasswordAuthentication yes\n'
            printf 'PermitEmptyPasswords no\n'
        fi
        printf 'PubkeyAuthentication yes\n'
    } > "$SSHD_DROPIN"
    ok "已写 $SSHD_DROPIN（Port $PORT$([[ -n $CREATE_USER ]] && echo "，密码登录开" || true)）"
    return 0
}

sshd_precheck() {
    mkdir -p /run/sshd 2>/dev/null || true
    if [[ -z ${SSHD_BIN:-} ]]; then err "定位不到 sshd 可执行文件"; return 1; fi
    if "$SSHD_BIN" -t 2>>"$LOG"; then
        ok "sshd -t 校验通过"
        return 0
    fi
    err "sshd -t 校验失败："
    tail -n 8 "$LOG" | sed 's/^/    /' >&2 || true
    if [[ -f $SSHD_DROPIN ]]; then
        local bk; bk=$(ls -1t "$SSHD_DROPIN".bak.* 2>/dev/null | head -n 1 || true)
        if [[ -n $bk ]]; then cp -a "$bk" "$SSHD_DROPIN" || true; warn "已回滚 drop-in 到 $bk"; fi
    fi
    return 1
}

# ============================================================
# 服务
# ============================================================
svc_unit() { if [[ $FAMILY == debian ]]; then echo ssh.service; else echo sshd.service; fi; }

start_service() {
    local unit; unit=$(svc_unit)
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        if systemctl cat ssh.socket >/dev/null 2>&1; then
            if [[ $PORT != 22 ]]; then
                systemctl disable --now ssh.socket >/dev/null 2>&1 || true
                dim "        已停用 ssh.socket（自定义端口下 Port 会被套接字激活忽略，必须走 service）"
            else
                systemctl enable --now ssh.socket >/dev/null 2>&1 || true
            fi
        fi
        systemctl enable "$unit" >/dev/null 2>&1 || true
        systemctl restart "$unit" >/dev/null 2>&1 || true
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            ok "systemd: $unit 运行中"; return 0
        fi
        if systemctl cat ssh.socket >/dev/null 2>&1 && systemctl restart ssh.socket >/dev/null 2>&1; then
            if systemctl is-active --quiet ssh.socket 2>/dev/null; then
                ok "systemd: ssh.socket（套接字激活）运行中"; return 0
            fi
        fi
        err "启动 $unit 失败，最近日志："
        journalctl -u "$unit" -n 15 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
        return 1
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-update add sshd default >/dev/null 2>&1 || true
        rc-service sshd restart >/dev/null 2>&1 || true
        if pgrep -x sshd >/dev/null 2>&1; then ok "OpenRC: sshd 运行中"; return 0; fi
        err "OpenRC 启动 sshd 失败"; return 1
    fi
    if command -v service >/dev/null 2>&1; then
        service sshd restart >/dev/null 2>&1 || service ssh restart >/dev/null 2>&1 || true
        if pgrep -x sshd >/dev/null 2>&1; then ok "SysVinit: sshd 运行中"; return 0; fi
    fi
    if command -v sshd >/dev/null 2>&1; then
        mkdir -p /var/run/sshd; "${SSHD_BIN:-/usr/sbin/sshd}" 2>>"$LOG" || true; sleep 1
        if pgrep -x sshd >/dev/null 2>&1; then ok "直接调用 sshd 启动"; return 0; fi
    fi
    err "没有可用的 init 系统或 sshd 起不来"; return 1
}


# ============================================================
# 防火墙
# ============================================================
open_port() {
    local port="$1"
    if [[ $SKIP_FIREWALL -eq 1 ]]; then warn "已跳过防火墙（--no-firewall）"; return 0; fi
    if command -v ufw >/dev/null 2>&1; then
        if ufw allow "$port/tcp" >/dev/null 2>&1; then
            if LANG=C ufw status 2>/dev/null | grep -qi 'Status: active'; then
                ok "ufw: 已放行 $port/tcp"; return 0
            fi
            ok "ufw: 已写规则 $port/tcp（ufw 当前未启用，未擅自开启）"; return 0
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
        if firewall-cmd --add-port="${port}/tcp" >/dev/null 2>&1; then
            ok "firewalld: 已放行 $port/tcp"; return 0
        fi
    fi
    if command -v nft >/dev/null 2>&1 && { [[ -f /etc/nftables.conf ]] || [[ -f /etc/nftables.nft ]]; }; then
        if nft list ruleset 2>/dev/null | grep -qE "tcp dport ${port} (accept|drop)"; then
            ok "nftables: $port/tcp 已在规则中"; return 0
        fi
        local targets="" t added=0
        targets=$(nft list ruleset 2>/dev/null | awk '/^table /{if (NF>=3) t=$2" "$3; else t=$2} /^[[:space:]]*chain /{c=$2} /hook input/{print t, c}' || true)
        while IFS= read -r t; do
            [[ -z $t ]] && continue
            if nft insert rule $t tcp dport "$port" accept >/dev/null 2>&1; then added=1; fi
        done <<< "$targets"
        if (( added )); then
            ok "nftables: 已放行 $port/tcp（运行时规则）"
            warn "nftables 需持久化: nft list ruleset > /etc/nftables.conf"; return 0
        fi
    fi
    local fw_ok=0
    if command -v iptables >/dev/null 2>&1; then
        if iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
            fw_ok=1
        elif iptables -I INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
            fw_ok=1
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            if ! ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                ip6tables -I INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
            fi
        fi
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || true
        fi
        if (( fw_ok )); then ok "iptables: 已放行 $port/tcp（IPv4/IPv6）"; return 0; fi
    fi
    warn "没找到可用防火墙工具，或放行未生效"
    warn "云服务器请务必在控制台安全组放行 $port/tcp"
    return 0
}

# ============================================================
# 验证
# ============================================================
listen_line() {
    local out=""
    if command -v ss >/dev/null 2>&1; then
        out=$(ss -H -tlnp 2>/dev/null | awk -v p=":$PORT$" '$4 ~ p {print}' | head -n 5 || true)
    elif command -v netstat >/dev/null 2>&1; then
        out=$(netstat -tlnp 2>/dev/null | awk -v p=":$PORT$" '$4 ~ p {print}' | head -n 5 || true)
    fi
    printf '%s' "$out"
}

ssh_banner() {
    local probe="" b=""
    command -v timeout >/dev/null 2>&1 || return 1
    probe='exec 3<>/dev/tcp/127.0.0.1/'"$PORT"'; IFS= read -r -t 3 line <&3; printf "%s" "$line"'
    b=$(timeout 5 bash -c "$probe" 2>/dev/null || true)
    printf '%s' "$b"
}

verify_all() {
    sleep 1
    local listen="" banner="" fail=0
    listen=$(listen_line || true)
    if [[ -n $listen ]]; then
        ok "端口 $PORT 正在监听："; printf '    %s\n' "$listen"
    else
        warn "ss 里没看到 $PORT 监听，继续用 banner 确认"
    fi
    log "读 SSH banner 127.0.0.1:$PORT ..."
    banner=$(ssh_banner || true)
    if [[ $banner == SSH-2.0* || $banner == SSH-1.99* ]]; then
        ok "收到服务端 banner: $banner → sshd 真的活着"
    else
        err "没读到 SSH banner（拿到: ${banner:-空}）→ sshd 没在服务"
        fail=1
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        local unit; unit=$(svc_unit)
        log "systemd: $unit = $(systemctl is-active "$unit" 2>/dev/null || echo unknown) / ssh.socket = $(systemctl is-active ssh.socket 2>/dev/null || echo n/a)"
    fi
    local eff_port eff_pw eff_root
    eff_port=$(sshd_effective port || true)
    eff_pw=$(sshd_effective passwordauthentication || true)
    eff_root=$(sshd_effective permitrootlogin || true)
    log "生效配置: port=${eff_port:-?} passwordauthentication=${eff_pw:-?} permitrootlogin=${eff_root:-?}"
    if [[ -n $eff_port && $eff_port != "$PORT" ]]; then
        warn "生效端口($eff_port) 与你指定的 $PORT 不一致：检查 /etc/ssh/sshd_config 里更靠前的 Port 行"
    fi
    return "$fail"
}

# ============================================================
# 账号检查
# ============================================================
find_usable_account() {
    local u pw uid home shell
    pw=$(awk -F: '$1=="root"{print $2}' /etc/shadow 2>/dev/null || true)
    if [[ -n $pw && $pw != '!'* && $pw != '*'* ]]; then printf 'root\n'; return 0; fi
    if [[ -s /root/.ssh/authorized_keys ]]; then printf 'root(密钥)\n'; return 0; fi
    while IFS=: read -r u _ uid _ _ home shell; do
        [[ $u == root || $u == nobody ]] && continue
        (( uid >= 1000 )) 2>/dev/null || continue
        [[ -n $shell ]] || continue
        case "$shell" in */nologin|*/false) continue ;; esac
        pw=$(awk -F: -v n="$u" '$1==n{print $2}' /etc/shadow 2>/dev/null || true)
        if [[ -n $pw && $pw != '!'* && $pw != '*'* ]]; then printf '%s\n' "$u"; return 0; fi
        if [[ -s $home/.ssh/authorized_keys ]]; then printf '%s(密钥)\n' "$u"; return 0; fi
    done < /etc/passwd
    return 1
}

get_or_create_password() {
    local supplied="$1" p1 p2
    if [[ -n $supplied ]]; then RANDOM_PW=0; NEWPASS="$supplied"; return 0; fi
    if [[ -t 0 ]]; then
        read -r -s -p '输入密码: ' p1; echo
        read -r -s -p '再次输入: ' p2; echo
        if [[ -z $p1 || $p1 != "$p2" ]]; then err "密码为空或两次不一致"; return 1; fi
        RANDOM_PW=0; NEWPASS="$p1"
    else
        NEWPASS=$(tr -dc 'A-Za-z0-9_@#%' < /dev/urandom 2>/dev/null | head -c 16 || true)
        [[ -n $NEWPASS ]] || NEWPASS="$(openssl rand -hex 8 2>/dev/null || echo "ssh$(date +%s)$RANDOM")"
        RANDOM_PW=1
    fi
    return 0
}

ensure_host_keys() {
    local n=0
    n=$(ls -1 /etc/ssh/ssh_host_*_key 2>/dev/null | wc -l || true)
    if (( n > 0 )); then ok "已有 $n 个 host key"; return 0; fi
    log "没有 host key，ssh-keygen -A 生成 ..."
    if run_logged "ssh-keygen -A" ssh-keygen -A; then ok "host key 已生成"; return 0; fi
    err "host key 生成失败"; return 1
}

# ============================================================
# 体检模式（只读，不改任何东西）
# ============================================================
diag_report() {
    printf '\n%s=== setup-ssh.sh 体检报告（只读）===%s\n' "$C_MAG" "$C_RST"
    log "发行版: $PRETTY_NAME（ID=$DISTRO_ID ID_LIKE=${DISTRO_LIKE:-无} codename=${CODENAME:-未知} 家族=$FAMILY）"
    log "包管理器: ${PM:-无} / 目标包: $PKG / root: $([[ ${EUID:-$((id -u))} -eq 0 ]] && echo yes || echo no)"
    printf '\n'
    apt_report_sources
    printf '\n'
    log "ssh 相关状态"
    printf '    sshd 路径: %s\n' "$(command -v sshd || echo '未安装')"
    printf '    ssh 客户端: %s\n' "$(command -v ssh || echo '未安装')"
    printf '    host key: %s 个\n' "$(ls -1 /etc/ssh/ssh_host_*_key 2>/dev/null | wc -l | tr -d ' ' || true)"
    printf '    ssh.socket: %s\n' "$(systemctl is-enabled ssh.socket 2>/dev/null || echo n/a)"
    printf '    ssh.service: %s\n' "$(systemctl is-enabled ssh.service 2>/dev/null || echo n/a)"
    printf '\n'
    log "dpkg/apt 状态"
    printf '    dpkg 半装包: %s\n' "$(dpkg --audit 2>/dev/null | head -n 3 || true)"
    printf '    dpkg 锁占用: %s\n' "$(fuser /var/lib/dpkg/lock-frontend 2>/dev/null || echo 无)"
    printf '\n'
    apt_show_policy openssh-server
    printf '\n'
    if command -v sshd >/dev/null 2>&1; then
        log "生效配置: port=$(sshd_effective port || echo ?) passwordauthentication=$(sshd_effective passwordauthentication || echo ?) permitrootlogin=$(sshd_effective permitrootlogin || echo ?)"
        printf '    监听: %s\n' "$(listen_line || true)"
    fi
    printf '\n'
    local cand; cand=$(apt_candidate openssh-server || true)
    if [[ -z $cand || $cand == '(none)' ]]; then
        printf '%s[判读]%s apt 里没有 openssh-server 候选 → 装不上是"源"的问题，不是脚本的问题。\n' "$C_YEL" "$C_RST"
        printf '        接着跑: apt-get update 2>&1 | tail -20   看它到底报什么\n'
    else
        printf '%s[判读]%s 候选版本 $cand 存在 → 直接 apt-get install -y openssh-server 就行。\n' "$C_GRN" "$C_RST"
    fi
    printf '\n体检不改动任何文件。要修就: bash %s（加 sudo 或用 root）\n' "$0"
    return 0
}


# ============================================================
# SELinux（仅 RHEL 系 + 自定义端口）
# ============================================================
handle_selinux() {
    [[ $FAMILY == rhel && $PORT != 22 ]] || return 0
    command -v getenforce >/dev/null 2>&1 || return 0
    [[ $(getenforce 2>/dev/null || true) == Enforcing ]] || return 0
    log "SELinux Enforcing：放行 ssh_port_t/$PORT ..."
    if ! command -v semanage >/dev/null 2>&1; then
        run_logged "安装 policycoreutils-python-utils" "$PM" -y install policycoreutils-python-utils || true
    fi
    if ! command -v semanage >/dev/null 2>&1; then
        err "没有 semanage，无法放行 SELinux 端口 $PORT"; return 1
    fi
    if semanage port -a -t ssh_port_t -p tcp "$PORT" >/dev/null 2>&1 || semanage port -m -t ssh_port_t -p tcp "$PORT" >/dev/null 2>&1; then
        ok "SELinux: 已放行 $PORT/tcp (ssh_port_t)"; return 0
    fi
    err "SELinux 端口放行失败"; return 1
}

# ============================================================
# 主流程
# ============================================================
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CREATE_USER=""; NEWUSER_PASS=""; ROOT_LOGIN=0; ROOT_PW_INPUT=""; RANDOM_PW=0; NEWPASS=""; REPO_OK=0

if (( DIAGNOSE )); then
    diag_report
    exit 0
fi

# ---------- 1/11 识别 ----------
show_step "识别操作系统与包管理器" "几秒钟" "读取 /etc/os-release 判断发行版，选 apt/dnf/yum/zypper/pacman/apk"
ok "识别结果: $PRETTY_NAME → [$FAMILY] 家族（codename: ${CODENAME:-未知}）"
if [[ -z $PM ]]; then
    err "无法识别包管理器（ID=$DISTRO_ID ID_LIKE=$DISTRO_LIKE）"; exit 1
fi
log "包管理器: $PM，目标软件包: $PKG"
end_step

# ---------- 2/11 账号 ----------
show_step "检查可用的 SSH 登录账号" "几秒钟" "没有带密码账号也没有授权密钥时，SSH 装好也连不上"
if [[ -n $CREATE_USER_ARG ]]; then
    CREATE_USER="${CREATE_USER_ARG%%:*}"
    if [[ $CREATE_USER_ARG == *:* ]]; then NEWUSER_PASS="${CREATE_USER_ARG#*:}"; fi
fi
if [[ -n $ROOT_LOGIN_ARG ]]; then
    ROOT_LOGIN=1
    if [[ $ROOT_LOGIN_ARG != auto ]]; then ROOT_PW_INPUT="$ROOT_LOGIN_ARG"; fi
fi
if acct=$(find_usable_account); then
    ok "检测到可登录账号: $acct"
elif [[ -n $CREATE_USER || $ROOT_LOGIN -eq 1 ]]; then
    log "将由参数配置账号（$( [[ $ROOT_LOGIN -eq 1 ]] && echo root || echo "$CREATE_USER" )）"
else
    warn "未检测到可登录账号（无密码 / 无 authorized_keys）"
    if [[ -t 0 ]] && (( ASSUME_YES == 0 )); then
        echo "  1) 建新用户并设密码（推荐）"
        echo "  2) 启用 root 密码登录"
        echo "  3) 跳过（我已配好账号/密钥）"
        read -r -p "选 1/2/3: " choice || choice=3
        case "$choice" in
            1) read -r -p "新用户名: " CREATE_USER || true ;;
            2) ROOT_LOGIN=1 ;;
            *) warn "跳过账号配置" ;;
        esac
    else
        err "没有可登录账号，非交互模式无法继续。任选其一重跑："
        err "  bash $0 --create-user=用户名[:密码]"
        err "  bash $0 --root-login[=密码]"
        exit 1
    fi
fi
end_step

# ---------- 3/11 软件源 ----------
show_step "软件源体检与自愈" "10 秒 ~ 3 分钟" "这是上次 Debian 13 装不上的真凶所在：源里没有 openssh-server 候选"
if [[ $FAMILY != debian ]]; then
    log "非 Debian 家族（$FAMILY），跳过 apt 源体检：$PM 安装时会自己取元数据"
    REPO_OK=1
else
    apt_report_sources
    if acquire_repo; then
        REPO_OK=1
    else
        warn "所有软件源都不可用（REPO_OK=0），安装步骤会自动走本地 deb / 直取 deb 兜底"
    fi
fi
end_step

# ---------- 4/11 安装 ----------
show_step "安装 openssh-server" "1-5 分钟" "三级降级链：apt → 本地 deb → 纯 bash 直取 .deb"
install_openssh || exit 1
resolve_sshd_bin || { err "装完了却定位不到 sshd，检查 /usr/sbin/sshd 是否存在"; exit 1; }
log "sshd 可执行文件: $SSHD_BIN"
end_step

# ---------- 5/11 host key ----------
show_step "生成 SSH host key（并清掉 DSA 残留）" "几秒钟" "OpenSSH 10 已删除 DSA 支持，残留 DSA key 会让 sshd 直接拒绝启动"
ensure_host_keys || exit 1
cleanup_dsa
end_step

# ---------- 6/11 账号落地 ----------
show_step "配置登录账号（建用户 / root 登录）" "看您敲密码的速度" "非交互环境自动生成强随机密码并打印出来"
if [[ -n $CREATE_USER ]]; then
    if [[ ! $CREATE_USER =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        err "非法用户名: $CREATE_USER（只允许小写字母/数字/_-）"; exit 2
    fi
    if id "$CREATE_USER" >/dev/null 2>&1; then
        ok "用户 $CREATE_USER 已存在，只更新密码"
    else
        if command -v useradd >/dev/null 2>&1; then
            if ! useradd -m -s /bin/bash "$CREATE_USER" >/dev/null 2>&1; then
                useradd -m -s /bin/sh "$CREATE_USER" >/dev/null 2>&1 || { err "创建用户失败"; exit 1; }
            fi
        else
            adduser -D -s /bin/sh -h "/home/$CREATE_USER" "$CREATE_USER" >/dev/null 2>&1 || { err "创建用户失败"; exit 1; }
        fi
        ok "用户 $CREATE_USER 已创建"
    fi
    for g in sudo wheel; do
        getent group "$g" >/dev/null 2>&1 || continue
        usermod -aG "$g" "$CREATE_USER" >/dev/null 2>&1 || true
    done
    if get_or_create_password "$NEWUSER_PASS"; then
        if printf '%s:%s\n' "$CREATE_USER" "$NEWPASS" | chpasswd; then
            ok "用户 $CREATE_USER 密码已设置"
            if (( RANDOM_PW )); then log "随机密码: $NEWPASS（请立刻保存）"; fi
        else
            err "设置密码失败"; exit 1
        fi
    else
        exit 1
    fi
fi
if (( ROOT_LOGIN )); then
    if get_or_create_password "$ROOT_PW_INPUT"; then
        if printf 'root:%s\n' "$NEWPASS" | chpasswd; then
            ok "root 密码已设置"
            if (( RANDOM_PW )); then log "root 随机密码: $NEWPASS（请立刻保存）"; fi
        else
            err "设置 root 密码失败"; exit 1
        fi
    else
        exit 1
    fi
fi
end_step

# ---------- 7/11 sshd 配置 ----------
show_step "配置 sshd（端口 / 登录策略）" "几秒钟" "只写 00- 前缀 drop-in，不动主配置；写完 sshd -t 预检，失败自动回滚"
[[ -f $SSHD_CFG ]] || { err "找不到 $SSHD_CFG，openssh-server 可能没装好"; exit 1; }
ensure_include
write_dropin
sshd_precheck || exit 1
log "生效值: port=$(sshd_effective port || echo ?) passwordauthentication=$(sshd_effective passwordauthentication || echo ?) permitrootlogin=$(sshd_effective permitrootlogin || echo ?)"
end_step

# ---------- 8/11 SELinux ----------
show_step "SELinux 处理（仅 RHEL 系 + 自定义端口）" "几秒钟" "Enforcing 下自定义端口必须放行 ssh_port_t"
handle_selinux || exit 1
end_step

# ---------- 9/11 启动 ----------
show_step "启动 SSH 服务" "几秒钟" "systemd（含 ssh.socket 套接字激活判定）→ OpenRC → SysVinit → 直接调用 sshd"
start_service || { err "SSH 服务起不来，已中止（上面有 journalctl 片段）"; exit 1; }
end_step

# ---------- 10/11 防火墙 ----------
show_step "防火墙放行 TCP $PORT" "几秒钟" "ufw / firewalld / nftables / iptables 自动选；云主机记得安全组"
open_port "$PORT"
end_step

# ---------- 11/11 验证 ----------
show_step "验证并输出连接信息" "几秒钟" "读到 SSH-2.0 banner 才算真的通（只看 TCP 通是假阳性）"
if ! verify_all; then
    err "验证未通过。看: journalctl -u ssh -n 50 --no-pager；日志: $LOG"
    exit 1
fi
local_ips=""
if command -v hostname >/dev/null 2>&1; then
    local_ips=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]' | paste -sd' ' - || true)
fi
[[ -n $local_ips ]] && log "本机 IP: $local_ips"
if [[ -n $CREATE_USER ]]; then
    ok "可登录账号: $CREATE_USER"; log "连接: ssh -p $PORT $CREATE_USER@<本机IP>"
elif (( ROOT_LOGIN )); then
    ok "已启用 root 密码登录"; log "连接: ssh -p $PORT root@<本机IP>"
else
    log "连接: ssh -p $PORT <已有账号>@<本机IP>"
fi
end_step

printf '\n%sSSH 服务已就绪。%s\n' "$C_GRN" "$C_RST"
log "日志: $LOG"
if (( SOURCES_BACKED )); then log "本次改过软件源，还原: sh $BK/restore.sh"; fi
printf '首次连接会提示确认 host key 指纹，输入 yes 即可。\n'

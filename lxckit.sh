#!/usr/bin/env bash
# ==============================================================================
# lxckit.sh - Unprivileged/Privileged LXC & UFW NAT Manager
# ==============================================================================
set -uo pipefail

# --- 색상 정의 ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# --- 기본 PATH 보장 ---
SAFE_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH="${SAFE_PATH}:${PATH:-}"

# --- 실행 계정 자동 감지 (권한 분기) ---
CURRENT_USER="$(id -un)"
if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    LXC_USER="$SUDO_USER"
else
    LXC_USER="$CURRENT_USER"
fi

LXC_UID="$(id -u "$LXC_USER")"
LXC_HOME="$(getent passwd "$LXC_USER" | cut -d: -f6)"
if [[ "$LXC_USER" == "root" ]]; then
    LXC_DIR="/var/lib/lxc"
else
    LXC_DIR="${LXC_HOME}/.local/share/lxc"
fi

UFW_BEFORE_RULES="/etc/ufw/before.rules"
UFW_BACKUP="/etc/ufw/before.rules.lxckit.bak"
LXCKIT_GPU_UDEV_RULE="/etc/udev/rules.d/99-lxckit-gpu.rules"

# --- 유틸리티 함수 ---
info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; }
pause() { echo; read -rp "계속하려면 Enter를 누르세요..."; }

# 필수 패키지 사전 점검
check_dependencies() {
    if ! command -v lxc-create >/dev/null 2>&1; then
        err "'lxc-create' 명령어를 찾을 수 없습니다. 현재 시스템에 LXC가 설치되어 있지 않습니다."
        echo -e "  설치 명령어: ${CYAN}sudo apt update && sudo apt install -y lxc lxc-templates uidmap${NC}"
        exit 1
    fi
    if [[ "$LXC_USER" != "root" ]] && ! command -v newuidmap >/dev/null 2>&1; then
        err "비특권 LXC 실행에 필요한 'uidmap'(newuidmap/newgidmap) 패키지가 없습니다."
        echo -e "  설치 명령어: ${CYAN}sudo apt update && sudo apt install -y uidmap${NC}"
        exit 1
    fi
}

# LXC 명령어를 LXC_USER 권한으로 실행
run_lxc() {
    if [[ "$CURRENT_USER" == "$LXC_USER" ]]; then
        "$@"
    else
        local runtime_dir="/run/user/${LXC_UID}"
        sudo -u "$LXC_USER" -H \
            env PATH="$SAFE_PATH" \
                XDG_RUNTIME_DIR="$runtime_dir" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=${runtime_dir}/bus" \
                "$@"
    fi
}

# 컨테이너를 스크립트/SSH 세션과 분리된 백그라운드 세션으로 시작
start_lxc_container() {
    local name="$1"
    if [[ "$LXC_USER" == "root" ]]; then
        setsid lxc-start -n "$name" </dev/null >/dev/null 2>&1
    else
        run_lxc systemd-run --user --scope -p "Delegate=yes" \
            lxc-start -n "$name" </dev/null >/dev/null 2>&1 \
        || run_lxc setsid lxc-start -n "$name" </dev/null >/dev/null 2>&1
    fi
}

# 컨테이너에 독립 세션으로 접속하며 현재 lxckit.sh 프로세스는 즉시 종료
attach_lxc_container() {
    local name="$1"
    info "'${name}' 컨테이너에 독립 세션으로 접속합니다. (lxckit.sh 종료 / 나오려면 exit 입력)"
    if [[ "$CURRENT_USER" == "$LXC_USER" ]]; then
        exec lxc-attach -n "$name"
    else
        local runtime_dir="/run/user/${LXC_UID}"
        exec sudo -u "$LXC_USER" -H \
            env PATH="$SAFE_PATH" \
                XDG_RUNTIME_DIR="$runtime_dir" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=${runtime_dir}/bus" \
                lxc-attach -n "$name"
    fi
}

# 방화벽/시스템 설정 작업을 root 권한으로 실행 (sudo 불가 시 su 폴백)
run_root_bash() {
    local script="$1"
    if [[ $EUID -eq 0 ]]; then
        bash -c "$script"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        sudo bash -c "$script"
    elif command -v sudo >/dev/null 2>&1 && groups "$CURRENT_USER" | grep -qwE 'sudo|wheel|admin'; then
        sudo bash -c "$script"
    else
        warn "시스템/방화벽 설정을 위해 root 비밀번호가 필요합니다."
        su - root -c "$script"
    fi
}

# 비특권 LXC 실행 환경 및 재부팅 자동 시작 환경 자동 점검·구성 (일반 계정 전용)
ensure_unprivileged_env() {
    [[ "$LXC_USER" == "root" ]] && return 0

    local lxc_cfg_dir="${LXC_HOME}/.config/lxc"
    local lxc_default_conf="${lxc_cfg_dir}/default.conf"
    local usernet_file="/etc/lxc/lxc-usernet"
    local delegate_conf="/etc/systemd/system/user@.service.d/delegate.conf"
    local apparmor_autostart="/etc/apparmor.d/lxc-autostart"
    local user_systemd_dir="${LXC_HOME}/.config/systemd/user"
    local autostart_unit="${user_systemd_dir}/lxc-autostart.service"
    local changed=0

    # 1) /etc/subuid, /etc/subgid 확인 및 미등록 시 비충돌 대역 자동 할당
    local subuid subgid
    subuid="$(awk -F: -v u="$LXC_USER" '$1==u {print $2" "$3; exit}' /etc/subuid 2>/dev/null || true)"
    subgid="$(awk -F: -v u="$LXC_USER" '$1==u {print $2" "$3; exit}' /etc/subgid 2>/dev/null || true)"

    if [[ -z "$subuid" || -z "$subgid" ]]; then
        warn "'${LXC_USER}' 계정의 subuid/subgid 설정이 없어 자동으로 할당합니다..."
        local next_id end_id
        next_id="$(awk -F: 'BEGIN{m=100000} {if($2+$3>m) m=$2+$3} END{print m}' /etc/subuid /etc/subgid 2>/dev/null || echo 100000)"
        end_id=$((next_id + 65535))
        run_root_bash "
            usermod --add-subuids '${next_id}-${end_id}' --add-subgids '${next_id}-${end_id}' '${LXC_USER}'
        "
        subuid="$(awk -F: -v u="$LXC_USER" '$1==u {print $2" "$3; exit}' /etc/subuid 2>/dev/null || true)"
        subgid="$(awk -F: -v u="$LXC_USER" '$1==u {print $2" "$3; exit}' /etc/subgid 2>/dev/null || true)"
        if [[ -z "$subuid" || -z "$subgid" ]]; then
            err "'${LXC_USER}'의 subuid/subgid 할당에 실패했습니다. /etc/subuid, /etc/subgid를 확인하세요."
            exit 1
        fi
        ok "subuid(${subuid}), subgid(${subgid}) 자동 할당 완료"
        changed=1
    fi

    # 2) ~/.config/lxc/default.conf 자동 생성 및 AppArmor unconfined 보장
    if [[ ! -f "$lxc_default_conf" ]] || ! grep -q 'lxc\.idmap' "$lxc_default_conf" 2>/dev/null; then
        info "'${LXC_USER}' 계정의 비특권 LXC 설정(${lxc_default_conf})을 자동 생성합니다..."
        mkdir -p "$lxc_cfg_dir"
        cat <<EOF > "$lxc_default_conf"
lxc.include = /etc/lxc/default.conf
lxc.idmap = u 0 ${subuid}
lxc.idmap = g 0 ${subgid}
lxc.apparmor.profile = unconfined
EOF
        if [[ $EUID -eq 0 ]]; then
            chown "${LXC_USER}:${LXC_USER}" "${LXC_HOME}/.config" 2>/dev/null || true
            chown -R "${LXC_USER}:${LXC_USER}" "$lxc_cfg_dir"
        fi
        ok "default.conf 생성 완료 (u 0 ${subuid} / g 0 ${subgid})"
        changed=1
    elif ! grep -qE '^[[:space:]]*lxc\.apparmor\.profile' "$lxc_default_conf" 2>/dev/null; then
        echo "lxc.apparmor.profile = unconfined" >> "$lxc_default_conf"
        if [[ $EUID -eq 0 ]]; then
            chown "${LXC_USER}:${LXC_USER}" "$lxc_default_conf"
        fi
        ok "default.conf에 AppArmor unconfined 설정 추가 완료"
        changed=1
    fi

    # 3) /etc/lxc/lxc-usernet 네트워크 브리지 권한 확인 및 자동 추가
    if ! grep -qE "^[[:space:]]*${LXC_USER}[[:space:]]+" "$usernet_file" 2>/dev/null; then
        info "'${LXC_USER}' 계정의 네트워크 브리지 권한(${usernet_file})을 추가합니다..."
        run_root_bash "
            mkdir -p /etc/lxc
            touch '$usernet_file'
            echo '${LXC_USER} veth lxcbr0 10' >> '$usernet_file'
        "
        ok "lxc-usernet 권한 추가 완료 (${LXC_USER} veth lxcbr0 10)"
        changed=1
    fi

    # 4) 컨테이너 저장 경로 생성 및 상위 디렉터리 탐색(+x) 권한 보장
    if [[ ! -d "$LXC_DIR" ]]; then
        mkdir -p "$LXC_DIR"
        if [[ $EUID -eq 0 ]]; then
            chown "${LXC_USER}:${LXC_USER}" "${LXC_HOME}/.local" "${LXC_HOME}/.local/share" "$LXC_DIR" 2>/dev/null || true
        fi
        changed=1
    fi

    local p
    for p in "$LXC_HOME" "${LXC_HOME}/.local" "${LXC_HOME}/.local/share"; do
        if [[ -d "$p" ]] && [[ "$(stat -c '%A' "$p")" != *x ]]; then
            chmod o+x "$p"
            changed=1
        fi
    done

    # 5) 로그아웃/재부팅 후 컨테이너 유지를 위한 linger 활성화
    if command -v loginctl >/dev/null 2>&1; then
        if [[ "$(loginctl show-user "$LXC_USER" -p Linger --value 2>/dev/null || echo no)" != "yes" ]]; then
            run_root_bash "loginctl enable-linger '${LXC_USER}'"
            ok "'${LXC_USER}' 계정 백그라운드 유지(linger) 활성화 완료"
            changed=1
        fi
    fi

    # 6) systemd user@.service cgroup v2 컨트롤러 위임 보장
    if [[ ! -f "$delegate_conf" ]]; then
        info "비특권 cgroup v2 위임 설정(${delegate_conf})을 추가합니다..."
        run_root_bash "
            mkdir -p /etc/systemd/system/user@.service.d
            cat <<'EOF' > '$delegate_conf'
[Service]
Delegate=cpu cpuset io memory pids
EOF
            systemctl daemon-reload
        "
        ok "user@.service cgroup v2 위임 설정 완료"
        changed=1
    fi

    # 7) 최신 Ubuntu(24.04/26.04+) AppArmor unprivileged_userns 차단 해제 (lxc-autostart)
    if [[ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" == "1" ]] \
        && [[ -f "/etc/apparmor.d/abi/4.0" ]] \
        && command -v apparmor_parser >/dev/null 2>&1 \
        && [[ ! -f "$apparmor_autostart" ]]; then
        info "AppArmor 비특권 userns 허용 프로파일(${apparmor_autostart})을 등록합니다..."
        if run_root_bash "
            cat <<'EOF' > '$apparmor_autostart'
abi <abi/4.0>,
include <tunables/global>

profile lxc-autostart /usr/bin/lxc-autostart flags=(unconfined) {
  userns,
}
EOF
            if ! apparmor_parser -r '$apparmor_autostart'; then
                rm -f '$apparmor_autostart'
                exit 1
            fi
        "; then
            ok "AppArmor lxc-autostart userns 프로파일 적용 완료"
            changed=1
        else
            warn "AppArmor 프로파일 적용을 건너뛰었습니다. (시스템 구성을 확인하세요)"
        fi
    fi

    # 8) 재부팅 시 비특권 컨테이너 자동 시작용 systemd 사용자 서비스 등록
    if [[ ! -f "$autostart_unit" ]]; then
        info "비특권 컨테이너 재부팅 자동 시작 서비스(${autostart_unit})를 등록합니다..."
        mkdir -p "$user_systemd_dir"
        cat <<'EOF' > "$autostart_unit"
[Unit]
Description=Autostart Unprivileged LXC Containers
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Delegate=yes
KillMode=none
ExecStartPre=/bin/sleep 3
ExecStart=/usr/bin/lxc-autostart
ExecStop=/usr/bin/lxc-autostart -s

[Install]
WantedBy=default.target
EOF
        if [[ $EUID -eq 0 ]]; then
            chown "${LXC_USER}:${LXC_USER}" "${LXC_HOME}/.config" "${LXC_HOME}/.config/systemd" 2>/dev/null || true
            chown -R "${LXC_USER}:${LXC_USER}" "$user_systemd_dir"
        fi

        if ! run_lxc systemctl --user daemon-reload >/dev/null 2>&1 \
            || ! run_lxc systemctl --user enable lxc-autostart.service >/dev/null 2>&1; then
            mkdir -p "${user_systemd_dir}/default.target.wants"
            ln -sf "$autostart_unit" "${user_systemd_dir}/default.target.wants/lxc-autostart.service"
            if [[ $EUID -eq 0 ]]; then
                chown -h "${LXC_USER}:${LXC_USER}" "${user_systemd_dir}/default.target.wants/lxc-autostart.service"
                chown "${LXC_USER}:${LXC_USER}" "${user_systemd_dir}/default.target.wants"
            fi
        fi
        ok "lxc-autostart.service 사용자 자동 시작 서비스 등록 완료"
        changed=1
    fi

    if [[ $changed -eq 1 ]]; then
        ok "'${LXC_USER}' 계정의 비특권 LXC 환경 자동 구성을 완료했습니다."
    fi
}

# 컨테이너 목록 배열 반환
get_containers() {
    run_lxc lxc-ls -1 2>/dev/null | sed '/^$/d'
}

# 컨테이너 선택 UI
select_container() {
    local prompt="${1:-컨테이너를 선택하세요}"
    local containers=()
    mapfile -t containers < <(get_containers)

    if [[ ${#containers[@]} -eq 0 ]]; then
        warn "생성된 컨테이너가 없습니다. (대상 계정: ${LXC_USER})"
        return 1
    fi

    echo -e "\n${BOLD}${prompt}${NC}" >&2
    local i=1
    for c in "${containers[@]}"; do
        local st ip
        st="$(run_lxc lxc-info -n "$c" -sH 2>/dev/null || echo "UNKNOWN")"
        ip="$(run_lxc lxc-info -n "$c" -iH 2>/dev/null | head -n1)"
        [[ -z "$ip" ]] && ip="-"
        printf "  ${CYAN}%2d)${NC} %-18s [%-7s] IP: %s\n" "$i" "$c" "$st" "$ip" >&2
        ((i++))
    done
    echo -e "  ${DIM} 0) 취소${NC}" >&2

    local choice
    while true; do
        read -rp "번호 입력: " choice
        if [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#containers[@]} )); then
            echo "${containers[$((choice - 1))]}"
            return 0
        else
            err "올바른 번호를 입력하세요." >&2
        fi
    done
}

# lxcbr0 대역 확인 (기본 10.0.3)
get_bridge_prefix() {
    local cidr
    cidr="$(ip -4 -o addr show dev lxcbr0 2>/dev/null | awk '{print $4}' | head -n1)"
    if [[ -n "$cidr" ]]; then
        echo "$cidr" | awk -F'[./]' '{print $1"."$2"."$3}'
    else
        echo "10.0.3"
    fi
}

# lxcbr0 게이트웨이 IP 확인 (기본 10.0.3.1)
get_bridge_gateway() {
    local gw
    gw="$(ip -4 -o addr show dev lxcbr0 2>/dev/null | awk '{print $4}' | cut -d'/' -f1 | head -n1)"
    if [[ -n "$gw" ]]; then
        echo "$gw"
    else
        echo "$(get_bridge_prefix).1"
    fi
}

# 사용 가능한 다음 고정 IP 탐색 (.10 ~ .250)
find_next_free_ip() {
    local prefix used_ips host_octet candidate
    prefix="$(get_bridge_prefix)"

    used_ips="$(
        {
            grep -hroE "${prefix}\.[0-9]+" "${LXC_DIR}"/*/config 2>/dev/null || true
            run_lxc lxc-ls -f 2>/dev/null | grep -oE "${prefix}\.[0-9]+" || true
        } | sort -u
    )"

    for host_octet in $(seq 10 250); do
        candidate="${prefix}.${host_octet}"
        if ! grep -qx "$candidate" <<< "$used_ips"; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

# 컨테이너 IP 조회 (실행 중 IP 우선, 없으면 config 고정 IP)
get_container_ip() {
    local name="$1"
    local ip
    ip="$(run_lxc lxc-info -n "$name" -iH 2>/dev/null | head -n1)"
    if [[ -z "$ip" && -f "${LXC_DIR}/${name}/config" ]]; then
        ip="$(grep -E '^[[:space:]]*lxc\.net\.0\.ipv4\.address' "${LXC_DIR}/${name}/config" 2>/dev/null \
            | awk -F'=' '{print $2}' | tr -d ' ' | cut -d'/' -f1 | tail -n1)"
    fi
    echo "$ip"
}

# --- 자원 제한(cgroup v2) 및 GPU 패스스루 헬퍼 ---

# config에서 특정 키의 마지막 값 읽기
get_config_value() {
    local cfg="$1" key="$2"
    [[ -f "$cfg" ]] || return 0
    grep -E "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$cfg" 2>/dev/null \
        | tail -n1 | cut -d'=' -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# config에 특정 키 설정 (빈 값이면 해당 키 제거)
set_or_remove_config_key() {
    local cfg="$1" key="$2" val="$3"
    local escaped_key="${key//./\\.}"
    sed -i "/^[[:space:]]*${escaped_key}[[:space:]]*=/d" "$cfg"
    if [[ -n "$val" ]]; then
        echo "${key} = ${val}" >> "$cfg"
    fi
    if [[ $EUID -eq 0 && "$LXC_USER" != "root" ]]; then
        chown "${LXC_USER}:${LXC_USER}" "$cfg"
    fi
}

# cgroup v2 cpu.max 값("200000 100000")을 코어 표기("2C")로 변환
format_cpu_quota() {
    local raw="$1"
    if [[ -z "$raw" || "$raw" == max* ]]; then
        echo "-"
        return
    fi
    local quota period
    read -r quota period <<< "$raw"
    if [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ && "$period" -gt 0 ]]; then
        awk -v q="$quota" -v p="$period" 'BEGIN{printf "%.2gC", q/p}'
    else
        echo "$raw"
    fi
}

# 현재 컨테이너 GPU 패스스루 상태 문자열 반환
get_gpu_passthrough_status() {
    local cfg="$1"
    [[ -f "$cfg" ]] || { echo "미설정"; return; }
    if grep -q '^# >>> lxckit:gpu:begin' "$cfg" 2>/dev/null; then
        local label
        label="$(grep '^# >>> lxckit:gpu:begin' "$cfg" | head -n1 | sed -n 's/.*(\(.*\))/\1/p')"
        echo "${label:-활성}"
    elif grep -qE '^[[:space:]]*lxc\.mount\.entry[[:space:]]*=.*[[:space:]]dev/(dri|nvidia|kfd)' "$cfg" 2>/dev/null; then
        echo "수동 설정 감지됨 (manual)"
    else
        echo "미설정"
    fi
}

# 컨테이너에 GPU 패스스루가 활성화되어 있는지 여부 (0: 활성, 1: 비활성)
has_gpu_passthrough() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 1
    grep -q '^# >>> lxckit:gpu:begin' "$cfg" 2>/dev/null \
        || grep -qE '^[[:space:]]*lxc\.mount\.entry[[:space:]]*=.*[[:space:]]dev/(dri|nvidia|kfd)' "$cfg" 2>/dev/null
}

# 대시보드용 자원 제한 요약 문자열 반환
format_container_limits() {
    local name="$1"
    local cfg="${LXC_DIR}/${name}/config"
    local cpu_raw ram_raw swap_raw cpu_str ram_str swap_str base_str
    cpu_raw="$(get_config_value "$cfg" "lxc.cgroup2.cpu.max")"
    ram_raw="$(get_config_value "$cfg" "lxc.cgroup2.memory.max")"
    swap_raw="$(get_config_value "$cfg" "lxc.cgroup2.memory.swap.max")"

    cpu_str="$(format_cpu_quota "$cpu_raw")"
    [[ -z "$ram_raw" || "$ram_raw" == "max" ]] && ram_str="-" || ram_str="$ram_raw"
    [[ -z "$swap_raw" || "$swap_raw" == "max" ]] && swap_str="-" || swap_str="$swap_raw"

    if [[ "$cpu_str" == "-" && "$ram_str" == "-" && "$swap_str" == "-" ]]; then
        base_str="unlimited"
    elif [[ "$swap_str" == "-" ]]; then
        base_str="${cpu_str}/${ram_str}"
    else
        base_str="${cpu_str}/${ram_str}/S:${swap_str}"
    fi

    if has_gpu_passthrough "$cfg"; then
        echo "${base_str}+GPU"
    else
        echo "$base_str"
    fi
}

# 실행 중인 컨테이너에 cgroup v2 제한 즉시 반영
apply_cgroup2_live() {
    local name="$1" cg_key="$2" cg_val="$3"
    local st
    st="$(run_lxc lxc-info -n "$name" -sH 2>/dev/null || echo "STOPPED")"
    if [[ "$st" != "RUNNING" ]]; then
        info "컨테이너가 중지 상태이므로 config에 영구 저장했습니다. 다음 시작 시 적용됩니다."
        return 0
    fi
    if run_lxc lxc-cgroup -n "$name" "$cg_key" "$cg_val" >/dev/null 2>&1; then
        ok "실행 중인 '${name}' 컨테이너에 무중단 즉시 반영 완료 (${cg_key} = ${cg_val})"
    else
        warn "config에 저장했으나 실행 중 즉시 반영에 실패했습니다. 컨테이너 재시작(또는 호스트 재부팅) 후 적용됩니다."
    fi
}

# 장치 노드의 10진수 Major 번호 반환 (특권 LXC cgroup2.devices.allow 용)
get_device_major() {
    local dev="$1"
    [[ -e "$dev" ]] || return 1
    local hex_major
    hex_major="$(stat -c '%t' "$dev" 2>/dev/null || true)"
    [[ -n "$hex_major" ]] || return 1
    echo $((16#${hex_major}))
}

# 호스트 udev 권한 규칙 적용 (비특권 LXC GPU 접근 권한 보장)
ensure_host_gpu_udev() {
    local mode="${1:-dri}" # dri | nvidia
    info "호스트 GPU 장치 접근 권한(udev 규칙)을 적용하는 중..."
    run_root_bash "
        cat <<'EOF' > '${LXCKIT_GPU_UDEV_RULE}'
# Managed by lxckit.sh - Allow unprivileged LXC GPU passthrough
SUBSYSTEM==\"drm\", KERNEL==\"renderD*\", MODE=\"0666\"
SUBSYSTEM==\"drm\", KERNEL==\"card*\", MODE=\"0666\"
KERNEL==\"kfd\", MODE=\"0666\"
KERNEL==\"nvidia*\", MODE=\"0666\"
EOF
        udevadm control --reload-rules >/dev/null 2>&1 || true
        udevadm trigger --subsystem-match=drm >/dev/null 2>&1 || true
        chmod 666 /dev/dri/card* /dev/dri/renderD* 2>/dev/null || true
        [[ -e /dev/kfd ]] && chmod 666 /dev/kfd 2>/dev/null || true

        if [[ '${mode}' == 'nvidia' ]]; then
            if command -v nvidia-modprobe >/dev/null 2>&1; then
                nvidia-modprobe -u -c=0 >/dev/null 2>&1 || true
            fi
            chmod 666 /dev/nvidia* /dev/nvidia-caps/* 2>/dev/null || true
        fi
    "
    ok "호스트 GPU 권한 규칙 적용 완료 (${LXCKIT_GPU_UDEV_RULE})"
}

# 컨테이너 config에서 기존 lxckit GPU 마커 블록 안전 제거 (소유권 유지)
remove_gpu_block_from_config() {
    local cfg="$1"
    cp "$cfg" "${cfg}.gpu.bak"
    sed -i '/^# >>> lxckit:gpu:begin/,/^# <<< lxckit:gpu:end/d' "$cfg"
    if [[ $EUID -eq 0 && "$LXC_USER" != "root" ]]; then
        chown "${LXC_USER}:${LXC_USER}" "$cfg" "${cfg}.gpu.bak" 2>/dev/null || true
    fi
}

# 관리 블록 외 수동 GPU 마운트 항목 존재 여부 확인
has_manual_gpu_entries() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 1
    awk '
        /^# >>> lxckit:gpu:begin/ { in_blk=1; next }
        /^# <<< lxckit:gpu:end/   { in_blk=0; next }
        !in_blk && /^[[:space:]]*lxc\.mount\.entry[[:space:]]*=.*[[:space:]]dev\/(dri|nvidia|kfd)/ { found=1 }
        END { exit !found }
    ' "$cfg" 2>/dev/null
}

# 호스트 GPU 목록 자동 탐지 및 출력
detect_host_gpus() {
    echo -e "${BLUE}------------------------------------------------------------${NC}"
    echo -e "${BOLD}  [호스트 감지된 GPU 장치]${NC}"
    local found=0

    # 1) DRM 장치 (Intel / AMD / NVIDIA KMS)
    local card_path card_name render_name pci_slot gpu_desc vendor_id r
    for card_path in /sys/class/drm/card[0-9]*; do
        [[ -e "$card_path" ]] || continue
        card_name="$(basename "$card_path")"
        [[ "$card_name" =~ ^card[0-9]+$ ]] || continue

        render_name="없음"
        for r in "$card_path"/device/drm/renderD*; do
            [[ -e "$r" ]] && render_name="$(basename "$r")" && break
        done

        gpu_desc="알 수 없는 GPU"
        if [[ -L "$card_path/device" ]]; then
            pci_slot="$(basename "$(readlink -f "$card_path/device")")"
            if command -v lspci >/dev/null 2>&1; then
                gpu_desc="$(lspci -s "$pci_slot" 2>/dev/null | sed 's/^[^ ]* //')"
            elif [[ -r "$card_path/device/vendor" ]]; then
                vendor_id="$(cat "$card_path/device/vendor" 2>/dev/null || true)"
                case "$vendor_id" in
                    0x8086) gpu_desc="Intel GPU (${pci_slot})" ;;
                    0x1002) gpu_desc="AMD GPU (${pci_slot})" ;;
                    0x10de) gpu_desc="NVIDIA GPU (${pci_slot})" ;;
                    *)      gpu_desc="PCI ${pci_slot} (${vendor_id})" ;;
                esac
            fi
        fi

        echo -e "  - ${CYAN}/dev/dri/${card_name}${NC} (렌더: ${GREEN}${render_name}${NC}) : ${gpu_desc}"
        found=1
    done

    # 2) AMD KFD (ROCm / Compute)
    if [[ -e /dev/kfd ]]; then
        echo -e "  - ${CYAN}/dev/kfd${NC} 감지됨 (AMD Compute / ROCm 지원)"
    fi

    # 3) NVIDIA 외장 GPU 장치
    if ls /dev/nvidia[0-9]* >/dev/null 2>&1; then
        local nv_ver="확인 불가" nv_list="" nvdev
        if command -v nvidia-smi >/dev/null 2>&1; then
            nv_ver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1)"
        fi
        for nvdev in /dev/nvidia[0-9]*; do
            [[ -e "$nvdev" ]] && nv_list+="$(basename "$nvdev") "
        done
        echo -e "  - ${CYAN}NVIDIA${NC} 감지됨: ${nv_list}(호스트 드라이버: ${GREEN}${nv_ver}${NC})"
        found=1
    fi

    if [[ $found -eq 0 ]]; then
        echo -e "  - ${YELLOW}감지된 GPU 장치(/dev/dri, /dev/nvidia*)가 없습니다.${NC}"
    fi
    echo -e "${BLUE}------------------------------------------------------------${NC}"
}

# GPU 패스스루 설정 서브메뉴 (기능 6에서 호출)
manage_gpu_passthrough() {
    local name="$1"
    local cfg="$2"

    while true; do
        local cur_status
        cur_status="$(get_gpu_passthrough_status "$cfg")"

        echo -e "\n${BOLD}${CYAN}=== GPU 패스스루 관리: ${name} ===${NC}"
        echo -e "  현재 설정: ${GREEN}${cur_status}${NC}"
        detect_host_gpus

        if has_manual_gpu_entries "$cfg"; then
            warn "config에 수동으로 추가된 dev/dri 또는 dev/nvidia 항목이 감지되었습니다."
            echo -e "  ${DIM}중복 마운트 충돌 방지를 위해 필요 시 수동 항목을 직접 정리하세요.${NC}"
        fi

        echo "  1) 내장/외장 DRM 전체 공유 (/dev/dri + AMD /dev/kfd) [Intel/AMD 권장]"
        echo "  2) 특정 DRM 카드만 선택 패스스루 (멀티 GPU 환경용)"
        echo "  3) NVIDIA 외장 GPU 패스스루 (/dev/nvidia* + /dev/dri)"
        echo "  4) GPU 패스스루 해제 (lxckit 설정 제거)"
        echo "  0) 이전 메뉴로"
        read -rp "선택: " gpu_choice

        local new_block=""
        local need_restart=0
        local priv_rules=""

        case "$gpu_choice" in
            1)
                if [[ ! -d /dev/dri ]]; then
                    err "호스트에 /dev/dri 장치가 없어 설정할 수 없습니다."
                    continue
                fi
                ensure_host_gpu_udev "dri"

                # 특권 컨테이너(root)일 때만 cgroup2 장치 허용 규칙 추가
                if [[ "$LXC_USER" == "root" ]]; then
                    priv_rules="lxc.cgroup2.devices.allow = c 226:* rwm"
                    if [[ -e /dev/kfd ]]; then
                        local kfd_maj
                        kfd_maj="$(get_device_major /dev/kfd || true)"
                        [[ -n "$kfd_maj" ]] && priv_rules="${priv_rules}
lxc.cgroup2.devices.allow = c ${kfd_maj}:* rwm"
                    fi
                fi

                new_block="# >>> lxckit:gpu:begin (DRM 전체: /dev/dri)"
                [[ -n "$priv_rules" ]] && new_block="${new_block}
${priv_rules}"
                new_block="${new_block}
lxc.mount.entry = /dev/dri dev/dri none bind,optional,create=dir"
                if [[ -e /dev/kfd ]]; then
                    new_block="${new_block}
lxc.mount.entry = /dev/kfd dev/kfd none bind,optional,create=file"
                fi
                new_block="${new_block}
# <<< lxckit:gpu:end"
                need_restart=1
                info "컨테이너 내부에서 하드웨어 가속을 쓰려면 사용자 공간 드라이버를 설치하세요:"
                echo -e "  ${DIM}apt update && apt install -y vainfo mesa-va-drivers intel-media-va-driver mesa-vulkan-drivers${NC}"
                ;;

            2)
                if [[ ! -d /dev/dri ]]; then
                    err "호스트에 /dev/dri 장치가 없습니다."
                    continue
                fi
                local sel_card
                read -rp "마운트할 카드 이름 입력 (예: card0 / 취소: Enter): " sel_card
                [[ -z "$sel_card" ]] && { warn "취소되었습니다."; continue; }
                if [[ ! "$sel_card" =~ ^card[0-9]+$ ]] || [[ ! -e "/dev/dri/${sel_card}" ]]; then
                    err "올바르지 않은 카드 이름이거나 장치가 존재하지 않습니다: /dev/dri/${sel_card}"
                    continue
                fi

                local sel_render="" r
                for r in "/sys/class/drm/${sel_card}"/device/drm/renderD*; do
                    [[ -e "$r" ]] && sel_render="$(basename "$r")" && break
                done

                ensure_host_gpu_udev "dri"

                if [[ "$LXC_USER" == "root" ]]; then
                    priv_rules="lxc.cgroup2.devices.allow = c 226:* rwm"
                fi

                new_block="# >>> lxckit:gpu:begin (DRM 개별: ${sel_card}${sel_render:+/${sel_render}})"
                [[ -n "$priv_rules" ]] && new_block="${new_block}
${priv_rules}"
                new_block="${new_block}
lxc.mount.entry = /dev/dri/${sel_card} dev/dri/${sel_card} none bind,optional,create=file"
                if [[ -n "$sel_render" && -e "/dev/dri/${sel_render}" ]]; then
                    new_block="${new_block}
lxc.mount.entry = /dev/dri/${sel_render} dev/dri/${sel_render} none bind,optional,create=file"
                fi
                new_block="${new_block}
# <<< lxckit:gpu:end"
                warn "멀티 GPU 환경에서는 재부팅 시 커널 인식 순서에 따라 card0/card1 번호가 바뀔 수 있습니다."
                need_restart=1
                ;;

            3)
                if ! ls /dev/nvidia[0-9]* >/dev/null 2>&1; then
                    err "호스트에 /dev/nvidia* 장치가 감지되지 않았습니다. 호스트 NVIDIA 드라이버를 확인하세요."
                    continue
                fi
                ensure_host_gpu_udev "nvidia"

                local nv_idx nvdev nvname
                read -rp "특정 NVIDIA GPU 번호만 지정할까요? (전체=Enter, 예: 0): " nv_idx
                if [[ -n "$nv_idx" ]] && [[ ! "$nv_idx" =~ ^[0-9]+$ || ! -e "/dev/nvidia${nv_idx}" ]]; then
                    err "/dev/nvidia${nv_idx} 장치가 존재하지 않습니다."
                    continue
                fi

                if [[ "$LXC_USER" == "root" ]]; then
                    priv_rules="lxc.cgroup2.devices.allow = c 195:* rwm"
                    local maj_seen=" 195 " dev_chk d_maj
                    for dev_chk in /dev/nvidia-uvm /dev/nvidia-caps/nvidia-cap1 /dev/dri/card0; do
                        d_maj="$(get_device_major "$dev_chk" || true)"
                        if [[ -n "$d_maj" && "$maj_seen" != *" ${d_maj} "* ]]; then
                            priv_rules="${priv_rules}
lxc.cgroup2.devices.allow = c ${d_maj}:* rwm"
                            maj_seen="${maj_seen}${d_maj} "
                        fi
                    done
                fi

                new_block="# >>> lxckit:gpu:begin (NVIDIA${nv_idx:+ GPU#${nv_idx}})"
                [[ -n "$priv_rules" ]] && new_block="${new_block}
${priv_rules}"
                new_block="${new_block}
lxc.mount.entry = /dev/nvidiactl dev/nvidiactl none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-uvm dev/nvidia-uvm none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-uvm-tools dev/nvidia-uvm-tools none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-modeset dev/nvidia-modeset none bind,optional,create=file"

                if [[ -d /dev/nvidia-caps ]]; then
                    new_block="${new_block}
lxc.mount.entry = /dev/nvidia-caps dev/nvidia-caps none bind,optional,create=dir"
                fi

                if [[ -n "$nv_idx" ]]; then
                    new_block="${new_block}
lxc.mount.entry = /dev/nvidia${nv_idx} dev/nvidia${nv_idx} none bind,optional,create=file"
                else
                    for nvdev in /dev/nvidia[0-9]*; do
                        [[ -e "$nvdev" ]] || continue
                        nvname="$(basename "$nvdev")"
                        new_block="${new_block}
lxc.mount.entry = ${nvdev} dev/${nvname} none bind,optional,create=file"
                    done
                fi

                if [[ -d /dev/dri ]]; then
                    new_block="${new_block}
lxc.mount.entry = /dev/dri dev/dri none bind,optional,create=dir"
                fi
                new_block="${new_block}
# <<< lxckit:gpu:end"

                warn "컨테이너 내부에도 호스트와 동일한 버전의 NVIDIA 사용자 공간 드라이버(--no-kernel-module)를 설치해야 nvidia-smi/CUDA가 동작합니다."
                need_restart=1
                ;;

            4)
                if ! grep -q '^# >>> lxckit:gpu:begin' "$cfg" 2>/dev/null; then
                    warn "제거할 lxckit GPU 패스스루 설정이 없습니다."
                    if has_manual_gpu_entries "$cfg"; then
                        warn "수동으로 추가된 dev/dri 또는 dev/nvidia 항목은 ${cfg}에서 직접 삭제해야 합니다."
                    fi
                    continue
                fi
                remove_gpu_block_from_config "$cfg"
                ok "'${name}' 컨테이너의 GPU 패스스루 설정을 제거했습니다."
                need_restart=1
                ;;

            0) return ;;
            *) err "잘못된 선택입니다."; continue ;;
        esac

        # 신규 블록 기록 (옵션 1~3)
        if [[ -n "$new_block" ]]; then
            remove_gpu_block_from_config "$cfg"
            printf "\n%s\n" "$new_block" >> "$cfg"
            if [[ $EUID -eq 0 && "$LXC_USER" != "root" ]]; then
                chown "${LXC_USER}:${LXC_USER}" "$cfg"
            fi
            ok "'${name}' 컨테이너에 GPU 패스스루 설정을 저장했습니다."
        fi

        # 실행 중 컨테이너면 재시작 여부 확인 (장치 마운트는 재시작 필요)
        if [[ $need_restart -eq 1 ]]; then
            local st
            st="$(run_lxc lxc-info -n "$name" -sH 2>/dev/null || echo "STOPPED")"
            if [[ "$st" == "RUNNING" ]]; then
                local ans
                read -rp "GPU 마운트를 반영하려면 '${name}'을(를) 재시작해야 합니다. 지금 재시작할까요? [y/N]: " ans
                if [[ "$ans" =~ ^[Yy]$ ]]; then
                    info "'${name}' 재시작 중..."
                    run_lxc lxc-stop -n "$name" >/dev/null 2>&1 || run_lxc lxc-stop -n "$name" -k >/dev/null 2>&1 || true
                    if start_lxc_container "$name"; then
                        sleep 2
                        ok "'${name}' 재시작 완료"
                    else
                        err "'${name}' 재시작 실패 (백업: ${cfg}.gpu.bak)"
                    fi
                else
                    info "다음 컨테이너 재시작 시 GPU 패스스루 설정이 반영됩니다."
                fi
            else
                info "컨테이너가 중지 상태이므로 다음 시작 시 GPU 설정이 반영됩니다."
            fi
        fi
    done
}

# --- 방화벽 / NAT 헬퍼 ---

# /etc/ufw/before.rules 에 *nat 블록이 없으면 생성
ensure_nat_block() {
    local prefix
    prefix="$(get_bridge_prefix)"
    run_root_bash "
        if [[ -f '$UFW_BEFORE_RULES' ]] && ! grep -q '^\*nat' '$UFW_BEFORE_RULES'; then
            cp '$UFW_BEFORE_RULES' '$UFW_BACKUP'
            tmp=\$(mktemp)
            cat <<EOF > \"\$tmp\"
*nat
:PREROUTING ACCEPT [0:0]
:POSTROUTING ACCEPT [0:0]
-A POSTROUTING -s ${prefix}.0/24 ! -d ${prefix}.0/24 -j MASQUERADE
COMMIT

EOF
            cat '$UFW_BEFORE_RULES' >> \"\$tmp\"
            mv \"\$tmp\" '$UFW_BEFORE_RULES'
            chmod 640 '$UFW_BEFORE_RULES'
        fi
    "
}

# 호스트 lxcbr0 브리지, IP 포워딩(영구), UFW 기본 허용 보장
ensure_host_bridge_network() {
    run_root_bash "
        if ! ip link show lxcbr0 >/dev/null 2>&1 && systemctl list-unit-files lxc-net.service >/dev/null 2>&1; then
            systemctl enable --now lxc-net >/dev/null 2>&1 || true
        fi
        if [[ ! -f /etc/sysctl.d/99-lxckit.conf ]]; then
            echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-lxckit.conf
        fi
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    "
    ensure_nat_block
    run_root_bash "
        if command -v ufw >/dev/null 2>&1 && ufw status | grep -q 'Status: active'; then
            ufw allow in on lxcbr0 >/dev/null 2>&1 || true
            ufw route allow in on lxcbr0 >/dev/null 2>&1 || true
        fi
    "
}

# UFW 안전 재적용 (실패 시 백업 복원)
apply_ufw_safely() {
    info "UFW 및 NAT 규칙을 적용하는 중..."
    if ! run_root_bash "
        ufw --force disable >/dev/null 2>&1 || true
        nat_lxc_nums=\$(iptables -t nat -L PREROUTING --line-numbers -n 2>/dev/null | grep -F '/* lxc:' | awk '{print \$1}' | sort -rn)
        for n in \$nat_lxc_nums; do
            iptables -t nat -D PREROUTING \"\$n\" 2>/dev/null || true
        done
        if ufw --force enable >/dev/null 2>&1; then
            exit 0
        else
            if [[ -f '$UFW_BACKUP' ]]; then
                cp '$UFW_BACKUP' '$UFW_BEFORE_RULES'
                ufw --force disable >/dev/null 2>&1
                ufw --force enable >/dev/null 2>&1
            fi
            exit 1
        fi
    "; then
        err "UFW 적용 중 오류가 발생하여 이전 설정으로 자동 복구했습니다."
        return 1
    fi
    ok "방화벽 및 NAT 규칙 적용 완료"
}

# NAT + UFW 포트 추가 (단일 프로토콜)
add_port_rule_single() {
    local name="$1" ip="$2" proto="$3" ext_port="$4" int_port="$5"
    local tag="lxc:${name}:${proto}:${ext_port}"
    local dnat_target

    if [[ "$int_port" == *":"* ]]; then
        dnat_target="${ip}:${int_port//:/-}"
    else
        dnat_target="${ip}:${int_port}"
    fi

    local nat_line="-A PREROUTING -p ${proto} --dport ${ext_port} -m comment --comment \"${tag}\" -j DNAT --to-destination ${dnat_target}"

    ensure_nat_block
    run_root_bash "
        cp '$UFW_BEFORE_RULES' '$UFW_BACKUP'
        if grep -qF '\"${tag}\"' '$UFW_BEFORE_RULES'; then
            echo 'DUPLICATE'
            exit 0
        fi
        awk -v line='$nat_line' '
            BEGIN { in_nat=0; inserted=0 }
            /^\*nat/ { in_nat=1 }
            in_nat && /^-A POSTROUTING/ && !inserted { print line; inserted=1 }
            in_nat && /^COMMIT/ && !inserted { print line; inserted=1; in_nat=0 }
            { print }
        ' '$UFW_BEFORE_RULES' > '${UFW_BEFORE_RULES}.tmp'
        mv '${UFW_BEFORE_RULES}.tmp' '$UFW_BEFORE_RULES'
        chmod 640 '$UFW_BEFORE_RULES'

        ufw allow '${ext_port}/${proto}' comment '${tag}' >/dev/null
        ufw route allow proto '${proto}' to '${ip}' port '${int_port}' comment '${tag}' >/dev/null
    "
}

# 특정 태그 패턴과 일치하는 NAT 및 UFW 규칙 삭제
delete_rules_by_tag_prefix() {
    local tag_pattern="$1"
    run_root_bash "
        cp '$UFW_BEFORE_RULES' '$UFW_BACKUP'
        grep -vF '${tag_pattern}' '$UFW_BEFORE_RULES' > '${UFW_BEFORE_RULES}.tmp'
        mv '${UFW_BEFORE_RULES}.tmp' '$UFW_BEFORE_RULES'
        chmod 640 '$UFW_BEFORE_RULES'

        nat_nums=\$(iptables -t nat -L PREROUTING --line-numbers -n 2>/dev/null | grep -F '${tag_pattern}' | awk '{print \$1}' | sort -rn)
        for n in \$nat_nums; do
            iptables -t nat -D PREROUTING \"\$n\" 2>/dev/null || true
        done

        nums=\$(ufw status numbered | grep -F '${tag_pattern}' | sed -n 's/^\[ *\([0-9]\+\)\].*/\1/p' | sort -rn)
        for n in \$nums; do
            yes | ufw delete \"\$n\" >/dev/null 2>&1 || true
        done
    "
    apply_ufw_safely
}

# ==============================================================================
# 기능 1: 상태 대시보드
# ==============================================================================
show_dashboard() {
    echo -e "\n${BOLD}${CYAN}=== LXC 컨테이너 상태 대시보드 (계정: ${LXC_USER}) ===${NC}"
    local containers=()
    mapfile -t containers < <(get_containers)

    if [[ ${#containers[@]} -eq 0 ]]; then
        warn "등록된 컨테이너가 없습니다."
        return
    fi

    local nat_lines=""
    if [[ -r "$UFW_BEFORE_RULES" ]]; then
        nat_lines="$(grep -E 'lxc:' "$UFW_BEFORE_RULES" 2>/dev/null || true)"
    elif [[ $EUID -eq 0 ]]; then
        nat_lines="$(grep -E 'lxc:' "$UFW_BEFORE_RULES" 2>/dev/null || true)"
    else
        nat_lines="$(run_root_bash "grep -E 'lxc:' '$UFW_BEFORE_RULES' 2>/dev/null || true" 2>/dev/null || true)"
    fi

    printf "\n${BOLD}%-15s %-8s %-4s %-14s %-18s %s${NC}\n" "NAME" "STATE" "AUTO" "IP ADDRESS" "LIMITS(C/R/G)" "FORWARDED PORTS"
    printf "%s\n" "-----------------------------------------------------------------------------------------------"

    for c in "${containers[@]}"; do
        local st auto ip limits_str ports_str
        st="$(run_lxc lxc-info -n "$c" -sH 2>/dev/null || echo "UNKNOWN")"
        ip="$(get_container_ip "$c")"
        [[ -z "$ip" ]] && ip="-"
        limits_str="$(format_container_limits "$c")"

        if grep -qE '^[[:space:]]*lxc\.start\.auto[[:space:]]*=[[:space:]]*1' "${LXC_DIR}/${c}/config" 2>/dev/null; then
            auto="ON"
        else
            auto="OFF"
        fi

        ports_str="$(echo "$nat_lines" | grep -F "\"lxc:${c}:" | awk '
            {
                proto=""; dport=""; dest="";
                for(i=1;i<=NF;i++) {
                    if($i=="-p") proto=$(i+1);
                    if($i=="--dport") dport=$(i+1);
                    if($i=="--to-destination") dest=$(i+1);
                }
                split(dest, a, ":");
                iport = (a[2] != "") ? a[2] : dport;
                printf "%s:%s->%s, ", proto, dport, iport;
            }
        ' | sed 's/, $//')"
        [[ -z "$ports_str" ]] && ports_str="-"

        local color="$RED"
        [[ "$st" == "RUNNING" ]] && color="$GREEN"
        printf "%-15s ${color}%-8s${NC} %-4s %-14s %-18s %s\n" "$c" "$st" "$auto" "$ip" "$limits_str" "$ports_str"
    done
    echo
}

# ==============================================================================
# 기능 2: 컨테이너 생성
# ==============================================================================
create_container() {
    echo -e "\n${BOLD}${CYAN}=== 새 LXC 컨테이너 생성 ===${NC}"

    # 1) 이름 입력
    local name
    while true; do
        read -rp "컨테이너 이름 입력 (영문/숫자/-/_): " name
        if [[ -z "$name" ]]; then
            warn "취소되었습니다."
            return
        elif [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            err "영문, 숫자, '-', '_'만 사용할 수 있습니다."
        elif run_lxc lxc-ls -1 2>/dev/null | grep -qx "$name"; then
            err "이미 존재하는 컨테이너 이름입니다: $name"
        else
            break
        fi
    done

    # 2) Ubuntu 버전 선택
    echo -e "\nUbuntu 버전을 선택하세요:"
    echo "  1) Ubuntu 26.04 (resolute)"
    echo "  2) Ubuntu 24.04 LTS (noble)"
    echo "  3) Ubuntu 22.04 LTS (jammy)"
    echo "  4) 직접 입력 (코드네임)"
    local ver_choice release
    read -rp "선택 (기본값: 1) [1]: " ver_choice
    ver_choice="${ver_choice:-1}"
    case "$ver_choice" in
        1) release="resolute" ;;
        2) release="noble" ;;
        3) release="jammy" ;;
        4) read -rp "Ubuntu 코드네임 입력 (예: plucky): " release ;;
        *) err "잘못된 선택입니다."; return ;;
    esac

    # 3) 고정 IP 자동 할당 여부 (기본값: Y)
    local use_static static_ip=""
    echo
    read -rp "내부 고정 IP를 자동 할당할까요? (기본값: Y) [Y/n]: " use_static
    use_static="${use_static:-Y}"
    if [[ "$use_static" =~ ^[Yy]$ ]]; then
        static_ip="$(find_next_free_ip)"
        if [[ -n "$static_ip" ]]; then
            info "할당 예정 고정 IP: ${GREEN}${static_ip}${NC}"
        else
            warn "빈 IP를 찾지 못해 DHCP로 생성합니다."
        fi
    fi

    # 4) root 비밀번호 설정
    local root_pw="" root_pw2=""
    echo
    while true; do
        read -srp "컨테이너 root 비밀번호 입력 (비워두면 설정 안 함): " root_pw
        echo
        if [[ -z "$root_pw" ]]; then
            warn "root 비밀번호 설정을 건너뜁니다."
            break
        fi
        read -srp "root 비밀번호 확인: " root_pw2
        echo
        if [[ "$root_pw" == "$root_pw2" ]]; then
            break
        else
            err "비밀번호가 일치하지 않습니다. 다시 입력하세요."
        fi
    done

    # 5) 초기 셋업 항목 개별 선택 (모두 기본값: Y)
    local do_ssh do_del_ubuntu do_autostart
    echo
    echo -e "${BOLD}[초기 셋업 옵션 선택]${NC} (Enter 입력 시 기본값 Y 적용)"
    read -rp "  1) openssh-server 설치 및 SSH 접속 활성화할까요? (기본값: Y) [Y/n]: " do_ssh
    do_ssh="${do_ssh:-Y}"

    read -rp "  2) 기본 'ubuntu' 계정과 잔여 파일을 완전히 삭제할까요? (기본값: Y) [Y/n]: " do_del_ubuntu
    do_del_ubuntu="${do_del_ubuntu:-Y}"

    read -rp "  3) 자동 시작(lxc.start.auto = 1) 설정 후 컨테이너를 재시작할까요? (기본값: Y) [Y/n]: " do_autostart
    do_autostart="${do_autostart:-Y}"

    # 6) 호스트 브리지/UFW 네트워크 허용 보장
    ensure_host_bridge_network

    # 7) 컨테이너 생성 실행
    echo
    info "컨테이너 '${name}' (Ubuntu ${release}, 계정: ${LXC_USER}) 생성 중..."
    if ! run_lxc lxc-create -t download -n "$name" -- -d ubuntu -r "$release" -a amd64; then
        err "컨테이너 생성에 실패했습니다."
        return 1
    fi
    ok "컨테이너 생성 완료"

    local cfg="${LXC_DIR}/${name}/config"
    local gw_ip
    gw_ip="$(get_bridge_gateway)"

    # 8) 고정 IP config 적용
    if [[ -n "$static_ip" ]]; then
        {
            echo ""
            echo "# Static IP configured by lxckit.sh"
            echo "lxc.net.0.ipv4.address = ${static_ip}/24"
            echo "lxc.net.0.ipv4.gateway = ${gw_ip}"
        } >> "$cfg"
        if [[ $EUID -eq 0 && "$LXC_USER" != "root" ]]; then
            chown "${LXC_USER}:${LXC_USER}" "$cfg"
        fi
        ok "LXC config 고정 IP(${static_ip}) 설정 완료"
    fi

    # 9) 컨테이너 시작 및 부팅 대기 (독립 백그라운드 세션)
    info "컨테이너 시작 중..."
    if ! start_lxc_container "$name"; then
        err "컨테이너 시작에 실패했습니다."
        return 1
    fi
    sleep 3

    # 10) 컨테이너 내부 netplan 고정 IP / 게이트웨이 / DNS 구성
    if [[ -n "$static_ip" ]]; then
        info "컨테이너 내부 네트워크(netplan / DNS) 구성 중..."
        run_lxc lxc-attach -n "$name" -- bash -c "
            if command -v netplan >/dev/null 2>&1; then
                cat <<EOF > /etc/netplan/10-lxc.yaml
network:
  version: 2
  ethernets:
    eth0:
      dhcp4: false
      addresses:
        - ${static_ip}/24
      routes:
        - to: default
          via: ${gw_ip}
      nameservers:
        addresses:
          - 1.1.1.1
          - 8.8.8.8
EOF
                chmod 600 /etc/netplan/10-lxc.yaml
                netplan apply >/dev/null 2>&1 || true
            else
                mkdir -p /etc/systemd/resolved.conf.d
                printf '[Resolve]\nDNS=1.1.1.1 8.8.8.8\n' > /etc/systemd/resolved.conf.d/dns.conf
                systemctl restart systemd-resolved >/dev/null 2>&1 || true
            fi
        "
        sleep 2
        ok "컨테이너 내부 고정 IP(${static_ip}) 및 DNS(1.1.1.1, 8.8.8.8) 적용 완료"
    fi

    # 11) root 비밀번호 적용
    if [[ -n "$root_pw" ]]; then
        printf 'root:%s\n' "$root_pw" | run_lxc lxc-attach -n "$name" -- chpasswd
        ok "root 비밀번호 설정 완료"
    fi

    # 12-1) SSH 설치
    if [[ "$do_ssh" =~ ^[Yy]$ ]]; then
        info "openssh-server 설치 및 SSH 설정 중..."
        run_lxc lxc-attach -n "$name" -- bash -c '
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            apt-get install -y -qq openssh-server >/dev/null
            mkdir -p /etc/ssh/sshd_config.d
            cat <<EOF > /etc/ssh/sshd_config.d/99-lxckit.conf
PermitRootLogin yes
PasswordAuthentication yes
EOF
            systemctl enable --now ssh >/dev/null 2>&1 || true
            systemctl restart ssh >/dev/null 2>&1 || true
        '
        ok "SSH 설치 및 활성화 완료"
    fi

    # 12-2) 기본 ubuntu 계정 삭제
    if [[ "$do_del_ubuntu" =~ ^[Yy]$ ]]; then
        info "기본 'ubuntu' 계정 및 잔여 흔적 삭제 중..."
        run_lxc lxc-attach -n "$name" -- bash -c '
            if id ubuntu >/dev/null 2>&1; then
                pkill -9 -u ubuntu 2>/dev/null || true
                deluser --remove-home ubuntu >/dev/null 2>&1 || userdel -r ubuntu >/dev/null 2>&1 || true
                groupdel ubuntu 2>/dev/null || true
            fi
            rm -rf /etc/sudoers.d/90-cloud-init-users /etc/sudoers.d/*ubuntu* /home/ubuntu /var/mail/ubuntu /var/spool/mail/ubuntu
        '
        ok "기본 'ubuntu' 계정 삭제 완료"
    fi

    # 12-3) 자동 시작 설정 후 재시작
    if [[ "$do_autostart" =~ ^[Yy]$ ]]; then
        if ! grep -qE '^[[:space:]]*lxc\.start\.auto' "$cfg"; then
            echo "lxc.start.auto = 1" >> "$cfg"
            if [[ $EUID -eq 0 && "$LXC_USER" != "root" ]]; then
                chown "${LXC_USER}:${LXC_USER}" "$cfg"
            fi
        fi
        ok "자동 시작(lxc.start.auto = 1) 설정 완료"

        info "설정 반영을 위해 컨테이너를 재시작합니다..."
        run_lxc lxc-stop -n "$name" -k 2>/dev/null || true
        start_lxc_container "$name"
        sleep 2
        ok "컨테이너 재시작 완료"
    fi

    local final_ip
    final_ip="$(get_container_ip "$name")"
    echo -e "\n${GREEN}${BOLD}✔ '${name}' 생성 및 구성이 완료되었습니다!${NC}"
    echo -e "  - 내부 IP: ${CYAN}${final_ip:-확인 중}${NC}"
    echo -e "  - 외부 접속이 필요하면 메인 메뉴의 [4. NAT 포트포워딩 관리]에서 포트를 연결하세요."
}

# ==============================================================================
# 기능 3: 컨테이너 삭제 (NAT + UFW 규칙 일괄 정리)
# ==============================================================================
delete_container() {
    local name
    name="$(select_container "삭제할 컨테이너를 선택하세요")" || return

    echo -e "${RED}${BOLD}경고:${NC} '${name}' 컨테이너와 연결된 모든 NAT/UFW 포트포워딩 규칙이 영구 삭제됩니다."
    read -rp "정말 삭제하시겠습니까? 컨테이너 이름('${name}')을 다시 입력: " confirm
    if [[ "$confirm" != "$name" ]]; then
        warn "일치하지 않아 삭제를 취소했습니다."
        return
    fi

    info "'${name}' 컨테이너 중지 및 삭제 중..."
    run_lxc lxc-stop -n "$name" -k 2>/dev/null || true
    if run_lxc lxc-destroy -n "$name"; then
        ok "컨테이너 '${name}' 삭제 완료"
    else
        err "컨테이너 삭제 중 오류가 발생했습니다."
        return 1
    fi

    info "'${name}' 관련 NAT 및 UFW 규칙 정리 중..."
    delete_rules_by_tag_prefix "lxc:${name}:"
    ok "'${name}' 및 관련 네트워크 설정이 모두 제거되었습니다."
}

# ==============================================================================
# 기능 4: NAT 포트포워딩 관리 (추가 / 개별 삭제 / 조회)
# ==============================================================================
manage_nat() {
    local name
    name="$(select_container "NAT 포트를 관리할 컨테이너를 선택하세요")" || return

    local ip
    ip="$(get_container_ip "$name")"
    if [[ -z "$ip" ]]; then
        err "'${name}'의 내부 IP를 확인할 수 없습니다. 컨테이너를 먼저 시작하거나 고정 IP를 설정하세요."
        return
    fi

    while true; do
        echo -e "\n${BOLD}${CYAN}=== NAT 포트포워딩 관리: ${name} (${ip}) ===${NC}"
        echo "  1) 포트 포워딩 추가 (단일 / 범위, TCP / UDP / BOTH)"
        echo "  2) 포트 포워딩 개별 삭제"
        echo "  3) 현재 할당된 포트 조회"
        echo "  0) 이전 메뉴로"
        read -rp "선택: " sub

        case "$sub" in
            1)
                local proto ext_port int_port
                echo -e "\n프로토콜 선택:  1) TCP   2) UDP   3) TCP+UDP (BOTH)"
                read -rp "선택 (기본값: 1) [1]: " p_choice
                case "${p_choice:-1}" in
                    1) proto="tcp" ;;
                    2) proto="udp" ;;
                    3) proto="both" ;;
                    *) err "잘못된 선택입니다."; continue ;;
                esac

                read -rp "외부 포트 입력 (단일: 222 / 범위: 62101:62103): " ext_port
                if [[ ! "$ext_port" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
                    err "올바른 포트 형식이 아닙니다. (예: 222 또는 62101:62103)"
                    continue
                fi

                read -rp "컨테이너 내부 포트 입력 [기본값: ${ext_port}]: " int_port
                int_port="${int_port:-$ext_port}"
                if [[ ! "$int_port" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
                    err "올바른 포트 형식이 아닙니다."
                    continue
                fi

                if [[ "$ext_port" == *":"* && "$int_port" != *":"* ]] || [[ "$ext_port" != *":"* && "$int_port" == *":"* ]]; then
                    err "포트 범위는 외부와 내부 형식을 동일하게 맞춰야 합니다."
                    continue
                fi

                info "규칙 추가 중 (${proto^^} ${ext_port} -> ${ip}:${int_port})..."
                if [[ "$proto" == "both" ]]; then
                    add_port_rule_single "$name" "$ip" "tcp" "$ext_port" "$int_port"
                    add_port_rule_single "$name" "$ip" "udp" "$ext_port" "$int_port"
                else
                    add_port_rule_single "$name" "$ip" "$proto" "$ext_port" "$int_port"
                fi
                apply_ufw_safely
                ;;

            2)
                local rules=()
                mapfile -t rules < <(run_root_bash "grep -F '\"lxc:${name}:' '$UFW_BEFORE_RULES' 2>/dev/null || true")
                if [[ ${#rules[@]} -eq 0 ]]; then
                    warn "'${name}'에 등록된 포트포워딩 규칙이 없습니다."
                    continue
                fi

                echo -e "\n${BOLD}삭제할 포트 규칙을 선택하세요:${NC}"
                local idx=1
                local tags=()
                for r in "${rules[@]}"; do
                    local tag p dp dest
                    tag="$(echo "$r" | sed -n 's/.*--comment "\([^"]*\)".*/\1/p')"
                    p="$(echo "$r" | awk '{for(i=1;i<=NF;i++) if($i=="-p") print $(i+1)}')"
                    dp="$(echo "$r" | awk '{for(i=1;i<=NF;i++) if($i=="--dport") print $(i+1)}')"
                    dest="$(echo "$r" | awk '{for(i=1;i<=NF;i++) if($i=="--to-destination") print $(i+1)}')"
                    tags+=("$tag")
                    printf "  ${CYAN}%2d)${NC} %-4s 외부:%-12s -> %s  ${DIM}[%s]${NC}\n" "$idx" "${p^^}" "$dp" "$dest" "$tag"
                    ((idx++))
                done
                echo -e "  ${DIM} 0) 취소${NC}"

                local del_choice
                read -rp "번호 입력: " del_choice
                if [[ "$del_choice" == "0" ]]; then
                    continue
                elif [[ "$del_choice" =~ ^[0-9]+$ ]] && (( del_choice >= 1 && del_choice <= ${#tags[@]} )); then
                    local target_tag="${tags[$((del_choice - 1))]}"
                    info "규칙 삭제 중: ${target_tag}"
                    delete_rules_by_tag_prefix "$target_tag"
                else
                    err "올바른 번호를 입력하세요."
                fi
                ;;

            3)
                echo -e "\n${BOLD}[${name}] 현재 NAT 포트포워딩 목록:${NC}"
                local found
                found="$(run_root_bash "grep -F '\"lxc:${name}:' '$UFW_BEFORE_RULES' 2>/dev/null || true")"
                if [[ -z "$found" ]]; then
                    warn "등록된 포트가 없습니다."
                else
                    echo "$found" | awk '{
                        p=""; dp=""; dest="";
                        for(i=1;i<=NF;i++) {
                            if($i=="-p") p=$(i+1);
                            if($i=="--dport") dp=$(i+1);
                            if($i=="--to-destination") dest=$(i+1);
                        }
                        printf "  - %-4s 외부:%-12s -> %s\n", toupper(p), dp, dest;
                    }'
                fi
                ;;

            0) return ;;
            *) err "잘못된 입력입니다." ;;
        esac
    done
}

# ==============================================================================
# 기능 5: 전원 제어 및 즉시 접속
# ==============================================================================
power_and_attach() {
    local name
    name="$(select_container "제어할 컨테이너를 선택하세요")" || return

    while true; do
        local st ip
        st="$(run_lxc lxc-info -n "$name" -sH 2>/dev/null || echo "UNKNOWN")"
        ip="$(get_container_ip "$name")"
        echo -e "\n${BOLD}${CYAN}=== 전원 제어 및 접속: ${name} (${st} / IP: ${ip:-없음}) ===${NC}"
        echo "  1) 시작 (Start)"
        echo "  2) 정상 중지 (Stop)"
        echo "  3) 강제 중지 (Force Stop)"
        echo "  4) 재시작 (Restart)"
        echo "  5) 독립 세션으로 셸 접속 (lxc-attach 후 스크립트 종료)"
        echo "  0) 이전 메뉴로"
        read -rp "선택: " act

        case "$act" in
            1)
                start_lxc_container "$name" && ok "'${name}' 시작됨" || err "시작 실패"
                ;;
            2)
                run_lxc lxc-stop -n "$name" && ok "'${name}' 중지됨" || err "중지 실패"
                ;;
            3)
                run_lxc lxc-stop -n "$name" -k && ok "'${name}' 강제 중지됨" || err "강제 중지 실패"
                ;;
            4)
                run_lxc lxc-stop -n "$name" -k 2>/dev/null || true
                start_lxc_container "$name" && ok "'${name}' 재시작됨" || err "재시작 실패"
                ;;
            5)
                if [[ "$st" != "RUNNING" ]]; then
                    err "컨테이너가 실행 중이 아닙니다. 먼저 시작해 주세요."
                else
                    attach_lxc_container "$name"
                fi
                ;;
            0) return ;;
            *) err "잘못된 입력입니다." ;;
        esac
    done
}

# ==============================================================================
# 기능 6: 컨테이너 자원 제한 관리 (CPU / RAM / Swap / GPU)
# ==============================================================================
manage_resources() {
    local name
    name="$(select_container "자원 제한을 설정할 컨테이너를 선택하세요")" || return

    local cfg="${LXC_DIR}/${name}/config"
    if [[ ! -f "$cfg" ]]; then
        err "컨테이너 설정 파일(${cfg})을 찾을 수 없습니다."
        return
    fi

    local host_cpus host_mem
    host_cpus="$(nproc 2>/dev/null || echo "?")"
    host_mem="$(free -h 2>/dev/null | awk '/^Mem:/ {print $2}' || echo "?")"

    while true; do
        local st cpu_cfg ram_cfg swap_cfg cpu_disp ram_disp swap_disp gpu_disp
        st="$(run_lxc lxc-info -n "$name" -sH 2>/dev/null || echo "UNKNOWN")"
        cpu_cfg="$(get_config_value "$cfg" "lxc.cgroup2.cpu.max")"
        ram_cfg="$(get_config_value "$cfg" "lxc.cgroup2.memory.max")"
        swap_cfg="$(get_config_value "$cfg" "lxc.cgroup2.memory.swap.max")"
        gpu_disp="$(get_gpu_passthrough_status "$cfg")"

        cpu_disp="$(format_cpu_quota "$cpu_cfg")"
        [[ "$cpu_disp" == "-" ]] && cpu_disp="무제한" || cpu_disp="${cpu_disp} (${cpu_cfg})"
        [[ -z "$ram_cfg" || "$ram_cfg" == "max" ]] && ram_disp="무제한" || ram_disp="$ram_cfg"
        [[ -z "$swap_cfg" || "$swap_cfg" == "max" ]] && swap_disp="무제한" || swap_disp="$swap_cfg"

        echo -e "\n${BOLD}${CYAN}=== 자원 제한 관리: ${name} (${st}) ===${NC}"
        echo -e "${DIM}  호스트 전체 자원: CPU ${host_cpus}코어 / RAM ${host_mem}${NC}"
        echo -e "  현재 설정 - CPU: ${GREEN}${cpu_disp}${NC} | RAM: ${GREEN}${ram_disp}${NC} | Swap: ${GREEN}${swap_disp}${NC}"
        echo -e "  GPU 패스스루: ${GREEN}${gpu_disp}${NC}"
        echo "  1) CPU 최대 코어 수 설정 (예: 2, 1.5 / 무제한: max)"
        echo "  2) RAM 최대 용량 설정 (예: 4G, 2048M / 무제한: max)"
        echo "  3) Swap 최대 용량 설정 (예: 1G, 0=차단 / 무제한: max)"
        echo "  4) GPU 패스스루 관리 (내장 iGPU / 외장 AMD·NVIDIA)"
        echo "  5) CPU / RAM / Swap 제한 초기화 (무제한, GPU 설정 유지)"
        echo "  0) 이전 메뉴로"
        read -rp "선택: " r_act

        case "$r_act" in
            1)
                local cpu_in quota
                read -rp "최대 CPU 코어 수 입력 (예: 2, 1.5 / 무제한: max): " cpu_in
                cpu_in="${cpu_in,,}"
                if [[ -z "$cpu_in" ]]; then
                    warn "취소되었습니다."
                    continue
                elif [[ "$cpu_in" == "max" ]]; then
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.cpu.max" ""
                    ok "CPU 제한을 무제한으로 변경했습니다."
                    apply_cgroup2_live "$name" "cpu.max" "max 100000"
                elif [[ "$cpu_in" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v c="$cpu_in" 'BEGIN{exit !(c > 0)}'; then
                    quota="$(awk -v c="$cpu_in" 'BEGIN{printf "%d", c * 100000}')"
                    if (( quota < 1000 )); then
                        err "너무 작은 값입니다. 0.01 이상으로 입력하세요."
                        continue
                    fi
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.cpu.max" "${quota} 100000"
                    ok "CPU 최대치를 ${cpu_in}코어(${quota} 100000)로 저장했습니다."
                    apply_cgroup2_live "$name" "cpu.max" "${quota} 100000"
                else
                    err "올바른 형식이 아닙니다. 숫자(예: 2, 1.5) 또는 max를 입력하세요."
                fi
                ;;

            2)
                local ram_in ram_norm
                read -rp "최대 RAM 용량 입력 (예: 4G, 2048M / 무제한: max): " ram_in
                if [[ -z "$ram_in" ]]; then
                    warn "취소되었습니다."
                    continue
                elif [[ "${ram_in,,}" == "max" ]]; then
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.max" ""
                    ok "RAM 제한을 무제한으로 변경했습니다."
                    apply_cgroup2_live "$name" "memory.max" "max"
                elif [[ "$ram_in" =~ ^[1-9][0-9]*[KkMmGgTt]$ ]]; then
                    ram_norm="${ram_in^^}"
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.max" "$ram_norm"
                    ok "RAM 최대치를 ${ram_norm}로 저장했습니다."
                    apply_cgroup2_live "$name" "memory.max" "$ram_norm"
                else
                    err "올바른 형식이 아닙니다. 단위 포함(예: 512M, 4G) 또는 max를 입력하세요."
                fi
                ;;

            3)
                local swap_in swap_norm
                read -rp "최대 Swap 용량 입력 (예: 1G, 512M, 0=차단 / 무제한: max): " swap_in
                if [[ -z "$swap_in" ]]; then
                    warn "취소되었습니다."
                    continue
                elif [[ "${swap_in,,}" == "max" ]]; then
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.swap.max" ""
                    ok "Swap 제한을 무제한으로 변경했습니다."
                    apply_cgroup2_live "$name" "memory.swap.max" "max"
                elif [[ "$swap_in" == "0" ]]; then
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.swap.max" "0"
                    ok "Swap 사용을 차단(0)으로 저장했습니다."
                    apply_cgroup2_live "$name" "memory.swap.max" "0"
                elif [[ "$swap_in" =~ ^[1-9][0-9]*[KkMmGgTt]$ ]]; then
                    swap_norm="${swap_in^^}"
                    set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.swap.max" "$swap_norm"
                    ok "Swap 최대치를 ${swap_norm}로 저장했습니다."
                    apply_cgroup2_live "$name" "memory.swap.max" "$swap_norm"
                else
                    err "올바른 형식이 아닙니다. 0, 단위 포함(예: 512M, 1G), 또는 max를 입력하세요."
                fi
                ;;

            4)
                manage_gpu_passthrough "$name" "$cfg"
                ;;

            5)
                set_or_remove_config_key "$cfg" "lxc.cgroup2.cpu.max" ""
                set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.max" ""
                set_or_remove_config_key "$cfg" "lxc.cgroup2.memory.swap.max" ""
                ok "CPU / RAM / Swap 제한을 무제한으로 초기화했습니다. (GPU 패스스루 설정은 유지됨)"
                apply_cgroup2_live "$name" "cpu.max" "max 100000"
                apply_cgroup2_live "$name" "memory.max" "max"
                apply_cgroup2_live "$name" "memory.swap.max" "max"
                ;;

            0) return ;;
            *) err "잘못된 입력입니다." ;;
        esac
    done
}

# ==============================================================================
# 메인 루프
# ==============================================================================
main_menu() {
    check_dependencies
    ensure_unprivileged_env
    while true; do
        echo -e "\n${BOLD}${BLUE}================================================${NC}"
        echo -e "${BOLD}   LXC 통합 관리 도구 (lxckit.sh)${NC}"
        echo -e "${DIM}   LXC 실행 계정: ${LXC_USER} | 경로: ${LXC_DIR}${NC}"
        echo -e "${BOLD}${BLUE}================================================${NC}"
        echo "  1) 컨테이너 상태 대시보드"
        echo "  2) 컨테이너 생성 (고정 IP / 비밀번호 / 초기 셋업)"
        echo "  3) 컨테이너 삭제 (NAT & UFW 규칙 일괄 정리)"
        echo "  4) NAT 포트포워딩 관리 (추가 / 개별 삭제 / 조회)"
        echo "  5) 컨테이너 전원 제어 & 즉시 접속"
        echo "  6) 컨테이너 자원 제한 관리 (CPU / RAM / Swap / GPU)"
        echo "  0) 종료"
        echo -e "${BLUE}------------------------------------------------${NC}"
        read -rp "메뉴 선택: " choice

        case "$choice" in
            1) show_dashboard; pause ;;
            2) create_container; pause ;;
            3) delete_container; pause ;;
            4) manage_nat ;;
            5) power_and_attach ;;
            6) manage_resources ;;
            0) echo "종료합니다."; exit 0 ;;
            *) err "올바른 번호를 입력하세요." ;;
        esac
    done
}

main_menu

#!/bin/bash
# Bobarev Shell v3.22.41 — комбайн для VPS и SBC-шлюзов: безопасность,
# Tailscale, Yggdrasil (ygg0), VLESS-XHTTP (REALITY / Direct TLS),
# Cloudflare CDN (Nginx mTLS) и MASQUE (usque0 TUN), Hysteria 2, AWG.
# Включает RealiTLScanner, UFW CF-Only, Headscale+DERP, LAN-роутер и аудит сети.

set -euo pipefail

SCRIPT_VERSION="3.22.41"

C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_RED='\033[0;31m'
C_BLUE='\033[0;34m'
C_CYAN='\033[0;36m'
C_BOLD='\033[1m'
C_WHITE='\033[1;37m'
C_RESET='\033[0m'

MODULE_CANCELED=false

export PATH="/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

export TERM_COLS=$(tput cols 2>/dev/null || echo 85)
export TERM_LINES=$(tput lines 2>/dev/null || echo 27)
export WT_WIDTH=$((TERM_COLS < 85 ? TERM_COLS : 85))
export WT_HEIGHT=$((TERM_LINES < 27 ? TERM_LINES : 27))

# Конфигурационные пути стека VLESS-REALITY (XTLS Vision + Finalmask) и
# Hysteria 2
XRAY_BIN="/usr/local/bin/xray"
XRAY_CFG="/etc/xray/config.json"
XRAY_SERVICE="/etc/systemd/system/bobarev-xray.service"

SYSTEM_TYPE="Cloud_VPS"
if [ -f /etc/armbian-release ] || [ -f /etc/default/armbian-zram ] || grep -q -i "armbian\|nanopi\|raspberry" /etc/os-release 2>/dev/null; then
    SYSTEM_TYPE="SBC_Armbian"
elif [ -d /sys/class/power_supply ] && ls /sys/class/power_supply/BAT* >/dev/null 2>&1; then
    SYSTEM_TYPE="Laptop_PC"
elif [ "$(systemctl get-default 2>/dev/null)" = "graphical.target" ]; then
    SYSTEM_TYPE="Desktop_PC"
fi

get_system_type_human() {
    case "$SYSTEM_TYPE" in
        SBC_Armbian) echo "Одноплатный мини-ПК (Armbian)" ;;
        Laptop_PC)   echo "Ноутбук (Портативный ПК)" ;;
        Desktop_PC)  echo "Стационарный компьютер (ПК)" ;;
        *)           echo "Облачный сервер (VPS)" ;;
    esac
}

get_system_type_short() {
    case "$SYSTEM_TYPE" in
        SBC_Armbian) echo "Мини-ПК Armbian" ;;
        Laptop_PC)   echo "Ноутбук" ;;
        Desktop_PC)  echo "Компьютер" ;;
        *)           echo "Сервер VPS" ;;
    esac
}

get_wan_if() {
    local dev=""
    dev=$(ip -4 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|wgcf|wg-cascade|warp|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)
    if [ -z "$dev" ]; then
        dev=$(ip -6 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|wgcf|wg-cascade|warp|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)
    fi
    echo "$dev"
}

DEFAULT_WAN_IF=$(get_wan_if)

get_cpu_rps_mask() {
    local ncpu
    ncpu=$(nproc 2>/dev/null || echo 1)
    [[ "$ncpu" =~ ^[0-9]+$ ]] || ncpu=1
    (( ncpu < 1 )) && ncpu=1
    (( ncpu > 64 )) && ncpu=64
    python3 -c "print(hex((1 << $ncpu) - 1)[2:])" 2>/dev/null || printf '%x' $(( (1 << (ncpu > 16 ? 16 : ncpu)) - 1 ))
}

silent_run() { "$@" >/dev/null 2>&1 || true; }

safe_restart_systemd_service() {
    local svc="$1"
    [ -z "$svc" ] && return 1
    silent_run systemctl stop "$svc"
    silent_run systemctl daemon-reload
    silent_run systemctl reset-failed "$svc"
    silent_run systemctl enable "$svc"
    if ! systemctl start "$svc" 2>/dev/null; then
        sleep 1
        silent_run systemctl reset-failed "$svc"
        systemctl start "$svc" || true
    fi
}

verify_sha256() {
    local file="$1"
    local expected="$2"
    [ -z "$expected" ] && return 0
    local act_sha=$(sha256sum "$file" | awk '{print $1}')
    if [ "$act_sha" != "$expected" ]; then
        echo -e "${C_RED} Ошибка: контрольная сумма SHA256 файла $file не совпала!${C_RESET}"
        return 1
    fi
    return 0
}

get_sshd_cmd() {
    if command -v sshd &>/dev/null; then echo "sshd"
    elif [ -x /usr/sbin/sshd ]; then echo "/usr/sbin/sshd"
    elif [ -x /sbin/sshd ]; then echo "/sbin/sshd"
    else echo ""; fi
}

get_active_user() {
    local u="${SUDO_USER:-${LOGNAME:-${USER:-}}}"
    if [ -z "$u" ] || [ "$u" = "root" ]; then
        u=$(getent passwd | awk -F: '$3>=1000 && $3<60000 && $1!="nobody" {print $1; exit}' 2>/dev/null || echo "")
    fi
    if [ -z "$u" ]; then u=$(id -nu 2>/dev/null || logname 2>/dev/null || echo "nobody"); fi
    echo "$u"
}

get_tailscale_whoami() {
    local raw=$(tailscale whoami 2>/dev/null || echo "")
    local ts_user="N/A"
    local ts_name="N/A"
    
    if [ -n "$raw" ]; then
        ts_user=$(echo "$raw" | grep -oE '[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}' | head -n 1 || echo "N/A")
        ts_name=$(echo "$raw" | grep -oE '[a-zA-Z0-9.-]+\.(ts|tailscale)\.net' | head -n 1 || echo "N/A")
        
        if [ "$ts_name" = "N/A" ]; then
            ts_name=$(tailscale status --peers=false 2>/dev/null | awk 'NR==1 {print $2}' || echo "")
            [ -z "$ts_name" ] && ts_name="N/A"
        fi
    fi
    echo "${ts_name}|${ts_user}"
}

is_tailscale_authenticated() {
    ! command -v tailscale &>/dev/null && return 1
    local ts_ip=$(tailscale ip -4 2>/dev/null || echo "")
    [ -n "$ts_ip" ] && return 0
    local status_out=$(tailscale status --peers=false 2>/dev/null || echo "Logged out")
    echo "$status_out" | grep -q -iE "Logged out|NeedsLogin|Stopped" && return 1
    return 0
}

is_tailscale_web_active() {
    ! command -v tailscale &>/dev/null && return 1
    local web_val=$(tailscale get webclient 2>/dev/null || echo "false")
    [ "$web_val" = "true" ] && return 0
    systemctl is-active --quiet tailscale-web.service 2>/dev/null && return 0
    ps aux 2>/dev/null | grep -v grep | grep -q -iE "tailscale.*web" && return 0
    return 1
}

is_derp_active() {
    systemctl is-active --quiet derper.service 2>/dev/null && return 0
    return 1
}

is_vless_active() {
    systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ -f "/etc/xray/config.json" ] && return 0
    return 1
}

is_naive_active() {
    is_vless_active
}

is_warp_active() {
    systemctl is-active --quiet usque.service 2>/dev/null && return 0
    return 1
}

is_wg0_active() {
    systemctl is-active --quiet wg-quick@wg0.service 2>/dev/null && return 0
    ip link show wg0 >/dev/null 2>&1 && return 0
    return 1
}

ensure_wg_kernel_modules() {
    silent_run modprobe wireguard
    silent_run modprobe nf_conntrack
    silent_run modprobe tcp_bbr
    silent_run modprobe ip6table_mangle
    silent_run modprobe xt_TCPMSS
    mkdir -p /etc/modules-load.d
    cat << 'MOD_EOF' > /etc/modules-load.d/bobarev-network-modules.conf
wireguard
nf_conntrack
tcp_bbr
ip6table_mangle
xt_TCPMSS
MOD_EOF
}

get_tailscale_netfilter_mode() {
    ! command -v tailscale &>/dev/null && { echo "none"; return 0; }
    if [ -f /etc/default/bobarev-netfilter ]; then
        local saved_mode=$(grep -E '^TS_NETFILTER_MODE=' /etc/default/bobarev-netfilter 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "")
        if [ "$saved_mode" = "off" ] || [ "$saved_mode" = "on" ]; then
            echo "$saved_mode"
            return 0
        fi
    fi
    local pref_line=$(tailscale debug prefs 2>/dev/null | grep -i '"NetfilterMode"' || echo "")
    if echo "$pref_line" | grep -q -iE '"off"|:[[:space:]]*0[,[:space:]]*$'; then
        echo "off"
        return 0
    elif echo "$pref_line" | grep -q -iE '"nodivert"|:[[:space:]]*1[,[:space:]]*$'; then
        echo "nodivert"
        return 0
    elif echo "$pref_line" | grep -q -iE '"on"|:[[:space:]]*2[,[:space:]]*$'; then
        echo "on"
        return 0
    fi
    if iptables -S FORWARD 2>/dev/null | grep -q "ts-forward"; then
        echo "on"
    else
        echo "off"
    fi
}

get_iface_status_tag() {
    local iface="$1"
    local state="Отключен"
    if ip link show "$iface" 2>/dev/null | grep -q "<[^>]*UP"; then
        state="Активен"
    fi
    local ip4=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || echo "")
    if [ -n "$ip4" ]; then
        echo "[${state}: ${ip4}]"
    else
        echo "[${state}: без IP]"
    fi
}

# ------------------------------------------------------------------------------
# ДИНАМИЧЕСКИЙ ВЫБОР ИНТЕРФЕЙСОВ И ХЕЛПЕРЫ UFW / NAT / DERP / КАСКАД
# ------------------------------------------------------------------------------
disable_ufw_strict_rpfilter() {
    if [ -f /etc/ufw/sysctl.conf ]; then
        sed -i 's/rp_filter=1/rp_filter=0/g' /etc/ufw/sysctl.conf 2>/dev/null || true
    fi
    for rp in /proc/sys/net/ipv4/conf/*/rp_filter; do
        [ -f "$rp" ] && echo 0 > "$rp" 2>/dev/null || true
    done
}

ensure_ufw_mangle_tcpmss() {
    if [ -f /etc/ufw/before.rules ]; then
        if ! grep -q "TCPMSS" /etc/ufw/before.rules; then
            sed -i '1s/^/*mangle\n:FORWARD ACCEPT [0:0]\n-F FORWARD\n-A FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu\nCOMMIT\n\n/' /etc/ufw/before.rules
        elif ! grep -q "^-F FORWARD" /etc/ufw/before.rules; then
            sed -i '/^:FORWARD ACCEPT/a -F FORWARD' /etc/ufw/before.rules 2>/dev/null || true
        fi
    fi
    if [ -f /etc/ufw/before6.rules ]; then
        sed -i '/^\*mangle/,/^COMMIT/d' /etc/ufw/before6.rules 2>/dev/null || true
    fi
    if command -v ip6tables &>/dev/null; then
        ip6tables -t mangle -F FORWARD 2>/dev/null || true
    fi
}

ensure_ufw_nat_rule() {
    local rule="$1"
    [ ! -f /etc/ufw/before.rules ] && return 0
    if ! grep -q "^\*nat" /etc/ufw/before.rules; then
        sed -i '1s/^/*nat\n:PREROUTING ACCEPT [0:0]\n:POSTROUTING ACCEPT [0:0]\n-F POSTROUTING\nCOMMIT\n\n/' /etc/ufw/before.rules
    else
        if ! grep -q "^:PREROUTING" /etc/ufw/before.rules; then
            sed -i '/^\*nat/a :PREROUTING ACCEPT [0:0]' /etc/ufw/before.rules
        fi
        if ! grep -q "^:POSTROUTING" /etc/ufw/before.rules; then
            sed -i '/^\*nat/a :POSTROUTING ACCEPT [0:0]' /etc/ufw/before.rules
        fi
        if ! grep -q "^-F POSTROUTING" /etc/ufw/before.rules; then
            sed -i '/^:POSTROUTING ACCEPT/a -F POSTROUTING' /etc/ufw/before.rules 2>/dev/null || true
        fi
    fi
    if ! grep -qF -- "$rule" /etc/ufw/before.rules; then
        sed -i "/^:POSTROUTING/a $rule" /etc/ufw/before.rules
    fi
}

apply_wan_exit_ipv6_nft() {
    local wan_dev="$1"
    local quiet="${2:-false}"
    [ -z "$wan_dev" ] && return 0

    silent_run modprobe ip6table_mangle xt_TCPMSS ip6table_nat xt_MASQUERADE
    sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    mkdir -p /etc/sysctl.d
    if [ ! -f /etc/sysctl.d/99-tailscale-forward.conf ]; then
        printf "net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n" > /etc/sysctl.d/99-tailscale-forward.conf
    elif ! grep -q "net.ipv6.conf.all.forwarding" /etc/sysctl.d/99-tailscale-forward.conf 2>/dev/null; then
        echo "net.ipv6.conf.all.forwarding = 1" >> /etc/sysctl.d/99-tailscale-forward.conf
    fi

    if command -v nft &>/dev/null; then
        cat << EOF > /usr/local/bin/bobarev-exit-ip6.sh
#!/bin/bash
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
nft delete table ip6 bobarev_exit_ip6 2>/dev/null || true
nft -f - << NFT_EXIT6_EOF || true
table ip6 bobarev_exit_ip6 {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain forward {
        type filter hook forward priority mangle; policy accept;
        iifname "tailscale0" oifname "${wan_dev}" accept
        iifname "${wan_dev}" oifname "tailscale0" ct state related,established accept
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain postrouting {
        type filter hook postrouting priority mangle; policy accept;
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain nat_post {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "${wan_dev}" masquerade
    }
}
NFT_EXIT6_EOF
EOF
        chmod +x /usr/local/bin/bobarev-exit-ip6.sh
        /usr/local/bin/bobarev-exit-ip6.sh >/dev/null 2>&1 || true
        cat << 'SVC_EOF' > /etc/systemd/system/bobarev-exit-ip6.service
[Unit]
Description=Bobarev Shell Standalone Exit-Node IPv6 NAT & TCPMSS
After=network-online.target ufw.service tailscaled.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/bobarev-exit-ip6.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVC_EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable bobarev-exit-ip6.service >/dev/null 2>&1 || true
        if [ "$quiet" != "true" ]; then
            echo -e "${C_BLUE} Закреплена таблица nftables IPv6 (MASQUERADE + TCPMSS 1220) для $wan_dev.${C_RESET}"
        fi
    elif command -v ip6tables &>/dev/null; then
        ip6tables -C FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || true
        ip6tables -C FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
        ip6tables -t nat -C POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    fi
}

remove_wan_exit_ipv6_nft() {
    local wan_dev="${1:-}"
    systemctl disable --now bobarev-exit-ip6.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/bobarev-exit-ip6.service /usr/local/bin/bobarev-exit-ip6.sh 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    command -v nft &>/dev/null && nft delete table ip6 bobarev_exit_ip6 2>/dev/null || true
    if [ -n "$wan_dev" ] && command -v ip6tables &>/dev/null; then
        ip6tables -t nat -D POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
    fi
}

apply_wan_exit_nat() {
    local wan_dev="$1"
    local quiet="${2:-false}"
    [ -z "$wan_dev" ] && return 0

    local iface_ip_info=$(ip -4 -o addr show dev "$wan_dev" 2>/dev/null || echo "")
    local pub_ip=$(echo "$iface_ip_info" | awk '{print $4}' | cut -d/ -f1 | head -n 1 || echo "")
    local is_mask_32=$(echo "$iface_ip_info" | grep -qw "/32" && echo "yes" || echo "no")

    for r_if in $(ip -br link show 2>/dev/null | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' | grep -vE "^(lo|${wan_dev}|docker.*|veth.*|br-.*)$" || true); do
        iptables -C FORWARD -i "$r_if" -o "$wan_dev" -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "$r_if" -o "$wan_dev" -j ACCEPT 2>/dev/null || true
        iptables -C FORWARD -i "$wan_dev" -o "$r_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "$wan_dev" -o "$r_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    done

    iptables -t nat -D POSTROUTING -s 100.64.0.0/10 -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
    iptables -t nat -D POSTROUTING -s 10.144.144.0/24 -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
    while iptables -t nat -D POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null; do :; done
    if [ -n "$pub_ip" ]; then
        iptables -t nat -D POSTROUTING -s 100.64.0.0/10 -o "$wan_dev" -j SNAT --to-source "$pub_ip" 2>/dev/null || true
        while iptables -t nat -D POSTROUTING -o "$wan_dev" -j SNAT --to-source "$pub_ip" 2>/dev/null; do :; done
    fi

    if [ -f /etc/ufw/before.rules ]; then
        sed -i "/-o ${wan_dev} -j MASQUERADE/d" /etc/ufw/before.rules 2>/dev/null || true
        sed -i "/-o ${wan_dev} -j SNAT/d" /etc/ufw/before.rules 2>/dev/null || true
    fi

    if [ "$is_mask_32" = "yes" ] && [ -n "$pub_ip" ]; then
        iptables -t nat -A POSTROUTING -o "$wan_dev" -j SNAT --to-source "$pub_ip"
        ensure_ufw_nat_rule "-A POSTROUTING -o $wan_dev -j SNAT --to-source $pub_ip"
        if [ "$quiet" != "true" ]; then
            echo -e "${C_BLUE} Обнаружена маска /32 на интерфейсе $wan_dev: закреплена постоянная привязка SNAT ($pub_ip).${C_RESET}"
        fi
    else
        iptables -t nat -A POSTROUTING -o "$wan_dev" -j MASQUERADE
        ensure_ufw_nat_rule "-A POSTROUTING -o $wan_dev -j MASQUERADE"
        if [ "$quiet" != "true" ]; then
            echo -e "${C_BLUE} Закреплено правило маскарадинга (MASQUERADE) для $wan_dev в /etc/ufw/before.rules.${C_RESET}"
        fi
    fi
    apply_wan_exit_ipv6_nft "$wan_dev" "$quiet" || true
    return 0
}

select_and_apply_routed_interfaces() {
    local wan_dev="$1"
    [ -z "$wan_dev" ] && return 0

    local candidate_ifs=$(ip -br link show 2>/dev/null | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' | grep -vE "^(lo|${wan_dev}|docker.*|veth.*|br-.*)$" || echo "")
    if [ -z "$candidate_ifs" ]; then
        echo -e "${C_BLUE} Дополнительные интерфейсы не обнаружены (базовая маршрутизация для $wan_dev включена).${C_RESET}"
        return 0
    fi

    local checklist_items=()
    local count=0
    for cif in $candidate_ifs; do
        local st_tag=$(get_iface_status_tag "$cif")
        checklist_items+=("$cif" "Транзит <-> $wan_dev $st_tag" "ON")
        count=$((count + 1))
    done

    local selected_ifs=""
    local list_h=$((count < 6 ? 6 : count))
    local box_h=$((list_h + 8))
    if selected_ifs=$(whiptail --title "Маршрутизация интерфейсов" --checklist "Выберите интерфейсы для сквозной маршрутизации с $wan_dev (Пробел — выбор, Enter — ОК):" $box_h $WT_WIDTH $list_h "${checklist_items[@]}" 3>&1 1>&2 2>&3); then
        selected_ifs=$(echo "$selected_ifs" | tr -d '"')
        for sif in $selected_ifs; do
            silent_run ufw route allow in on "$sif" out on "$wan_dev" comment "Route $sif to $wan_dev"
            silent_run ufw route allow in on "$wan_dev" out on "$sif" comment "Route $wan_dev to $sif"
            echo -e "${C_BLUE} Разрешена сквозная маршрутизация: $sif <-> $wan_dev.${C_RESET}"
        done
    fi
    return 0
}

# Restore ts-postrouting/ts-forward jumps if ufw reload flushed them
# Keep 100.64.0.0/10 -> table 52 above priority 100 policy rules
ensure_tailscale_cgnat_rule() {
    while ip -4 rule del to 100.64.0.0/10 lookup 52 priority 95 2>/dev/null; do :; done
    ip -4 rule add to 100.64.0.0/10 lookup 52 priority 95 2>/dev/null || true
    cat << 'RULE_EOF' > /etc/systemd/system/bobarev-ts-cgnat-rule.service
[Unit]
Description=Tailscale CGNAT table 52 priority 95 rule
After=network-online.target tailscaled.service bobarev-usque-tun.service usque.service bobarev-router.service bobarev-router-v2.service bobarev-cascade-ru.service bobarev-tailscale-exit-restore.service NetworkManager.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for _ in 1 2 3 4 5 6 7 8 9 10; do /sbin/ip -4 rule show | grep -q "lookup 52" && break; sleep 1; done; sleep 2; /sbin/ip -4 rule del to 100.64.0.0/10 lookup 52 priority 95 2>/dev/null || true; /sbin/ip -4 rule add to 100.64.0.0/10 lookup 52 priority 95'

[Install]
WantedBy=multi-user.target
RULE_EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable bobarev-ts-cgnat-rule.service >/dev/null 2>&1 || true
}

ensure_tailscale_nat_jumps() {
    command -v tailscale &>/dev/null || return 0
    systemctl is-active --quiet tailscaled 2>/dev/null || return 0
    [ "$(get_tailscale_netfilter_mode)" = "on" ] || return 0
    if ! iptables -t nat -S POSTROUTING 2>/dev/null | grep -q -- "-j ts-postrouting"; then
        silent_run systemctl restart tailscaled
    elif ! iptables -S FORWARD 2>/dev/null | grep -q -- "-j ts-forward"; then
        silent_run systemctl restart tailscaled
    fi
}

flush_and_reload_nat() {
    local wan_dev=$(get_wan_if)
    # Preserve foreign NAT chains.
    :
    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        silent_run ufw reload
        ensure_tailscale_nat_jumps
    fi
    if [ -n "$wan_dev" ]; then
        local fwd_pol=$(grep -E "^DEFAULT_FORWARD_POLICY=" /etc/default/ufw 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "DROP")
        if [ "$fwd_pol" = "ACCEPT" ] || [ "$(tailscale get advertise-exit-node 2>/dev/null || echo 'false')" = "true" ] || ip link show tun0 >/dev/null 2>&1; then
            apply_wan_exit_nat "$wan_dev" "true" || true
        fi
    fi
    if is_wg0_active; then
        iptables -t nat -C POSTROUTING -o wg0 -j MASQUERADE 2>/dev/null || iptables -t nat -I POSTROUTING 1 -o wg0 -j MASQUERADE 2>/dev/null || true
    fi
    if [ -x /usr/local/bin/bobarev-cascade-ru.sh ]; then
        /usr/local/bin/bobarev-cascade-ru.sh >/dev/null 2>&1 || true
    fi
    if [ -x /usr/local/sbin/bobarev-router-v2 ] && [ -f /etc/bobarev-router-v2/config ]; then
        /usr/local/sbin/bobarev-router-v2 start >/dev/null 2>&1 || true
    elif [ -x /usr/local/bin/bobarev-router-up.sh ]; then
        /usr/local/bin/bobarev-router-up.sh >/dev/null 2>&1 || true
    fi
    return 0
}

clean_tailscale_iptables_chains() {
    while iptables -D FORWARD -j ts-forward 2>/dev/null; do :; done
    while iptables -D INPUT -j ts-input 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -j ts-postrouting 2>/dev/null; do :; done
    iptables -F ts-forward 2>/dev/null || true
    iptables -X ts-forward 2>/dev/null || true
    iptables -F ts-input 2>/dev/null || true
    iptables -X ts-input 2>/dev/null || true
    iptables -t nat -F ts-postrouting 2>/dev/null || true
    iptables -t nat -X ts-postrouting 2>/dev/null || true

    if command -v ip6tables &>/dev/null; then
        while ip6tables -D FORWARD -j ts-forward 2>/dev/null; do :; done
        while ip6tables -D INPUT -j ts-input 2>/dev/null; do :; done
        while ip6tables -t nat -D POSTROUTING -j ts-postrouting 2>/dev/null; do :; done
        ip6tables -F ts-forward 2>/dev/null || true
        ip6tables -X ts-forward 2>/dev/null || true
        ip6tables -F ts-input 2>/dev/null || true
        ip6tables -X ts-input 2>/dev/null || true
        ip6tables -t nat -F ts-postrouting 2>/dev/null || true
        ip6tables -t nat -X ts-postrouting 2>/dev/null || true
    fi
}

set_tailscale_netfilter_priority() {
    local target_mode="$1"
    local quiet="${2:-false}"
    local wan_dev=$(get_wan_if)

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    mkdir -p /etc/sysctl.d
    cat << 'TS_EOF' > /etc/sysctl.d/99-tailscale-forward.conf
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
TS_EOF

    echo "TS_NETFILTER_MODE=\"$target_mode\"" > /etc/default/bobarev-netfilter

    if [ "$target_mode" = "off" ]; then
        silent_run tailscale set --netfilter-mode=off
        clean_tailscale_iptables_chains

        if [ -n "$wan_dev" ]; then
            for r_if in $(ip -br link show 2>/dev/null | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' | grep -vE "^(lo|${wan_dev}|docker.*|veth.*|br-.*)$" || true); do
                silent_run ufw route allow in on "$r_if" out on "$wan_dev" comment "Route $r_if to $wan_dev"
                silent_run ufw route allow in on "$wan_dev" out on "$r_if" comment "Route $wan_dev to $r_if"
            done
            apply_wan_exit_nat "$wan_dev" "true"
        fi
        flush_and_reload_nat
        clean_tailscale_iptables_chains
        if [ "$quiet" != "true" ]; then
            echo -e "${C_GREEN} Приоритет сетевых правил передан брандмауэру UFW (системный режим).${C_RESET}"
        fi
    else
        silent_run tailscale set --netfilter-mode=on
        flush_and_reload_nat
        if [ "$quiet" != "true" ]; then
            echo -e "${C_BLUE} Приоритет сетевых правил оставлен Tailscale (встроенный авто-режим).${C_RESET}"
        fi
    fi
    return 0
}

# ------------------------------------------------------------------------------
# ИНТЕРАКТИВНЫЙ СКАНЕР ПОРТОВ И СТЕК VLESS-REALITY (XTLS VISION + FINALMASK)
# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
audit_and_clean_stale_tunnel_processes() {
    # Ищет зависшие/осиротевшие туннельные процессы по /proc/<PID>/cmdline
    # и systemd-юнитам (например, забытый naive-masque-bridge.json),
    # чтобы чужой xray/usque/hysteria не маскировался под целевой сервис.
    local menu_title="${1:-выбранный пункт меню}"
    local allowed_cmdline_regex="${2:-}"
    local target_bins="^(xray|usque|hysteria|sing-box|naive|cloudflared|derper|nginx|caddy)$"

    local -a stale_pids=()
    local -a stale_units=()
    local -a stale_lines=()

    local p_info pid comm cmdline unit ports_str
    while IFS= read -r p_info; do
        [ -z "$p_info" ] && continue
        pid=$(printf '%s' "$p_info" | awk '{print $1}')
        comm=$(printf '%s' "$p_info" | awk '{print $2}')
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ "$comm" =~ $target_bins ]] || continue

        cmdline=""
        if [ -r "/proc/${pid}/cmdline" ]; then
            cmdline=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | sed 's/[[:space:]]*$//' || true)
        fi
        [ -z "$cmdline" ] && cmdline="$comm"

        if [ -n "$allowed_cmdline_regex" ] && [[ "$cmdline" =~ $allowed_cmdline_regex ]]; then
            continue
        fi

        # Не трогаем nginx, если он обслуживает активный локальный Self-steal SNI (127.0.0.1:8443)
        if [ "$comm" = "nginx" ]; then
            local active_dest=""
            [ -f "$GLOBAL_VLESS_ENV" ] && active_dest=$(awk -F'=' '/^XRAY_REALITY_DEST=/{gsub(/"/, "", $2); print $2; exit}' "$GLOBAL_VLESS_ENV" 2>/dev/null || true)
            if [[ "$active_dest" == 127.0.0.1:* ]] || [ -s /etc/nginx/conf.d/xray-selfsteal.conf ]; then
                continue
            fi
        fi

        unit=""
        if command -v systemctl >/dev/null 2>&1; then
            unit=$(ps -o unit= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)
            [[ "$unit" == *".scope" || "$unit" == "init.scope" ]] && unit=""
        fi

        ports_str=$(ss -H -ltunp 2>/dev/null | awk -v p="pid=${pid}," '$0 ~ p {print $1":"$5}' | paste -sd ',' - || true)
        stale_pids+=("$pid")
        [ -n "$unit" ] && stale_units+=("$unit")
        stale_lines+=("  • PID ${pid}${unit:+ [${unit}]}${ports_str:+ (порты: ${ports_str})}: ${cmdline}")
    done < <(ps -eo pid=,comm= 2>/dev/null || true)

    if [ "${#stale_lines[@]}" -eq 0 ]; then
        return 0
    fi

    echo -e "\n${C_YELLOW} ======================================================================${C_RESET}"
    echo -e "${C_YELLOW} ОБНАРУЖЕНЫ КОНФЛИКТУЮЩИЕ ИЛИ ЗАВИСШИЕ ПРОЦЕССЫ (${menu_title}):${C_RESET}"
    echo -e "${C_YELLOW} ======================================================================${C_RESET}"
    local sl
    for sl in "${stale_lines[@]}"; do
        echo -e "${C_CYAN}${sl}${C_RESET}"
    done
    echo ""

    if prompt_yn "Остановить и отключить найденные процессы перед запуском «${menu_title}»?" "true"; then
        local u
        if [ "${#stale_units[@]}" -gt 0 ]; then
            while IFS= read -r u; do
                [ -z "$u" ] && continue
                silent_run systemctl stop "$u" 2>/dev/null || true
                silent_run systemctl disable "$u" 2>/dev/null || true
            done < <(printf '%s\n' "${stale_units[@]}" | sort -u)
        fi
        local sp
        for sp in "${stale_pids[@]}"; do
            if kill -0 "$sp" 2>/dev/null; then
                kill -TERM "$sp" 2>/dev/null || true
                sleep 0.3
                kill -0 "$sp" 2>/dev/null && kill -KILL "$sp" 2>/dev/null || true
            fi
        done
        echo -e "${C_GREEN} ✔ Зависшие и конфликтующие процессы остановлены.${C_RESET}"
    else
        echo -e "${C_YELLOW} Продолжаем без остановки обнаруженных процессов.${C_RESET}"
    fi
    return 0
}

# ------------------------------------------------------------------------------
scan_and_warn_occupied_ports_interactive() {
    # Сканирует указанные порты (формат: "443/tcp" "443/udp" "1080/tcp" или
    # просто "443")
    # НИКОГДА не останавливает сервисы автоматически: если порт занят чужим
    # процессом
    # (или другим модулем), выводит подробное предупреждение и просит
    # запустить пункт меню заново.
    local menu_item_title="${1:-выбранный пункт меню}"
    local allowed_proc_regex="${2:-}"
    shift 2 || true
    local specs=("$@")
    local conflict_lines=()

    for spec in "${specs[@]}"; do
        [ -z "$spec" ] && continue
        local p="${spec%%/*}"
        local proto="${spec#*/}"
        [ "$proto" = "$p" ] && proto="both"
        p="${p//[^0-9]/}"
        [ -z "$p" ] && continue

        local ss_out=""
        if [ "$proto" = "tcp" ]; then
            ss_out=$(ss -H -ltnp "sport = :$p" 2>/dev/null || true)
        elif [ "$proto" = "udp" ]; then
            ss_out=$(ss -H -lunp "sport = :$p" 2>/dev/null || true)
        else
            ss_out=$(ss -H -ltunp "sport = :$p" 2>/dev/null || true)
        fi

        [ -z "$ss_out" ] && continue

        while IFS= read -r line; do
            [ -z "$line" ] && continue
            local proc_name="" pid_num=""
            proc_name=$(printf '%s\n' "$line" | grep -oP 'users:\(\("\K[^"]+' | head -n 1 || echo "")
            pid_num=$(printf '%s\n' "$line" | grep -oP 'pid=\K[0-9]+' | head -n 1 || echo "")
            [ -z "$proc_name" ] && proc_name="неизвестный процесс"
            [ -z "$pid_num" ] && pid_num="-"

            if [ -n "$allowed_proc_regex" ] && [[ "$proc_name" =~ ^(${allowed_proc_regex})$ ]]; then
                continue
            fi

            local l_proto="$proto"
            if [ "$l_proto" = "both" ]; then
                l_proto=$(printf '%s\n' "$line" | awk '{print $1}')
            fi

            local svc_hint=""
            if [ -n "$pid_num" ] && [ "$pid_num" != "-" ] && command -v systemctl >/dev/null 2>&1; then
                svc_hint=$(systemctl status "$pid_num" 2>/dev/null | awk 'NR==1 && /●|•/ {print $2; exit}' || true)
            fi
            if [ -z "$svc_hint" ]; then
                case "$proc_name" in
                    xray) svc_hint="bobarev-xray.service" ;;
                    hysteria) svc_hint="hysteria-server.service / hysteria-client.service" ;;
                    usque) svc_hint="usque.service" ;;
                    derper) svc_hint="derper.service" ;;
                    caddy) svc_hint="caddy.service" ;;
                    nginx) svc_hint="nginx.service" ;;
                    apache2) svc_hint="apache2.service" ;;
                esac
            fi

            conflict_lines+=("  • Порт ${p}/${l_proto} занят процессом '${proc_name}' (PID: ${pid_num}${svc_hint:+, служба: ${svc_hint}})")
        done <<< "$ss_out"
    done

    if [ "${#conflict_lines[@]}" -gt 0 ]; then
        echo -e "\n${C_RED} ======================================================================${C_RESET}"
        echo -e "${C_RED} ВНИМАНИЕ: Обнаружены занятые порты! Автоматическая остановка отключена.${C_RESET}"
        echo -e "${C_RED} ======================================================================${C_RESET}"
        local cl
        for cl in "${conflict_lines[@]}"; do
            echo -e "${C_YELLOW}${cl}${C_RESET}"
        done
        echo ""
        echo -e "${C_CYAN} Что необходимо сделать:${C_RESET}"
        echo -e "   1) Освободите занятый порт — остановите или удалите указанный сервис"
        echo -e "      (или выберите другой свободный порт, например 8443 вместо 443)."
        echo -e "   2) После освобождения порта, пожалуйста, запустите ${C_BOLD}«${menu_item_title}»${C_RESET} заново!"
        echo ""
        if command -v whiptail >/dev/null 2>&1 && [ -t 0 ]; then
            local msg_body="Обнаружены занятые порты (скрипт не останавливает работающие сервисы автоматически):\n\n"
            for cl in "${conflict_lines[@]}"; do
                msg_body+="${cl}\n"
            done
            msg_body+="\nПожалуйста, удалите или остановите конфликтующий сервис (либо выберите другой порт) и запустите «${menu_item_title}» заново!"
            whiptail --title "⚠️ Порт занят другим сервисом" --msgbox "$msg_body" 18 "$WT_WIDTH" 3>&1 1>&2 2>&3 || true
        fi
        return 1
    fi
    return 0
}

run_tailscale_set_checked() {
    local err_out
    if ! err_out=$(tailscale set "$@" 2>&1); then
        echo -e "${C_YELLOW} ⚠ tailscale set $* -> ${err_out}${C_RESET}" >&2
        return 1
    fi
    return 0
}

render_xhttp_extra_json() {
    local indent="${1:-            }"
    printf '%s"extra": {
' "$indent"
    printf '%s  "xPaddingBytes": "%s",
' "$indent" "${XRAY_XHTTP_PAD:-100-1000}"
    printf '%s  "noGRPCHeader": true,
' "$indent"
    printf '%s  "scMaxEachPostBytes": 1000000,
' "$indent"
    printf '%s  "scMinPostsIntervalMs": "%s",
' "$indent" "${XRAY_XHTTP_INT:-10-50}"
    printf '%s  "xmux": {
' "$indent"
    printf '%s    "maxConcurrency": "%s",
' "$indent" "${XRAY_XMUX_CONC:-16-32}"
    printf '%s    "maxConnections": 0,
' "$indent"
    printf '%s    "cMaxReuseTimes": 0,
' "$indent"
    printf '%s    "hMaxRequestTimes": "%s",
' "$indent" "${XRAY_XMUX_REQS:-600-900}"
    printf '%s    "hMaxReusableSecs": "%s",
' "$indent" "${XRAY_XMUX_SECS:-1800-3000}"
    printf '%s    "hKeepAlivePeriod": 0
' "$indent"
    printf '%s  }
' "$indent"
    printf '%s}' "$indent"
}

init_random_behavioral_profile() {
    local vals
    vals=$(python3 - << 'PY_BEHAV'
import random
pmin, pmax = random.randint(64, 220), random.randint(750, 1450)
imin, imax = random.randint(8, 28), random.randint(45, 110)
cmin, cmax = random.randint(8, 20), random.randint(24, 40)
rmin, rmax = random.randint(400, 700), random.randint(800, 1200)
smin, smax = random.randint(1200, 2100), random.randint(2400, 3600)
flen_a, flen_b = random.randint(25, 50), random.randint(55, 95)
fint_a, fint_b = random.randint(15, 35), random.randint(40, 75)
print(f"{pmin}-{pmax}|{imin}-{imax}|{cmin}-{cmax}|{rmin}-{rmax}|{smin}-{smax}|{flen_a}-{flen_b}|{fint_a}-{fint_b}")
PY_BEHAV
)
    IFS='|' read -r GEN_X_PAD GEN_X_INT GEN_X_CONC GEN_X_REQS GEN_X_SECS GEN_F_LEN GEN_F_INT <<< "$vals"
    XRAY_XHTTP_PAD="${GEN_X_PAD:-100-1000}"
    XRAY_XHTTP_INT="${GEN_X_INT:-10-50}"
    XRAY_XMUX_CONC="${GEN_X_CONC:-16-32}"
    XRAY_XMUX_REQS="${GEN_X_REQS:-600-900}"
    XRAY_XMUX_SECS="${GEN_X_SECS:-1800-3000}"
    XRAY_FRAG_LEN="${GEN_F_LEN:-40-60}"
    XRAY_FRAG_INT="${GEN_F_INT:-30-50}"
}

generate_vless_base62_id() {
    python3 -c 'import secrets; a="0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"; print("".join(secrets.choice(a) for _ in range(22)))' 2>/dev/null || openssl rand -hex 11
}

generate_vless_pqc_keys() {
    local xbin="${XRAY_BIN:-/usr/local/bin/xray}"
    "$xbin" vlessenc 2>/dev/null | python3 -c "
import sys, re
txt = sys.stdin.read()
algo = 'ML-KEM-768'
m = re.search(r'Authentication:\s*ML-KEM-768.*?(?=Authentication:|\Z)', txt, re.S)
if not m:
    algo = 'X25519'
    m = re.search(r'Authentication:\s*X25519.*?(?=Authentication:|\Z)', txt, re.S)
blk = m.group(0) if m else txt
dec = re.search(r'\"decryption\":\s*\"([^\"]+)\"', blk)
enc = re.search(r'\"encryption\":\s*\"([^\"]+)\"', blk)
print(algo + '|' + (dec.group(1) if dec else '') + '|' + (enc.group(1) if enc else ''))
"
}

GLOBAL_VLESS_ENV="/etc/xray/bobarev-vless-global.env"

load_global_vless_credentials() {
    if [ -f "$GLOBAL_VLESS_ENV" ]; then
        # shellcheck disable=SC1090
        source "$GLOBAL_VLESS_ENV"
    fi
    if { [ -z "${XRAY_UUID:-}" ] || [ -z "${XRAY_PRIV:-}" ] || [ -z "${XRAY_PUB:-}" ]; } && [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    if [ -n "${XRAY_UUID:-}" ] && [ -n "${XRAY_PRIV:-}" ] && [ -n "${XRAY_PUB:-}" ] && [ -n "${XRAY_SHORT_ID:-}" ]; then
        XRAY_PORT="${XRAY_PORT:-443}"
        XRAY_SNI="${XRAY_SNI:-www.microsoft.com}"
        XRAY_REALITY_DEST="${XRAY_REALITY_DEST:-${XRAY_SNI}:443}"
        XRAY_XHTTP_PATH="${XRAY_XHTTP_PATH:-/xhttp-stream}"
        XRAY_UPSTREAM_DNS=""
        XRAY_VLESS_DEC="${XRAY_VLESS_DEC:-none}"
        XRAY_VLESS_ENC="${XRAY_VLESS_ENC:-none}"
        XRAY_XHTTP_PAD="${XRAY_XHTTP_PAD:-100-1000}"
        XRAY_XHTTP_INT="${XRAY_XHTTP_INT:-10-50}"
        XRAY_XMUX_CONC="${XRAY_XMUX_CONC:-16-32}"
        XRAY_XMUX_REQS="${XRAY_XMUX_REQS:-600-900}"
        XRAY_XMUX_SECS="${XRAY_XMUX_SECS:-1800-3000}"
        XRAY_FRAG_LEN="${XRAY_FRAG_LEN:-40-60}"
        XRAY_FRAG_INT="${XRAY_FRAG_INT:-30-50}"
        if [ -z "${XRAY_SEC_MODE:-}" ]; then
            if [ "$XRAY_REALITY_DEST" = "TLS_DIRECT" ]; then
                XRAY_SEC_MODE="tls"
            else
                XRAY_SEC_MODE="reality"
            fi
        fi
        GEN_X_PORT="$XRAY_PORT"
        GEN_X_UUID="$XRAY_UUID"
        GEN_X_PRIV="$XRAY_PRIV"
        GEN_X_PUB="$XRAY_PUB"
        GEN_X_SHORT_ID="$XRAY_SHORT_ID"
        GEN_X_SNI="$XRAY_SNI"
        GEN_X_DEST="$XRAY_REALITY_DEST"
        GEN_X_PATH="$XRAY_XHTTP_PATH"
        GEN_X_SEC_MODE="$XRAY_SEC_MODE"
        if [ ! -f "$GLOBAL_VLESS_ENV" ]; then
            save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH" "$XRAY_SEC_MODE"
        fi
        return 0
    fi
    return 1
}

save_global_vless_credentials() {
    local p_port="${1:-443}"
    local p_uuid="$2"
    local p_priv="$3"
    local p_pub="$4"
    local p_sid="$5"
    local p_sni="${6:-www.microsoft.com}"
    local p_dest="${7:-${p_sni}:443}"
    local p_path="${8:-/xhttp-stream}"
    local p_sec="${9:-${XRAY_SEC_MODE:-reality}}"
    [[ "$p_path" != /* ]] && p_path="/${p_path}"
    [ "$p_dest" = "TLS_DIRECT" ] && p_sec="tls"

    mkdir -p /etc/xray /etc/default
    cat << EOF > "$GLOBAL_VLESS_ENV"
XRAY_PORT="${p_port}"
XRAY_UUID="${p_uuid}"
XRAY_PRIV="${p_priv}"
XRAY_PUB="${p_pub}"
XRAY_SHORT_ID="${p_sid}"
XRAY_SNI="${p_sni}"
XRAY_REALITY_DEST="${p_dest}"
XRAY_XHTTP_PATH="${p_path}"
XRAY_SEC_MODE="${p_sec}"
XRAY_UPSTREAM_DNS=""
XRAY_VLESS_DEC="${XRAY_VLESS_DEC:-${GEN_X_VLESS_DEC:-none}}"
XRAY_VLESS_ENC="${XRAY_VLESS_ENC:-${GEN_X_VLESS_ENC:-none}}"
XRAY_XHTTP_PAD="${XRAY_XHTTP_PAD:-100-1000}"
XRAY_XHTTP_INT="${XRAY_XHTTP_INT:-10-50}"
XRAY_XMUX_CONC="${XRAY_XMUX_CONC:-16-32}"
XRAY_XMUX_REQS="${XRAY_XMUX_REQS:-600-900}"
XRAY_XMUX_SECS="${XRAY_XMUX_SECS:-1800-3000}"
XRAY_FRAG_LEN="${XRAY_FRAG_LEN:-40-60}"
XRAY_FRAG_INT="${XRAY_FRAG_INT:-30-50}"
EOF
    chmod 600 "$GLOBAL_VLESS_ENV"

    XRAY_PORT="$p_port"
    XRAY_UUID="$p_uuid"
    XRAY_PRIV="$p_priv"
    XRAY_PUB="$p_pub"
    XRAY_SHORT_ID="$p_sid"
    XRAY_SNI="$p_sni"
    XRAY_REALITY_DEST="$p_dest"
    XRAY_XHTTP_PATH="$p_path"
    XRAY_SEC_MODE="$p_sec"
    GEN_X_PORT="$p_port"
    GEN_X_UUID="$p_uuid"
    GEN_X_PRIV="$p_priv"
    GEN_X_PUB="$p_pub"
    GEN_X_SHORT_ID="$p_sid"
    GEN_X_SNI="$p_sni"
    GEN_X_DEST="$p_dest"
    GEN_X_PATH="$p_path"
    GEN_X_SEC_MODE="$p_sec"

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^XRAY_PORT=/d;/^XRAY_UUID=/d;/^XRAY_PRIV=/d;/^XRAY_PUB=/d;/^XRAY_SHORT_ID=/d;/^XRAY_SNI=/d;/^XRAY_REALITY_DEST=/d;/^XRAY_XHTTP_PATH=/d;/^XRAY_SEC_MODE=/d;/^XRAY_VLESS_DEC=/d;/^XRAY_VLESS_ENC=/d;/^MULLVAD_VLESS_PORT=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        {
            printf 'XRAY_PORT="%s"\n' "$p_port"
            printf 'XRAY_UUID="%s"\n' "$p_uuid"
            printf 'XRAY_PRIV="%s"\n' "$p_priv"
            printf 'XRAY_PUB="%s"\n' "$p_pub"
            printf 'XRAY_SHORT_ID="%s"\n' "$p_sid"
            printf 'XRAY_SNI="%s"\n' "$p_sni"
            printf 'XRAY_REALITY_DEST="%s"\n' "$p_dest"
            printf 'XRAY_XHTTP_PATH="%s"\n' "$p_path"
            printf 'XRAY_SEC_MODE="%s"\n' "$p_sec"
            printf 'XRAY_VLESS_DEC="%s"\n' "${XRAY_VLESS_DEC:-${GEN_X_VLESS_DEC:-none}}"
            printf 'XRAY_VLESS_ENC="%s"\n' "${XRAY_VLESS_ENC:-${GEN_X_VLESS_ENC:-none}}"
        } >> /etc/default/bobarev-cascade
        chmod 600 /etc/default/bobarev-cascade
    fi
}

ensure_or_init_global_vless_inbound_interactive() {
    local menu_label="${1:-Настройка VLESS-XHTTP}"
    local extra_ports=("${@:2}")
    ensure_xray_installed || return 1
    audit_and_clean_stale_tunnel_processes "$menu_label" "/etc/xray/config\\.json|/usr/local/bin/usque" || return 0

    if load_global_vless_credentials; then
        echo -e "${C_GREEN} ✔ Используется глобальная учетная запись VLESS-XHTTP этого сервера:${C_RESET}"
        echo -e "   Порт: ${C_BOLD}${XRAY_PORT}/tcp${C_RESET} | SNI: ${C_BOLD}${XRAY_SNI}${C_RESET} | Path: ${C_BOLD}${XRAY_XHTTP_PATH}${C_RESET}"
        if [ "${XRAY_VLESS_ENC:-none}" = "none" ] || [ -z "${XRAY_VLESS_ENC:-}" ]; then
            echo -e "${C_YELLOW} ⚠ В этой учётке не включено постквантовое шифрование PQC (ML-KEM-768) — сейчас encryption=none.${C_RESET}"
            if prompt_yn "Включить глобальный PQC ML-KEM-768 прямо сейчас (потребует обновить ссылки в клиентах)?" "true"; then
                local pqc_res pqc_algo new_dec="" new_enc=""
                pqc_res=$(generate_vless_pqc_keys)
                IFS='|' read -r pqc_algo new_dec new_enc <<< "$pqc_res"
                if [ -n "$new_dec" ] && [ -n "$new_enc" ]; then
                    XRAY_VLESS_DEC="$new_dec"
                    XRAY_VLESS_ENC="$new_enc"
                    GEN_X_VLESS_DEC="$new_dec"
                    GEN_X_VLESS_ENC="$new_enc"
                    if [ "${#XRAY_UUID}" -gt 24 ]; then
                        XRAY_UUID=$(generate_vless_base62_id)
                        GEN_X_UUID="$XRAY_UUID"
                    fi
                    save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH" "${XRAY_SEC_MODE:-reality}"
                    echo -e "${C_GREEN} ✔ PQC VLESS Encryption (${pqc_algo}) активирован глобально!${C_RESET}"
                else
                    echo -e "${C_YELLOW} ⚠ Бинарник xray не вернул ML-KEM-768 — обновите ядро Xray в меню 2 -> 6.${C_RESET}"
                fi
            fi
        else
            echo -e "   PQC-шифрование: ${C_GREEN}ML-KEM-768 (активно)${C_RESET} | Клиентские ссылки менять не нужно!"
        fi
        if [ "${#extra_ports[@]}" -gt 0 ]; then
            if ! scan_and_warn_occupied_ports_interactive "$menu_label" "xray|usque|hysteria" "${extra_ports[@]}"; then
                return 1
            fi
        fi
        return 0
    fi

    local x_port="443"
    prompt_default "Введите TCP-порт для глобальной учетной записи VLESS-XHTTP (рекомендуется 443 или 8443):" "$x_port" x_port
    if [ "$MODULE_CANCELED" = true ] || [ -z "$x_port" ]; then return 1; fi
    x_port="${x_port//[^0-9]/}"
    [ -z "$x_port" ] && x_port="443"

    local scan_list=("${x_port}/tcp" "${extra_ports[@]}")
    if ! scan_and_warn_occupied_ports_interactive "$menu_label" "xray|usque|hysteria" "${scan_list[@]}"; then
        return 1
    fi

    local x_sni="www.microsoft.com" x_dest="" x_sec="reality"
    select_reality_sni_and_dest_interactive "$x_sni" || return 1
    x_sni="$SELECT_SNI_RESULT"
    x_dest="$SELECT_DEST_RESULT"
    x_sec="${SELECT_SEC_MODE_RESULT:-reality}"

    generate_xray_reality_credentials || return 1
    save_global_vless_credentials "$x_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_PUB" "$GEN_X_SHORT_ID" "$x_sni" "$x_dest" "$GEN_X_PATH" "$x_sec"
    echo -e "${C_GREEN} ✔ Создана глобальная учетная запись VLESS-XHTTP (порт ${XRAY_PORT}/tcp, режим: ${XRAY_SEC_MODE^^}, SNI: ${XRAY_SNI}) для всех режимов сервера!${C_RESET}"
    return 0
}

generate_xray_reality_credentials() {
    ensure_xray_installed || return 1
    local keys=""
    keys=$(/usr/local/bin/xray x25519 2>/dev/null || true)
    GEN_X_PRIV=$(echo "$keys" | awk -F':' 'tolower($1) ~ /private/ {print $2; exit}' | tr -d '[:space:]')
    GEN_X_PUB=$(echo "$keys" | awk -F':' 'tolower($1) ~ /public|password/ {print $2; exit}' | tr -d '[:space:]')
    GEN_X_UUID=$(generate_vless_base62_id)
    GEN_X_SHORT_ID=$(openssl rand -hex 8)
    GEN_X_PATH="/xhttp-$(openssl rand -hex 3 2>/dev/null || echo 'a8f3c1')"
    if [ -z "$GEN_X_PRIV" ] || [ -z "$GEN_X_PUB" ]; then
        echo -e "${C_RED} Ошибка генерации ключей x25519 через бинарник xray!${C_RESET}"
        return 1
    fi
    local pqc_res pqc_algo
    pqc_res=$(generate_vless_pqc_keys)
    IFS='|' read -r pqc_algo GEN_X_VLESS_DEC GEN_X_VLESS_ENC <<< "$pqc_res"
    if [ -z "${GEN_X_VLESS_DEC:-}" ] || [ -z "${GEN_X_VLESS_ENC:-}" ]; then
        GEN_X_VLESS_DEC="none"
        GEN_X_VLESS_ENC="none"
    else
        XRAY_VLESS_DEC="$GEN_X_VLESS_DEC"
        XRAY_VLESS_ENC="$GEN_X_VLESS_ENC"
        echo -e "${C_GREEN} ✔ PQC VLESS Encryption (${pqc_algo}) включён по умолчанию.${C_RESET}"
    fi
    init_random_behavioral_profile
    echo -e "${C_GREEN} ✔ Случайный профиль таймингов/паддинга: pad=${XRAY_XHTTP_PAD}, int=${XRAY_XHTTP_INT}ms, frag=${XRAY_FRAG_LEN}/${XRAY_FRAG_INT}ms${C_RESET}"
    return 0
}

apply_global_vless_to_active_xray() {
    load_global_vless_credentials || return 1
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    if [ "${CASCADE_ROLE:-}" = "ru_xray_entry" ] && [ -n "${S2_XRAY_IP:-}" ]; then
        render_xray_cascade_s1_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "$S2_XRAY_IP" "$S2_XRAY_PORT" "$S2_XRAY_UUID" "$S2_XRAY_PUB" "$S2_XRAY_SHORT_ID" "$S2_XRAY_SNI" "$XRAY_XHTTP_PATH" "${S2_XRAY_PATH:-/xhttp-stream}" "$XRAY_REALITY_DEST" "${S2_XRAY_IPV6:-}" "${CASCADE_TRANSPORT_MODE:-dualstack}"
    elif [ "${CASCADE_ROLE:-}" = "ru_hysteria_entry" ]; then
        render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "hysteria_local" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
    elif [ "${CASCADE_ROLE:-}" = "ru_ygg_entry" ] && [ -n "${S2_YGG_IPV6:-}" ] && [ -n "${S2_YGG_ENC_KEY:-}" ]; then
        render_xray_ygg_entry_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST" "$S2_YGG_IPV6" "${S2_YGG_XRAY_PORT:-10444}" "$S2_YGG_ENC_KEY" "${YGG_DIRECT_200:-true}" "/bbrv-stream" "${S2_YGG_UUID:-$XRAY_UUID}"
    elif [ "${CASCADE_ROLE:-}" = "ru_entry" ] || [ "${CASCADE_ROLE:-}" = "foreign_warp_exit" ]; then
    if command -v tailscale >/dev/null 2>&1; then
        for _ts_w in $(seq 1 30); do
            if ip link show tailscale0 >/dev/null 2>&1 && tailscale status --json 2>/dev/null | grep -q '"BackendState"[[:space:]]*:[[:space:]]*"Running"'; then
                break
            fi
            sleep 2
        done
    fi
fi

if [ "${CASCADE_ROLE:-}" = "ru_entry" ]; then
        render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "tailscale_exit" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
    elif [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_nginx_mtls" ]; then
        render_xray_cloudflare_nginx_mtls_config "${CF_XRAY_LOCAL_PORT:-10000}" "$XRAY_UUID" "${CF_XHTTP_PATH:-${XRAY_XHTTP_PATH:-/api/v1/stream}}" "${VLESS_OUT_MODE:-direct}" "${CF_TRANSPORT:-xhttp}"
    elif [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_vless" ]; then
        local cf_dom="${CF_CDN_DOMAIN:-${XRAY_SNI:-}}"
        local cf_fmode="${CF_FRONT_MODE:-hybrid}"
        local cf_port="${CF_LISTEN_PORT:-443}"
        local cf_dport="${CF_DIRECT_REALITY_PORT:-8443}"
        local cf_trans="${CF_TRANSPORT:-ws}"
        local out_m="${FOREIGN_EXIT_MODE:-${VLESS_OUT_MODE:-direct}}"
        [ "$out_m" = "mullvad_ts" ] && out_m="tailscale_exit"
        if [ -n "$cf_dom" ]; then
            ensure_cloudflare_tls_cert "$cf_dom" "false" || true
        fi
        render_xray_cloudflare_cdn_config "$cf_dport" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$cf_dom" "$out_m" "$XRAY_XHTTP_PATH" "$cf_fmode" "$cf_port" "${CF_ACTIVE_SSL_CERT:-}" "${CF_ACTIVE_SSL_KEY:-}" "$cf_trans"
    else
        local out_m="${FOREIGN_EXIT_MODE:-${VLESS_OUT_MODE:-direct}}"
        [ "$out_m" = "mullvad_ts" ] && out_m="tailscale_exit"
        render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "$out_m" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
    fi
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    ensure_xray_200_direct_if_ygg || true
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service
    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${XRAY_PORT}/tcp" comment 'VLESS XHTTP REALITY'
    fi
}

rotate_vless_credentials_interactive() {
    local mode="${1:-full}"
    if ! load_global_vless_credentials; then
        echo -e "${C_YELLOW} Глобальный профиль VLESS-XHTTP еще не создан. Запускаю первичную инициализацию...${C_RESET}"
        ensure_or_init_global_vless_inbound_interactive "Создание глобального профиля VLESS-XHTTP" || return 0
        apply_global_vless_to_active_xray || true
        print_vless_shadowrocket_links
        return 0
    fi

    local cur_sni="${XRAY_SNI:-www.microsoft.com}"
    local cur_port="${XRAY_PORT:-443}"
    local cur_path="${XRAY_XHTTP_PATH:-/xhttp-stream}"
    local new_port="$cur_port" new_sni="$cur_sni" new_dest="${XRAY_REALITY_DEST:-${cur_sni}:443}" new_path="$cur_path"

    if [ "$mode" = "params_only" ] || [ "$mode" = "full" ]; then
        prompt_default "1/3. TCP-порт глобальной учетной записи VLESS-XHTTP:" "$cur_port" new_port
        [ "$MODULE_CANCELED" = true ] && return 0
        new_port="${new_port//[^0-9]/}"
        [ -z "$new_port" ] && new_port="$cur_port"
        if [ "$new_port" != "$cur_port" ]; then
            scan_and_warn_occupied_ports_interactive "Смена порта VLESS-XHTTP" "xray" "${new_port}/tcp" || return 0
        fi

        select_reality_sni_and_dest_interactive "$cur_sni" || return 0
        new_sni="$SELECT_SNI_RESULT"
        new_dest="$SELECT_DEST_RESULT"
        XRAY_SEC_MODE="${SELECT_SEC_MODE_RESULT:-${XRAY_SEC_MODE:-reality}}"

        prompt_default "3/3. Путь XHTTP (начинается с /):" "$cur_path" new_path
        [ "$MODULE_CANCELED" = true ] && return 0
        [ -z "$new_path" ] && new_path="$cur_path"
        [[ "$new_path" != /* ]] && new_path="/${new_path}"
    fi

    local regen_keys=false
    if [ "$mode" = "keys_only" ]; then
        if prompt_yn "Перевыпустить глобальные ключи (UUID, x25519, ShortId) с сохранением порта ${new_port}/tcp и SNI ${new_sni}?" "true"; then
            regen_keys=true
        else
            return 0
        fi
    else
        if prompt_yn "Перегенерировать также UUID и ключи x25519?\n\n• Да — полный перевыпуск новых ключей и ссылок\n• Нет — сохранить текущие UUID и ключи x25519 (обновить только порт/SNI/Path)" "false"; then
            regen_keys=true
        fi
    fi

    if [ "$regen_keys" = true ]; then
        generate_xray_reality_credentials || return 1
        save_global_vless_credentials "$new_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_PUB" "$GEN_X_SHORT_ID" "$new_sni" "$new_dest" "$new_path" "${XRAY_SEC_MODE:-reality}"
    else
        save_global_vless_credentials "$new_port" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$new_sni" "$new_dest" "$new_path" "${XRAY_SEC_MODE:-reality}"
    fi

    apply_global_vless_to_active_xray || true
    echo -e "${C_GREEN} ✔ Глобальная учетная запись VLESS-XHTTP (порт ${XRAY_PORT}/tcp, Path: ${XRAY_XHTTP_PATH}, SNI: ${XRAY_SNI}) обновлена для всех режимов сервера!${C_RESET}"
    print_vless_shadowrocket_links
}

manage_vless_users_menu() {
    while true; do
        MODULE_CANCELED=false
        local g_status="Не создана (будет создана при первом запуске любого режима)"
        if load_global_vless_credentials; then
            g_status="Активна (Порт: ${XRAY_PORT}/tcp | SNI: ${XRAY_SNI} | Path: ${XRAY_XHTTP_PATH})"
        fi
        local u_choice=""
        if ! smart_menu "Глобальная учетная запись VLESS-XHTTP (Единая для всего сервера)" "
Статус глобального профиля: ${g_status}

Эта учетная запись и ее ссылки едины для всех режимов и каскадов (2-1 .. 2-6) на этом сервере. Любое изменение здесь применяется глобально:" 18 "$WT_WIDTH" 4 "u_choice" \
            "1" " Показать глобальные ссылки VLESS-XHTTP для Shadowrocket" \
            "2" " Изменить порт, SNI или Path (с сохранением или сменой ключей)" \
            "3" " Перевыпустить ключи (UUID / x25519 / ShortId) глобально" \
            "0" " Назад" || [ "$u_choice" = "0" ]; then
            break
        fi
        clear
        case "$u_choice" in
            1)
                print_vless_shadowrocket_links
                pause_enter
                ;;
            2)
                rotate_vless_credentials_interactive "params_only"
                pause_enter
                ;;
            3)
                rotate_vless_credentials_interactive "keys_only"
                pause_enter
                ;;
        esac
    done
}

tune_fq_qdisc_interfaces() {
    local wan_if=$(get_wan_if)
    if [ -n "$wan_if" ] && ip link show "$wan_if" >/dev/null 2>&1; then
        if command -v tc &>/dev/null; then
            tc qdisc replace dev "$wan_if" root fq limit 30000 flow_limit 10000 2>/dev/null || true
        fi
        if command -v ethtool &>/dev/null; then
            ethtool -K "$wan_if" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
        fi
    fi
    for vdev in tailscale0 wg0; do
        if ip link show "$vdev" >/dev/null 2>&1; then
            if command -v tc &>/dev/null; then
                tc qdisc replace dev "$vdev" root fq_codel 2>/dev/null || true
            fi
            if [ "$vdev" = "tailscale0" ] && command -v ethtool &>/dev/null; then
                ethtool -K tailscale0 tso off gso off gro off 2>/dev/null || true
            fi
        fi
    done
    if pgrep -x tailscaled >/dev/null 2>&1; then
        renice -n -10 -p $(pgrep -x tailscaled) >/dev/null 2>&1 || true
    fi
}

apply_system_nofile_limits() {
    mkdir -p /etc/security/limits.d /etc/systemd/system.conf.d /etc/systemd/user.conf.d
    cat << 'LIM_EOF' > /etc/security/limits.d/99-bobarev-nofile.conf
* soft nofile 512000
* hard nofile 512000
root soft nofile 512000
root hard nofile 512000
LIM_EOF
    if [ -f /etc/security/limits.conf ] && ! grep -q "512000" /etc/security/limits.conf 2>/dev/null; then
        sed -i '/# Bobarev Shell File Descriptors/,+4d' /etc/security/limits.conf 2>/dev/null || true
        cat << 'LIM_MAIN_EOF' >> /etc/security/limits.conf
# Bobarev Shell File Descriptors
* soft nofile 512000
* hard nofile 512000
root soft nofile 512000
root hard nofile 512000
LIM_MAIN_EOF
    fi
    cat << 'SYS_LIM_EOF' > /etc/systemd/system.conf.d/99-bobarev-nofile.conf
[Manager]
DefaultLimitNOFILE=512000
SYS_LIM_EOF
    cat << 'USR_LIM_EOF' > /etc/systemd/user.conf.d/99-bobarev-nofile.conf
[Manager]
DefaultLimitNOFILE=512000
USR_LIM_EOF
    ulimit -n 512000 2>/dev/null || true
}

apply_naive_tcp_tuning_profile() {
    local profile="${1:-balanced}"
    silent_run modprobe nf_conntrack
    apply_system_nofile_limits
    mkdir -p /etc/sysctl.d
    rm -f /etc/sysctl.d/99-zzz-bobarev-naive-tuning.conf 2>/dev/null || true

    if [ "$profile" = "aggressive" ]; then
        cat << 'TUNE_EOF' > /etc/sysctl.d/99-zzzz-bobarev-naive-tuning.conf
# Bobarev Shell v3.20.22: Aggressive Anti-HoL Blocking & Low-Latency XHTTP
# Profile
fs.file-max = 2097152
net.ipv4.tcp_notsent_lowat = 8192
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_reordering = 60
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_adv_win_scale = 2
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 8388608
net.core.wmem_default = 8388608
net.core.optmem_max = 2097152
net.core.netdev_max_backlog = 30000
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_mem = 131072 262144 524288
net.ipv4.udp_mem = 131072 262144 524288
net.ipv4.udp_rmem_min = 131072
net.ipv4.udp_wmem_min = 131072
net.ipv4.tcp_rmem = 4096 1048576 16777216
net.ipv4.tcp_wmem = 4096 1048576 16777216
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 2000000
net.ipv4.tcp_max_orphans = 131072
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.netfilter.nf_conntrack_max = 262144
net.netfilter.nf_conntrack_tcp_timeout_established = 14400
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
TUNE_EOF
    else
        cat << 'TUNE_EOF' > /etc/sysctl.d/99-zzzz-bobarev-naive-tuning.conf
# Bobarev Shell v3.20.22: Zero-Bufferbloat High-Throughput Balanced XHTTP
# & Tailscale/Mullvad Profile
fs.file-max = 2097152
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_thin_linear_timeouts = 0
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_reordering = 60
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_adv_win_scale = 2
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 8388608
net.core.wmem_default = 8388608
net.core.optmem_max = 2097152
net.core.netdev_max_backlog = 30000
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_mem = 131072 262144 524288
net.ipv4.udp_mem = 131072 262144 524288
net.ipv4.udp_rmem_min = 131072
net.ipv4.udp_wmem_min = 131072
net.ipv4.tcp_rmem = 4096 1048576 16777216
net.ipv4.tcp_wmem = 4096 1048576 16777216
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 2000000
net.ipv4.tcp_max_orphans = 131072
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.netfilter.nf_conntrack_max = 262144
net.netfilter.nf_conntrack_tcp_timeout_established = 14400
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
TUNE_EOF
    fi

    sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-zzzz-bobarev-naive-tuning.conf >/dev/null 2>&1 || true
    tune_fq_qdisc_interfaces
    ip tcp_metrics flush all >/dev/null 2>&1 || true

    if systemctl is-active --quiet caddy.service 2>/dev/null; then
        systemctl restart caddy.service 2>/dev/null || true
    fi

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^TCP_TUNE_PROFILE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        echo "TCP_TUNE_PROFILE=\"$profile\"" >> /etc/default/bobarev-cascade
    fi
}

is_private_or_cgnat_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.|127\.) ]]
}

get_wan_public_ipv4() {
    local wan_dev ip4 ext_ip=""
    wan_dev=$(get_wan_if)
    ip4=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    if [ -z "$ip4" ] || is_private_or_cgnat_ipv4 "$ip4"; then
        ext_ip=$(curl -4 -fsS --max-time 4 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        [ -z "$ext_ip" ] && ext_ip=$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
        [ -z "$ext_ip" ] && ext_ip=$(curl -4 -fsS --max-time 4 https://ip.gs 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ext_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && ! is_private_or_cgnat_ipv4 "$ext_ip"; then
            ip4="$ext_ip"
        fi
    fi
    printf '%s' "$ip4"
}

get_wan_global_ipv6() {
    local wan_dev
    wan_dev=$(get_wan_if)
    # Исключаем link-local (fe80::) и внутренние ULA Tailscale/WireGuard
    # (fc00::/7, fd00::/8)
    ip -6 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null         | awk '{print $4}' | cut -d/ -f1         | grep -viE '^(fe80:|fc|fd)' | head -n 1 || true
}

print_vless_shadowrocket_links() {
    load_global_vless_credentials || true
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    load_global_vless_credentials || true
    if [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_vless" ] && [ -n "${CF_CDN_DOMAIN:-}" ] && [ "${1:-}" != "skip_cf_redirect" ]; then
        print_cloudflare_cdn_vless_links
        return 0
    fi
    if [ -z "${XRAY_UUID:-}" ] && [ -z "${HYSTERIA_PASS:-}" ]; then
        echo -e "${C_YELLOW} Глобальный профиль VLESS-XHTTP / Hysteria 2 еще не создан на этом сервере.${C_RESET}"
        return 0
    fi

    local pub_ip4 pub_ip6
    pub_ip4="${SERVER_PUB_IP:-}"
    if [ -z "$pub_ip4" ] || is_private_or_cgnat_ipv4 "$pub_ip4"; then
        pub_ip4=$(get_wan_public_ipv4)
    fi
    pub_ip6="${SERVER_PUB_IPV6:-$(get_wan_global_ipv6)}"

    local x_port="${XRAY_PORT:-443}"
    local x_uuid="${XRAY_UUID:-}"
    local x_pub="${XRAY_PUB:-}"
    local x_sid="${XRAY_SHORT_ID:-}"
    local x_sni="${XRAY_SNI:-www.microsoft.com}"
    local x_sec="${XRAY_SEC_MODE:-reality}"
    [ "${XRAY_REALITY_DEST:-}" = "TLS_DIRECT" ] && x_sec="tls"
    local x_path="${XRAY_XHTTP_PATH:-/xhttp-stream}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    local encoded_path="%2F${x_path#/}"
    local hname
    hname=$(hostname -s 2>/dev/null || echo "VPS")

    local connect_addr="${pub_ip4:-$pub_ip6}"
    if [ "$x_sec" = "tls" ] && [ -n "$x_sni" ] && [ "$x_sni" != "www.microsoft.com" ]; then
        connect_addr="$x_sni"
    fi

    echo -e "\n${C_CYAN} === ССЫЛКИ И РУЧНЫЕ ПАРАМЕТРЫ VLESS-XHTTP (SHADOWROCKET / STREISAND / V2BOX / HAPP) ===${C_RESET}"
    echo -e " Сервер (WAN):         IPv4: ${C_GREEN}${pub_ip4:-нет}${C_RESET} | IPv6: ${C_CYAN}${pub_ip6:-не назначен}${C_RESET}${x_sec:+ | Режим: ${C_BOLD}${x_sec^^}${C_RESET}}"

    if [ -n "$x_uuid" ] && { [ -n "$x_pub" ] || [ "$x_sec" = "tls" ]; }; then
        local flen="${XRAY_FRAG_LEN:-40-60}" fint="${XRAY_FRAG_INT:-30-50}"
        local frag_params="fragment=${flen},${fint},tlshello&fragmentPackets=tlshello&fragmentLength=${flen}&fragmentInterval=${fint}"
        local fm_json fm_encoded
        fm_json="{\"tcp\":[{\"type\":\"fragment\",\"settings\":{\"packets\":\"tlshello\",\"length\":\"${flen}\",\"delay\":\"${fint}\"}}]}"
        fm_encoded=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$fm_json")
        local enc_q
        enc_q=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe='._-~'))" "${XRAY_VLESS_ENC:-none}")
        local xhttp_auto_v4="" xhttp_fast_v4="" xhttp_packet_v4="" xhttp_auto_v6=""
        if [ "$x_sec" = "tls" ]; then
            xhttp_auto_v4="vless://${x_uuid}@${connect_addr}:${x_port}?encryption=${enc_q}&security=tls&sni=${x_sni}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_path}&mode=stream-one#${hname}-XHTTP-TLS"
            if [ -n "$pub_ip4" ]; then
                xhttp_fast_v4="vless://${x_uuid}@${pub_ip4}:${x_port}?encryption=${enc_q}&security=tls&sni=${x_sni}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_path}&mode=stream-one#${hname}-XHTTP-TLS-DirectIP"
            fi
            xhttp_packet_v4="vless://${x_uuid}@${connect_addr}:${x_port}?encryption=${enc_q}&security=tls&sni=${x_sni}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_path}&mode=packet-up#${hname}-XHTTP-TLS-PacketUp"
        else
            if [ -n "$pub_ip4" ]; then
                xhttp_auto_v4="vless://${x_uuid}@${pub_ip4}:${x_port}?encryption=${enc_q}&security=reality&sni=${x_sni}&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=stream-one&${frag_params}&fm=${fm_encoded}#${hname}-XHTTP-StreamOne"
                xhttp_fast_v4="vless://${x_uuid}@${pub_ip4}:${x_port}?encryption=${enc_q}&security=reality&sni=${x_sni}&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=stream-one#${hname}-XHTTP-FastDirect"
                xhttp_packet_v4="vless://${x_uuid}@${pub_ip4}:${x_port}?encryption=${enc_q}&security=reality&sni=${x_sni}&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=packet-up&${frag_params}&fm=${fm_encoded}#${hname}-XHTTP-PacketUp"
            fi
            if [ -n "$pub_ip6" ]; then
                xhttp_auto_v6="vless://${x_uuid}@[${pub_ip6}]:${x_port}?encryption=${enc_q}&security=reality&sni=${x_sni}&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=stream-one&${frag_params}&fm=${fm_encoded}#${hname}-XHTTP-IPv6"
            fi
        fi

        if [ "$x_sec" = "tls" ]; then
            echo -e "\n ${C_BOLD}Параметры VLESS-XHTTP (Прямой TLS + Let's Encrypt на свой домен) для ручного ввода:${C_RESET}"
            echo -e "   • Тип (Type):         ${C_GREEN}VLESS${C_RESET}"
            echo -e "   • Адрес (Address):    ${C_GREEN}${connect_addr}${C_RESET}"
            echo -e "   • Порт (Port):        ${C_GREEN}${x_port}${C_RESET}"
            echo -e "   • UUID:               ${C_GREEN}${x_uuid}${C_RESET}"
            echo -e "   • Транспорт (Network): ${C_GREEN}xhttp (SplitHTTP)${C_RESET}"
            echo -e "   • Путь (Path):        ${C_GREEN}${x_path}${C_RESET}"
            echo -e "   • Режим (XHTTP Mode): ${C_GREEN}stream-one${C_RESET}"
            echo -e "   • TLS / REALITY:      ${C_GREEN}TLS (Let's Encrypt, БЕЗ Reality)${C_RESET}"
            echo -e "   • SNI (Peer):         ${C_GREEN}${x_sni}${C_RESET}"
            echo -e "   • ALPN:               ${C_GREEN}h2,http/1.1${C_RESET}"
            echo -e "   • Fingerprint (fp):   ${C_GREEN}firefox${C_RESET}"
        else
            echo -e "\n ${C_BOLD}Параметры VLESS-XHTTP (SplitHTTP + REALITY + TLS Fragment) для ручного ввода:${C_RESET}"
            echo -e "   • Тип (Type):         ${C_GREEN}VLESS${C_RESET}"
            echo -e "   • Адрес (Address):    ${C_GREEN}${pub_ip4:-$pub_ip6}${C_RESET}"
            echo -e "   • Порт (Port):        ${C_GREEN}${x_port}${C_RESET}"
            echo -e "   • UUID:               ${C_GREEN}${x_uuid}${C_RESET}"
            echo -e "   • Транспорт (Network): ${C_GREEN}xhttp (SplitHTTP)${C_RESET}"
            echo -e "   • Путь (Path):        ${C_GREEN}${x_path}${C_RESET}"
            echo -e "   • Режим (XHTTP Mode): ${C_GREEN}stream-one${C_RESET} (полнодуплексный поток; НЕ ставьте auto при включенном Fragment!)"
            echo -e "   • Flow (Поток):       ${C_GREEN}none / пусто (остальные поля XHTTP остаются серыми по умолчанию)${C_RESET}"
            echo -e "   • TLS / REALITY:      ${C_GREEN}Вкл (REALITY)${C_RESET}"
            echo -e "   • SNI (Peer):         ${C_GREEN}${x_sni}${C_RESET}"
            echo -e "   • Public Key (pbk):   ${C_GREEN}${x_pub}${C_RESET}"
            echo -e "   • ShortId (sid):      ${C_GREEN}${x_sid}${C_RESET}"
            echo -e "   • Fingerprint (fp):   ${C_GREEN}firefox${C_RESET} (по умолчанию; при необходимости можно chrome)"
            echo -e "   • Fragment (Клиент):  ${C_GREEN}Length: ${flen} | Interval: ${fint} | Packets: tlshello${C_RESET} (для российского входного VPS можно отключить — ссылка №2 FastDirect)"
        fi

        if [ -n "$xhttp_auto_v4" ]; then
            echo -e "\n ${C_GREEN}1) Основная ссылка VLESS-XHTTP (mode=stream-one + TLS Fragment, порт ${x_port}/tcp):${C_RESET}"
            echo -e " ${C_BOLD}${C_GREEN}${xhttp_auto_v4}${C_RESET}"
        fi
        if [ -n "$xhttp_fast_v4" ]; then
            echo -e "\n ${C_GREEN}2) Скоростная ссылка VLESS-XHTTP БЕЗ задержки Fragment (mode=stream-one — для входного VPS в РФ, макс. скорость Upload/Download):${C_RESET}"
            echo -e " ${C_BOLD}${C_GREEN}${xhttp_fast_v4}${C_RESET}"
        fi
        if [ -n "$xhttp_packet_v4" ]; then
            echo -e "\n ${C_YELLOW}3) Пробивная ссылка VLESS-XHTTP (mode=packet-up + fp=firefox — разделение HTTP POST для сложных мобильных сетей):${C_RESET}"
            echo -e " ${C_BOLD}${C_YELLOW}${xhttp_packet_v4}${C_RESET}"
        fi
        if [ -n "$xhttp_auto_v6" ]; then
            echo -e "\n ${C_CYAN}4) Резервная ссылка VLESS-XHTTP (IPv6, mode=stream-one, порт ${x_port}/tcp):${C_RESET}"
            echo -e " ${C_CYAN}${xhttp_auto_v6}${C_RESET}"
        fi

    fi

    if [ -n "${HYSTERIA_PASS:-}" ] && systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
        local h_port="${HYSTERIA_PORT:-443}"
        local h_sni="${HYSTERIA_SNI:-www.bing.com}"
        local h_pin="${HYSTERIA_CERT_PIN:-}"
        local h_hop="${HYSTERIA_HOP:-false}"
        local h_obfs="${HYSTERIA_OBFS:-}"
        local pin_param="insecure=1"
        [ -n "$h_pin" ] && pin_param="insecure=1&pinSHA256=${h_pin}"
        [ "$h_hop" = "true" ] && pin_param="${pin_param}&mport=20000-50000"
        [ -n "$h_obfs" ] && pin_param="${pin_param}&obfs=salamander&obfs-password=${h_obfs}"
        if [ -n "$pub_ip4" ]; then
            local hy2_uri="hysteria2://${HYSTERIA_PASS}@${pub_ip4}:${h_port}/?sni=${h_sni}&${pin_param}#${hname}-Hysteria2-UDP"
            local hy2_note="${h_port}/udp"
            [ "$h_hop" = "true" ] && hy2_note="${h_port}/udp + Hop 20000-50000"
            [ -n "$h_obfs" ] && hy2_note="${hy2_note} + Salamander"
            echo -e "\n ${C_CYAN}5) Скоростная ссылка Hysteria 2 (QUIC UDP, ${hy2_note}):${C_RESET}"
            echo -e " ${C_BOLD}${C_CYAN}${hy2_uri}${C_RESET}"
        fi
    fi

    echo -e "\n${C_CYAN} Памятка для подключения с iPhone / macOS (Shadowrocket / Streisand / V2Box / Happ):${C_RESET}"
    echo -e "   1) Для максимальной скорости всегда используйте режим XHTTP Mode = stream-one (НЕ выбирайте auto при включенном Fragment, иначе каждый POST-пакет замедляется паузами 30-50 мс)."
    echo -e "   2) Если этот VPS находится в РФ (Шлюз -> Tailscale / Mullvad), используйте ссылку №2 (${hname}-XHTTP-FastDirect без Fragment) для мгновенного отклика и максимального Upload."
    echo -e "   3) Для зарубежного VPS напрямую используйте ссылку №1 (${hname}-XHTTP-StreamOne с Fragment ${flen} / ${fint} / tlshello) или №3 (mode=packet-up) в жестких мобильных сетях."
    echo -e "   4) Ваше приоритетное соединение Tailscale на сервере полностью сохранено."
}

print_naive_shadowrocket_links() {
    print_vless_shadowrocket_links
}

write_bobarev_cascade_ru_script() {
    cat << 'RU_SH_EOF' > /usr/local/bin/bobarev-cascade-ru.sh
#!/bin/bash
[ ! -f /etc/default/bobarev-cascade ] && exit 0
source /etc/default/bobarev-cascade

modprobe xt_TCPMSS xt_MASQUERADE ip6table_mangle ip6table_nat 2>/dev/null || true
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.all.src_valid_mark=1 >/dev/null 2>&1 || true
for rp in /proc/sys/net/ipv4/conf/*/rp_filter; do
    [ -f "$rp" ] && echo 0 > "$rp" 2>/dev/null || true
done
if [ -f /etc/sysctl.d/99-zzzz-bobarev-naive-tuning.conf ]; then
    sysctl -p /etc/sysctl.d/99-zzzz-bobarev-naive-tuning.conf >/dev/null 2>&1 || true
elif [ -f /etc/sysctl.d/99-zzz-bobarev-naive-tuning.conf ]; then
    sysctl -p /etc/sysctl.d/99-zzz-bobarev-naive-tuning.conf >/dev/null 2>&1 || true
else
    sysctl -w net.core.rmem_max=16777216 >/dev/null 2>&1 || true
    sysctl -w net.core.wmem_max=16777216 >/dev/null 2>&1 || true
    sysctl -w net.core.rmem_default=8388608 >/dev/null 2>&1 || true
    sysctl -w net.core.wmem_default=8388608 >/dev/null 2>&1 || true
    sysctl -w net.core.netdev_max_backlog=30000 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_rmem="4096 1048576 16777216" >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_wmem="4096 1048576 16777216" >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_reordering=60 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_adv_win_scale=2 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_notsent_lowat=16384 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_slow_start_after_idle=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_base_mss=1024 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_no_metrics_save=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_autocorking=0 >/dev/null 2>&1 || true
fi
WAN_IF=$(ip -4 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|wgcf|wg-cascade|warp|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)
if [ -z "$WAN_IF" ]; then
    WAN_IF=$(ip -6 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|wgcf|wg-cascade|warp|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)
fi
if [ -n "$WAN_IF" ]; then
    if command -v tc &>/dev/null; then
        tc qdisc replace dev "$WAN_IF" root fq limit 30000 flow_limit 10000 2>/dev/null || true
    fi
    if command -v ethtool &>/dev/null; then
        ethtool -K "$WAN_IF" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
    fi
fi
if ip link show tailscale0 >/dev/null 2>&1; then
    if command -v tc &>/dev/null; then
        tc qdisc replace dev tailscale0 root fq_codel 2>/dev/null || true
    fi
    if command -v ethtool &>/dev/null; then
        ethtool -K tailscale0 tso off gso off gro off 2>/dev/null || true
    fi
fi
if pgrep -x tailscaled >/dev/null 2>&1; then
    renice -n -10 -p $(pgrep -x tailscaled) >/dev/null 2>&1 || true
fi
PUB_IP="${SERVER_PUB_IP:-}"
if [ -z "$PUB_IP" ] && [ -n "$WAN_IF" ]; then
    PUB_IP=$(ip -4 -o addr show dev "$WAN_IF" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)
fi
PUB_IP6="${SERVER_PUB_IPV6:-}"
if [ -z "$PUB_IP6" ] && [ -n "$WAN_IF" ]; then
    PUB_IP6=$(ip -6 -o addr show dev "$WAN_IF" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -viE '^(fe80:|fc|fd)' | head -n 1)
fi

while iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
while iptables -t mangle -D FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
while iptables -t mangle -D OUTPUT -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
while iptables -t mangle -D OUTPUT -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done

for m_val in 1360 1300 1260 1240 1220 1200 1160 1140 1120 1080; do
    while iptables -t mangle -D PREROUTING -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    while iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    while iptables -t mangle -D FORWARD -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    while iptables -t mangle -D FORWARD -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    while iptables -t mangle -D OUTPUT -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    while iptables -t mangle -D POSTROUTING -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    if command -v ip6tables &>/dev/null; then
        while ip6tables -t mangle -D PREROUTING -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
        while ip6tables -t mangle -D FORWARD -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
        while ip6tables -t mangle -D FORWARD -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
        while ip6tables -t mangle -D OUTPUT -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
        while ip6tables -t mangle -D POSTROUTING -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$m_val" 2>/dev/null; do :; done
    fi
done

# Управление транспортом P2P Tailscale / Mullvad (41641/udp и 51820/udp):
# Dual-Stack (IPv4+IPv6), Только IPv4 или Только IPv6
for p_udp in 41641 51820; do
    while iptables -D OUTPUT -p udp --dport "$p_udp" -j REJECT 2>/dev/null; do :; done
    while iptables -D OUTPUT -p udp --sport "$p_udp" -j REJECT 2>/dev/null; do :; done
    while iptables -D INPUT -p udp --dport "$p_udp" -j DROP 2>/dev/null; do :; done
    while iptables -D INPUT -p udp --sport "$p_udp" -j DROP 2>/dev/null; do :; done
    if command -v ip6tables &>/dev/null; then
        while ip6tables -D OUTPUT -p udp --dport "$p_udp" -j REJECT 2>/dev/null; do :; done
        while ip6tables -D OUTPUT -p udp --sport "$p_udp" -j REJECT 2>/dev/null; do :; done
        while ip6tables -D INPUT -p udp --dport "$p_udp" -j DROP 2>/dev/null; do :; done
        while ip6tables -D INPUT -p udp --sport "$p_udp" -j DROP 2>/dev/null; do :; done
    fi
done
command -v nft &>/dev/null && nft delete table ip6 bobarev_p2p_v4only 2>/dev/null || true
if [ "${TS_TRANSPORT_MODE:-ipv4_only}" = "ipv4_only" ]; then
    if command -v nft &>/dev/null; then
        nft -f - 2>/dev/null << 'NFT_P2P_V4_EOF' || true
table ip6 bobarev_p2p_v4only {
    chain ts_v4_force_in {
        type filter hook input priority filter - 5; policy accept;
        udp sport { 41641, 51820 } drop
        udp dport { 41641, 51820 } drop
    }
    chain ts_v4_force_out {
        type filter hook output priority filter - 5; policy accept;
        udp sport { 41641, 51820 } reject
        udp dport { 41641, 51820 } reject
    }
}
NFT_P2P_V4_EOF
    elif command -v ip6tables &>/dev/null; then
        for p_udp in 41641 51820; do
            ip6tables -I OUTPUT 1 -p udp --dport "$p_udp" -j REJECT 2>/dev/null || true
            ip6tables -I OUTPUT 1 -p udp --sport "$p_udp" -j REJECT 2>/dev/null || true
            ip6tables -I INPUT 1 -p udp --dport "$p_udp" -j DROP 2>/dev/null || true
            ip6tables -I INPUT 1 -p udp --sport "$p_udp" -j DROP 2>/dev/null || true
        done
    fi
elif [ "${TS_TRANSPORT_MODE:-ipv4_only}" = "ipv6_only" ]; then
    for p_udp in 41641 51820; do
        iptables -I OUTPUT 1 -p udp --dport "$p_udp" -j REJECT 2>/dev/null || true
        iptables -I OUTPUT 1 -p udp --sport "$p_udp" -j REJECT 2>/dev/null || true
        iptables -I INPUT 1 -p udp --dport "$p_udp" -j DROP 2>/dev/null || true
        iptables -I INPUT 1 -p udp --sport "$p_udp" -j DROP 2>/dev/null || true
    done
fi

if [ "${CASCADE_ROLE:-}" = "ru_entry" ]; then
    while ip rule del fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null; do :; done
    ip rule add fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null || true
    while ip -6 rule del fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null; do :; done
    ip -6 rule add fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null || true
    LOCAL_WAN_IP=""
    if [ -n "$WAN_IF" ]; then
        LOCAL_WAN_IP=$(ip -4 -o addr show dev "$WAN_IF" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -n "$LOCAL_WAN_IP" ]; then
        while ip rule del from "$LOCAL_WAN_IP" lookup main priority 99 2>/dev/null; do :; done
        ip rule add from "$LOCAL_WAN_IP" lookup main priority 99 2>/dev/null || true
    fi
    if [ -n "$PUB_IP" ] && [ "$PUB_IP" != "$LOCAL_WAN_IP" ]; then
        while ip rule del from "$PUB_IP" lookup main priority 100 2>/dev/null; do :; done
        ip rule add from "$PUB_IP" lookup main priority 100 2>/dev/null || true
    fi
    if [ -n "$PUB_IP6" ]; then
        while ip -6 rule del from "$PUB_IP6" lookup main priority 100 2>/dev/null; do :; done
        ip -6 rule add from "$PUB_IP6" lookup main priority 100 2>/dev/null || true
    fi
    ip link set dev tailscale0 mtu 1280 txqueuelen 10000 2>/dev/null || true
    while iptables -t nat -D POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null; do :; done
    iptables -t nat -C POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o tailscale0 -j MASQUERADE
    # Очищаем дублирующиеся правила ip6tables nat POSTROUTING при работе
    # нативной таблицы nftables bobarev_ip6_opt
    if command -v ip6tables &>/dev/null && command -v nft &>/dev/null; then
        ip6tables -t nat -F POSTROUTING 2>/dev/null || true
    fi
    # Симметричный двусторонний TCPMSS 1220 (PREROUTING + FORWARD +
    # POSTROUTING для MTU 1280)
    iptables -t mangle -I PREROUTING 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    if command -v nft &>/dev/null; then
        nft delete table ip6 bobarev_ip6_opt 2>/dev/null || true
        nft -f - 2>/dev/null << 'NFT_IP6_EOF' || true
table ip6 bobarev_ip6_opt {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain forward {
        type filter hook forward priority mangle; policy accept;
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain postrouting {
        type filter hook postrouting priority mangle; policy accept;
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain nat_post {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "tailscale0" masquerade
    }
}
NFT_IP6_EOF
    elif command -v ip6tables &>/dev/null; then
        while ip6tables -t nat -D POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null; do :; done
        ip6tables -t nat -C POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null || true
        ip6tables -t mangle -I PREROUTING 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    fi
    # Удаляем возможные статические/зависшие маршруты proto boot в таблице 52
    # перед передачей управления tailscaled
    while ip route del default dev tailscale0 table 52 proto boot 2>/dev/null; do :; done
    while ip -6 route del default dev tailscale0 table 52 proto boot 2>/dev/null; do :; done
    while ip -6 route del default dev tailscale0 table 52 metric 1024 2>/dev/null; do :; done
    if [ -n "${EXIT_TS_IP:-}" ] && command -v tailscale &>/dev/null; then
        ip link set dev tailscale0 mtu 1280 txqueuelen 10000 2>/dev/null || true
        if command -v tc &>/dev/null; then
            tc qdisc replace dev tailscale0 root fq_codel 2>/dev/null || true
        fi
        if command -v ethtool &>/dev/null; then
            ethtool -K tailscale0 tso off gso off gro off 2>/dev/null || true
        fi
        _ts_ok=0
        for _ts_try in 1 2 3 4 5 6; do
            if ts_err=$(tailscale set --advertise-exit-node=false --exit-node="$EXIT_TS_IP" --exit-node-allow-lan-access=true --accept-routes=true --accept-dns=false 2>&1); then
                sleep 1
                if ip route show table 52 2>/dev/null | grep -q "dev tailscale0" || tailscale status --json 2>/dev/null | grep -q '"ExitNodeStatus"'; then
                    _ts_ok=1
                    break
                fi
            else
                echo "⚠ tailscale set (попытка ${_ts_try}): $ts_err" >&2
            fi
            sleep 3
        done
        if [ "$_ts_ok" -eq 0 ]; then
            echo "⚠ Не удалось подтвердить exit-node ${EXIT_TS_IP} после 6 попыток" >&2
        fi
    fi
    ip tcp_metrics flush all 2>/dev/null || true
elif [ "${CASCADE_ROLE:-}" = "foreign_warp_exit" ]; then
    ip link set dev tailscale0 mtu 1280 txqueuelen 10000 2>/dev/null || true
    if [ -n "$WAN_IF" ]; then
        iptables -C FORWARD -i tailscale0 -o "$WAN_IF" -j ACCEPT 2>/dev/null || iptables -A FORWARD -i tailscale0 -o "$WAN_IF" -j ACCEPT
        iptables -C FORWARD -i "$WAN_IF" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "$WAN_IF" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        iptables -t nat -C POSTROUTING -o "$WAN_IF" -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o "$WAN_IF" -j MASQUERADE
        if command -v ip6tables &>/dev/null; then
            ip6tables -C FORWARD -i tailscale0 -o "$WAN_IF" -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i tailscale0 -o "$WAN_IF" -j ACCEPT 2>/dev/null || true
            ip6tables -C FORWARD -i "$WAN_IF" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i "$WAN_IF" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
            ip6tables -t nat -C POSTROUTING -o "$WAN_IF" -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -o "$WAN_IF" -j MASQUERADE 2>/dev/null || true
        fi
    fi
    iptables -t mangle -I PREROUTING 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    iptables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    if command -v nft &>/dev/null; then
        nft delete table ip6 bobarev_ip6_opt 2>/dev/null || true
        nft -f - 2>/dev/null << 'NFT_IP6_FOREIGN_EOF' || true
table ip6 bobarev_ip6_opt {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain forward {
        type filter hook forward priority mangle; policy accept;
        iifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
    chain postrouting {
        type filter hook postrouting priority mangle; policy accept;
        oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1220
    }
}
NFT_IP6_FOREIGN_EOF
    elif command -v ip6tables &>/dev/null; then
        ip6tables -t mangle -I PREROUTING 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        ip6tables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
    fi
    while iptables -t nat -D PREROUTING -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null; do :; done
    if [ "${FOREIGN_EXIT_MODE:-warp}" != "direct" ]; then
        iptables -t nat -I PREROUTING 1 -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null || true
    fi
fi
RU_SH_EOF
    chmod +x /usr/local/bin/bobarev-cascade-ru.sh

    cat << 'RU_SVC_EOF' > /etc/systemd/system/bobarev-cascade-ru.service
[Unit]
Description=Bobarev Cascade Tailscale Routing Guard
After=network-online.target tailscaled.service bobarev-xray.service
Wants=network-online.target tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=120
ExecStart=/usr/local/bin/bobarev-cascade-ru.sh

[Install]
WantedBy=multi-user.target
RU_SVC_EOF
    if systemctl is-enabled --quiet bobarev-tailscale-exit-restore.service 2>/dev/null || [ -f /etc/systemd/system/bobarev-tailscale-exit-restore.service ]; then
        silent_run systemctl disable --now bobarev-tailscale-exit-restore.service 2>/dev/null || true
    fi
    silent_run systemctl daemon-reload
    silent_run systemctl enable --now bobarev-cascade-ru.service
}

setup_hybrid_wg_routing() {
    echo -e "${C_CYAN} === НАСТРОЙКА ГИБРИДНОГО ШЛЮЗА: NAIVEPROXY + TAILSCALE EXIT NODE -> WG0 ===${C_RESET}"
    ensure_wg_kernel_modules
    
    local ssh_p="22"
    local sshd_c=$(get_sshd_cmd)
    if [ -n "$sshd_c" ]; then
        ssh_p=$($sshd_c -T 2>/dev/null | grep -i "^port " | awk '{print $2}' | head -n 1 || echo "22")
    fi
    ssh_p="${ssh_p//[^0-9]/}"
    [ -z "$ssh_p" ] && ssh_p="22"

    local use_existing=false
    if [ -f /etc/wireguard/wg0.conf ]; then
        if prompt_yn "Конфигурация /etc/wireguard/wg0.conf уже существует.
Использовать существующий профиль WireGuard (применив надежные правила FwMark 51820 и PBR)?" "true"; then
            use_existing=true
        fi
    fi

    local tmp_wg
    tmp_wg=$(mktemp /root/.wg0_input.XXXXXX)
    chmod 600 "$tmp_wg"

    if [ "$use_existing" = false ]; then
        whiptail --title "Конфигурация WireGuard" --msgbox "Сейчас откроется редактор nano.
Вставьте ваш конфиг от провайдера или зарубежного сервера (секции [Interface] и [Peer]).

Для сохранения нажмите: Ctrl+O -> Enter -> Ctrl+X." 14 $WT_WIDTH
        nano "$tmp_wg"
    else
        cp /etc/wireguard/wg0.conf "$tmp_wg"
    fi

    local priv=$(awk -F'=' '/^[[:space:]]*PrivateKey[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -d '[:space:]')
    local addr=$(awk -F'=' '/^[[:space:]]*Address[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -d '[:space:]')
    local pub=$(awk -F'=' '/^[[:space:]]*PublicKey[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -d '[:space:]')
    local psk=$(awk -F'=' '/^[[:space:]]*PresharedKey[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -d '[:space:]')
    local ep=$(awk -F'=' '/^[[:space:]]*Endpoint[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -d '[:space:]')
    local keepalive=$(awk -F'=' '/^[[:space:]]*PersistentKeepalive[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$tmp_wg" 2>/dev/null | tr -dc '0-9')
    [ -z "$keepalive" ] && keepalive="25"
    rm -f "$tmp_wg"

    if [ -z "$priv" ] || [ -z "$addr" ] || [ -z "$pub" ] || [ -z "$ep" ]; then
        echo -e "${C_RED} Ошибка: В введенной конфигурации отсутствуют обязательные поля (PrivateKey, Address, PublicKey или Endpoint)!${C_RESET}"
        return 1
    fi

    local psk_line=""
    [ -n "$psk" ] && psk_line="PresharedKey = $psk"

    echo -e "${C_BLUE} Формирование безопасного профиля /etc/wireguard/wg0.conf с FwMark = 51820...${C_RESET}"
    mkdir -p /etc/wireguard
    cat << EOF > /etc/wireguard/wg0.conf
[Interface]
PrivateKey = $priv
Address = $addr
FwMark = 51820
Table = off

# 1. Форвардинг ядра, учет fwmark (src_valid_mark=1), автоподбор MTU и
# отключение строгого rp_filter
PostUp = sysctl -w net.ipv4.ip_forward=1 net.ipv4.conf.all.forwarding=1 net.ipv4.conf.all.src_valid_mark=1 net.ipv4.tcp_mtu_probing=1 >/dev/null 2>&1 || true
PostUp = for rp in /proc/sys/net/ipv4/conf/*/rp_filter; do [ -f "\$rp" ] && echo 0 > "\$rp"; done

# 2. Маршруты в изолированную таблицу 150
PostUp = ip route replace 100.64.0.0/10 dev tailscale0 table 150 2>/dev/null || true
PostUp = ip route replace default dev wg0 table 150
PostUp = ip route replace 100.64.0.0/10 dev tailscale0 table main 2>/dev/null || true

# 3. ЗАЩИТА СИСТЕМНОГО ДОСТУПА (ВЫСОКИЙ ПРИОРИТЕТ 95-100 -> в таблицу 52 /
# main):
# А) Пакеты самого WireGuard (FwMark 51820) — защита от зацикливания туннеля!
PostUp = ip rule del fwmark 51820 lookup main priority 95 2>/dev/null || true
PostUp = ip rule add fwmark 51820 lookup main priority 95

# Б) Подсеть Tailscale (100.64.0.0/10) — трафик между узлами идет напрямую
# через таблицу 52 (Tailscale) и main
PostUp = ip rule del to 100.64.0.0/10 lookup 52 priority 96 2>/dev/null || true
PostUp = ip rule add to 100.64.0.0/10 lookup 52 priority 96
PostUp = ip rule del to 100.64.0.0/10 lookup main priority 96 2>/dev/null || true
PostUp = ip rule add to 100.64.0.0/10 lookup main priority 96

# В) Прямой P2P/STUN/DERP-трафик самого демона tailscaled (fwmark
# 0x80000/0xff0000 на любом порту + 41641/udp)
PostUp = ip rule del fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null || true
PostUp = ip rule add fwmark 0x80000/0xff0000 lookup main priority 97
PostUp = ip rule del sport 41641 lookup main priority 97 2>/dev/null || true
PostUp = ip rule add sport 41641 lookup main priority 97

# Г) Ответы SSH (порт $ssh_p) — сессия SSH никогда не упадет
PostUp = ip rule del sport $ssh_p lookup main priority 98 2>/dev/null || true
PostUp = ip rule add sport $ssh_p lookup main priority 98

# Д) Ответы на входящие соединения с физического интерфейса (CONNMARK +
# порты 443/80)
PostUp = ip rule del fwmark 0x80000000/0x80000000 lookup main priority 94 2>/dev/null || true
PostUp = ip rule add fwmark 0x80000000/0x80000000 lookup main priority 94
PostUp = iptables -t mangle -C PREROUTING -i ${DEFAULT_WAN_IF:-ens3} -m addrtype --dst-type LOCAL -m conntrack --ctdir ORIGINAL -j CONNMARK --set-xmark 0x80000000/0x80000000 2>/dev/null || iptables -t mangle -I PREROUTING 1 -i ${DEFAULT_WAN_IF:-ens3} -m addrtype --dst-type LOCAL -m conntrack --ctdir ORIGINAL -j CONNMARK --set-xmark 0x80000000/0x80000000 2>/dev/null || true
PostUp = iptables -t mangle -C OUTPUT -m connmark --mark 0x80000000/0x80000000 -j CONNMARK --restore-mark --nfmask 0x80000000 --ctmask 0x80000000 2>/dev/null || iptables -t mangle -A OUTPUT -m connmark --mark 0x80000000/0x80000000 -j CONNMARK --restore-mark --nfmask 0x80000000 --ctmask 0x80000000 2>/dev/null || true
PostUp = ip rule del sport 443 lookup main priority 99 2>/dev/null || true
PostUp = ip rule add sport 443 lookup main priority 99
PostUp = ip rule del sport 80 lookup main priority 100 2>/dev/null || true
PostUp = ip rule add sport 80 lookup main priority 100

# 4. НАПРАВЛЕНИЕ ТРАФИКА В WG0:
# А) Клиенты Tailscale Exit Node (входящие с интерфейса tailscale0)
PostUp = ip rule del iif tailscale0 lookup 150 priority 1000 2>/dev/null || true
PostUp = ip rule add iif tailscale0 lookup 150 priority 1000

# Б) Запросы NaiveProxy/Caddy и весь исходящий трафик сервера в интернет
PostUp = ip rule del lookup 150 priority 30000 2>/dev/null || true
PostUp = ip rule add lookup 150 priority 30000

# 5. ФОРВАРДИНГ, MSS CLAMPING И NAT
PostUp = iptables -C FORWARD -i tailscale0 -o wg0 -j ACCEPT 2>/dev/null || iptables -A FORWARD -i tailscale0 -o wg0 -j ACCEPT 2>/dev/null || true
PostUp = iptables -C FORWARD -i wg0 -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i wg0 -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
PostUp = iptables -t nat -C POSTROUTING -o wg0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o wg0 -j MASQUERADE 2>/dev/null || true
PostUp = iptables -t mangle -C FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -t mangle -A FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
PostUp = iptables -t mangle -C OUTPUT -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -t mangle -A OUTPUT -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true

# --- ПРАВИЛА ОЧИСТКИ ПРИ ОСТАНОВКЕ (PostDown) ---
PostDown = ip rule del lookup 150 priority 30000 2>/dev/null || true
PostDown = ip rule del iif tailscale0 lookup 150 priority 1000 2>/dev/null || true
PostDown = ip rule del sport 80 lookup main priority 100 2>/dev/null || true
PostDown = ip rule del sport 443 lookup main priority 99 2>/dev/null || true
PostDown = ip rule del sport $ssh_p lookup main priority 98 2>/dev/null || true
PostDown = ip rule del fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null || true
PostDown = ip rule del sport 41641 lookup main priority 97 2>/dev/null || true
PostDown = ip rule del to 100.64.0.0/10 lookup 52 priority 96 2>/dev/null || true
PostDown = ip rule del to 100.64.0.0/10 lookup main priority 96 2>/dev/null || true
PostDown = ip rule del fwmark 51820 lookup main priority 95 2>/dev/null || true
PostDown = ip rule del fwmark 0x80000000/0x80000000 lookup main priority 94 2>/dev/null || true
PostDown = iptables -t mangle -D OUTPUT -m connmark --mark 0x80000000/0x80000000 -j CONNMARK --restore-mark --nfmask 0x80000000 --ctmask 0x80000000 2>/dev/null || true
PostDown = iptables -t mangle -D PREROUTING -i ${DEFAULT_WAN_IF:-ens3} -m addrtype --dst-type LOCAL -m conntrack --ctdir ORIGINAL -j CONNMARK --set-xmark 0x80000000/0x80000000 2>/dev/null || true
PostDown = iptables -t mangle -D OUTPUT -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
PostDown = iptables -t mangle -D FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
PostDown = iptables -t nat -D POSTROUTING -o wg0 -j MASQUERADE 2>/dev/null || true
PostDown = iptables -D FORWARD -i wg0 -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
PostDown = iptables -D FORWARD -i tailscale0 -o wg0 -j ACCEPT 2>/dev/null || true
PostDown = ip route flush table 150 2>/dev/null || true

[Peer]
PublicKey = $pub
$psk_line
Endpoint = $ep
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = $keepalive
EOF
    chmod 600 /etc/wireguard/wg0.conf

    if ! command -v wg-quick >/dev/null 2>&1 || ! systemctl list-unit-files 'wg-quick@.service' 2>/dev/null | grep -q 'wg-quick@'; then
        echo -e "${C_BLUE} Установка пакета wireguard-tools (wg / wg-quick)...${C_RESET}"
        apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null 2>&1 || {
            echo -e "${C_RED} Ошибка: не удалось установить wireguard-tools.${C_RESET}"
            return 1
        }
    fi

    echo -e "${C_BLUE} Запуск и включение автозагрузки WireGuard (wg0)...${C_RESET}"
    silent_run systemctl daemon-reload
    systemctl reset-failed wg-quick@wg0 2>/dev/null || true
    systemctl enable wg-quick@wg0 >/dev/null 2>&1 || true
    if ! systemctl restart wg-quick@wg0; then
        echo -e "${C_YELLOW} Повторная инициализация интерфейса wg0...${C_RESET}"
        ip link del dev wg0 2>/dev/null || true
        systemctl restart wg-quick@wg0 || true
    fi
    if ! systemctl is-active --quiet wg-quick@wg0; then
        echo -e "${C_RED} Ошибка: служба wg-quick@wg0 не запустилась. Журнал:${C_RESET}"
        journalctl -u wg-quick@wg0 -n 15 --no-pager 2>/dev/null || true
        return 1
    fi

    if command -v tailscale &>/dev/null; then
        run_tailscale_set_checked --advertise-exit-node=true || true
    fi

    ensure_ufw_nat_rule "-A POSTROUTING -o wg0 -j MASQUERADE"
    if command -v ufw &>/dev/null; then
        silent_run ufw route allow in on tailscale0 out on wg0 comment 'Tailscale to wg0 exit'
        silent_run ufw route allow in on wg0 out on tailscale0 comment 'wg0 to Tailscale return'
        silent_run ufw reload
    fi
    iptables -t nat -C POSTROUTING -o wg0 -j MASQUERADE 2>/dev/null || iptables -t nat -I POSTROUTING 1 -o wg0 -j MASQUERADE 2>/dev/null || true

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^NAIVE_OUT_MODE=/d;/^VLESS_OUT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        printf 'VLESS_OUT_MODE="wg0"\nNAIVE_OUT_MODE="wg0"\n' >> /etc/default/bobarev-cascade
    fi

    if systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        if [ -n "${XRAY_UUID:-}" ] && [ -n "${XRAY_PRIV:-}" ]; then
            render_xray_server_config "${XRAY_PORT:-443}" "$XRAY_UUID" "$XRAY_PRIV" "${XRAY_SHORT_ID:-}" "${XRAY_SNI:-www.microsoft.com}" "wg0" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}"
            if [ -s /etc/xray/vless_users.list ]; then
                rebuild_xray_inbound_clients
            fi
            systemctl restart bobarev-xray.service || true
        fi
    fi

    echo -e "${C_BLUE} Проверка подключения и внешнего IP...${C_RESET}"
    local test_ip=""
    for i in {1..5}; do
        test_ip=$(curl -4 --interface wg0 -s --max-time 4 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || echo "")
        [ -n "$test_ip" ] && break
        sleep 1
    done
    [ -z "$test_ip" ] && test_ip=$(curl -4 --interface wg0 -s --max-time 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || echo "Проверьте пир WireGuard")

    echo -e "
${C_GREEN} Гибридный шлюз успешно активирован!${C_RESET}"
    echo -e "   Исходящий IP туннеля (WireGuard wg0): ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    echo -e "   Клиенты VLESS-REALITY (Shadowrocket) и Tailscale Exit Node выходят в интернет через: ${C_BOLD}wg0${C_RESET}"
    echo -e "   Входящие подключения к серверу и SSH защищены и работают напрямую через физический интерфейс: ${C_BOLD}${DEFAULT_WAN_IF:-ens3}${C_RESET}"
    return 0
}

disable_hybrid_wg_routing() {
    local cleanup_ssh_port=''
    if [[ -r /etc/wireguard/wg0.conf ]]; then
        cleanup_ssh_port=$(sed -nE 's/^[[:space:]]*PostUp[[:space:]]*=[[:space:]]*ip rule add sport ([0-9]+) lookup main priority 98[[:space:]]*$/\1/p' /etc/wireguard/wg0.conf | awk 'NR==1 {print}')
    fi
    echo -e "${C_YELLOW} Отключение туннеля wg0 и возврат к прямому выходу в интернет...${C_RESET}"
    silent_run systemctl stop wg-quick@wg0
    silent_run systemctl disable wg-quick@wg0
    silent_run wg-quick down wg0 2>/dev/null || true
    ip link del dev wg0 2>/dev/null || true
    ip route flush table 150 2>/dev/null || true
    while ip rule del priority 30000 2>/dev/null; do :; done
    while ip rule del priority 1000 2>/dev/null; do :; done
    while ip rule del fwmark 0x80000000/0x80000000 lookup main priority 94 2>/dev/null; do :; done
    while ip rule del fwmark 51820 lookup main priority 95 2>/dev/null; do :; done
    while ip rule del to 100.64.0.0/10 lookup 52 priority 96 2>/dev/null; do :; done
    while ip rule del to 100.64.0.0/10 lookup main priority 96 2>/dev/null; do :; done
    while ip rule del fwmark 0x80000/0xff0000 lookup main priority 97 2>/dev/null; do :; done
    while ip rule del sport 41641 lookup main priority 97 2>/dev/null; do :; done
    if [[ "$cleanup_ssh_port" =~ ^[0-9]+$ ]]; then
        while ip rule del sport "$cleanup_ssh_port" lookup main priority 98 2>/dev/null; do :; done
    else echo 'Сохранённый SSH-порт правила 98 не найден; неизвестное правило не удаляется.'; fi
    while ip rule del sport 443 lookup main priority 99 2>/dev/null; do :; done
    while ip rule del sport 80 lookup main priority 100 2>/dev/null; do :; done

    if [ -f /etc/ufw/before.rules ]; then
        sed -i '/-o wg0 -j MASQUERADE/d' /etc/ufw/before.rules 2>/dev/null || true
    fi
    if command -v ufw &>/dev/null; then
        silent_run ufw route delete allow in on tailscale0 out on wg0 2>/dev/null || true
        silent_run ufw route delete allow in on wg0 out on tailscale0 2>/dev/null || true
        silent_run ufw reload >/dev/null 2>&1 || true
    fi

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^NAIVE_OUT_MODE=/d;/^VLESS_OUT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        echo 'VLESS_OUT_MODE="direct"' >> /etc/default/bobarev-cascade
    fi

    if systemctl is-active --quiet bobarev-xray.service 2>/dev/null; then
        systemctl restart bobarev-xray.service || true
    fi
    echo -e "${C_GREEN} Туннель wg0 отключен. VLESS-REALITY переведен на прямой выход в интернет.${C_RESET}"
}


SELECT_SNI_RESULT="www.microsoft.com"
SELECT_DEST_RESULT="www.microsoft.com:443"
SELECT_SEC_MODE_RESULT="reality"

discover_neighbor_reality_sni() {
    # Ищет соседей в подсети через официальный XTLS RealiTLScanner (с фолбэком
    # на OpenSSL /24+/23), фильтрует техзаглушки хостеров и измеряет пинг.
    local me a b c
    me=$(get_wan_public_ipv4)
    if [[ ! "$me" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        echo -e "${C_YELLOW} Не удалось определить внешний IPv4 сервера для поиска соседей.${C_RESET}" >&2
        return 1
    fi

    local sni_re='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
    local dyn_re='(^|\.)(sslip\.io|nip\.io|xip\.io|traefik\.me|work\.gd|duckdns\.org|ddns\.net|hopto\.org|zapto\.org|dynu\.net|no-ip\.(org|biz|info)|tk|ml|ga|cf|gq)$'
    local brand_re='(^|\.)(google|googleapis|gstatic|youtube|microsoft|windows|apple|icloud|amazon|amazonaws|samsung|yahoo|cloudflare|facebook|instagram|netflix|github|telegram)\.[a-z.]+$'
    local host_stub_re='(^|\.)(vps[-0-9]*|srv[-0-9]*|server[-0-9]*|node[-0-9]*|host[-0-9]*|static[-0-9]*|dedic[-0-9]*|mail|webmail|smtp|imap|pop3|cpanel|plesk|panel|autodiscover|autoconfig)\.|\.(hetzner\.de|your-server\.de|contaboserver\.net|ovh\.net|kimsufi\.com|timeweb\.ru|beget\.tech|regru\.ru|aeza\.net|vdsina\.ru|selectel\.ru)$'
    local bad_re='(porn|xxx|sex|adult|casino|bet|vpn|proxy|torrent|crack|hack|warez|escort|gambl|poker)'

    local raw_pairs=""
    local rscan_bin="/usr/local/bin/realitlscanner"
    local rscan_arch=""
    case "$(uname -m)" in
        x86_64|amd64) rscan_arch="RealiTLScanner-linux-64" ;;
        aarch64|arm64) rscan_arch="RealiTLScanner-linux-arm64" ;;
    esac

    if [ ! -x "$rscan_bin" ] && [ -n "$rscan_arch" ]; then
        echo -e "${C_BLUE} Загрузка официального XTLS RealiTLScanner (${rscan_arch})...${C_RESET}" >&2
        curl -fsSL -m 15 "https://github.com/XTLS/RealiTLScanner/releases/latest/download/${rscan_arch}" -o "$rscan_bin" 2>/dev/null || rm -f "$rscan_bin"
        [ -s "$rscan_bin" ] && chmod +x "$rscan_bin"
    fi

    if [ -x "$rscan_bin" ]; then
        echo -e "${C_BLUE} Поиск соседей вокруг ${me} через XTLS RealiTLScanner (до 25 сек)...${C_RESET}" >&2
        raw_pairs=$(timeout 25 "$rscan_bin" -addr "$me" -port 443 -thread 32 -timeout 4 2>&1 | awk '
            /feasible=false/ { next }
            {
                ip=""; dom=""
                for (i=1; i<=NF; i++) {
                    if ($i ~ /^ip=/) ip=substr($i, 4)
                    else if ($i ~ /^host=/ && ip=="") ip=substr($i, 6)
                    if ($i ~ /^cert-domain=/) dom=substr($i, 13)
                    else if ($i ~ /^domain=/ && dom=="") dom=substr($i, 8)
                }
                gsub(/["'"'"']/, "", dom)
                if (dom != "" && ip != "") print ip "|" dom
            }
        ' | awk -F'|' '!seen[$2]++' | head -50 || true)
    fi

    if [ -z "$raw_pairs" ]; then
        IFS=. read -r a b c _ <<< "$me"
        echo -e "${C_BLUE} Сканирую подсети ${a}.${b}.${c}.0/24 и ${a}.${b}.$((c ^ 1)).0/24 через OpenSSL (до 30-45 сек)...${C_RESET}" >&2
        local base
        for base in "${a}.${b}.${c}" "${a}.${b}.$((c ^ 1))"; do
            raw_pairs=$(seq 1 254 | xargs -P 16 -I{} bash -c '
                ip="$1.{}"
                [ "$ip" = "$2" ] && exit 0
                sans=$(echo | timeout 3 openssl s_client -connect "${ip}:443" -tls1_3 -alpn h2 2>/dev/null \
                    | openssl x509 -noout -ext subjectAltName 2>/dev/null \
                    | tr "," "\n" | sed -n "s/^ *DNS://p" | head -3)
                for d in $sans; do
                    echo "${ip}|${d}"
                done
            ' _ "$base" "$me" 2>/dev/null | awk -F'|' '!seen[$2]++' | head -50 || true)
            [ -n "$raw_pairs" ] && break
        done
    fi

    local -a found=() found_meta=()
    local pair nb_ip dom hdr code dns_ip conn_sec conn_ms
    for pair in $raw_pairs; do
        nb_ip="${pair%%|*}"
        dom="${pair#*|}"
        [[ ! "$dom" =~ $sni_re ]] && continue
        [[ "$dom" == "$me" || "$dom" =~ $dyn_re || "$dom" =~ $brand_re || "$dom" =~ $host_stub_re || "$dom" =~ $bad_re ]] && continue
        echo | timeout 4 openssl s_client -connect "${dom}:443" -servername "$dom" -tls1_3 -alpn h2 2>/dev/null \
            | grep -q 'ALPN protocol: h2' || continue
        echo | timeout 4 openssl s_client -connect "${dom}:443" -servername "$dom" -verify_hostname "$dom" -verify_return_error 2>/dev/null \
            | grep -q 'Verification: OK' || continue
        hdr=$(curl -sS -m 5 -o /dev/null -D- -w 'CURL_CONN:%{time_connect}' "https://${dom}/" 2>/dev/null | tr -d '\r' || true)
        [ -z "$hdr" ] && continue
        printf '%s' "$hdr" | grep -qiE '^(server: cloudflare|cf-ray:)' && continue
        code=$(printf '%s' "$hdr" | awk 'NR==1 {print $2}')
        [[ "$code" =~ ^[23][0-9][0-9]$ ]] || continue
        conn_sec=$(printf '%s' "$hdr" | sed -n 's/.*CURL_CONN:\([0-9.]*\).*/\1/p' | tail -n 1)
        conn_ms=$(awk -v s="${conn_sec:-0}" 'BEGIN { printf "%.1f", s * 1000 }')
        dns_ip=$(getent ahostsv4 "$dom" 2>/dev/null | awk '{print $1; exit}' || true)

        found+=("$dom")
        found_meta+=("IP: ${dns_ip:-$nb_ip} | TCP: ${conn_ms} ms")
        [ "${#found[@]}" -ge 8 ] && break
    done

    if [ "${#found[@]}" -eq 0 ]; then
        echo -e "${C_YELLOW} Подходящих «соседей» с TLS 1.3 + h2 в подсети не найдено.${C_RESET}" >&2
        return 1
    fi

    echo -e "
${C_GREEN} Найденные соседи по подсети (TLS 1.3, h2, валидный SSL, не Cloudflare, не заглушка):${C_RESET}" >&2
    local idx=1 pick=""
    for ((idx=0; idx<${#found[@]}; idx++)); do
        echo -e "  ${C_CYAN}$((idx + 1)))${C_RESET} ${found[$idx]} ${C_BLUE}(${found_meta[$idx]})${C_RESET}" >&2
    done
    echo -e "  ${C_YELLOW}0)${C_RESET} Отмена (использовать www.microsoft.com)" >&2
    read -r -p "Выберите номер соседа [1-${#found[@]}, Enter=1]: " pick
    pick="${pick:-1}"
    if [[ "$pick" =~ ^[0-9]+$ ]] && [ "$pick" -ge 1 ] && [ "$pick" -le "${#found[@]}" ]; then
        printf '%s' "${found[$((pick - 1))]}"
        return 0
    fi
    return 1
}

setup_direct_tls_cert_for_domain() {
    local domain="$1"
    echo -e "${C_BLUE} Выпуск/проверка бесплатного TLS-сертификата Let's Encrypt для ${C_BOLD}${domain}${C_RESET}${C_BLUE}...${C_RESET}"
    if ! command -v certbot >/dev/null 2>&1; then
        echo -e "${C_BLUE} Установка certbot...${C_RESET}"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot >/dev/null 2>&1 || {
            echo -e "${C_RED} Ошибка: не удалось установить certbot.${C_RESET}"
            return 1
        }
    fi
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qw "active"; then
        silent_run ufw allow 80/tcp comment 'LetEncrypt HTTP-01 Challenge'
    fi
    local cert_dir="/etc/letsencrypt/live/${domain}"
    if [[ ! -f "${cert_dir}/fullchain.pem" || ! -f "${cert_dir}/privkey.pem" ]]; then
        mkdir -p /var/www/html
        if ss -tulpn 2>/dev/null | grep -qE ':80\b'; then
            certbot certonly --webroot -w /var/www/html -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email || return 1
        else
            certbot certonly --standalone -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email || return 1
        fi
    fi
    if [[ -f "${cert_dir}/fullchain.pem" && -f "${cert_dir}/privkey.pem" ]]; then
        echo -e "${C_GREEN} ✔ Сертификат Let's Encrypt для ${domain} готов (${cert_dir}/fullchain.pem).${C_RESET}"
        return 0
    fi
    return 1
}

select_reality_sni_and_dest_interactive() {
    local default_sni="${1:-www.microsoft.com}"
    local sni_choice="" chosen_sni="$default_sni" chosen_dest="" chosen_sec="reality"
    echo -e "\n${C_BOLD}Выберите режим шифрования и SNI:${C_RESET}"
    echo -e "  ${C_CYAN}1)${C_RESET} www.microsoft.com (REALITY — глобальный CDN Microsoft, TLS 1.3 / H2)"
    echo -e "  ${C_CYAN}2)${C_RESET} itunes.apple.com  (REALITY — глобальный CDN Apple, отличная проходимость на iOS/macOS)"
    echo -e "  ${C_CYAN}3)${C_RESET} www.amd.com       (REALITY — крупный международный узел с поддержкой TLS 1.3 и H2)"
    echo -e "  ${C_CYAN}4)${C_RESET} Ввести другой внешний домен (REALITY Steal Others SNI) вручную"
    echo -e "  ${C_GREEN}5)${C_RESET} Свой домен на этом сервере — REALITY Self-steal SNI (127.0.0.1:8443 + Let's Encrypt)"
    echo -e "  ${C_GREEN}6)${C_RESET} Автопоиск «соседа» в подсети /24 (/23) с TLS 1.3 + H2 (REALITY)"
    echo -e "  ${C_BOLD}${C_GREEN}7)${C_RESET} ${C_BOLD}Прямой TLS на свой домен (Let's Encrypt, БЕЗ Reality — готовая ссылка с доменом)${C_RESET}"
    read -r -p "Ваш выбор [1-7, Enter=1]: " sni_choice
    case "${sni_choice:-1}" in
        1) chosen_sni="www.microsoft.com" ;;
        2) chosen_sni="itunes.apple.com" ;;
        3) chosen_sni="www.amd.com" ;;
        4)
            prompt_default "Введите внешний домен для маскировки (SNI):" "$default_sni" chosen_sni
            [ "$MODULE_CANCELED" = true ] && return 1
            chosen_sni=$(printf '%s' "$chosen_sni" | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' | tr -d '[:space:]"'"'"'')
            [ -z "$chosen_sni" ] && chosen_sni="www.microsoft.com"
            ;;
        5)
            local self_domain=""
            prompt_default "Введите ваш домен (DNS A-запись должна указывать на белый IP сервера/роутера):" "" self_domain
            [ "$MODULE_CANCELED" = true ] && return 1
            self_domain=$(printf '%s' "$self_domain" | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' | tr -d '[:space:]"'"'"'')
            if [[ -n "$self_domain" ]]; then
                chosen_sni="$self_domain"
                if setup_self_steal_local_backend "$chosen_sni" "8443"; then
                    chosen_dest="127.0.0.1:8443"
                else
                    echo -e "${C_YELLOW} Не удалось автоматически поднять локальный Self-steal бэкенд. Проверьте DNS A-запись и порт 80.${C_RESET}"
                    return 1
                fi
            else
                chosen_sni="www.microsoft.com"
            fi
            ;;
        6)
            local nb_sni=""
            nb_sni=$(discover_neighbor_reality_sni || true)
            if [ -n "$nb_sni" ]; then
                chosen_sni="$nb_sni"
            else
                chosen_sni="www.microsoft.com"
            fi
            ;;
        7)
            local tls_domain=""
            local def_dom=""
            [[ "$default_sni" != "www.microsoft.com" && "$default_sni" != "itunes.apple.com" && "$default_sni" != "www.amd.com" ]] && def_dom="$default_sni"
            prompt_default "Введите ваш домен (DNS A-запись должна указывать на белый IP сервера/роутера):" "$def_dom" tls_domain
            [ "$MODULE_CANCELED" = true ] && return 1
            tls_domain=$(printf '%s' "$tls_domain" | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' | tr -d '[:space:]"'"'"'')
            if [[ -z "$tls_domain" ]]; then
                echo -e "${C_RED} Ошибка: домен не указан.${C_RESET}"
                return 1
            fi
            if ! setup_direct_tls_cert_for_domain "$tls_domain"; then
                echo -e "${C_RED} Не удалось получить сертификат Let's Encrypt для ${tls_domain}. Проверьте DNS A-запись и проброс порта 80/tcp!${C_RESET}"
                return 1
            fi
            chosen_sni="$tls_domain"
            chosen_dest="TLS_DIRECT"
            chosen_sec="tls"
            ;;
        *) chosen_sni="www.microsoft.com" ;;
    esac
    [[ -z "$chosen_dest" ]] && chosen_dest="${chosen_sni}:443"
    SELECT_SNI_RESULT="$chosen_sni"
    SELECT_DEST_RESULT="$chosen_dest"
    SELECT_SEC_MODE_RESULT="$chosen_sec"
    return 0
}

generate_random_selfsteal_html() {
    local domain="${1:-example.com}"
    local web_root="${2:-/var/www/selfsteal}"
    mkdir -p "$web_root"

    local brand="${domain%%.*}"
    brand="$(printf '%s' "$brand" | tr '[:lower:]' '[:upper:]' | cut -c1)$(printf '%s' "$brand" | cut -c2-)"
    [ -z "$brand" ] && brand="Studio"
    local year
    year=$(date +%Y 2>/dev/null || echo "2026")

    cat > "${web_root}/robots.txt" << 'ROBOTS'
User-agent: *
Allow: /
ROBOTS

    local theme=$((RANDOM % 5 + 1))
    local accent="#2563eb"
    case "$theme" in
        1) accent="#2563eb" ;;
        2) accent="#0f766e" ;;
        3) accent="#7c3aed" ;;
        4) accent="#b45309" ;;
        5) accent="#334155" ;;
    esac

    cat > "${web_root}/favicon.svg" << SVG
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="${accent}"/>
  <circle cx="32" cy="32" r="14" fill="#ffffff" fill-opacity="0.9"/>
</svg>
SVG

    cat > "${web_root}/style.css" << 'CSS'
:root{--bg:#f8fafc;--fg:#0f172a;--muted:#475569;--card:#ffffff;--border:#e2e8f0;--accent:#2563eb}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--fg);line-height:1.6}
.wrap{max-width:960px;margin:0 auto;padding:28px 20px 64px}
header{display:flex;justify-content:space-between;align-items:center;padding:12px 0 36px;border-bottom:1px solid var(--border)}
.logo{font-weight:700;font-size:1.05rem;letter-spacing:-0.01em}
nav a{color:var(--muted);text-decoration:none;margin-left:20px;font-size:.94rem}
nav a:hover{color:var(--fg)}
.hero{padding:48px 0 32px}
.hero h1{font-size:clamp(1.8rem,3.5vw,2.6rem);line-height:1.2;margin:0 0 14px;letter-spacing:-0.02em}
.hero p{max-width:640px;color:var(--muted);font-size:1.06rem;margin:0}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:18px;margin-top:28px}
.card{background:var(--card);border:1px solid var(--border);border-radius:12px;padding:20px}
.card h3{margin:0 0 8px;font-size:1.05rem}
.card p{margin:0;color:var(--muted);font-size:.94rem}
.meta{font-size:.82rem;color:var(--muted);margin-bottom:8px}
footer{margin-top:52px;padding-top:20px;border-top:1px solid var(--border);font-size:.86rem;color:var(--muted);display:flex;justify-content:space-between;flex-wrap:wrap;gap:12px}
CSS

    case "$theme" in
        1)
            cat > "${web_root}/index.html" << HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${brand} — Digital Design &amp; Visual Systems</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header><div class="logo">${domain}</div><nav><a href="#work">Work</a><a href="#services">Services</a><a href="#contact">Contact</a></nav></header>
    <section class="hero">
      <h1>Independent studio crafting editorial interfaces and brand systems.</h1>
      <p>We partner with product teams and independent founders to design clear typography, responsive web layouts, and cohesive visual identities.</p>
    </section>
    <section id="work" class="grid">
      <article class="card"><div class="meta">Case Study · ${year}</div><h3>Nordic Editorial Grid</h3><p>Modular reading experience with custom variable typography and adaptive dark/light contrast tokens.</p></article>
      <article class="card"><div class="meta">Identity · ${year}</div><h3>Kinetix Audio Archive</h3><p>Minimalist catalog interface and acoustic hardware documentation portal.</p></article>
      <article class="card"><div class="meta">Product · ${year}</div><h3>Fieldnotes App</h3><p>Offline-first journaling workspace built around distraction-free writing and clean export.</p></article>
    </section>
    <footer id="contact"><span>© ${year} ${domain}</span><span>hello@${domain}</span></footer>
  </div>
</body>
</html>
HTML
            ;;
        2)
            cat > "${web_root}/index.html" << HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${brand} — Engineering &amp; Architecture Notes</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header><div class="logo">${brand} Notes</div><nav><a href="#articles">Articles</a><a href="#archive">Archive</a><a href="#about">About</a></nav></header>
    <section class="hero">
      <h1>Practical notes on distributed systems, storage engines, and clean tooling.</h1>
      <p>Occasional write-ups, benchmarks, and post-mortems collected at ${domain}.</p>
    </section>
    <section id="articles" class="grid">
      <article class="card"><div class="meta">14 min read</div><h3>Tuning PostgreSQL Checkpoints</h3><p>Balancing WAL write amplification against predictable tail latency under bursty workloads.</p></article>
      <article class="card"><div class="meta">9 min read</div><h3>Zero-Allocation Parsers in Rust</h3><p>Borrowing slices safely when decoding structured binary frames from disk.</p></article>
      <article class="card"><div class="meta">6 min read</div><h3>Reliable Cron &amp; Job Queues</h3><p>Idempotency keys, advisory locks, and graceful shutdown patterns for small services.</p></article>
    </section>
    <footer id="about"><span>Published on ${domain}</span><span>Updated ${year}</span></footer>
  </div>
</body>
</html>
HTML
            ;;
        3)
            cat > "${web_root}/index.html" << HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${brand} — Lightweight Team Planning</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header><div class="logo">${brand}</div><nav><a href="#features">Features</a><a href="#workflow">Workflow</a><a href="#faq">FAQ</a></nav></header>
    <section class="hero">
      <h1>Calm project tracking without bloated boards or endless notifications.</h1>
      <p>Keep weekly milestones, release checklists, and async updates in one readable workspace.</p>
    </section>
    <section id="features" class="grid">
      <article class="card"><h3>Focused Cycles</h3><p>Plan two-week iterations with clear owners and zero nested ticket clutter.</p></article>
      <article class="card"><h3>Plain-Text Exports</h3><p>Every roadmap and changelog entry stays portable in standard Markdown.</p></article>
      <article class="card"><h3>Private by Default</h3><p>Invite-only workspaces with granular read-only links for external stakeholders.</p></article>
    </section>
    <footer id="faq"><span>${domain}</span><span>contact@${domain}</span></footer>
  </div>
</body>
</html>
HTML
            ;;
        4)
            cat > "${web_root}/index.html" << HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${brand} — Visual Journal &amp; Essays</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header><div class="logo">${domain}</div><nav><a href="#stories">Stories</a><a href="#gear">Gear</a><a href="#info">Info</a></nav></header>
    <section class="hero">
      <h1>Field dispatches, monochrome photography, and slow travel essays.</h1>
      <p>A personal visual archive documenting coastal architecture, mountain trails, and daylight studies.</p>
    </section>
    <section id="stories" class="grid">
      <article class="card"><div class="meta">Series 01</div><h3>Morning Fog Over the Fjord</h3><p>Shot on 35mm medium-contrast film during late autumn coastal crossings.</p></article>
      <article class="card"><div class="meta">Series 02</div><h3>Concrete &amp; Winter Light</h3><p>Brutalist civic buildings photographed after fresh snowfall.</p></article>
      <article class="card"><div class="meta">Series 03</div><h3>Highland Rail Stations</h3><p>Quiet timber platforms along northern regional lines.</p></article>
    </section>
    <footer id="info"><span>© ${year} ${domain}</span><span>All rights reserved</span></footer>
  </div>
</body>
</html>
HTML
            ;;
        *)
            cat > "${web_root}/index.html" << HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>${domain} — Scheduled Update</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header><div class="logo">${domain}</div><nav><a href="#status">Status</a></nav></header>
    <section class="hero">
      <h1>Site refresh in progress.</h1>
      <p>We are updating our public pages and media archive. Full access will return shortly.</p>
    </section>
    <section id="status" class="grid">
      <article class="card"><h3>Public Pages</h3><p>New layout and updated portfolio entries are currently being staged.</p></article>
      <article class="card"><h3>Direct Contact</h3><p>For inquiries in the meantime, reach out at hello@${domain}.</p></article>
    </section>
    <footer><span>${domain}</span><span>© ${year}</span></footer>
  </div>
</body>
</html>
HTML
            ;;
    esac

    chmod 644 "${web_root}/index.html" "${web_root}/style.css" "${web_root}/favicon.svg" "${web_root}/robots.txt" 2>/dev/null || true
    echo -e "${C_GREEN} ✔ Сгенерирован случайный HTML5-лендинг (тема #${theme}) в ${web_root}${C_RESET}"
}

setup_selfsteal_decoy_content() {
    local domain="${1:-example.com}"
    local web_root="${2:-/var/www/selfsteal}"
    mkdir -p "$web_root"

    local has_existing="false"
    [ -s "${web_root}/index.html" ] && has_existing="true"

    local choice=""
    if [ "$has_existing" = "true" ]; then
        if ! smart_menu "Заглушка сайта (${domain} -> ${web_root})" "Обнаружен текущий index.html. Выберите вариант сайта-заглушки:" 16 "$WT_WIDTH" 4 "choice" \
            "1" " Сгенерировать случайный HTML5-лендинг (1 из 5 тем — без палевных слов)" \
            "2" " Вставить / отредактировать свой HTML в nano (удобно из ChatGPT/Claude/Gemini)" \
            "3" " Загрузить свой HTML или ZIP-архив (локальный путь или URL)" \
            "4" " Оставить текущий index.html без изменений"; then
            return 0
        fi
    else
        if ! smart_menu "Заглушка сайта (${domain} -> ${web_root})" "Выберите сайт-заглушку для Self-steal (можно сгенерировать в нейронке):" 15 "$WT_WIDTH" 3 "choice" \
            "1" " Сгенерировать случайный HTML5-лендинг (1 из 5 тем — рекомендуется)" \
            "2" " Вставить / написать свой HTML вручную через nano" \
            "3" " Загрузить готовый HTML или ZIP-архив (локальный путь или URL)"; then
            generate_random_selfsteal_html "$domain" "$web_root"
            return 0
        fi
    fi

    case "$choice" in
        1)
            generate_random_selfsteal_html "$domain" "$web_root"
            ;;
        2)
            if ! command -v nano >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nano >/dev/null 2>&1 || true
            fi
            if [ -s "${web_root}/index.html" ]; then
                if prompt_yn "Очистить текущий index.html перед вставкой нового кода?" "true"; then
                    : > "${web_root}/index.html"
                fi
            fi
            echo -e "${C_CYAN} Откроется nano (${web_root}/index.html). Вставьте HTML -> Ctrl+O -> Enter -> Ctrl+X.${C_RESET}"
            sleep 1
            nano "${web_root}/index.html"
            if [ ! -s "${web_root}/index.html" ]; then
                echo -e "${C_YELLOW} Файл пуст — генерирую случайный HTML5-лендинг по умолчанию.${C_RESET}"
                generate_random_selfsteal_html "$domain" "$web_root"
            else
                [ -f "${web_root}/robots.txt" ] || printf 'User-agent: *\nAllow: /\n' > "${web_root}/robots.txt"
                chmod 644 "${web_root}/index.html" "${web_root}/robots.txt" 2>/dev/null || true
                echo -e "${C_GREEN} ✔ Пользовательский HTML сохранён в ${web_root}/index.html.${C_RESET}"
            fi
            ;;
        3)
            local src_path=""
            prompt_default "Укажите путь к .html/.zip на сервере или прямой https:// URL:" "" src_path
            src_path=$(printf '%s' "$src_path" | tr -d '[:space:]')
            if [ -z "$src_path" ]; then
                generate_random_selfsteal_html "$domain" "$web_root"
                return 0
            fi
            local tmp_dl=""
            if [[ "$src_path" =~ ^https?:// ]]; then
                tmp_dl="/tmp/selfsteal_import_$(date +%s)"
                if ! curl -fsSL --max-time 20 "$src_path" -o "$tmp_dl"; then
                    echo -e "${C_RED} ✘ Не удалось скачать ${src_path}. Ставлю случайный лендинг.${C_RESET}"
                    rm -f "$tmp_dl"
                    generate_random_selfsteal_html "$domain" "$web_root"
                    return 0
                fi
                src_path="$tmp_dl"
            fi
            if [ -d "$src_path" ]; then
                cp -r "${src_path%/}/." "$web_root/" 2>/dev/null || true
            elif [[ "$src_path" == *.zip ]] || file -b "$src_path" 2>/dev/null | grep -qi "zip"; then
                if command -v unzip >/dev/null 2>&1; then
                    unzip -oq "$src_path" -d "$web_root" 2>/dev/null || true
                else
                    python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$src_path" "$web_root" 2>/dev/null || true
                fi
            elif [ -f "$src_path" ]; then
                cp "$src_path" "${web_root}/index.html"
            fi
            [ -n "$tmp_dl" ] && rm -f "$tmp_dl"
            if [ ! -s "${web_root}/index.html" ]; then
                echo -e "${C_YELLOW} ⚠ index.html не найден — ставлю случайный HTML5-лендинг.${C_RESET}"
                generate_random_selfsteal_html "$domain" "$web_root"
            else
                [ -f "${web_root}/robots.txt" ] || printf 'User-agent: *\nAllow: /\n' > "${web_root}/robots.txt"
                chmod -R u+rwX,go+rX,go-w "$web_root" 2>/dev/null || true
                echo -e "${C_GREEN} ✔ Сайт загружен в ${web_root}.${C_RESET}"
            fi
            ;;
        4)
            echo -e "${C_GREEN} ✔ Текущий ${web_root}/index.html сохранён без изменений.${C_RESET}"
            ;;
    esac
}

setup_self_steal_local_backend() {
    local domain="$1"
    local backend_port="${2:-8443}"
    echo -e "${C_BLUE} Подготовка локального HTTPS-сервера (Self-steal SNI) для домена ${domain} на 127.0.0.1:${backend_port}...${C_RESET}"

    if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
        echo -e "${C_BLUE} Установка nginx и certbot...${C_RESET}"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx certbot >/dev/null 2>&1 || {
            echo -e "${C_RED} Ошибка: Не удалось установить nginx и certbot.${C_RESET}"
            return 1
        }
    fi

    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qw "active"; then
        silent_run ufw allow 80/tcp comment 'LetEncrypt HTTP-01 Challenge'
    fi

    local cert_dir="/etc/letsencrypt/live/${domain}"
    if [[ ! -f "${cert_dir}/fullchain.pem" || ! -f "${cert_dir}/privkey.pem" ]]; then
        echo -e "${C_BLUE} Выпуск бесплатного TLS-сертификата Let's Encrypt для ${domain}...${C_RESET}"
        mkdir -p /var/www/html
        if ss -tulpn 2>/dev/null | grep -qE ':80\b'; then
            certbot certonly --webroot -w /var/www/html -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email || return 1
        else
            certbot certonly --standalone -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email || return 1
        fi
    fi

    setup_selfsteal_decoy_content "$domain" "/var/www/selfsteal"

    local ngx_ver h2_param=" http2" h2_dir=""
    ngx_ver=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
    if [ -n "$ngx_ver" ] && [ "$(printf '%s\n1.25.1\n' "$ngx_ver" | sort -V | head -n 1)" = "1.25.1" ]; then
        h2_param=""
        h2_dir=$'\n    http2 on;'
    fi

    cat > /etc/nginx/conf.d/xray-selfsteal.conf <<NGINX
server {
    listen 127.0.0.1:${backend_port} ssl${h2_param};${h2_dir}
    server_name ${domain};

    ssl_certificate /etc/letsencrypt/live/${domain}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${domain}/privkey.pem;
    ssl_protocols TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_tickets off;

    root /var/www/selfsteal;
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX

    # Убираем старые CDN-конфиги (bobarev-cf-stream.conf / bobarev-cf-ws.conf), занимавшие 443
    rm -f /etc/nginx/bobarev-cf-stream.conf /etc/nginx/conf.d/bobarev-cf-ws.conf
    sed -i '/bobarev-cf-stream\.conf/d' /etc/nginx/nginx.conf 2>/dev/null || true

    # Исключаем конфликт с портом 443 во всех конфигах nginx (sites-enabled и conf.d)
    local nf
    for nf in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [ -f "$nf" ] || continue
        [ "$nf" = "/etc/nginx/conf.d/xray-selfsteal.conf" ] && continue
        sed -i -E 's/^([[:space:]]*listen[[:space:]]+([^;]*:)?443\b)/# \1/g' "$nf" 2>/dev/null || true
    done

    mkdir -p /etc/systemd/system/nginx.service.d
    cat > /etc/systemd/system/nginx.service.d/99-bobarev-nofile.conf <<NGINX_LIM
[Service]
LimitNOFILE=512000
NGINX_LIM
    systemctl daemon-reload >/dev/null 2>&1 || true
    if nginx -t >/dev/null 2>&1 && systemctl enable --now nginx >/dev/null 2>&1 && systemctl restart nginx >/dev/null 2>&1; then
        echo -e "${C_GREEN} Локальный Self-steal SNI бэкенд активен на 127.0.0.1:${backend_port} (${domain}).${C_RESET}"
        return 0
    else
        echo -e "${C_RED} Ошибка запуска nginx для Self-steal SNI (порт 127.0.0.1:${backend_port}):${C_RESET}"
        nginx -t 2>&1 | tail -n 10 || true
        journalctl -u nginx -n 10 --no-pager 2>&1 || true
        return 1
    fi
}


# ==============================================================================
# АВТОНОМНЫЙ VLESS-REALITY (XTLS VISION) + CLOUDFLARE MASQUE (USQUE) +
# HYSTERIA 2

# ==============================================================================
is_usque_active() {
    systemctl is-active --quiet usque.service 2>/dev/null
}

ensure_ipv4_precedence_and_host_dns() {
    # 1. Сохраняем нативный равноправный Dual-Stack (IPv4 + IPv6) без
    # принудительного занижения IPv6 в /etc/gai.conf:
    # если ранее скрипт раскомментировал или добавлял precedence ::ffff:0:0/96
    # 100, возвращаем стандартное состояние.
    if [ -f /etc/gai.conf ]; then
        if [ "$(grep -vE '^[[:space:]]*(#|$)' /etc/gai.conf 2>/dev/null | wc -l)" -eq 1 ] && grep -qE '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100' /etc/gai.conf 2>/dev/null; then
            sed -i -E 's/^[[:space:]]*(precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+100)/#\1/' /etc/gai.conf 2>/dev/null || true
        fi
    fi

    # 2. Самоисцеление таблицы 52: если в таблице 52 висит default dev
    # tailscale0 (IPv4 или IPv6),
    # но трафик через него не проходит (выбран неактивный/свой ненастроенный
    # Exit Node или остались статические маршруты),
    # автоматически сбрасываем зависший exit-node и очищаем таблицу 52,
    # возвращая серверу интернет и DNS!
    if ip -4 route show table 52 default 2>/dev/null | grep -qE 'dev[[:space:]]+tailscale0' || ip -6 route show table 52 default 2>/dev/null | grep -qE 'dev[[:space:]]+tailscale0'; then
        if ! ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 && ! ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
            command -v tailscale >/dev/null 2>&1 && tailscale set --exit-node= 2>/dev/null || true
            while ip route del default dev tailscale0 table 52 2>/dev/null; do :; done
            while ip -6 route del default dev tailscale0 table 52 2>/dev/null; do :; done
            while ip -6 route del default dev tailscale0 table 52 metric 1024 2>/dev/null; do :; done
        fi
    fi

    # 2b. Если осталась старая служба bobarev-shell-dns.service от Mullvad, но
    # сам маршрут exit-node в таблице 52 не активен,
    # отключаем блокировщик WAN DNS, чтобы после перезагрузки не пропадал DNS
    # (search DOMAINS6 -> search .).
    local mullvad_route_active=false
    if ip -4 route show table 52 default 2>/dev/null | grep -qE '^default[[:space:]]+dev[[:space:]]+tailscale0([[:space:]]|$)'; then
        mullvad_route_active=true
    fi
    if [ "$mullvad_route_active" = false ]; then
        if systemctl is-enabled --quiet bobarev-shell-dns.service 2>/dev/null || [ -f /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf ]; then
            systemctl disable --now bobarev-shell-dns.service 2>/dev/null || true
            rm -f /etc/systemd/system/bobarev-shell-dns.service /etc/systemd/system/bobarev-dns-guard.service /usr/local/sbin/bobarev-universal-dns-guard /etc/systemd/resolved.conf.d /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf 2>/dev/null || true
        fi
    fi

    # 3. Универсальная страховка systemd-resolved (127.0.0.53) от потери
    # апстрим-DNS после reboot (Debian 12/13, Ubuntu, 4vps и др.)
    local wan_if
    wan_if=$(get_wan_if)
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        mkdir -p /etc/systemd/resolved.conf.d
        if [ ! -f /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf ]; then
            cat << 'RESOLVED_UNIV_EOF' > /etc/systemd/resolved.conf.d/99-bobarev-universal-dns.conf
[Resolve]
DNS=1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 2606:4700:4700::1111 2001:4860:4860::8888
FallbackDNS=9.9.9.9 149.112.112.112 77.88.8.1
Domains=~.
DNSStubListener=yes
Cache=yes
RESOLVED_UNIV_EOF
            chmod 644 /etc/systemd/resolved.conf.d/99-bobarev-universal-dns.conf 2>/dev/null || true
        fi
        # Если DNS сейчас не резолвит (например, сразу после reboot с пустым
        # search .), мгновенно перезапускаем и привязываем DNS к WAN
        if ! getent hosts cloudflare.com >/dev/null 2>&1 && ! getent hosts raw.githubusercontent.com >/dev/null 2>&1 && ! getent hosts ya.ru >/dev/null 2>&1; then
            systemctl restart systemd-resolved 2>/dev/null || true
            if [ -n "$wan_if" ] && command -v resolvectl >/dev/null 2>&1 && [ "$mullvad_route_active" = false ]; then
                resolvectl dns "$wan_if" 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 2>/dev/null || true
                resolvectl default-route "$wan_if" yes 2>/dev/null || true
                resolvectl flush-caches 2>/dev/null || true
            fi
        fi
    fi

    # 4. Страховка классического /etc/resolv.conf (включая серверы с Tailscale
    # MagicDNS 100.100.100.100 без systemd-resolved)
    if [ -f /etc/resolv.conf ] && ! grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
        if ! grep -qE '^[[:space:]]*nameserver[[:space:]]+(1\.1\.1\.1|8\.8\.8\.8|1\.0\.0\.1|77\.88\.8\.8)' /etc/resolv.conf 2>/dev/null; then
            {
                cat /etc/resolv.conf 2>/dev/null || true
                echo "nameserver 1.1.1.1"
                echo "nameserver 8.8.8.8"
                echo "nameserver 9.9.9.9"
            } > /etc/resolv.conf.bobarev.tmp && mv -f /etc/resolv.conf.bobarev.tmp /etc/resolv.conf 2>/dev/null || true
        fi
    fi

    # 5. Финальная самодиагностика: если в /etc/resolv.conf стоит 127.0.0.53,
    # но локальный стаб мёртв при живом пинге до DNS,
    # переключаем /etc/resolv.conf на прямые публичные DNS-резолверы (РФ +
    # мир).
    if grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
        if ! getent hosts cloudflare.com >/dev/null 2>&1 && ! getent hosts ya.ru >/dev/null 2>&1; then
            if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1 || ping -c 1 -W 2 9.9.9.9 >/dev/null 2>&1; then
                rm -f /etc/resolv.conf 2>/dev/null || true
                cat << 'DIRECT_RESOLV_EOF' > /etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 9.9.9.9
nameserver 1.0.0.1
options edns0 timeout:2 attempts:2
DIRECT_RESOLV_EOF
                chmod 644 /etc/resolv.conf 2>/dev/null || true
            fi
        fi
    fi
}

install_universal_dns_boot_guard() {
    ensure_ipv4_precedence_and_host_dns
    mkdir -p /usr/local/sbin
    cat << 'BOOT_GUARD_EOF' > /usr/local/sbin/bobarev-universal-dns-guard
#!/bin/bash
# Bobarev Shell v3.20.8 — Универсальный сторож DNS, IPv4-приоритета и
# защиты от зависшего Exit-Node при загрузке
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

get_wan_dev() {
    ip -4 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|wgcf|wg-cascade|warp|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || echo ""
}

# 1. Нативный Dual-Stack (IPv4 + IPv6): не перезаписываем приоритет
# протоколов в /etc/gai.conf
if [ -f /etc/gai.conf ]; then
    if [ "$(grep -vE '^[[:space:]]*(#|$)' /etc/gai.conf 2>/dev/null | wc -l)" -eq 1 ] && grep -qE '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100' /etc/gai.conf 2>/dev/null; then
        sed -i -E 's/^[[:space:]]*(precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+100)/#\1/' /etc/gai.conf 2>/dev/null || true
    fi
fi

# 2. Защита от «зависшего» или недоступного Tailscale Exit-Node после
# перезагрузки:
# если маршрут уходит в tailscale0, но пинг до 1.1.1.1 / 8.8.8.8 /
# 9.9.9.9 не проходит,
# и при этом на сервере НЕ включён строгий зафиксированный транзакционный
# режим Mullvad,
#    возвращаем прямой выход через WAN, чтобы сервер не терял связность.
if command -v tailscale >/dev/null 2>&1 && ip -4 route show table 52 default 2>/dev/null | grep -qE '^default[[:space:]]+dev[[:space:]]+tailscale0([[:space:]]|$)'; then
    if [ ! -f /var/lib/bobarev-shell-mullvad/config ] && [ ! -f /etc/bobarev-tailscale/exit-node ]; then
        if ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1 && ! ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1 && ! ping -c 1 -W 3 9.9.9.9 >/dev/null 2>&1; then
            tailscale set --exit-node= 2>/dev/null || true
        fi
    fi
fi

# 3. Очистка осиротевшего блокировщика DNS от Mullvad, если сам туннель
# Mullvad не активен
MULLVAD_ACTIVE=false
if [ -f /var/lib/bobarev-shell-mullvad/config ] && ip -4 route show table 52 default 2>/dev/null | grep -qE '^default[[:space:]]+dev[[:space:]]+tailscale0([[:space:]]|$)'; then
    MULLVAD_ACTIVE=true
fi
if [ "$MULLVAD_ACTIVE" = false ]; then
    if systemctl is-enabled --quiet bobarev-shell-dns.service 2>/dev/null || [ -f /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf ]; then
        systemctl disable --now bobarev-shell-dns.service 2>/dev/null || true
        rm -f /etc/systemd/system/bobarev-shell-dns.service /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf 2>/dev/null || true
    fi
fi

# 4. Конфигурация systemd-resolved с постоянным пулом DNS и FallbackDNS
# (Cloudflare + Google + Quad9 + Yandex для серверов в РФ и за рубежом)
WAN_IF=$(get_wan_dev)
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    mkdir -p /etc/systemd/resolved.conf.d
    if [ ! -f /etc/systemd/resolved.conf.d/90-bobarev-shell-mullvad.conf ]; then
        cat << 'EOF_RES' > /etc/systemd/resolved.conf.d/99-bobarev-universal-dns.conf
[Resolve]
DNS=1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 2606:4700:4700::1111 2001:4860:4860::8888
FallbackDNS=9.9.9.9 149.112.112.112 77.88.8.1
Domains=~.
DNSStubListener=yes
Cache=yes
EOF_RES
        chmod 644 /etc/systemd/resolved.conf.d/99-bobarev-universal-dns.conf 2>/dev/null || true
    fi
    systemctl restart systemd-resolved 2>/dev/null || true
    if [ -n "$WAN_IF" ] && command -v resolvectl >/dev/null 2>&1 && [ "$MULLVAD_ACTIVE" = false ]; then
        resolvectl dns "$WAN_IF" 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 2>/dev/null || true
        resolvectl default-route "$WAN_IF" yes 2>/dev/null || true
        resolvectl flush-caches 2>/dev/null || true
    fi
fi

# 5. Защита /etc/resolv.conf без systemd-resolved (в т.ч. при перезаписи
# Tailscale MagicDNS 100.100.100.100)
if [ -f /etc/resolv.conf ] && ! grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
    if ! grep -qE '^[[:space:]]*nameserver[[:space:]]+(1\.1\.1\.1|8\.8\.8\.8|1\.0\.0\.1|77\.88\.8\.8)' /etc/resolv.conf 2>/dev/null; then
        {
            cat /etc/resolv.conf 2>/dev/null || true
            echo "nameserver 1.1.1.1"
            echo "nameserver 8.8.8.8"
            echo "nameserver 9.9.9.9"
        } > /etc/resolv.conf.bobarev.tmp && mv -f /etc/resolv.conf.bobarev.tmp /etc/resolv.conf 2>/dev/null || true
    fi
fi

# 6. Аварийное переключение со стаба 127.0.0.53 на прямой
# /etc/resolv.conf, если после старта стаб не резолвит имена
sleep 1
if grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
    if ! getent hosts cloudflare.com >/dev/null 2>&1 && ! getent hosts raw.githubusercontent.com >/dev/null 2>&1 && ! getent hosts ya.ru >/dev/null 2>&1; then
        if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1 || ping -c 1 -W 2 9.9.9.9 >/dev/null 2>&1; then
            rm -f /etc/resolv.conf 2>/dev/null || true
            cat << 'EOF_DIRECT' > /etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 9.9.9.9
nameserver 1.0.0.1
options edns0 timeout:2 attempts:2
EOF_DIRECT
            chmod 644 /etc/resolv.conf 2>/dev/null || true
        fi
    fi
fi
exit 0
BOOT_GUARD_EOF
    chmod 755 /usr/local/sbin/bobarev-universal-dns-guard 2>/dev/null || true

    if command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]; then
        cat << 'BOOT_UNIT_EOF' > /etc/systemd/system/bobarev-dns-guard.service
[Unit]
Description=Bobarev Universal DNS & Post-Reboot Connectivity Guard
Wants=network-online.target
After=network-online.target systemd-resolved.service tailscaled.service NetworkManager.service systemd-networkd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bobarev-universal-dns-guard
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
BOOT_UNIT_EOF
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable bobarev-dns-guard.service >/dev/null 2>&1 || true
    fi
}

write_usque_systemd_unit() {
    local proxy_mode="${1:-l4-socks}"
    local mtu_val="${2:-1280}"
    local extra_flags="${3:-}"
    [ "$proxy_mode" != "socks" ] && proxy_mode="l4-socks"

    local dns_flags=""
    local mtu_flags=""
    if [ -x /usr/local/bin/usque ]; then
        local help_out=""
        help_out=$(/usr/local/bin/usque "$proxy_mode" --help 2>&1 || true)
        if printf '%s\n' "$help_out" | grep -qE -- '(^|[[:space:]])-d([,[:space:]]|$)|--dns'; then
            local has_wan_v6=""
            has_wan_v6=$(get_wan_global_ipv6)
            if [ -n "$has_wan_v6" ]; then
                dns_flags="-d 1.1.1.1 -d 1.0.0.1 -d 2606:4700:4700::1111 -d 2606:4700:4700::1001"
            else
                dns_flags="-d 1.1.1.1 -d 1.0.0.1"
            fi
        fi
        if [ "$proxy_mode" = "socks" ] && [ -n "$mtu_val" ] && printf '%s\n' "$help_out" | grep -qE -- '(^|[[:space:]])-m([,[:space:]]|$)|--mtu'; then
            mtu_flags="-m ${mtu_val}"
        fi
    fi

    cat << USQUE_SVC_EOF > /etc/systemd/system/usque.service
[Unit]
Description=Usque MASQUE Cloudflare WARP Proxy (${proxy_mode} on 127.0.0.1:1080)
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/etc/usque
Environment="GOMEMLIMIT=384MiB"
ExecStart=/usr/local/bin/usque ${proxy_mode} -b 127.0.0.1 -p 1080 ${mtu_flags} ${dns_flags} ${extra_flags} -c /etc/usque/config.json
Restart=always
RestartSec=3
LimitNOFILE=512000

[Install]
WantedBy=multi-user.target
USQUE_SVC_EOF
}

wait_for_usque_port() {
    local wait_i=0
    while [ "$wait_i" -lt 10 ]; do
        if ss -Hltn 2>/dev/null | awk '$4 ~ /:1080$/ {found=1} END{exit !found}'; then
            # Даем 1 секунду на завершение QUIC/MASQUE рукопожатия с Cloudflare после
            # открытия сокета
            sleep 1
            return 0
        fi
        sleep 1
        wait_i=$((wait_i + 1))
    done
    return 1
}

test_usque_large_payload() {
    # Проверяет готовность туннеля Usque на 127.0.0.1:1080 (с повтором при
    # старте QUIC-сессии)
    local try_i=0
    while [ "$try_i" -lt 2 ]; do
        if curl -4 -fsS --max-time 8 --socks5-hostname 127.0.0.1:1080 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 ||            curl -4 -fsS --max-time 8 --socks5-hostname 127.0.0.1:1080 https://ifconfig.me >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        try_i=$((try_i + 1))
    done
    return 1
}

write_usque_scan_helper() {
    cat << 'PY_SCAN_HELPER' > /usr/local/sbin/bobarev-usque-scan
#!/usr/bin/env python3
import json, subprocess, time, os, sys, socket, ipaddress
from concurrent.futures import ThreadPoolExecutor

quiet = ("--quiet" in sys.argv)
cfg_path = "/etc/usque/config.json"
if not os.path.exists(cfg_path) or not os.access("/usr/local/bin/usque", os.X_OK):
    sys.exit(1)

data = json.load(open(cfg_path))
cur_ip = data.get("endpoint_v4") or "162.159.198.2"

all_ips = [
    cur_ip,
    "162.159.199.1", "162.159.199.2",
    "162.159.198.2", "162.159.198.1",
    "162.159.197.1", "162.159.197.2",
    "188.114.96.1", "188.114.97.1",
    "162.159.192.1", "162.159.193.1", "162.159.195.1",
]

candidates = []
seen = set()
def add(ip, port, h2):
    k = (ip, port, h2)
    if k not in seen:
        seen.add(k)
        candidates.append(k)

# 1. Быстрая пачка для текущего IP (QUIC 1701/500/4500/443 + HTTP/2)
for port in [1701, 500, 4500, 443]:
    add(cur_ip, port, False)
add(cur_ip, 443, True)

# 2. HTTP/2 по основным шлюзам
for ip in ["162.159.198.2", "162.159.198.1", "162.159.197.1", "162.159.199.1", "188.114.96.1", "188.114.97.1"]:
    add(ip, 443, True)

# 3. Полный пул QUIC-портов по основным адресам Cloudflare MASQUE
for ip in all_ips:
    for port in [1701, 500, 4500, 443, 2408, 4443]:
        add(ip, port, False)

def tcp_reachable(ip, port, timeout=0.9):
    try:
        with socket.create_connection((ip, port), timeout=timeout):
            return True
    except OSError:
        return False

def probe_socks(local_port):
    r = subprocess.run(
        ["curl", "-4sS", "--max-time", "3", "--socks5-hostname", f"127.0.0.1:{local_port}", "https://1.1.1.1/cdn-cgi/trace"],
        capture_output=True, text=True
    )
    return ("warp=" in r.stdout or "ip=" in r.stdout)

def ui(msg):
    if not quiet:
        sys.stderr.write(msg)
        sys.stderr.flush()

batch_size = 6
base_port = 10820
winner = None
active_procs = []
tmp_files = []

def cleanup_batch():
    for p in active_procs:
        try:
            if p.poll() is None:
                p.terminate()
        except Exception:
            pass
    for p in active_procs:
        try:
            p.wait(timeout=1.5)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass
    active_procs.clear()
    for tf in tmp_files:
        try:
            if os.path.exists(tf):
                os.remove(tf)
        except Exception:
            pass
    tmp_files.clear()

def run_batches(items, label_prefix="Сканирование"):
    global winner
    total = len(items)
    checked = 0
    idx = 0
    while idx < total and winner is None:
        batch = []
        while idx < total and len(batch) < batch_size:
            ip, port, h2 = items[idx]
            idx += 1
            if h2 and not tcp_reachable(ip, port, 1.0):
                checked += 1
                ui(f"\r   {label_prefix}: [{checked}/{total}] пропуск {ip}:{port} (--http2 недоступен)...{' ' * 8}")
                continue
            batch.append((ip, port, h2))

        if not batch:
            continue

        batch_ips = ", ".join(dict.fromkeys(x[0] for x in batch[:3]))
        ui(f"\r   {label_prefix}: [{checked}/{total}] пачка ({batch_ips})...{' ' * 14}")

        slots = []
        for slot_i, (ip, port, h2) in enumerate(batch):
            lport = base_port + slot_i
            tcfg = f"/tmp/usque_scan_{slot_i}.json"
            d = dict(data)
            d["endpoint_v4"] = ip
            d["endpoint_h2_v4"] = ip
            with open(tcfg, "w") as f:
                json.dump(d, f)
            tmp_files.append(tcfg)
            cmd = ["/usr/local/bin/usque", "socks", "-c", tcfg, "-b", "127.0.0.1", "-p", str(lport), "-P", str(port)]
            if h2:
                cmd.append("--http2")
            p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            active_procs.append(p)
            slots.append((ip, port, h2, lport))

        time.sleep(2.3)
        with ThreadPoolExecutor(max_workers=len(slots)) as ex:
            results = list(ex.map(lambda s: probe_socks(s[3]), slots))

        checked += len(batch)
        for (ip, port, h2, _), ok in zip(slots, results):
            if ok:
                winner = (ip, port, h2)
                break
        cleanup_batch()

try:
    run_batches(candidates, "Сканирование")

    # 4. Резервная авторазведка /24 подсетей 162.159.198.0/24 и 162.159.199.0/24 для --http2 (443, 8443, 8095)
    if winner is None:
        ui(f"\r   Разведка /24 подсетей Cloudflare MASQUE для --http2...{' ' * 20}")
        subnet_ips = []
        for cidr in ("162.159.199.0/24", "162.159.198.0/24"):
            for host in ipaddress.IPv4Network(cidr).hosts():
                s_ip = str(host)
                if (s_ip, 443, True) not in seen:
                    subnet_ips.append(s_ip)
        h2_candidates = []
        for h2_port in (443, 8443, 8095):
            with ThreadPoolExecutor(max_workers=64) as ex:
                ok_flags = list(ex.map(lambda ip: tcp_reachable(ip, h2_port, 0.7), subnet_ips))
            found_ips = [ip for ip, ok in zip(subnet_ips, ok_flags) if ok][:12]
            for ip in found_ips:
                h2_candidates.append((ip, h2_port, True))
            if h2_candidates:
                break
        if h2_candidates:
            run_batches(h2_candidates, "Разведка /24 (--http2)")
finally:
    cleanup_batch()
    ui("\r" + " " * 78 + "\r")

if winner is not None:
    ip, port, h2 = winner
    data["endpoint_v4"] = ip
    data["endpoint_h2_v4"] = ip
    with open(cfg_path, "w") as f:
        json.dump(data, f, indent=2)
    os.chmod(cfg_path, 0o600)
    flags = []
    if h2:
        flags.append("--http2")
    if port != 443:
        flags.extend(["-P", str(port)])
    print(f"{ip}|{port}|{' '.join(flags)}")
    sys.exit(0)
sys.exit(1)
PY_SCAN_HELPER
    chmod 700 /usr/local/sbin/bobarev-usque-scan
}

scan_and_select_usque_endpoint() {
    [ ! -s /etc/usque/config.json ] && return 1
    [ ! -x /usr/local/bin/usque ] && return 1
    echo -e "${C_BLUE} Автосканирование рабочих MASQUE-эндпоинтов и режимов (--http2 / QUIC порты)...${C_RESET}"
    local was_tun_active="false"
    if systemctl is-active --quiet bobarev-usque-tun.service 2>/dev/null; then
        was_tun_active="true"
        systemctl stop bobarev-usque-tun.service 2>/dev/null || true
    fi
    write_usque_scan_helper
    touch /run/bobarev-usque-scan.lock 2>/dev/null || true
    local res=""
    res=$(/usr/local/sbin/bobarev-usque-scan || true)
    rm -f /run/bobarev-usque-scan.lock 2>/dev/null || true
    if [ -n "$res" ]; then
        local win_ip win_port win_flags
        win_ip=$(printf '%s' "$res" | cut -d'|' -f1)
        win_port=$(printf '%s' "$res" | cut -d'|' -f2)
        win_flags=$(printf '%s' "$res" | cut -d'|' -f3)
        USQUE_SCAN_FLAGS="$win_flags"
        echo -e "${C_GREEN} ✔ Найден рабочий MASQUE-эндпоинт: ${win_ip}:${win_port} (${win_flags:-QUIC})${C_RESET}"
        return 0
    fi
    [ "$was_tun_active" = "true" ] && systemctl start bobarev-usque-tun.service 2>/dev/null || true
    return 1
}
install_and_setup_usque() {
    # По умолчанию для NaiveProxy используем l4-socks (быстрый потоковый L4
    # TCP-прокси для IPv4 и IPv6,
    # рекомендованный автором Diniboy1123/usque для TCP-прокси без накладных
    # расходов и лимитов MTU gVisor)
    local proxy_mode="${1:-l4-socks}"
    local force_re_reg="${2:-false}"

    ensure_ipv4_precedence_and_host_dns

    echo -e "${C_BLUE} Проверка системных зависимостей (curl, jq, unzip)...${C_RESET}"
    export DEBIAN_FRONTEND=noninteractive
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
        silent_run apt-get update
        silent_run apt-get install -yq curl jq unzip
    fi

    local arch usque_search
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) usque_search="linux_amd64" ;;
        aarch64|arm64) usque_search="linux_arm64" ;;
        *)
            echo -e "${C_RED} Архитектура $arch не поддерживается бинарными сборками Usque.${C_RESET}"
            return 1
            ;;
    esac

    if [ ! -x /usr/local/bin/usque ] || [ "$force_re_reg" = "update_bin" ]; then
        echo -e "${C_BLUE} Поиск актуального релиза Usque ($usque_search) на GitHub...${C_RESET}"
        local usque_url=""
        usque_url=$(curl -fsSL --max-time 15 https://api.github.com/repos/Diniboy1123/usque/releases/latest 2>/dev/null             | jq -r --arg a "$usque_search" '.assets[] | select(.name | contains($a) and endswith(".zip")) | .browser_download_url' 2>/dev/null | head -n 1 || true)

        if [ -z "$usque_url" ] || [ "$usque_url" = "null" ]; then
            echo -e "${C_RED} Не удалось получить ссылку на релиз Usque с GitHub API.${C_RESET}"
            return 1
        fi

        echo -e "${C_BLUE} Загрузка и распаковка Usque...${C_RESET}"
        if ! curl -fsSL --max-time 60 -o /tmp/usque.zip "$usque_url"; then
            echo -e "${C_RED} Ошибка скачивания архива Usque.${C_RESET}"
            rm -f /tmp/usque.zip
            return 1
        fi
        unzip -o -q /tmp/usque.zip usque -d /usr/local/bin/
        chmod +x /usr/local/bin/usque
        rm -f /tmp/usque.zip
        echo -e "${C_GREEN} Клиент Usque установлен: $(/usr/local/bin/usque version 2>/dev/null || echo '/usr/local/bin/usque')${C_RESET}"
    fi

    mkdir -p /etc/usque
    chmod 700 /etc/usque

    if [ "$force_re_reg" = "true" ]; then
        silent_run systemctl stop usque.service
        rm -f /etc/usque/config.json
    fi

    if [ ! -s /etc/usque/config.json ]; then
        echo -e "${C_CYAN} Регистрация нового устройства в Cloudflare WARP (MASQUE)...${C_RESET}"
        echo -e "${C_BLUE} При запросе подтверждения условий Cloudflare (ToS) введите 'y' или нажмите Enter.${C_RESET}"
        (
            cd /etc/usque || exit 1
            if /usr/local/bin/usque register --help 2>&1 | grep -q -- "--accept-tos"; then
                timeout 20 /usr/local/bin/usque register --accept-tos -c /etc/usque/config.json || /usr/local/bin/usque register -c /etc/usque/config.json
            else
                printf 'y\n\n' | timeout 20 /usr/local/bin/usque register -c /etc/usque/config.json || /usr/local/bin/usque register -c /etc/usque/config.json
            fi
        )
        if [ ! -s /etc/usque/config.json ]; then
            echo -e "${C_RED} Ошибка: файл /etc/usque/config.json не был создан при регистрации.${C_RESET}"
            echo -e "${C_YELLOW} Если это сервер внутри РФ и регистрация блокируется ТСПУ, поднимайте Cloudflare MASQUE на Зарубежном Сервере 2 либо временно включите зарубежный Tailscale Exit-Node на время регистрации.${C_RESET}"
            return 1
        fi
        chmod 600 /etc/usque/config.json
        echo -e "${C_GREEN} Учетная запись Cloudflare MASQUE успешно зарегистрирована!${C_RESET}"
    fi

    [ "$proxy_mode" != "socks" ] && proxy_mode="l4-socks"

    echo -e "${C_BLUE} Настройка системной службы usque.service (режим: ${proxy_mode}, Dual-Stack IPv4/IPv6 на 127.0.0.1:1080)...${C_RESET}"
    write_usque_systemd_unit "$proxy_mode" "1280" ""

    safe_restart_systemd_service usque.service

    echo -e "${C_BLUE} Ожидание инициализации QUIC/MASQUE-туннеля на 127.0.0.1:1080...${C_RESET}"
    wait_for_usque_port || true

    if ! systemctl is-active --quiet usque.service; then
        echo -e "${C_RED} Служба usque.service не запустилась! Проверьте: journalctl -u usque -n 30${C_RESET}"
        return 1
    fi

    local extra_usque_flags=""
    if ! test_usque_large_payload; then
        USQUE_SCAN_FLAGS=""
        if scan_and_select_usque_endpoint; then
            extra_usque_flags="${USQUE_SCAN_FLAGS}"
            if printf '%s' "$extra_usque_flags" | grep -q -- "--http2"; then
                proxy_mode="socks"
            fi
            write_usque_systemd_unit "$proxy_mode" "1280" "$extra_usque_flags"
            systemctl daemon-reload
            systemctl restart usque.service
            wait_for_usque_port || true
        else
            local alt_mode="socks"
            [ "$proxy_mode" = "socks" ] && alt_mode="l4-socks"
            echo -e "${C_YELLOW} Переключение режима туннеля Usque на '${alt_mode}' (MTU 1280)...${C_RESET}"
            write_usque_systemd_unit "$alt_mode" "1280" ""
            systemctl daemon-reload
            systemctl restart usque.service
            wait_for_usque_port || true
            if test_usque_large_payload; then
                proxy_mode="$alt_mode"
            elif /usr/local/bin/usque socks --help 2>&1 | grep -q -- "--http2"; then
                echo -e "${C_YELLOW} Включаю фоллбэк MASQUE поверх TCP/HTTP2 (socks --http2)...${C_RESET}"
                proxy_mode="socks"
                extra_usque_flags="--http2"
                write_usque_systemd_unit "socks" "1280" "--http2"
                systemctl daemon-reload
                systemctl restart usque.service
                wait_for_usque_port || true
            fi
        fi
    fi

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^USQUE_MODE=/d;/^USQUE_EXTRA_FLAGS=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        {
            printf 'USQUE_MODE="%s"\n' "$proxy_mode"
            printf 'USQUE_EXTRA_FLAGS="%s"\n' "$extra_usque_flags"
        } >> /etc/default/bobarev-cascade
    fi

    return 0
}

verify_usque_masque_ip() {
    local use_tun=false tun_iface="usque0" tun_v4=""
    local -a curl_via=(--socks5-hostname 127.0.0.1:1080)
    if is_usque_tun_active; then
        use_tun=true
        tun_v4=$(ip -4 -o addr show dev usque0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
        curl_via=(--interface usque0)
        echo -e "${C_BLUE} Комплексная проверка цепочки: Xray / Exit Node -> L3-шлюз usque0 (mark 520 / table 208) -> CDN Cloudflare...${C_RESET}"
    else
        echo -e "${C_BLUE} Комплексная проверка цепочки: Xray VLESS-REALITY -> Usque MASQUE (127.0.0.1:1080) -> CDN Cloudflare...${C_RESET}"
    fi
    local cf_trace="" cf_ip="" cf_ip6="" cf_warp="" cf_loc="" dom_ip="" xray_pipe_ip="" page_code=""
    cf_trace=$(curl -4 -sS --max-time 10 "${curl_via[@]}" https://1.1.1.1/cdn-cgi/trace 2>/dev/null || curl -4 -sS --max-time 10 "${curl_via[@]}" https://cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if [ -n "$cf_trace" ]; then
        cf_ip=$(printf '%s
' "$cf_trace" | awk -F= '$1=="ip"{print $2;exit}')
        cf_warp=$(printf '%s
' "$cf_trace" | awk -F= '$1=="warp"{print $2;exit}')
        cf_loc=$(printf '%s
' "$cf_trace" | awk -F= '$1=="loc"{print $2;exit}')
    fi

    dom_ip=$(curl -4 -sS --max-time 10 "${curl_via[@]}" https://ifconfig.me 2>/dev/null | tr -d '[:space:]' || true)
    if [ -z "$dom_ip" ]; then
        dom_ip=$(curl -4 -sS --max-time 10 "${curl_via[@]}" https://icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)
    fi
    [ -z "$cf_ip" ] && cf_ip="$dom_ip"

    if [ -s /etc/usque/config.json ] && command -v jq >/dev/null 2>&1; then
        cf_ip6=$(jq -r '.ipv6 // empty' /etc/usque/config.json 2>/dev/null || true)
    fi

    if systemctl is-active --quiet bobarev-xray.service 2>/dev/null && ss -Hltn 2>/dev/null | awk '$4 ~ /:10808$/ {found=1} END{exit !found}'; then
        xray_pipe_ip=$(curl -4 -fsS --max-time 12 --socks5-hostname 127.0.0.1:10808 https://ifconfig.me 2>/dev/null | tr -d '[:space:]' || true)
        page_code=$(curl -4 -sSL --max-time 15 --socks5-hostname 127.0.0.1:10808 -o /dev/null -w "%{http_code}" https://www.google.com 2>/dev/null || true)
    else
        page_code=$(curl -4 -sSL --max-time 15 "${curl_via[@]}" -o /dev/null -w "%{http_code}" https://www.google.com 2>/dev/null || true)
    fi

    local wan_dev pub_ip pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
    pub_ip6=$(get_wan_global_ipv6)

    local exec_mode="l4-socks"
    if [ "$use_tun" = "true" ]; then
        exec_mode="nativetun L3 (usque0, MTU 1280, TCP+UDP)"
    elif [ -f /etc/systemd/system/usque.service ]; then
        if grep -q "usque socks" /etc/systemd/system/usque.service 2>/dev/null; then
            exec_mode="socks (Dual-Stack MTU 1280)"
        else
            exec_mode="l4-socks (Dual-Stack L4 TCP)"
        fi
    fi

    echo -e "   1) Прямые адреса вашего VPS (${wan_dev:-eth0}):    IPv4: ${C_BLUE}${pub_ip:-нет}${C_RESET} | IPv6: ${C_BLUE}${pub_ip6:-нет на ${wan_dev:-eth0}}${C_RESET} (Usque: ${C_CYAN}${exec_mode}${C_RESET})"
    if [ -n "$cf_ip" ]; then
        echo -e "   2) Выход через MASQUE (IPv4 + IPv6):  ${C_GREEN}${cf_ip}${C_RESET}${cf_ip6:+ | IPv6 туннеля: ${cf_ip6}} ${cf_loc:+(CDN: $cf_loc)}${cf_warp:+ | WARP: $cf_warp}"
    else
        echo -e "   2) Выход через MASQUE (IPv4 + IPv6):  ${C_YELLOW}Не удалось получить ответ от 1.1.1.1${C_RESET}"
    fi

    local via_label="Usque SOCKS5"
    [ "$use_tun" = "true" ] && via_label="L3-шлюз usque0"
    if [ -n "$dom_ip" ]; then
        echo -e "   3) Резолв доменов через ${via_label}: ${C_GREEN}✔ Работает (ifconfig.me -> ${dom_ip})${C_RESET}"
    else
        echo -e "   3) Резолв доменов через ${via_label}: ${C_YELLOW}⚠ Домены не резолвятся${C_RESET}"
    fi

    if [ -n "$xray_pipe_ip" ]; then
        echo -e "   4) Маршрутизация Xray -> MASQUE:      ${C_GREEN}✔ УСПЕШНО (TCP -> Usque ${xray_pipe_ip}, UDP DNS -> Direct)${C_RESET}"
    elif systemctl is-active --quiet bobarev-xray.service 2>/dev/null; then
        echo -e "   4) Служба Xray VLESS-REALITY:         ${C_GREEN}✔ Активна (слушает порт ${XRAY_PORT:-443}/tcp)${C_RESET}"
    fi

    if [ "$page_code" = "200" ] || [ "$page_code" = "301" ] || [ "$page_code" = "302" ]; then
        echo -e "   5) Тест открытия сайтов (google.com): ${C_GREEN}✔ УСПЕШНО (HTTP ${page_code})${C_RESET}"
    else
        echo -e "   5) Тест открытия сайтов (google.com): ${C_YELLOW}⚠ Ответ HTTP ${page_code:-timeout}${C_RESET}"
    fi

    if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
        echo -e "   6) Приоритетное соединение Tailscale: ${C_GREEN}✔ Активно и полностью сохранено${C_RESET}"
    fi
}

enable_masque_for_existing_vless() {
    local proxy_mode="${1:-l4-socks}"
    local force_re_reg="${2:-false}"
    local tun_already_active=false
    if is_usque_tun_active && [ "$force_re_reg" != "true" ]; then
        tun_already_active=true
    fi

    if [ "$tun_already_active" = "true" ]; then
        if ! scan_and_warn_occupied_ports_interactive "Пункт 2 — Автономный VLESS-REALITY (+ L3-шлюз usque0)" "usque|xray" "10808/tcp"; then
            return 1
        fi
    else
        if ! scan_and_warn_occupied_ports_interactive "Пункт 2 — Автономный VLESS-REALITY (+ Cloudflare MASQUE)" "usque|xray" "1080/tcp" "10808/tcp"; then
            return 1
        fi
    fi

    ensure_ipv4_precedence_and_host_dns
    enable_routing_optimizations || true

    if [ "$tun_already_active" = "true" ]; then
        echo -e "${C_GREEN} ✔ Обнаружен активный L3-шлюз usque0 — дублирующий SOCKS5 (:1080) не запускается, Xray пойдёт через mark 520.${C_RESET}"
    else
        if ! install_and_setup_usque "$proxy_mode" "$force_re_reg"; then
            return 1
        fi
    fi
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        proxy_mode="${USQUE_MODE:-$proxy_mode}"
    fi

    apply_naive_tcp_tuning_profile "balanced"

    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        sed -i '/^VLESS_OUT_MODE=/d;/^NAIVE_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d;/^USQUE_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        {
            printf 'VLESS_OUT_MODE="masque"
'
            printf 'FOREIGN_EXIT_MODE="warp"
'
            printf 'USQUE_MODE=%q
' "$proxy_mode"
        } >> /etc/default/bobarev-cascade

        if [ -n "${XRAY_UUID:-}" ] && [ -n "${XRAY_PRIV:-}" ]; then
            local cur_dest="${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}"
            render_xray_server_config "${XRAY_PORT:-443}" "$XRAY_UUID" "$XRAY_PRIV" "${XRAY_SHORT_ID:-}" "${XRAY_SNI:-www.microsoft.com}" "masque" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "$cur_dest"
            write_xray_service
            systemctl restart bobarev-xray.service || true
        fi
        if systemctl is-active --quiet hysteria-server.service 2>/dev/null && [ -n "${HYSTERIA_PASS:-}" ]; then
            render_hysteria_server_config "${HYSTERIA_PORT:-443}" "$HYSTERIA_PASS" "warp"
            systemctl restart hysteria-server.service || true
        fi
    fi

    if [ "$tun_already_active" = "true" ]; then
        echo -e "${C_GREEN} Выход VLESS-REALITY переключен на L3-шлюз Cloudflare MASQUE (TCP+UDP -> usque0 / mark 520 -> CDN Cloudflare).${C_RESET}"
    else
        echo -e "${C_GREEN} Выход VLESS-REALITY переключен на Cloudflare MASQUE (TCP -> Usque :1080 -> CDN Cloudflare, UDP DNS -> Direct).${C_RESET}"
    fi
    verify_usque_masque_ip
    return 0
}

disable_usque_masque_routing() {
    echo -e "${C_BLUE} Отключение Cloudflare MASQUE (Usque) и перевод VLESS-REALITY на прямой выход с VPS...${C_RESET}"
    silent_run systemctl stop usque.service
    silent_run systemctl disable usque.service

    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        sed -i '/^VLESS_OUT_MODE=/d;/^NAIVE_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        {
            printf 'VLESS_OUT_MODE="direct"
'
            printf 'FOREIGN_EXIT_MODE="direct"
'
        } >> /etc/default/bobarev-cascade

        if [ -n "${XRAY_UUID:-}" ] && [ -n "${XRAY_PRIV:-}" ]; then
            local cur_dest="${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}"
            render_xray_server_config "${XRAY_PORT:-443}" "$XRAY_UUID" "$XRAY_PRIV" "${XRAY_SHORT_ID:-}" "${XRAY_SNI:-www.microsoft.com}" "direct" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "$cur_dest"
            systemctl restart bobarev-xray.service || true
        fi
        if systemctl is-active --quiet hysteria-server.service 2>/dev/null && [ -n "${HYSTERIA_PASS:-}" ]; then
            render_hysteria_server_config "${HYSTERIA_PORT:-443}" "$HYSTERIA_PASS" "direct"
            systemctl restart hysteria-server.service || true
        fi
    fi
    echo -e "${C_GREEN} Служба Usque остановлена. VLESS-REALITY переведен на прямой выход с этого VPS.${C_RESET}"
}

switch_standalone_vless_exit_mode_interactive() {
    local cur_out="direct" cur_usque_mode="l4-socks"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_out="${VLESS_OUT_MODE:-direct}"
        cur_usque_mode="${USQUE_MODE:-l4-socks}"
    fi
    local cur_desc="Чистый IP самого VPS (Direct Dual-Stack IPv4+IPv6)"
    [ "$cur_out" = "masque" ] && cur_desc="Cloudflare MASQUE (Usque ${cur_usque_mode} -> CDN Cloudflare)"
    [ "$cur_out" = "wg0" ] && cur_desc="Внешний туннель WireGuard (wg0 Dual-Gateway)"

    local m_choice=""
    if ! smart_menu "Выбор выхода в интернет на автономном сервере" "
Текущий выход: ${cur_desc}

Выберите, как выпускать трафик клиентов VLESS-XHTTP с этого сервера (ключи и ссылки в Shadowrocket не меняются):" 19 "$WT_WIDTH" 4 "m_choice" \
        "1" " Чистый IP самого VPS (Напрямую — максимальная скорость, Dual-Stack IPv4+IPv6)" \
        "2" " Через Cloudflare MASQUE L3 (usque0 TUN — TCP + UDP через Cloudflare, рекомендуется)" \
        "3" " Через Cloudflare MASQUE L4 (Usque 127.0.0.1:1080 SOCKS5 — только TCP через Cloudflare)" \
        "4" " Через внешний туннель WireGuard (wg0 — свой или сторонний VPN-конфиг)"; then
        return 0
    fi

    ensure_or_init_global_vless_inbound_interactive "Пункт 1 — Автономный сервер: VLESS-XHTTP" || return 1
    load_global_vless_credentials || true

    case "$m_choice" in
        1)
            if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                disable_hybrid_wg_routing
            fi
            if is_usque_tun_active; then
                disable_usque_nativetun_gateway
            fi
            disable_usque_masque_routing
            render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "direct" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
            if [ -s /etc/xray/vless_users.list ]; then
                rebuild_xray_inbound_clients
            fi
            write_xray_service
            safe_restart_systemd_service bobarev-xray.service
            mkdir -p /etc/default
            touch /etc/default/bobarev-cascade
            sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'CASCADE_ROLE="standalone_vless"\nVLESS_OUT_MODE="direct"\nFOREIGN_EXIT_MODE="direct"\n' >> /etc/default/bobarev-cascade
            echo -e "${C_GREEN} ✔ Выход автономного сервера переключен на чистый IP самого VPS (Direct Dual-Stack)!${C_RESET}"
            ;;
        2)
            if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                disable_hybrid_wg_routing
            fi
            mkdir -p /etc/default
            touch /etc/default/bobarev-cascade
            sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d;/^USQUE_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'CASCADE_ROLE="standalone_vless"\nVLESS_OUT_MODE="masque"\nFOREIGN_EXIT_MODE="warp"\nUSQUE_MODE="l3-tun"\n' >> /etc/default/bobarev-cascade
            save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH"
            setup_usque_nativetun_gateway || return 1
            render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "masque" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
            if [ -s /etc/xray/vless_users.list ]; then
                rebuild_xray_inbound_clients
            fi
            write_xray_service
            safe_restart_systemd_service bobarev-xray.service
            echo -e "${C_GREEN} ✔ Выход автономного сервера переключен на Cloudflare MASQUE L3 (usque0 / mark 520)!${C_RESET}"
            ;;
        3)
            if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                disable_hybrid_wg_routing
            fi
            if is_usque_tun_active; then
                disable_usque_nativetun_gateway
            fi
            mkdir -p /etc/default
            touch /etc/default/bobarev-cascade
            sed -i '/^CASCADE_ROLE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'CASCADE_ROLE="standalone_vless"\n' >> /etc/default/bobarev-cascade
            save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH"
            enable_masque_for_existing_vless "l4-socks" "false" || return 1
            if [ -s /etc/xray/vless_users.list ]; then
                rebuild_xray_inbound_clients
                safe_restart_systemd_service bobarev-xray.service
            fi
            ;;
        4)
            if is_usque_tun_active; then
                disable_usque_nativetun_gateway
            fi
            silent_run systemctl stop usque.service 2>/dev/null || true
            silent_run systemctl disable usque.service 2>/dev/null || true
            if setup_hybrid_wg_routing; then
                render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "wg0" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
                if [ -s /etc/xray/vless_users.list ]; then
                    rebuild_xray_inbound_clients
                fi
                write_xray_service
                safe_restart_systemd_service bobarev-xray.service
                mkdir -p /etc/default
                touch /etc/default/bobarev-cascade
                sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
                printf 'CASCADE_ROLE="standalone_vless"\nVLESS_OUT_MODE="wg0"\n' >> /etc/default/bobarev-cascade
            fi
            ;;
    esac
}

sync_xray_masque_after_usque_change() {
    [ -f /etc/default/bobarev-cascade ] || return 0
    local vless_out="" cur_uuid="" cur_priv="" cur_port="" cur_sid="" cur_sni="" cur_xpath="" cur_dest=""
    # shellcheck disable=SC1091
    source /etc/default/bobarev-cascade
    vless_out="${VLESS_OUT_MODE:-}"
    [ "$vless_out" = "masque" ] || return 0
    cur_uuid="${XRAY_UUID:-}"
    cur_priv="${XRAY_PRIV:-}"
    [ -n "$cur_uuid" ] && [ -n "$cur_priv" ] || return 0
    cur_port="${XRAY_PORT:-443}"
    cur_sid="${XRAY_SHORT_ID:-}"
    cur_sni="${XRAY_SNI:-www.microsoft.com}"
    cur_xpath="${XRAY_XHTTP_PATH:-/xhttp-stream}"
    cur_dest="${XRAY_REALITY_DEST:-${cur_sni}:443}"

    if is_usque_tun_active; then
        render_xray_server_config "$cur_port" "$cur_uuid" "$cur_priv" "$cur_sid" "$cur_sni" "masque" "$cur_xpath" "$cur_dest"
        systemctl restart bobarev-xray.service 2>/dev/null || true
        echo -e "${C_GREEN} ✔ Конфигурация Xray (VLESS) автоматически переключена на L3-шлюз usque0 (mark 520).${C_RESET}"
    elif is_usque_active; then
        render_xray_server_config "$cur_port" "$cur_uuid" "$cur_priv" "$cur_sid" "$cur_sni" "masque" "$cur_xpath" "$cur_dest"
        systemctl restart bobarev-xray.service 2>/dev/null || true
        echo -e "${C_GREEN} ✔ Конфигурация Xray (VLESS) автоматически переключена на SOCKS5 Usque (127.0.0.1:1080).${C_RESET}"
    else
        sed -i '/^VLESS_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        printf 'VLESS_OUT_MODE="direct"
FOREIGN_EXIT_MODE="direct"
' >> /etc/default/bobarev-cascade
        render_xray_server_config "$cur_port" "$cur_uuid" "$cur_priv" "$cur_sid" "$cur_sni" "direct" "$cur_xpath" "$cur_dest"
        systemctl restart bobarev-xray.service 2>/dev/null || true
        echo -e "${C_YELLOW} ⚠ Оба режима Usque остановлены — Xray (VLESS) автоматически переведён на прямой выход (direct), чтобы трафик не завис.${C_RESET}"
    fi
}

is_usque_tun_active() {
    systemctl is-active --quiet bobarev-usque-tun.service 2>/dev/null && ip link show usque0 >/dev/null 2>&1
}

disable_usque_nativetun_gateway() {
    systemctl disable --now bobarev-usque-watchdog.timer 2>/dev/null || true
    systemctl stop bobarev-usque-watchdog.service 2>/dev/null || true
    systemctl disable --now bobarev-usque-tun.service 2>/dev/null || true
    rm -f /etc/systemd/system/bobarev-usque-tun.service \
          /etc/systemd/system/bobarev-usque-watchdog.service \
          /etc/systemd/system/bobarev-usque-watchdog.timer \
          /usr/local/sbin/bobarev-usque-watchdog \
          /usr/local/bin/bobarev-usque-tun-up.sh \
          /usr/local/bin/bobarev-usque-tun-down.sh
    ip -4 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
ip -4 rule del priority 108 2>/dev/null || true
ip -4 rule del priority 111 2>/dev/null || true
ip -4 rule del priority 113 2>/dev/null || true
    ip -6 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
    ip -6 rule del priority 111 2>/dev/null || true
    ip -4 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
    ip -6 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
    ip -4 route flush table 208 2>/dev/null || true
    ip -6 route flush table 208 2>/dev/null || true
    if iptables -w 5 -L BR2_FWD >/dev/null 2>&1; then
    for lif in $(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1); do
        while iptables -w 5 -D BR2_FWD -i "$lif" -o usque0 -j ACCEPT 2>/dev/null; do :; done
    done
fi
nft delete table inet bobarev_usque_tun 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
}

setup_usque_nativetun_gateway() {
    echo -e "${C_CYAN} === СИСТЕМНЫЙ L3-ШЛЮЗ CLOUDFLARE MASQUE (usque0 TUN + TABLE 208) ===${C_RESET}\n"
    if [ ! -x /usr/local/bin/usque ] || [ ! -s /etc/usque/config.json ]; then
        echo -e "${C_BLUE} Установка и регистрация Usque (Cloudflare WARP MASQUE)...${C_RESET}"
        install_and_setup_usque "l4-socks" "false" || return 1
    fi
    if systemctl is-active --quiet usque.service 2>/dev/null; then
        silent_run systemctl stop usque.service
        silent_run systemctl disable usque.service
    fi
    local saved_uflags="" rescan_uflags="false"
    [ -f /etc/default/bobarev-cascade ] && saved_uflags=$(awk -F= '$1=="USQUE_EXTRA_FLAGS"{gsub(/["\047]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
    if [ -n "$saved_uflags" ]; then
        if prompt_yn "Найден сохранённый MASQUE-эндпоинт (${saved_uflags}). Выполнить повторный автоскан портов/режимов (QUIC / --http2)?" "false"; then
            rescan_uflags="true"
        fi
    fi
    if [ -z "$saved_uflags" ] || [ "$rescan_uflags" = "true" ]; then
        USQUE_SCAN_FLAGS=""
        if scan_and_select_usque_endpoint; then
            saved_uflags="${USQUE_SCAN_FLAGS}"
            mkdir -p /etc/default
            touch /etc/default/bobarev-cascade
            sed -i '/^USQUE_EXTRA_FLAGS=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'USQUE_EXTRA_FLAGS="%s"\n' "$saved_uflags" >> /etc/default/bobarev-cascade
        fi
    fi
    if ! command -v nft >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        echo -e "${C_BLUE} Установка недостающих пакетов (nftables, iproute2, curl)...${C_RESET}"
        apt-get -o Acquire::ForceIPv4=true update -qq >/dev/null 2>&1 || true
        apt-get -o Acquire::ForceIPv4=true install -y -qq nftables iproute2 curl >/dev/null 2>&1 || true
    fi

    local wan_if wan_ip4 lan_ifs="" route_lan="false"
    wan_if=$(get_wan_if)
    wan_ip4=$(ip -4 -o addr show dev "$wan_if" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    if [ -f /etc/bobarev-router-v2/config ]; then
        lan_ifs=$(bash -c 'source /etc/bobarev-router-v2/config 2>/dev/null; printf "%s" "${LANS[*]:-${LAN:-}}"' 2>/dev/null || true)
    fi
    if [ -n "$lan_ifs" ]; then
        if prompt_yn "Направлять также трафик LAN-клиентов (${lan_ifs}, например Google Wi-Fi) через Cloudflare MASQUE (usque0)?
(Локальные подсети 192.168.0.0/16 и доступ к роутеру останутся в main)" "false"; then
            route_lan="true"
        fi
    fi

    cat << EOF > /usr/local/bin/bobarev-usque-tun-up.sh
#!/bin/bash
set -euo pipefail
WAN_IF="${wan_if}"
WAN_IP4="${wan_ip4}"
ROUTE_LAN="${route_lan}"
LAN_IFS="${lan_ifs}"
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
USQUE_V4="\${USQUE_IPV4:-}"
USQUE_V6="\${USQUE_IPV6:-}"
if [ -z "\$USQUE_V4" ] && [ -s /etc/usque/config.json ]; then
    USQUE_V4=\$(python3 -c "import json; d=json.load(open('/etc/usque/config.json')); print(d.get('ipv4',''))" 2>/dev/null || true)
fi
if [ -z "\$USQUE_V6" ] && [ -s /etc/usque/config.json ]; then
    USQUE_V6=\$(python3 -c "import json; d=json.load(open('/etc/usque/config.json')); print(d.get('ipv6',''))" 2>/dev/null || true)
fi
ip link set dev usque0 mtu 1280 up 2>/dev/null || true
if [ -n "\$USQUE_V4" ] && ! ip -4 addr show dev usque0 2>/dev/null | grep -q "\$USQUE_V4"; then
    ip -4 addr add "\$USQUE_V4/32" dev usque0 2>/dev/null || true
fi
if [ -n "\$USQUE_V6" ] && ! ip -6 addr show dev usque0 2>/dev/null | grep -q "\$USQUE_V6"; then
    ip -6 addr add "\$USQUE_V6/128" dev usque0 2>/dev/null || true
fi
# Не допускаем перезаписи default-маршрута в main, чтобы SSH и Tailscale P2P не отвалились
ip -4 route del default dev usque0 table main 2>/dev/null || true
ip -6 route del default dev usque0 table main 2>/dev/null || true

ip -4 route replace default dev usque0 table 208
if ip -6 addr show dev usque0 scope global 2>/dev/null | grep -q .; then
    ip -6 route replace default dev usque0 table 208 2>/dev/null || true
fi

if [ -n "\$WAN_IP4" ]; then
    ip -4 rule del from "\$WAN_IP4" lookup main priority 100 2>/dev/null || true
    ip -4 rule add from "\$WAN_IP4" lookup main priority 100
fi
ip -4 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
ip -4 rule add iif tailscale0 lookup 208 priority 110
if [ -n "\$USQUE_V4" ]; then
    ip -4 rule del from "\$USQUE_V4/32" lookup 208 priority 111 2>/dev/null || true
    ip -4 rule add from "\$USQUE_V4/32" lookup 208 priority 111
fi
ip -6 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
ip -6 rule del priority 111 2>/dev/null || true
ip -6 rule add iif tailscale0 lookup 208 priority 110 2>/dev/null || true
if [ -n "\$USQUE_V6" ]; then
    ip -6 rule del from "\$USQUE_V6/128" lookup 208 priority 111 2>/dev/null || true
    ip -6 rule add from "\$USQUE_V6/128" lookup 208 priority 111 2>/dev/null || true
fi
ip -4 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
ip -4 rule add fwmark 0x208/0x208 lookup 208 priority 112
ip -4 rule del priority 108 2>/dev/null || true
ip -4 rule del priority 113 2>/dev/null || true
if [ "\${ROUTE_LAN}" = "true" ] && [ -n "\${LAN_IFS}" ]; then
    for net in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 100.64.0.0/10; do
        ip -4 rule add to "\$net" lookup main priority 108 2>/dev/null || true
    done
    for lif in \${LAN_IFS}; do
        ip -4 rule add iif "\$lif" lookup 208 priority 113 2>/dev/null || true
        if iptables -w 5 -L BR2_FWD >/dev/null 2>&1; then
            iptables -w 5 -C BR2_FWD -i "\$lif" -o usque0 -j ACCEPT 2>/dev/null || iptables -w 5 -I BR2_FWD 1 -i "\$lif" -o usque0 -j ACCEPT 2>/dev/null || true
        fi
    done
fi
ip -6 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
ip -6 rule add fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true

nft delete table inet bobarev_usque_tun 2>/dev/null || true
nft add table inet bobarev_usque_tun
nft add chain inet bobarev_usque_tun forward '{ type filter hook forward priority mangle; policy accept; }'
nft add rule inet bobarev_usque_tun forward oifname "usque0" tcp flags syn / syn,rst tcp option maxseg size set 1220
nft add rule inet bobarev_usque_tun forward iifname "usque0" tcp flags syn / syn,rst tcp option maxseg size set 1220
nft add chain inet bobarev_usque_tun postrouting '{ type nat hook postrouting priority srcnat; policy accept; }'
nft add rule inet bobarev_usque_tun postrouting oifname "usque0" masquerade
EOF
    chmod 755 /usr/local/bin/bobarev-usque-tun-up.sh

    cat << 'EOF' > /usr/local/bin/bobarev-usque-tun-down.sh
#!/bin/bash
ip -4 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
ip -6 rule del iif tailscale0 lookup 208 priority 110 2>/dev/null || true
ip -6 rule del priority 111 2>/dev/null || true
ip -4 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
ip -6 rule del fwmark 0x208/0x208 lookup 208 priority 112 2>/dev/null || true
ip -4 route flush table 208 2>/dev/null || true
ip -6 route flush table 208 2>/dev/null || true
nft delete table inet bobarev_usque_tun 2>/dev/null || true
EOF
    chmod 755 /usr/local/bin/bobarev-usque-tun-down.sh

    local tun_extra=""
    if [ -n "$saved_uflags" ]; then
        tun_extra="$saved_uflags"
    fi
    if /usr/local/bin/usque nativetun --help 2>&1 | grep -q -- "--always-reconnect"; then
        tun_extra="${tun_extra} --always-reconnect"
    fi

    cat << EOF > /etc/systemd/system/bobarev-usque-tun.service
[Unit]
Description=Bobarev Cloudflare MASQUE Native TUN Gateway (usque0)
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/usque -c /etc/usque/config.json nativetun -n usque0 -m 1280 --no-iproute2 ${tun_extra} --on-connect /usr/local/bin/bobarev-usque-tun-up.sh --on-disconnect /usr/local/bin/bobarev-usque-tun-down.sh
ExecStartPost=/bin/bash -c 'for i in \$(seq 1 15); do ip link show usque0 >/dev/null 2>&1 && break; sleep 1; done; /usr/local/bin/bobarev-usque-tun-up.sh'
ExecStopPost=/usr/local/bin/bobarev-usque-tun-down.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    write_usque_scan_helper
    cat << 'WD_SCRIPT' > /usr/local/sbin/bobarev-usque-watchdog
#!/bin/bash
set -u
systemctl is-active --quiet bobarev-usque-tun.service 2>/dev/null || exit 0
[ -f /run/bobarev-usque-scan.lock ] && exit 0

FAIL_FILE="/run/bobarev-usque-fails"
if curl -4 -sS --max-time 6 --interface usque0 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | grep -q 'warp=' || \
   curl -4 -sS --max-time 6 --interface usque0 https://ifconfig.me >/dev/null 2>&1; then
    rm -f "$FAIL_FILE"
    exit 0
fi

fails=0
[ -r "$FAIL_FILE" ] && fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
[[ "$fails" =~ ^[0-9]+$ ]] || fails=0
fails=$((fails + 1))
echo "$fails" > "$FAIL_FILE"
[ "$fails" -lt 3 ] && exit 0

rm -f "$FAIL_FILE"
logger -t bobarev-usque-watchdog "usque0 failed 3 consecutive checks; rescanning MASQUE endpoints..."
touch /run/bobarev-usque-scan.lock
systemctl stop bobarev-usque-tun.service 2>/dev/null || true

res=$(/usr/local/sbin/bobarev-usque-scan --quiet || true)
if [ -n "$res" ] && [ -f /etc/systemd/system/bobarev-usque-tun.service ]; then
    win_ip=$(printf '%s' "$res" | cut -d'|' -f1)
    win_port=$(printf '%s' "$res" | cut -d'|' -f2)
    win_flags=$(printf '%s' "$res" | cut -d'|' -f3)
    mkdir -p /etc/default
    touch /etc/default/bobarev-cascade
    sed -i '/^USQUE_EXTRA_FLAGS=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    printf 'USQUE_EXTRA_FLAGS="%s"\n' "$win_flags" >> /etc/default/bobarev-cascade
    tun_extra="$win_flags"
    if /usr/local/bin/usque nativetun --help 2>&1 | grep -q -- "--always-reconnect"; then
        tun_extra="${tun_extra} --always-reconnect"
    fi
    sed -i "s|^ExecStart=.*|ExecStart=/usr/local/bin/usque -c /etc/usque/config.json nativetun -n usque0 -m 1280 --no-iproute2 ${tun_extra} --on-connect /usr/local/bin/bobarev-usque-tun-up.sh --on-disconnect /usr/local/bin/bobarev-usque-tun-down.sh|" /etc/systemd/system/bobarev-usque-tun.service
    systemctl daemon-reload
    logger -t bobarev-usque-watchdog "switched MASQUE endpoint to ${win_ip}:${win_port} (${win_flags:-QUIC})"
fi

rm -f /run/bobarev-usque-scan.lock
systemctl start bobarev-usque-tun.service 2>/dev/null || true
if systemctl is-enabled --quiet bobarev-router-v2.service 2>/dev/null; then
    systemctl restart bobarev-router-v2.service 2>/dev/null || true
fi
WD_SCRIPT
    chmod 700 /usr/local/sbin/bobarev-usque-watchdog

    cat << 'WD_UNIT' > /etc/systemd/system/bobarev-usque-watchdog.service
[Unit]
Description=Bobarev Usque MASQUE Health Watchdog
After=network-online.target bobarev-usque-tun.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bobarev-usque-watchdog
WD_UNIT

    cat << 'WD_TIMER' > /etc/systemd/system/bobarev-usque-watchdog.timer
[Unit]
Description=Run Bobarev Usque Watchdog every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
WD_TIMER

    systemctl daemon-reload
    systemctl enable --now bobarev-usque-tun.service
    systemctl enable --now bobarev-usque-watchdog.timer >/dev/null 2>&1 || true
    sleep 3

    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        silent_run ufw route allow in on tailscale0 out on usque0 comment 'Tailscale to usque0 MASQUE'
        silent_run ufw route allow in on usque0 out on tailscale0 comment 'usque0 MASQUE to Tailscale'
        if [ "$route_lan" = "true" ] && [ -n "$lan_ifs" ]; then
            for lif in $lan_ifs; do
                silent_run ufw route allow in on "$lif" out on usque0 comment "LAN ${lif} to usque0 MASQUE"
                silent_run ufw route allow in on usque0 out on "$lif" comment "usque0 MASQUE to LAN ${lif}"
            done
        fi
    fi

    if is_usque_tun_active; then
        echo -e "${C_GREEN} ✔ Интерфейс usque0 поднят и готов как L3-шлюз (таблица 208 + NAT + TCPMSS 1220)!${C_RESET}"
        echo -e "${C_BLUE} Проверка выхода через Cloudflare (--interface usque0):${C_RESET}"
        local tun_v4="" tun_v6=""
        tun_v4=$(ip -4 -o addr show dev usque0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
        tun_v6=$(ip -6 -o addr show dev usque0 scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
        curl --interface "${tun_v4:-usque0}" -4 -s --max-time 8 https://1.1.1.1/cdn-cgi/trace | grep -E '^(ip|loc|colo|warp)=' || true
        if [ -n "$tun_v6" ]; then
            echo -e "${C_BLUE} Проверка IPv6 через usque0 (${tun_v6}):${C_RESET}"
            curl --interface "$tun_v6" -6 -s --max-time 8 https://[2606:4700:4700::1111]/cdn-cgi/trace | grep -E '^(ip|loc|colo|warp)=' || true
        fi
        sync_xray_masque_after_usque_change
        if command -v tailscale &>/dev/null && tailscale status >/dev/null 2>&1; then
            echo -e "${C_YELLOW} Если этот VPS используется как Tailscale Exit Node (3 -> 2 -> 1), весь трафик клиентов Tailscale автоматически пойдёт через usque0 (IP Cloudflare).${C_RESET}"
        fi
    else
        echo -e "${C_RED} Не удалось поднять bobarev-usque-tun.service. Проверьте журнал:${C_RESET}"
        journalctl -u bobarev-usque-tun -n 15 --no-pager || true
    fi
}

update_and_rescan_usque_masque() {
    echo -e "${C_CYAN} === ОБНОВЛЕНИЕ USQUE И ПЕРЕСКАНИРОВАНИЕ MASQUE-ЭНДПОИНТОВ ===${C_RESET}\n"
    if [ -x /usr/local/bin/usque ]; then
        echo -e "${C_BLUE} Текущая версия: $(/usr/local/bin/usque version 2>/dev/null || echo 'установлен')${C_RESET}"
    fi

    local was_tun=false was_socks=false cur_mode="l4-socks"
    is_usque_tun_active && was_tun=true
    is_usque_active && was_socks=true
    if [ -f /etc/default/bobarev-cascade ]; then
        cur_mode=$(awk -F= '$1=="USQUE_MODE"{gsub(/["\047]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || echo "l4-socks")
        [ -z "$cur_mode" ] && cur_mode="l4-socks"
    fi

    if prompt_yn "Обновить бинарник /usr/local/bin/usque до последнего релиза с GitHub (конфиг /etc/usque/config.json сохранится)?" "true"; then
        local arch usque_search usque_url=""
        arch=$(uname -m)
        case "$arch" in
            x86_64|amd64) usque_search="linux_amd64" ;;
            aarch64|arm64) usque_search="linux_arm64" ;;
            *) usque_search="" ;;
        esac
        if [ -n "$usque_search" ]; then
            usque_url=$(curl -fsSL --max-time 15 https://api.github.com/repos/Diniboy1123/usque/releases/latest 2>/dev/null | jq -r --arg a "$usque_search" '.assets[] | select(.name | contains($a) and endswith(".zip")) | .browser_download_url' 2>/dev/null | head -n 1 || true)
            if [ -n "$usque_url" ] && [ "$usque_url" != "null" ] && curl -fsSL --max-time 60 -o /tmp/usque.zip "$usque_url"; then
                [ "$was_tun" = "true" ] && systemctl stop bobarev-usque-tun.service 2>/dev/null || true
                [ "$was_socks" = "true" ] && systemctl stop usque.service 2>/dev/null || true
                unzip -o -q /tmp/usque.zip usque -d /usr/local/bin/
                chmod +x /usr/local/bin/usque
                rm -f /tmp/usque.zip
                echo -e "${C_GREEN} ✔ Usque обновлён: $(/usr/local/bin/usque version 2>/dev/null || echo '/usr/local/bin/usque')${C_RESET}"
            else
                rm -f /tmp/usque.zip
                echo -e "${C_YELLOW} ⚠ Не удалось скачать обновление Usque с GitHub, используем текущий бинарник.${C_RESET}"
            fi
        fi
    fi

    if [ -s /etc/usque/config.json ] && [ -x /usr/local/bin/usque ]; then
        USQUE_SCAN_FLAGS=""
        if scan_and_select_usque_endpoint; then
            mkdir -p /etc/default
            touch /etc/default/bobarev-cascade
            sed -i '/^USQUE_EXTRA_FLAGS=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'USQUE_EXTRA_FLAGS="%s"\n' "$USQUE_SCAN_FLAGS" >> /etc/default/bobarev-cascade
            if [ "$was_tun" = "true" ] && [ -f /etc/systemd/system/bobarev-usque-tun.service ]; then
                local tun_extra="$USQUE_SCAN_FLAGS"
                if /usr/local/bin/usque nativetun --help 2>&1 | grep -q -- "--always-reconnect"; then
                    tun_extra="${tun_extra} --always-reconnect"
                fi
                sed -i "s|^ExecStart=.*|ExecStart=/usr/local/bin/usque -c /etc/usque/config.json nativetun -n usque0 -m 1280 --no-iproute2 ${tun_extra} --on-connect /usr/local/bin/bobarev-usque-tun-up.sh --on-disconnect /usr/local/bin/bobarev-usque-tun-down.sh|" /etc/systemd/system/bobarev-usque-tun.service
                systemctl daemon-reload
                systemctl restart bobarev-usque-tun.service
                sleep 3
                verify_usque_masque_ip
            elif [ "$was_socks" = "true" ]; then
                install_and_setup_usque "$cur_mode" "false" || true
            fi
        else
            echo -e "${C_YELLOW} ⚠ Рабочий MASQUE-эндпоинт не найден при сканировании.${C_RESET}"
            [ "$was_tun" = "true" ] && systemctl start bobarev-usque-tun.service 2>/dev/null || true
            [ "$was_socks" = "true" ] && systemctl start usque.service 2>/dev/null || true
        fi
    fi
}

manage_standalone_masque_submenu() {
    while true; do
        local cur_usque_mode="l4-socks"
        local usque_srv_state="остановлен"
        local usque_tun_state="отключён"
        if [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            cur_usque_mode="${USQUE_MODE:-l4-socks}"
        fi
        if is_usque_active; then
            usque_srv_state="активен на 127.0.0.1:1080 (${cur_usque_mode})"
        elif [ -f /etc/usque/config.json ]; then
            usque_srv_state="зарегистрирован, остановлен (${cur_usque_mode})"
        fi
        if is_usque_tun_active; then
            usque_tun_state="АКТИВЕН (usque0 -> таблица 208)"
        fi

        local mq_choice=""
        if ! smart_menu "Шлюз Cloudflare MASQUE (Usque L3 usque0 + SOCKS5 :1080)" "
SOCKS5 Usque (:1080): ${usque_srv_state}
L3-шлюз (usque0 TUN): ${usque_tun_state}

Выберите действие (SSH и Tailscale P2P не затрагиваются):" 23 "$WT_WIDTH" 8 "mq_choice" \
            "1" " Поднять системный L3-шлюз usque0 (для Tailscale Exit Node / таблицы 208)" \
            "2" " Поднять только SOCKS5-прокси Usque (127.0.0.1:1080) + автосканер эндпоинтов" \
            "3" " Переключить режим SOCKS5: l4-socks <-> socks (MTU 1280 / --http2)" \
            "4" " Перерегистрировать устройство Cloudflare WARP (/etc/usque/config.json)" \
            "5" " Диагностика Cloudflare MASQUE (внешний IP, warp=on, тест прокси)" \
            "6" " Отключить системный L3-шлюз (usque0 TUN) / остановить Usque" \
            "7" " Обновить бинарник Usque и пересканировать MASQUE-эндпоинты" \
            "0" " Назад" || [ "$mq_choice" = "0" ]; then
            break
        fi

        clear
        case "$mq_choice" in
            1)
                setup_usque_nativetun_gateway || true
                pause_enter
                ;;
            2)
                install_and_setup_usque "${cur_usque_mode:-l4-socks}" "false" || true
                pause_enter
                ;;
            3)
                local next_mode="socks"
                [ "${cur_usque_mode:-l4-socks}" = "socks" ] && next_mode="l4-socks"
                if prompt_yn "Переключить режим прокси Usque с '${cur_usque_mode:-l4-socks}' на '${next_mode}'?

• l4-socks — быстрый потоковый L4 TCP-прокси
• socks — полный стек gVisor (поддерживает --http2 фоллбэк)" "true"; then
                    install_and_setup_usque "$next_mode" "false" || true
                fi
                pause_enter
                ;;
            4)
                if prompt_yn "Перерегистрировать новое устройство в Cloudflare WARP (создать свежий /etc/usque/config.json)?" "false"; then
                    install_and_setup_usque "${cur_usque_mode:-l4-socks}" "true" || true
                fi
                pause_enter
                ;;
            5)
                verify_usque_masque_ip
                pause_enter
                ;;
            6)
                if prompt_yn "Отключить системный L3-шлюз Cloudflare MASQUE (usque0 TUN)?" "true"; then
                    disable_usque_nativetun_gateway
                    echo -e "${C_GREEN} ✔ Системный L3-шлюз usque0 отключён, правила таблицы 208 очищены.${C_RESET}"
                fi
                if is_usque_active && prompt_yn "Остановить также SOCKS5-прокси usque.service (127.0.0.1:1080)?" "false"; then
                    silent_run systemctl stop usque.service
                    silent_run systemctl disable usque.service
                    echo -e "${C_GREEN} ✔ Служба usque.service остановлена.${C_RESET}"
                fi
                sync_xray_masque_after_usque_change
                pause_enter
                ;;
            7)
                update_and_rescan_usque_masque
                pause_enter
                ;;
        esac
    done
}

setup_standalone_vless_wizard() {
    echo -e "${C_CYAN} === НАСТРОЙКА АВТОНОМНОГО СЕРВЕРА: VLESS-XHTTP (SplitHTTP + REALITY) ===${C_RESET}"
    ensure_or_init_global_vless_inbound_interactive "Пункт 1 — Автономный сервер: VLESS-XHTTP" || return 0
    local x_port="$XRAY_PORT"
    local x_sni="$XRAY_SNI"
    local x_dest="$XRAY_REALITY_DEST"

    local out_choice=""
    if ! smart_menu "Выбор режима выхода в интернет (Автономный сервер)" "
Как выпускать трафик с этого сервера в интернет?
(Вы сможете переключать этот режим в любой момент в Пункте 2 без смены ключей VLESS):" 19 "$WT_WIDTH" 4 "out_choice" \
        "1" " Чистый IP самого VPS (Напрямую — максимальная скорость, Dual-Stack IPv4+IPv6)" \
        "2" " Через Cloudflare MASQUE L3 (usque0 TUN — TCP + UDP через Cloudflare, рекомендуется)" \
        "3" " Через Cloudflare MASQUE L4 (Usque 127.0.0.1:1080 SOCKS5 — только TCP через Cloudflare)" \
        "4" " Через внешний туннель WireGuard (wg0 — свой или сторонний VPN-конфиг)"; then
        return 0
    fi

    local enable_hy2_backup=false enable_hy2_hop="false" enable_hy2_obfs="false"
    if prompt_yn "Включить дополнительно резервный скоростной протокол Hysteria 2 (QUIC) на UDP-порту ${x_port}/udp?
(VLESS-XHTTP работает на ${x_port}/tcp, а Hysteria 2 на ${x_port}/udp — они не мешают друг другу!)" "true"; then
        enable_hy2_backup=true
        if prompt_yn "Включить Port Hopping для Hysteria 2 (прыжки по UDP-портам 20000-50000 -> ${x_port})?" "true"; then
            enable_hy2_hop="true"
        fi
        if prompt_yn "Включить обфускацию Salamander (только если провайдер полностью режет QUIC)?" "false"; then
            enable_hy2_obfs="true"
        fi
    fi

    ensure_ipv4_precedence_and_host_dns
    enable_routing_optimizations || true
    apply_naive_tcp_tuning_profile "balanced"
    install_universal_dns_boot_guard >/dev/null 2>&1 || true

    local target_out_mode="direct"
    local target_foreign_mode="direct"
    local target_usque_mode="l4-socks"

    if [ "$out_choice" = "2" ]; then
        if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
            disable_hybrid_wg_routing
        fi
        if ! setup_usque_nativetun_gateway; then
            echo -e "${C_RED} Не удалось подготовить L3-шлюз usque0 (Cloudflare MASQUE).${C_RESET}"
            return 1
        fi
        target_usque_mode="l3-tun"
        target_out_mode="masque"
        target_foreign_mode="warp"
    elif [ "$out_choice" = "3" ]; then
        if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
            disable_hybrid_wg_routing
        fi
        if is_usque_tun_active; then
            disable_usque_nativetun_gateway
        fi
        if ! install_and_setup_usque "$target_usque_mode" "false"; then
            echo -e "${C_RED} Не удалось подготовить службу Usque (Cloudflare MASQUE).${C_RESET}"
            return 1
        fi
        if [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            target_usque_mode="${USQUE_MODE:-$target_usque_mode}"
        fi
        target_out_mode="masque"
        target_foreign_mode="warp"
    elif [ "$out_choice" = "4" ]; then
        if is_usque_tun_active; then
            disable_usque_nativetun_gateway
        fi
        silent_run systemctl stop usque.service 2>/dev/null || true
        silent_run systemctl disable usque.service 2>/dev/null || true
        if ! setup_hybrid_wg_routing; then
            echo -e "${C_RED} Настройка туннеля WireGuard (wg0) отменена или завершилась с ошибкой.${C_RESET}"
            return 1
        fi
        target_out_mode="wg0"
        target_foreign_mode="direct"
    else
        if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
            disable_hybrid_wg_routing
        fi
        if is_usque_tun_active; then
            disable_usque_nativetun_gateway
        fi
        silent_run systemctl stop usque.service 2>/dev/null || true
        silent_run systemctl disable usque.service 2>/dev/null || true
        target_out_mode="direct"
        target_foreign_mode="direct"
    fi

    load_global_vless_credentials || true
    render_xray_server_config "$x_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_SHORT_ID" "$x_sni" "$target_out_mode" "$GEN_X_PATH" "$x_dest"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service
    sleep 1

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray не запустилась! Подробный лог ошибки:${C_RESET}"
        journalctl -u bobarev-xray.service -n 20 --no-pager -l || true
        return 1
    fi

    local h_pass="" cert_pin="" h_obfs=""
    if [ "$enable_hy2_backup" = true ]; then
        if ensure_hysteria_installed; then
            h_pass=$(openssl rand -hex 16)
            [ "$enable_hy2_obfs" = "true" ] && h_obfs=$(openssl rand -hex 16)
            local hy_out="direct"
            [ "$target_out_mode" = "masque" ] && hy_out="warp"
            render_hysteria_server_config "$x_port" "$h_pass" "$hy_out" "$h_obfs"
            apply_hysteria_port_hopping "$x_port" "$enable_hy2_hop"
            cat << 'SVC_EOF' > /etc/systemd/system/hysteria-server.service
[Unit]
Description=Bobarev Shell Hysteria 2 Server
After=network.target network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Nice=-10
LimitNOFILE=1048576
ExecStart=/usr/local/bin/hysteria server --config /etc/hysteria/config.yaml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC_EOF
            safe_restart_systemd_service hysteria-server.service
            if [ -s /etc/hysteria/server.crt ]; then
                cert_pin=$(openssl x509 -noout -fingerprint -sha256 -in /etc/hysteria/server.crt 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]' || true)
            fi
        fi
    fi

    local pub_ip pub_ip6
    pub_ip=$(get_wan_public_ipv4)
    pub_ip6=$(get_wan_global_ipv6)

    mkdir -p /etc/default
    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="standalone_vless"
VLESS_OUT_MODE="${target_out_mode}"
FOREIGN_EXIT_MODE="${target_foreign_mode}"
USQUE_MODE="${target_usque_mode}"
XRAY_PORT="${x_port}"
XRAY_UUID="${GEN_X_UUID}"
XRAY_PRIV="${GEN_X_PRIV}"
XRAY_PUB="${GEN_X_PUB}"
XRAY_SHORT_ID="${GEN_X_SHORT_ID}"
XRAY_SNI="${x_sni}"
XRAY_REALITY_DEST="${x_dest}"
XRAY_XHTTP_PATH="${GEN_X_PATH:-/xhttp-stream}"
XRAY_SEC_MODE="${XRAY_SEC_MODE:-reality}"
HYSTERIA_PORT="${x_port}"
HYSTERIA_PASS="${h_pass}"
HYSTERIA_CERT_PIN="${cert_pin}"
HYSTERIA_HOP="${enable_hy2_hop}"
HYSTERIA_OBFS="${h_obfs}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
EOF
    chmod 600 /etc/default/bobarev-cascade
    save_global_vless_credentials "$x_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_PUB" "$GEN_X_SHORT_ID" "$x_sni" "$x_dest" "${GEN_X_PATH:-/xhttp-stream}" "${XRAY_SEC_MODE:-reality}"

    if command -v ufw >/dev/null 2>&1; then
        ufw insert 1 allow "${x_port}/tcp" comment 'VLESS REALITY XHTTP' >/dev/null 2>&1 || ufw allow "${x_port}/tcp" comment 'VLESS REALITY XHTTP' >/dev/null 2>&1 || true
        if [ "$enable_hy2_backup" = true ]; then
            ufw insert 1 allow "${x_port}/udp" comment 'Hysteria 2 QUIC UDP' >/dev/null 2>&1 || ufw allow "${x_port}/udp" comment 'Hysteria 2 QUIC UDP' >/dev/null 2>&1 || true
        fi
        silent_run ufw reload
    fi

    echo ""
    echo -e "${C_GREEN} === АВТОНОМНЫЙ СЕРВЕР VLESS-XHTTP (Выход: ${target_out_mode}) УСПЕШНО ЗАПУЩЕН! ===${C_RESET}"
    if [ "$target_out_mode" = "masque" ]; then
        verify_usque_masque_ip
        echo ""
    fi
    print_vless_shadowrocket_links
}

setup_standalone_vless_unified() {
    while true; do
        MODULE_CANCELED=false
        local c_state="Не активен"
        local cur_out="direct"
        local cur_usque_mode="l4-socks"

        if systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            if [ "${CASCADE_ROLE:-}" = "standalone_vless" ] || [ "${CASCADE_ROLE:-}" = "standalone_naive" ]; then
                cur_out="${VLESS_OUT_MODE:-${NAIVE_OUT_MODE:-direct}}"
                cur_usque_mode="${USQUE_MODE:-l4-socks}"
                local out_human="Чистый IP VPS (Direct)"
                if [ "$cur_out" = "masque" ] && is_usque_active; then
                    out_human="Cloudflare MASQUE [${cur_usque_mode}]"
                elif [ "$cur_out" = "masque" ]; then
                    out_human="Cloudflare MASQUE (служба usque остановлена)"
                elif [ "$cur_out" = "wg0" ] || systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                    out_human="WireGuard wg0 (Dual-Gateway)"
                fi
                local hy2_badge=""
                systemctl is-active --quiet hysteria-server.service 2>/dev/null && hy2_badge=" + Hysteria2 UDP"
                c_state="Активен (VLESS-XHTTP :${XRAY_PORT:-443}/tcp${hy2_badge} | Выход: ${out_human})"
            fi
        fi

        local sc_choice=""
        if ! smart_menu "Автономный сервер: VLESS-XHTTP (Чистый IP / Cloudflare MASQUE / WireGuard wg0)" "
Статус: $c_state
Глобальная учетная запись VLESS-XHTTP сохраняется при любом переключении режима выхода (приоритетный Tailscale на сервере не затрагивается):" 20 "$WT_WIDTH" 7 "sc_choice" \
            "1" " Настроить автономный сервер: VLESS-XHTTP (+ опционально Hysteria 2 UDP)" \
            "2" " Выбрать выход в интернет: Чистый IP VPS / Cloudflare MASQUE / WireGuard (wg0)" \
            "3" " Подключить или сменить внешний конфиг WireGuard (wg0) БЕЗ смены ключей VLESS" \
            "4" " Управление глобальными ключами VLESS-XHTTP, Path и SNI" \
            "5" " Показать ссылки для Shadowrocket" \
            "6" " Остановить и отключить службы автономного сервера" \
            "0" " Вернуться в главное меню" || [ "$sc_choice" = "0" ]; then
            break
        fi

        clear
        case "$sc_choice" in
            1)
                setup_standalone_vless_wizard || true
                pause_enter
                ;;
            2)
                switch_standalone_vless_exit_mode_interactive || true
                pause_enter
                ;;
            3)
                ensure_or_init_global_vless_inbound_interactive "Пункт 1 — Автономный сервер: VLESS-XHTTP (+ WireGuard wg0)" || { pause_enter; continue; }
                silent_run systemctl stop usque.service 2>/dev/null || true
                silent_run systemctl disable usque.service 2>/dev/null || true
                if setup_hybrid_wg_routing; then
                    load_global_vless_credentials || true
                    render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "wg0" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
                    if [ -s /etc/xray/vless_users.list ]; then
                        rebuild_xray_inbound_clients
                    fi
                    write_xray_service
                    safe_restart_systemd_service bobarev-xray.service
                    mkdir -p /etc/default
                    touch /etc/default/bobarev-cascade
                    sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
                    printf 'CASCADE_ROLE="standalone_vless"\nVLESS_OUT_MODE="wg0"\n' >> /etc/default/bobarev-cascade
                fi
                pause_enter
                ;;
            4)
                manage_vless_users_menu
                ;;
            5)
                print_vless_shadowrocket_links
                pause_enter
                ;;
            6)
                if prompt_yn "Остановить и отключить службы автономного сервера (VLESS-XHTTP, Hysteria 2, Cloudflare MASQUE и туннель wg0)?" "false"; then
                    if systemctl is-active --quiet wg-quick@wg0 2>/dev/null || [ -f /etc/wireguard/wg0.conf ]; then
                        disable_hybrid_wg_routing
                    fi
                    silent_run systemctl stop bobarev-xray.service hysteria-server.service usque.service
                    silent_run systemctl disable bobarev-xray.service hysteria-server.service usque.service
                    rm -f /etc/systemd/system/usque.service /etc/xray/config.json /etc/default/bobarev-cascade
                    if [ -d /etc/usque ] && prompt_yn "Удалить также зарегистрированный профиль WARP (/etc/usque/config.json)?" "false"; then
                        rm -rf /etc/usque
                    fi
                    silent_run systemctl daemon-reload
                    echo -e "${C_GREEN} Службы автономного сервера полностью остановлены и отключены.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

setup_standalone_vless_wg() {
    setup_standalone_vless_unified "$@"
}

setup_standalone_vless_masque() {
    setup_standalone_vless_unified "$@"
}

setup_standalone_naive() {
    setup_standalone_vless_unified "$@"
}

setup_standalone_naive_masque() {
    setup_standalone_vless_unified "$@"
}

# ==============================================================================
# СЦЕНАРИЙ 2 -> 5: ЗАРУБЕЖНЫЙ VPS ЗА CLOUDFLARE CDN (ОРАНЖЕВОЕ ОБЛАКО)
# VLESS-XHTTP + NGINX SELF-STEAL (TLS 1.3 / H2 / grpc_pass) -> DIRECT /
# MASQUE / WG0
# ==============================================================================
CF_ACTIVE_SSL_CERT=""
CF_ACTIVE_SSL_KEY=""
CF_ACTIVE_CERT_MODE="origin_ca"

open_cloudflare_cdn_ufw_ports() {
    local extra_port="${1:-8443}"
    if command -v ufw >/dev/null 2>&1; then
        echo -e "${C_BLUE} Открытие портов Cloudflare CDN (80/tcp, 443/tcp, 2053/tcp, ${extra_port}/tcp) в UFW...${C_RESET}"
        ufw allow 80/tcp comment 'Cloudflare ACME HTTP-01' >/dev/null 2>&1 || true
        ufw allow 443/tcp comment 'Cloudflare HTTPS VLESS-XHTTP' >/dev/null 2>&1 || true
        ufw allow 2053/tcp comment 'Cloudflare Alt HTTPS' >/dev/null 2>&1 || true
        if [ -n "$extra_port" ] && [ "$extra_port" != "443" ] && [ "$extra_port" != "2053" ]; then
            ufw allow "${extra_port}/tcp" comment 'VLESS Direct REALITY' >/dev/null 2>&1 || true
        fi
        ufw reload >/dev/null 2>&1 || true
        echo -e "${C_GREEN} ✔ Порты 80/tcp, 443/tcp, 2053/tcp и ${extra_port}/tcp открыты в UFW.${C_RESET}"
    fi
}

apply_cloudflare_only_ufw_port() {
    local cf_port="${1:-443}"
    local enable_lock="${2:-false}"
    command -v ufw >/dev/null 2>&1 || return 0

    local rule_nums=""
    rule_nums=$(ufw status numbered 2>/dev/null | awk -v p="$cf_port" '/CF-Only/ && $0 ~ p { print }' | sed -n 's/^\[[[:space:]]*\([0-9][0-9]*\)\].*/\1/p' | sort -rn || true)
    if [ -n "$rule_nums" ]; then
        local rn
        for rn in $rule_nums; do
            yes | ufw delete "$rn" >/dev/null 2>&1 || true
        done
    fi

    if [ "$enable_lock" != "true" ]; then
        ufw allow "${cf_port}/tcp" comment 'Cloudflare HTTPS VLESS' >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
        return 0
    fi

    echo -e "${C_BLUE} Загрузка официальных IP-диапазонов Cloudflare для блокировки прямого сканирования :${cf_port}...${C_RESET}"
    local cf_v4 cf_v6
    cf_v4=$(curl -fsSL --max-time 8 https://www.cloudflare.com/ips-v4 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' || true)
    cf_v6=$(curl -fsSL --max-time 8 https://www.cloudflare.com/ips-v6 2>/dev/null | grep -E '^[0-9a-fA-F:]+/[0-9]+$' || true)
    if [ -z "$cf_v4" ]; then
        echo -e "${C_YELLOW} ⚠ Не удалось скачать список IP Cloudflare — порт ${cf_port}/tcp оставлен открытым.${C_RESET}"
        ufw allow "${cf_port}/tcp" comment 'Cloudflare HTTPS VLESS' >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
        return 0
    fi

    ufw delete allow "${cf_port}/tcp" >/dev/null 2>&1 || true
    ufw delete allow "${cf_port}" >/dev/null 2>&1 || true
    local cidr
    for cidr in $cf_v4 $cf_v6; do
        ufw allow from "$cidr" to any port "$cf_port" proto tcp comment 'CF-Only' >/dev/null 2>&1 || true
    done
    ufw reload >/dev/null 2>&1 || true
    echo -e "${C_GREEN} ✔ Порт ${cf_port}/tcp в UFW ограничен только IP-подсетями Cloudflare (прямой пробинг отбит).${C_RESET}"
}

verify_cloudflare_cdn_edge() {
    local cf_domain="$1"
    local cf_port="${2:-443}"
    local pub_ip4="${3:-}"
    local pub_ip6="${4:-}"
    local cf_transport="${5:-dual}"

    echo -e "
${C_CYAN} === АВТОПРОВЕРКА DNS И EDGE CLOUDFLARE ===${C_RESET}"
    local resolved_v4="" resolved_v6=""
    if command -v dig >/dev/null 2>&1; then
        resolved_v4=$(dig +short A "$cf_domain" 2>/dev/null | grep -E '^[0-9]+\.' | tr '
' ' ' || true)
        resolved_v6=$(dig +short AAAA "$cf_domain" 2>/dev/null | grep -E ':' | tr '
' ' ' || true)
    fi
    if [ -z "$resolved_v4" ]; then
        resolved_v4=$(getent ahostsv4 "$cf_domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '
' ' ' || true)
    fi

    local is_direct_origin=false
    if [ -n "$pub_ip4" ] && [[ " $resolved_v4 " == *" $pub_ip4 "* ]]; then
        is_direct_origin=true
    fi
    if [ -n "$pub_ip6" ] && [[ " $resolved_v6 " == *" $pub_ip6 "* ]]; then
        is_direct_origin=true
    fi

    if [ -z "$resolved_v4" ] && [ -z "$resolved_v6" ]; then
        echo -e "   ${C_YELLOW}⚠ DNS:${C_RESET} запись для ${C_BOLD}${cf_domain}${C_RESET} еще не резолвится. Проверьте A-запись в Cloudflare."
    elif [ "$is_direct_origin" = true ]; then
        echo -e "   ${C_RED}✖ DNS (ВНИМАНИЕ!):${C_RESET} ${C_BOLD}${cf_domain}${C_RESET} сейчас отдает IP самого VPS (${pub_ip4}), а не Cloudflare!"
        echo -e "     Включите в DNS Cloudflare ${C_YELLOW}Proxy status = Proxied (Оранжевое облачко)${C_RESET}, иначе будет ошибка SSL."
    else
        echo -e "   ${C_GREEN}✔ DNS:${C_RESET} ${cf_domain} -> ${resolved_v4:-$resolved_v6} (проксируется через Edge)."
    fi

    if [ "$cf_transport" = "ws" ] || [ "$cf_transport" = "dual" ]; then
        local local_code=""
        local_code=$(curl -sko /dev/null -w '%{http_code}' --max-time 4 --resolve "${cf_domain}:${cf_port}:127.0.0.1" "https://${cf_domain}:${cf_port}/" 2>/dev/null || echo "000")
        if [ "$local_code" = "200" ]; then
            echo -e "   ${C_GREEN}✔ Локальный Nginx:${C_RESET} заглушка отдала HTTP ${local_code} OK."
        else
            echo -e "   ${C_YELLOW}⚠ Локальный Nginx:${C_RESET} вернул HTTP ${local_code} (ожидалось 200)."
        fi
    fi

    if [ "$is_direct_origin" = false ] && { [ -n "$resolved_v4" ] || [ -n "$resolved_v6" ]; }; then
        local edge_code=""
        edge_code=$(curl -sIo /dev/null -w '%{http_code}' --max-time 8 "https://${cf_domain}/" 2>/dev/null || echo "000")
        case "$edge_code" in
            200|204|301|302)
                echo -e "   ${C_GREEN}✔ Cloudflare Edge:${C_RESET} https://${cf_domain}/ доступен через CDN (HTTP ${edge_code})."
                ;;
            403)
                echo -e "   ${C_YELLOW}⚠ Cloudflare Edge:${C_RESET} HTTP 403 — отключите Bot Fight Mode и Block AI Bots в Security -> Bots."
                ;;
            521|522|525|526)
                echo -e "   ${C_RED}✖ Cloudflare Edge:${C_RESET} ошибка ${edge_code} (проверьте SSL/TLS = Full Strict и открытый порт ${cf_port})."
                ;;
            000)
                echo -e "   ${C_YELLOW}⚠ Cloudflare Edge:${C_RESET} таймаут проверки https://${cf_domain}/ (если меняли DNS только что — подождите 1 мин)."
                ;;
            *)
                echo -e "   ${C_CYAN}ℹ Cloudflare Edge:${C_RESET} ответ HTTP ${edge_code}."
                ;;
        esac
    fi
}

read_pem_block_noncanonical() {
    local out_file="$1"
    local block_kind="$2"
    python3 - "$out_file" "$block_kind" << 'PY_PEM_EOF'
import os
import re
import select
import sys
import termios
import textwrap

out_file = sys.argv[1]
block_kind = sys.argv[2]

if block_kind == "cert":
    end_re = re.compile(r"-----END\s+CERTIFICATE-----")
    extract_re = re.compile(
        r"(-----BEGIN\s+CERTIFICATE-----)(.*?)(-----END\s+CERTIFICATE-----)",
        re.DOTALL,
    )
    default_hdr = "-----BEGIN CERTIFICATE-----"
    default_ftr = "-----END CERTIFICATE-----"
else:
    end_re = re.compile(r"-----END\s+[A-Z0-9\s]*PRIVATE\s+KEY-----")
    extract_re = re.compile(
        r"(-----BEGIN\s+[A-Z0-9\s]*PRIVATE\s+KEY-----)(.*?)(-----END\s+[A-Z0-9\s]*PRIVATE\s+KEY-----)",
        re.DOTALL,
    )
    default_hdr = "-----BEGIN PRIVATE KEY-----"
    default_ftr = "-----END PRIVATE KEY-----"

fd = os.open("/dev/tty", os.O_RDWR)
old_attr = termios.tcgetattr(fd)
new_attr = termios.tcgetattr(fd)
# Отключаем ICANON, но сохраняем ECHO, чтобы вставка любого объема не упиралась
# в буфер 1024 байт и завершалась либо по END, либо по пустой строке Enter,
# либо по Ctrl+D
new_attr[3] = new_attr[3] & ~termios.ICANON
new_attr[6][termios.VMIN] = 1
new_attr[6][termios.VTIME] = 0
termios.tcsetattr(fd, termios.TCSANOW, new_attr)

buf = []
try:
    while True:
        chunk = os.read(fd, 4096).decode("utf-8", errors="ignore")
        if not chunk:
            break
        if "\x03" in chunk or "\x1b" in chunk:
            sys.exit(2)
        if "\x04" in chunk:
            buf.append(chunk.replace("\x04", ""))
            break
        buf.append(chunk)
        joined = "".join(buf).replace("\r\n", "\n").replace("\r", "\n")
        if end_re.search(joined):
            while True:
                r, _, _ = select.select([fd], [], [], 0.15)
                if not r:
                    break
                extra = os.read(fd, 4096).decode("utf-8", errors="ignore")
                if not extra:
                    break
                buf.append(extra)
            break
        # Завершаем также по двойному Enter (пустой строке), если данные уже вставлены
        if len(joined.strip()) >= 120 and (joined.endswith("\n\n") or (len(chunk) <= 2 and chunk in ("\n", "\r") and joined.rstrip(" \t") != joined and False)):
            break
        if len(joined.strip()) >= 120 and (joined.endswith("\n\n") or (chunk in ("\n", "\r") and "\n\n" in joined[-4:])):
            break
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, old_attr)
    os.close(fd)

print()
raw = "".join(buf).replace("\r\n", "\n").replace("\r", "\n")
m = extract_re.search(raw)
if m:
    header, body, footer = m.group(1).strip(), m.group(2), m.group(3).strip()
else:
    # Если пользователь вставил только Base64 без строк BEGIN/END — оборачиваем автоматически
    b64_only = re.sub(r"[^A-Za-z0-9+/=]", "", raw)
    if len(b64_only) < 120:
        sys.exit(1)
    header, body, footer = default_hdr, b64_only, default_ftr

b64_clean = re.sub(r"\s+", "", body)
wrapped = "\n".join(textwrap.wrap(b64_clean, 64))
pem_text = f"{header}\n{wrapped}\n{footer}\n"

with open(out_file, "w", encoding="utf-8") as fh:
    fh.write(pem_text)
PY_PEM_EOF
}

prompt_paste_cloudflare_origin_cert() {
    local domain="$1"
    mkdir -p /etc/ssl/bobarev-cf-origin
    local crt_file="/etc/ssl/bobarev-cf-origin/${domain}.crt"
    local key_file="/etc/ssl/bobarev-cf-origin/${domain}.key"

    local paste_mode=""
    if ! smart_menu "Вставка сертификата Cloudflare Origin CA (${domain})" "
Выберите удобный способ передачи сертификата и ключа на сервер:
(В редакторе nano вставка больших текстов из буфера работает без ограничений терминала)" 17 "$WT_WIDTH" 2 "paste_mode" \
        "1" " Вставить через редактор nano (Самый надежный способ — Ctrl+O, Enter, Ctrl+X)" \
        "2" " Вставить прямо в консоль (Автозавершение по END или двойному Enter / Ctrl+D)"; then
        return 1
    fi

    echo -e "\n${C_CYAN} === ВСТАВКА СЕРТИФИКАТА CLOUDFLARE ORIGIN CA (ДЛЯ РЕЖИМА FULL STRICT) ===${C_RESET}"
    echo -e " Как выпустить бесплатный 15-летний сертификат в панели Cloudflare за 30 секунд:"
    echo -e "   1) Откройте панель домена в Cloudflare -> ${C_BOLD}SSL/TLS -> Origin Server${C_RESET}"
    echo -e "   2) Нажмите ${C_BOLD}Create Certificate${C_RESET} (оставьте PEM и 15 years) -> нажмите ${C_BOLD}Create${C_RESET}"
    echo -e "   3) Скопируйте верхнее окно (${C_GREEN}Origin Certificate${C_RESET}) и нижнее окно (${C_YELLOW}Private Key${C_RESET}).\n"

    if [ "$paste_mode" = "1" ]; then
        : > "$crt_file"
        echo -e "${C_BOLD}Шаг 1/2. Сейчас откроется nano для Origin Certificate (${crt_file}).${C_RESET}"
        echo -e "${C_BLUE}Вставьте сертификат, затем нажмите Ctrl+O -> Enter -> Ctrl+X.${C_RESET}"
        pause_enter
        nano -w "$crt_file" </dev/tty >/dev/tty 2>&1 || return 1

        if ! openssl x509 -in "$crt_file" -noout >/dev/null 2>&1; then
            echo -e "${C_RED} Ошибка проверки сертификата через openssl x509! Проверьте содержимое ${crt_file}.${C_RESET}"
            return 1
        fi
        echo -e "${C_GREEN} ✔ Шаг 1/2 выполнен: Origin Certificate принят и проверен!${C_RESET}"

        : > "$key_file"
        echo -e "\n${C_BOLD}Шаг 2/2. Сейчас откроется nano для Private Key (${key_file}).${C_RESET}"
        echo -e "${C_BLUE}Вставьте приватный ключ, затем нажмите Ctrl+O -> Enter -> Ctrl+X.${C_RESET}"
        pause_enter
        nano -w "$key_file" </dev/tty >/dev/tty 2>&1 || return 1
    else
        echo -e "${C_BOLD}Шаг 1/2. Вставьте Origin Certificate:${C_RESET}"
        echo -e "${C_BLUE}(После вставки нажмите Enter два раза или Ctrl+D — заголовки BEGIN/END подхватятся автоматически):${C_RESET}"
        if ! read_pem_block_noncanonical "$crt_file" "cert"; then
            echo -e "${C_RED} Ошибка: сертификат не содержит корректный блок PEM (-----BEGIN CERTIFICATE-----).${C_RESET}"
            return 1
        fi

        if ! openssl x509 -in "$crt_file" -noout >/dev/null 2>&1; then
            echo -e "${C_RED} Ошибка проверки сертификата через openssl x509! Проверьте скопированный текст.${C_RESET}"
            return 1
        fi
        echo -e "${C_GREEN} ✔ Шаг 1/2 выполнен: Origin Certificate принят и проверен!${C_RESET}"

        echo -e "\n${C_BOLD}Шаг 2/2. Вставьте Private Key:${C_RESET}"
        echo -e "${C_BLUE}(После вставки нажмите Enter два раза или Ctrl+D):${C_RESET}"
        if ! read_pem_block_noncanonical "$key_file" "key"; then
            echo -e "${C_RED} Ошибка: приватный ключ не содержит корректный блок PEM (-----BEGIN ... PRIVATE KEY-----).${C_RESET}"
            return 1
        fi
    fi

    chown root:root "$crt_file" "$key_file"
    chmod 644 "$crt_file"
    chmod 600 "$key_file"

    if ! openssl pkey -in "$key_file" -noout >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка проверки приватного ключа через openssl pkey! Проверьте скопированный текст.${C_RESET}"
        return 1
    fi

    local cert_info=""
    cert_info=$(openssl x509 -in "$crt_file" -noout -issuer -dates 2>/dev/null | tr '\n' ' ' || true)
    echo -e "${C_GREEN} ✔ Сертификат и приватный ключ сохранены и проверены! (${cert_info})${C_RESET}"
    return 0
}

ensure_cloudflare_tls_cert() {
    local domain="$1"
    local interactive_prompt="${2:-true}"
    CF_ACTIVE_SSL_CERT=""
    CF_ACTIVE_SSL_KEY=""
    CF_ACTIVE_CERT_MODE="origin_ca"

    if ! command -v openssl >/dev/null 2>&1; then
        echo -e "${C_BLUE} Установка openssl...${C_RESET}"
        local _apt_log="/tmp/bobarev_apt_openssl.log"
        if ! { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssl; } >"$_apt_log" 2>&1; then
            echo -e "${C_RED} Ошибка установки openssl:${C_RESET}"
            tail -n 10 "$_apt_log" 2>/dev/null || true
            rm -f "$_apt_log"
            return 1
        fi
        rm -f "$_apt_log"
    fi

    mkdir -p /var/www/selfsteal/.well-known/acme-challenge /etc/ssl/bobarev-cf-origin
    local le_dir="/etc/letsencrypt/live/${domain}"
    local orig_crt="/etc/ssl/bobarev-cf-origin/${domain}.crt"
    local orig_key="/etc/ssl/bobarev-cf-origin/${domain}.key"

    local existing_desc="" existing_type=""
    if [ -s "$orig_crt" ] && [ -s "$orig_key" ] && openssl x509 -in "$orig_crt" -noout >/dev/null 2>&1; then
        local iss=""
        iss=$(openssl x509 -in "$orig_crt" -noout -issuer 2>/dev/null || true)
        if [[ "$iss" == *"CloudFlare"* ]] || [[ "$iss" == *"Cloudflare"* ]]; then
            existing_desc="Cloudflare Origin CA (${orig_crt} — подходит для Full Strict!)"
            existing_type="origin_ca"
        else
            existing_desc="Локальный сертификат (${orig_crt} — для режима Full)"
            existing_type="origin_selfsigned"
        fi
    elif [ -s "${le_dir}/fullchain.pem" ] && [ -s "${le_dir}/privkey.pem" ]; then
        existing_desc="Let's Encrypt (${le_dir}/fullchain.pem — подходит для Full Strict!)"
        existing_type="letsencrypt"
    fi

    if [ "$interactive_prompt" = "false" ] && [ -n "$existing_type" ]; then
        if [ "$existing_type" = "letsencrypt" ]; then
            CF_ACTIVE_SSL_CERT="${le_dir}/fullchain.pem"
            CF_ACTIVE_SSL_KEY="${le_dir}/privkey.pem"
        else
            CF_ACTIVE_SSL_CERT="$orig_crt"
            CF_ACTIVE_SSL_KEY="$orig_key"
        fi
        CF_ACTIVE_CERT_MODE="$existing_type"
        return 0
    fi

    local cert_choice=""
    if [ -n "$existing_desc" ]; then
        if ! smart_menu "TLS-сертификат для Cloudflare CDN (${domain})" "
Обнаружен существующий сертификат:
${existing_desc}

Выберите способ настройки TLS-сертификата (для режима Full Strict в Cloudflare используйте пункт 1, 2 или 3):" 20 "$WT_WIDTH" 4 "cert_choice" \
            "1" " Использовать уже установленный сертификат (${existing_type})" \
            "2" " Вставить сертификат и приватный ключ Cloudflare Origin CA (для Full Strict)" \
            "3" " Выпустить бесплатный Let's Encrypt через certbot (оранжевое облачко выкл)" \
            "4" " Сгенерировать самоподписанный сертификат ECDSA P-256 (для режима Full)"; then
            return 1
        fi
    else
        if ! smart_menu "TLS-сертификат для Cloudflare CDN (${domain})" "
Для работы с режимом шифрования Full (Strict) в Cloudflare при включенном оранжевом облачке рекомендуется вставить бесплатный 15-летний сертификат Cloudflare Origin CA:

Выберите способ настройки TLS-сертификата:" 19 "$WT_WIDTH" 3 "cert_choice" \
            "2" " Вставить сертификат и приватный ключ Cloudflare Origin CA (Рекомендуется для Full Strict)" \
            "3" " Выпустить бесплатный Let's Encrypt через certbot (если оранжевое облачко пока серое)" \
            "4" " Сгенерировать самоподписанный сертификат ECDSA P-256 (для режима SSL/TLS = Full)"; then
            return 1
        fi
    fi

    case "$cert_choice" in
        1)
            if [ "$existing_type" = "letsencrypt" ]; then
                CF_ACTIVE_SSL_CERT="${le_dir}/fullchain.pem"
                CF_ACTIVE_SSL_KEY="${le_dir}/privkey.pem"
            else
                CF_ACTIVE_SSL_CERT="$orig_crt"
                CF_ACTIVE_SSL_KEY="$orig_key"
            fi
            CF_ACTIVE_CERT_MODE="$existing_type"
            echo -e "${C_GREEN} ✔ Используется установленный сертификат: ${existing_desc}${C_RESET}"
            return 0
            ;;
        2)
            if prompt_paste_cloudflare_origin_cert "$domain"; then
                CF_ACTIVE_SSL_CERT="$orig_crt"
                CF_ACTIVE_SSL_KEY="$orig_key"
                CF_ACTIVE_CERT_MODE="origin_ca"
                return 0
            else
                return 1
            fi
            ;;
        3)
            if ! command -v certbot >/dev/null 2>&1; then
                echo -e "${C_BLUE} Установка certbot...${C_RESET}"
                local _cb_log="/tmp/bobarev_apt_certbot.log"
                if ! { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot; } >"$_cb_log" 2>&1; then
                    echo -e "${C_YELLOW} ⚠ Не удалось установить certbot:${C_RESET}"
                    tail -n 8 "$_cb_log" 2>/dev/null || true
                fi
                rm -f "$_cb_log"
            fi
            echo -e "${C_BLUE} Выпуск сертификата Let's Encrypt для домена ${C_BOLD}${domain}${C_RESET}${C_BLUE}...${C_RESET}"
            silent_run systemctl stop caddy.service 2>/dev/null || true
            local cert_ok=false
            if ss -tulpn 2>/dev/null | grep -qE ':80\b'; then
                if certbot certonly --webroot -w /var/www/selfsteal -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email >/dev/null 2>&1; then
                    cert_ok=true
                fi
            else
                if certbot certonly --standalone -d "${domain}" --non-interactive --agree-tos --register-unsafely-without-email >/dev/null 2>&1; then
                    cert_ok=true
                fi
            fi
            if [ "$cert_ok" = true ] && [ -s "${le_dir}/fullchain.pem" ] && [ -s "${le_dir}/privkey.pem" ]; then
                CF_ACTIVE_SSL_CERT="${le_dir}/fullchain.pem"
                CF_ACTIVE_SSL_KEY="${le_dir}/privkey.pem"
                CF_ACTIVE_CERT_MODE="letsencrypt"
                echo -e "${C_GREEN} ✔ Сертификат Let's Encrypt успешно выпущен (подходит для Cloudflare Full Strict).${C_RESET}"
                return 0
            fi
            echo -e "${C_YELLOW} ⚠ Let's Encrypt HTTP-01 не прошел (скорее всего, в Cloudflare уже включено Оранжевое облачко).${C_RESET}"
            if prompt_yn "Желаете вставить сертификат Cloudflare Origin CA для режима Full Strict (Да) или сгенерировать самоподписанный сертификат для режима Full (Нет)?" "true"; then
                if prompt_paste_cloudflare_origin_cert "$domain"; then
                    CF_ACTIVE_SSL_CERT="$orig_crt"
                    CF_ACTIVE_SSL_KEY="$orig_key"
                    CF_ACTIVE_CERT_MODE="origin_ca"
                    return 0
                fi
            fi
            ;;
    esac

    echo -e "${C_BLUE} Генерация 10-летнего самоподписанного TLS-сертификата ECDSA P-256 (для режима Cloudflare SSL/TLS = Full)...${C_RESET}"
    openssl ecparam -name prime256v1 -genkey -noout -out "$orig_key" 2>/dev/null
    openssl req -new -x509 -days 3650 -key "$orig_key" \
        -out "$orig_crt" \
        -subj "/CN=${domain}" \
        -addext "subjectAltName=DNS:${domain},DNS:*.${domain}" 2>/dev/null || \
    openssl req -new -x509 -days 3650 -key "$orig_key" \
        -out "$orig_crt" \
        -subj "/CN=${domain}" 2>/dev/null
    chown root:root "$orig_crt" "$orig_key"
    chmod 644 "$orig_crt"
    chmod 600 "$orig_key"
    CF_ACTIVE_SSL_CERT="$orig_crt"
    CF_ACTIVE_SSL_KEY="$orig_key"
    CF_ACTIVE_CERT_MODE="origin_selfsigned"
    echo -e "${C_GREEN} ✔ Самоподписанный сертификат создан (в панели Cloudflare выберите SSL/TLS = Full, иначе с Full Strict будет ошибка 526).${C_RESET}"
    return 0
}

setup_nginx_cloudflare_xhttp_frontend() {
    local domain="$1"
    local x_path="${2:-/xhttp-stream}"
    local local_xray_port="${3:-10085}"
    local front_mode="${4:-hybrid}"
    local https_port="${5:-443}"
    local prompt_cert="${6:-false}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    x_path="${x_path%/}"

    ensure_cloudflare_tls_cert "$domain" "$prompt_cert" || return 1

    # Освобождаем порты 80 и 443 от старого caddy (если он остался от прежних
    # сборок)
    if systemctl is-active --quiet caddy.service 2>/dev/null || ss -tulpn 2>/dev/null | grep -qE ':(80|443)\b.*"caddy"'; then
        echo -e "${C_BLUE} Остановка фонового сервиса caddy для освобождения порта 443 под Nginx...${C_RESET}"
        silent_run systemctl stop caddy.service 2>/dev/null || true
        silent_run systemctl disable caddy.service 2>/dev/null || true
    fi

    mkdir -p /var/www/selfsteal/.well-known/acme-challenge
    setup_selfsteal_decoy_content "$domain" "/var/www/selfsteal"

    sed -i -E 's/^[[:space:]]*listen[[:space:]]+(\[::\]:)?443/# listen 443/g' /etc/nginx/sites-enabled/* 2>/dev/null || true
    sed -i -E 's/^[[:space:]]*listen[[:space:]]+(\[::\]:)?80/# listen 80/g' /etc/nginx/sites-enabled/* 2>/dev/null || true

    # Nginx всегда слушает напрямую 443 и 2053 (чтобы Cloudflare работал и на
    # стандартном 443 без Origin Rules, и с Origin Rule 2053!),
    # а проксирование в Xray XHTTP выполняется через grpc_pass (HTTP/2 h2c)
    # согласно официальной документации Xray-core (#4113, #7180).
    cat > /etc/nginx/conf.d/xray-selfsteal.conf <<NGINX
server {
    listen 0.0.0.0:80;
    listen [::]:80;
    server_name ${domain};

    root /var/www/selfsteal;
    index index.html;

    location ^~ /.well-known/acme-challenge/ {
        default_type "text/plain";
        root /var/www/selfsteal;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 0.0.0.0:${https_port} ssl http2;
    listen [::]:${https_port} ssl http2;
    listen 0.0.0.0:2053 ssl http2;
    listen [::]:2053 ssl http2;
    server_name ${domain};

    ssl_certificate ${CF_ACTIVE_SSL_CERT};
    ssl_certificate_key ${CF_ACTIVE_SSL_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_tickets off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    root /var/www/selfsteal;
    index index.html;

    location ^~ ${x_path} {
        grpc_pass grpc://127.0.0.1:${local_xray_port};
        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
        grpc_buffer_size 16k;
        grpc_socket_keepalive on;
        client_max_body_size 0;
        client_body_timeout 3600s;
    }

    location ^~ /.well-known/acme-challenge/ {
        default_type "text/plain";
        root /var/www/selfsteal;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX

    mkdir -p /etc/systemd/system/nginx.service.d
    cat > /etc/systemd/system/nginx.service.d/99-bobarev-nofile.conf <<NGINX_LIM
[Service]
LimitNOFILE=512000
NGINX_LIM
    systemctl daemon-reload >/dev/null 2>&1 || true
    if nginx -t >/dev/null 2>&1; then
        systemctl enable --now nginx >/dev/null 2>&1 || true
        systemctl restart nginx >/dev/null 2>&1 || systemctl reload nginx >/dev/null 2>&1 || true
        if systemctl is-active --quiet nginx.service; then
            echo -e "${C_GREEN} ✔ Nginx Self-Steal + XHTTP (grpc_pass h2c) запущен на портах 443 и 2053 для ${C_BOLD}${domain}${C_RESET}${C_GREEN} (Path: ${x_path} -> 127.0.0.1:${local_xray_port}).${C_RESET}"
            return 0
        fi
    fi
    echo -e "${C_RED} Ошибка запуска или проверки конфигурации nginx (/etc/nginx/conf.d/xray-selfsteal.conf):${C_RESET}"
    nginx -t || true
    systemctl status nginx --no-pager -n 10 || true
    return 1
}

render_xray_cloudflare_cdn_config() {
    local direct_port="${1:-8443}"
    local x_uuid="$2"
    local x_priv="$3"
    local x_short_id="$4"
    local cf_domain="$5"
    local exit_mode="${6:-direct}"
    local x_path="${7:-${XRAY_XHTTP_PATH:-/xhttp-stream}}"
    local front_mode="${8:-hybrid}"
    local cf_listen_port="${9:-443}"
    local ssl_cert="${10:-${CF_ACTIVE_SSL_CERT:-/etc/ssl/bobarev-cf-origin/${cf_domain}.crt}}"
    local ssl_key="${11:-${CF_ACTIVE_SSL_KEY:-/etc/ssl/bobarev-cf-origin/${cf_domain}.key}}"
    local cf_transport="${12:-${CF_TRANSPORT:-ws}}"

    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    x_path="${x_path%/}"
    [ -z "$cf_listen_port" ] && cf_listen_port="443"
    [ -z "$direct_port" ] && direct_port="8443"
    [ "$direct_port" = "$cf_listen_port" ] && direct_port="8443"

    local wan_dev=""
    if [ "$exit_mode" = "direct" ]; then
        wan_dev=$(get_wan_if)
        if [ -n "$wan_dev" ] && [ ! -d "/sys/class/net/$wan_dev" ]; then
            wan_dev=""
        fi
    fi
    local has_ipv6="false"
    [ -n "$(get_wan_global_ipv6)" ] && has_ipv6="true"

    mkdir -p /etc/xray
    XRAY_VLESS_DEC="${XRAY_VLESS_DEC:-none}" XRAY_XHTTP_PAD="${XRAY_XHTTP_PAD:-100-1000}" XRAY_XHTTP_INT="${XRAY_XHTTP_INT:-10-50}" XRAY_XMUX_CONC="${XRAY_XMUX_CONC:-16-32}" XRAY_XMUX_REQS="${XRAY_XMUX_REQS:-600-900}" XRAY_XMUX_SECS="${XRAY_XMUX_SECS:-1800-3000}" python3 - "$direct_port" "$x_uuid" "$x_priv" "$x_short_id" "$cf_domain" "$exit_mode" "$x_path" "$front_mode" "$cf_listen_port" "$ssl_cert" "$ssl_key" "$wan_dev" "$cf_transport" "$has_ipv6" << 'PY_XRAY_CF_EOF'
import json
import sys
from pathlib import Path

direct_port = int(sys.argv[1] or 8443)
x_uuid = sys.argv[2]
x_priv = sys.argv[3]
x_short_id = sys.argv[4]
cf_domain = sys.argv[5]
exit_mode = sys.argv[6]
x_path = sys.argv[7]
front_mode = sys.argv[8]
cf_listen_port = int(sys.argv[9] or 443)
ssl_cert = sys.argv[10]
ssl_key = sys.argv[11]
wan_dev = sys.argv[12]
cf_transport = sys.argv[13] if len(sys.argv) > 13 else "ws"
has_ipv6 = (sys.argv[14].lower() == "true") if len(sys.argv) > 14 else False

inbounds = []

if cf_transport in ("ws", "dual"):
    # VLESS + WebSocket за Nginx (ssl_preread + заглушка 200 OK):
    # Nginx принимает TLS на cf_listen_port и проксирует x_path на 127.0.0.1:10451
    inbounds.append({
        "tag": "vless-ws-cf-tls-in",
        "listen": "127.0.0.1",
        "port": 10451,
        "protocol": "vless",
        "settings": {
            "clients": [{"id": x_uuid}],
            "decryption": os.environ.get("XRAY_VLESS_DEC", "none")
        },
        "streamSettings": {
            "network": "ws",
            "security": "none",
            "wsSettings": {
                "path": x_path,
                "heartbeatPeriod": 30
            },
            "sockopt": {
                "acceptProxyProtocol": False
            }
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True
        }
    })
if cf_transport == "dual":
    xh_path = f"{x_path}-xh/"
    inbounds.append({
        "tag": "vless-xhttp-cf-local-in",
        "listen": "127.0.0.1",
        "port": 10452,
        "protocol": "vless",
        "settings": {
            "clients": [{"id": x_uuid}],
            "decryption": os.environ.get("XRAY_VLESS_DEC", "none")
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "none",
            "xhttpSettings": {
                "path": xh_path,
                "mode": "packet-up",
                "extra": {
                    "xPaddingBytes": os.environ.get("XRAY_XHTTP_PAD", "100-1000"),
                    "noGRPCHeader": True,
                    "scMaxEachPostBytes": 1000000,
                    "scMinPostsIntervalMs": os.environ.get("XRAY_XHTTP_INT", "10-50"),
                    "xmux": {
                        "maxConcurrency": os.environ.get("XRAY_XMUX_CONC", "16-32"),
                        "maxConnections": 0,
                        "cMaxReuseTimes": 0,
                        "hMaxRequestTimes": os.environ.get("XRAY_XMUX_REQS", "600-900"),
                        "hMaxReusableSecs": os.environ.get("XRAY_XMUX_SECS", "1800-3000"),
                        "hKeepAlivePeriod": 0
                    }
                }
            },
            "sockopt": {
                "acceptProxyProtocol": False
            }
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True
        }
    })
elif cf_transport != "ws":
    # VLESS + XHTTP + TLS напрямую в Xray
    inbounds.append({
        "tag": "vless-xhttp-cf-tls-in",
        "port": cf_listen_port,
        "protocol": "vless",
        "settings": {
            "clients": [{"id": x_uuid}],
            "decryption": os.environ.get("XRAY_VLESS_DEC", "none")
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "tls",
            "xhttpSettings": {
                "path": x_path,
                "mode": "auto",
                "extra": {
                    "xPaddingBytes": os.environ.get("XRAY_XHTTP_PAD", "100-1000"),
                    "noGRPCHeader": True,
                    "scMaxEachPostBytes": 1000000,
                    "scMinPostsIntervalMs": os.environ.get("XRAY_XHTTP_INT", "10-50"),
                    "xmux": {
                        "maxConcurrency": os.environ.get("XRAY_XMUX_CONC", "16-32"),
                        "maxConnections": 0,
                        "cMaxReuseTimes": 0,
                        "hMaxRequestTimes": os.environ.get("XRAY_XMUX_REQS", "600-900"),
                        "hMaxReusableSecs": os.environ.get("XRAY_XMUX_SECS", "1800-3000"),
                        "hKeepAlivePeriod": 0
                    }
                }
            },
            "tlsSettings": {
                "serverName": cf_domain,
                "alpn": ["h2", "http/1.1"],
                "certificates": [
                    {
                        "certificateFile": ssl_cert,
                        "keyFile": ssl_key
                    }
                ]
            }
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True
        }
    })

if front_mode == "hybrid" and x_priv:
    inbounds.append({
        "tag": "vless-xhttp-in",
        "port": direct_port,
        "protocol": "vless",
        "settings": {
            "clients": [{"id": x_uuid}],
            "decryption": os.environ.get("XRAY_VLESS_DEC", "none")
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "reality",
            "xhttpSettings": {
                "path": x_path,
                "mode": "auto",
                "extra": {
                    "xPaddingBytes": os.environ.get("XRAY_XHTTP_PAD", "100-1000"),
                    "noGRPCHeader": True,
                    "scMaxEachPostBytes": 1000000,
                    "scMinPostsIntervalMs": os.environ.get("XRAY_XHTTP_INT", "10-50"),
                    "xmux": {
                        "maxConcurrency": os.environ.get("XRAY_XMUX_CONC", "16-32"),
                        "maxConnections": 0,
                        "cMaxReuseTimes": 0,
                        "hMaxRequestTimes": os.environ.get("XRAY_XMUX_REQS", "600-900"),
                        "hMaxReusableSecs": os.environ.get("XRAY_XMUX_SECS", "1800-3000"),
                        "hKeepAlivePeriod": 0
                    }
                }
            },
            "realitySettings": {
                "show": False,
                "dest": "www.microsoft.com:443",
                "xver": 0,
                "serverNames": ["www.microsoft.com"],
                "privateKey": x_priv,
                "shortIds": [x_short_id, ""]
            }
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True
        }
    })

if exit_mode in ("warp", "masque"):
    inbounds.append({
        "tag": "local-test-in",
        "listen": "127.0.0.1",
        "port": 10808,
        "protocol": "socks",
        "settings": {
            "auth": "noauth",
            "udp": True
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True
        }
    })
    import subprocess as _sp
    _usque_tun_up = (_sp.run(["ip", "link", "show", "dev", "usque0"], stdout=_sp.DEVNULL, stderr=_sp.DEVNULL).returncode == 0 and
                     _sp.run(["systemctl", "is-active", "--quiet", "bobarev-usque-tun.service"]).returncode == 0)
    if _usque_tun_up:
        outbounds = [
            {
                "tag": "masque-out",
                "protocol": "freedom",
                "streamSettings": {
                    "sockopt": {
                        "mark": 520,
                        "domainStrategy": "UseIPv4",
                        "tcpNoDelay": True
                    }
                }
            },
            {
                "tag": "block",
                "protocol": "blackhole"
            }
        ]
        routing = {
            "domainStrategy": "AsIs",
            "rules": [
                {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"},
                {"type": "field", "network": "tcp,udp", "outboundTag": "masque-out"}
            ]
        }
    else:
        outbounds = [
            {
                "tag": "masque-out",
                "protocol": "freedom",
                "streamSettings": {
                    "sockopt": {
                        "dialerProxy": "usque-raw",
                        "domainStrategy": "UseIPv4",
                        "tcpNoDelay": True
                    }
                }
            },
            {
                "tag": "usque-raw",
                "protocol": "socks",
                "settings": {
                    "servers": [{"address": "127.0.0.1", "port": 1080}]
                },
                "streamSettings": {
                    "sockopt": {"tcpNoDelay": True}
                }
            },
            {
                "tag": "direct-udp",
                "protocol": "freedom",
                "streamSettings": {
                    "sockopt": {"domainStrategy": "UseIPv4v6" if has_ipv6 else "UseIPv4"}
                }
            },
            {
                "tag": "block",
                "protocol": "blackhole"
            }
        ]
        routing = {
            "domainStrategy": "AsIs",
            "rules": [
                {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"},
                {"type": "field", "network": "udp", "outboundTag": "direct-udp"},
                {"type": "field", "network": "tcp", "outboundTag": "masque-out"}
            ]
        }
else:
    sockopt = {
        "domainStrategy": "UseIPv4",
        "tcpNoDelay": True
    }
    if wan_dev:
        sockopt["interface"] = wan_dev
    outbounds = [
        {
            "tag": "direct",
            "protocol": "freedom",
            "streamSettings": {
                "sockopt": sockopt
            }
        },
        {
            "tag": "block",
            "protocol": "blackhole"
        }
    ]
    routing = {
        "domainStrategy": "AsIs",
        "rules": [
            {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"}
        ]
    }

cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": inbounds,
    "outbounds": outbounds,
    "routing": routing
}

out_path = Path("/etc/xray/config.json")
out_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
PY_XRAY_CF_EOF
    chmod 600 /etc/xray/config.json
    return 0
}

print_cloudflare_cdn_vless_links() {
    load_global_vless_credentials || true
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    load_global_vless_credentials || true

    local cf_domain="${CF_CDN_DOMAIN:-${XRAY_SNI:-}}"
    local cf_clean_ip="${CF_CLEAN_IP:-104.16.132.229}"
    local cf_front_mode="${CF_FRONT_MODE:-hybrid}"
    local cf_cert_mode="${CF_CERT_MODE:-origin_ca}"
    local cf_listen_port="${CF_LISTEN_PORT:-443}"
    local cf_transport="${CF_TRANSPORT:-ws}"
    local direct_port="${CF_DIRECT_REALITY_PORT:-8443}"
    local x_uuid="${XRAY_UUID:-}"
    local x_pub="${XRAY_PUB:-}"
    local x_sid="${XRAY_SHORT_ID:-}"
    local x_path="${XRAY_XHTTP_PATH:-/xhttp-stream}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    x_path="${x_path%/}"
    local encoded_path="%2F${x_path#/}"
    local hname
    hname=$(hostname -s 2>/dev/null || echo "VPS")

    local wan_dev pub_ip4 pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip4="${SERVER_PUB_IP:-$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)}"
    pub_ip6="${SERVER_PUB_IPV6:-$(get_wan_global_ipv6)}"

    if [ -z "$x_uuid" ] || [ -z "$cf_domain" ]; then
        echo -e "${C_YELLOW} Режим Cloudflare CDN + VLESS еще не настроен на этом сервере (запустите Пункт 1).${C_RESET}"
        return 0
    fi

    local frag_params="fragment=40-60,30-50,tlshello&fragmentPackets=tlshello&fragmentLength=40-60&fragmentInterval=30-50"
    local fm_encoded="%7B%22tcp%22%3A%5B%7B%22type%22%3A%22fragment%22%2C%22settings%22%3A%7B%22packets%22%3A%22tlshello%22%2C%22length%22%3A%2240-60%22%2C%22delay%22%3A%2230-50%22%7D%7D%5D%7D"
    local encoded_ws_ed_path="${encoded_path}%3Fed%3D2048"
    local xhttp_extra_encoded="%7B%22xPaddingBytes%22%3A%22100-1000%22%2C%22noGRPCHeader%22%3Atrue%2C%22scMaxEachPostBytes%22%3A1000000%2C%22scMinPostsIntervalMs%22%3A%2210-50%22%2C%22xmux%22%3A%7B%22maxConcurrency%22%3A%2216-32%22%2C%22maxConnections%22%3A0%2C%22cMaxReuseTimes%22%3A0%2C%22hMaxRequestTimes%22%3A%22600-900%22%2C%22hMaxReusableSecs%22%3A%221800-3000%22%2C%22hKeepAlivePeriod%22%3A0%7D%7D"

    echo -e "\n${C_CYAN} === ССЫЛКИ VLESS ЗА CLOUDFLARE CDN (ПРЯМОЙ XRAY: ${cf_transport^^}) ===${C_RESET}"
    echo -e " Домен Cloudflare:     ${C_BOLD}${C_GREEN}${cf_domain}${C_RESET} (Порт Xray TLS на сервере: ${C_GREEN}${cf_listen_port}/tcp${C_RESET})"
    echo -e " Сервер (Origin WAN):  IPv4: ${C_GREEN}${pub_ip4:-нет}${C_RESET} | IPv6: ${C_CYAN}${pub_ip6:-не назначен}${C_RESET}"
    echo -e " Транспорт / Выход:    ${C_GREEN}${cf_transport^^} + TLS (${cf_front_mode})${C_RESET} | Выход: ${C_GREEN}${VLESS_OUT_MODE:-direct}${C_RESET}"

    if [ "$cf_transport" = "ws" ] || [ "$cf_transport" = "dual" ]; then
        local cf_ws_link="vless://${x_uuid}@${cf_domain}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=http%2F1.1&type=ws&path=${encoded_ws_ed_path}#${hname}-CF-WS-TLS"
        local cf_ws_clean="vless://${x_uuid}@${cf_clean_ip}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=http%2F1.1&type=ws&path=${encoded_ws_ed_path}&${frag_params}&fm=${fm_encoded}#${hname}-CF-WS-CleanIP-${cf_clean_ip}"

        echo -e "\n ${C_GREEN}1) Основная ссылка через Cloudflare CDN (VLESS + WebSocket + TLS — для Shadowrocket):${C_RESET}"
        echo -e " ${C_BOLD}${C_GREEN}${cf_ws_link}${C_RESET}"

        echo -e "\n ${C_YELLOW}2) Пробивная ссылка WS через чистый Anycast IP Cloudflare (${cf_clean_ip}:443 + TLS Fragment):${C_RESET}"
        echo -e " ${C_BOLD}${C_YELLOW}${cf_ws_clean}${C_RESET}"

        if [ "$cf_transport" = "dual" ]; then
            local encoded_xh_path="%2F${x_path#/}-xh%2F"
            local cf_xh_link="vless://${x_uuid}@${cf_domain}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_xh_path}&mode=packet-up&extra=${xhttp_extra_encoded}#${hname}-CF-XHTTP-PacketUp"
            local cf_xh_clean="vless://${x_uuid}@${cf_clean_ip}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_xh_path}&mode=packet-up&extra=${xhttp_extra_encoded}&${frag_params}&fm=${fm_encoded}#${hname}-CF-XHTTP-CleanIP-${cf_clean_ip}"
            echo -e "\n ${C_GREEN}3) Параллельная ссылка XHTTP (mode=packet-up — для Podkop / v2rayN / v2rayNG):${C_RESET}"
            echo -e " ${C_BOLD}${C_GREEN}${cf_xh_link}${C_RESET}"
            echo -e "\n ${C_YELLOW}4) XHTTP через чистый Anycast IP Cloudflare (${cf_clean_ip}:443):${C_RESET}"
            echo -e " ${C_BOLD}${C_YELLOW}${cf_xh_clean}${C_RESET}"
        fi

        if [ "$cf_front_mode" = "hybrid" ] && [ -n "$pub_ip4" ] && [ -n "$x_pub" ]; then
            local direct_reality="vless://${x_uuid}@${pub_ip4}:${direct_port}?encryption=${XRAY_VLESS_ENC:-none}&security=reality&sni=www.microsoft.com&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=stream-one#${hname}-Direct-REALITY-${direct_port}"
            echo -e "\n ${C_CYAN}5) Прямая ссылка VLESS-XHTTP + REALITY по IP сервера (${pub_ip4}:${direct_port} — мимо Cloudflare):${C_RESET}"
            echo -e " ${C_CYAN}${direct_reality}${C_RESET}"
        fi

    else
        local cf_link_packet="vless://${x_uuid}@${cf_domain}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_path}&mode=packet-up&extra=${xhttp_extra_encoded}#${hname}-CF-PacketUp"
        local cf_link_auto="vless://${x_uuid}@${cf_domain}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h2&type=xhttp&path=${encoded_path}&mode=auto&extra=${xhttp_extra_encoded}#${hname}-CF-Auto-H2"
        local cf_link_h3="vless://${x_uuid}@${cf_domain}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h3&type=xhttp&path=${encoded_path}&mode=packet-up&extra=${xhttp_extra_encoded}#${hname}-CF-HTTP3-QUIC"
        local cf_link_clean_ip="vless://${x_uuid}@${cf_clean_ip}:443?encryption=${XRAY_VLESS_ENC:-none}&security=tls&sni=${cf_domain}&host=${cf_domain}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${encoded_path}&mode=packet-up&extra=${xhttp_extra_encoded}&${frag_params}&fm=${fm_encoded}#${hname}-CF-CleanIP-${cf_clean_ip}"

        echo -e "\n ${C_GREEN}1) Основная ссылка через Cloudflare CDN (XHTTP mode=packet-up, порт 443):${C_RESET}"
        echo -e " ${C_BOLD}${C_GREEN}${cf_link_packet}${C_RESET}"
        echo -e "\n ${C_GREEN}2) Потоковая ссылка (XHTTP mode=auto, alpn=h2):${C_RESET}"
        echo -e " ${C_BOLD}${C_GREEN}${cf_link_auto}${C_RESET}"
        echo -e "\n ${C_CYAN}3) UDP / HTTP/3 QUIC ссылка (alpn=h3):${C_RESET}"
        echo -e " ${C_BOLD}${C_CYAN}${cf_link_h3}${C_RESET}"
        echo -e "\n ${C_YELLOW}4) Пробивная ссылка через чистый Anycast IP Cloudflare (${cf_clean_ip}:443 + TLS Fragment):${C_RESET}"
        echo -e " ${C_BOLD}${C_YELLOW}${cf_link_clean_ip}${C_RESET}"

        if [ "$cf_front_mode" = "hybrid" ] && [ -n "$pub_ip4" ] && [ -n "$x_pub" ]; then
            local direct_reality="vless://${x_uuid}@${pub_ip4}:${direct_port}?encryption=${XRAY_VLESS_ENC:-none}&security=reality&sni=www.microsoft.com&fp=firefox&pbk=${x_pub}&sid=${x_sid}&type=xhttp&path=${encoded_path}&mode=stream-one#${hname}-Direct-REALITY-${direct_port}"
            echo -e "\n ${C_GREEN}5) Прямая ссылка VLESS-XHTTP + REALITY по IP сервера (${pub_ip4}:${direct_port} — мимо Cloudflare):${C_RESET}"
            echo -e " ${C_GREEN}${direct_reality}${C_RESET}"
        fi

    fi

    local ssl_mode_hint="Full (Strict) — активен сертификат Cloudflare Origin CA / Let's Encrypt"
    [ "$cf_cert_mode" = "origin_selfsigned" ] && ssl_mode_hint="Full (НЕ Full Strict, иначе будет ошибка 526)"

    echo -e "\n${C_CYAN} === ШПАРГАЛКА НАСТРОЕК В ПАНЕЛИ CLOUDFLARE ===${C_RESET}"
    echo -e "   1) ${C_BOLD}DNS -> Records:${C_RESET} запись ${C_GREEN}A${C_RESET} (${cf_domain} -> ${pub_ip4:-IP_сервера}), тумблер ${C_YELLOW}Proxied = ON (Оранжевое облачко)${C_RESET}."
    echo -e "   2) ${C_BOLD}SSL/TLS -> Overview:${C_RESET} режим шифрования ${C_GREEN}${ssl_mode_hint}${C_RESET}."
    echo -e "   3) ${C_BOLD}Network:${C_RESET} включите ${C_GREEN}WebSockets = ON${C_RESET}, ${C_GREEN}0-RTT Connection Resumption = ON${C_RESET}, ${C_GREEN}HTTP/2 = ON${C_RESET}, ${C_GREEN}HTTP/3 = ON${C_RESET}, ${C_GREEN}gRPC = ON${C_RESET}."
    echo -e "   4) ${C_BOLD}Security -> Bots:${C_RESET} отключите ${C_YELLOW}Bot Fight Mode = OFF${C_RESET} и ${C_YELLOW}Block AI Bots = OFF${C_RESET} (иначе CF даст 403 Forbidden!)."
    echo -e "   5) ${C_BOLD}Speed -> Optimization:${C_RESET} отключите ${C_YELLOW}Speed Brain = OFF${C_RESET} и ${C_YELLOW}Rocket Loader = OFF${C_RESET}; в Edge Certificates оставьте ${C_GREEN}TLS 1.3 = ON${C_RESET}."
    if [ "$cf_listen_port" != "443" ]; then
        echo -e "   6) ${C_BOLD}Rules -> Origin Rules (ОБЯЗАТЕЛЬНО для порта ${cf_listen_port}):${C_RESET} Hostname equals ${C_GREEN}${cf_domain}${C_RESET} -> Destination Port = ${C_BOLD}${C_YELLOW}${cf_listen_port}${C_RESET}."
    else
        echo -e "   6) ${C_BOLD}Origin Rules:${C_RESET} не требуются (стандартный порт 443/tcp)."
    fi
}

scan_cloudflare_anycast_101_interactive() {
    local arg_dom="${1:-}" arg_path="${2:-}"
    local def_dom="" def_path="/api/v1/stream"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        def_dom="${CF_CDN_DOMAIN:-}"
        def_path="${CF_XHTTP_PATH:-/api/v1/stream}"
    fi

    local scan_dom="$arg_dom" scan_path="$arg_path"
    if [ -z "$scan_dom" ]; then
        prompt_default "Домен за Cloudflare для проверки TLS + WebSocket/XHTTP:" "$def_dom" scan_dom
        if [ "$MODULE_CANCELED" = true ] || [ -z "$scan_dom" ]; then return 1; fi
        scan_dom=$(printf '%s' "$scan_dom" | tr -d '[:space:]')
    fi

    if [ -z "$scan_path" ]; then
        prompt_default "Путь на сервере (например, /api/v1/stream):" "$def_path" scan_path
        if [ "$MODULE_CANCELED" = true ] || [ -z "$scan_path" ]; then return 1; fi
    fi
    [[ "$scan_path" != /* ]] && scan_path="/${scan_path}"

    local scan_ports="443"
    if prompt_yn "Сканировать также альтернативные HTTPS-порты Cloudflare (8443, 2053, 2083, 2087, 2096)?" "false"; then
        scan_ports="443,8443,2053,2083,2087,2096"
    fi

    echo -e "${C_BLUE} Многопоточное сканирование Anycast IP Cloudflare (${scan_dom}${scan_path}, порты: ${scan_ports})...${C_RESET}"
    echo -e " Этап 1: TLS + отклик сервера (101 / Origin 200) | Этап 2: проверка порога 16 КБ (128 КБ тест)\n"

    local scan_out
    scan_out=$(python3 - "$scan_dom" "$scan_path" "$scan_ports" << 'PY_CF_101'
import sys, ssl, socket, base64, os, time, random, ipaddress, urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

domain = sys.argv[1]
path = sys.argv[2]
ports = [int(p.strip()) for p in sys.argv[3].split(",") if p.strip().isdigit()]
if not ports:
    ports = [443]

static_ips = [
    "104.16.132.229", "104.16.133.229", "104.16.124.96", "104.16.248.242",
    "104.17.147.22", "104.17.148.22", "104.17.25.14", "104.17.64.4",
    "104.18.2.161", "104.18.32.47", "104.18.26.120", "104.18.144.22",
    "104.21.48.1", "104.21.80.1", "104.24.10.1", "104.26.10.228",
    "172.64.155.13", "172.64.155.209", "172.64.144.1", "172.67.188.1",
    "172.67.73.1", "162.159.135.42", "162.159.138.6", "162.159.198.2",
    "188.114.96.1", "188.114.97.1", "188.114.98.1", "141.101.90.96",
    "108.162.192.1", "108.162.198.1"
]

fallback_cidrs = [
    "173.245.48.0/20", "103.21.244.0/22", "103.22.1400.0/22", "103.31.4.0/22",
    "141.101.64.0/18", "108.162.192.0/18", "190.93.240.0/20", "188.114.96.0/20",
    "197.234.240.0/22", "198.41.128.0/17", "162.158.0.0/15", "104.16.0.0/13",
    "104.24.0.0/14", "172.64.0.0/13", "131.0.72.0/22"
]
cidrs = []
try:
    with urllib.request.urlopen("https://www.cloudflare.com/ips-v4", timeout=4) as r:
        for raw_l in r.read().decode("utf-8", errors="ignore").splitlines():
            line = raw_l.strip()
            if line and "/" in line:
                cidrs.append(line)
except Exception:
    pass
if not cidrs:
    cidrs = fallback_cidrs

candidates = list(static_ips)
per_cidr = 4 if len(ports) == 1 else 2
for c in cidrs:
    try:
        net = ipaddress.IPv4Network(c, strict=False)
        for _ in range(per_cidr):
            rnd = random.randint(1, net.num_addresses - 2)
            ip = str(net.network_address + rnd)
            if ip not in candidates:
                candidates.append(ip)
    except Exception:
        pass

ctx = ssl.create_default_context()

def probe(ip, port):
    t0 = time.time()
    try:
        with socket.create_connection((ip, port), timeout=2.5) as sock:
            sock.settimeout(2.5)
            with ctx.wrap_socket(sock, server_hostname=domain) as ssock:
                key = base64.b64encode(os.urandom(16)).decode()
                req = (
                    f"GET {path} HTTP/1.1\r\n"
                    f"Host: {domain}\r\n"
                    f"User-Agent: Mozilla/5.0\r\n"
                    f"Upgrade: websocket\r\n"
                    f"Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Key: {key}\r\n"
                    f"Sec-WebSocket-Version: 13\r\n\r\n"
                ).encode()
                ssock.sendall(req)
                raw = ssock.recv(512)
                line = raw.split(b"\r\n", 1)[0].decode(errors="ignore").strip()
                ms = int((time.time() - t0) * 1000)
                if " 101" in line:
                    return ("OK101", ip, port, ms, line)
                if " 404" in line:
                    with socket.create_connection((ip, port), timeout=2.5) as s2:
                        s2.settimeout(2.5)
                        with ctx.wrap_socket(s2, server_hostname=domain) as ss2:
                            ss2.sendall(f"GET / HTTP/1.1\r\nHost: {domain}\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n".encode())
                            r2 = ss2.recv(512).decode(errors="ignore")
                            l2 = r2.split("\r\n", 1)[0].strip()
                            if " 200" in l2:
                                return ("OKXHTTP", ip, port, ms, "Origin 200 + Xray 404")
                return ("OTHER", ip, port, ms, line)
    except Exception:
        return ("ERR", ip, port, 9999, "ERR")

ok_list = []
other_http = []
targets = [(ip, p) for ip in candidates for p in ports]
with ThreadPoolExecutor(max_workers=32) as ex:
    futs = [ex.submit(probe, ip, p) for ip, p in targets]
    for f in as_completed(futs):
        kind, ip, port, ms, line = f.result()
        if kind in ("OK101", "OKXHTTP"):
            ok_list.append((ms, ip, port, line))
        elif kind == "OTHER":
            other_http.append((ms, ip, port, line))

ok_list.sort()
other_http.sort()

# Stage 2: 128KB download test to detect 16KB DPI throttling
def test_128kb(item):
    ms, ip, port, line = item
    t0 = time.time()
    total = 0
    try:
        with socket.create_connection((ip, port), timeout=3.0) as sock:
            sock.settimeout(4.0)
            with ctx.wrap_socket(sock, server_hostname="speed.cloudflare.com") as ssock:
                ssock.sendall(b"GET /__down?bytes=131072 HTTP/1.1\r\nHost: speed.cloudflare.com\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n")
                while True:
                    chunk = ssock.recv(16384)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total >= 131072:
                        break
    except Exception:
        pass
    dt = max(time.time() - t0, 0.01)
    kbps = int((total / 1024.0) / dt)
    ok_16k = 1 if total >= 102400 else 0
    return (ok_16k, ms, ip, port, line, total, kbps)

tested = []
if ok_list:
    with ThreadPoolExecutor(max_workers=8) as ex:
        tested = list(ex.map(test_128kb, ok_list[:15]))
    tested.sort(key=lambda x: (-x[0], x[1]))

for ok_16k, ms, ip, port, line, total, kbps in tested[:12]:
    tag = f"128KB OK ({kbps} KB/s)" if ok_16k else f"⚠ {total//1024}KB stall"
    print(f"OK|{ms}|{ip}|{port}|{line} | {tag}")

if not tested:
    for ms, ip, port, line in other_http[:5]:
        print(f"OTHER|{ms}|{ip}|{port}|{line}")
PY_CF_101
)

    local ok_lines
    ok_lines=$(printf '%s\n' "$scan_out" | grep '^OK|' || true)
    if [ -z "$ok_lines" ]; then
        echo -e "${C_RED} ✘ Ни один из проверенных IP не дошёл до твоего Xray/Nginx за Cloudflare.${C_RESET}"
        local other_lines
        other_lines=$(printf '%s\n' "$scan_out" | grep '^OTHER|' || true)
        if [ -n "$other_lines" ]; then
            echo -e "${C_YELLOW} Ответы Cloudflare Edge (403 = Edge IP Restricted 1034 или блокировка WAF):${C_RESET}"
            printf '%s\n' "$other_lines" | awk -F'|' '{printf "   • %-16s:%-4s (%4s ms) -> %s\n", $3, $4, $2, $5}'
        fi
        return 1
    fi

    mkdir -p /etc/xray
    printf '%s\n' "$ok_lines" | head -n 5 | awk -F'|' '{printf "%s:%s # %sms %s\n", $3, $4, $2, $5}' > /etc/xray/cf_clean_ips.txt
    chmod 600 /etc/xray/cf_clean_ips.txt

    echo -e "${C_GREEN} ✔ Найдены рабочие Anycast IP Cloudflare (топ-5 сохранены в /etc/xray/cf_clean_ips.txt):${C_RESET}"
    local idx=1 ips=() ports=()
    while IFS='|' read -r _ ms ip port line; do
        [ -z "$ip" ] && continue
        ips+=("$ip")
        ports+=("${port:-443}")
        printf "  %2d) %-16s:%-4s  %4s ms  (%s)\n" "$idx" "$ip" "${port:-443}" "$ms" "$line"
        idx=$((idx + 1))
    done <<< "$ok_lines"

    local pick="1"
    read -r -p $'\nВыберите номер IP для сохранения (Enter = 1, 0 = отмена): ' pick
    pick="${pick:-1}"
    if [ "$pick" = "0" ]; then return 1; fi
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || [ "$pick" -lt 1 ] || [ "$pick" -gt "${#ips[@]}" ]; then
        echo -e "${C_RED} Некорректный выбор.${C_RESET}"
        return 1
    fi
    SCANNED_CF_CLEAN_IP="${ips[$((pick - 1))]}"
    SCANNED_CF_CLEAN_PORT="${ports[$((pick - 1))]}"
    return 0
}

select_cloudflare_clean_ip_interactive() {
    local cur_clean_ip="104.16.132.229"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_clean_ip="${CF_CLEAN_IP:-104.16.132.229}"
    fi

    local ip_choice=""
    if ! smart_menu "Выбор чистого Anycast IP Cloudflare для клиентских ссылок" "
Текущий Anycast IP в ссылке: ${cur_clean_ip}

Если провайдер ограничивает дефолтный IP вашего домена в Cloudflare, можно просканировать пулы Cloudflare на реальный ответ HTTP 101 Switching Protocols или выбрать вручную:" 22 "$WT_WIDTH" 7 "ip_choice" \
        "1" " Автосканер Cloudflare IP (многопоточный тест HTTP 101 + пинг)" \
        "2" " 104.16.132.229 (Cloudflare Anycast — пул 104.16.0.0/12)" \
        "3" " 104.17.147.22  (Cloudflare Anycast — пул 104.17.0.0/16)" \
        "4" " 172.64.155.209 (Cloudflare Anycast — пул 172.64.0.0/13)" \
        "5" " 162.159.135.42 (Cloudflare Anycast — пул 162.159.0.0/16)" \
        "6" " 104.18.32.47   (Cloudflare Anycast — пул 104.18.0.0/16)" \
        "7" " Ввести свой найденный чистый IP Cloudflare вручную"; then
        return 0
    fi

    local new_clean_ip="$cur_clean_ip"
    case "$ip_choice" in
        1)
            if scan_cloudflare_anycast_101_interactive; then
                new_clean_ip="$SCANNED_CF_CLEAN_IP"
            else
                return 0
            fi
            ;;
        2) new_clean_ip="104.16.132.229" ;;
        3) new_clean_ip="104.17.147.22" ;;
        4) new_clean_ip="172.64.155.209" ;;
        5) new_clean_ip="162.159.135.42" ;;
        6) new_clean_ip="104.18.32.47" ;;
        7)
            prompt_default "Введите чистый IPv4-адрес Cloudflare:" "$cur_clean_ip" new_clean_ip
            if [ "$MODULE_CANCELED" = true ] || [ -z "$new_clean_ip" ]; then return 0; fi
            new_clean_ip=$(printf '%s' "$new_clean_ip" | tr -d '[:space:]')
            ;;
    esac

    mkdir -p /etc/default
    touch /etc/default/bobarev-cascade
    sed -i '/^CF_CLEAN_IP=/d;/^CF_CLEAN_PORT=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    printf 'CF_CLEAN_IP="%s"\n' "$new_clean_ip" >> /etc/default/bobarev-cascade
    printf 'CF_CLEAN_PORT="%s"\n' "${SCANNED_CF_CLEAN_PORT:-443}" >> /etc/default/bobarev-cascade
    chmod 600 /etc/default/bobarev-cascade

    echo -e "${C_GREEN} ✔ Чистый Anycast IP Cloudflare обновлен на: ${C_BOLD}${new_clean_ip}${C_RESET}"
    if [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_nginx_mtls" ] || [ -f /etc/nginx/sites-enabled/cf-decoy ]; then
        print_cloudflare_nginx_mtls_links
    elif [ -n "${CF_CDN_DOMAIN:-}" ]; then
        print_cloudflare_cdn_vless_links
    fi
}

switch_cloudflare_cdn_exit_mode_interactive() {
    local cur_out="direct" cur_usque_mode="l4-socks" cf_dom="" cf_fmode="hybrid" cf_lport="443" direct_port="8443" cf_trans="ws"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_out="${VLESS_OUT_MODE:-direct}"
        cur_usque_mode="${USQUE_MODE:-l4-socks}"
        cf_dom="${CF_CDN_DOMAIN:-}"
        cf_fmode="${CF_FRONT_MODE:-hybrid}"
        cf_lport="${CF_LISTEN_PORT:-443}"
        direct_port="${CF_DIRECT_REALITY_PORT:-8443}"
        cf_trans="${CF_TRANSPORT:-ws}"
    fi
    if [ -z "$cf_dom" ]; then
        echo -e "${C_YELLOW} Сначала выполните первичную настройку домена Cloudflare в Пункте 1.${C_RESET}"
        return 1
    fi

    local cur_desc="Чистый IP самого зарубежного VPS (Direct IPv4)"
    [ "$cur_out" = "masque" ] && cur_desc="Cloudflare MASQUE (Usque ${cur_usque_mode} -> Выход с IP Cloudflare)"
    [ "$cur_out" = "wg0" ] && cur_desc="Внешний туннель WireGuard (wg0 Dual-Gateway)"

    local m_choice=""
    if ! smart_menu "Выбор выхода в интернет с зарубежного VPS (за Cloudflare CDN)" "
Текущий выход: ${cur_desc}

Выберите, как зарубежному серверу выпускать трафик в интернет после приема из Cloudflare CDN (ссылки в Shadowrocket не меняются):" 18 "$WT_WIDTH" 3 "m_choice" \
        "1" " Чистый IP самого VPS: Напрямую, макс. скорость" \
        "2" " Через Cloudflare MASQUE: Usque 127.0.0.1:1080" \
        "3" " Через внешний туннель WireGuard: wg0"; then
        return 0
    fi

    load_global_vless_credentials || return 1
    ensure_cloudflare_tls_cert "$cf_dom" "false" || return 1
    local target_out="direct" target_foreign="direct"

    case "$m_choice" in
        1)
            if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                disable_hybrid_wg_routing
            fi
            silent_run systemctl stop usque.service 2>/dev/null || true
            silent_run systemctl disable usque.service 2>/dev/null || true
            target_out="direct"
            target_foreign="direct"
            ;;
        2)
            if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
                disable_hybrid_wg_routing
            fi
            if ! install_and_setup_usque "${cur_usque_mode:-l4-socks}" "false"; then
                echo -e "${C_RED} Не удалось активировать службу Usque (Cloudflare MASQUE).${C_RESET}"
                return 1
            fi
            target_out="masque"
            target_foreign="warp"
            ;;
        3)
            silent_run systemctl stop usque.service 2>/dev/null || true
            silent_run systemctl disable usque.service 2>/dev/null || true
            if ! setup_hybrid_wg_routing; then
                return 1
            fi
            target_out="wg0"
            target_foreign="direct"
            ;;
    esac

    if [ "${CASCADE_ROLE:-}" = "universal_cdn_xhttp" ]; then
        render_xray_universal_cdn_config "${CF_XRAY_LOCAL_PORT:-10000}" "$XRAY_UUID" "${CF_XHTTP_PATH:-/api/v2/feed.json}" "$target_out" "${CF_VLESS_DEC:-none}" "${CF_CDN_DOMAIN:-}" "${CDN_SESS_KEY:-s_id}" "${CDN_SEQ_KEY:-q_id}" "${CDN_PAD_KEY:-p_id}" "${CDN_PAD_HDR:-X-Req-Pad}" "${CDN_COOKIE:-}"
    elif [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_nginx_mtls" ] || [ "${CASCADE_ROLE:-}" = "cloudflare_tunnel_cloudflared" ]; then
        render_xray_cloudflare_nginx_mtls_config "${CF_XRAY_LOCAL_PORT:-10000}" "$XRAY_UUID" "${CF_XHTTP_PATH:-/api/v1/stream}" "$target_out" "${CF_TRANSPORT:-xhttp}" "${CF_VLESS_DEC:-none}"
    else
        render_xray_cloudflare_cdn_config "$direct_port" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$cf_dom" "$target_out" "$XRAY_XHTTP_PATH" "$cf_fmode" "$cf_lport" "$CF_ACTIVE_SSL_CERT" "$CF_ACTIVE_SSL_KEY" "$cf_trans"
    fi
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    local save_role="${CASCADE_ROLE:-cloudflare_cdn_vless}"
    sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d;/^FOREIGN_EXIT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    {
        printf 'CASCADE_ROLE="%s"\n' "$save_role"
        printf 'VLESS_OUT_MODE="%s"\n' "$target_out"
        printf 'FOREIGN_EXIT_MODE="%s"\n' "$target_foreign"
    } >> /etc/default/bobarev-cascade
    chmod 600 /etc/default/bobarev-cascade

    echo -e "${C_GREEN} ✔ Выход зарубежного VPS за Cloudflare CDN переключен на: ${C_BOLD}${target_out}${C_RESET}"
}

cleanup_cloudflare_nginx_ws_front() {
    rm -f /etc/nginx/bobarev-cf-stream.conf /etc/nginx/conf.d/bobarev-cf-ws.conf /etc/nginx/conf.d/xray-selfsteal.conf /etc/nginx/conf.d/kit.conf /etc/nginx/kit-stream.conf 2>/dev/null || true
    if [ -f /etc/nginx/nginx.conf ]; then
        sed -i '/bobarev-cf-stream\.conf/d; /kit-stream\.conf/d' /etc/nginx/nginx.conf 2>/dev/null || true
    fi
    if systemctl is-active --quiet nginx.service 2>/dev/null; then
        silent_run systemctl stop nginx.service 2>/dev/null || true
    fi
    silent_run systemctl disable nginx.service 2>/dev/null || true
}

setup_cloudflare_nginx_ws_front() {
    local cf_listen_port="${1:-443}"
    local x_path="${2:-/xhttp-stream}"
    local ssl_cert="$3"
    local ssl_key="$4"
    local ws_local_port="${5:-10451}"
    local cf_domain="${6:-vpn.example.com}"
    local cf_transport="${7:-dual}"

    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    x_path="${x_path%/}"

    if ! command -v nginx >/dev/null 2>&1 || [ ! -f /usr/lib/nginx/modules/ngx_stream_module.so ]; then
        echo -e "${C_BLUE} Установка nginx и libnginx-mod-stream для SNI-фронта (ssl_preread)...${C_RESET}"
        silent_run systemctl stop caddy.service 2>/dev/null || true
        silent_run systemctl stop nginx.service 2>/dev/null || true
        rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
        local _ngx_log="/tmp/bobarev_apt_nginx.log"
        if ! {
            DEBIAN_FRONTEND=noninteractive dpkg --configure -a &&
            apt-get update -qq &&
            DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" nginx libnginx-mod-stream
        } >"$_ngx_log" 2>&1; then
            rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
            DEBIAN_FRONTEND=noninteractive dpkg --configure -a >>"$_ngx_log" 2>&1 || true
        fi
        if ! command -v nginx >/dev/null 2>&1; then
            echo -e "${C_RED} Ошибка: не удалось установить nginx. Детали apt:${C_RESET}"
            tail -n 15 "$_ngx_log" 2>/dev/null || true
            rm -f "$_ngx_log"
            return 1
        fi
        rm -f "$_ngx_log"
    fi

    rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/xray-selfsteal.conf /etc/nginx/conf.d/kit.conf /etc/nginx/kit-stream.conf 2>/dev/null || true
    if [ -f /etc/nginx/nginx.conf ]; then
        sed -i '/kit-stream\.conf/d; /bobarev-cf-stream\.conf/d' /etc/nginx/nginx.conf 2>/dev/null || true
    fi

    local stream_mod_so=""
    stream_mod_so=$(find /usr/lib/nginx/modules /etc/nginx/modules -name 'ngx_stream_module.so' 2>/dev/null | head -n 1 || true)
    if [ -z "$stream_mod_so" ] && ! nginx -V 2>&1 | grep -qE -- '--with-stream(\s|$)'; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libnginx-mod-stream >/dev/null 2>&1 ||         DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx-module-stream >/dev/null 2>&1 ||         DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx-full >/dev/null 2>&1 || true
        stream_mod_so=$(find /usr/lib/nginx/modules /etc/nginx/modules -name 'ngx_stream_module.so' 2>/dev/null | head -n 1 || true)
    fi
    if [ -n "$stream_mod_so" ] && [ -f /etc/nginx/nginx.conf ]; then
        local stream_loaded=false
        if grep -q 'ngx_stream_module\.so' /etc/nginx/nginx.conf 2>/dev/null; then
            stream_loaded=true
        elif grep -q 'modules-enabled' /etc/nginx/nginx.conf 2>/dev/null && ls /etc/nginx/modules-enabled/*stream* >/dev/null 2>&1; then
            stream_loaded=true
        fi
        if [ "$stream_loaded" = false ]; then
            sed -i "1i load_module ${stream_mod_so};" /etc/nginx/nginx.conf
        fi
    fi
    systemctl stop caddy.service 2>/dev/null || true
    systemctl disable caddy.service 2>/dev/null || true

    local ngx_ver h2="http2" h2on=""
    ngx_ver=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
    if [ -n "$ngx_ver" ] && [ "$(printf '%s\n1.25.1\n' "$ngx_ver" | sort -V | head -1)" = "1.25.1" ]; then
        h2=""
        h2on=$'\n    http2 on;'
    fi

    mkdir -p /var/www/bobarev-cf-stub
    cat << 'EOF_STUB' > /var/www/bobarev-cf-stub/index.html
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Northbridge Cloud Notes</title>
<style>
body{margin:0;font-family:-apple-system,Segoe UI,Roboto,sans-serif;background:#f6f7f9;color:#1f2328;line-height:1.6}
main{max-width:680px;margin:64px auto;padding:0 20px}
h1{font-size:28px;margin:0 0 8px}
p{color:#57606a}
.card{background:#fff;border:1px solid #d0d7de;border-radius:8px;padding:18px;margin-top:16px}
</style>
</head>
<body>
<main>
<h1>Northbridge Cloud Notes</h1>
<p>Static engineering notes and infrastructure checklists.</p>
<div class="card"><strong>Service status:</strong> Operational &middot; Static edge cache enabled.</div>
</main>
</body>
</html>
EOF_STUB
    chmod 644 /var/www/bobarev-cf-stub/index.html

    cat << EOF_STREAM > /etc/nginx/bobarev-cf-stream.conf
# Bobarev Shell Cloudflare CDN stream SNI router
stream {
    map_hash_bucket_size 512;
    map \$ssl_preread_server_name \$bobarev_cf_upstream {
        default 127.0.0.1:10446;
    }
    server {
        listen ${cf_listen_port};
        listen [::]:${cf_listen_port};
        ssl_preread on;
        proxy_pass \$bobarev_cf_upstream;
        proxy_protocol on;
        proxy_connect_timeout 10s;
        proxy_timeout 1h;
    }
}
EOF_STREAM

    cat << EOF_HTTP > /etc/nginx/conf.d/bobarev-cf-ws.conf
# Bobarev Shell Cloudflare VLESS-WS + 200 OK Stub
server {
    listen 127.0.0.1:10446 ssl${h2:+ $h2} proxy_protocol;
    server_name ${cf_domain} _;${h2on}
    ssl_certificate ${ssl_cert};
    ssl_certificate_key ${ssl_key};
    ssl_protocols TLSv1.2 TLSv1.3;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    server_tokens off;
    access_log off;

    location = ${x_path} {
        proxy_pass http://127.0.0.1:${ws_local_port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_protocol_addr;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
EOF_HTTP

    if [ "$cf_transport" = "dual" ]; then
        cat << EOF_HTTP_XH >> /etc/nginx/conf.d/bobarev-cf-ws.conf

    location ${x_path}-xh/ {
        proxy_pass http://127.0.0.1:10452;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_protocol_addr;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
EOF_HTTP_XH
    fi

    cat << EOF_HTTP_END >> /etc/nginx/conf.d/bobarev-cf-ws.conf

    location / {
        root /var/www/bobarev-cf-stub;
        index index.html;
    }
}
EOF_HTTP_END

    if ! grep -q 'bobarev-cf-stream.conf' /etc/nginx/nginx.conf 2>/dev/null; then
        echo 'include /etc/nginx/bobarev-cf-stream.conf;' >> /etc/nginx/nginx.conf
    fi

    if ! nginx -t >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка конфигурации Nginx:${C_RESET}"
        nginx -t || true
        cleanup_cloudflare_nginx_ws_front
        return 1
    fi

    systemctl enable nginx.service >/dev/null 2>&1 || true
    safe_restart_systemd_service nginx.service
    if [ "$cf_transport" = "dual" ]; then
        echo -e "${C_GREEN} ✔ Nginx ssl_preread (:${cf_listen_port}) + заглушка 200 OK + WS (:10451) + XHTTP (:10452) запущены.${C_RESET}"
    else
        echo -e "${C_GREEN} ✔ Nginx ssl_preread (:${cf_listen_port}) + заглушка 200 OK + VLESS-WS (:10451) запущены.${C_RESET}"
    fi
    return 0
}

setup_cloudflare_cdn_vless_wizard() {
    echo -e "${C_CYAN} === НАСТРОЙКА ЗАРУБЕЖНОГО VPS ЗА CLOUDFLARE CDN: XRAY + NGINX SSL_PREREAD ===${C_RESET}"
    echo -e "${C_BLUE} Для WebSocket (Shadowrocket): Nginx ssl_preread (:443) + заглушка 200 OK + локальный VLESS-WS (:10451).${C_RESET}"
    echo -e "${C_BLUE} Для XHTTP (Podkop/v2rayN): прямой Xray TLS с сертификатом Cloudflare Origin CA.${C_RESET}\n"
    audit_and_clean_stale_tunnel_processes "Cloudflare CDN (Раздел 2 -> Пункт 5)" "/etc/xray/config\\.json|/usr/local/bin/usque" || return 0

    local saved_domain="" saved_clean_ip="104.16.132.229" saved_fmode="hybrid" saved_cf_port="443" saved_cf_trans="ws"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        saved_domain="${CF_CDN_DOMAIN:-}"
        saved_clean_ip="${CF_CLEAN_IP:-104.16.132.229}"
        saved_fmode="${CF_FRONT_MODE:-hybrid}"
        saved_cf_port="${CF_LISTEN_PORT:-443}"
        saved_cf_trans="${CF_TRANSPORT:-ws}"
    fi
    load_global_vless_credentials || true
    if [ -z "$saved_domain" ] && [ -n "${XRAY_SNI:-}" ] && [ "${XRAY_SNI}" != "www.microsoft.com" ] && [ "${XRAY_SNI}" != "itunes.apple.com" ] && [ "${XRAY_SNI}" != "www.amd.com" ]; then
        saved_domain="$XRAY_SNI"
    fi

    local cf_domain=""
    prompt_default "1/5. Введите ваш домен или поддомен в Cloudflare (например, vpn.example.com):" "$saved_domain" cf_domain
    if [ "$MODULE_CANCELED" = true ] || [ -z "$cf_domain" ]; then
        echo -e "${C_YELLOW} Настройка отменена: домен не указан.${C_RESET}"
        return 0
    fi
    cf_domain=$(printf '%s' "$cf_domain" | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' | tr -d '[:space:]"'"'"'')
    if [ -z "$cf_domain" ]; then
        echo -e "${C_RED} Ошибка: некорректное имя домена.${C_RESET}"
        return 1
    fi

    local tr_choice=""
    if ! smart_menu "2/5. Протокол транспорта через Cloudflare CDN" "
Выберите транспорт для прохождения через оранжевое облачко Cloudflare:" 19 "$WT_WIDTH" 4 "tr_choice" \
        "1" " Dual: WS + XHTTP за Nginx (Shadowrocket + Podkop/v2rayN одновременно)" \
        "2" " Только VLESS + WebSocket + TLS (Shadowrocket)" \
        "3" " Только VLESS + XHTTP + TLS (Прямой Xray TLS для Podkop, v2rayN, v2rayNG)" \
        "4" " VLESS + XHTTP за Nginx (mTLS + Заглушка -> Xray 127.0.0.1:10000)"; then
        return 0
    fi
    if [ "$tr_choice" = "4" ]; then
        setup_cloudflare_cdn_nginx_mtls_wizard "$cf_domain"
        return $?
    fi
    local cf_transport="dual"
    [ "$tr_choice" = "2" ] && cf_transport="ws"
    [ "$tr_choice" = "3" ] && cf_transport="xhttp"

    local port_choice=""
    if ! smart_menu "3/5. Входящий TLS-порт на сервере для Cloudflare CDN" "
На каком порту этого сервера Xray должен принимать трафик от Cloudflare CDN?" 17 "$WT_WIDTH" 3 "port_choice" \
        "1" " Порт 443/tcp (По умолчанию — Origin Rules в Cloudflare НЕ нужны)" \
        "2" " Порт 2083/tcp (Скрытый порт — нужно Origin Rule 443 -> 2083 в Cloudflare)" \
        "3" " Порт 2053/tcp (Скрытый порт — нужно Origin Rule 443 -> 2053 в Cloudflare)"; then
        return 0
    fi
    local cf_listen_port="443"
    [ "$port_choice" = "2" ] && cf_listen_port="2083"
    [ "$port_choice" = "3" ] && cf_listen_port="2053"

    local fmode_choice=""
    if ! smart_menu "4/5. Архитектура приема трафика" "
Xray принимает Cloudflare CDN (${cf_transport^^} + TLS) на порту ${cf_listen_port}/tcp:" 17 "$WT_WIDTH" 2 "fmode_choice" \
        "1" " Гибридный (Рекомендуется): Cloudflare CDN (:${cf_listen_port}) + Прямой REALITY (:8443)" \
        "2" " Чистый Cloudflare CDN: Только Cloudflare (:${cf_listen_port})"; then
        return 0
    fi
    local front_mode="hybrid"
    [ "$fmode_choice" = "2" ] && front_mode="cdn_only"

    local out_choice=""
    if ! smart_menu "5/5. Выход в интернет с этого зарубежного VPS" "
Как выпускать трафик с этого сервера в интернет после приема из Cloudflare CDN?" 18 "$WT_WIDTH" 3 "out_choice" \
        "1" " Чистый IP самого VPS: Напрямую, макс. скорость" \
        "2" " Через Cloudflare MASQUE: Usque 127.0.0.1:1080" \
        "3" " Через внешний туннель WireGuard: wg0"; then
        return 0
    fi

    local lock_cf_only="false"
    if prompt_yn "Закрыть порт Cloudflare (${cf_listen_port}/tcp) в UFW для всех, кроме официальных IP-подсетей Cloudflare? (Защита от прямого сканирования VPS; прямой REALITY :8443 не затрагивается)" "false"; then
        lock_cf_only="true"
    fi
    open_cloudflare_cdn_ufw_ports "8443"
    if command -v ufw &>/dev/null; then
        silent_run ufw allow 2083/tcp comment 'Cloudflare Origin HTTPS 2083'
    fi
    apply_cloudflare_only_ufw_port "$cf_listen_port" "$lock_cf_only"

    ensure_xray_installed || return 1
    ensure_ipv4_precedence_and_host_dns
    enable_routing_optimizations || true
    apply_naive_tcp_tuning_profile "balanced"
    install_universal_dns_boot_guard >/dev/null 2>&1 || true

    if ! load_global_vless_credentials; then
        generate_xray_reality_credentials || return 1
        save_global_vless_credentials "$cf_listen_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_PUB" "$GEN_X_SHORT_ID" "$cf_domain" "www.microsoft.com:443" "$GEN_X_PATH"
    else
        save_global_vless_credentials "$cf_listen_port" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$cf_domain" "www.microsoft.com:443" "${XRAY_XHTTP_PATH:-/xhttp-stream}"
    fi
    load_global_vless_credentials || true

    local target_out_mode="direct"
    local target_foreign_mode="direct"
    local target_usque_mode="l4-socks"

    if [ "$out_choice" = "2" ]; then
        if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
            disable_hybrid_wg_routing
        fi
        if ! install_and_setup_usque "$target_usque_mode" "false"; then
            echo -e "${C_RED} Не удалось подготовить службу Usque (Cloudflare MASQUE).${C_RESET}"
            return 1
        fi
        target_out_mode="masque"
        target_foreign_mode="warp"
    elif [ "$out_choice" = "3" ]; then
        silent_run systemctl stop usque.service 2>/dev/null || true
        silent_run systemctl disable usque.service 2>/dev/null || true
        if ! setup_hybrid_wg_routing; then
            return 1
        fi
        target_out_mode="wg0"
        target_foreign_mode="direct"
    else
        if systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
            disable_hybrid_wg_routing
        fi
        silent_run systemctl stop usque.service 2>/dev/null || true
        silent_run systemctl disable usque.service 2>/dev/null || true
        target_out_mode="direct"
        target_foreign_mode="direct"
    fi

    ensure_cloudflare_tls_cert "$cf_domain" "true" || return 1

    if [ "$cf_transport" = "ws" ] || [ "$cf_transport" = "dual" ]; then
        setup_cloudflare_nginx_ws_front "$cf_listen_port" "$XRAY_XHTTP_PATH" "$CF_ACTIVE_SSL_CERT" "$CF_ACTIVE_SSL_KEY" "10451" "$cf_domain" "$cf_transport" || return 1
    else
        cleanup_cloudflare_nginx_ws_front
        if systemctl is-active --quiet caddy.service 2>/dev/null; then
            silent_run systemctl stop caddy.service 2>/dev/null || true
            silent_run systemctl disable caddy.service 2>/dev/null || true
        fi
    fi

    local direct_reality_port="8443"
    render_xray_cloudflare_cdn_config "$direct_reality_port" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$cf_domain" "$target_out_mode" "$XRAY_XHTTP_PATH" "$front_mode" "$cf_listen_port" "$CF_ACTIVE_SSL_CERT" "$CF_ACTIVE_SSL_KEY" "$cf_transport"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service

    if ! /usr/local/bin/xray run -test -c /etc/xray/config.json >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка проверки синтаксиса /etc/xray/config.json:${C_RESET}"
        /usr/local/bin/xray run -test -c /etc/xray/config.json || true
        return 1
    fi

    systemctl enable bobarev-xray.service >/dev/null 2>&1 || true
    safe_restart_systemd_service bobarev-xray.service
    sleep 1

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray не запустилась! Подробный лог ошибки:${C_RESET}"
        journalctl -u bobarev-xray.service -n 20 --no-pager -l || true
        return 1
    fi

    local wan_dev pub_ip pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
    pub_ip6=$(get_wan_global_ipv6)

    mkdir -p /etc/default
    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="cloudflare_cdn_vless"
VLESS_OUT_MODE="${target_out_mode}"
FOREIGN_EXIT_MODE="${target_foreign_mode}"
USQUE_MODE="${target_usque_mode}"
CF_CDN_DOMAIN="${cf_domain}"
CF_CLEAN_IP="${saved_clean_ip}"
CF_FRONT_MODE="${front_mode}"
CF_LISTEN_PORT="${cf_listen_port}"
CF_TRANSPORT="${cf_transport}"
CF_DIRECT_REALITY_PORT="${direct_reality_port}"
CF_CERT_MODE="${CF_ACTIVE_CERT_MODE:-origin_ca}"
XRAY_PORT="${cf_listen_port}"
XRAY_UUID="${XRAY_UUID}"
XRAY_PRIV="${XRAY_PRIV}"
XRAY_PUB="${XRAY_PUB}"
XRAY_SHORT_ID="${XRAY_SHORT_ID}"
XRAY_SNI="${cf_domain}"
XRAY_REALITY_DEST="www.microsoft.com:443"
XRAY_XHTTP_PATH="${XRAY_XHTTP_PATH}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
EOF
    chmod 600 /etc/default/bobarev-cascade
    save_global_vless_credentials "$cf_listen_port" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$cf_domain" "www.microsoft.com:443" "$XRAY_XHTTP_PATH"

    echo ""
    echo -e "${C_GREEN} === ЗАРУБЕЖНЫЙ СЕРВЕР VLESS (${cf_transport^^} + TLS) ЗА CLOUDFLARE CDN ЗАПУЩЕН! ===${C_RESET}"
    print_cloudflare_cdn_vless_links
    verify_cloudflare_cdn_edge "$cf_domain" "$cf_listen_port" "$pub_ip" "$pub_ip6" "$cf_transport"
}

render_xray_cloudflare_nginx_mtls_config() {
    local x_in_port="${1:-10000}"
    local x_uuid="$2"
    local x_path="${3:-/api/v1/stream}"
    local out_m="${4:-direct}"
    local x_trans="${5:-${CF_TRANSPORT:-xhttp}}"
    local dec_key="${6:-${CF_VLESS_DEC:-none}}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    local stream_json=""
    if [ "$x_trans" = "ws" ]; then
        stream_json="\"network\": \"ws\",
        \"security\": \"none\",
        \"wsSettings\": {
          \"path\": \"${x_path}\"
        }"
    else
        stream_json="\"network\": \"xhttp\",
        \"security\": \"none\",
        \"xhttpSettings\": {
          \"path\": \"${x_path}\",
          \"mode\": \"packet-up\"
        }"
    fi
    local out_json="" rule_out_tag="direct"
    if [ "$out_m" = "masque" ]; then
        if is_usque_tun_active; then
            out_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "mark": 520, "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }'
        else
            out_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "dialerProxy": "usque-raw", "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    {
      "tag": "usque-raw",
      "protocol": "socks",
      "settings": { "servers": [{ "address": "127.0.0.1", "port": 1080 }] }
    },
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }'
        fi
        rule_out_tag="masque-out"
    elif [ "$out_m" = "wg0" ]; then
        out_json='{
      "tag": "wg0-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "interface": "wg0", "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    { "tag": "block", "protocol": "blackhole" }'
        rule_out_tag="wg0-out"
    else
        out_json='{
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "domainStrategy": "AsIs", "tcpNoDelay": true } }
    },
    { "tag": "block", "protocol": "blackhole" }'
    fi
    mkdir -p /etc/xray
    cat << XRAY_CF > /etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "xhttp-cdn-in",
      "listen": "127.0.0.1",
      "port": ${x_in_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${x_uuid}" }],
        "decryption": "${dec_key}"
      },
      "streamSettings": {
        ${stream_json}
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    ${out_json}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "block" },
      { "type": "field", "inboundTag": ["xhttp-cdn-in"], "outboundTag": "${rule_out_tag}" }
    ]
  }
}
XRAY_CF
    chmod 600 /etc/xray/config.json
}

print_cloudflare_nginx_mtls_links() {
    load_global_vless_credentials || true
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    local cf_dom="${CF_CDN_DOMAIN:-}"
    local x_uuid="${XRAY_UUID:-}"
    local x_path="${CF_XHTTP_PATH:-/api/v1/stream}"
    local x_trans="${CF_TRANSPORT:-xhttp}"
    local cf_clean="${CF_CLEAN_IP:-104.16.132.229}" cf_clean_port="${CF_CLEAN_PORT:-443}"
    local x_enc="${CF_VLESS_ENC:-none}"
    local hname
    hname=$(hostname -s 2>/dev/null || echo "VPS")
    if [ -z "$cf_dom" ] || [ -z "$x_uuid" ]; then
        echo -e "${C_YELLOW} Режим Cloudflare Nginx+mTLS ещё не настроен (запустите пункт 1).${C_RESET}"
        return 0
    fi
    local enc_path link_dom link_clean trans_label note_label frag_params fm_encoded
    enc_path=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$x_path")
    local flen="${XRAY_FRAG_LEN:-40-60}" fint="${XRAY_FRAG_INT:-30-50}"
    frag_params="fragment=${flen},${fint},tlshello"
    local fm_json
    fm_json="{\"tcp\":[{\"type\":\"fragment\",\"settings\":{\"packets\":\"tlshello\",\"length\":\"${flen}\",\"delay\":\"${fint}\"}}]}"
    fm_encoded=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$fm_json")
    local enc_q
    enc_q=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe='._-~'))" "$x_enc")
    if [ "$x_trans" = "ws" ]; then
        link_dom="vless://${x_uuid}@${cf_dom}:443?type=ws&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&security=tls&fp=firefox&alpn=http%2F1.1&sni=${cf_dom}&${frag_params}&fm=${fm_encoded}#${hname}-WS-CDN"
        link_clean="vless://${x_uuid}@${cf_clean}:${cf_clean_port}?type=ws&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&security=tls&fp=firefox&alpn=http%2F1.1&sni=${cf_dom}&${frag_params}&fm=${fm_encoded}#${hname}-WS-CDN-CleanIP"
        trans_label="WebSocket (ws)"
        note_label="alpn=http/1.1, WebSocket + TLS Fragment"
    else
        link_dom="vless://${x_uuid}@${cf_dom}:443?type=xhttp&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&mode=packet-up&security=tls&fp=firefox&alpn=h2&sni=${cf_dom}&${frag_params}&fm=${fm_encoded}#${hname}-XHTTP-CDN"
        link_clean="vless://${x_uuid}@${cf_clean}:${cf_clean_port}?type=xhttp&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&mode=packet-up&security=tls&fp=firefox&alpn=h2&sni=${cf_dom}&${frag_params}&fm=${fm_encoded}#${hname}-XHTTP-CDN-CleanIP"
        trans_label="XHTTP packet-up"
        note_label="alpn=h2, mode=packet-up + TLS Fragment"
    fi

    if [ "${CASCADE_ROLE:-}" = "cloudflare_tunnel_cloudflared" ]; then
        echo -e "\n${C_CYAN} === CLOUDFLARE TUNNEL (CLOUDFLARED + ${trans_label}) ===${C_RESET}"
    else
        echo -e "\n${C_CYAN} === CLOUDFLARE CDN (NGINX + mTLS + ${trans_label}) ===${C_RESET}"
    fi
    echo -e " Домен: ${C_BOLD}${C_GREEN}${cf_dom}:443${C_RESET} | Внутренний Xray: 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000} | Path: ${x_path}"
    echo -e "\n ${C_GREEN}1) Основная ссылка через домен Cloudflare (${note_label}):${C_RESET}"
    echo -e " ${C_BOLD}${C_GREEN}${link_dom}${C_RESET}"
    echo -e "\n ${C_YELLOW}2) Резервная ссылка через чистый Anycast IP Cloudflare (${cf_clean}:443):${C_RESET}"
    echo -e " ${C_BOLD}${C_YELLOW}${link_clean}${C_RESET}"
    if [ "${CASCADE_ROLE:-}" = "cloudflare_tunnel_cloudflared" ]; then
        echo -e "\n${C_CYAN} Чек-лист Cloudflare Zero Trust:${C_RESET}"
        echo -e "  • Published application routes: ${cf_dom} -> HTTP -> 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000}"
        echo -e "  • Network: WebSockets = ON, gRPC = ON"
        echo -e "  • Логи туннеля и Xray: journalctl -u bobarev-cloudflared -u bobarev-xray -n 30 --no-pager\n"
    else
        echo -e "\n${C_CYAN} Чек-лист панели Cloudflare Dashboard:${C_RESET}"
        echo -e "  • DNS: A-запись -> IP_VPS, Proxy status = Proxied (оранжевое облако)"
        echo -e "  • SSL/TLS -> Overview: Full (strict)"
        echo -e "  • SSL/TLS -> Origin Server: Origin CA (15 years) + Authenticated Origin Pulls: ON"
        echo -e "  • Network: HTTP/2 to Origin = ON, gRPC = ON"
        echo -e "  • Caching -> Cache Rules: Hostname equals ${cf_dom} -> Bypass cache"
        echo -e "  • Проверка лога на сервере: tail -f /var/log/nginx/access.log\n"
    fi
}

setup_cloudflare_cdn_nginx_mtls_wizard() {
    echo -e "${C_CYAN} === CLOUDFLARE CDN: NGINX (mTLS + ЗАГЛУШКА) -> XRAY XHTTP ===${C_RESET}\n"
    ensure_xray_installed || return 1
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq nginx curl python3 ufw >/dev/null 2>&1 || true

    local cf_dom="${1:-}" x_path="/api/v1/stream" x_in_port="10000"
    if [ -z "$cf_dom" ]; then
        local cur_dom=""
        [ -f /etc/default/bobarev-cascade ] && cur_dom=$(awk -F= '$1=="CF_CDN_DOMAIN"{gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
        prompt_default "1/4. Поддомен в Cloudflare (например, assets.example.com):" "${cur_dom}" cf_dom
        [ "$MODULE_CANCELED" = true ] || [ -z "$cf_dom" ] && return 0
        cf_dom=$(printf '%s' "$cf_dom" | tr -d '[:space:]')
    fi

    local x_trans="xhttp" tr_choice=""
    if smart_menu "2/5. Выбор транспорта за Cloudflare CDN" "Какой транспорт использовать между Nginx и Xray?" 14 "$WT_WIDTH" 2 "tr_choice" \
        "1" " XHTTP (packet-up, alpn=h2) — эталонный режим" \
        "2" " WebSocket (ws, alpn=http/1.1) — стабильный через любые Edge CDN"; then
        [ "$tr_choice" = "2" ] && x_trans="ws"
    fi
    prompt_default "3/5. Нейтральный Path (${x_trans}):" "/api/v1/stream" x_path
    [ "$MODULE_CANCELED" = true ] && return 0
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    prompt_default "4/5. Локальный порт Xray (127.0.0.1):" "10000" x_in_port
    [ "$MODULE_CANCELED" = true ] && return 0

    audit_and_clean_stale_tunnel_processes "Cloudflare CDN (Nginx mTLS -> Xray 127.0.0.1:${x_in_port})" "/etc/xray/config\\.json|/usr/local/bin/usque" || return 0
    if ! load_global_vless_credentials; then
        generate_xray_reality_credentials || return 1
        save_global_vless_credentials "443" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_PUB" "$GEN_X_SHORT_ID" "$cf_dom" "TLS_DIRECT" "$x_path" "tls"
    fi

    mkdir -p /etc/ssl/cf
    if [ ! -s /etc/ssl/cf/origin.crt ] || [ ! -s /etc/ssl/cf/origin.key ] || prompt_yn "Вставить/обновить сертификат Cloudflare Origin CA (15 лет) в /etc/ssl/cf/?" "false"; then
        ensure_cloudflare_tls_cert "$cf_dom" "true" || true
        if [ -s "${CF_ACTIVE_SSL_CERT:-}" ] && [ -s "${CF_ACTIVE_SSL_KEY:-}" ]; then
            cp -f "$CF_ACTIVE_SSL_CERT" /etc/ssl/cf/origin.crt
            cp -f "$CF_ACTIVE_SSL_KEY" /etc/ssl/cf/origin.key
            chmod 600 /etc/ssl/cf/origin.key
        fi
    fi
    if [ ! -s /etc/ssl/cf/origin.crt ] || [ ! -s /etc/ssl/cf/origin.key ]; then
        echo -e "${C_RED} Отсутствуют /etc/ssl/cf/origin.crt или origin.key. Настройка прервана.${C_RESET}"
        return 1
    fi

    echo -e "${C_BLUE} Загрузка корневого сертификата mTLS Cloudflare (authenticated_origin_pull_ca.pem)...${C_RESET}"
    if ! curl -fsSL --max-time 10 https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem -o /etc/ssl/cf/cloudflare-aop.pem; then
        echo -e "${C_RED} Не удалось скачать cloudflare-aop.pem для mTLS.${C_RESET}"
        return 1
    fi

    local out_m="direct" out_choice=""
    if smart_menu "5/5. Выбор выхода в интернет с этого VPS" "Как выпускать трафик после Xray?" 16 "$WT_WIDTH" 3 "out_choice" \
        "1" " Чистый IP самого VPS (Direct)" \
        "2" " Через Cloudflare MASQUE (Usque 127.0.0.1:1080)" \
        "3" " Через WireGuard (wg0)"; then
        case "$out_choice" in
            2)
                if install_and_setup_usque "l4-socks" "false"; then
                    out_m="masque"
                fi
                ;;
            3)
                if setup_hybrid_wg_routing; then
                    out_m="wg0"
                fi
                ;;
        esac
    fi

    # Реалистичная заглушка StreamAsset Hub (без внешних зависимостей)
    mkdir -p /var/www/decoy
    cat << 'HTML_DECOY' > /var/www/decoy/index.html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <meta name="robots" content="noindex, nofollow">
  <title>Media Assets Portal — Sign In</title>
  <style>
    :root { --bg:#0f172a; --card:#1e293b; --border:#334155; --text:#f1f5f9; --muted:#94a3b8; --accent:#2563eb; --accent-hover:#1d4ed8; --error-bg:rgba(239,68,68,.12); --error-border:rgba(239,68,68,.35); --error-text:#fca5a5; }
    * { box-sizing:border-box; margin:0; padding:0; }
    body { font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; background:radial-gradient(circle at top,#1e293b 0%,var(--bg) 65%); color:var(--text); min-height:100vh; display:flex; flex-direction:column; align-items:center; justify-content:center; padding:24px; }
    .card { width:100%; max-width:400px; background:var(--card); border:1px solid var(--border); border-radius:12px; padding:32px; box-shadow:0 20px 45px rgba(0,0,0,.45); }
    .brand { display:flex; align-items:center; gap:12px; margin-bottom:24px; }
    .logo { width:38px; height:38px; border-radius:9px; background:var(--accent); display:grid; place-items:center; flex-shrink:0; }
    .brand-title { font-size:17px; font-weight:600; }
    .brand-sub { font-size:12px; color:var(--muted); margin-top:2px; }
    .alert { display:none; background:var(--error-bg); border:1px solid var(--error-border); color:var(--error-text); font-size:13px; line-height:1.45; padding:10px 12px; border-radius:8px; margin-bottom:18px; }
    .alert.visible { display:block; }
    .field { margin-bottom:16px; }
    label { display:block; font-size:13px; color:var(--muted); margin-bottom:6px; }
    input[type="email"],input[type="password"] { width:100%; padding:10px 12px; font-size:14px; color:var(--text); background:#0f172a; border:1px solid var(--border); border-radius:8px; outline:none; }
    input:focus { border-color:var(--accent); }
    .row { display:flex; align-items:center; justify-content:space-between; font-size:13px; color:var(--muted); margin:6px 0 22px; }
    .checkbox { display:flex; align-items:center; gap:8px; cursor:pointer; }
    .help-link { color:#60a5fa; text-decoration:none; }
    button { width:100%; padding:11px 14px; font-size:14px; font-weight:600; border-radius:8px; cursor:pointer; border:none; }
    .btn-primary { background:var(--accent); color:#fff; }
    .btn-primary:hover { background:var(--accent-hover); }
    .divider { display:flex; align-items:center; gap:12px; color:var(--muted); font-size:12px; margin:18px 0; }
    .divider::before,.divider::after { content:""; flex:1; height:1px; background:var(--border); }
    .btn-sso { background:transparent; color:var(--text); border:1px solid var(--border); font-weight:500; }
    .footer { margin-top:20px; text-align:center; font-size:12px; color:#64748b; }
  </style>
</head>
<body>
  <main class="card">
    <div class="brand">
      <div class="logo" aria-hidden="true"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2"><polygon points="5 3 19 12 5 21 5 3"></polygon></svg></div>
      <div><div class="brand-title">StreamAsset Hub</div><div class="brand-sub">Corporate Media &amp; Distribution Portal</div></div>
    </div>
    <div id="alert" class="alert" role="alert"></div>
    <form id="loginForm" autocomplete="off">
      <div class="field"><label for="email">Corporate Email</label><input id="email" type="email" placeholder="name@company.internal" required></div>
      <div class="field"><label for="password">Password</label><input id="password" type="password" placeholder="••••••••••••" required></div>
      <div class="row"><label class="checkbox"><input type="checkbox"><span>Keep session active</span></label><a href="#" class="help-link" id="resetLink">Reset access</a></div>
      <button type="submit" class="btn-primary" id="submitBtn">Sign In</button>
    </form>
    <div class="divider">or</div>
    <button type="button" class="btn-sso" id="ssoBtn">Continue with Enterprise SSO</button>
  </main>
  <footer class="footer">Internal DAM Node · Authorized personnel only · v4.18.2</footer>
  <script>
    const alertBox=document.getElementById('alert'),submitBtn=document.getElementById('submitBtn');
    const showError=(m)=>{alertBox.textContent=m;alertBox.classList.add('visible');};
    document.getElementById('loginForm').addEventListener('submit',(e)=>{e.preventDefault();alertBox.classList.remove('visible');submitBtn.disabled=true;submitBtn.textContent='Verifying credentials...';setTimeout(()=>{submitBtn.disabled=false;submitBtn.textContent='Sign In';showError('Authentication failed. Invalid credentials or account not provisioned.');},650);});
    document.getElementById('ssoBtn').addEventListener('click',()=>showError('SSO gateway unavailable from public network. Connect via corporate VPN.'));
    document.getElementById('resetLink').addEventListener('click',(e)=>{e.preventDefault();showError('Self-service password reset is disabled. Contact your system administrator.');});
  </script>
</body>
</html>
HTML_DECOY
    chown -R www-data:www-data /var/www/decoy 2>/dev/null || true
    chmod -R 755 /var/www/decoy

    # Чистим старые конфликты nginx на 443 и настраиваем cf-decoy с mTLS
    rm -f /etc/nginx/bobarev-cf-stream.conf /etc/nginx/conf.d/bobarev-cf-ws.conf /etc/nginx/conf.d/xray-selfsteal.conf /etc/nginx/sites-enabled/default
    sed -i '/bobarev-cf-stream\.conf/d' /etc/nginx/nginx.conf 2>/dev/null || true
    local ngx_ver h2_param=" http2" h2_dir=""
    ngx_ver=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
    if [ -n "$ngx_ver" ] && [ "$(printf '%s\n1.25.1\n' "$ngx_ver" | sort -V | head -n 1)" = "1.25.1" ]; then
        h2_param=""
        h2_dir=$'\n    http2 on;'
    fi

    cat << NGINX_CF > /etc/nginx/sites-available/cf-decoy
server {
    listen 443 ssl${h2_param};
    listen [::]:443 ssl${h2_param};${h2_dir}
    server_name ${cf_dom};
    server_tokens off;

    ssl_certificate /etc/ssl/cf/origin.crt;
    ssl_certificate_key /etc/ssl/cf/origin.key;

    ssl_client_certificate /etc/ssl/cf/cloudflare-aop.pem;
    ssl_verify_client on;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_tickets off;

    root /var/www/decoy;
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ^~ ${x_path} {
        proxy_pass http://127.0.0.1:${x_in_port};
        proxy_http_version 1.1;
        $([ "$x_trans" = "ws" ] && printf 'proxy_set_header Upgrade $http_upgrade;\n        proxy_set_header Connection "upgrade";' || printf 'proxy_set_header Connection "";')
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

        proxy_buffering off;
        proxy_request_buffering off;
        gzip off;
        client_max_body_size 0;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
NGINX_CF
    ln -sf /etc/nginx/sites-available/cf-decoy /etc/nginx/sites-enabled/cf-decoy

    local cf_dec="none" cf_enc="none" cf_enc_algo="none"
    if prompt_yn "Включить постквантовое шифрование PQC VLESS (ML-KEM-768) поверх CDN? (стандарт по умолчанию, скрывает UUID/SNI от Cloudflare)" "true"; then
        local cf_pqc_res
        cf_pqc_res=$(generate_vless_pqc_keys)
        IFS='|' read -r cf_enc_algo cf_dec cf_enc <<< "$cf_pqc_res"
        if [ -z "$cf_dec" ] || [ -z "$cf_enc" ]; then
            echo -e "${C_YELLOW} Не удалось сгенерировать ключи через xray vlessenc — используется encryption=none.${C_RESET}"
            cf_dec="none"
            cf_enc="none"
            cf_enc_algo="none"
        else
            echo -e "${C_GREEN} ✔ Включён PQC VLESS Encryption (${cf_enc_algo}).${C_RESET}"
        fi
    fi

    render_xray_cloudflare_nginx_mtls_config "$x_in_port" "$XRAY_UUID" "$x_path" "$out_m" "$x_trans" "$cf_dec"

    if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
        echo -e "${C_RED} Ошибка проверки /etc/xray/config.json.${C_RESET}"
        return 1
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    if ! nginx -t || ! systemctl enable --now nginx || ! systemctl restart nginx; then
        echo -e "${C_RED} Ошибка запуска nginx. Проверьте /etc/nginx/sites-available/cf-decoy.${C_RESET}"
        return 1
    fi

    if command -v ufw >/dev/null 2>&1; then
        if prompt_yn "Закрыть 443/tcp в UFW только для официальных IP-подсетей Cloudflare (CF-Only)?" "true"; then
            apply_cloudflare_only_ufw_port "443" "true"
        else
            apply_cloudflare_only_ufw_port "443" "false"
        fi
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="cloudflare_cdn_nginx_mtls"
CF_CDN_DOMAIN="${cf_dom}"
CF_LISTEN_PORT="443"
CF_XRAY_LOCAL_PORT="${x_in_port}"
CF_TRANSPORT="${x_trans}"
CF_XHTTP_PATH="${x_path}"
CF_CLEAN_IP="${CF_CLEAN_IP:-104.16.132.229}"
CF_VLESS_DEC="${cf_dec}"
CF_VLESS_ENC="${cf_enc}"
CF_VLESS_ALGO="${cf_enc_algo}"
VLESS_OUT_MODE="${out_m}"
EOF
    chmod 600 /etc/default/bobarev-cascade

    if prompt_yn "Провести автотест и поиск рабочего Anycast IP Cloudflare (${x_trans^^}) прямо сейчас?" "true"; then
        if scan_cloudflare_anycast_101_interactive "$cf_dom" "$x_path"; then
            sed -i '/^CF_CLEAN_IP=/d;/^CF_CLEAN_PORT=/d' /etc/default/bobarev-cascade 2>/dev/null || true
            printf 'CF_CLEAN_IP="%s"\n' "$SCANNED_CF_CLEAN_IP" >> /etc/default/bobarev-cascade
            printf 'CF_CLEAN_PORT="%s"\n' "${SCANNED_CF_CLEAN_PORT:-443}" >> /etc/default/bobarev-cascade
            chmod 600 /etc/default/bobarev-cascade
            echo -e "${C_GREEN} ✔ Найденный IP (${SCANNED_CF_CLEAN_IP}) сохранён в резервную ссылку.${C_RESET}"
        fi
    fi

    print_cloudflare_nginx_mtls_links
}

setup_cloudflare_tunnel_cloudflared_wizard() {
    echo -e "${C_CYAN} === CLOUDFLARE TUNNEL (CLOUDFLARED) — 0 ОТКРЫТЫХ ПОРТОВ + ML-KEM-768 ===${C_RESET}\n"
    ensure_xray_installed || return 1

    # 1. Установка cloudflared (официальный релиз)
    if [ ! -x /usr/local/bin/cloudflared ] && ! command -v cloudflared >/dev/null 2>&1; then
        echo -e "${C_BLUE} Загрузка официального клиента cloudflared...${C_RESET}"
        local arch cf_arch="amd64"
        arch=$(uname -m)
        case "$arch" in
            x86_64|amd64) cf_arch="amd64" ;;
            aarch64|arm64) cf_arch="arm64" ;;
            armv7l|armhf) cf_arch="arm" ;;
        esac
        local cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${cf_arch}"
        if ! curl -fsSL --max-time 60 "$cf_url" -o /usr/local/bin/cloudflared; then
            echo -e "${C_RED} ✘ Не удалось скачать cloudflared (${cf_url}).${C_RESET}"
            return 1
        fi
        chmod +x /usr/local/bin/cloudflared
        echo -e "${C_GREEN} ✔ cloudflared установлен: $(/usr/local/bin/cloudflared --version 2>/dev/null | head -n 1)${C_RESET}"
    fi
    local cf_bin
    cf_bin=$(command -v cloudflared 2>/dev/null || echo "/usr/local/bin/cloudflared")

    # 2. Токен туннеля (можно вставить как сам токен, так и всю команду cloudflared service install ...)
    local raw_token="" cf_token=""
    prompt_default "Вставьте Tunnel Token (или целиком команду 'cloudflared service install ...'):" "" raw_token
    if [ "$MODULE_CANCELED" = true ] || [ -z "$raw_token" ]; then return 0; fi
    cf_token=$(printf '%s' "$raw_token" | awk '{print $NF}' | tr -d "\"'\r\n[:space:]")
    if [ -z "$cf_token" ] || [ "${#cf_token}" -lt 20 ]; then
        echo -e "${C_RED} ✘ Некорректный токен Cloudflare Tunnel.${C_RESET}"
        return 1
    fi

    # 3. Домен из Published application routes
    local cf_dom=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cf_dom="${CF_CDN_DOMAIN:-}"
    fi
    prompt_default "Домен, привязанный в Cloudflare Zero Trust -> Published application routes:" "$cf_dom" cf_dom
    if [ "$MODULE_CANCELED" = true ] || [ -z "$cf_dom" ]; then return 0; fi
    cf_dom=$(printf '%s' "$cf_dom" | tr -d '[:space:]')

    # 4. Транспорт и путь
    local tr_choice="" x_trans="ws"
    if ! smart_menu "Транспорт внутри Cloudflare Tunnel" "Выберите транспорт для Xray на 127.0.0.1:10000:" 14 "$WT_WIDTH" 2 "tr_choice" \
        "1" " WebSocket (рекомендуется для cloudflared — работает напрямую из коробки)" \
        "2" " XHTTP (packet-up — современный SplitHTTP)"; then
        return 0
    fi
    [ "$tr_choice" = "2" ] && x_trans="xhttp"

    local rnd_suf x_path
    rnd_suf=$(openssl rand -hex 3 2>/dev/null || echo "a7f2c1")
    x_path="/api/v1/stream-${rnd_suf}"
    prompt_default "Секретный путь (Path) для Xray (укажите такой же или общий с маршрутом):" "$x_path" x_path
    [ "$MODULE_CANCELED" = true ] && return 0
    [ -z "$x_path" ] && x_path="/api/v1/stream-${rnd_suf}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"

    # 5. Протокол туннеля cloudflared (в РФ стабильнее http2)
    local proto_choice="" cf_proto="auto"
    if ! smart_menu "Протокол исходящего туннеля cloudflared" "Как cloudflared подключается к серверам Cloudflare?" 14 "$WT_WIDTH" 2 "proto_choice" \
        "1" " HTTP/2 (--protocol http2 — рекомендуется для серверов в РФ / за ТСПУ)" \
        "2" " Авто / QUIC (подходит для зарубежных VPS)"; then
        return 0
    fi
    [ "$proto_choice" = "1" ] && cf_proto="http2"

    # 6. Куда выпускать трафик с Xray
    local out_choice="" out_m="direct"
    if ! smart_menu "Выход в интернет для Xray за Cloudflare Tunnel" "Куда Xray должен отправлять расшифрованный трафик?" 17 "$WT_WIDTH" 4 "out_choice" \
        "1" " Чистый IP самого VPS (Напрямую — Dual-Stack)" \
        "2" " Через Cloudflare MASQUE L3 (usque0 TUN — рекомендуется для зарубежного VPS)" \
        "3" " Через Cloudflare MASQUE L4 (Usque 127.0.0.1:1080 SOCKS5)" \
        "4" " Через Tailscale Exit Node (если cloudflared запущен в РФ/дома)"; then
        return 0
    fi
    case "$out_choice" in
        1)
            if is_usque_tun_active; then
                disable_usque_nativetun_gateway
            fi
            silent_run systemctl stop usque.service 2>/dev/null || true
            silent_run systemctl disable usque.service 2>/dev/null || true
            out_m="direct"
            ;;
        2)
            silent_run systemctl stop usque.service 2>/dev/null || true
            silent_run systemctl disable usque.service 2>/dev/null || true
            setup_usque_nativetun_gateway || return 1
            out_m="masque"
            ;;
        3)
            if is_usque_tun_active; then
                disable_usque_nativetun_gateway
            fi
            install_and_setup_usque "l4-socks" "false" || return 1
            out_m="masque"
            ;;
        4) out_m="tailscale_exit" ;;
    esac

    ensure_or_init_global_vless_inbound_interactive "Cloudflare Tunnel (cloudflared)" || return 1
    load_global_vless_credentials || true

    local cf_dec="none" cf_enc="none" cf_enc_algo="none"
    if prompt_yn "Включить постквантовое шифрование PQC VLESS (ML-KEM-768)? (скрывает UUID и адреса от Cloudflare)" "true"; then
        local cf_pqc_res
        cf_pqc_res=$(generate_vless_pqc_keys)
        IFS='|' read -r cf_enc_algo cf_dec cf_enc <<< "$cf_pqc_res"
        if [ -z "$cf_dec" ] || [ -z "$cf_enc" ]; then
            cf_dec="none"
            cf_enc="none"
            cf_enc_algo="none"
        else
            echo -e "${C_GREEN} ✔ Включён PQC VLESS Encryption (${cf_enc_algo}).${C_RESET}"
        fi
    fi

    local x_in_port="10000"
    render_xray_cloudflare_nginx_mtls_config "$x_in_port" "$XRAY_UUID" "$x_path" "$out_m" "$x_trans" "$cf_dec"
    if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
        echo -e "${C_RED} ✘ Ошибка проверки /etc/xray/config.json.${C_RESET}"
        return 1
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    # Отключаем стандартный cloudflared.service если был, и создаем управляемый bobarev-cloudflared.service
    systemctl disable --now cloudflared.service >/dev/null 2>&1 || true
    local proto_flag=""
    [ "$cf_proto" = "http2" ] && proto_flag="--protocol http2 "
    cat << CF_SVC > /etc/systemd/system/bobarev-cloudflared.service
[Unit]
Description=Bobarev Cloudflare Tunnel (cloudflared)
After=network-online.target bobarev-xray.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${cf_bin} tunnel --no-autoupdate ${proto_flag}run --token ${cf_token}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
CF_SVC
    chmod 600 /etc/systemd/system/bobarev-cloudflared.service
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable --now bobarev-cloudflared.service >/dev/null 2>&1 || true

    if command -v ufw >/dev/null 2>&1; then
        if prompt_yn "Закрыть порты 80/tcp и 443/tcp в UFW (чтобы на публичном IP осталось 0 открытых портов)?" "true"; then
            ufw delete allow 80/tcp >/dev/null 2>&1 || true
            ufw delete allow 443/tcp >/dev/null 2>&1 || true
            ufw deny 80/tcp >/dev/null 2>&1 || true
            ufw deny 443/tcp >/dev/null 2>&1 || true
            echo -e "${C_GREEN} ✔ Порты 80 и 443 закрыты в UFW — туннель работает только через исходящее подключение cloudflared.${C_RESET}"
        fi
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="cloudflare_tunnel_cloudflared"
CF_CDN_DOMAIN="${cf_dom}"
CF_LISTEN_PORT="443"
CF_XRAY_LOCAL_PORT="${x_in_port}"
CF_TRANSPORT="${x_trans}"
CF_XHTTP_PATH="${x_path}"
CF_CLEAN_IP="${CF_CLEAN_IP:-104.16.132.229}"
CF_VLESS_DEC="${cf_dec}"
CF_VLESS_ENC="${cf_enc}"
CF_VLESS_ALGO="${cf_enc_algo}"
VLESS_OUT_MODE="${out_m}"
EOF
    chmod 600 /etc/default/bobarev-cascade

    echo -e "\n${C_GREEN} ✔ Cloudflare Tunnel (bobarev-cloudflared.service) запущен!${C_RESET}"
    echo -e "${C_CYAN} Настройка в Cloudflare Zero Trust -> Tunnels -> Published application routes:${C_RESET}"
    echo -e "  • Public hostname: ${C_BOLD}${cf_dom}${C_RESET}"
    echo -e "  • Service Type:    ${C_BOLD}HTTP${C_RESET}"
    echo -e "  • URL:             ${C_BOLD}127.0.0.1:${x_in_port}${C_RESET}\n"

    print_cloudflare_nginx_mtls_links
}

render_xray_universal_cdn_config() {
    local x_in_port="${1:-10000}"
    local x_uuid="$2"
    local x_path="${3:-/api/v2/feed.json}"
    local out_m="${4:-direct}"
    local dec_key="${5:-${CF_VLESS_DEC:-none}}"
    local cdn_dom="${6:-${CF_CDN_DOMAIN:-}}"
    local sess_key="${7:-${CDN_SESS_KEY:-s_id}}"
    local seq_key="${8:-${CDN_SEQ_KEY:-q_id}}"
    local pad_key="${9:-${CDN_PAD_KEY:-p_id}}"
    local pad_hdr="${10:-${CDN_PAD_HDR:-X-Req-Pad}}"
    local cookie_val="${11:-${CDN_COOKIE:-}}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    [ -z "$cookie_val" ] && cookie_val=$(openssl rand -hex 12 2>/dev/null || echo "a1b2c3d4e5f6")

    local out_json="" rule_out_tag="direct"
    if [ "$out_m" = "masque" ]; then
        if is_usque_tun_active; then
            out_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "mark": 520, "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }'
        else
            out_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "dialerProxy": "usque-raw", "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    {
      "tag": "usque-raw",
      "protocol": "socks",
      "settings": { "servers": [{ "address": "127.0.0.1", "port": 1080 }] }
    },
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }'
        fi
        rule_out_tag="masque-out"
    elif [ "$out_m" = "wg0" ]; then
        out_json='{
      "tag": "wg0-out",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "interface": "wg0", "domainStrategy": "UseIPv4", "tcpNoDelay": true } }
    },
    { "tag": "block", "protocol": "blackhole" }'
        rule_out_tag="wg0-out"
    else
        out_json='{
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": { "sockopt": { "domainStrategy": "AsIs", "tcpNoDelay": true } }
    },
    { "tag": "block", "protocol": "blackhole" }'
    fi

    mkdir -p /etc/xray
    python3 - "$x_in_port" "$x_uuid" "$x_path" "$dec_key" "$cdn_dom" "$sess_key" "$seq_key" "$pad_key" "$pad_hdr" "$cookie_val" "$rule_out_tag" "$out_json" << 'PY_XRAY_UCDN'
import json, sys

x_in_port = int(sys.argv[1])
x_uuid = sys.argv[2]
x_path = sys.argv[3]
dec_key = sys.argv[4]
cdn_dom = sys.argv[5]
sess_key = sys.argv[6]
seq_key = sys.argv[7]
pad_key = sys.argv[8]
pad_hdr = sys.argv[9]
cookie_val = sys.argv[10]
rule_out_tag = sys.argv[11]
outbounds = json.loads("[" + sys.argv[12] + "]")

extra_obj = {
    "mode": "packet-up",
    "path": x_path,
    "xmux": {
        "maxConcurrency": "8-16",
        "maxConnections": 0
    },
    "seqKey": seq_key,
    "seqPlacement": "query",
    "sessionKey": sess_key,
    "sessionPlacement": "query",
    "sessionIDKey": sess_key,
    "sessionIDPlacement": "query",
    "sessionIDLength": "16-32",
    "sessionIDTable": "Base62",
    "xPaddingKey": pad_key,
    "xPaddingHeader": pad_hdr,
    "xPaddingMethod": "tokenish",
    "xPaddingPlacement": "header",
    "xPaddingBytes": "50-150",
    "xPaddingObfsMode": True,
    "uplinkHTTPMethod": "POST",
    "uplinkDataPlacement": "body",
    "downloadHTTPMethod": "GET",
    "noSSEHeader": True,
    "noGRPCHeader": True,
    "scMaxBufferedPosts": 100,
    "scMaxEachPostBytes": 3000000,
    "scMinPostsIntervalMs": "5-10",
    "serverMaxHeaderBytes": 32768,
    "headers": {
        "Origin": f"https://{cdn_dom}" if cdn_dom else "https://example.com",
        "Referer": f"https://{cdn_dom}/" if cdn_dom else "https://example.com/",
        "User-Agent": "Mozilla/5.0",
        "Cookie": f"session_id={cookie_val}"
    }
}

cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": [
        {
            "tag": "xhttp-cdn-in",
            "listen": "127.0.0.1",
            "port": x_in_port,
            "protocol": "vless",
            "settings": {
                "clients": [{"id": x_uuid}],
                "decryption": dec_key
            },
            "streamSettings": {
                "network": "xhttp",
                "security": "none",
                "xhttpSettings": {
                    "mode": "packet-up",
                    "path": x_path,
                    "noSSEHeader": True,
                    "noGRPCHeader": True,
                    "scMaxBufferedPosts": 100,
                    "scMaxEachPostBytes": 3000000,
                    "scMaxConcurrentPosts": 10,
                    "scMinPostsIntervalMs": 5,
                    "serverMaxHeaderBytes": 32768,
                    "extra": extra_obj
                }
            },
            "sniffing": {
                "enabled": True,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": True
            }
        }
    ],
    "outbounds": outbounds,
    "routing": {
        "domainStrategy": "AsIs",
        "rules": [
            {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"},
            {"type": "field", "inboundTag": ["xhttp-cdn-in"], "outboundTag": rule_out_tag}
        ]
    }
}

with open("/etc/xray/config.json", "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY_XRAY_UCDN
    chmod 600 /etc/xray/config.json
}

print_universal_cdn_links() {
    load_global_vless_credentials || true
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    local cf_dom="${CF_CDN_DOMAIN:-}"
    local x_uuid="${XRAY_UUID:-}"
    local x_path="${CF_XHTTP_PATH:-/api/v2/feed.json}"
    local x_enc="${CF_VLESS_ENC:-none}"
    local sess_key="${CDN_SESS_KEY:-s_id}"
    local seq_key="${CDN_SEQ_KEY:-q_id}"
    local pad_key="${CDN_PAD_KEY:-p_id}"
    local pad_hdr="${CDN_PAD_HDR:-X-Req-Pad}"
    local cookie_val="${CDN_COOKIE:-}"
    local hname
    hname=$(hostname -s 2>/dev/null || echo "VPS")

    if [ -z "$cf_dom" ] || [ -z "$x_uuid" ]; then
        echo -e "${C_YELLOW} Универсальный CDN ещё не настроен (запустите пункт 8).${C_RESET}"
        return 0
    fi

    local edge_ips=()
    if command -v dig >/dev/null 2>&1; then
        while IFS= read -r ip_line; do
            [[ "$ip_line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && edge_ips+=("$ip_line")
        done < <(dig +short A "$cf_dom" 2>/dev/null || true)
    fi
    if [ "${#edge_ips[@]}" -eq 0 ]; then
        while IFS= read -r ip_line; do
            [[ "$ip_line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && edge_ips+=("$ip_line")
        done < <(getent ahostsv4 "$cf_dom" 2>/dev/null | awk '{print $1}' | sort -u || true)
    fi

    local extra_encoded enc_path enc_q
    enc_path=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$x_path")
    enc_q=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe='._-~'))" "$x_enc")
    extra_encoded=$(python3 - "$x_path" "$cf_dom" "$sess_key" "$seq_key" "$pad_key" "$pad_hdr" "$cookie_val" << 'PY_EXTRA'
import json, sys, urllib.parse
x_path, cf_dom, sess_key, seq_key, pad_key, pad_hdr, cookie_val = sys.argv[1:8]
extra = {
    "mode": "packet-up",
    "path": x_path,
    "xmux": {"maxConcurrency": "8-16", "maxConnections": 0},
    "seqKey": seq_key,
    "seqPlacement": "query",
    "sessionKey": sess_key,
    "sessionPlacement": "query",
    "sessionIDKey": sess_key,
    "sessionIDPlacement": "query",
    "sessionIDLength": "16-32",
    "sessionIDTable": "Base62",
    "xPaddingKey": pad_key,
    "xPaddingHeader": pad_hdr,
    "xPaddingMethod": "tokenish",
    "xPaddingPlacement": "header",
    "xPaddingBytes": "50-150",
    "xPaddingObfsMode": True,
    "uplinkHTTPMethod": "POST",
    "uplinkDataPlacement": "body",
    "downloadHTTPMethod": "GET",
    "noSSEHeader": True,
    "noGRPCHeader": True,
    "scMaxBufferedPosts": 100,
    "scMaxEachPostBytes": 3000000,
    "scMinPostsIntervalMs": "5-10",
    "serverMaxHeaderBytes": 32768,
    "headers": {
        "Origin": f"https://{cf_dom}",
        "Referer": f"https://{cf_dom}/",
        "User-Agent": "Mozilla/5.0",
        "Cookie": f"session_id={cookie_val}"
    }
}
print(urllib.parse.quote(json.dumps(extra, separators=(",", ":")), safe=""))
PY_EXTRA
)

    local link_dom="vless://${x_uuid}@${cf_dom}:443?type=xhttp&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&mode=packet-up&security=tls&fp=firefox&alpn=h2&sni=${cf_dom}&extra=${extra_encoded}#${hname}-CDN-XHTTP"

    echo -e "\n${C_CYAN} === УНИВЕРСАЛЬНЫЙ CDN (TurboFlare / Selectel / Timeweb / VK Cloud + XHTTP Obfs) ===${C_RESET}"
    echo -e " Домен: ${C_BOLD}${C_GREEN}${cf_dom}:443${C_RESET} | Внутренний Xray: 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000} | Path: ${x_path}"
    echo -e " Параметры обфускации: sessionKey=${sess_key} | seqKey=${seq_key} | Header=${pad_hdr}"
    echo -e "\n ${C_GREEN}1) Основная ссылка через домен CDN (Xray 26.x / Happ / v2rayNG / Incy):${C_RESET}"
    echo -e " ${C_BOLD}${C_GREEN}${link_dom}${C_RESET}"

    if [ "${#edge_ips[@]}" -gt 0 ]; then
        echo -e "\n ${C_YELLOW}2) Ссылки с жёстким Edge-IP (для проверки под белыми списками — выберите лучший IP):${C_RESET}"
        local eip
        for eip in "${edge_ips[@]:0:3}"; do
            local link_eip="vless://${x_uuid}@${eip}:443?type=xhttp&encryption=${enc_q}&path=${enc_path}&host=${cf_dom}&mode=packet-up&security=tls&fp=firefox&alpn=h2&sni=${cf_dom}&extra=${extra_encoded}#${hname}-CDN-${eip}"
            echo -e "   • Edge ${eip}: ${C_BOLD}${C_YELLOW}${link_eip}${C_RESET}"
        done
    else
        echo -e "\n ${C_YELLOW}2) Edge-IP пока не определились через DNS (проверьте позже: dig +short ${cf_dom}).${C_RESET}"
    fi

    echo -e "\n${C_CYAN} Чек-лист панели TurboFlare / российского CDN:${C_RESET}"
    echo -e "  • Адрес источника (Origin): <IP_VPS>:443 (именно IP и :443, не домен!)"
    echo -e "  • Использовать HTTPS при запросе к источникам: ВКЛ"
    echo -e "  • Обслуживать устаревший кэш при недоступности: ВЫКЛ"
    echo -e "  • Кешировать с учётом query string: ВКЛ (обязательно!)"
    echo -e "  • Кешировать с учётом cookies: ВЫКЛ"
    echo -e "\n${C_CYAN} Проверка цепочки после перевода DNS:${C_RESET}"
    echo -e "  • Корень (200 заглушка): curl -skI \"https://${cf_dom}/\" | head -10"
    echo -e "  • Xray (400/404 + ${pad_hdr}): curl -skI \"https://${cf_dom}${x_path}?${sess_key}=test\" | head -10\n"
}

setup_universal_cdn_xhttp_wizard() {
    echo -e "${C_CYAN} === УНИВЕРСАЛЬНЫЙ CDN (TURBOFLARE / SELECTEL / TIMEWEB) + XHTTP OBFS ===${C_RESET}\n"
    ensure_xray_installed || return 1
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq nginx curl python3 ufw dnsutils >/dev/null 2>&1 || true

    local cf_dom="" x_in_port="10000"
    local cur_dom=""
    [ -f /etc/default/bobarev-cascade ] && cur_dom=$(awk -F= '$1=="CF_CDN_DOMAIN"{gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
    prompt_default "1/4. Ваш домен (для TurboFlare нужен корневой домен, не .ru, например site.space):" "${cur_dom}" cf_dom
    if [ "$MODULE_CANCELED" = true ] || [ -z "$cf_dom" ]; then return 0; fi
    cf_dom=$(printf '%s' "$cf_dom" | tr -d '[:space:]')

    local rnd_p rnd_s rnd_q rnd_pad rnd_hdr rnd_ck
    rnd_p=$(openssl rand -hex 3 2>/dev/null || echo "a7f2c1")
    rnd_s=$(openssl rand -hex 2 2>/dev/null || echo "91")
    rnd_q=$(openssl rand -hex 2 2>/dev/null || echo "4b")
    rnd_pad=$(openssl rand -hex 2 2>/dev/null || echo "8e")
    rnd_hdr="X-Req-$(openssl rand -hex 2 2>/dev/null || echo "7a")"
    rnd_ck=$(openssl rand -hex 12 2>/dev/null || echo "a1b2c3d4e5f6")

    local x_path="/api/v2/feed-${rnd_p}.json"
    prompt_default "2/4. Уникальный Path (имитация JSON/API, не дефолтный):" "$x_path" x_path
    [ "$MODULE_CANCELED" = true ] && return 0
    [ -z "$x_path" ] && x_path="/api/v2/feed-${rnd_p}.json"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"

    prompt_default "3/4. Локальный порт Xray (127.0.0.1):" "10000" x_in_port
    [ "$MODULE_CANCELED" = true ] && return 0
    [ -z "$x_in_port" ] && x_in_port="10000"

    local sess_key="s_${rnd_s}" seq_key="q_${rnd_q}" pad_key="p_${rnd_pad}"

    audit_and_clean_stale_tunnel_processes "Universal CDN (Nginx -> Xray 127.0.0.1:${x_in_port})" "/etc/xray/config\\.json|/usr/local/bin/usque" || return 0
    ensure_or_init_global_vless_inbound_interactive "Универсальный CDN (XHTTP Obfs)" || return 1
    load_global_vless_credentials || true

    local out_m="direct" out_choice=""
    if smart_menu "4/4. Выбор выхода в интернет с этого VPS" "Как выпускать трафик после Xray?" 17 "$WT_WIDTH" 4 "out_choice" \
        "1" " Чистый IP самого VPS (Direct)" \
        "2" " Через Cloudflare MASQUE L3 (usque0 TUN)" \
        "3" " Через Cloudflare MASQUE L4 (Usque 127.0.0.1:1080 SOCKS5)" \
        "4" " Через WireGuard (wg0)"; then
        case "$out_choice" in
            1)
                if is_usque_tun_active; then
                    disable_usque_nativetun_gateway
                fi
                silent_run systemctl stop usque.service 2>/dev/null || true
                silent_run systemctl disable usque.service 2>/dev/null || true
                out_m="direct"
                ;;
            2)
                silent_run systemctl stop usque.service 2>/dev/null || true
                silent_run systemctl disable usque.service 2>/dev/null || true
                setup_usque_nativetun_gateway || return 1
                out_m="masque"
                ;;
            3)
                if is_usque_tun_active; then
                    disable_usque_nativetun_gateway
                fi
                if install_and_setup_usque "l4-socks" "false"; then
                    out_m="masque"
                fi
                ;;
            4)
                if is_usque_tun_active; then
                    disable_usque_nativetun_gateway
                fi
                if setup_hybrid_wg_routing; then
                    out_m="wg0"
                fi
                ;;
        esac
    fi

    # TLS-сертификат для связки CDN <-> Origin (без mTLS, подходит для TurboFlare/Timeweb/Selectel)
    mkdir -p /etc/ssl/cdn
    local tls_choice=""
    if smart_menu "TLS-сертификат на Origin (:443)" "Какой сертификат установить в Nginx для связи с CDN?" 14 "$WT_WIDTH" 2 "tls_choice" \
        "1" " Самоподписанный на 10 лет (рекомендуется для TurboFlare — не протухает)" \
        "2" " Свой сертификат / Let's Encrypt"; then
        if [ "$tls_choice" = "2" ]; then
            ensure_cloudflare_tls_cert "$cf_dom" "true" || true
            if [ -s "${CF_ACTIVE_SSL_CERT:-}" ] && [ -s "${CF_ACTIVE_SSL_KEY:-}" ]; then
                cp -f "$CF_ACTIVE_SSL_CERT" /etc/ssl/cdn/origin.crt
                cp -f "$CF_ACTIVE_SSL_KEY" /etc/ssl/cdn/origin.key
                chmod 600 /etc/ssl/cdn/origin.key
            fi
        fi
    fi
    if [ ! -s /etc/ssl/cdn/origin.crt ] || [ ! -s /etc/ssl/cdn/origin.key ]; then
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
            -keyout /etc/ssl/cdn/origin.key \
            -out /etc/ssl/cdn/origin.crt \
            -subj "/CN=${cf_dom}" >/dev/null 2>&1 || return 1
        chmod 600 /etc/ssl/cdn/origin.key
        echo -e "${C_GREEN} ✔ Сгенерирован самоподписанный TLS-сертификат на 10 лет для ${cf_dom}.${C_RESET}"
    fi

    # Заглушка (рандомная HTML5-тема)
    mkdir -p /var/www/decoy
    if [ ! -s /var/www/decoy/index.html ] || prompt_yn "Сгенерировать свежий сайт-заглушку в /var/www/decoy?" "true"; then
        generate_random_selfsteal_html "/var/www/decoy"
    fi
    chown -R www-data:www-data /var/www/decoy 2>/dev/null || true
    chmod -R 755 /var/www/decoy

    # Останавливаем cloudflared, если ранее был включён Tunnel
    silent_run systemctl stop bobarev-cloudflared.service 2>/dev/null || true
    silent_run systemctl disable bobarev-cloudflared.service 2>/dev/null || true

    rm -f /etc/nginx/bobarev-cf-stream.conf /etc/nginx/conf.d/bobarev-cf-ws.conf /etc/nginx/conf.d/xray-selfsteal.conf /etc/nginx/sites-enabled/default
    sed -i '/bobarev-cf-stream\.conf/d' /etc/nginx/nginx.conf 2>/dev/null || true
    local ngx_ver h2_param=" http2" h2_dir=""
    ngx_ver=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
    if [ -n "$ngx_ver" ] && [ "$(printf '%s\n1.25.1\n' "$ngx_ver" | sort -V | head -n 1)" = "1.25.1" ]; then
        h2_param=""
        h2_dir=$'\n    http2 on;'
    fi

    cat << NGINX_UCDN > /etc/nginx/sites-available/cf-decoy
server {
    listen 80;
    listen [::]:80;
    listen 443 ssl${h2_param};
    listen [::]:443 ssl${h2_param};${h2_dir}
    server_name ${cf_dom} _;
    server_tokens off;

    ssl_certificate /etc/ssl/cdn/origin.crt;
    ssl_certificate_key /etc/ssl/cdn/origin.key;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_tickets off;

    add_header Cache-Control "no-store,no-cache,must-revalidate" always;
    add_header Surrogate-Control "no-store" always;
    add_header Pragma "no-cache" always;

    root /var/www/decoy;
    index index.html;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location ^~ ${x_path} {
        if (\$arg_${sess_key} = "") {
            return 404;
        }
        proxy_pass http://127.0.0.1:${x_in_port};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

        proxy_buffering off;
        proxy_request_buffering off;
        gzip off;
        client_max_body_size 0;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
NGINX_UCDN
    ln -sf /etc/nginx/sites-available/cf-decoy /etc/nginx/sites-enabled/cf-decoy

    local cf_dec="none" cf_enc="none" cf_enc_algo="none"
    if prompt_yn "Включить постквантовое шифрование PQC VLESS (ML-KEM-768) поверх CDN? (рекомендуется для Xray 26.x / Happ)" "true"; then
        local cf_pqc_res
        cf_pqc_res=$(generate_vless_pqc_keys)
        IFS='|' read -r cf_enc_algo cf_dec cf_enc <<< "$cf_pqc_res"
        if [ -z "$cf_dec" ] || [ -z "$cf_enc" ]; then
            cf_dec="none"
            cf_enc="none"
            cf_enc_algo="none"
        else
            echo -e "${C_GREEN} ✔ Включён PQC VLESS Encryption (${cf_enc_algo}).${C_RESET}"
        fi
    fi

    render_xray_universal_cdn_config "$x_in_port" "$XRAY_UUID" "$x_path" "$out_m" "$cf_dec" "$cf_dom" "$sess_key" "$seq_key" "$pad_key" "$pad_hdr" "$rnd_ck"
    if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
        echo -e "${C_RED} ✘ Ошибка проверки /etc/xray/config.json.${C_RESET}"
        return 1
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    if ! nginx -t || ! systemctl enable --now nginx || ! systemctl restart nginx; then
        echo -e "${C_RED} ✘ Ошибка запуска nginx. Проверьте /etc/nginx/sites-available/cf-decoy.${C_RESET}"
        return 1
    fi

    if command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null 2>&1 || true
        ufw allow 443/tcp >/dev/null 2>&1 || true
        echo -e "${C_GREEN} ✔ Порты 80/tcp и 443/tcp открыты в UFW для приёма трафика от CDN.${C_RESET}"
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="universal_cdn_xhttp"
CF_CDN_DOMAIN="${cf_dom}"
CF_LISTEN_PORT="443"
CF_XRAY_LOCAL_PORT="${x_in_port}"
CF_TRANSPORT="xhttp"
CF_XHTTP_PATH="${x_path}"
CF_VLESS_DEC="${cf_dec}"
CF_VLESS_ENC="${cf_enc}"
CF_VLESS_ALGO="${cf_enc_algo}"
VLESS_OUT_MODE="${out_m}"
CDN_SESS_KEY="${sess_key}"
CDN_SEQ_KEY="${seq_key}"
CDN_PAD_KEY="${pad_key}"
CDN_PAD_HDR="${pad_hdr}"
CDN_COOKIE="${rnd_ck}"
EOF
    chmod 600 /etc/default/bobarev-cascade

    print_universal_cdn_links
}

manage_cloudflare_cdn_vless_menu() {
    while true; do
        MODULE_CANCELED=false
        local cf_state="Не активен"
        local cur_dom="" cur_out="direct" cur_fmode="hybrid" cur_clean="104.16.132.229" cur_cport="443" cur_ctrans="ws"
        if [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            cur_dom="${CF_CDN_DOMAIN:-}"
            cur_out="${VLESS_OUT_MODE:-direct}"
            cur_fmode="${CF_FRONT_MODE:-hybrid}"
            cur_clean="${CF_CLEAN_IP:-104.16.132.229}"
            cur_cport="${CF_LISTEN_PORT:-443}"
            cur_ctrans="${CF_TRANSPORT:-ws}"
        fi
        if systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ "${CASCADE_ROLE:-}" = "universal_cdn_xhttp" ] && [ -n "$cur_dom" ]; then
            cf_state="Активен (Универсальный CDN): ${cur_dom}:443 -> 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000} [XHTTP Obfs | Выход: ${cur_out}]"
        elif systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ "${CASCADE_ROLE:-}" = "cloudflare_tunnel_cloudflared" ] && [ -n "$cur_dom" ]; then
            cf_state="Активен (Cloudflare Tunnel): ${cur_dom} -> 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000} [${cur_ctrans^^} | Выход: ${cur_out}]"
        elif systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_nginx_mtls" ] && [ -n "$cur_dom" ]; then
            cf_state="Активен (Nginx+mTLS): ${cur_dom}:443 -> 127.0.0.1:${CF_XRAY_LOCAL_PORT:-10000} [Выход: ${cur_out}]"
        elif systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_vless" ] && [ -n "$cur_dom" ]; then
            cf_state="Активен: ${cur_dom}:${cur_cport} [${cur_ctrans^^} | ${cur_fmode} | Выход: ${cur_out}]"
        fi

        local cf_choice=""
        if ! smart_menu "Зарубежный VPS за Cloudflare CDN: Nginx (mTLS) -> Xray XHTTP/WS (Меню 2 -> 5)" "
Статус: ${cf_state}
Защита VPS за Cloudflare / российским CDN (Origin CA / Tunnel / TurboFlare):" 24 "$WT_WIDTH" 10 "cf_choice" \
            "1" " Настроить VLESS (XHTTP / WS) за Cloudflare (Nginx mTLS + Заглушка + UFW)" \
            "2" " Выбрать выход в интернет: Чистый IP VPS / Cloudflare MASQUE / WireGuard" \
            "3" " Выбрать чистый Anycast IP Cloudflare для обхода фильтрации домена" \
            "4" " Настроить / вставить TLS-сертификат (Cloudflare Origin CA / Let's Encrypt)" \
            "5" " Управление глобальными ключами VLESS и Path" \
            "6" " Показать ссылки и шпаргалку настроек CDN Dashboard" \
            "7" " Cloudflare Tunnel (cloudflared) — 0 открытых портов + ML-KEM-768" \
            "8" " Универсальный CDN (TurboFlare / Selectel / Timeweb — XHTTP Obfs)" \
            "9" " Остановить и отключить режим CDN" \
            "0" " Вернуться в главное меню" || [ "$cf_choice" = "0" ]; then
            break
        fi

        clear
        case "$cf_choice" in
            1)
                setup_cloudflare_cdn_nginx_mtls_wizard || true
                pause_enter
                ;;
            2)
                switch_cloudflare_cdn_exit_mode_interactive || true
                pause_enter
                ;;
            3)
                select_cloudflare_clean_ip_interactive || true
                pause_enter
                ;;
            4)
                if [ -f /etc/default/bobarev-cascade ]; then
                    # shellcheck disable=SC1091
                    source /etc/default/bobarev-cascade
                    cur_dom="${CF_CDN_DOMAIN:-}"
                fi
                if [ -z "$cur_dom" ] || [ "$cur_dom" = "www.microsoft.com" ]; then
                    prompt_default "Введите ваш домен в Cloudflare (например, vpn.example.com):" "" cur_dom
                fi
                if [ -n "$cur_dom" ]; then
                    ensure_cloudflare_tls_cert "$cur_dom" "true" || true
                    load_global_vless_credentials || true
                    if [ -s "${CF_ACTIVE_SSL_CERT:-}" ] && [ -s "${CF_ACTIVE_SSL_KEY:-}" ]; then
                        mkdir -p /etc/ssl/cf
                        cp -f "$CF_ACTIVE_SSL_CERT" /etc/ssl/cf/origin.crt
                        cp -f "$CF_ACTIVE_SSL_KEY" /etc/ssl/cf/origin.key
                        chmod 600 /etc/ssl/cf/origin.key
                        nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
                    fi
                fi
                pause_enter
                ;;
            5)
                manage_vless_users_menu
                ;;
            6)
                if [ "${CASCADE_ROLE:-}" = "universal_cdn_xhttp" ]; then
                    print_universal_cdn_links
                elif [ "${CASCADE_ROLE:-}" = "cloudflare_cdn_nginx_mtls" ] || [ "${CASCADE_ROLE:-}" = "cloudflare_tunnel_cloudflared" ]; then
                    print_cloudflare_nginx_mtls_links
                else
                    print_cloudflare_cdn_vless_links
                fi
                pause_enter
                ;;
            7)
                setup_cloudflare_tunnel_cloudflared_wizard || true
                pause_enter
                ;;
            8)
                setup_universal_cdn_xhttp_wizard || true
                pause_enter
                ;;
            9)
                if prompt_yn "Остановить и отключить режим VLESS за Cloudflare CDN (bobarev-xray, cloudflared, usque, nginx)?" "false"; then
                    rm -f /etc/nginx/sites-enabled/cf-decoy /etc/nginx/sites-available/cf-decoy
                    systemctl reload nginx 2>/dev/null || true
                    if systemctl is-active --quiet wg-quick@wg0 2>/dev/null || [ -f /etc/wireguard/wg0.conf ]; then
                        disable_hybrid_wg_routing
                    fi
                    silent_run systemctl stop bobarev-xray.service bobarev-cloudflared.service usque.service
                    silent_run systemctl disable bobarev-xray.service bobarev-cloudflared.service usque.service
                    rm -f /etc/systemd/system/bobarev-cloudflared.service /etc/nginx/conf.d/xray-selfsteal.conf /etc/default/bobarev-cascade
                    systemctl daemon-reload >/dev/null 2>&1 || true
                    echo -e "${C_GREEN} Режим VLESS за Cloudflare CDN остановлен и отключен.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

setup_cascade_server1_ru() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 1 (ВХОД / ШЛЮЗ): VLESS-XHTTP (SplitHTTP + REALITY, Dual-Stack) -> TAILSCALE / MULLVAD EXIT NODE ===${C_RESET}"
    local saved_exit="" cur_ts_trans="ipv4_only"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        saved_exit="${EXIT_TS_IP:-}"
        cur_ts_trans="${TS_TRANSPORT_MODE:-ipv4_only}"
    fi

    ensure_or_init_global_vless_inbound_interactive "Пункт 4 — Каскад / Шлюз: VLESS-XHTTP + Tailscale / Mullvad (Сервер 1)" || return 0
    local x_port="$XRAY_PORT"
    local x_sni="$XRAY_SNI"
    local x_dest="$XRAY_REALITY_DEST"

    ensure_tailscale_installed || true
    enable_routing_optimizations || true

    local exit_ts_ip=""
    if ! select_tailscale_exit_node_dropdown "${saved_exit:-}"; then
        return 0
    fi
    exit_ts_ip="$SELECT_EXIT_NODE_RESULT"
    if [ -z "$exit_ts_ip" ]; then
        echo -e "${C_RED} Ошибка: Выходной сервер (Mullvad или личный Tailscale Exit Node) не выбран!${C_RESET}"
        return 1
    fi
    silent_run systemctl stop hysteria-client.service 2>/dev/null || true
    load_global_vless_credentials || true

    local wan_dev pub_ip pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || echo "")
    pub_ip6=$(get_wan_global_ipv6)

    render_xray_server_config "$x_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_SHORT_ID" "$x_sni" "tailscale_exit" "$GEN_X_PATH" "$x_dest"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service
    sleep 1

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray НЕ запустилась! Журнал:${C_RESET}"
        journalctl -u bobarev-xray.service -n 20 --no-pager || true
        return 1
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_entry"
VLESS_OUT_MODE="mullvad_ts"
EXIT_TS_IP="${exit_ts_ip}"
TS_TRANSPORT_MODE="${cur_ts_trans}"
MULLVAD_VLESS_PORT="${x_port}"
XRAY_PORT="${x_port}"
XRAY_UUID="${GEN_X_UUID}"
XRAY_PRIV="${GEN_X_PRIV}"
XRAY_PUB="${GEN_X_PUB}"
XRAY_SHORT_ID="${GEN_X_SHORT_ID}"
XRAY_SNI="${x_sni}"
XRAY_REALITY_DEST="${x_dest}"
XRAY_XHTTP_PATH="${GEN_X_PATH:-/xhttp-stream}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
TCP_TUNE_PROFILE="balanced"
EOF
    chmod 600 /etc/default/bobarev-cascade

    apply_naive_tcp_tuning_profile "balanced"
    install_universal_dns_boot_guard >/dev/null 2>&1 || true
    write_bobarev_cascade_ru_script
    /usr/local/bin/bobarev-cascade-ru.sh

    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${x_port}/tcp" comment 'VLESS REALITY XHTTP Tailscale'
        echo -e "${C_GREEN} Порт ${x_port}/tcp открыт в UFW.${C_RESET}"
    fi

    verify_tailscale_exit_node_or_rollback "$exit_ts_ip" "$saved_exit" "$pub_ip" || true

    echo -e "
${C_GREEN} Сервер 1 (Шлюз / Вход VLESS-XHTTP -> Tailscale / Mullvad Exit Node, Dual-Stack IPv4+IPv6, MTU 1280, MSS 1220) успешно запущен!${C_RESET}"
    print_vless_shadowrocket_links
}

setup_cascade_server2_warp() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 2 (СВОЙ ЗАРУБЕЖНЫЙ VPS): TAILSCALE -> ЧИСТЫЙ IP / CLOUDFLARE MASQUE ===${C_RESET}"
    ensure_tailscale_installed || true
    enable_routing_optimizations || true

    local exit_choice=""
    if ! smart_menu "Выход в интернет на Зарубежном Сервере 2 (Tailscale)" "
Как выпускать трафик из Tailscale в интернет с этого зарубежного сервера?
(Вы сможете переключать этот режим за 2 секунды в Пункте 7 меню):" 16 "$WT_WIDTH" 2 "exit_choice" \
        "1" " Чистый зарубежный IP: Напрямую с этого сервера" \
        "2" " Через Cloudflare MASQUE: Usque 127.0.0.1:1080"; then
        return 0
    fi

    local exit_mode="direct"
    if [ "$exit_choice" = "2" ]; then
        exit_mode="warp"
        if ! scan_and_warn_occupied_ports_interactive "Пункт 4 — Каскад: Tailscale -> MASQUE (Сервер 2)" "usque|xray" "1080/tcp" "10809/tcp"; then
            return 0
        fi
    fi

    run_tailscale_set_checked --advertise-exit-node=true || true
    apply_naive_tcp_tuning_profile "balanced"
    install_universal_dns_boot_guard >/dev/null 2>&1 || true
    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="foreign_warp_exit"
FOREIGN_EXIT_MODE="$exit_mode"
EOF
    chmod 600 /etc/default/bobarev-cascade

    apply_foreign_exit_mode "$exit_mode"

    local my_ts_ip
    my_ts_ip=$(tailscale ip -4 2>/dev/null | head -n 1 || echo "100.x.y.z")
    echo -e "${C_GREEN} Сервер 2 (Зарубежный выход Tailscale, режим: $exit_mode) успешно запущен!${C_RESET}"
    echo -e "${C_BLUE} Ваш Tailscale IP этого сервера: ${C_BOLD}${my_ts_ip}${C_RESET}"
    echo -e "${C_YELLOW} Не забудьте в админ-панели Tailscale (https://login.tailscale.com/admin/machines) включить галочку 'Use as exit node' для этого сервера, а на Сервере 1 (РФ) указать IP ${my_ts_ip}!${C_RESET}"
}

SELECT_EXIT_NODE_RESULT=""

select_tailscale_exit_node_dropdown() {
    local default_node="${1:-}"
    SELECT_EXIT_NODE_RESULT=""
    local -a menu_items=() current_items=() personal_items=() eu_items=() other_items=()
    local -A seen_ips=() host_to_ip=()
    local line ip host desc label

    menu_items+=("SUGGEST" "⚡ Автовыбор самого быстрого узла по пингу (tailscale exit-node suggest)")

    if command -v tailscale &>/dev/null; then
        # 1. Считываем личные узлы из 'tailscale status' (чтобы свои серверы
        # всегда шли первыми)
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)[[:space:]]+([^[:space:]]+)[[:space:]]+(.*)$ ]] || continue
            ip="${BASH_REMATCH[1]}"
            host="${BASH_REMATCH[2]}"
            desc="${BASH_REMATCH[3]}"
            host_to_ip["${host%.}"]="$ip"
            [[ "$host" == *".mullvad.ts.net"* ]] && continue
            [ -n "${seen_ips[$ip]:-}" ] && continue
            seen_ips["$ip"]=1
            local badge=" [Личный сервер]"
            [[ "$desc" == *"exit node"* ]] && badge=" [Личный Exit Node]"
            [[ "$desc" == *"offline"* ]] && badge="${badge} (offline)"
            label="${host}${badge}"
            if [ "$ip" = "$default_node" ] || [ "${host%.}" = "${default_node%.}" ]; then
                current_items+=("$ip" "★ ${label:0:58} [ТЕКУЩИЙ]")
            else
                personal_items+=("$ip" "${label:0:62}")
            fi
        done < <(tailscale status 2>/dev/null || true)

        # 2. Считываем список выходных узлов из 'tailscale exit-node list' с
        # приоритетом близких стран Европы
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)[[:space:]]+([^[:space:]]+)[[:space:]]+(.*)$ ]] || continue
            ip="${BASH_REMATCH[1]}"
            host="${BASH_REMATCH[2]}"
            desc=$(printf '%s' "${BASH_REMATCH[3]}" | sed -E 's/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//')
            host_to_ip["${host%.}"]="$ip"
            [ -n "${seen_ips[$ip]:-}" ] && continue
            seen_ips["$ip"]=1
            label="${host}"
            [ -n "$desc" ] && label="${host} (${desc})"
            if [ "$ip" = "$default_node" ] || [ "${host%.}" = "${default_node%.}" ]; then
                current_items+=("$ip" "★ ${label:0:58} [ТЕКУЩИЙ]")
            elif [[ "$host" != *".mullvad.ts.net"* ]]; then
                personal_items+=("$ip" "${label:0:62}")
            elif [[ "$host" =~ ^(fi|ee|se|pl|de|nl|at|lv|lt|cz|sk|dk|no|ch|gb|uk|fr|be)- ]] || [[ "$desc" =~ (Finland|Estonia|Sweden|Poland|Germany|Netherlands|Austria|Latvia|Lithuania|Czech|Slovakia|Denmark|Norway|Switzerland|United\ Kingdom|France|Belgium) ]]; then
                eu_items+=("$ip" "🇪🇺 ${label:0:59}")
            else
                other_items+=("$ip" "${label:0:62}")
            fi
        done < <(tailscale exit-node list 2>/dev/null || true)
    fi

    menu_items+=("${current_items[@]}" "${personal_items[@]}" "${eu_items[@]}" "${other_items[@]}")
    menu_items+=("MANUAL" "✍ Ввести Tailscale IP или имя узла вручную...")

    local chosen=""
    if [ "${#menu_items[@]}" -gt 4 ]; then
        if ! chosen=$(whiptail --title "Выбор выходного сервера (Mullvad / Tailscale Exit Node)" \
            --menu "\nВыберите выходной сервер (вверху — автовыбор по пингу, ваши серверы и близкая Европа с минимальным RTT):\nТекущий узел: ${default_node:-не выбран}" \
            22 "$WT_WIDTH" 12 "${menu_items[@]}" 3>&1 1>&2 2>&3); then
            MODULE_CANCELED=true
            return 1
        fi
    else
        chosen="MANUAL"
    fi

    if [ "$chosen" = "SUGGEST" ]; then
        echo -e "${C_BLUE} Поиск самого быстрого выходного узла с минимальным пингом (tailscale exit-node suggest)...${C_RESET}"
        local suggest_out suggested_host="" suggested_ip=""
        suggest_out=$(tailscale exit-node suggest 2>/dev/null || true)
        suggested_host=$(printf '%s\n' "$suggest_out" | awk -F': ' '/Suggested exit node:/{print $2; exit}' | sed -E 's/\.$//; s/[[:space:]]+//g')
        if [ -n "$suggested_host" ]; then
            suggested_ip="${host_to_ip[$suggested_host]:-}"
            if [ -z "$suggested_ip" ]; then
                suggested_ip=$(tailscale exit-node list 2>/dev/null | awk -v h="$suggested_host" '$2 == h || $2 == h"." {print $1; exit}' || true)
            fi
            if [ -z "$suggested_ip" ]; then
                suggested_ip=$(tailscale status 2>/dev/null | awk -v h="$suggested_host" '$2 == h || $2 == h"." {print $1; exit}' || true)
            fi
            chosen="${suggested_ip:-$suggested_host}"
            echo -e "${C_GREEN} ✔ Автовыбор Tailscale определил лучший узел: ${C_BOLD}${suggested_host}${C_RESET}${C_GREEN} (${chosen})${C_RESET}"
        elif [ "${#eu_items[@]}" -ge 2 ]; then
            chosen="${eu_items[0]}"
            echo -e "${C_GREEN} ✔ Выбран ближайший европейский узел из списка: ${C_BOLD}${chosen}${C_RESET}"
        elif [ "${#personal_items[@]}" -ge 2 ]; then
            chosen="${personal_items[0]}"
            echo -e "${C_GREEN} ✔ Выбран ваш личный выходной узел: ${C_BOLD}${chosen}${C_RESET}"
        else
            echo -e "${C_YELLOW} ⚠ Команда 'tailscale exit-node suggest' не вернула узел. Переход к ручному вводу...${C_RESET}"
            chosen="MANUAL"
        fi
    fi

    if [ "$chosen" = "MANUAL" ]; then
        local manual_ip=""
        prompt_default "Введите Tailscale IP или имя выходного сервера (например, 100.x.y.z):" "$default_node" manual_ip
        if [ "$MODULE_CANCELED" = true ] || [ -z "$manual_ip" ]; then
            return 1
        fi
        chosen=$(printf '%s' "$manual_ip" | tr -d '[:space:]')
    fi

    SELECT_EXIT_NODE_RESULT="$chosen"
    return 0
}

cleanup_tailscale_table52_routes() {
    command -v tailscale &>/dev/null && tailscale set --exit-node= 2>/dev/null || true
    while ip route del default dev tailscale0 table 52 2>/dev/null; do :; done
    while ip -6 route del default dev tailscale0 table 52 2>/dev/null; do :; done
    while ip -6 route del default dev tailscale0 table 52 metric 1024 2>/dev/null; do :; done
    ip tcp_metrics flush all 2>/dev/null || true
}

verify_tailscale_exit_node_or_rollback() {
    local target_exit="$1"
    local prev_exit="${2:-}"
    local pub_ip="${3:-}"
    echo -e "${C_BLUE} Проверка прохождения интернет-трафика через Exit Node (${target_exit})...${C_RESET}"

    local ts_out_ip="" attempt ts_iface_flag=""
    ip link show tailscale0 >/dev/null 2>&1 && ts_iface_flag="--interface tailscale0"
    for attempt in 1 2 3; do
        ts_out_ip=$(curl -4 ${ts_iface_flag} -s --max-time 5 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        [ -z "$ts_out_ip" ] && ts_out_ip=$(curl -4 ${ts_iface_flag} -s --max-time 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
        [ -n "$ts_out_ip" ] && break
        sleep 1
    done

    if [ -n "$ts_out_ip" ]; then
        echo -e "${C_GREEN} ✔ Связь через Exit Node (${target_exit}) проверена! Выходной IP: ${C_BOLD}${ts_out_ip}${C_RESET}"
        return 0
    fi

    echo -e "\n${C_RED} ✖ ВНИМАНИЕ: Выбранный узел (${target_exit}) НЕ пропускает интернет-трафик!${C_RESET}"
    echo -e "${C_YELLOW}   Возможные причины для личного сервера:${C_RESET}"
    echo -e "   1) На втором сервере (${target_exit}) еще не запущен режим ${C_BOLD}2 -> 4 -> 2 (Сервер 2: Tailscale -> Выход)${C_RESET} (не включены NAT MASQUERADE и форвардинг в UFW)."
    echo -e "   2) Узел сейчас offline или не одобрен как Exit Node в админ-панели Tailscale."
    echo -e "${C_BLUE} Выполняю автоматический откат, чтобы сохранить интернет, DNS и работу VLESS на этом сервере...${C_RESET}"

    cleanup_tailscale_table52_routes

    if [ -n "$prev_exit" ] && [ "$prev_exit" != "$target_exit" ]; then
        echo -e "${C_BLUE} Пробую вернуть предыдущий рабочий узел (${prev_exit})...${C_RESET}"
        tailscale set --advertise-exit-node=false --exit-node="$prev_exit" --exit-node-allow-lan-access=true --accept-routes=true --accept-dns=false 2>/dev/null || true
        sleep 2
        if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
            sed -i "s|^EXIT_TS_IP=.*|EXIT_TS_IP=\"${prev_exit}\"|" /etc/default/bobarev-cascade 2>/dev/null || true
            echo -e "${C_GREEN} ✔ Возвращен предыдущий рабочий Exit Node: ${C_BOLD}${prev_exit}${C_RESET}"
            return 1
        fi
        cleanup_tailscale_table52_routes
    fi

    sed -i '/^EXIT_TS_IP=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    ensure_ipv4_precedence_and_host_dns 2>/dev/null || true
    echo -e "${C_GREEN} ✔ Неработающий Exit Node отключен, таблица 52 очищена. Прямой интернет и DNS на сервере полностью работают!${C_RESET}"
    return 1
}

change_cascade_tailscale_exit_node_interactive() {
    echo -e "${C_CYAN} === СМЕНА ВЫХОДНОГО СЕРВЕРА (MULLVAD / TAILSCALE EXIT NODE) БЕЗ СМЕНЫ КЛЮЧЕЙ VLESS ===${C_RESET}"
    local cur_exit=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_exit="${EXIT_TS_IP:-}"
    fi

    if ! command -v tailscale &>/dev/null; then
        echo -e "${C_RED} Tailscale не установлен на этом сервере.${C_RESET}"
        return 1
    fi

    local new_exit=""
    if ! select_tailscale_exit_node_dropdown "$cur_exit"; then
        return 0
    fi
    new_exit="$SELECT_EXIT_NODE_RESULT"
    if [ -z "$new_exit" ]; then
        echo -e "${C_RED} Ошибка: Tailscale IP не может быть пустым.${C_RESET}"
        return 1
    fi

    ensure_or_init_global_vless_inbound_interactive "Выбор выходного сервера (Tailscale / Mullvad Exit Node)" || return 1
    silent_run systemctl stop hysteria-client.service 2>/dev/null || true

    echo -e "${C_BLUE} Активация выходного сервера Tailscale / Mullvad (${new_exit}) с сохранением глобальных ссылок VLESS-XHTTP...${C_RESET}"
    render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "tailscale_exit" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    cleanup_tailscale_table52_routes

    local wan_dev pub_ip pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    pub_ip6=$(get_wan_global_ipv6)

    mkdir -p /etc/default
    touch /etc/default/bobarev-cascade
    sed -i '/^CASCADE_ROLE=/d;/^VLESS_OUT_MODE=/d;/^EXIT_TS_IP=/d;/^SERVER_PUB_IP=/d;/^SERVER_PUB_IPV6=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    {
        printf 'CASCADE_ROLE="ru_entry"\n'
        printf 'VLESS_OUT_MODE="mullvad_ts"\n'
        printf 'EXIT_TS_IP="%s"\n' "$new_exit"
        printf 'SERVER_PUB_IP="%s"\n' "$pub_ip"
        printf 'SERVER_PUB_IPV6="%s"\n' "$pub_ip6"
    } >> /etc/default/bobarev-cascade
    save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH"

    write_bobarev_cascade_ru_script
    /usr/local/bin/bobarev-cascade-ru.sh

    if verify_tailscale_exit_node_or_rollback "$new_exit" "$cur_exit" "$pub_ip"; then
        echo -e "${C_GREEN} ✔ Выходной сервер Tailscale успешно переключен на ${C_BOLD}${new_exit}${C_RESET}${C_GREEN}!${C_RESET}"
        echo -e "   Все клиентские ссылки VLESS-XHTTP в Shadowrocket остались прежними."
    fi
}

apply_tailscale_p2p_transport_rules() {
    local mode="${1:-ipv4_only}"
    for p_udp in 41641 51820; do
        while iptables -D OUTPUT -p udp --dport "$p_udp" -j REJECT 2>/dev/null; do :; done
        while iptables -D OUTPUT -p udp --sport "$p_udp" -j REJECT 2>/dev/null; do :; done
        while iptables -D INPUT -p udp --dport "$p_udp" -j DROP 2>/dev/null; do :; done
        while iptables -D INPUT -p udp --sport "$p_udp" -j DROP 2>/dev/null; do :; done
        if command -v ip6tables &>/dev/null; then
            while ip6tables -D OUTPUT -p udp --dport "$p_udp" -j REJECT 2>/dev/null; do :; done
            while ip6tables -D OUTPUT -p udp --sport "$p_udp" -j REJECT 2>/dev/null; do :; done
            while ip6tables -D INPUT -p udp --dport "$p_udp" -j DROP 2>/dev/null; do :; done
            while ip6tables -D INPUT -p udp --sport "$p_udp" -j DROP 2>/dev/null; do :; done
        fi
    done
    command -v nft &>/dev/null && nft delete table ip6 bobarev_p2p_v4only 2>/dev/null || true
    if [ "$mode" = "ipv4_only" ]; then
        if command -v nft &>/dev/null; then
            nft -f - 2>/dev/null << 'NFT_P2P_V4_EOF' || true
table ip6 bobarev_p2p_v4only {
    chain ts_v4_force_in {
        type filter hook input priority filter - 5; policy accept;
        udp sport { 41641, 51820 } drop
        udp dport { 41641, 51820 } drop
    }
    chain ts_v4_force_out {
        type filter hook output priority filter - 5; policy accept;
        udp sport { 41641, 51820 } reject
        udp dport { 41641, 51820 } reject
    }
}
NFT_P2P_V4_EOF
        elif command -v ip6tables &>/dev/null; then
            for p_udp in 41641 51820; do
                ip6tables -I OUTPUT 1 -p udp --dport "$p_udp" -j REJECT 2>/dev/null || true
                ip6tables -I OUTPUT 1 -p udp --sport "$p_udp" -j REJECT 2>/dev/null || true
                ip6tables -I INPUT 1 -p udp --dport "$p_udp" -j DROP 2>/dev/null || true
                ip6tables -I INPUT 1 -p udp --sport "$p_udp" -j DROP 2>/dev/null || true
            done
        fi
    elif [ "$mode" = "ipv6_only" ]; then
        for p_udp in 41641 51820; do
            iptables -I OUTPUT 1 -p udp --dport "$p_udp" -j REJECT 2>/dev/null || true
            iptables -I OUTPUT 1 -p udp --sport "$p_udp" -j REJECT 2>/dev/null || true
            iptables -I INPUT 1 -p udp --dport "$p_udp" -j DROP 2>/dev/null || true
            iptables -I INPUT 1 -p udp --sport "$p_udp" -j DROP 2>/dev/null || true
        done
    fi
}

toggle_tailscale_ipv6_transport_menu() {
    local cur_trans="ipv4_only"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_trans="${TS_TRANSPORT_MODE:-ipv4_only}"
    fi
    local cur_desc="Только IPv4 для P2P 41641/51820 udp (рекомендуется против перестановки пакетов)"
    [ "$cur_trans" = "dualstack" ] && cur_desc="Dual-Stack (IPv4 + IPv6 одновременно)"
    [ "$cur_trans" = "ipv6_only" ] && cur_desc="Только IPv6 для P2P 41641/51820 udp (обход блокировок IPv4 UDP по IPv6)"

    local t_choice=""
    if ! smart_menu "Транспорт Tailscale / Mullvad (41641/51820 udp)" "
Текущий режим: ${cur_desc}

Выберите, как демону tailscaled устанавливать P2P-туннель к Exit Node (внутри самого туннеля и на входе VLESS IPv4 + IPv6 продолжают работать одновременно, ключи VLESS не меняются):" 19 "$WT_WIDTH" 3 "t_choice" \
        "1" " Dual-Stack: IPv4 + IPv6 одновременно (Универсальный режим)" \
        "2" " Только IPv4 между серверами (Рекомендуется: приоритетный фильтр nftables против Out-of-Order)" \
        "3" " Только IPv6 между серверами (Принудительно пустить P2P-туннель 41641/51820 по IPv6)"; then
        return 0
    fi

    local new_trans="dualstack"
    [ "$t_choice" = "2" ] && new_trans="ipv4_only"
    [ "$t_choice" = "3" ] && new_trans="ipv6_only"

    mkdir -p /etc/default
    touch /etc/default/bobarev-cascade
    sed -i '/^TS_TRANSPORT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    printf 'TS_TRANSPORT_MODE="%s"\n' "$new_trans" >> /etc/default/bobarev-cascade
    chmod 600 /etc/default/bobarev-cascade

    apply_tailscale_p2p_transport_rules "$new_trans"
    if grep -q 'CASCADE_ROLE="ru_entry"' /etc/default/bobarev-cascade 2>/dev/null; then
        write_bobarev_cascade_ru_script
        /usr/local/bin/bobarev-cascade-ru.sh
    fi
    command -v tailscale &>/dev/null && tailscale netcheck >/dev/null 2>&1 || true
    echo -e "${C_GREEN} ✔ Режим межсерверного транспорта Tailscale (41641/51820 udp) переключен на: ${C_BOLD}${new_trans}${C_RESET}"
}

manage_cascade_naive_ts_warp() {
    while true; do
        MODULE_CANCELED=false
        local c_state="Не активен"
        if is_vless_active && [ -f /etc/default/bobarev-cascade ] && grep -q 'CASCADE_ROLE="ru_entry"' /etc/default/bobarev-cascade 2>/dev/null; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            c_state="Сервер 1 (Шлюз: VLESS-XHTTP :${XRAY_PORT:-443} -> Exit Node ${EXIT_TS_IP:-не выбран} [${TS_TRANSPORT_MODE:-dualstack}])"
        elif [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            if is_usque_active; then
                c_state="Сервер 2 (Выход: Tailscale -> Cloudflare MASQUE)"
            elif [ "${CASCADE_ROLE:-}" = "foreign_warp_exit" ]; then
                c_state="Сервер 2 (Выход: Tailscale -> Чистый IP сервера)"
            fi
        fi

        local c_choice=""
        if ! smart_menu "Каскад / Шлюз: VLESS-XHTTP + Tailscale / Mullvad" "
Статус: $c_state
Подходит как для 1 VPS с выходом через Mullvad Exit Node, так и для 2 своих VPS в сети Tailscale (MTU 1280, MSS 1220, BBR, буферы 16 МБ, Dual-Stack IPv4+IPv6):" 21 "$WT_WIDTH" 8 "c_choice" \
            "1" " Сервер 1 (Вход / Шлюз): VLESS-XHTTP -> Tailscale / Mullvad Exit Node" \
            "2" " Сервер 2 (Зарубежный VPS): Настроить / переключить выход (Чистый IP <-> MASQUE)" \
            "3" " Выбрать выходной сервер (Exit Node: Mullvad или свой Сервер 2)" \
            "4" " Транспорт между серверами (41641/udp): IPv4+IPv6 / Только IPv4 / Только IPv6" \
            "5" " Управление глобальными ключами VLESS-XHTTP, Path и SNI" \
            "6" " Показать ссылки VLESS-XHTTP для Shadowrocket" \
            "7" " Отключить Exit Node / Остановить компоненты каскада" \
            "0" " Вернуться в главное меню" || [ "$c_choice" = "0" ]; then
            break
        fi

        clear
        case "$c_choice" in
            1)
                setup_cascade_server1_ru || true
                pause_enter
                ;;
            2)
                setup_cascade_server2_warp || true
                pause_enter
                ;;
            3)
                change_cascade_tailscale_exit_node_interactive || true
                pause_enter
                ;;
            4)
                toggle_tailscale_ipv6_transport_menu || true
                pause_enter
                ;;
            5)
                manage_vless_users_menu
                ;;
            6)
                print_vless_shadowrocket_links
                pause_enter
                ;;
            7)
                if prompt_yn "Отключить Exit Node и остановить службы этого каскада / шлюза (VLESS-XHTTP / Tailscale Exit / Cloudflare MASQUE)?" "false"; then
                    silent_run systemctl stop bobarev-xray.service bobarev-cascade-ru.service usque.service
                    while iptables -t nat -D PREROUTING -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null; do :; done
                    command -v nft &>/dev/null && { nft delete table ip6 bobarev_ip6_opt 2>/dev/null || true; nft delete table ip6 bobarev_p2p_v4only 2>/dev/null || true; }
                    apply_tailscale_p2p_transport_rules "dualstack"
                    cleanup_tailscale_table52_routes
                    rm -f /etc/default/bobarev-cascade /etc/systemd/system/bobarev-cascade-ru.service /usr/local/bin/bobarev-cascade-ru.sh
                    silent_run systemctl daemon-reload
                    echo -e "${C_GREEN} Службы каскада / шлюза остановлены, Exit Node отключен.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

check_required_ports_free() {
    local role="$1"
    shift
    scan_and_warn_occupied_ports_interactive "выбранный пункт меню" "" "$@"
}

ensure_hysteria_installed() {
    if [ -x "/usr/local/bin/hysteria" ]; then
        return 0
    fi
    echo -e "${C_BLUE} Скачивание и установка Hysteria 2...${C_RESET}"
    local arch=$(dpkg --print-architecture 2>/dev/null || echo "amd64")
    local h_arch="amd64"
    if [ "$arch" = "arm64" ] || [ "$arch" = "aarch64" ]; then
        h_arch="arm64"
    fi

    local h_url="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${h_arch}"
    if ! curl -fsSL "$h_url" -o /usr/local/bin/hysteria; then
        echo -e "${C_RED} Ошибка скачивания Hysteria!${C_RESET}"
        return 1
    fi
    chmod +x /usr/local/bin/hysteria
    echo -e "${C_GREEN} Hysteria 2 успешно установлена.${C_RESET}"
    return 0
}

clean_duplicate_cascade_iptables() {
    local wan_dev=$(get_wan_if)
    while iptables -t nat -D PREROUTING -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null; do :; done
    for mss_val in 1360 1300 1260 1240 1220 1200 1160 1140 1120 1080; do
        while iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
        while iptables -t mangle -D FORWARD -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
        while iptables -t mangle -D FORWARD -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
        while iptables -t mangle -D POSTROUTING -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
    done
    while iptables -t mangle -D FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
    while iptables -t mangle -D OUTPUT -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
    [ -n "$wan_dev" ] && while iptables -t nat -D POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null; do :; done
}

apply_foreign_exit_mode() {
    local exit_mode="${1:-warp}" # warp (Cloudflare MASQUE) | direct
    local wan_dev=$(get_wan_if)
    [ -z "$wan_dev" ] && wan_dev="ens3"

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    disable_ufw_strict_rpfilter
    tune_fq_qdisc_interfaces

    while iptables -t nat -D PREROUTING -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null; do :; done
    while iptables -D FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
    for mss_val in 1360 1300 1260 1240 1220 1200 1160 1140 1120 1080; do
        while iptables -t mangle -D FORWARD -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
        while iptables -t mangle -D FORWARD -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
        while iptables -t mangle -D POSTROUTING -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" 2>/dev/null; do :; done
    done

    if [ "$exit_mode" = "direct" ]; then
        echo -e "${C_BLUE} Включение режима ПРЯМОГО ВЫХОДА (Чистый IP зарубежного сервера без Cloudflare MASQUE)...${C_RESET}"
        silent_run systemctl stop usque.service wg-quick@warp.service
        silent_run systemctl disable usque.service wg-quick@warp.service
        # Приоритетное соединение Tailscale не сбрасываем
        ip link set dev tailscale0 mtu 1280 txqueuelen 10000 2>/dev/null || true

        iptables -C FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || iptables -A FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT
        iptables -C FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        apply_wan_exit_nat "$wan_dev" "true"

        iptables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        iptables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        iptables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        if command -v ip6tables &>/dev/null; then
            ip6tables -C FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || true
            ip6tables -C FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
            ip6tables -t nat -C POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
            ip6tables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
            ip6tables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
            ip6tables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        fi

        if command -v ufw &>/dev/null; then
            silent_run ufw route allow in on tailscale0 out on "$wan_dev" comment 'Tailscale to WAN Direct'
            silent_run ufw route allow in on "$wan_dev" out on tailscale0 comment 'WAN Direct to Tailscale'
        fi
    else
        echo -e "${C_BLUE} Включение режима CLOUDFLARE MASQUE (Usque socks 127.0.0.1:1080) на выходе Зарубежного сервера...${C_RESET}"
        silent_run systemctl stop wg-quick@warp.service 2>/dev/null || true
        silent_run systemctl disable wg-quick@warp.service 2>/dev/null || true
        install_and_setup_usque "socks" "false" || return 1

        ip link set dev tailscale0 mtu 1280 txqueuelen 10000 2>/dev/null || true
        iptables -C FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || iptables -A FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT
        iptables -C FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        apply_wan_exit_nat "$wan_dev" "true"
        iptables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        iptables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        iptables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        if command -v ip6tables &>/dev/null; then
            ip6tables -C FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i tailscale0 -o "$wan_dev" -j ACCEPT 2>/dev/null || true
            ip6tables -C FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i "$wan_dev" -o tailscale0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
            ip6tables -t nat -C POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
            ip6tables -t mangle -I FORWARD 1 -i tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
            ip6tables -t mangle -I FORWARD 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
            ip6tables -t mangle -I POSTROUTING 1 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1220 2>/dev/null || true
        fi
    fi

    if [ -f /etc/default/bobarev-cascade ]; then
        sed -i '/^FOREIGN_EXIT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        echo "FOREIGN_EXIT_MODE=\"$exit_mode\"" >> /etc/default/bobarev-cascade
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        if [ "${CASCADE_ROLE:-}" = "foreign_xray_exit" ] && [ -n "${XRAY_PORT:-}" ]; then
            render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "$exit_mode" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}"
            silent_run systemctl restart bobarev-xray.service
        elif [ "${CASCADE_ROLE:-}" = "foreign_hysteria_exit" ] && [ -n "${HYSTERIA_PORT:-}" ]; then
            render_hysteria_server_config "$HYSTERIA_PORT" "${HYSTERIA_PASS:-SecretPass2026}" "$exit_mode"
            silent_run systemctl restart hysteria-server.service
        elif [ "${CASCADE_ROLE:-}" = "foreign_warp_exit" ]; then
            if [ "$exit_mode" != "direct" ]; then
                ensure_xray_installed || true
                if [ -x /usr/local/bin/xray ]; then
                    mkdir -p /etc/xray
                    cat << 'TS_MASQUE_EOF' > /etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "ts-redir-in",
      "listen": "0.0.0.0",
      "port": 10809,
      "protocol": "dokodemo-door",
      "settings": { "network": "tcp", "followRedirect": true },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "dialerProxy": "usque-raw",
          "domainStrategy": "UseIPv4",
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "usque-raw",
      "protocol": "socks",
      "settings": { "servers": [{ "address": "127.0.0.1", "port": 1080 }] },
      "streamSettings": { "sockopt": { "tcpNoDelay": true } }
    }
  ]
}
TS_MASQUE_EOF
                    chmod 600 /etc/xray/config.json
                    write_xray_service
                    safe_restart_systemd_service bobarev-xray.service
                    if command -v ufw &>/dev/null; then
                        silent_run ufw allow in on tailscale0 to any port 10809 proto tcp comment 'Tailscale to Xray MASQUE'
                    fi
                    iptables -t nat -I PREROUTING 1 -i tailscale0 -p tcp ! -d 100.64.0.0/10 -j REDIRECT --to-ports 10809 2>/dev/null || true
                fi
            else
                silent_run systemctl stop bobarev-xray.service
                silent_run systemctl disable bobarev-xray.service
            fi
            write_bobarev_cascade_ru_script
        fi
    fi
}

toggle_foreign_warp_menu() {
    local cur_mode="warp"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_mode="${FOREIGN_EXIT_MODE:-warp}"
    fi
    if ! is_usque_active && [ "$cur_mode" != "direct" ]; then
        cur_mode="direct"
    fi

    local cur_human="Cloudflare MASQUE (Usque — чистый IP CDN Cloudflare без капч)"
    [ "$cur_mode" = "direct" ] && cur_human="Прямой выход (Чистый собственный IP зарубежного сервера)"

    local m_choice=""
    if ! smart_menu "Переключение выхода на Сервере 2 (Cloudflare MASQUE <-> Чистый IP)" "\nТекущий режим выхода: $cur_human\n\nРаботает для всех каскадов (Xray REALITY, Hysteria 2 и Tailscale)!\nВыберите, как выпускать трафик в интернет с этого зарубежного сервера (переключение за 2 секунды, менять настройки на РФ-сервере НЕ нужно):" 18 "$WT_WIDTH" 2 "m_choice" \
    "1" " Чистый зарубежный IP (Напрямую с этого сервера — БЕЗ MASQUE, макс. скорость!)" \
    "2" " Cloudflare MASQUE (Usque — выход через CDN Cloudflare без капч и блокировок ChatGPT)"; then
        return 0
    fi

    local target_mode="direct"
    [ "$m_choice" = "2" ] && target_mode="warp"

    apply_foreign_exit_mode "$target_mode"

    local wan_dev=$(get_wan_if)
    [ -z "$wan_dev" ] && wan_dev="ens3"
    if [ "$target_mode" = "direct" ]; then
        local my_ip=$(curl -4 -s --interface "$wan_dev" --max-time 5 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || echo "")
        echo -e "\n${C_GREEN} Cloudflare MASQUE отключен! Теперь трафик выходит напрямую с чистого зарубежного IP: ${C_BOLD}${my_ip:-Прямой IP сервера}${C_RESET}"
    else
        echo ""
        verify_usque_masque_ip
    fi
}

apply_hysteria_port_hopping() {
    local h_port="${1:-443}"
    local enable_hop="${2:-false}"
    local wan_dev
    wan_dev=$(get_wan_if)

    # Очищаем старые правила REDIRECT для 20000:50000
    while iptables -t nat -S PREROUTING 2>/dev/null | grep -q -- '--dport 20000:50000'; do
        local rule
        rule=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -m1 -- '--dport 20000:50000' | sed 's/^-A /-D /')
        [ -n "$rule" ] && iptables -t nat $rule 2>/dev/null || break
    done
    while ip6tables -t nat -S PREROUTING 2>/dev/null | grep -q -- '--dport 20000:50000'; do
        local rule6
        rule6=$(ip6tables -t nat -S PREROUTING 2>/dev/null | grep -m1 -- '--dport 20000:50000' | sed 's/^-A /-D /')
        [ -n "$rule6" ] && ip6tables -t nat $rule6 2>/dev/null || break
    done

    if [ "$enable_hop" = "true" ]; then
        iptables -t nat -A PREROUTING ${wan_dev:+-i "$wan_dev"} -p udp --dport 20000:50000 -j REDIRECT --to-ports "$h_port" 2>/dev/null || true
        if [ -n "$(get_wan_global_ipv6)" ]; then
            ip6tables -t nat -A PREROUTING ${wan_dev:+-i "$wan_dev"} -p udp --dport 20000:50000 -j REDIRECT --to-ports "$h_port" 2>/dev/null || true
        fi
        if command -v ufw >/dev/null 2>&1; then
            ufw allow 20000:50000/udp comment 'Hysteria 2 Port Hopping' >/dev/null 2>&1 || true
        fi
        echo -e "${C_GREEN} ✔ Hysteria 2 Port Hopping (UDP 20000-50000 -> ${h_port}) активирован.${C_RESET}"
    fi
}

render_hysteria_server_config() {
    local h_port="$1"
    local h_pass="$2"
    local exit_mode="${3:-direct}"
    local obfs_pass="${4:-}"

    mkdir -p /etc/hysteria
    if [ ! -s /etc/hysteria/server.crt ] || [ ! -s /etc/hysteria/server.key ]; then
        openssl req -x509 -nodes -days 3650 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout /etc/hysteria/server.key -out /etc/hysteria/server.crt -subj "/CN=www.bing.com" \
            -addext "subjectAltName=DNS:www.bing.com,DNS:*.bing.com" 2>/dev/null || \
        openssl req -x509 -nodes -days 3650 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout /etc/hysteria/server.key -out /etc/hysteria/server.crt -subj "/CN=www.bing.com" 2>/dev/null
    fi
    chmod 600 /etc/hysteria/server.key

    {
        printf 'listen: ":%s"\n\n' "$h_port"
        printf 'tls:\n'
        printf '  cert: "/etc/hysteria/server.crt"\n'
        printf '  key: "/etc/hysteria/server.key"\n\n'
        printf 'auth:\n'
        printf '  type: password\n'
        printf '  password: "%s"\n\n' "$h_pass"
        printf 'quic:\n'
        printf '  initStreamReceiveWindow: 16777216\n'
        printf '  maxStreamReceiveWindow: 16777216\n'
        printf '  initConnReceiveWindow: 67108864\n'
        printf '  maxConnReceiveWindow: 67108864\n'
        printf '  maxIdleTimeout: 60s\n'
        printf '  maxIncomingStreams: 1024\n'
        printf '  disablePathMTUDiscovery: false\n\n'
        if [ -n "$obfs_pass" ]; then
            printf 'obfs:\n'
            printf '  type: salamander\n'
            printf '  salamander:\n'
            printf '    password: "%s"\n\n' "$obfs_pass"
        fi
        printf 'masquerade:\n'
        printf '  type: proxy\n'
        printf '  proxy:\n'
        printf '    url: "https://www.bing.com"\n'
        printf '    rewriteHost: true\n\n'
        printf 'outbounds:\n'
        if [ "$exit_mode" = "warp" ] || [ "$exit_mode" = "masque" ]; then
            printf '  - name: masque_out\n'
            printf '    type: socks5\n'
            printf '    socks5:\n'
            printf '      addr: "127.0.0.1:1080"\n'
        else
            printf '  - name: direct_out\n'
            printf '    type: direct\n'
            printf '    direct:\n'
            printf '      mode: 46\n'
        fi
    } > /etc/hysteria/config.yaml
    chmod 600 /etc/hysteria/config.yaml
}

setup_cascade_hysteria_server2_foreign() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 2 (ЗАРУБЕЖНЫЙ ВЫХОД): HYSTERIA 2 -> CLOUDFLARE MASQUE / ЧИСТЫЙ IP ===${C_RESET}"
    local cur_role=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_role="${CASCADE_ROLE:-}"
    fi

    local h_port="36533"
    prompt_default "1/3. Введите UDP-порт для сервера Hysteria 2 (рекомендуется 36533 или 443):" "$h_port" h_port
    if [ "$MODULE_CANCELED" = true ] || [ -z "$h_port" ]; then return 0; fi
    h_port="${h_port//[^0-9]/}"
    [ -z "$h_port" ] && h_port="36533"

    local h_pass
    h_pass=$(openssl rand -base64 18 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16 || echo "SecretPass2026")
    local h_pass_input=""
    prompt_default "2/3. Пароль для моста Hysteria 2:" "$h_pass" h_pass_input
    if [ "$MODULE_CANCELED" = true ]; then return 0; fi
    [ -n "$h_pass_input" ] && h_pass="$h_pass_input"

    local exit_choice=""
    if ! smart_menu "3/3. Выход в интернет на Зарубежном Сервере 2 (Hysteria 2)" "
Как выпускать трафик из Hysteria 2 в интернет?" 16 "$WT_WIDTH" 2 "exit_choice"     "1" " Через Cloudflare MASQUE (Usque — чистый IP CDN Cloudflare без капч и блокировок)"     "2" " Чистый зарубежный IP (Напрямую с этого сервера — БЕЗ MASQUE, макс. скорость!)"; then
        return 0
    fi

    local exit_mode="warp"
    [ "$exit_choice" = "2" ] && exit_mode="direct"

    local allow_self=""
    [ "$cur_role" = "foreign_hysteria_exit" ] && allow_self="hysteria|usque"
    local ports_to_scan=("${h_port}/udp")
    [ "$exit_mode" = "warp" ] && ports_to_scan+=("1080/tcp")

    if ! scan_and_warn_occupied_ports_interactive "Пункт 4 — Каскад / Сервер Hysteria 2 (Сервер 2)" "$allow_self" "${ports_to_scan[@]}"; then
        return 0
    fi

    ensure_hysteria_installed || return 1
    enable_routing_optimizations || true
    apply_naive_tcp_tuning_profile "balanced"

    apply_foreign_exit_mode "$exit_mode"
    render_hysteria_server_config "$h_port" "$h_pass" "$exit_mode"

    cat << 'SVC_EOF' > /etc/systemd/system/hysteria-server.service
[Unit]
Description=Bobarev Shell Hysteria 2 Server
After=network.target network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Nice=-10
LimitNOFILE=1048576
ExecStart=/usr/local/bin/hysteria server --config /etc/hysteria/config.yaml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC_EOF

    safe_restart_systemd_service hysteria-server.service
    sleep 2

    if ! systemctl is-active --quiet hysteria-server.service; then
        echo -e "${C_RED} Служба hysteria-server НЕ запустилась! Журнал ошибок:${C_RESET}"
        journalctl -u hysteria-server.service -n 15 --no-pager || true
        return 1
    fi

    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${h_port}/tcp" comment 'Hysteria 2 TCP'
        silent_run ufw allow "${h_port}/udp" comment 'Hysteria 2 QUIC UDP'
    fi

    local wan_dev
    wan_dev=$(get_wan_if)
    local pub_ip=""
    if [ -n "$wan_dev" ]; then
        pub_ip=$(ip -4 -o addr show dev "$wan_dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ]; then
        pub_ip=$(ip -4 -o addr show scope global 2>/dev/null | grep -vE 'tailscale|wg|tun|tap|docker|br-|veth|lo' | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ] || [[ "$pub_ip" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.) ]]; then
        local ext_v4=""
        ext_v4=$(curl -4 -s --max-time 4 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || true)
        [ -z "$ext_v4" ] && ext_v4=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$ext_v4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && pub_ip="$ext_v4"
    fi
    local pub_ipv6=""
    if [ -n "$wan_dev" ]; then
        pub_ipv6=$(ip -6 -o addr show dev "$wan_dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ipv6" ]; then
        pub_ipv6=$(get_wan_global_ipv6)
    fi
    if [ -z "$pub_ipv6" ]; then
        pub_ipv6=$(curl -6 -s --max-time 4 https://[2606:4700:4700::1111]/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ] && [ -n "$pub_ipv6" ]; then
        pub_ip="$pub_ipv6"
    fi

    local cert_pin=""
    if [ -s /etc/hysteria/server.crt ]; then
        cert_pin=$(openssl x509 -noout -fingerprint -sha256 -in /etc/hysteria/server.crt 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]' || true)
    fi

    local bridge_token
    bridge_token=$(printf '%s|%s|%s|%s|%s' "$pub_ip" "$h_port" "$h_pass" "$cert_pin" "$pub_ipv6" | base64 -w0 2>/dev/null || printf '%s|%s|%s|%s|%s' "$pub_ip" "$h_port" "$h_pass" "$cert_pin" "$pub_ipv6" | base64 | tr -d '

 ')
    local bridge_token_v6=""
    if [ -n "$pub_ipv6" ]; then
        bridge_token_v6=$(printf '%s|%s|%s|%s|%s' "$pub_ipv6" "$h_port" "$h_pass" "$cert_pin" "$pub_ip" | base64 -w0 2>/dev/null || printf '%s|%s|%s|%s|%s' "$pub_ipv6" "$h_port" "$h_pass" "$cert_pin" "$pub_ip" | base64 | tr -d '

 ')
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="foreign_hysteria_exit"
FOREIGN_EXIT_MODE="$exit_mode"
HYSTERIA_PORT="$h_port"
HYSTERIA_PASS="$h_pass"
HYSTERIA_CERT_PIN="$cert_pin"
HYSTERIA_TOKEN="$bridge_token"
HYSTERIA_TOKEN_V6="$bridge_token_v6"
SERVER_PUB_IP="$pub_ip"
SERVER_PUB_IPV6="$pub_ipv6"
EOF
    chmod 600 /etc/default/bobarev-cascade

    echo -e "
${C_GREEN} Сервер 2 (Hysteria 2 [порт: $h_port/udp, выход: $exit_mode]) успешно запущен!${C_RESET}"
    echo -e "
${C_CYAN} ТОКЕНЫ ДЛЯ КАСКАДА С СЕРВЕРОМ 1 (РФ):${C_RESET}"
    echo -e "   ${C_BOLD}Основной токен (IPv4):${C_RESET}"
    echo -e "    ${C_BOLD}${C_GREEN}${bridge_token}${C_RESET}"
    if [ -n "$bridge_token_v6" ]; then
        echo -e "
   ${C_BOLD}Резервный токен (IPv6 — обход блокировки IPv4):${C_RESET}"
        echo -e "    ${C_BOLD}${C_CYAN}${bridge_token_v6}${C_RESET}"
    fi
    echo ""
    print_vless_shadowrocket_links
}

setup_cascade_hysteria_server1_ru() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 1 (ВХОД РФ): VLESS / XHTTP (SplitHTTP + REALITY) -> HYSTERIA 2 ===${C_RESET}"
    local x_port="443" x_sni="www.microsoft.com" cur_role=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        x_port="${XRAY_PORT:-443}"
        x_sni="${XRAY_SNI:-www.microsoft.com}"
        cur_role="${CASCADE_ROLE:-}"
    fi

    local token_in=""
    prompt_clean "1/3. Вставьте Токен соединения Hysteria 2 с Зарубежного Сервера 2:" token_in
    if [ "$MODULE_CANCELED" = true ] || [ -z "$token_in" ]; then return 0; fi

    local clean_b64
    clean_b64=$(printf '%s' "$token_in" | tr -d '[:space:]')
    local decoded
    decoded=$(printf '%s' "$clean_b64" | base64 -d 2>/dev/null | tr -d '
' || echo "")
    local s2_ip="" s2_port="" s2_pass="" s2_pin="" s2_ip_alt="" s2_ipv4="" s2_ipv6=""
    IFS='|' read -r s2_ip s2_port s2_pass s2_pin s2_ip_alt <<< "$decoded"
    s2_ip=$(printf '%s' "$s2_ip" | tr -d '[:space:]"'"'"'[]')
    s2_port=$(printf '%s' "$s2_port" | tr -dc '0-9')
    s2_pass=$(printf '%s' "$s2_pass" | tr -d '[:space:]"'"'"'')
    s2_pin=$(printf '%s' "$s2_pin" | tr -d '[:space:]"'"'"'')
    s2_ip_alt=$(printf '%s' "${s2_ip_alt:-}" | tr -d '[:space:]"'"'"'[]')
    if [[ "$s2_ip" == *:* ]]; then
        s2_ipv6="$s2_ip"
        [[ "$s2_ip_alt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && s2_ipv4="$s2_ip_alt"
    else
        s2_ipv4="$s2_ip"
        [[ "$s2_ip_alt" == *:* ]] && s2_ipv6="$s2_ip_alt"
    fi

    if [ -z "$s2_ip" ] || [ -z "$s2_port" ] || [ -z "$s2_pass" ]; then
        echo -e "${C_RED} Ошибка: Неверный формат Токена Hysteria 2!${C_RESET}"
        return 1
    fi

    ensure_or_init_global_vless_inbound_interactive "Пункт 4 — Каскад: VLESS-XHTTP -> Hysteria 2 (Сервер 1 РФ)" "1080/tcp" || return 0
    local x_port="$XRAY_PORT"
    local x_sni="$XRAY_SNI"
    local x_dest="$XRAY_REALITY_DEST"

    ensure_hysteria_installed || return 1
    enable_routing_optimizations || true
    if command -v tailscale &>/dev/null; then
        silent_run tailscale set --exit-node= 2>/dev/null || true
    fi

    echo -e "${C_BLUE} Запуск клиентского моста Hysteria 2 (127.0.0.1:1080) без остановки приоритетного соединения Tailscale...${C_RESET}"
    silent_run systemctl stop hysteria-client.service
    silent_run systemctl reset-failed hysteria-client.service

    if [[ "$s2_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        while ip rule del to "$s2_ip" lookup main priority 101 2>/dev/null; do :; done
        ip rule add to "$s2_ip" lookup main priority 101 2>/dev/null || true
    elif [[ "$s2_ip" == *:* ]]; then
        while ip -6 rule del to "$s2_ip" lookup main priority 101 2>/dev/null; do :; done
        ip -6 rule add to "$s2_ip" lookup main priority 101 2>/dev/null || true
    fi

    mkdir -p /etc/hysteria
    local h_server_target="${s2_ip}:${s2_port}"
    if [[ "$s2_ip" == *:* ]]; then
        h_server_target="[${s2_ip}]:${s2_port}"
    fi
    if [ -n "${s2_pin:-}" ]; then
        echo -e "${C_GREEN} Включена защита от MITM: привязка сертификата Сервера 2 (pinSHA256: ${s2_pin}).${C_RESET}"
    fi
    {
        printf 'server: "%s"\n' "$h_server_target"
        printf 'auth: "%s"\n\n' "$s2_pass"
        printf 'tls:\n'
        printf '  sni: "www.bing.com"\n'
        printf '  insecure: true\n'
        if [ -n "${s2_pin:-}" ]; then
            printf '  pinSHA256: "%s"\n\n' "$s2_pin"
        else
            printf '\n'
        fi
        printf 'quic:\n'
        printf '  initStreamReceiveWindow: 16777216\n'
        printf '  maxStreamReceiveWindow: 16777216\n'
        printf '  initConnReceiveWindow: 67108864\n'
        printf '  maxConnReceiveWindow: 67108864\n'
        printf '  maxIdleTimeout: 60s\n'
        printf '  keepAlivePeriod: 15s\n'
        printf '  disablePathMTUDiscovery: false\n\n'
        printf 'socks5:\n'
        printf '  listen: "127.0.0.1:1080"\n'
    } > /etc/hysteria/client.yaml
    chmod 600 /etc/hysteria/client.yaml

    cat << 'SVC_EOF' > /etc/systemd/system/hysteria-client.service
[Unit]
Description=Bobarev Shell Hysteria 2 Client (SOCKS5 127.0.0.1:1080)
After=network.target network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Nice=-10
LimitNOFILE=1048576
ExecStart=/usr/local/bin/hysteria client --config /etc/hysteria/client.yaml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC_EOF

    safe_restart_systemd_service hysteria-client.service
    sleep 2

    if ! systemctl is-active --quiet hysteria-client.service; then
        echo -e "${C_RED} Служба hysteria-client НЕ запустилась! Журнал:${C_RESET}"
        journalctl -u hysteria-client.service -n 15 --no-pager || true
        return 1
    fi

    load_global_vless_credentials || true
    apply_naive_tcp_tuning_profile "balanced"

    render_xray_server_config "$x_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_SHORT_ID" "$x_sni" "hysteria_local" "$GEN_X_PATH" "$x_dest"
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service
    sleep 1

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray НЕ запустилась! Журнал:${C_RESET}"
        journalctl -u bobarev-xray.service -n 15 --no-pager || true
        return 1
    fi

    local wan_dev pub_ip pub_ip6
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
    pub_ip6=$(get_wan_global_ipv6)

    local cur_hy_trans="${CASCADE_TRANSPORT_MODE:-dualstack}"
    [[ -n "$s2_ipv6" && -z "$s2_ipv4" ]] && cur_hy_trans="ipv6_only"
    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_hysteria_entry"
CASCADE_TRANSPORT_MODE="${cur_hy_trans}"
HYSTERIA_SERVER="${s2_ipv4:-$s2_ip}"
HYSTERIA_SERVER_V6="${s2_ipv6}"
HYSTERIA_PORT="${s2_port}"
HYSTERIA_PASS="${s2_pass}"
HYSTERIA_CERT_PIN="${s2_pin}"
XRAY_PORT="${x_port}"
XRAY_UUID="${GEN_X_UUID}"
XRAY_PRIV="${GEN_X_PRIV}"
XRAY_PUB="${GEN_X_PUB}"
XRAY_SHORT_ID="${GEN_X_SHORT_ID}"
XRAY_SNI="${x_sni}"
XRAY_REALITY_DEST="${x_dest}"
XRAY_XHTTP_PATH="${GEN_X_PATH:-/xhttp-stream}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
TCP_TUNE_PROFILE="balanced"
EOF
    chmod 600 /etc/default/bobarev-cascade

    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${x_port}/tcp" comment 'VLESS REALITY XTLS Vision'
    fi

    echo -e "${C_BLUE} Проверка выходного IP через локальный SOCKS5-мост Hysteria 2 (127.0.0.1:1080)...${C_RESET}"
    local test_ip="" probe_url=""
    for probe_url in "https://1.1.1.1/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api.ipify.org" "https://ip.gs"; do
        if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        else
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [[ "$test_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then break; else test_ip=""; fi
    done
    if [ -z "$test_ip" ]; then
        for probe_url in "https://[2606:4700:4700::1111]/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api64.ipify.org"; do
            if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
            else
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
            fi
            if [[ "$test_ip" =~ ^[0-9a-fA-F:.]+$ ]] && [[ "$test_ip" == *:* || "$test_ip" == *.* ]]; then break; else test_ip=""; fi
        done
    fi
    [ -z "$test_ip" ] && test_ip="Проверьте доступность UDP-порта ${s2_port} на Сервере 2"
    echo -e "
${C_GREEN} Каскад (VLESS-REALITY XTLS Vision -> Hysteria 2 QUIC -> Выход Зарубеж) успешно запущен!${C_RESET}"
    echo -e "   Выходной IP каскада: ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    print_vless_shadowrocket_links
}

write_hysteria_client_yaml() {
    local target_ip="$1"
    local target_port="$2"
    local h_pass="$3"
    local h_pin="${4:-}"

    local h_server_target="${target_ip}:${target_port}"
    if [[ "$target_ip" == *:* ]] && [[ "$target_ip" != \[*\] ]]; then
        h_server_target="[${target_ip}]:${target_port}"
    fi

    mkdir -p /etc/hysteria
    {
        printf 'server: "%s"\n' "$h_server_target"
        printf 'auth: "%s"\n\n' "$h_pass"
        printf 'tls:\n'
        printf '  sni: "www.bing.com"\n'
        printf '  insecure: true\n'
        if [ -n "$h_pin" ]; then
            printf '  pinSHA256: "%s"\n\n' "$h_pin"
        else
            printf '\n'
        fi
        printf 'quic:\n'
        printf '  initStreamReceiveWindow: 16777216\n'
        printf '  maxStreamReceiveWindow: 16777216\n'
        printf '  initConnReceiveWindow: 67108864\n'
        printf '  maxConnReceiveWindow: 67108864\n'
        printf '  maxIdleTimeout: 60s\n'
        printf '  keepAlivePeriod: 15s\n'
        printf '  disablePathMTUDiscovery: false\n\n'
        printf 'socks5:\n'
        printf '  listen: "127.0.0.1:1080"\n'
    } > /etc/hysteria/client.yaml
    chmod 600 /etc/hysteria/client.yaml
}

probe_hysteria_socks_exit_ip() {
    local test_ip="" probe_url=""
    for probe_url in "https://1.1.1.1/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api.ipify.org" "https://ip.gs"; do
        if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        else
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [[ "$test_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then break; else test_ip=""; fi
    done
    if [ -z "$test_ip" ]; then
        for probe_url in "https://[2606:4700:4700::1111]/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api64.ipify.org"; do
            if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
            else
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:1080 --connect-timeout 5 --max-time 10 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
            fi
            if [[ "$test_ip" =~ ^[0-9a-fA-F:.]+$ ]] && [[ "$test_ip" == *:* || "$test_ip" == *.* ]]; then break; else test_ip=""; fi
        done
    fi
    printf '%s' "$test_ip"
}

change_cascade_hysteria_exit_server_interactive() {
    echo -e "${C_CYAN} === СМЕНА ВЫХОДНОГО СЕРВЕРА (HYSTERIA 2 QUIC) БЕЗ СМЕНЫ КЛЮЧЕЙ VLESS ===${C_RESET}"
    local cur_srv="" cur_port=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_srv="${HYSTERIA_SERVER:-}"
        cur_port="${HYSTERIA_PORT:-}"
    fi
    ensure_or_init_global_vless_inbound_interactive "Выбор выходного сервера Hysteria 2" || return 1

    echo -e "${C_BLUE} Текущий выходной сервер Hysteria 2: ${C_BOLD}${cur_srv:-не задан}:${cur_port:-36533}${C_RESET}"
    echo -e "${C_BLUE} Входные ключи, порт (${XRAY_PORT:-443}/tcp), SNI (${XRAY_SNI:-}) и клиентские ссылки VLESS в Shadowrocket останутся неизменными!${C_RESET}\n"

    local b_token=""
    prompt_default "Вставьте новый Токен подключения с нового Зарубежного Сервера 2 (Hysteria 2):" "" b_token
    if [ "$MODULE_CANCELED" = true ] || [ -z "$b_token" ]; then return 0; fi
    b_token=$(printf '%s' "$b_token" | tr -d '[:space:]')

    local decoded
    decoded=$(printf '%s' "$b_token" | base64 -d 2>/dev/null || true)
    local s2_ip="" s2_port="" s2_pass="" s2_pin="" s2_ip_alt="" s2_ipv4="" s2_ipv6=""
    IFS='|' read -r s2_ip s2_port s2_pass s2_pin s2_ip_alt <<< "$decoded"
    s2_ip=$(printf '%s' "${s2_ip:-}" | tr -d '[:space:]"'"'"'[]')
    s2_port=$(printf '%s' "${s2_port:-}" | tr -dc '0-9')
    s2_pass=$(printf '%s' "${s2_pass:-}" | tr -d '[:cntrl:]')
    s2_pin=$(printf '%s' "${s2_pin:-}" | tr -d '[:space:]')
    s2_ip_alt=$(printf '%s' "${s2_ip_alt:-}" | tr -d '[:space:]"'"'"'[]')
    if [[ "$s2_ip" == *:* ]]; then
        s2_ipv6="$s2_ip"
        [[ "$s2_ip_alt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && s2_ipv4="$s2_ip_alt"
    else
        s2_ipv4="$s2_ip"
        [[ "$s2_ip_alt" == *:* ]] && s2_ipv6="$s2_ip_alt"
    fi

    if [ -z "$s2_ip" ] || [ -z "$s2_port" ] || [ -z "$s2_pass" ]; then
        echo -e "${C_RED} Ошибка: неверный формат токена Hysteria 2! Скопируйте токен с нового Сервера 2 (Пункт 2 -> 4 -> 8).${C_RESET}"
        return 1
    fi

    ensure_hysteria_installed || return 1

    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    [ -n "$s2_ipv4" ] && ip rule add to "${s2_ipv4}" lookup main priority 101 2>/dev/null || true
    [ -n "$s2_ipv6" ] && ip -6 rule add to "${s2_ipv6}" lookup main priority 101 2>/dev/null || true

    local active_target="$s2_ip"
    local cur_mode="${CASCADE_TRANSPORT_MODE:-dualstack}"
    if [ "$cur_mode" = "ipv4_only" ] && [ -n "$s2_ipv4" ]; then
        active_target="$s2_ipv4"
    elif [ "$cur_mode" = "ipv6_only" ] && [ -n "$s2_ipv6" ]; then
        active_target="$s2_ipv6"
    fi

    write_hysteria_client_yaml "$active_target" "$s2_port" "$s2_pass" "$s2_pin"
    safe_restart_systemd_service hysteria-client.service
    sleep 2

    if ! systemctl is-active --quiet hysteria-client.service; then
        echo -e "${C_RED} Служба hysteria-client НЕ запустилась с новым токеном! Журнал:${C_RESET}"
        journalctl -u hysteria-client.service -n 15 --no-pager || true
        return 1
    fi

    echo -e "${C_BLUE} Проверка нового выходного IP через локальный SOCKS5-мост Hysteria 2 (127.0.0.1:1080)...${C_RESET}"
    local test_ip
    test_ip=$(probe_hysteria_socks_exit_ip)
    if [ -z "$test_ip" ] && [ "$cur_mode" = "dualstack" ] && [ -n "$s2_ipv6" ] && [ "$active_target" != "$s2_ipv6" ]; then
        echo -e "${C_YELLOW} IPv4 QUIC недоступен, автоматическое переключение Dual-Stack моста Hysteria 2 на IPv6 ([${s2_ipv6}]:${s2_port})...${C_RESET}"
        active_target="$s2_ipv6"
        write_hysteria_client_yaml "$active_target" "$s2_port" "$s2_pass" "$s2_pin"
        safe_restart_systemd_service hysteria-client.service
        sleep 2
        test_ip=$(probe_hysteria_socks_exit_ip)
    fi

    if command -v tailscale &>/dev/null; then
        silent_run tailscale set --exit-node= 2>/dev/null || true
    fi
    render_xray_server_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "hysteria_local" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    touch /etc/default/bobarev-cascade
    sed -i '/^CASCADE_ROLE=/d;/^HYSTERIA_SERVER=/d;/^HYSTERIA_SERVER_V6=/d;/^HYSTERIA_PORT=/d;/^HYSTERIA_PASS=/d;/^HYSTERIA_CERT_PIN=/d;/^CASCADE_TRANSPORT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    {
        printf 'CASCADE_ROLE="ru_hysteria_entry"\n'
        printf 'CASCADE_TRANSPORT_MODE="%s"\n' "$cur_mode"
        printf 'HYSTERIA_SERVER="%s"\n' "${s2_ipv4:-$s2_ip}"
        printf 'HYSTERIA_SERVER_V6="%s"\n' "${s2_ipv6}"
        printf 'HYSTERIA_PORT="%s"\n' "$s2_port"
        printf 'HYSTERIA_PASS="%s"\n' "$s2_pass"
        printf 'HYSTERIA_CERT_PIN="%s"\n' "$s2_pin"
    } >> /etc/default/bobarev-cascade
    save_global_vless_credentials "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_PUB" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_REALITY_DEST" "$XRAY_XHTTP_PATH" 

    [ -z "$test_ip" ] && test_ip="Проверьте доступность UDP-порта ${s2_port} на новом Сервере 2"
    echo -e "\n${C_GREEN} ✔ Выходной сервер Hysteria 2 успешно переключен на ${C_BOLD}${active_target}:${s2_port}${C_RESET}${C_GREEN}!${C_RESET}"
    echo -e "   Новый выходной IP каскада: ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    echo -e "   Все клиентские ссылки VLESS-XHTTP в Shadowrocket остались прежними (служба bobarev-xray не перезапускалась)."
}

get_cascade_role_human() {
    case "${1:-}" in
        standalone_vless|standalone_naive) echo "Автономный сервер 2 -> 1: VLESS-XHTTP (Чистый IP / MASQUE / WG)" ;;
        ru_xray_entry)         echo "Каскад 2 -> 2: Сервер 1 (РФ: VLESS-XHTTP -> Finalmask -> Сервер 2)" ;;
        foreign_xray_exit)     echo "Каскад 2 -> 2: Сервер 2 (Зарубеж: VLESS-XHTTP -> Выход)" ;;
        ru_hysteria_entry)     echo "Каскад 2 -> 3: Сервер 1 (РФ: VLESS-XHTTP -> Hysteria 2 QUIC)" ;;
        foreign_hysteria_exit) echo "Каскад 2 -> 3: Сервер 2 (Зарубеж: Hysteria 2 QUIC -> Выход)" ;;
        ru_entry)              echo "Каскад / Шлюз 2 -> 4: Сервер 1 (VLESS-XHTTP -> Tailscale / Mullvad)" ;;
        foreign_warp_exit)     echo "Каскад / Шлюз 2 -> 4: Сервер 2 (Зарубеж: Tailscale -> Выход)" ;;
        cloudflare_cdn_vless)  echo "Зарубежный VPS за Cloudflare CDN 2 -> 5 (Прямой Xray TLS)" ;;
        cloudflare_cdn_nginx_mtls) echo "Зарубежный VPS за Cloudflare CDN 2 -> 5 (Nginx mTLS + Заглушка -> Xray XHTTP)" ;;
        ru_ygg_entry)          echo "Каскад 2 -> 7: Сервер 1 (РФ/Дом: VLESS-XHTTP -> Yggdrasil TLS)" ;;
        foreign_ygg_exit)      echo "Каскад 2 -> 7: Сервер 2 (Зарубеж: Yggdrasil TLS -> Xray Выход)" ;;
        ygg_gateway)           echo "Одиночный шлюз 2 -> 7: Yggdrasil (ygg0 + Tailscale 200::/7)" ;;
        *)                     echo "Не активен (${1:-не задана})" ;;
    esac
}

toggle_cascade_hysteria_transport_menu() {
    local CASCADE_ROLE="" CASCADE_TRANSPORT_MODE="dualstack" HYSTERIA_SERVER="" HYSTERIA_SERVER_V6="" HYSTERIA_PORT="36533" HYSTERIA_PASS="" HYSTERIA_CERT_PIN=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    if [ "${CASCADE_ROLE:-}" != "ru_hysteria_entry" ]; then
        local role_human
        role_human=$(get_cascade_role_human "${CASCADE_ROLE:-}")
        echo -e "${C_YELLOW} Каскад 2 -> 4 (VLESS-XHTTP -> Hysteria 2) сейчас не активен на этом сервере.${C_RESET}"
        echo -e "${C_BLUE} Текущий активный режим сервера: ${C_BOLD}${role_human}${C_RESET}"
        echo -e "${C_BLUE} Вы можете заранее выбрать режим транспорта ниже — он сохранится и автоматически применится при настройке Сервера 1 (Пункт 2), либо нажмите Отмена.${C_RESET}\n"
    fi

    local cur_mode="${CASCADE_TRANSPORT_MODE:-dualstack}"
    local s2_v4="${HYSTERIA_SERVER:-}"
    local s2_v6="${HYSTERIA_SERVER_V6:-}"
    local s2_port="${HYSTERIA_PORT:-36533}"
    local s2_pass="${HYSTERIA_PASS:-}"
    local s2_pin="${HYSTERIA_CERT_PIN:-}"

    if [[ "$s2_v4" == *:* ]]; then
        [ -z "$s2_v6" ] && s2_v6="$s2_v4"
        s2_v4=""
    fi

    if [ -z "$s2_pass" ] && [ -f /etc/hysteria/client.yaml ]; then
        s2_pass=$(awk -F'"' '/^auth:/{print $2; exit}' /etc/hysteria/client.yaml 2>/dev/null || true)
        s2_pin=$(awk -F'"' '/pinSHA256:/{print $2; exit}' /etc/hysteria/client.yaml 2>/dev/null || true)
    fi

    local cur_desc="Dual-Stack (IPv4 + IPv6 — автовыбор рабочего QUIC-канала с откатом на IPv6)"
    [ "$cur_mode" = "ipv4_only" ] && cur_desc="Только IPv4 (${s2_v4:-не задан}:${s2_port})"
    [ "$cur_mode" = "ipv6_only" ] && cur_desc="Только IPv6 ([${s2_v6:-не задан}]:${s2_port})"

    local t_choice=""
    if ! smart_menu "Транспорт Hysteria 2 между Сервером 1 и Сервером 2" "
Текущий режим: ${cur_desc}
Адреса Сервера 2: IPv4=${s2_v4:-не указан} | IPv6=${s2_v6:-не указан}

Выберите, по какому протоколу соединять Сервер 1 (РФ) и Сервер 2 (Зарубеж) (ключи VLESS и ссылки в Shadowrocket не меняются):" 20 "$WT_WIDTH" 3 "t_choice" \
        "1" " Dual-Stack: IPv4 + IPv6 (По умолчанию — автовыбор канала с резервом IPv6)" \
        "2" " Только IPv4 между серверами (Строго IPv4 QUIC, исключить IPv6-транзит)" \
        "3" " Только IPv6 между серверами (Строго IPv6 QUIC — обход блокировок IPv4 UDP)"; then
        return 0
    fi

    local new_mode="dualstack"
    [ "$t_choice" = "2" ] && new_mode="ipv4_only"
    [ "$t_choice" = "3" ] && new_mode="ipv6_only"

    if [ "${CASCADE_ROLE:-}" != "ru_hysteria_entry" ]; then
        mkdir -p /etc/default
        touch /etc/default/bobarev-cascade
        sed -i '/^CASCADE_TRANSPORT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        printf 'CASCADE_TRANSPORT_MODE="%s"\n' "$new_mode" >> /etc/default/bobarev-cascade
        chmod 600 /etc/default/bobarev-cascade
        echo -e "\n${C_GREEN} ✔ Предварительный выбор транспорта (${C_BOLD}${new_mode}${C_RESET}${C_GREEN}) сохранен и будет использован при запуске каскада Hysteria 2 (Пункт 2).${C_RESET}"
        return 0
    fi

    if [ "$new_mode" = "ipv4_only" ] && [ -z "$s2_v4" ]; then
        prompt_default "Введите IPv4-адрес Зарубежного Сервера 2:" "" s2_v4
        if [ "$MODULE_CANCELED" = true ] || [ -z "$s2_v4" ]; then return 0; fi
        s2_v4=$(printf '%s' "$s2_v4" | tr -d '[:space:]')
    elif [ "$new_mode" = "ipv6_only" ] && [ -z "$s2_v6" ]; then
        prompt_default "Введите IPv6-адрес Зарубежного Сервера 2 (без скобок):" "" s2_v6
        if [ "$MODULE_CANCELED" = true ] || [ -z "$s2_v6" ]; then return 0; fi
        s2_v6=$(printf '%s' "$s2_v6" | tr -d '[:space:][]')
    elif [ "$new_mode" = "dualstack" ] && [ -z "$s2_v6" ]; then
        if prompt_yn "Для полноценного Dual-Stack укажите IPv6-адрес Сервера 2 (или нажмите Нет, если на Сервере 2 только IPv4):" "false"; then
            prompt_default "Введите IPv6-адрес Зарубежного Сервера 2:" "" s2_v6
            s2_v6=$(printf '%s' "${s2_v6:-}" | tr -d '[:space:][]')
        fi
    fi

    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    [ -n "$s2_v4" ] && ip rule add to "$s2_v4" lookup main priority 101 2>/dev/null || true
    [ -n "$s2_v6" ] && ip -6 rule add to "$s2_v6" lookup main priority 101 2>/dev/null || true

    local target_ip="${s2_v4:-$s2_v6}"
    [ "$new_mode" = "ipv4_only" ] && target_ip="$s2_v4"
    [ "$new_mode" = "ipv6_only" ] && target_ip="$s2_v6"

    write_hysteria_client_yaml "$target_ip" "$s2_port" "$s2_pass" "$s2_pin"
    safe_restart_systemd_service hysteria-client.service
    sleep 2

    local test_ip
    test_ip=$(probe_hysteria_socks_exit_ip)
    if [ -z "$test_ip" ] && [ "$new_mode" = "dualstack" ] && [ -n "$s2_v6" ] && [ "$target_ip" != "$s2_v6" ]; then
        echo -e "${C_YELLOW} IPv4 QUIC не ответил, переключаю Dual-Stack мост на IPv6 ([${s2_v6}]:${s2_port})...${C_RESET}"
        target_ip="$s2_v6"
        write_hysteria_client_yaml "$target_ip" "$s2_port" "$s2_pass" "$s2_pin"
        safe_restart_systemd_service hysteria-client.service
        sleep 2
        test_ip=$(probe_hysteria_socks_exit_ip)
    fi

    sed -i '/^CASCADE_TRANSPORT_MODE=/d;/^HYSTERIA_SERVER=/d;/^HYSTERIA_SERVER_V6=/d;/^HYSTERIA_PASS=/d;/^HYSTERIA_CERT_PIN=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    {
        printf 'CASCADE_TRANSPORT_MODE="%s"\n' "$new_mode"
        printf 'HYSTERIA_SERVER="%s"\n' "${s2_v4:-$target_ip}"
        printf 'HYSTERIA_SERVER_V6="%s"\n' "$s2_v6"
        printf 'HYSTERIA_PASS="%s"\n' "$s2_pass"
        printf 'HYSTERIA_CERT_PIN="%s"\n' "$s2_pin"
    } >> /etc/default/bobarev-cascade
    chmod 600 /etc/default/bobarev-cascade

    echo -e "\n${C_GREEN} ✔ Режим межсерверного транспорта Hysteria 2 переключен на: ${C_BOLD}${new_mode}${C_RESET} (активный узел: ${C_BOLD}${target_ip}:${s2_port}${C_RESET})"
    [ -n "$test_ip" ] && echo -e "   Выходной IP каскада: ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    echo -e "   Все клиентские ссылки VLESS-XHTTP в Shadowrocket остались прежними."
}

manage_cascade_hysteria_menu() {
    while true; do
        MODULE_CANCELED=false
        local c_state="Не активен"
        if systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
            if is_warp_active; then
                c_state="Активен Сервер 2 (Зарубеж: Hysteria 2 -> Cloudflare MASQUE)"
            else
                c_state="Активен Сервер 2 (Зарубеж: Hysteria 2 -> Чистый IP сервера)"
            fi
        elif systemctl is-active --quiet hysteria-client.service 2>/dev/null; then
            local h_srv_info="" h_tr_mode="dualstack"
            if [ -f /etc/default/bobarev-cascade ]; then
                # shellcheck disable=SC1091
                source /etc/default/bobarev-cascade
                h_srv_info="${HYSTERIA_SERVER:-}"
                h_tr_mode="${CASCADE_TRANSPORT_MODE:-dualstack}"
            fi
            c_state="Активен Сервер 1 (РФ: VLESS-XHTTP -> Hysteria 2 ${h_srv_info} [${h_tr_mode}])"
        fi

        local c_choice
        if ! smart_menu " Каскад / Сервер Hysteria 2 (VLESS-XHTTP + Hysteria 2 QUIC)" "
Статус моста: $c_state
Выберите действие:" 22 "$WT_WIDTH" 9 "c_choice" \
        "1" " Сервер 2 (Зарубеж или Автономный): Hysteria 2 QUIC -> Выход" \
        "2" " Сервер 1 (РФ): VLESS-XHTTP -> Hysteria 2 QUIC" \
        "3" " Выбрать выходной сервер (Токен Hysteria 2)" \
        "4" " Транспорт между серверами: IPv4+IPv6 / Только IPv4 / Только IPv6" \
        "5" " Управление ключами VLESS-XHTTP, Path и смена SNI" \
        "6" " Показать ссылки для Shadowrocket" \
        "7" " Переключить выход Сервера 2: Чистый IP <-> Cloudflare MASQUE" \
        "8" " Показать токен подключения для Сервера 1" \
        "9" " Остановить службы Hysteria 2" \
        "0" " Вернуться в главное меню" || [ "$c_choice" = "0" ]; then
            break
        fi

        clear
        case "$c_choice" in
            1) setup_cascade_hysteria_server2_foreign || true; pause_enter ;;
            2) setup_cascade_hysteria_server1_ru || true; pause_enter ;;
            3) change_cascade_hysteria_exit_server_interactive || true; pause_enter ;;
            4) toggle_cascade_hysteria_transport_menu || true; pause_enter ;;
            5) manage_vless_users_menu ;;
            6) print_vless_shadowrocket_links; pause_enter ;;
            7) toggle_foreign_warp_menu; pause_enter ;;
            8)
                if [ -f /etc/default/bobarev-cascade ]; then
                    # shellcheck disable=SC1091
                    source /etc/default/bobarev-cascade
                    if [ -n "${HYSTERIA_TOKEN:-}" ]; then
                        echo -e "${C_CYAN} Токены Hysteria 2 для подключения Сервера 1 (РФ):${C_RESET}
"
                        echo -e "   ${C_BOLD}Основной токен (Dual-Stack IPv4 + IPv6):${C_RESET}"
                        echo -e "    ${C_BOLD}${C_GREEN}${HYSTERIA_TOKEN}${C_RESET}
"
                        if [ -n "${HYSTERIA_TOKEN_V6:-}" ]; then
                            echo -e "   ${C_BOLD}Резервный токен (Приоритет IPv6):${C_RESET}"
                            echo -e "    ${C_BOLD}${C_CYAN}${HYSTERIA_TOKEN_V6}${C_RESET}
"
                        fi
                    else
                        echo -e "${C_YELLOW} Токен Hysteria 2 еще не создан на этом сервере.${C_RESET}"
                    fi
                fi
                pause_enter
                ;;
            9)
                if prompt_yn "Остановить и отключить службы Hysteria 2 на этом сервере?" "false"; then
                    silent_run systemctl stop hysteria-server.service hysteria-client.service bobarev-xray.service
                    silent_run systemctl disable hysteria-server.service hysteria-client.service bobarev-xray.service
                    rm -f /etc/hysteria/client.yaml /etc/hysteria/config.yaml
                    if [ -f /etc/default/bobarev-cascade ]; then
                        sed -i 's/CASCADE_ROLE="ru_hysteria_entry"/CASCADE_ROLE="none"/' /etc/default/bobarev-cascade 2>/dev/null || true
                    fi
                    echo -e "${C_GREEN} Службы Hysteria 2 остановлены и отключены.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

# ==============================================================================
# МОДУЛЬ 21: КАСКАД 3 (NAIVEPROXY -> XRAY REALITY VLESS -> WARP / ЧИСТЫЙ IP)
# ==============================================================================
ensure_xray_installed() {
    if [ -x "/usr/local/bin/xray" ]; then
        return 0
    fi
    echo -e "${C_BLUE} Скачивание и установка Xray-core с официального репозитория XTLS...${C_RESET}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -yq curl wget unzip ca-certificates >/dev/null 2>&1

    local arch=$(dpkg --print-architecture 2>/dev/null || echo "amd64")
    local x_zip="Xray-linux-64.zip"
    if [ "$arch" = "arm64" ] || [ "$arch" = "aarch64" ]; then
        x_zip="Xray-linux-arm64-v8a.zip"
    fi

    local tmp_xray=$(mktemp -d /root/.xray-XXXXXX)
    local x_url="https://github.com/XTLS/Xray-core/releases/latest/download/${x_zip}"

    if ! curl -fsSL "$x_url" -o "${tmp_xray}/xray.zip"; then
        rm -rf "$tmp_xray"
        echo -e "${C_RED} Ошибка скачивания архива Xray-core с GitHub.${C_RESET}"
        return 1
    fi
    if curl -fsSL "${x_url}.dgst" -o "${tmp_xray}/xray.zip.dgst" 2>/dev/null; then
        local exp_xray_sha=$(awk -F'= ' '/^SHA2-256=/{print $2; exit}' "${tmp_xray}/xray.zip.dgst" | tr -d '[:space:]' || true)
        if [ -n "$exp_xray_sha" ] && ! verify_sha256 "${tmp_xray}/xray.zip" "$exp_xray_sha"; then
            rm -rf "$tmp_xray"
            return 1
        fi
    fi

    unzip -qo "${tmp_xray}/xray.zip" -d "$tmp_xray"
    if [ -f "${tmp_xray}/xray" ]; then
        cp -f "${tmp_xray}/xray" /usr/local/bin/xray
        chmod +x /usr/local/bin/xray
    else
        rm -rf "$tmp_xray"
        echo -e "${C_RED} Бинарник xray не найден в распакованном архиве!${C_RESET}"
        return 1
    fi
    rm -rf "$tmp_xray"
    local x_ver_str=""
    x_ver_str=$(/usr/local/bin/xray version 2>/dev/null | sed -n '1p' || true)
    echo -e "${C_GREEN} Xray-core успешно установлен: ${x_ver_str:-готов}${C_RESET}"
    return 0
}

write_xray_service() {
    cat << 'SVC_EOF' > /etc/systemd/system/bobarev-xray.service
[Unit]
Description=Bobarev Shell Xray-core Cascade Service
After=network.target network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Nice=-10
LimitNOFILE=1048576
ExecStart=/usr/local/bin/xray run -c /etc/xray/config.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC_EOF
    silent_run systemctl daemon-reload
}

render_xray_server_config() {
    local x_port="$1"
    local x_uuid="$2"
    local x_priv="$3"
    local x_short_id="$4"
    local x_sni="${5:-www.microsoft.com}"
    local exit_mode="${6:-direct}"
    local x_path="${7:-${XRAY_XHTTP_PATH:-/xhttp-stream}}"
    local reality_dest="${8:-${XRAY_REALITY_DEST:-${x_sni}:443}}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    local srv_names_json="\"${x_sni}\", \"www.microsoft.com\""
    if [[ "$reality_dest" == 127.0.0.1:* ]] || [[ "$x_sni" == "www.microsoft.com" ]]; then
        srv_names_json="\"${x_sni}\""
    fi
    local sec_type="reality"
    local sec_settings_json="\"realitySettings\": {
          \"show\": false,
          \"dest\": \"${reality_dest}\",
          \"xver\": 0,
          \"serverNames\": [
            ${srv_names_json}
          ],
          \"privateKey\": \"${x_priv}\",
          \"shortIds\": [
            \"${x_short_id}\",
            \"\"
          ]
        }"
    if [ "$reality_dest" = "TLS_DIRECT" ] || [ "${XRAY_SEC_MODE:-reality}" = "tls" ]; then
        sec_type="tls"
        sec_settings_json="\"tlsSettings\": {
          \"serverName\": \"${x_sni}\",
          \"alpn\": [\"h2\", \"http/1.1\"],
          \"certificates\": [
            {
              \"certificateFile\": \"/etc/letsencrypt/live/${x_sni}/fullchain.pem\",
              \"keyFile\": \"/etc/letsencrypt/live/${x_sni}/privkey.pem\"
            }
          ]
        }"
    fi

    mkdir -p /etc/xray

    if [ "$exit_mode" = "warp" ] || [ "$exit_mode" = "masque" ]; then
        # Умная маршрутизация для VLESS-XHTTP -> Cloudflare MASQUE (usque на
        # 127.0.0.1:1080):
        # 1) Вход vless-xhttp-in работает по современному протоколу XHTTP ("mode":
        # "auto", принимает auto, packet-up, stream-up, stream-one).
        # 2) Выход masque-out использует freedom с dialerProxy: "usque-raw" и
        # sockopt.domainStrategy: "UseIPv4",
        # чтобы Xray сам мгновенно резолвил домены в IPv4 на сервере и передавал в
        # usque готовый IPv4-адрес
        # (полностью исключает ошибку 'DNS resolution failed: i/o timeout' внутри
        # usque после простоя!).
        cat << EOF > /etc/xray/config.json
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-xhttp-in",
      "port": ${x_port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${x_uuid}"
          }
        ],
        "decryption": "${XRAY_VLESS_DEC:-none}"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "${sec_type}",
        "xhttpSettings": {
          "path": "${x_path}",
          "mode": "auto",
$(render_xhttp_extra_json "          ")
        },
        ${sec_settings_json}
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    },
    {
      "tag": "local-test-in",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {
        "auth": "noauth",
        "udp": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "dialerProxy": "usque-raw",
          "domainStrategy": "UseIPv4",
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "usque-raw",
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": 1080
          }
        ]
      },
      "streamSettings": {
        "sockopt": {
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "direct-udp",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "UseIPv4v6"
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "network": "udp",
        "outboundTag": "direct-udp"
      },
      {
        "type": "field",
        "network": "tcp",
        "outboundTag": "masque-out"
      }
    ]
  }
}
EOF
        chmod 600 /etc/xray/config.json
        return 0
    fi

    local outbound_json=""
    if [ "$exit_mode" = "hysteria_local" ]; then
        outbound_json='{
      "tag": "direct",
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": 1080
          }
        ]
      }
    }'
    elif [ "$exit_mode" = "tailscale_exit" ]; then
        outbound_json='{
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "UseIPv4v6",
          "tcpNoDelay": true
        }
      }
    }'
    else
        local iface_field=""
        if [ "$exit_mode" = "direct" ]; then
            local wan_dev
            wan_dev=$(get_wan_if)
            if [ -n "$wan_dev" ] && [ -d "/sys/class/net/$wan_dev" ]; then
                iface_field="\"interface\": \"${wan_dev}\","
            fi
        fi
        outbound_json='{
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "finalmask": {
          "tcp": [
            {
              "type": "fragment",
              "settings": {
                "packets": "tlshello",
                "length": "40-60",
                "delay": "30-50"
              }
            }
          ]
        },
        "sockopt": {
          '"${iface_field}"'
          "domainStrategy": "UseIPv4v6",
          "tcpNoDelay": true
        }
      }
    }'
    fi

    local dns_extra_outbound=""
    local dns_extra_rule=""
    local up_dns="${XRAY_UPSTREAM_DNS:-}"
    if [ -n "$up_dns" ]; then
        local lan_wan_dev lan_iface_line=""
        lan_wan_dev=$(get_wan_if)
        if [ -n "$lan_wan_dev" ] && [ -d "/sys/class/net/$lan_wan_dev" ]; then
            lan_iface_line="\"interface\": \"${lan_wan_dev}\","
        fi
        dns_extra_outbound=",
    {
      \"tag\": \"keenetic-dns-out\",
      \"protocol\": \"dns\",
      \"settings\": {
        \"address\": \"${up_dns}\",
        \"port\": 53,
        \"nonIPQuery\": \"skip\"
      },
      \"streamSettings\": {
        \"sockopt\": {
          ${lan_iface_line}
          \"tcpNoDelay\": true
        }
      }
    }"
        dns_extra_rule="{
        \"type\": \"field\",
        \"inboundTag\": [\"vless-xhttp-in\"],
        \"port\": 53,
        \"outboundTag\": \"keenetic-dns-out\"
      },
      "
    fi

    cat << EOF > /etc/xray/config.json
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-xhttp-in",
      "port": ${x_port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${x_uuid}"
          }
        ],
        "decryption": "${XRAY_VLESS_DEC:-none}"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "${sec_type}",
        "xhttpSettings": {
          "path": "${x_path}",
          "mode": "auto",
$(render_xhttp_extra_json "          ")
        },
        ${sec_settings_json}
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    ${outbound_json}${dns_extra_outbound}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      ${dns_extra_rule}{
        "type": "field",
        "inboundTag": ["vless-xhttp-in"],
        "outboundTag": "direct"
      }
    ]
  }
}
EOF
    chmod 600 /etc/xray/config.json
}

render_xray_cascade_s1_config() {
    local s1_port="$1"
    local s1_uuid="$2"
    local s1_priv="$3"
    local s1_short_id="$4"
    local s1_sni="${5:-www.microsoft.com}"
    local s2_ip="$6"
    local s2_port="$7"
    local s2_uuid="$8"
    local s2_pub="$9"
    local s2_short_id="${10}"
    local s2_sni="${11:-www.microsoft.com}"
    local s1_path="${12:-${XRAY_XHTTP_PATH:-/xhttp-stream}}"
    local s2_path="${13:-${S2_XRAY_PATH:-/xhttp-stream}}"
    local s1_dest="${14:-${XRAY_REALITY_DEST:-${s1_sni}:443}}"
    [[ "$s1_path" != /* ]] && s1_path="/${s1_path}"
    [[ "$s2_path" != /* ]] && s2_path="/${s2_path}"
    local s1_srv_names="\"${s1_sni}\", \"www.microsoft.com\""
    if [[ "$s1_dest" == 127.0.0.1:* ]] || [[ "$s1_sni" == "www.microsoft.com" ]]; then
        s1_srv_names="\"${s1_sni}\""
    fi

    local s2_ipv6="${15:-${S2_XRAY_IPV6:-}}"
    local tr_mode="${16:-${CASCADE_TRANSPORT_MODE:-dualstack}}"
    local frag_domain_strategy="UseIPv4v6"
    local active_s2_ip="$s2_ip"
    if [ "$tr_mode" = "ipv4_only" ]; then
        frag_domain_strategy="UseIPv4"
    elif [ "$tr_mode" = "ipv6_only" ]; then
        frag_domain_strategy="UseIPv6"
        [ -n "$s2_ipv6" ] && active_s2_ip="$s2_ipv6"
    fi

    local outbound_v6_extra=""
    local routing_target_line='"outboundTag": "proxy"'
    local routing_balancers_block=""
    if [ "$tr_mode" = "dualstack" ] && [ -n "$s2_ipv6" ] && [ "$s2_ipv6" != "$active_s2_ip" ]; then
        outbound_v6_extra=",
    {
      \"tag\": \"proxy-v6\",
      \"protocol\": \"vless\",
      \"settings\": {
        \"vnext\": [
          {
            \"address\": \"${s2_ipv6}\",
            \"port\": ${s2_port},
            \"users\": [
              {
                \"id\": \"${s2_uuid}\",
                \"encryption\": \"none\"
              }
            ]
          }
        ]
      },
      \"streamSettings\": {
        \"network\": \"xhttp\",
        \"security\": \"reality\",
        \"xhttpSettings\": {
          \"path\": \"${s2_path}\",
          \"mode\": \"stream-one\",
          \"extra\": {
            \"xPaddingBytes\": \"100-1000\",
            \"noGRPCHeader\": true,
            \"xmux\": {
              \"maxConcurrency\": \"16-32\",
              \"maxConnections\": 0,
              \"cMaxReuseTimes\": 0,
              \"hMaxRequestTimes\": \"600-900\",
              \"hMaxReusableSecs\": \"1800-3000\",
              \"hKeepAlivePeriod\": 0
            }
          }
        },
        \"realitySettings\": {
          \"show\": false,
          \"fingerprint\": \"firefox\",
          \"serverName\": \"${s2_sni}\",
          \"publicKey\": \"${s2_pub}\",
          \"shortId\": \"${s2_short_id}\",
          \"spiderX\": \"\"
        },
        \"sockopt\": {
          \"dialerProxy\": \"fragment\",
          \"tcpNoDelay\": true
        }
      }
    }"
        routing_target_line='"balancerTag": "proxy-bal"'
        routing_balancers_block=',
    "balancers": [
      {
        "tag": "proxy-bal",
        "selector": ["proxy", "proxy-v6"],
        "strategy": {"type": "random"}
      }
    ]'
    fi

    local wan_dev
    wan_dev=$(get_wan_if)
    local frag_iface_line=""
    if [ -n "$wan_dev" ] && [ -d "/sys/class/net/$wan_dev" ]; then
        frag_iface_line="\"interface\": \"${wan_dev}\","
    fi

    mkdir -p /etc/xray
    cat << EOF > /etc/xray/config.json
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-xhttp-in",
      "port": ${s1_port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${s1_uuid}"
          }
        ],
        "decryption": "${XRAY_VLESS_DEC:-none}"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "xhttpSettings": {
          "path": "${s1_path}",
          "mode": "auto",
$(render_xhttp_extra_json "          ")
        },
        "realitySettings": {
          "show": false,
          "dest": "${s1_dest}",
          "xver": 0,
          "serverNames": [
            ${s1_srv_names}
          ],
          "privateKey": "${s1_priv}",
          "shortIds": [
            "${s1_short_id}",
            ""
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    },
    {
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {
        "auth": "noauth",
        "udp": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${active_s2_ip}",
            "port": ${s2_port},
            "users": [
              {
                "id": "${s2_uuid}",
                "encryption": "none"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "xhttpSettings": {
          "path": "${s2_path}",
          "mode": "stream-one",
          "extra": {
            "xPaddingBytes": "${XRAY_XHTTP_PAD:-100-1000}",
            "noGRPCHeader": true,
            "xmux": {
              "maxConcurrency": "${XRAY_XMUX_CONC:-16-32}",
              "maxConnections": 0,
              "cMaxReuseTimes": 0,
              "hMaxRequestTimes": "${XRAY_XMUX_REQS:-600-900}",
              "hMaxReusableSecs": "${XRAY_XMUX_SECS:-1800-3000}",
              "hKeepAlivePeriod": 0
            }
          }
        },
        "realitySettings": {
          "show": false,
          "fingerprint": "firefox",
          "serverName": "${s2_sni}",
          "publicKey": "${s2_pub}",
          "shortId": "${s2_short_id}",
          "spiderX": ""
        },
        "sockopt": {
          "dialerProxy": "fragment",
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "fragment",
      "protocol": "freedom",
      "streamSettings": {
        "finalmask": {
          "tcp": [
            {
              "type": "fragment",
              "settings": {
                "packets": "1-3",
                "length": "100-200",
                "delay": "10-20"
              }
            }
          ]
        },
        "sockopt": {
          ${frag_iface_line}
          "domainStrategy": "${frag_domain_strategy}",
          "tcpNoDelay": true
        }
      }
    }${outbound_v6_extra}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "inboundTag": ["vless-xhttp-in", "socks-in"],
        ${routing_target_line}
      }
    ]${routing_balancers_block}
  }
}
EOF
    chmod 600 /etc/xray/config.json
}

render_xray_client_config() {
    local s2_ip="$1"
    local s2_port="$2"
    local s2_uuid="$3"
    local s2_pub="$4"
    local s2_short_id="$5"
    local s2_sni="${6:-www.microsoft.com}"
    local s1_port="${7:-443}"
    local s1_sni="${8:-www.microsoft.com}"
    local s2_path="${9:-/xhttp-stream}"
    generate_xray_reality_credentials || return 1
    render_xray_cascade_s1_config "$s1_port" "$GEN_X_UUID" "$GEN_X_PRIV" "$GEN_X_SHORT_ID" "$s1_sni" "$s2_ip" "$s2_port" "$s2_uuid" "$s2_pub" "$s2_short_id" "$s2_sni" "$GEN_X_PATH" "$s2_path"
}

setup_cascade_xray_server2_foreign() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 2 (ЗАРУБЕЖНЫЙ ВЫХОД): VLESS-XHTTP (REALITY) -> MASQUE / ЧИСТЫЙ IP ===${C_RESET}"
    local cur_role=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        cur_role="${CASCADE_ROLE:-}"
    fi

    local x_port="443"
    prompt_default "1/3. Введите TCP-порт для приема VLESS-XHTTP (рекомендуется 443):" "$x_port" x_port
    if [ "$MODULE_CANCELED" = true ] || [ -z "$x_port" ]; then return 0; fi
    x_port="${x_port//[^0-9]/}"
    [ -z "$x_port" ] && x_port="443"

    local x_sni="www.microsoft.com" x_dest=""
    select_reality_sni_and_dest_interactive "$x_sni" || return 0
    x_sni="$SELECT_SNI_RESULT"
    x_dest="$SELECT_DEST_RESULT"

    local exit_choice=""
    if ! smart_menu "3/3. Выход в интернет на Зарубежном Сервере 2 (VLESS-XHTTP)" "
Как выпускать трафик из Xray в интернет?" 16 "$WT_WIDTH" 2 "exit_choice" \
    "1" " Чистый зарубежный IP (Напрямую с этого сервера — БЕЗ MASQUE, макс. скорость!)" \
    "2" " Через Cloudflare MASQUE (Usque — чистый IP CDN Cloudflare без капч и блокировок)"; then
        return 0
    fi

    local exit_mode="direct"
    [ "$exit_choice" = "2" ] && exit_mode="warp"

    local allow_self=""
    [ "$cur_role" = "foreign_xray_exit" ] && allow_self="xray|usque"
    local ports_to_scan=("${x_port}/tcp")
    [ "$exit_mode" = "warp" ] && ports_to_scan+=("1080/tcp" "10808/tcp")

    if ! scan_and_warn_occupied_ports_interactive "Пункт 2 — Каскад: VLESS-XHTTP (Сервер 2 Зарубеж)" "$allow_self" "${ports_to_scan[@]}"; then
        return 0
    fi

    ensure_xray_installed || return 1
    enable_routing_optimizations || true
    apply_naive_tcp_tuning_profile "balanced"

    generate_xray_reality_credentials || return 1
    local x_priv="$GEN_X_PRIV"
    local x_pub="$GEN_X_PUB"
    local x_uuid="$GEN_X_UUID"
    local x_short_id="$GEN_X_SHORT_ID"
    local x_path="$GEN_X_PATH"

    apply_foreign_exit_mode "$exit_mode"
    render_xray_server_config "$x_port" "$x_uuid" "$x_priv" "$x_short_id" "$x_sni" "$exit_mode" "$x_path" "$x_dest"
    write_xray_service

    if ! /usr/local/bin/xray run -test -c /etc/xray/config.json >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка проверки синтаксиса /etc/xray/config.json:${C_RESET}"
        /usr/local/bin/xray run -test -c /etc/xray/config.json || true
        return 1
    fi

    safe_restart_systemd_service bobarev-xray.service
    sleep 2

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray НЕ запустилась! Журнал ошибок:${C_RESET}"
        journalctl -u bobarev-xray.service -n 15 --no-pager || true
        return 1
    fi

    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${x_port}/tcp" comment 'Xray VLESS XHTTP REALITY'
        silent_run ufw reload
    fi

    local wan_dev
    wan_dev=$(get_wan_if)
    local pub_ip=""
    if [ -n "$wan_dev" ]; then
        pub_ip=$(ip -4 -o addr show dev "$wan_dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ]; then
        pub_ip=$(ip -4 -o addr show scope global 2>/dev/null | grep -vE 'tailscale|wg|tun|tap|docker|br-|veth|lo' | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ] || [[ "$pub_ip" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.) ]]; then
        local ext_v4=""
        ext_v4=$(curl -4 -s --max-time 4 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || true)
        [ -z "$ext_v4" ] && ext_v4=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$ext_v4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && pub_ip="$ext_v4"
    fi
    local pub_ipv6=""
    if [ -n "$wan_dev" ]; then
        pub_ipv6=$(ip -6 -o addr show dev "$wan_dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ipv6" ]; then
        pub_ipv6=$(get_wan_global_ipv6)
    fi
    if [ -z "$pub_ipv6" ]; then
        pub_ipv6=$(curl -6 -s --max-time 4 https://[2606:4700:4700::1111]/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]' || true)
    fi
    if [ -z "$pub_ip" ] && [ -n "$pub_ipv6" ]; then
        pub_ip="$pub_ipv6"
    fi

    local bridge_token
    bridge_token=$(printf '%s|%s|%s|%s|%s|%s|%s|%s' "$pub_ip" "$x_port" "$x_uuid" "$x_pub" "$x_short_id" "$x_sni" "$x_path" "$pub_ipv6" | base64 -w0 2>/dev/null || printf '%s|%s|%s|%s|%s|%s|%s|%s' "$pub_ip" "$x_port" "$x_uuid" "$x_pub" "$x_short_id" "$x_sni" "$x_path" "$pub_ipv6" | base64 | tr -d '\n\r ')
    local bridge_token_v6=""
    if [ -n "$pub_ipv6" ]; then
        bridge_token_v6=$(printf '%s|%s|%s|%s|%s|%s|%s|%s' "$pub_ipv6" "$x_port" "$x_uuid" "$x_pub" "$x_short_id" "$x_sni" "$x_path" "$pub_ip" | base64 -w0 2>/dev/null || printf '%s|%s|%s|%s|%s|%s|%s|%s' "$pub_ipv6" "$x_port" "$x_uuid" "$x_pub" "$x_short_id" "$x_sni" "$x_path" "$pub_ip" | base64 | tr -d '\n\r ')
    fi

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="foreign_xray_exit"
FOREIGN_EXIT_MODE="$exit_mode"
XRAY_PORT="$x_port"
XRAY_UUID="$x_uuid"
XRAY_PRIV="$x_priv"
XRAY_PUB="$x_pub"
XRAY_SHORT_ID="$x_short_id"
XRAY_SNI="$x_sni"
XRAY_REALITY_DEST="$x_dest"
XRAY_XHTTP_PATH="$x_path"
XRAY_TOKEN="$bridge_token"
XRAY_TOKEN_V6="$bridge_token_v6"
SERVER_PUB_IP="$pub_ip"
SERVER_PUB_IPV6="$pub_ipv6"
EOF
    chmod 600 /etc/default/bobarev-cascade

    echo -e "\n${C_GREEN} Сервер 2 (Xray VLESS-XHTTP [порт: $x_port/tcp, Path: $x_path, SNI: $x_sni, выход: $exit_mode]) успешно запущен!${C_RESET}"
    echo -e "\n${C_CYAN} ТОКЕНЫ ДЛЯ СЕРВЕРА 1 (РФ — КАСКАД VLESS-XHTTP + FINALMASK):${C_RESET}"
    echo -e "   ${C_BOLD}Основной токен (IPv4):${C_RESET}"
    echo -e "    ${C_BOLD}${C_GREEN}${bridge_token}${C_RESET}"
    if [ -n "$bridge_token_v6" ]; then
        echo -e "\n   ${C_BOLD}Резервный токен (IPv6 — обход блокировки IPv4):${C_RESET}"
        echo -e "    ${C_BOLD}${C_CYAN}${bridge_token_v6}${C_RESET}"
    fi
    echo ""
    print_vless_shadowrocket_links
}

setup_cascade_xray_server1_ru() {
    echo -e "${C_CYAN} === НАСТРОЙКА СЕРВЕРА 1 (ВХОД РФ): VLESS-XHTTP -> FINALMASK -> СЕРВЕР 2 ===${C_RESET}"
    local s1_port="443"
    local s1_sni="www.microsoft.com"
    local cur_role=""
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        s1_port="${XRAY_PORT:-443}"
        s1_sni="${XRAY_SNI:-www.microsoft.com}"
        cur_role="${CASCADE_ROLE:-}"
    fi

    local token_in=""
    prompt_clean "1/3. Вставьте Токен соединения VLESS-XHTTP с Зарубежного Сервера 2:" token_in
    if [ "$MODULE_CANCELED" = true ] || [ -z "$token_in" ]; then return 0; fi

    local clean_b64
    clean_b64=$(printf '%s' "$token_in" | tr -d '[:space:]')
    local decoded
    decoded=$(printf '%s' "$clean_b64" | base64 -d 2>/dev/null | tr -d '\r\n' || echo "")
        local s2_ip="" s2_port="" s2_uuid="" s2_pub="" s2_short_id="" s2_sni="" s2_path="" s2_ip_alt="" s2_ipv4="" s2_ipv6=""
    IFS='|' read -r s2_ip s2_port s2_uuid s2_pub s2_short_id s2_sni s2_path s2_ip_alt <<< "$decoded"
    [ -z "$s2_path" ] && s2_path="/xhttp-stream"
    s2_ip=$(printf '%s' "$s2_ip" | tr -d '[:space:][]')
    s2_ip_alt=$(printf '%s' "${s2_ip_alt:-}" | tr -d '[:space:][]')
    if [[ "$s2_ip" == *:* ]]; then
        s2_ipv6="$s2_ip"
        [[ "$s2_ip_alt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && s2_ipv4="$s2_ip_alt"
    else
        s2_ipv4="$s2_ip"
        [[ "$s2_ip_alt" == *:* ]] && s2_ipv6="$s2_ip_alt"
    fi

    if [ -z "$s2_ip" ] || [ -z "$s2_port" ] || [ -z "$s2_uuid" ] || [ -z "$s2_pub" ]; then
        echo -e "${C_RED} Ошибка: Неверный формат Токена Xray! Скопируйте свежий токен с Сервера 2.${C_RESET}"
        return 1
    fi

    ensure_or_init_global_vless_inbound_interactive "Пункт 2 — Каскад: VLESS-XHTTP + Finalmask (Сервер 1 РФ)" "10808/tcp" || return 0
    s1_port="$XRAY_PORT"
    s1_sni="$XRAY_SNI"
    local s1_dest="$XRAY_REALITY_DEST"

    enable_routing_optimizations || true
    silent_run systemctl stop hysteria-client.service 2>/dev/null || true
    if command -v tailscale &>/dev/null; then
        silent_run tailscale set --exit-node= 2>/dev/null || true
    fi

    echo -e "${C_BLUE} Запуск каскадного моста VLESS-XHTTP (Finalmask -> ${s2_ip}:${s2_port}, Path: ${s2_path}) без остановки Tailscale...${C_RESET}"
    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    [ -n "$s2_ipv4" ] && ip rule add to "$s2_ipv4" lookup main priority 101 2>/dev/null || true
    [ -n "$s2_ipv6" ] && ip -6 rule add to "$s2_ipv6" lookup main priority 101 2>/dev/null || true

    load_global_vless_credentials || true
    local s1_uuid="$GEN_X_UUID"
    local s1_priv="$GEN_X_PRIV"
    local s1_pub="$GEN_X_PUB"
    local s1_short_id="$GEN_X_SHORT_ID"
    local s1_path="$GEN_X_PATH"

    local cur_x_trans="${CASCADE_TRANSPORT_MODE:-dualstack}"
    [[ -n "$s2_ipv6" && -z "$s2_ipv4" ]] && cur_x_trans="ipv6_only"

    render_xray_cascade_s1_config "$s1_port" "$s1_uuid" "$s1_priv" "$s1_short_id" "$s1_sni" "${s2_ipv4:-$s2_ip}" "$s2_port" "$s2_uuid" "$s2_pub" "$s2_short_id" "$s2_sni" "$s1_path" "$s2_path" "$s1_dest" "$s2_ipv6" "$cur_x_trans"
    write_xray_service

    if ! /usr/local/bin/xray run -test -c /etc/xray/config.json >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка проверки синтаксиса /etc/xray/config.json:${C_RESET}"
        /usr/local/bin/xray run -test -c /etc/xray/config.json || true
        return 1
    fi

    safe_restart_systemd_service bobarev-xray.service
    sleep 2

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray НЕ запустилась! Журнал:${C_RESET}"
        journalctl -u bobarev-xray.service -n 15 --no-pager || true
        return 1
    fi

    local wan_dev_s1 pub_ip pub_ip6
    wan_dev_s1=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev_s1:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    pub_ip6=$(get_wan_global_ipv6)

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_xray_entry"
CASCADE_TRANSPORT_MODE="${cur_x_trans}"
XRAY_SERVER="${s2_ip}"
XRAY_PORT="${s1_port}"
XRAY_UUID="${s1_uuid}"
XRAY_PRIV="${s1_priv}"
XRAY_PUB="${s1_pub}"
XRAY_SHORT_ID="${s1_short_id}"
XRAY_SNI="${s1_sni}"
XRAY_REALITY_DEST="${s1_dest}"
XRAY_XHTTP_PATH="${s1_path}"
S2_XRAY_IP="${s2_ipv4:-$s2_ip}"
S2_XRAY_IPV6="${s2_ipv6}"
S2_XRAY_PORT="${s2_port}"
S2_XRAY_UUID="${s2_uuid}"
S2_XRAY_PUB="${s2_pub}"
S2_XRAY_SHORT_ID="${s2_short_id}"
S2_XRAY_SNI="${s2_sni}"
S2_XRAY_PATH="${s2_path}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
TCP_TUNE_PROFILE="balanced"
EOF
    chmod 600 /etc/default/bobarev-cascade

    apply_naive_tcp_tuning_profile "balanced"

    if command -v ufw &>/dev/null; then
        silent_run ufw allow "${s1_port}/tcp" comment 'VLESS XHTTP REALITY'
        silent_run ufw reload
    fi

    echo -e "${C_BLUE} Проверка выходного IP через каскадный мост VLESS-XHTTP (127.0.0.1:10808 -> Finalmask -> ${s2_ip}:${s2_port})...${C_RESET}"
    local test_ip="" probe_url="" direct_ip="$pub_ip"
    for probe_url in "https://1.1.1.1/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api.ipify.org" "https://ip.gs" "https://ifconfig.me/ip"; do
        if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        else
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [[ "$test_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then break; else test_ip=""; fi
    done
    if [ -z "$test_ip" ]; then
        echo -e "${C_RED} Каскадный мост VLESS-XHTTP (127.0.0.1:10808 -> ${s2_ip}:${s2_port}) не вернул внешний IPv4.${C_RESET}"
        echo -e "${C_YELLOW} Проверьте, что на Сервере 2 (${s2_ip}) также обновлен скрипт до версии v3.20.0 (VLESS-XHTTP) и перезапущен Сервер 2!${C_RESET}"
        echo "journalctl -u bobarev-xray.service -n 50 --no-pager"
        return 1
    fi
    echo -e "\n${C_GREEN} Каскад VLESS-XHTTP (SplitHTTP + Finalmask -> Сервер 2 Зарубеж) успешно запущен!${C_RESET}"
    echo -e "   Входной IP Сервера 1 (РФ):     ${C_BLUE}${direct_ip:-не определён} (порт ${s1_port}/tcp, Path: ${s1_path})${C_RESET}"
    echo -e "   Выходной IP каскада (Сервер 2): ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    print_vless_shadowrocket_links
}

probe_xray_cascade_exit_ip() {
    local test_ip="" probe_url=""
    for probe_url in "https://1.1.1.1/cdn-cgi/trace" "https://www.cloudflare.com/cdn-cgi/trace" "https://api.ipify.org" "https://ip.gs" "https://ifconfig.me/ip"; do
        if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
        else
            test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q -4 --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [[ "$test_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then break; else test_ip=""; fi
    done
    if [ -z "$test_ip" ]; then
        for probe_url in "https://[2606:4700:4700::1111]/cdn-cgi/trace" "https://api64.ipify.org"; do
            if [[ "$probe_url" == *"cdn-cgi/trace"* ]]; then
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d '[:space:]' || true)
            else
                test_ip=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy -u no_proxy -u NO_PROXY curl -q --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 6 --max-time 12 "$probe_url" 2>/dev/null | tr -d '[:space:]' || true)
            fi
            if [[ "$test_ip" =~ ^[0-9a-fA-F:.]+$ ]] && [[ "$test_ip" == *:* || "$test_ip" == *.* ]]; then break; else test_ip=""; fi
        done
    fi
    printf '%s' "$test_ip"
}

change_cascade_xray_exit_server_interactive() {
    echo -e "${C_CYAN} === ВЫБОР ВЫХОДНОГО СЕРВЕРА (VLESS-XHTTP + FINALMASK) С СОХРАНЕНИЕМ КЛЮЧЕЙ VLESS ===${C_RESET}"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    ensure_or_init_global_vless_inbound_interactive "Выбор выходного сервера VLESS-XHTTP" || return 1
    silent_run systemctl stop hysteria-client.service 2>/dev/null || true
    if command -v tailscale &>/dev/null; then
        silent_run tailscale set --exit-node= 2>/dev/null || true
    fi

    local s1_port="${XRAY_PORT:-443}"
    local s1_uuid="${XRAY_UUID:-}"
    local s1_priv="${XRAY_PRIV:-}"
    local s1_pub="${XRAY_PUB:-}"
    local s1_short_id="${XRAY_SHORT_ID:-}"
    local s1_sni="${XRAY_SNI:-www.microsoft.com}"
    local s1_dest="${XRAY_REALITY_DEST:-${s1_sni}:443}"
    local s1_path="${XRAY_XHTTP_PATH:-/xhttp-stream}" 

    echo -e "${C_BLUE} Текущий выходной Сервер 2: ${C_BOLD}${S2_XRAY_IP:-${XRAY_SERVER:-не задан}}:${S2_XRAY_PORT:-443}${C_RESET}"
    echo -e "${C_BLUE} Входные ключи Сервера 1 (порт ${s1_port}/tcp, SNI: ${s1_sni}, Path: ${s1_path}) и клиентские ссылки в Shadowrocket останутся неизменными!${C_RESET}\n"

    local b_token=""
    prompt_default "Вставьте новый Токен подключения с нового Зарубежного Сервера 2 (VLESS-XHTTP):" "" b_token
    if [ "$MODULE_CANCELED" = true ] || [ -z "$b_token" ]; then return 0; fi
    b_token=$(printf '%s' "$b_token" | tr -d '[:space:]')

    local decoded
    decoded=$(printf '%s' "$b_token" | base64 -d 2>/dev/null || true)
    local s2_ip="" s2_port="" s2_uuid="" s2_pub="" s2_short_id="" s2_sni="" s2_path="" s2_ip_alt="" s2_ipv4="" s2_ipv6=""
    IFS='|' read -r s2_ip s2_port s2_uuid s2_pub s2_short_id s2_sni s2_path s2_ip_alt <<< "$decoded"
    s2_ip=$(printf '%s' "${s2_ip:-}" | tr -d '[:space:][]')
    s2_port=$(printf '%s' "${s2_port:-}" | tr -dc '0-9')
    s2_uuid=$(printf '%s' "${s2_uuid:-}" | tr -d '[:space:]')
    s2_pub=$(printf '%s' "${s2_pub:-}" | tr -d '[:space:]')
    s2_short_id=$(printf '%s' "${s2_short_id:-}" | tr -dc '0-9a-fA-F')
    s2_sni=$(printf '%s' "${s2_sni:-}" | tr -d '[:space:]')
    s2_path=$(printf '%s' "${s2_path:-/xhttp-stream}" | tr -d '[:space:]')
    s2_ip_alt=$(printf '%s' "${s2_ip_alt:-}" | tr -d '[:space:][]')
    [[ -z "$s2_path" ]] && s2_path="/xhttp-stream"
    [[ "$s2_path" != /* ]] && s2_path="/${s2_path}"
    if [[ "$s2_ip" == *:* ]]; then
        s2_ipv6="$s2_ip"
        [[ "$s2_ip_alt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && s2_ipv4="$s2_ip_alt"
    else
        s2_ipv4="$s2_ip"
        [[ "$s2_ip_alt" == *:* ]] && s2_ipv6="$s2_ip_alt"
    fi

    if [ -z "$s2_ip" ] || [ -z "$s2_port" ] || [ -z "$s2_uuid" ] || [ -z "$s2_pub" ]; then
        echo -e "${C_RED} Ошибка: неверный формат токена VLESS-XHTTP! Скопируйте токен с нового Сервера 2 (Пункт 2 -> 3 -> 8).${C_RESET}"
        return 1
    fi

    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    [ -n "$s2_ipv4" ] && ip rule add to "${s2_ipv4}" lookup main priority 101 2>/dev/null || true
    [ -n "$s2_ipv6" ] && ip -6 rule add to "${s2_ipv6}" lookup main priority 101 2>/dev/null || true

    local cur_x_trans="${CASCADE_TRANSPORT_MODE:-dualstack}"
    [[ -n "$s2_ipv6" && -z "$s2_ipv4" ]] && cur_x_trans="ipv6_only"

    render_xray_cascade_s1_config "$s1_port" "$s1_uuid" "$s1_priv" "$s1_short_id" "$s1_sni" "${s2_ipv4:-$s2_ip}" "$s2_port" "$s2_uuid" "$s2_pub" "$s2_short_id" "$s2_sni" "$s1_path" "$s2_path" "$s1_dest" "$s2_ipv6" "$cur_x_trans"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi

    if ! /usr/local/bin/xray run -test -c /etc/xray/config.json >/dev/null 2>&1; then
        echo -e "${C_RED} Ошибка проверки синтаксиса /etc/xray/config.json:${C_RESET}"
        /usr/local/bin/xray run -test -c /etc/xray/config.json || true
        return 1
    fi

    safe_restart_systemd_service bobarev-xray.service
    sleep 2

    if ! systemctl is-active --quiet bobarev-xray.service; then
        echo -e "${C_RED} Служба bobarev-xray НЕ запустилась! Журнал:${C_RESET}"
        journalctl -u bobarev-xray.service -n 15 --no-pager || true
        return 1
    fi

    local wan_dev_s1 pub_ip pub_ip6
    wan_dev_s1=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev_s1:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 | tr -d '[:space:]' || true)
    pub_ip6=$(get_wan_global_ipv6)

    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_xray_entry"
CASCADE_TRANSPORT_MODE="${cur_x_trans}"
XRAY_SERVER="${s2_ip}"
XRAY_PORT="${s1_port}"
XRAY_UUID="${s1_uuid}"
XRAY_PRIV="${s1_priv}"
XRAY_PUB="${s1_pub}"
XRAY_SHORT_ID="${s1_short_id}"
XRAY_SNI="${s1_sni}"
XRAY_REALITY_DEST="${s1_dest}"
XRAY_XHTTP_PATH="${s1_path}"
S2_XRAY_IP="${s2_ipv4:-$s2_ip}"
S2_XRAY_IPV6="${s2_ipv6}"
S2_XRAY_PORT="${s2_port}"
S2_XRAY_UUID="${s2_uuid}"
S2_XRAY_PUB="${s2_pub}"
S2_XRAY_SHORT_ID="${s2_short_id}"
S2_XRAY_SNI="${s2_sni}"
S2_XRAY_PATH="${s2_path}"
SERVER_PUB_IP="${pub_ip}"
SERVER_PUB_IPV6="${pub_ip6}"
TCP_TUNE_PROFILE="balanced"
EOF
    chmod 600 /etc/default/bobarev-cascade

    echo -e "${C_BLUE} Проверка нового выходного IP через каскадный мост VLESS-XHTTP (127.0.0.1:10808 -> Finalmask -> ${s2_ip}:${s2_port})...${C_RESET}"
    local test_ip
    test_ip=$(probe_xray_cascade_exit_ip)
    [ -z "$test_ip" ] && test_ip="Проверьте доступность порта ${s2_port}/tcp на новом Сервере 2 (${s2_ip})"
    echo -e "\n${C_GREEN} ✔ Выходной сервер VLESS-XHTTP успешно переключен на ${C_BOLD}${s2_ip}:${s2_port}${C_RESET}${C_GREEN}!${C_RESET}"
    echo -e "   Новый выходной IP каскада: ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    echo -e "   Все клиентские ссылки VLESS-XHTTP в Shadowrocket остались прежними."
}

toggle_cascade_xray_transport_menu() {
    local CASCADE_ROLE="" CASCADE_TRANSPORT_MODE="dualstack" S2_XRAY_IP="" S2_XRAY_IPV6="" S2_XRAY_PORT="443"
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
    fi
    if [ "${CASCADE_ROLE:-}" != "ru_xray_entry" ]; then
        local role_human
        role_human=$(get_cascade_role_human "${CASCADE_ROLE:-}")
        echo -e "${C_YELLOW} Каскад 2 -> 3 (VLESS-XHTTP + Finalmask) сейчас не активен на этом сервере.${C_RESET}"
        echo -e "${C_BLUE} Текущий активный режим сервера: ${C_BOLD}${role_human}${C_RESET}"
        echo -e "${C_BLUE} Вы можете заранее выбрать режим транспорта ниже — он сохранится и автоматически применится при настройке Сервера 1 (Пункт 2), либо нажмите Отмена.${C_RESET}\n"
    fi

    local cur_mode="${CASCADE_TRANSPORT_MODE:-dualstack}"
    local s2_v4="${S2_XRAY_IP:-${XRAY_SERVER:-}}"
    local s2_v6="${S2_XRAY_IPV6:-}"
    if [[ "$s2_v4" == *:* ]]; then
        [ -z "$s2_v6" ] && s2_v6="$s2_v4"
        s2_v4=""
    fi

    local cur_desc="Dual-Stack (IPv4 + IPv6 одновременно — UseIPv4v6)"
    [ "$cur_mode" = "ipv4_only" ] && cur_desc="Только IPv4 (${s2_v4:-не задан}:${S2_XRAY_PORT:-443} — UseIPv4)"
    [ "$cur_mode" = "ipv6_only" ] && cur_desc="Только IPv6 ([${s2_v6:-не задан}]:${S2_XRAY_PORT:-443} — UseIPv6)"

    local t_choice=""
    if ! smart_menu "Транспорт VLESS-XHTTP между Сервером 1 и Сервером 2" "
Текущий режим: ${cur_desc}
Адреса Сервера 2: IPv4=${s2_v4:-не указан} | IPv6=${s2_v6:-не указан}

Выберите, как соединять Сервер 1 (РФ) и Сервер 2 (Зарубеж) (входные ключи VLESS и ссылки в Shadowrocket не меняются):" 20 "$WT_WIDTH" 3 "t_choice" \
        "1" " Dual-Stack: IPv4 + IPv6 одновременно (По умолчанию — UseIPv4v6)" \
        "2" " Только IPv4 между серверами (Строго IPv4, исключить медленный IPv6-транзит)" \
        "3" " Только IPv6 между серверами (Строго IPv6 — обход блокировок IPv4)"; then
        return 0
    fi

    local new_mode="dualstack"
    [ "$t_choice" = "2" ] && new_mode="ipv4_only"
    [ "$t_choice" = "3" ] && new_mode="ipv6_only"

    if [ "${CASCADE_ROLE:-}" != "ru_xray_entry" ]; then
        mkdir -p /etc/default
        touch /etc/default/bobarev-cascade
        sed -i '/^CASCADE_TRANSPORT_MODE=/d' /etc/default/bobarev-cascade 2>/dev/null || true
        printf 'CASCADE_TRANSPORT_MODE="%s"\n' "$new_mode" >> /etc/default/bobarev-cascade
        chmod 600 /etc/default/bobarev-cascade
        echo -e "\n${C_GREEN} ✔ Предварительный выбор транспорта (${C_BOLD}${new_mode}${C_RESET}${C_GREEN}) сохранен и будет использован при запуске каскада VLESS-XHTTP (Пункт 2).${C_RESET}"
        return 0
    fi

    if [ "$new_mode" = "ipv4_only" ] && [ -z "$s2_v4" ]; then
        prompt_default "Введите IPv4-адрес Зарубежного Сервера 2:" "" s2_v4
        if [ "$MODULE_CANCELED" = true ] || [ -z "$s2_v4" ]; then return 0; fi
        s2_v4=$(printf '%s' "$s2_v4" | tr -d '[:space:]')
    elif [ "$new_mode" = "ipv6_only" ] && [ -z "$s2_v6" ]; then
        prompt_default "Введите IPv6-адрес Зарубежного Сервера 2 (без скобок):" "" s2_v6
        if [ "$MODULE_CANCELED" = true ] || [ -z "$s2_v6" ]; then return 0; fi
        s2_v6=$(printf '%s' "$s2_v6" | tr -d '[:space:][]')
    elif [ "$new_mode" = "dualstack" ] && [ -z "$s2_v6" ]; then
        if prompt_yn "Желаете указать IPv6-адрес Сервера 2 для резервирования Dual-Stack (или нажмите Нет, если используется один адрес)?" "false"; then
            prompt_default "Введите IPv6-адрес Зарубежного Сервера 2:" "" s2_v6
            s2_v6=$(printf '%s' "${s2_v6:-}" | tr -d '[:space:][]')
        fi
    fi

    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    [ -n "$s2_v4" ] && ip rule add to "$s2_v4" lookup main priority 101 2>/dev/null || true
    [ -n "$s2_v6" ] && ip -6 rule add to "$s2_v6" lookup main priority 101 2>/dev/null || true

    local primary_ip="${s2_v4:-$s2_v6}"
    [ "$new_mode" = "ipv6_only" ] && primary_ip="$s2_v6"

    render_xray_cascade_s1_config "${XRAY_PORT:-443}" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "${XRAY_SNI:-www.microsoft.com}" "$primary_ip" "${S2_XRAY_PORT:-443}" "$S2_XRAY_UUID" "$S2_XRAY_PUB" "$S2_XRAY_SHORT_ID" "${S2_XRAY_SNI:-www.microsoft.com}" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "${S2_XRAY_PATH:-/xhttp-stream}" "${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}" "$s2_v6" "$new_mode"
    if [ -s /etc/xray/vless_users.list ]; then
        rebuild_xray_inbound_clients
    fi

    safe_restart_systemd_service bobarev-xray.service
    sleep 2

    sed -i '/^CASCADE_TRANSPORT_MODE=/d;/^XRAY_SERVER=/d;/^S2_XRAY_IP=/d;/^S2_XRAY_IPV6=/d' /etc/default/bobarev-cascade 2>/dev/null || true
    {
        printf 'CASCADE_TRANSPORT_MODE="%s"\n' "$new_mode"
        printf 'XRAY_SERVER="%s"\n' "$primary_ip"
        printf 'S2_XRAY_IP="%s"\n' "${s2_v4:-$primary_ip}"
        printf 'S2_XRAY_IPV6="%s"\n' "$s2_v6"
    } >> /etc/default/bobarev-cascade
    chmod 600 /etc/default/bobarev-cascade

    local test_ip
    test_ip=$(probe_xray_cascade_exit_ip)
    echo -e "\n${C_GREEN} ✔ Режим межсерверного транспорта VLESS-XHTTP переключен на: ${C_BOLD}${new_mode}${C_RESET} (активный адрес: ${C_BOLD}${primary_ip}:${S2_XRAY_PORT:-443}${C_RESET})"
    [ -n "$test_ip" ] && echo -e "   Выходной IP каскада: ${C_BOLD}${C_GREEN}${test_ip}${C_RESET}"
    echo -e "   Все клиентские ссылки VLESS-XHTTP в Shadowrocket остались прежними."
}

manage_cascade_xray_menu() {
    while true; do
        MODULE_CANCELED=false
        local c_state="Не активен"
        if systemctl is-active --quiet bobarev-xray.service 2>/dev/null; then
            if [ -f /etc/default/bobarev-cascade ]; then
                # shellcheck disable=SC1091
                source /etc/default/bobarev-cascade
                if [ "${CASCADE_ROLE:-}" = "foreign_xray_exit" ]; then
                    if is_warp_active; then
                        c_state="Активен Сервер 2 (Зарубеж: VLESS-XHTTP -> Cloudflare MASQUE)"
                    else
                        c_state="Активен Сервер 2 (Зарубеж: VLESS-XHTTP -> Чистый IP сервера)"
                    fi
                elif [ "${CASCADE_ROLE:-}" = "ru_xray_entry" ]; then
                    c_state="Активен Сервер 1 (РФ: VLESS-XHTTP -> Finalmask -> Сервер 2 ${XRAY_SERVER:-} [${CASCADE_TRANSPORT_MODE:-dualstack}])"
                fi
            fi
        fi

        local c_choice
        if ! smart_menu " Каскад: VLESS-XHTTP (SplitHTTP + Finalmask + MASQUE)" "\nСтатус моста: $c_state\nВыберите действие:" 22 "$WT_WIDTH" 10 "c_choice" \
        "1" " Сервер 2 (Зарубеж): VLESS-XHTTP (SplitHTTP) -> Выход" \
        "2" " Сервер 1 (РФ): VLESS-XHTTP -> Finalmask -> Сервер 2" \
        "3" " Выбрать выходной сервер (Токен Сервера 2)" \
        "4" " Транспорт между серверами: IPv4+IPv6 / Только IPv4 / Только IPv6" \
        "5" " Управление ключами VLESS-XHTTP, Path и смена SNI" \
        "6" " Показать ссылки VLESS-XHTTP для Shadowrocket" \
        "7" " Переключить выход Сервера 2: Чистый IP <-> Cloudflare MASQUE" \
        "8" " Показать токен подключения для Сервера 1" \
        "9" " Остановить службы Xray" \
        "0" " Вернуться в главное меню" || [ "$c_choice" = "0" ]; then
            break
        fi

        clear
        case "$c_choice" in
            1) setup_cascade_xray_server2_foreign || true; pause_enter ;;
            2) setup_cascade_xray_server1_ru || true; pause_enter ;;
            3) change_cascade_xray_exit_server_interactive || true; pause_enter ;;
            4) toggle_cascade_xray_transport_menu || true; pause_enter ;;
            5) manage_vless_users_menu || true ;;
            6) print_vless_shadowrocket_links || true; pause_enter ;;
            7) toggle_foreign_warp_menu || true; pause_enter ;;
            8)
                if [ -f /etc/default/bobarev-cascade ]; then
                    # shellcheck disable=SC1091
                    source /etc/default/bobarev-cascade
                    if [ -n "${XRAY_TOKEN:-}" ]; then
                        echo -e "${C_CYAN} Токены VLESS-XHTTP для подключения Сервера 1 (РФ):${C_RESET}\n"
                        echo -e "   ${C_BOLD}Основной токен (Dual-Stack IPv4 + IPv6):${C_RESET}"
                        echo -e "    ${C_BOLD}${C_GREEN}${XRAY_TOKEN}${C_RESET}\n"
                        if [ -n "${XRAY_TOKEN_V6:-}" ]; then
                            echo -e "   ${C_BOLD}Резервный токен (Приоритет IPv6):${C_RESET}"
                            echo -e "    ${C_BOLD}${C_CYAN}${XRAY_TOKEN_V6}${C_RESET}\n"
                        fi
                    else
                        echo -e "${C_YELLOW} Токен VLESS-XHTTP еще не создан на этом сервере.${C_RESET}"
                    fi
                fi
                pause_enter
                ;;
            9)
                if prompt_yn "Остановить и отключить службы Xray на этом сервере?" "false"; then
                    silent_run systemctl stop bobarev-xray.service
                    silent_run systemctl disable bobarev-xray.service
                    rm -f /etc/xray/config.json
                    if [ -f /etc/default/bobarev-cascade ]; then
                        sed -i 's/CASCADE_ROLE="ru_xray_entry"/CASCADE_ROLE="none"/' /etc/default/bobarev-cascade 2>/dev/null || true
                    fi
                    echo -e "${C_GREEN} Службы Xray остановлены и отключены.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

# ЛИЧНЫЙ РЕТРАНСЛЯТОР DERP
# ------------------------------------------------------------------------------
print_derp_json_snippet() {
    local d_domain="${1:-derp.yourdomain.com}"
    local d_ip="${2:-ВАШ_IP_СЕРВЕРА}"
    local is_real="${3:-false}"

    echo -e "\n${C_CYAN} === БЛОК derpMap ДЛЯ КОНСОЛИ TAILSCALE ===${C_RESET}"
    echo -e "Откройте: ${C_BLUE}https://login.tailscale.com/admin/acls/file${C_RESET} (Access controls -> JSON editor)"
    echo -e "и добавьте этот блок перед последней закрывающей скобкой ${C_BOLD}}${C_RESET}:\n"
    cat << DERP_JSON_EOF
  "derpMap": {
    "OmitDefaultRegions": false,
    "Regions": {
      "900": {
        "RegionID":   900,
        "RegionCode": "custom",
        "RegionName": "My Custom DERP via Cloudflare",
        "Nodes": [
          {
            "Name":     "900a-derp",
            "RegionID": 900,
            "HostName": "$d_domain",
            "DERPPort": 443,
            "STUNPort": -1
          },
          {
            "Name":     "900b-stun",
            "RegionID": 900,
            "HostName": "$d_ip",
            "STUNPort": 3478,
            "STUNOnly": true
          },
          {
            "Name":     "900c-stun-google",
            "RegionID": 900,
            "HostName": "stun.l.google.com",
            "STUNPort": 19302,
            "STUNOnly": true
          }
        ]
      }
    }
  }
DERP_JSON_EOF
    if [ "$is_real" = "true" ]; then
        echo -e "\n${C_GREEN} В код подставлены ваш реальный домен ($d_domain) и IP-адрес ($d_ip) — можно сразу копировать!${C_RESET}"
    else
        echo -e "\n${C_YELLOW} Показан обезличенный шаблон. Не забудьте заменить 'derp.yourdomain.com' и 'ВАШ_IP_СЕРВЕРА' на ваши реальные данные!${C_RESET}"
    fi
    echo -e "\n${C_BLUE} Команды проверки на клиентах после сохранения ACL:${C_RESET}"
    echo -e "   ${C_GREEN}tailscale netcheck${C_RESET}"
    echo -e "   ${C_GREEN}tailscale debug derp 900${C_RESET}"
}

show_derp_json_interactive() {
    local saved_domain="derp.yourdomain.com"
    local is_installed=false
    if [ -f /etc/default/bobarev-derp ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-derp
        saved_domain="${DERP_DOMAIN:-derp.yourdomain.com}"
        is_installed=true
    elif [ -f /etc/systemd/system/derper.service ]; then
        is_installed=true
    fi

    if [ "$is_installed" = true ] && [ "$saved_domain" != "derp.yourdomain.com" ]; then
        if prompt_yn "Узел DERP уже настроен на этом сервере.\nПодставить ваш реальный домен и IP-адрес сервера в JSON-код?\n\n Да: готовый код с вашими данными для копирования.\n Нет: обезличенный шаблон (безопасно для скриншотов и видео)." "false"; then
            local real_ip=""
            real_ip=$(curl -4 -s --max-time 4 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '/^ip=/{print $2}' || ip -4 -o addr show dev "${DEFAULT_WAN_IF:-eth0}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || echo "ВАШ_IP_СЕРВЕРА")
            [ -z "$real_ip" ] && real_ip="ВАШ_IP_СЕРВЕРА"
            print_derp_json_snippet "$saved_domain" "$real_ip" "true"
            return 0
        fi
    fi
    print_derp_json_snippet "derp.yourdomain.com" "ВАШ_IP_СЕРВЕРА" "false"
}

manage_custom_derp() {
    while true; do
        MODULE_CANCELED=false
        local saved_domain="derp.yourdomain.com"
        if [ -f /etc/default/bobarev-derp ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-derp
            saved_domain="${DERP_DOMAIN:-derp.yourdomain.com}"
        fi

        local derp_state="Не установлен"
        if is_derp_active; then
            derp_state="Активен"
        elif [ -f /etc/systemd/system/derper.service ]; then
            derp_state="Остановлен"
        fi

        local d_choice
        if ! smart_menu "Личный ретранслятор (DERP)" "\nСтатус: $derp_state\nВыберите действие:" 16 $WT_WIDTH 5 "d_choice" \
        "1" " Установить / Обновить DERP (Cloudflare + STUN)" \
        "2" " Показать JSON-код (derpMap) для консоли" \
        "3" " Редактировать сертификаты Cloudflare" \
        "4" " Остановить и удалить службу DERP" \
        "0" " Вернуться назад" || [ "$d_choice" = "0" ]; then
            break
        fi

        clear
        case "$d_choice" in
            1)
                echo -e "${C_CYAN} === УСТАНОВКА ЛИЧНОГО РЕТРАНСЛЯТОРА DERP (CLOUDFLARE + STUN) ===${C_RESET}"
                if ! scan_and_warn_occupied_ports_interactive "Личный ретранслятор (DERP) — Пункт 1" "derper" "443/tcp" "3478/udp"; then
                    pause_enter
                    continue
                fi
                ensure_tailscale_installed || true

                local d_dom=""
                prompt_default "Введите ваш поддомен для DERP (например, derp.yourdomain.com):" "$saved_domain" d_dom
                if [ "$MODULE_CANCELED" = true ] || [ -z "$d_dom" ]; then continue; fi

                echo -e "${C_BLUE} Установка компилятора Go и сборка актуального бинарника derper...${C_RESET}"
                export DEBIAN_FRONTEND=noninteractive
                apt-get update -qq
                apt-get install -yq golang git nano

                local derp_tmp_dir="/root/.derp-build-tmp"
                mkdir -p "$derp_tmp_dir"
                export GOTOOLCHAIN=auto
                export GOPATH="/root/go"
                export GOTMPDIR="$derp_tmp_dir"
                export TMPDIR="$derp_tmp_dir"
                if ! curl -4 -fsSL --connect-timeout 3 --max-time 5 "https://sum.golang.org" >/dev/null 2>&1 || \
                   ! curl -4 -fsSL --connect-timeout 3 --max-time 5 "https://proxy.golang.org" >/dev/null 2>&1; then
                    echo -e "${C_YELLOW} Узлы sum.golang.org / proxy.golang.org недоступны. Включаю обход GOPROXY + GOSUMDB=off...${C_RESET}"
                    export GOPROXY="https://goproxy.io,https://goproxy.cn,direct"
                    export GOSUMDB="off"
                fi

                GOBIN=/usr/local/bin go install tailscale.com/cmd/derper@latest || \
                GOPROXY="https://goproxy.io,https://goproxy.cn,direct" GOSUMDB="off" GOBIN=/usr/local/bin go install tailscale.com/cmd/derper@latest || {
                    GOPROXY="https://goproxy.io,https://goproxy.cn,direct" GOSUMDB="off" go install tailscale.com/cmd/derper@latest
                    if [ -f "/root/go/bin/derper" ]; then
                        cp /root/go/bin/derper /usr/local/bin/derper
                    elif [ -f "$HOME/go/bin/derper" ]; then
                        cp "$HOME/go/bin/derper" /usr/local/bin/derper
                    fi
                }
                rm -rf "$derp_tmp_dir"
                unset GOTMPDIR TMPDIR

                if [ ! -x /usr/local/bin/derper ]; then
                    echo -e "${C_RED} Ошибка: не удалось собрать бинарник /usr/local/bin/derper.${C_RESET}"
                    pause_enter
                    continue
                fi
                echo -e "${C_GREEN} Бинарник /usr/local/bin/derper успешно скомпилирован.${C_RESET}"

                mkdir -p /etc/derp/certs
                local crt_file="/etc/derp/certs/${d_dom}.crt"
                local key_file="/etc/derp/certs/${d_dom}.key"

                local edit_certs=true
                if [ -s "$crt_file" ] && [ -s "$key_file" ]; then
                    if ! prompt_yn "Сертификаты для $d_dom уже существуют. Желаете ввести их заново?" "false"; then
                        edit_certs=false
                    fi
                fi

                if [ "$edit_certs" = true ]; then
                    whiptail --title "Сертификаты Cloudflare Origin CA" --msgbox \
"Сейчас по очереди откроются два окна редактора nano:\n\n1. В первое окно вставьте Origin Certificate (.crt) от Cloudflare.\n2. Во второе окно вставьте Private Key (.key).\n\nДля сохранения в nano нажмите: Ctrl+O -> Enter -> Ctrl+X." 14 $WT_WIDTH
                    nano "$crt_file"
                    nano "$key_file"
                fi

                chmod 600 "$key_file" 2>/dev/null || true

                cat << EOF > /etc/default/bobarev-derp
DERP_DOMAIN="$d_dom"
DERP_HTTPS_PORT="443"
DERP_STUN_PORT="3478"
EOF

                echo -e "${C_BLUE} Создание и запуск защищенной системной службы derper.service...${C_RESET}"
                cat << EOF > /etc/systemd/system/derper.service
[Unit]
Description=Tailscale DERP Relay Server ($d_dom)
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/derper --hostname=$d_dom --certmode=manual --certdir=/etc/derp/certs --a=:443 --http-port=-1 --stun-port=3478 --verify-clients
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

                silent_run systemctl daemon-reload
                silent_run systemctl enable --now derper.service
                systemctl restart derper.service || true

                if command -v ufw &>/dev/null; then
                    silent_run ufw allow 443/tcp comment 'DERP HTTPS Relay'
                    silent_run ufw allow 3478/udp comment 'DERP Local STUN'
                    echo -e "${C_GREEN} Порты 443/tcp (DERP HTTPS) и 3478/udp (STUN) открыты в UFW.${C_RESET}"
                fi

                if is_derp_active; then
                    echo -e "${C_GREEN} Служба личного ретранслятора DERP успешно запущена и защищена флагом --verify-clients!${C_RESET}"
                else
                    echo -e "${C_YELLOW} Служба derper не запустилась. Проверьте правильность сертификатов и не занят ли порт 443:${C_RESET}"
                    journalctl -u derper.service -n 10 --no-pager || true
                fi

                show_derp_json_interactive
                pause_enter
                ;;
            2)
                show_derp_json_interactive
                pause_enter
                ;;
            3)
                mkdir -p /etc/derp/certs
                nano "/etc/derp/certs/${saved_domain}.crt"
                nano "/etc/derp/certs/${saved_domain}.key"
                chmod 600 "/etc/derp/certs/${saved_domain}.key" 2>/dev/null || true
                silent_run systemctl restart derper.service
                echo -e "${C_GREEN} Сертификаты обновлены, служба derper перезапущена.${C_RESET}"
                pause_enter
                ;;
            4)
                if prompt_yn "Остановить и полностью удалить службу личного ретранслятора DERP и закрыть порты 443/tcp и 3478/udp в UFW?" "false"; then
                    silent_run systemctl stop derper.service
                    silent_run systemctl disable derper.service
                    rm -f /etc/systemd/system/derper.service /etc/default/bobarev-derp
                    silent_run systemctl daemon-reload
                    if command -v ufw &>/dev/null; then
                        silent_run ufw delete allow 443/tcp
                        silent_run ufw delete allow 3478/udp
                    fi
                    echo -e "${C_GREEN} Служба DERP удалена, порты 443/tcp и 3478/udp закрыты в UFW.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

# ==============================================================================
# СВОЙ СЕРВЕР УПРАВЛЕНИЯ HEADSCALE (+ LET'S ENCRYPT / ВСТРОЕННЫЙ DERP)
# ==============================================================================
is_headscale_active() {
    systemctl is-active --quiet headscale.service 2>/dev/null && return 0
    return 1
}

get_headscale_user_id() {
    local uname="${1:-default}"
    if ! command -v headscale >/dev/null 2>&1; then
        echo ""
        return 1
    fi
    local uid=""
    if command -v python3 >/dev/null 2>&1; then
        uid=$(headscale users list -o json 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    for u in (data or []):
        if u.get('name') == sys.argv[1]:
            print(u.get('id', ''))
            break
except Exception:
    pass
" "$uname" 2>/dev/null || true)
    fi
    if [ -z "$uid" ]; then
        uid=$(headscale users list 2>/dev/null | awk -v u="$uname" '$0 ~ ("[[:space:]]" u "([[:space:]]|$)") {print $1; exit}' || true)
    fi
    echo "$uid"
}

render_headscale_config() {
    local hs_domain="$1"
    local hs_mode="$2"          # direct | nginx
    local hs_emb_derp="$3"      # true | false
    local hs_only_own_derp="$4" # true | false
    local hs_pub_ip="$5"

    mkdir -p /etc/headscale /var/lib/headscale /var/run/headscale

    local listen_addr="0.0.0.0:443"
    local trusted_block="trusted_proxies: []"
    local tls_block=""
    if [ "$hs_mode" = "nginx" ]; then
        listen_addr="127.0.0.1:8080"
        trusted_block=$'trusted_proxies:\n  - 127.0.0.1/32\n  - ::1/128'
        tls_block=$'tls:\n  cert_path: ""\n  key_path: ""'
    else
        tls_block=$(cat << TLS_EOF
tls:
  cert_path: ""
  key_path: ""
  acme:
    hostname: "${hs_domain}"
    challenge_type: HTTP-01
    http_listen: ":80"
    cache_dir: /var/lib/headscale/cache
TLS_EOF
)
    fi

    local derp_urls_block=""
    if [ "$hs_only_own_derp" = "true" ]; then
        derp_urls_block="  urls: []"
    else
        derp_urls_block=$'  urls:\n    - https://controlplane.tailscale.com/derpmap/default'
    fi

    local derp_server_block=""
    if [ "$hs_emb_derp" = "true" ]; then
        derp_server_block=$(cat << DERP_SRV_EOF
  server:
    enabled: true
    region_id: 900
    region_code: "myderp"
    region_name: "Personal DERP"
    stun_listen_addr: "0.0.0.0:3478"
    private_key_path: /var/lib/headscale/derp_server_private.key
    ipv4: "${hs_pub_ip}"
    verify_clients: true
    automatically_add_embedded_derp_region: true
DERP_SRV_EOF
)
    else
        derp_server_block=$'  server:\n    enabled: false'
    fi

    cat << HS_CFG_EOF > /etc/headscale/config.yaml
server_url: https://${hs_domain}
listen_addr: ${listen_addr}
metrics_listen_addr: ""
grpc_listen_addr: 127.0.0.1:50443
grpc_allow_insecure: false
unix_socket: /var/run/headscale/headscale.sock
unix_socket_permission: "0770"
${trusted_block}

noise:
  private_key_path: /var/lib/headscale/noise_private.key

prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: sequential

database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
    write_ahead_log: true

${tls_block}

derp:
${derp_server_block}
${derp_urls_block}
  paths: []
  auto_update_enabled: true
  update_frequency: 24h

disable_check_updates: false
ephemeral_node_inactivity_timeout: 30m

dns:
  magic_dns: true
  base_domain: tailnet.internal
  nameservers:
    global:
      - 1.1.1.1
      - 9.9.9.9

log:
  level: info
  format: text
HS_CFG_EOF

    if id -u headscale >/dev/null 2>&1; then
        chown -R headscale:headscale /etc/headscale /var/lib/headscale /var/run/headscale 2>/dev/null || true
    fi
}

render_headscale_nginx_vhost() {
    local hs_domain="$1"
    local cert_dir="/etc/letsencrypt/live/${hs_domain}"

    mkdir -p /var/www/headscale-acme/.well-known/acme-challenge

    if [ ! -s "${cert_dir}/fullchain.pem" ] || [ ! -s "${cert_dir}/privkey.pem" ]; then
        cat << HS_NGX_HTTP > /etc/nginx/sites-available/bobarev-headscale.conf
server {
    listen 80;
    listen [::]:80;
    server_name ${hs_domain};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/headscale-acme;
        default_type "text/plain";
        allow all;
    }

    location / {
        return 404;
    }
}
HS_NGX_HTTP
        ln -sf /etc/nginx/sites-available/bobarev-headscale.conf /etc/nginx/sites-enabled/bobarev-headscale.conf
        nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true

        if ! command -v certbot >/dev/null 2>&1; then
            echo -e "${C_BLUE} Установка certbot...${C_RESET}"
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot >/dev/null 2>&1 || true
        fi

        echo -e "${C_BLUE} Выпуск бесплатного сертификата Let's Encrypt для ${hs_domain}...${C_RESET}"
        certbot certonly --webroot -w /var/www/headscale-acme -d "${hs_domain}" \
            --non-interactive --agree-tos --register-unsafely-without-email || {
            echo -e "${C_YELLOW} Webroot-проверка не прошла. Пробую standalone на порту 80...${C_RESET}"
            systemctl stop nginx 2>/dev/null || true
            certbot certonly --standalone -d "${hs_domain}" \
                --non-interactive --agree-tos --register-unsafely-without-email || {
                systemctl start nginx 2>/dev/null || true
                return 1
            }
            systemctl start nginx 2>/dev/null || true
        }
    fi

    cat << HS_NGX_HTTPS > /etc/nginx/sites-available/bobarev-headscale.conf
map \$http_upgrade \$hs_connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    listen [::]:80;
    server_name ${hs_domain};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/headscale-acme;
        default_type "text/plain";
        allow all;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${hs_domain};

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$hs_connection_upgrade;
        proxy_set_header Host \$server_name;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
HS_NGX_HTTPS

    ln -sf /etc/nginx/sites-available/bobarev-headscale.conf /etc/nginx/sites-enabled/bobarev-headscale.conf
    if nginx -t; then
        systemctl reload nginx
        return 0
    fi
    return 1
}

manage_headscale() {
    while true; do
        MODULE_CANCELED=false
        local saved_domain="hs.yourdomain.com"
        local saved_mode="direct"
        local saved_derp="true"
        if [ -f /etc/default/bobarev-headscale ]; then
            source /etc/default/bobarev-headscale
            saved_domain="${HS_DOMAIN:-hs.yourdomain.com}"
            saved_mode="${HS_MODE:-direct}"
            saved_derp="${HS_EMBEDDED_DERP:-true}"
        fi

        local hs_state="Не установлен"
        if is_headscale_active; then
            hs_state="Активен (${saved_domain}, режим: ${saved_mode}, DERP: ${saved_derp})"
        elif command -v headscale >/dev/null 2>&1; then
            hs_state="Установлен, но остановлен"
        fi

        local hs_choice
        if ! smart_menu "Свой сервер управления (Headscale + DERP)" "\nСтатус: $hs_state\nВыберите действие:" 18 $WT_WIDTH 7 "hs_choice" \
        "1" " Установить / Настроить Headscale (+ Let's Encrypt / DERP)" \
        "2" " Создать пользователя и Pre-Auth ключ для подключения VPS" \
        "3" " Зарегистрировать Mac / iPhone по команде (nodes register)" \
        "4" " Список пользователей и узлов (nodes list)" \
        "5" " Одобрить Exit Node / маршруты подсетей (approve-routes)" \
        "6" " Остановить и удалить Headscale (и закрыть порты UFW)" \
        "0" " ⬅ Назад"; then
            break
        fi

        if [ "$hs_choice" = "0" ]; then break; fi
        clear

        case "$hs_choice" in
            1)
                echo -e "${C_CYAN} === УСТАНОВКА HEADSCALE (+ LET'S ENCRYPT / ВСТРОЕННЫЙ DERP) ===${C_RESET}"
                echo -e "${C_YELLOW} ВАЖНО: в Cloudflare для поддомена Headscale должно быть СЕРОЕ облачко (DNS only)!${C_RESET}\n"

                if is_derp_active; then
                    echo -e "${C_YELLOW} Обнаружен запущенный отдельный derper.service (занимает 443/tcp и 3478/udp).${C_RESET}"
                    if prompt_yn "Остановить и отключить derper.service, чтобы не конфликтовать с Headscale?" "true"; then
                        silent_run systemctl stop derper.service
                        silent_run systemctl disable derper.service
                        echo -e "${C_GREEN} ✔ Отдельный derper.service остановлен.${C_RESET}"
                    else
                        pause_enter
                        continue
                    fi
                fi

                local hs_dom=""
                prompt_default "Введите ваш поддомен для Headscale (например, hs.yourdomain.com):" "$saved_domain" hs_dom
                if [ "$MODULE_CANCELED" = true ] || [ -z "$hs_dom" ]; then continue; fi

                local hs_mode_choice=""
                local hs_mode="direct"
                if systemctl is-active --quiet nginx 2>/dev/null; then
                    echo -e "${C_BLUE} Обнаружен активный Nginx. Рекомендуется режим проксирования за Nginx (443/tcp).${C_RESET}"
                fi
                if smart_menu "Режим публикации Headscale (HTTPS 443)" "Как принимать HTTPS-подключения клиентов?" 14 $WT_WIDTH 2 "hs_mode_choice" \
                "1" " Автономный Headscale на 80/443 (встроенный Let's Encrypt)" \
                "2" " За Nginx на 443/tcp (certbot Let's Encrypt + WebSocket POST)"; then
                    [ "$hs_mode_choice" = "2" ] && hs_mode="nginx"
                else
                    continue
                fi

                if [ "$hs_mode" = "direct" ]; then
                    if ! scan_and_warn_occupied_ports_interactive "Headscale (Прямой HTTPS)" "headscale" "80/tcp" "443/tcp"; then
                        pause_enter
                        continue
                    fi
                fi

                local hs_emb_derp="false"
                local hs_only_own_derp="false"
                if prompt_yn "Включить встроенный в Headscale сервер DERP + STUN (порт 3478/udp)?" "true"; then
                    if scan_and_warn_occupied_ports_interactive "Встроенный DERP STUN" "headscale" "3478/udp"; then
                        hs_emb_derp="true"
                        if prompt_yn "Отключить публичные DERP-серверы Tailscale (urls: [] — 100% автономность)?" "false"; then
                            hs_only_own_derp="true"
                        fi
                    fi
                fi

                local arch_deb="amd64"
                case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
                    arm64|aarch64) arch_deb="arm64" ;;
                esac

                echo -e "${C_BLUE} Скачивание и установка последнего релиза Headscale (${arch_deb})...${C_RESET}"
                local hs_url=""
                hs_url=$(curl -fsSL https://api.github.com/repos/juanfont/headscale/releases/latest 2>/dev/null \
                    | grep -oE "https://[^\"]+linux_${arch_deb}\.deb" | head -n 1 || true)
                if [ -z "$hs_url" ]; then
                    echo -e "${C_RED} Ошибка: не удалось получить ссылку на релиз Headscale с GitHub.${C_RESET}"
                    pause_enter
                    continue
                fi

                if ! curl -fsSL "$hs_url" -o /tmp/headscale.deb; then
                    echo -e "${C_RED} Ошибка скачивания /tmp/headscale.deb.${C_RESET}"
                    pause_enter
                    continue
                fi
                DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/headscale.deb >/dev/null 2>&1 || {
                    DEBIAN_FRONTEND=noninteractive apt-get install -f -yq >/dev/null 2>&1 || true
                }
                rm -f /tmp/headscale.deb

                if ! command -v headscale >/dev/null 2>&1; then
                    echo -e "${C_RED} Ошибка: бинарник headscale не найден после установки.${C_RESET}"
                    pause_enter
                    continue
                fi

                local hs_pub_ip=""
                hs_pub_ip=$(curl -4 -fsSL --connect-timeout 4 https://api.ipify.org 2>/dev/null || true)

                if command -v ufw >/dev/null 2>&1; then
                    silent_run ufw allow 80/tcp comment 'Headscale ACME HTTP'
                    silent_run ufw allow 443/tcp comment 'Headscale HTTPS'
                    [ "$hs_emb_derp" = "true" ] && silent_run ufw allow 3478/udp comment 'Headscale Embedded DERP STUN'
                fi

                if [ "$hs_mode" = "nginx" ]; then
                    if ! command -v nginx >/dev/null 2>&1; then
                        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
                        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null 2>&1 || true
                    fi
                    if ! render_headscale_nginx_vhost "$hs_dom"; then
                        echo -e "${C_RED} Ошибка настройки Nginx / сертификата Let's Encrypt для ${hs_dom}.${C_RESET}"
                        pause_enter
                        continue
                    fi
                fi

                render_headscale_config "$hs_dom" "$hs_mode" "$hs_emb_derp" "$hs_only_own_derp" "$hs_pub_ip"

                cat << EOF > /etc/default/bobarev-headscale
HS_DOMAIN="${hs_dom}"
HS_MODE="${hs_mode}"
HS_EMBEDDED_DERP="${hs_emb_derp}"
EOF

                silent_run systemctl daemon-reload
                silent_run systemctl enable --now headscale.service
                systemctl restart headscale.service || true
                sleep 2

                if is_headscale_active; then
                    headscale users create default >/dev/null 2>&1 || true
                    echo -e "\n${C_GREEN} ✔ Headscale успешно запущен (${hs_dom})!${C_RESET}"
                    echo -e "${C_CYAN} Подключение клиентов:${C_RESET}"
                    echo -e "  • Mac / iPhone (Alternate Server): ${C_WHITE}https://${hs_dom}${C_RESET}"
                    echo -e "  • Linux: ${C_GREEN}tailscale up --login-server=https://${hs_dom}${C_RESET}"
                    echo -e "  • Профиль пользователя ${C_BOLD}default${C_RESET} создан (подтверждайте узлы в пункте 3 или через Pre-Auth ключ в пункте 2)."
                else
                    echo -e "${C_RED} Служба headscale не запустилась. Последние строки журнала:${C_RESET}"
                    journalctl -u headscale.service -n 20 --no-pager || true
                fi
                pause_enter
                ;;
            2)
                if ! is_headscale_active; then
                    echo -e "${C_YELLOW} Headscale сейчас не запущен.${C_RESET}"
                    pause_enter
                    continue
                fi
                local u_name=""
                prompt_default "Имя пользователя Headscale:" "default" u_name
                [ "$MODULE_CANCELED" = true ] || [ -z "$u_name" ] && continue
                headscale users create "$u_name" >/dev/null 2>&1 || true
                local u_id=""
                u_id=$(get_headscale_user_id "$u_name")
                if [ -z "$u_id" ]; then
                    echo -e "${C_RED} Не удалось определить ID пользователя '${u_name}'.${C_RESET}"
                    headscale users list || true
                    pause_enter
                    continue
                fi
                local pkey=""
                pkey=$(headscale preauthkeys create --user "$u_id" --reusable --expiration 24h 2>/dev/null | tail -n 1 || true)
                if [ -n "$pkey" ]; then
                    echo -e "\n${C_GREEN} ✔ Одноразовый/многоразовый ключ на 24ч создан:${C_RESET}"
                    echo -e "   ${C_WHITE}${pkey}${C_RESET}"
                    if [ "$saved_domain" != "hs.yourdomain.com" ]; then
                        echo -e "\n${C_CYAN} Команда для быстрого подключения другого VPS:${C_RESET}"
                        echo -e "   ${C_GREEN}tailscale up --login-server=https://${saved_domain} --authkey=${pkey}${C_RESET}"
                    fi
                else
                    echo -e "${C_RED} Ошибка создания ключа preauthkey.${C_RESET}"
                fi
                pause_enter
                ;;
            3)
                if ! is_headscale_active; then
                    echo -e "${C_YELLOW} Headscale сейчас не запущен.${C_RESET}"
                    pause_enter
                    continue
                fi
                local u_name=""
                prompt_default "Пользователь для привязки:" "default" u_name
                [ "$MODULE_CANCELED" = true ] || [ -z "$u_name" ] && continue
                headscale users create "$u_name" >/dev/null 2>&1 || true
                local reg_input=""
                prompt_clean "Вставьте ключ регистрации (mkey:...) или всю команду из браузера:" reg_input
                if [ "$MODULE_CANCELED" = false ] && [ -n "$reg_input" ]; then
                    local mkey=""
                    mkey=$(echo "$reg_input" | grep -oE 'mkey:[A-Za-z0-9]+' | head -n 1 || echo "$reg_input")
                    if headscale nodes register --user "$u_name" --key "$mkey"; then
                        echo -e "${C_GREEN} ✔ Устройство успешно зарегистрировано!${C_RESET}"
                    else
                        echo -e "${C_RED} Ошибка регистрации узла.${C_RESET}"
                    fi
                fi
                pause_enter
                ;;
            4)
                echo -e "${C_CYAN} === ПОЛЬЗОВАТЕЛИ И УЗЛЫ HEADSCALE ===${C_RESET}"
                headscale users list 2>/dev/null || echo " (нет данных)"
                echo ""
                headscale nodes list 2>/dev/null || echo " (нет узлов)"
                pause_enter
                ;;
            5)
                if ! is_headscale_active; then
                    echo -e "${C_YELLOW} Headscale сейчас не запущен.${C_RESET}"
                    pause_enter
                    continue
                fi
                echo -e "${C_CYAN} === МАРШРУТЫ УЗЛОВ (EXIT NODE / SUBNETS) ===${C_RESET}"
                headscale nodes list-routes 2>/dev/null || true
                echo ""
                local n_id=""
                prompt_clean "Введите ID узла для одобрения маршрутов (пусто — отмена):" n_id
                if [ "$MODULE_CANCELED" = false ] && [ -n "$n_id" ]; then
                    local r_str=""
                    prompt_default "Какие маршруты одобрить (для Exit Node оставьте 0.0.0.0/0,::/0):" "0.0.0.0/0,::/0" r_str
                    if [ "$MODULE_CANCELED" = false ] && [ -n "$r_str" ]; then
                        if headscale nodes approve-routes --identifier "$n_id" --routes "$r_str"; then
                            echo -e "${C_GREEN} ✔ Маршруты ${r_str} одобрены для узла #${n_id}.${C_RESET}"
                        fi
                    fi
                fi
                pause_enter
                ;;
            6)
                if prompt_yn "Остановить и удалить Headscale (включая конфигурацию Nginx и правило 3478/udp)?" "false"; then
                    silent_run systemctl stop headscale.service
                    silent_run systemctl disable headscale.service
                    rm -f /etc/nginx/sites-enabled/bobarev-headscale.conf /etc/nginx/sites-available/bobarev-headscale.conf
                    nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
                    if command -v ufw >/dev/null 2>&1; then
                        silent_run ufw delete allow 3478/udp
                    fi
                    if prompt_yn "Удалить пакет headscale и базу узлов (/etc/headscale, /var/lib/headscale)?" "false"; then
                        DEBIAN_FRONTEND=noninteractive dpkg -r headscale >/dev/null 2>&1 || true
                        rm -rf /etc/headscale /var/lib/headscale /etc/default/bobarev-headscale
                    fi
                    echo -e "${C_GREEN} ✔ Headscale остановлен и очищен.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

manage_derp_and_headscale() {
    while true; do
        MODULE_CANCELED=false
        local saved_derp_domain="derp.yourdomain.com"
        if [ -f /etc/default/bobarev-derp ]; then
            source /etc/default/bobarev-derp
            saved_derp_domain="${DERP_DOMAIN:-derp.yourdomain.com}"
        fi
        local saved_hs_domain="hs.yourdomain.com"
        local saved_hs_mode="direct"
        if [ -f /etc/default/bobarev-headscale ]; then
            source /etc/default/bobarev-headscale
            saved_hs_domain="${HS_DOMAIN:-hs.yourdomain.com}"
            saved_hs_mode="${HS_MODE:-direct}"
        fi

        local derp_state="Не установлен"
        if is_derp_active; then
            derp_state="Активен (${saved_derp_domain})"
        elif [ -f /etc/systemd/system/derper.service ]; then
            derp_state="Остановлен"
        fi

        local hs_state="Не установлен"
        if is_headscale_active; then
            hs_state="Активен (${saved_hs_domain}, ${saved_hs_mode})"
        elif command -v headscale >/dev/null 2>&1; then
            hs_state="Остановлен"
        fi

        local dh_choice
        if ! smart_menu "Личный DERP и сервер Headscale" "\nСтатус DERP (derper):    $derp_state\nСтатус Headscale:        $hs_state\n\nВыберите режим или инструмент:" 19 $WT_WIDTH 5 "dh_choice" \
        "1" " Личный ретранслятор DERP (Cloudflare + STUN)" \
        "2" " Свой сервер управления Headscale (+ Let's Encrypt / DERP)" \
        "3" " Показать JSON-код (derpMap) для консоли Tailscale" \
        "0" " ⬅ Назад"; then
            break
        fi

        if [ "$dh_choice" = "0" ]; then break; fi
        clear

        case "$dh_choice" in
            1)
                manage_custom_derp
                ;;
            2)
                manage_headscale
                ;;
            3)
                show_derp_json_interactive
                pause_enter
                ;;
        esac
    done
}

print_network_health_summary() {
    local wan_dev=$(get_wan_if)
    local ip_fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "0")
    local nf_mode=$(get_tailscale_netfilter_mode)
    local nat_count=0
    [ -n "$wan_dev" ] && nat_count=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep -cE -- "-o ${wan_dev}[[:space:]].*-j (MASQUERADE|SNAT)" || true)

    echo -e "\n${C_CYAN}--- Сводка сетевого здоровья (Маршрутизация и Туннели) ---${C_RESET}"
    if [ "$ip_fwd" = "1" ]; then
        echo -e "   Форвардинг пакетов (IPv4): ${C_GREEN} Включен (net.ipv4.ip_forward = 1)${C_RESET}"
    else
        echo -e "   Форвардинг пакетов (IPv4): ${C_RED} Выключен (маршрутизация пакетов отключена)${C_RESET}"
    fi

    if [ "$nf_mode" = "off" ]; then
        echo -e "   Приоритет правил фаервола: ${C_GREEN} Брандмауэр UFW (системный режим)${C_RESET}"
    elif [ "$nf_mode" = "on" ]; then
        echo -e "   Приоритет правил фаервола: ${C_BLUE}  Tailscale (встроенный авто-режим)${C_RESET}"
    fi

    if [ "$nat_count" -eq 1 ]; then
        echo -e "   Трансляция NAT на выходе:  ${C_GREEN} Активна на $wan_dev (1 чистое правило без дубликатов)${C_RESET}"
    elif [ "$nat_count" -gt 1 ]; then
        echo -e "   Трансляция NAT на выходе:  ${C_YELLOW}  Активна на $wan_dev, но дубликатов: $nat_count (рекомендуется очистка)${C_RESET}"
    else
        echo -e "   Трансляция NAT на выходе:  ${C_BLUE}  Не используется на $wan_dev (режим обычного узла без шлюза)${C_RESET}"
    fi

    local extra_ifs=$(ip -br link show 2>/dev/null | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' | grep -vE "^(lo|${wan_dev}|docker.*|veth.*|br-.*)$" || echo "")
    for eif in $extra_ifs; do
        local e_ip=$(ip -4 -o addr show dev "$eif" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || echo "без IP")
        echo -e "   Активный интерфейс ($eif): ${C_GREEN} IP: $e_ip (транзит разрешен)${C_RESET}"
    done
    return 0
}

remove_ufw_docker_protection() {
    iptables -F DOCKER-USER 2>/dev/null || true
    ip6tables -F DOCKER-USER 2>/dev/null || true
    if [ -f /etc/ufw/after.rules ]; then
        sed -i '/# BEGIN UFW AND DOCKER/,/# END UFW AND DOCKER/d' /etc/ufw/after.rules 2>/dev/null || true
    fi
}

apply_ufw_docker_protection() {
    local wan_if="$1"
    [ ! -f /etc/ufw/after.rules ] || [ -z "$wan_if" ] && return 0
    remove_ufw_docker_protection
    cat << DOCKER_UFW_EOF >> /etc/ufw/after.rules

# BEGIN UFW AND DOCKER
*filter
:ufw-user-forward - [0:0]
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i docker0 -o $wan_if -j RETURN
-A DOCKER-USER -i br-+ -o $wan_if -j RETURN
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -i tailscale0 -j RETURN
-A DOCKER-USER -i tun+ -j RETURN
-A DOCKER-USER -i wg+ -j RETURN
-A DOCKER-USER -i warp -j RETURN
-A DOCKER-USER -i $wan_if -p tcp -m conntrack --ctstate NEW -j DROP
-A DOCKER-USER -i $wan_if -p udp -m conntrack --ctstate NEW -j DROP
-A DOCKER-USER -j RETURN
COMMIT
# END UFW AND DOCKER
DOCKER_UFW_EOF
    if command -v ufw &>/dev/null; then
        for d_if in $(ip -br link show 2>/dev/null | awk '{print $1}' | sed 's/@.*//' | grep -E '^(docker0|br-.*)$' || true); do
            silent_run ufw route allow in on "$d_if" out on "$wan_if" comment "Docker $d_if to $wan_if"
            silent_run ufw route allow in on "$wan_if" out on "$d_if" comment "Return $wan_if to $d_if"
        done
    fi
}

restore_docker_internet_ufw() {
    echo -e "${C_BLUE} Восстановление доступа в интернет для контейнеров Docker...${C_RESET}"
    local wan_if
    wan_if=$(get_wan_if)
    remove_ufw_docker_protection
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

    if command -v ufw &>/dev/null && [ -n "$wan_if" ]; then
        silent_run ufw default allow routed
        silent_run sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw 2>/dev/null || true
        for d_if in $(ip -br link show 2>/dev/null | awk '{print $1}' | sed 's/@.*//' | grep -E '^(docker0|br-.*)$' || true); do
            silent_run ufw route allow in on "$d_if" out on "$wan_if" comment "Docker $d_if to $wan_if"
            silent_run ufw route allow in on "$wan_if" out on "$d_if" comment "Return $wan_if to $d_if"
        done
        if LC_ALL=C ufw status | grep -qw "active"; then
            silent_run ufw reload
        fi
    fi

    if [ -n "$wan_if" ]; then
        iptables -I DOCKER-USER 1 -j RETURN 2>/dev/null || true
        for d_if in $(ip -br link show 2>/dev/null | awk '{print $1}' | sed 's/@.*//' | grep -E '^(docker0|br-.*)$' || true); do
            iptables -C FORWARD -i "$d_if" -o "$wan_if" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i "$d_if" -o "$wan_if" -j ACCEPT 2>/dev/null || true
            iptables -C FORWARD -i "$wan_if" -o "$d_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i "$wan_if" -o "$d_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
        done
        apply_wan_exit_nat "$wan_if" "true" || true
    fi

    if systemctl is-active --quiet docker.service 2>/dev/null; then
        silent_run systemctl restart docker.service || true
    fi
    echo -e "${C_GREEN} Интернет для контейнеров Docker восстановлен (изоляция DOCKER-USER снята, маршрутизация открыта).${C_RESET}"
}

manage_ufw_menu() {
    while true; do
        local docker_iso_state="Выключена"
        if [ -f /etc/ufw/after.rules ] && grep -q "BEGIN UFW AND DOCKER" /etc/ufw/after.rules 2>/dev/null; then
            docker_iso_state="Включена"
        fi
        local ufw_sub=""
        if ! smart_menu "Брандмауэр UFW и доступ Docker" "
Статус изоляции Docker в UFW: $docker_iso_state" 16 "$WT_WIDTH" 6 ufw_sub             "1" " Настроить / пересоздать брандмауэр UFW (мастер)"             "2" " Вернуть интернет контейнерам Docker (снять изоляцию DOCKER-USER)"             "3" " Включить защиту Docker от обхода UFW с WAN (с сохранением интернета)"             "0" " ⬅ Назад"; then
            return 0
        fi
        if [ -z "$ufw_sub" ] || [ "$ufw_sub" = "0" ]; then return 0; fi
        clear
        case "$ufw_sub" in
            1) mod_ufw || true; pause_enter ;;
            2) restore_docker_internet_ufw || true; pause_enter ;;
            3)
                local wan_if
                wan_if=$(get_wan_if)
                if [ -n "$wan_if" ]; then
                    apply_ufw_docker_protection "$wan_if"
                    command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active" && silent_run ufw reload
                    echo -e "${C_GREEN} Защита Docker от входящих с $wan_if включена (исходящий интернет контейнеров разрешен).${C_RESET}"
                else
                    echo -e "${C_RED} Не удалось определить внешний интерфейс WAN.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

configure_rps_for_interfaces() {
    local wan_if=$(get_wan_if)
    local cpu_mask=$(get_cpu_rps_mask)
    [ -n "$wan_if" ] && ip link set dev "$wan_if" txqueuelen 10000 2>/dev/null || true
    for iface in wg0 tailscale0 $wan_if; do
        [ -z "$iface" ] && continue
        for qdir in /sys/class/net/"$iface"/queues/rx-*; do
            [ -d "$qdir" ] && echo "$cpu_mask" > "$qdir/rps_cpus" 2>/dev/null || true
        done
        for tdir in /sys/class/net/"$iface"/queues/tx-*; do
            [ -d "$tdir" ] && echo "$cpu_mask" > "$tdir/xps_cpus" 2>/dev/null || true
        done
    done
}

enable_routing_optimizations() {
    configure_rps_for_interfaces || true
    ensure_wg_kernel_modules
    cat << 'ETHTOOL_SCRIPT_EOF' > /usr/local/bin/tailscale-gro.sh
#!/bin/bash
tries=0
while ! ip -4 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -ge 15 ] && exit 0
    sleep 2
done
NETDEV=$(ip -4 route show table main default 2>/dev/null | grep -vE "tailscale0|wg[0-9]*|tun[0-9]*|tap[0-9]*|utun[0-9]*|awg[0-9]*|zt[a-z0-9]*|nebula[0-9]*|easytier[0-9]*" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1 || true)
if [ -n "$NETDEV" ]; then
    ethtool -K "$NETDEV" rx-udp-gro-forwarding on rx-gro-list off tso on gso on gro on 2>/dev/null || true
    ethtool -G "$NETDEV" rx 1024 tx 1024 2>/dev/null || true
fi
ETHTOOL_SCRIPT_EOF
    chmod +x /usr/local/bin/tailscale-gro.sh

    tee /etc/systemd/system/tailscale-gro.service > /dev/null << 'ETHTOOL_SVC_EOF'
[Unit]
Description=Ethtool rx-udp-gro-forwarding for Tailscale
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/tailscale-gro.sh
[Install]
WantedBy=multi-user.target
ETHTOOL_SVC_EOF
    silent_run systemctl daemon-reload
    silent_run systemctl enable --now tailscale-gro.service

    if dpkg -l 2>/dev/null | grep -qw iptables-persistent; then
        silent_run systemctl stop netfilter-persistent 2>/dev/null
        silent_run systemctl disable netfilter-persistent 2>/dev/null
        silent_run apt-get purge -yq iptables-persistent netfilter-persistent
        echo -e "${C_BLUE} Удален конфликтующий пакет iptables-persistent (управление возвращено UFW).${C_RESET}"
    fi

    disable_ufw_strict_rpfilter
    if command -v ufw &>/dev/null && [ -f /etc/ufw/before.rules ]; then
        ensure_ufw_mangle_tcpmss
        flush_and_reload_nat
    fi
    disable_ufw_strict_rpfilter

    iptables -t mangle -D FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    iptables -t mangle -A FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    
    if command -v ip6tables &>/dev/null; then
        : # Общая IPv6-цепочка не принадлежит скрипту; не очищаем.
    fi
    tune_fq_qdisc_interfaces

    echo -e "${C_GREEN} Аппаратное ускорение (GRO с защитой от зависаний) и фиксация MTU (MSS Clamping) включены.${C_RESET}"
}

is_port_free() {
    local port="${1//[^0-9]/}"
    { [ -z "$port" ] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; } && return 1

    if command -v ss &>/dev/null; then
        ss -tulnH "sport = :$port" 2>/dev/null | grep -q . && return 1
        return 0
    fi
    if command -v lsof &>/dev/null; then
        lsof -iTCP:"$port" -sTCP:LISTEN &>/dev/null && return 1
        return 0
    fi

    local hex_port=$(printf '%04X' "$port")
    grep -qwi "$hex_port" /proc/net/tcp /proc/net/tcp6 2>/dev/null && return 1
    return 0
}

get_interface_subnet() {
    local iface="$1"
    ip -4 addr show dev "$iface" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1 | cut -d. -f1-3 || echo ""
}

# Split a /24 prefix into /24../28 LPM blocks for multi-router priority
calc_tailscale_lpm_routes() {
    local abc="$1"
    local cidr="$2"
    local step=256
    case "$cidr" in
        24) echo "${abc}.0/24"; return 0 ;;
        25) step=128 ;;
        26) step=64 ;;
        27) step=32 ;;
        28) step=16 ;;
        *) echo "${abc}.0/24"; return 0 ;;
    esac
    local out="" i=0
    while (( i < 256 )); do
        [ -n "$out" ] && out="${out},"
        out="${out}${abc}.${i}/${cidr}"
        i=$((i + step))
    done
    echo "$out"
}

ensure_tailscale_installed() {
    if ! command -v tailscale &>/dev/null; then
        echo -e "${C_BLUE} Установка пакета Tailscale в систему...${C_RESET}"
        curl -fsSL https://tailscale.com/install.sh | sh

        mkdir -p /etc/systemd/system/tailscaled.service.d
        cat << 'TS_OVERRIDE' > /etc/systemd/system/tailscaled.service.d/override.conf
[Unit]
After=network-online.target NetworkManager-wait-online.service systemd-networkd-wait-online.service
Wants=network-online.target
TS_OVERRIDE
        silent_run systemctl daemon-reload

        mkdir -p /etc/sysctl.d
        tee /etc/sysctl.d/99-tailscale-forward.conf > /dev/null << 'TS_EOF'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
TS_EOF
        sysctl --system > /dev/null
    fi

    if command -v ufw &>/dev/null; then
        silent_run ufw allow 41641/udp comment 'Tailscale Direct P2P'
    fi

    if is_tailscale_authenticated; then
        local current_ip=$(tailscale ip -4 2>/dev/null || echo "100.x.x.x")
        echo -e "${C_GREEN} Узел уже подключен к сети (IP: $current_ip).${C_RESET}"
        return 0
    fi

    echo -e "${C_CYAN} Первичное подключение узла...${C_RESET}"
    local authkey=""
    prompt_clean "Ключ авторизации (Оставьте пустым для входа по ссылке)" authkey
    if [ "$MODULE_CANCELED" = true ]; then
        MODULE_CANCELED=false
        return 1
    fi

    if [ -n "$authkey" ]; then
        silent_run tailscale up --authkey="$authkey" --force-reauth
    else
        echo -e "${C_BLUE} Запрос ссылки авторизации... Скопируйте ссылку, которая появится ниже:${C_RESET}"
        tailscale up --force-reauth || true
        echo ""
        whiptail --title "Авторизация" --msgbox "Если вы перешли по ссылке выше и подтвердили авторизацию в браузере, нажмите ОК для продолжения настройки." 10 $WT_WIDTH
    fi

    if is_tailscale_authenticated; then
        silent_run tailscale set --auto-update
        echo -e "${C_GREEN} Узел успешно подключен.${C_RESET}"
        return 0
    else
        echo -e "${C_YELLOW} Узел еще не авторизован в сети Tailscale.${C_RESET}"
        return 1
    fi
}

# ------------------------------------------------------------------------------
# БЕЗОПАСНЫЕ ФУНКЦИИ ВВОДА WHIPTAIL
# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
# ПАМЯТЬ ОТВЕТОВ: вопрос по Tailscale задаётся ОДИН РАЗ за запуск мастера.
# Ответ сохраняется в /etc/default/bobarev-answers и используется при
# след. запуске.
# ------------------------------------------------------------------------------
BOBAREV_ANSWERS_FILE="/etc/default/bobarev-answers"
BOBAREV_TS_DECLINED="${BOBAREV_TS_DECLINED:-}"

bobarev_answer_save() {
    # $1 = ключ, $2 = значение (только [a-z_])
    local key="$1" val="$2"
    case "$key$val" in *[!a-zA-Z0-9_-]*) return 0 ;; esac
    touch "$BOBAREV_ANSWERS_FILE" 2>/dev/null || return 0
    sed -i "/^${key}=/d" "$BOBAREV_ANSWERS_FILE" 2>/dev/null || true
    printf '%s=%s\n' "$key" "$val" >> "$BOBAREV_ANSWERS_FILE" 2>/dev/null || true
}

bobarev_answer_get() {
    local key="$1"
    [ -r "$BOBAREV_ANSWERS_FILE" ] || return 0
    awk -F= -v k="$key" '$1==k {print $2; exit}' "$BOBAREV_ANSWERS_FILE" 2>/dev/null || true
}

# Пользователь отказался от Tailscale в этом запуске — больше не спрашивать.
bobarev_ts_decline() {
    BOBAREV_TS_DECLINED=1
    bobarev_answer_save TS_INSTALL declined
}

# Пользователь согласился — запомнить, чтобы в следующий раз не пугать
# вопросом.
bobarev_ts_accept() {
    bobarev_answer_save TS_INSTALL accepted
}

prompt_yn() {
    local prompt="$1"
    local default_yes="$2"
    if [ "$default_yes" = "true" ]; then
        if whiptail --title "Подтверждение" --yesno "$prompt" 12 $WT_WIDTH; then return 0; else return 1; fi
    else
        if whiptail --title "Подтверждение" --yesno "$prompt" 12 $WT_WIDTH --defaultno; then return 0; else return 1; fi
    fi
}

prompt_default() {
    local prompt="$1"
    local default_val="$2"
    local var_name="$3"
    local val
    if val=$(whiptail --title "Ввод данных" --inputbox "$prompt" 10 $WT_WIDTH "$default_val" 3>&1 1>&2 2>&3); then
        printf -v "$var_name" "%s" "${val:-$default_val}"
        return 0
    else
        echo -e "${C_YELLOW} Отмена. Возврат в меню...${C_RESET}"
        MODULE_CANCELED=true
        return 0
    fi
}

prompt_clean() {
    local prompt="$1"
    local var_name="$2"
    local val
    if val=$(whiptail --title "Ввод данных" --inputbox "$prompt" 10 $WT_WIDTH 3>&1 1>&2 2>&3); then
        printf -v "$var_name" "%s" "$val"
        return 0
    else
        echo -e "${C_YELLOW} Отмена. Возврат в меню...${C_RESET}"
        MODULE_CANCELED=true
        return 0
    fi
}

smart_menu() {
    local title="$1"
    local msg="$2"
    local height="$3"
    local width="$4"
    local menu_h="$5"
    local var_name="$6"
    shift 6
    local options=("$@")

    local t_cols t_lines
    t_cols=$(tput cols 2>/dev/null || echo 85)
    t_lines=$(tput lines 2>/dev/null || echo 27)
    [[ "$t_cols" =~ ^[0-9]+$ ]] || t_cols=85
    [[ "$t_lines" =~ ^[0-9]+$ ]] || t_lines=27
    (( t_cols < 60 )) && t_cols=60
    (( t_lines < 18 )) && t_lines=18

    if ! [[ "$width" =~ ^[0-9]+$ ]] || (( width > t_cols - 2 )); then
        width=$((t_cols - 2))
    fi
    if ! [[ "$height" =~ ^[0-9]+$ ]]; then
        height=20
    fi
    # Ensure box height is sufficient for message lines + menu_h + borders,
    # yet fits terminal
    if (( height < menu_h + 9 )); then
        height=$((menu_h + 9))
    fi
    if (( height > t_lines - 1 )); then
        height=$((t_lines - 1))
    fi
    if (( menu_h > height - 8 )); then
        menu_h=$((height - 8))
        (( menu_h < 3 )) && menu_h=3
    fi

    local wt_choice
    if wt_choice=$(whiptail --title "$title" --menu "$msg" "$height" "$width" "$menu_h" "${options[@]}" 3>&1 1>&2 2>&3); then
        printf -v "$var_name" "%s" "$wt_choice"
        return 0
    else
        return 1
    fi
}

backup_file() {
    local file="$1"
    if [ -f "$file" ] && [ ! -f "${file}.bak" ]; then
        cp "$file" "${file}.bak"
        echo -e "${C_BLUE} Создана резервная копия: ${file}.bak${C_RESET}"
    fi
}

check_system_resources() {
    echo -e "${C_CYAN} Проверка системных ресурсов...${C_RESET}"
    local free_disk=$(df / --output=avail | tail -1 | tr -d ' ')
    local free_mem=$(free -m 2>/dev/null | awk '/^Mem:/ {print $4}' || echo "0")
    local total_swap=$(free -m 2>/dev/null | awk '/^Swap:/ {print $2}' || echo "0")
    local all_ok=true

    if [ "$free_disk" -lt 1048576 ]; then
        echo -e "${C_RED} Ошибка: Недостаточно места на диске (минимум 1ГБ требуется для сборки Caddy).${C_RESET}"
        return 1
    fi

    # Если уже активен Swap (например, >= 512MB) или свободной ОЗУ >= 512МБ,
    # то все в норме и не нужно спрашивать повторно
    if [ "$free_mem" -lt 512 ] && [ "${total_swap:-0}" -lt 512 ] && ! swapon --show 2>/dev/null | grep -qE "swapfile|swap"; then
        echo -e "${C_YELLOW} Внимание: Малый объем свободной ОЗУ ($free_mem МБ) и отсутствует Swap.${C_RESET}"
        echo -e "${C_BLUE} Для стабильной сборки Caddy рекомендуется создать Swap-файл (2 ГБ).${C_RESET}"

        if prompt_yn "Создать постоянный Swap-файл (2 ГБ) для обеспечения стабильной работы и сборки?" "true"; then
            echo -e "${C_BLUE} Создание Swap-файла...${C_RESET}"
            silent_run swapoff /swapfile 2>/dev/null || true
            rm -f /swapfile
            silent_run fallocate -l 2G /swapfile || silent_run dd if=/dev/zero of=/swapfile bs=1M count=2048
            silent_run chmod 600 /swapfile
            silent_run mkswap /swapfile
            silent_run swapon /swapfile
            if ! grep -q "/swapfile" /etc/fstab; then
                echo '/swapfile none swap sw 0 0' >> /etc/fstab 2>/dev/null || true
            fi
            echo -e "${C_GREEN} Swap-файл (2 ГБ) успешно создан и активирован.${C_RESET}"
        else
            echo -e "${C_RED} Сборка может завершиться ошибкой Out of Memory!${C_RESET}"
            all_ok=false
        fi
    else
        echo -e "${C_GREEN} Ресурсы в норме (ОЗУ / Swap активен).${C_RESET}"
    fi
    return 0
}

pause_enter() {
    if [ "${MODULE_CANCELED:-false}" = true ]; then
        return 0
    fi
    echo ""
    read -r -t 0.1 -n 10000 _discard < /dev/tty 2>/dev/null || true
    read -r -p "Нажмите Enter для возврата в меню..." < /dev/tty || true
    echo ""
    return 0
}

if [ "${1:-}" != "--help" ] && [ "${1:-}" != "-h" ]; then
    if [ "$EUID" -ne 0 ]; then
        echo -e "${C_RED} Ошибка: этот скрипт должен запускаться от имени суперпользователя (root).${C_RESET}" >&2
        exit 1
    fi

    if ! check_system_resources; then
        echo -e "${C_RED} Критическая ошибка ресурсов. Запуск невозможен.${C_RESET}"
        exit 1
    fi

    if ! command -v whiptail &>/dev/null; then
        echo -e "${C_BLUE} Интерфейс whiptail не обнаружен. Автоматическая установка...${C_RESET}"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq && apt-get install -yq whiptail >/dev/null 2>&1 || {
            echo -e "${C_RED} Не удалось установить whiptail. Выполните вручную: apt update && apt install whiptail${C_RESET}" >&2
            exit 1
        }
    fi
fi

# ==============================================================================
# МОДУЛИ НАСТРОЙКИ (1 - 20)
# ==============================================================================

# 1. Часовой пояс и синхронизация времени
mod_timezone() {
    echo -e "${C_CYAN} === НАСТРОЙКА ЧАСОВОГО ПОЯСА ===${C_RESET}"
    local current_tz=$(timedatectl show --property=Timezone --value 2>/dev/null || echo "Europe/Moscow")
    echo "Текущий часовой пояс: $current_tz"
    local tz=""
    prompt_default "Введите новый часовой пояс:" "$current_tz" tz
    if [ "$MODULE_CANCELED" = true ]; then return 0; fi

    silent_run timedatectl set-timezone "$tz"
    silent_run timedatectl set-ntp true
    echo -e "${C_GREEN} Часовой пояс установлен в $tz, автоматическая синхронизация точного времени включена.${C_RESET}"
}

# 2. Имя хоста
mod_hostname() {
    echo -e "${C_CYAN} === НАСТРОЙКА ИМЕНИ ХОСТА ===${C_RESET}"
    echo "Текущее имя хоста: $(hostname)"
    
    local default_brand_host="Server-VPS"
    case "$SYSTEM_TYPE" in
        SBC_Armbian) default_brand_host="Server-SBC" ;;
        Desktop_PC|Laptop_PC) default_brand_host="Server-PC" ;;
    esac

    local new_host=""
    prompt_default "Введите новое имя сервера:" "$default_brand_host" new_host
    if [ "$MODULE_CANCELED" = true ]; then return 0; fi

    new_host=$(echo "$new_host" | tr -dc 'a-zA-Z0-9-')
    if [ -z "$new_host" ]; then
        whiptail --msgbox "Ошибка: Имя хоста не может быть пустым." 8 $WT_WIDTH
        return 0
    fi

    hostnamectl set-hostname "$new_host"
    if [ -f /etc/hosts ]; then
        backup_file "/etc/hosts"
        sed -i -E "s/^(127\.0\.0\.1[[:space:]]+localhost).*$/\1 $new_host/" /etc/hosts
        if grep -q "^127\.0\.1\.1" /etc/hosts; then
            sed -i -E "s/^127\.0\.1\.1[[:space:]]+.*$/127.0.1.1\t$new_host/" /etc/hosts
        else
            echo -e "127.0.1.1\t$new_host" >> /etc/hosts
        fi
    fi
    silent_run sed -i 's/preserve_hostname: false/preserve_hostname: true/g' /etc/cloud/cloud.cfg
    echo -e "${C_GREEN} Имя сервера чисто обновлено на $new_host.${C_RESET}"
}

# 3. Обновление пакетов
mod_apt_update() {
    echo -e "${C_CYAN} === ОБНОВЛЕНИЕ ПАКЕТОВ И ОЧИСТКА ===${C_RESET}"
    export DEBIAN_FRONTEND=noninteractive

    install_universal_dns_boot_guard
    echo -e "${C_BLUE} Включена универсальная защита DNS при перезагрузке (равноправный Dual-Stack IPv4 + IPv6 сохранен).${C_RESET}"

    apt-get update && apt-get upgrade -yq

    local zram_pkg="zram-tools"
    if [ -f /etc/default/armbian-zram ] || [ -f /etc/init.d/armbian-zram ]; then
        echo -e "${C_BLUE} Обнаружен встроенный менеджер памяти Armbian. Сторонняя утилита zram-tools пропущена.${C_RESET}"
        zram_pkg=""
    fi

    apt-get install -yq sudo ufw unattended-upgrades ethtool curl wget ca-certificates gnupg whiptail jq $zram_pkg
    silent_run dpkg-reconfigure --priority=low unattended-upgrades

    if [ -d /etc/apt/apt.conf.d ]; then
        cat << 'UNATTENDED_EOF' > /etc/apt/apt.conf.d/51bobarev-unattended-clean
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
UNATTENDED_EOF
        echo -e "${C_BLUE} Включена автоочистка старых ядер при фоновых обновлениях безопасности.${C_RESET}"
    fi

    apt-get autoremove -yq && apt-get clean
    silent_run systemctl enable unattended-upgrades

    if [ -n "$zram_pkg" ] && [ -f /etc/default/zramswap ]; then
        cat << 'ZRAM_EOF' > /etc/default/zramswap
ALGO=zstd
PERCENT=50
PRIORITY=100
ZRAM_EOF
        silent_run systemctl restart zramswap
        echo -e "${C_GREEN} Сжатие оперативной памяти zRAM (алгоритм zstd, 50% RAM) активировано.${C_RESET}"
    fi

    local current_target=$(systemctl get-default)
    echo "Текущий режим загрузки: $current_target"

    if [ "$current_target" = "graphical.target" ]; then
        if prompt_yn " Обнаружена графическая оболочка ($(get_system_type_short)). Переключить систему в консольный режим работы?" "false"; then
            systemctl set-default multi-user.target
            echo -e "${C_BLUE} Режим загрузки изменен на консольный.${C_RESET}"
        else
            if [ "$MODULE_CANCELED" = true ]; then return 0; fi
        fi
    else
        systemctl set-default multi-user.target
    fi
    echo -e "${C_GREEN} Система успешно обновлена, базовые утилиты установлены.${C_RESET}"
}

# 4. Пользователь и Sudo (с гарантированным приоритетом 99-zzz- в
# /etc/sudoers.d)
mod_user_setup() {
    echo -e "${C_CYAN} === СОЗДАНИЕ И НАСТРОЙКА ПОЛЬЗОВАТЕЛЯ ===${C_RESET}"
    local active_user=$(get_active_user)
    local username=""
    prompt_default "Имя администратора:" "$active_user" username
    if [ "$MODULE_CANCELED" = true ]; then return 0; fi

    if ! id "$username" &>/dev/null; then
        if getent group "$username" &>/dev/null; then
            adduser --disabled-password --gecos "" --ingroup users "$username" || true
        else
            adduser --disabled-password --gecos "" "$username" || true
        fi
        
        if ! id "$username" &>/dev/null; then
            useradd -m -s /bin/bash "$username" || true
        fi
        echo -e "${C_GREEN} Учетная запись $username создана.${C_RESET}"
    fi
    
    groupadd -f sudo 2>/dev/null || true
    usermod -aG sudo "$username" || true
    echo -e "${C_BLUE} Пользователь $username добавлен в группу администраторов (sudo).${C_RESET}"

    local pass
    if ! pass=$(whiptail --title "Пароль" --passwordbox "Введите новый пароль для $username (пусто - отмена):" 10 $WT_WIDTH 3>&1 1>&2 2>&3); then
        echo -e "${C_YELLOW} Смена пароля отменена.${C_RESET}"
    elif [ -z "$pass" ]; then
        echo -e "${C_YELLOW} Смена пароля пропущена.${C_RESET}"
    else
        local pass_confirm
        if ! pass_confirm=$(whiptail --title "Подтверждение" --passwordbox "Повторите пароль:" 10 $WT_WIDTH 3>&1 1>&2 2>&3); then
            echo -e "${C_RED} Отмена. Пароль не изменен.${C_RESET}"
        elif [ "$pass" != "$pass_confirm" ]; then
            echo -e "${C_RED} Введенные пароли не совпадают. Попробуйте снова.${C_RESET}"
        else
            echo "$username:$pass" | chpasswd
            echo -e "${C_GREEN} Пароль успешно установлен.${C_RESET}"
        fi
    fi

    if [ -f /etc/sudoers ]; then
        backup_file "/etc/sudoers"
        sed -i -E '/^[#@]includedir[[:space:]]+\/etc\/sudoers\.d/d' /etc/sudoers 2>/dev/null || true
        echo "#includedir /etc/sudoers.d" >> /etc/sudoers
    fi

    mkdir -p /etc/sudoers.d
    chmod 750 /etc/sudoers.d 2>/dev/null || true

    rm -f "/etc/sudoers.d/$username" "/etc/sudoers.d/99-zzz-$username" 2>/dev/null || true
    for sfile in /etc/sudoers.d/*; do
        [ ! -f "$sfile" ] && continue
        [[ "$(basename "$sfile")" == "README" || "$sfile" == *.bak ]] && continue
        if grep -qE "^[[:space:]]*${username}[[:space:]]+" "$sfile" 2>/dev/null; then
            sed -i -E "/^[[:space:]]*${username}[[:space:]]+/d" "$sfile" 2>/dev/null || true
            if ! grep -qE "^[[:space:]]*[^#[:space:]]" "$sfile" 2>/dev/null; then
                rm -f "$sfile" 2>/dev/null || true
            fi
        fi
    done

    if prompt_yn "Разрешить этому пользователю выполнять команды от имени администратора без запроса пароля (NOPASSWD)?" "true"; then
        local sudo_tmp=$(mktemp)
        echo "$username ALL=(ALL:ALL) NOPASSWD: ALL" > "$sudo_tmp"
        if command -v visudo &>/dev/null && visudo -c -f "$sudo_tmp" >/dev/null 2>&1; then
            mv "$sudo_tmp" "/etc/sudoers.d/99-zzz-$username"
            chmod 0440 "/etc/sudoers.d/99-zzz-$username"
            echo -e "${C_GREEN} Беспарольный доступ (NOPASSWD) включен с максимальным приоритетом (99-zzz-$username).${C_RESET}"
        else
            rm -f "$sudo_tmp"
            echo -e "${C_RED} Ошибка синтаксиса sudoers! Файл не был создан.${C_RESET}"
            return 1
        fi
    else
        if [ "$MODULE_CANCELED" = true ]; then return 0; fi
        echo " Система будет запрашивать пароль при каждом повышении прав (через группу %sudo)."
    fi
}

# 5. SSH-ключи
mod_ssh_key() {
    echo -e "${C_CYAN} === НАСТРОЙКА КЛЮЧЕЙ ДОСТУПА ===${C_RESET}"
    local active_user=$(get_active_user)
    local target_user=""
    prompt_default "Для какого пользователя привязать ключ?" "$active_user" target_user
    if [ "$MODULE_CANCELED" = true ]; then return 0; fi

    if ! id "$target_user" &>/dev/null; then
        echo "Пользователь $target_user не найден, создаем..."
        adduser --disabled-password --gecos "" "$target_user"
        usermod -aG sudo "$target_user"
    fi

    local target_home=$(getent passwd "$target_user" | cut -d: -f6)
    [ -z "$target_home" ] && target_home="/home/$target_user"

    mkdir -p "$target_home/.ssh"

    local pubkey=""
    if [ -f /root/.ssh/authorized_keys ] && [ -s /root/.ssh/authorized_keys ]; then
        local root_key=$(head -n 1 /root/.ssh/authorized_keys)
        if prompt_yn "Скопировать существующий ключ безопасности из профиля root?" "true"; then
            pubkey="$root_key"
        fi
    fi

    if [ -z "$pubkey" ]; then
        if ! pubkey=$(whiptail --title "Ввод ключа" --inputbox "Вставьте ваш публичный ключ безопасности (ssh-ed25519, ssh-rsa и т.д.):" 10 $WT_WIDTH 3>&1 1>&2 2>&3) || [ -z "$pubkey" ]; then
            echo -e "${C_YELLOW} Отмена. Возврат в главное меню...${C_RESET}"
            MODULE_CANCELED=true
            return 0
        fi
    fi

    if [ -n "$pubkey" ]; then
        local mode_choice
        if ! smart_menu "Параметры сохранения" "Выберите действие:" 12 $WT_WIDTH 2 "mode_choice" \
        "1" " Добавить ключ в существующий список" \
        "2" " Полностью перезаписать список ключей"; then
            echo -e "${C_YELLOW} Отмена сохранения.${C_RESET}"
            MODULE_CANCELED=true
            return 0
        fi

        if [ "$mode_choice" = "2" ]; then
            echo "$pubkey" > "$target_home/.ssh/authorized_keys"
            echo -e "${C_GREEN} Файл с ключами перезаписан.${C_RESET}"
        else
            if ! grep -qF "$pubkey" "$target_home/.ssh/authorized_keys" 2>/dev/null; then
                echo "$pubkey" >> "$target_home/.ssh/authorized_keys"
                echo -e "${C_GREEN} Ключ успешно добавлен.${C_RESET}"
            else
                echo -e "${C_BLUE} Этот ключ уже привязан к профилю.${C_RESET}"
            fi
        fi
    fi

    silent_run chmod 755 "$target_home"
    chmod 700 "$target_home/.ssh"
    silent_run chmod 600 "$target_home/.ssh/authorized_keys"
    chown -R "$target_user:$target_user" "$target_home/.ssh"
    echo -e "${C_GREEN} Права доступа к директории ключей проверены и настроены.${C_RESET}"
}

# 6. Конфигурация SSH (с поддержкой полной Zero-Trust изоляции на tailscale0)
mod_ssh_config() {
    echo -e "${C_CYAN} === БЕЗОПАСНОСТЬ УДАЛЕННОГО ДОСТУПА ===${C_RESET}"
    backup_file "/etc/ssh/sshd_config"

    silent_run sed -i -E 's/^\s*(Port|PermitRootLogin|PasswordAuthentication|PubkeyAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication)\s+/# &/g' /etc/ssh/sshd_config

    local sshd_cmd=$(get_sshd_cmd)
    local active_ssh_port="22"
    if [ -n "$sshd_cmd" ]; then
        active_ssh_port=$($sshd_cmd -T 2>/dev/null | grep -i "^port " | awk '{print $2}' | head -n 1 || echo "22")
    fi
    active_ssh_port="${active_ssh_port//[^0-9]/}"

    local port=""
    while true; do
        prompt_default "Введите сетевой порт для удаленного подключения:" "${active_ssh_port:-22}" port
        if [ "$MODULE_CANCELED" = true ]; then return 0; fi
        port="${port//[^0-9]/}"

        if [ -z "$port" ]; then
            whiptail --msgbox "Ошибка: Значение порта должно состоять только из цифр." 8 $WT_WIDTH
            continue
        fi

        if [ "$port" != "$active_ssh_port" ] && ! is_port_free "$port"; then
            if ! prompt_yn "Внимание: Указанный порт, возможно, занят. Вы всё равно хотите его использовать?" "false"; then
                if [ "$MODULE_CANCELED" = true ]; then return 0; fi
                continue
            fi
        fi
        break
    done

    local active_user=$(get_active_user)
    local user_home=$(getent passwd "$active_user" | cut -d: -f6)
    [ -z "$user_home" ] && user_home="/home/$active_user"
    
    local pass_auth_val="yes"
    local kbd_auth_val="yes"

    if [ -s "$user_home/.ssh/authorized_keys" ] || [ -s "/root/.ssh/authorized_keys" ]; then
        if whiptail --title "Подтверждение" --yesno "Отключить авторизацию по паролю\n(разрешить доступ ТОЛЬКО по привязанным ключам)?" 11 $WT_WIDTH; then
            pass_auth_val="no"
            kbd_auth_val="no"
            echo -e "${C_GREEN} Выбрано: Вход по паролю будет отключен.${C_RESET}"
        else
            echo -e "${C_YELLOW} Выбрано: Вход по паролю оставлен включенным.${C_RESET}"
        fi
    else
        whiptail --msgbox "Внимание: На сервере не найдено ни одного привязанного ключа безопасности!\nВход по паролю ОСТАЕТСЯ ВКЛЮЧЕННЫМ для предотвращения полной потери доступа." 11 $WT_WIDTH
        echo -e "${C_YELLOW} Вход по паролю сохранен.${C_RESET}"
    fi

    local disable_root="no"
    if whiptail --title "Подтверждение" --yesno "Запретить прямой вход для пользователя root по SSH?" 11 $WT_WIDTH; then
        disable_root="no"
        echo -e "${C_GREEN} Выбрано: Вход для root запрещен.${C_RESET}"
    else
        disable_root="yes"
        echo -e "${C_YELLOW} Выбрано: Вход для root разрешен.${C_RESET}"
    fi

    local conf_dir="/etc/ssh/sshd_config.d"
    local conf_bak_dir="/etc/ssh/.sshd_config.d.bak"
    mkdir -p "$conf_dir" "$conf_bak_dir"
    
    if [ -f /etc/ssh/sshd_config ]; then
        silent_run sed -i '/^\s*Include \/etc\/ssh\/sshd_config\.d\/\*\.conf/d' /etc/ssh/sshd_config
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi

    local ts_restrict_comment=""
    local restrict_choice=false
    if prompt_yn "Скрыть доступ к серверу (разрешить вход по SSH только через закрытую сеть)?" "true"; then
        restrict_choice=true
        ts_restrict_comment="# SSH via Tailscale only"
        bobarev_ts_accept
    else
        ts_restrict_comment="# SSH Public Access"
        # Ответ «нет» запоминается: в этом запуске про Tailscale больше не
        # спросим.
        bobarev_ts_decline
    fi

    echo -e "${C_BLUE} Резервное копирование и очистка сторонних конфигураций SSH...${C_RESET}"
    rm -rf "${conf_bak_dir:?}"/* 2>/dev/null || true
    cp -a "$conf_dir"/*.conf "$conf_bak_dir"/ 2>/dev/null || true
    rm -f "$conf_dir"/*.conf 2>/dev/null
    
    local conf_file="$conf_dir/00-bobarev-security.conf"
    
    tee "$conf_file" > /dev/null << SSH_HARDENING_EOF
# Server Security Hardening Configuration
$ts_restrict_comment
AcceptEnv LANG LC_*
Port $port
PermitRootLogin $disable_root
PubkeyAuthentication yes
PasswordAuthentication $pass_auth_val
KbdInteractiveAuthentication $kbd_auth_val
AuthorizedKeysFile .ssh/authorized_keys
StrictModes yes
UsePAM yes
UseDNS no
ClientAliveInterval 60
ClientAliveCountMax 3
MaxAuthTries 3
MaxSessions 3
MaxStartups 10:30:60
AllowTcpForwarding yes
PermitTunnel no
GatewayPorts clientspecified
AllowAgentForwarding no
X11Forwarding no
PermitTTY yes
PrintMotd no
TCPKeepAlive yes
SSH_HARDENING_EOF

    local test_ok=false
    if [ -n "$sshd_cmd" ]; then
        if $sshd_cmd -t 2>/dev/null; then test_ok=true; fi
    else
        test_ok=true
    fi

    if [ "$test_ok" = true ]; then
        rm -rf "$conf_bak_dir" 2>/dev/null || true
        silent_run systemctl disable --now ssh.socket
        silent_run systemctl enable --now ssh.service
        silent_run systemctl restart sshd
        silent_run systemctl restart ssh

        if [ "$restrict_choice" = true ]; then
            if ensure_tailscale_installed && is_tailscale_authenticated; then
                if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
                    if [ -n "$active_ssh_port" ] && [ "$active_ssh_port" != "$port" ]; then
                        silent_run ufw delete allow in on tailscale0 to any port "$active_ssh_port" proto tcp
                        silent_run ufw delete allow "$active_ssh_port"/tcp
                    fi
                    silent_run ufw allow in on tailscale0 to any port "$port" proto tcp comment 'SSH via Tailscale only'
                    silent_run ufw delete allow in on tailscale0
                    silent_run ufw delete allow "$port"/tcp
                    echo -e "${C_GREEN} Полная изоляция (Zero-Trust): на tailscale0 открыт только порт SSH ($port/tcp).${C_RESET}"
                else
                    echo -e "${C_BLUE} Правило изоляции сохранено. Оно вступит в силу при включении брандмауэра (Модуль 8).${C_RESET}"
                fi
            else
                sed -i 's/# SSH via Tailscale only/# SSH Public Access/' "$conf_file"
                echo -e "${C_YELLOW} Узел Tailscale не авторизован! Для предотвращения блокировки сервера оставлен публичный доступ к SSH ($port).${C_RESET}"
                silent_run ufw allow "$port"/tcp comment 'SSH Public Port'
            fi
        else
            if [ -n "$active_ssh_port" ] && [ "$active_ssh_port" != "$port" ]; then
                silent_run ufw delete allow "$active_ssh_port"/tcp
                silent_run ufw delete allow in on tailscale0 to any port "$active_ssh_port" proto tcp
            fi
            silent_run ufw allow "$port"/tcp comment 'SSH Public Port'
        fi
        if ! systemctl is-active --quiet sshguard.service 2>/dev/null && ! systemctl is-active --quiet fail2ban.service 2>/dev/null; then
            if prompt_yn "Установить и включить защиту от перебора паролей SSH (SSHGuard)?" "true"; then
                install_and_enable_sshguard
            fi
        fi
        echo -e "${C_GREEN} Служба удаленного доступа успешно перезапущена с абсолютным приоритетом параметров.${C_RESET}"
    else
        echo -e "${C_RED} Ошибка применения параметров безопасности! Выполнен откат изменений...${C_RESET}"
        rm -f "$conf_file"
        cp -a "$conf_bak_dir"/*.conf "$conf_dir"/ 2>/dev/null || true
        rm -rf "$conf_bak_dir" 2>/dev/null || true
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
    fi
}

install_and_enable_sshguard() {
    export DEBIAN_FRONTEND=noninteractive
    echo -e "${C_BLUE} Установка и настройка службы SSHGuard...${C_RESET}"
    silent_run apt-get update
    silent_run apt-get install -yq sshguard
    if [ -f /etc/sshguard/sshguard.conf ] && ! [ -f /var/log/auth.log ]; then
        if ! grep -q "journalctl" /etc/sshguard/sshguard.conf 2>/dev/null; then
            sed -i 's|^LOGREADER=.*|LOGREADER="LANG=C /usr/bin/journalctl -afb -p info -n1 -t sshd -t sshd-session -o cat"|' /etc/sshguard/sshguard.conf 2>/dev/null || true
        fi
    fi
    silent_run systemctl stop fail2ban.service 2>/dev/null || true
    silent_run systemctl disable fail2ban.service 2>/dev/null || true
    silent_run systemctl enable --now sshguard.service
    silent_run systemctl restart sshguard.service
    if systemctl is-active --quiet sshguard.service 2>/dev/null; then
        echo -e "${C_GREEN} ✔ Защита от перебора паролей (SSHGuard) успешно установлена и активна!${C_RESET}"
    else
        echo -e "${C_YELLOW} Служба SSHGuard установлена, проверьте статус: systemctl status sshguard${C_RESET}"
    fi
}

install_and_enable_fail2ban() {
    export DEBIAN_FRONTEND=noninteractive
    echo -e "${C_BLUE} Установка и настройка Fail2Ban (с поддержкой systemd-journal)...${C_RESET}"
    silent_run apt-get update
    silent_run apt-get install -yq fail2ban python3-systemd

    local sshd_cmd active_ssh_port="22"
    sshd_cmd=$(get_sshd_cmd)
    if [ -n "$sshd_cmd" ]; then
        active_ssh_port=$($sshd_cmd -T 2>/dev/null | awk '$1=="port"{print $2;exit}' || echo "22")
    fi
    active_ssh_port="${active_ssh_port//[^0-9]/}"
    [ -z "$active_ssh_port" ] && active_ssh_port="22"

    mkdir -p /etc/fail2ban/jail.d
    cat << F2B_EOF > /etc/fail2ban/jail.d/00-bobarev-sshd.local
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
backend = systemd

[sshd]
enabled = true
port = ${active_ssh_port}
logpath = %(sshd_log)s
backend = systemd
F2B_EOF

    silent_run systemctl stop sshguard.service 2>/dev/null || true
    silent_run systemctl disable sshguard.service 2>/dev/null || true
    silent_run systemctl enable --now fail2ban.service
    silent_run systemctl restart fail2ban.service
    if systemctl is-active --quiet fail2ban.service 2>/dev/null; then
        echo -e "${C_GREEN} ✔ Защита от перебора паролей (Fail2Ban, порт SSH: ${active_ssh_port}) успешно запущена!${C_RESET}"
    else
        echo -e "${C_YELLOW} Служба Fail2Ban установлена, проверьте статус: systemctl status fail2ban${C_RESET}"
    fi
}

mod_ssh_bruteforce_guard() {
    while true; do
        MODULE_CANCELED=false
        local sg_active="остановлена" f2b_active="остановлена" cur_guard="Не установлена / не активна"
        if systemctl is-active --quiet sshguard.service 2>/dev/null; then
            sg_active="активна"
            cur_guard="SSHGuard (активна)"
        fi
        if systemctl is-active --quiet fail2ban.service 2>/dev/null; then
            f2b_active="активна"
            cur_guard="${cur_guard/Не установлена \/ не активна/}${cur_guard:+ }Fail2Ban (активна)"
        fi

        local sshd_cmd ssh_port="22"
        sshd_cmd=$(get_sshd_cmd)
        if [ -n "$sshd_cmd" ]; then
            ssh_port=$($sshd_cmd -T 2>/dev/null | awk '$1=="port"{print $2;exit}' || echo "22")
        fi
        local failed_cnt=0
        failed_cnt=$(journalctl -b --no-pager 2>/dev/null | grep -cE 'Failed password|Invalid user|Connection closed by authenticating' || true)

        local bf_choice=""
        if ! smart_menu "🛡 ЗАЩИТА ОТ ПЕРЕБОРА ПАРОЛЕЙ SSH" "
Текущая защита: ${cur_guard}
Порт SSH: ${ssh_port} | Отражено попыток входа с момента загрузки: ${failed_cnt:-0}

Выберите действие:" 18 "$WT_WIDTH" 6 "bf_choice" \
            "1" "Установить и включить SSHGuard" \
            "2" "Установить и включить Fail2Ban" \
            "3" "Показать статистику атак и заблокированные IP" \
            "4" "Отключить защиту от перебора SSHGuard / Fail2Ban" \
            "0" "⬅ Назад" || [ "$bf_choice" = "0" ]; then
            return 0
        fi

        clear
        case "$bf_choice" in
            1)
                install_and_enable_sshguard
                pause_enter
                ;;
            2)
                install_and_enable_fail2ban
                pause_enter
                ;;
            3)
                echo -e "${C_CYAN} === СТАТИСТИКА ЗАЩИТЫ ОТ ПЕРЕБОРА SSH ===${C_RESET}"
                echo -e " Служба SSHGuard: ${C_BLUE}${sg_active}${C_RESET} | Служба Fail2Ban: ${C_BLUE}${f2b_active}${C_RESET}"
                echo -e " Неудачных попыток входа с момента загрузки: ${C_YELLOW}${failed_cnt:-0}${C_RESET}"
                echo ""
                if systemctl is-active --quiet fail2ban.service 2>/dev/null && command -v fail2ban-client >/dev/null 2>&1; then
                    echo -e "${C_CYAN} --- Статус джейла Fail2Ban (sshd) ---${C_RESET}"
                    fail2ban-client status sshd 2>/dev/null || true
                    echo ""
                fi
                if systemctl is-active --quiet sshguard.service 2>/dev/null; then
                    echo -e "${C_CYAN} --- Последние события блокировки SSHGuard ---${C_RESET}"
                    journalctl -u sshguard -n 15 --no-pager 2>/dev/null || true
                    echo ""
                fi
                echo -e "${C_CYAN} --- Последние 10 неудачных попыток входа в журнале SSH ---${C_RESET}"
                journalctl -b --no-pager 2>/dev/null | grep -E 'Failed password|Invalid user' | tail -n 10 || echo " Попыток перебора не зафиксировано."
                pause_enter
                ;;
            4)
                if prompt_yn "Остановить и отключить автозапуск служб SSHGuard и Fail2Ban?" "false"; then
                    silent_run systemctl disable --now sshguard.service 2>/dev/null || true
                    silent_run systemctl disable --now fail2ban.service 2>/dev/null || true
                    echo -e "${C_YELLOW} Службы защиты от перебора (SSHGuard / Fail2Ban) остановлены и отключены.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

# 7. Защита ядра и сети (с префиксом 99-zzz- и включенным IPv4/IPv6
# форвардингом)
mod_hardening() {
    echo -e "${C_CYAN} === ЗАЩИТА ЯДРА И УСКОРЕНИЕ МАРШРУТИЗАЦИИ ===${C_RESET}"
    
    sed -i -E '/^\s*(net\.core\.(rmem|wmem)_(max|default)|net\.core\.netdev_max_backlog|net\.ipv4\.tcp_congestion_control|net\.core\.default_qdisc)\s*=/d' /etc/sysctl.conf 2>/dev/null || true
    backup_file "/etc/sysctl.d/99-zzz-server-hardening.conf"
    rm -f /etc/sysctl.d/99-server-hardening.conf 2>/dev/null || true
    
    local icmp_ignore=0
    if prompt_yn "Скрыть сервер от пингов (отключить ответы на ICMP Echo / ping)?" "false"; then
        icmp_ignore=1
        echo -e "${C_BLUE} Ответы на ICMP-пинги будут отключены.${C_RESET}"
    else
        if [ "$MODULE_CANCELED" = true ]; then return 0; fi
        icmp_ignore=0
        echo -e "${C_BLUE} Стандартные ответы на ICMP-пинги сохранены (рекомендуется для мониторинга).${C_RESET}"
    fi

    silent_run modprobe tcp_bbr
    silent_run modprobe nf_conntrack
    ensure_wg_kernel_modules
    disable_ufw_strict_rpfilter
    install_universal_dns_boot_guard

    apply_system_nofile_limits
    mkdir -p /etc/sysctl.d
    tee /etc/sysctl.d/99-zzz-server-hardening.conf > /dev/null << HARDENING_EOF
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
kernel.yama.ptrace_scope = 1
kernel.randomize_va_space = 2
kernel.unprivileged_bpf_disabled = 1
kernel.perf_event_paranoid = 3
kernel.sysrq = 0
kernel.panic = 10
kernel.panic_on_oops = 1
fs.file-max = 2097152
net.core.bpf_jit_harden = 2
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 8388608
net.core.wmem_default = 8388608
net.ipv4.tcp_rmem = 4096 1048576 16777216
net.ipv4.tcp_wmem = 4096 1048576 16777216
net.ipv4.tcp_adv_win_scale = 2
net.core.netdev_max_backlog = 30000
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.netfilter.nf_conntrack_max = 262144
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 2000000
net.ipv4.tcp_max_orphans = 131072
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.conf.all.src_valid_mark = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.icmp_echo_ignore_all = $icmp_ignore
fs.protected_symlinks = 1
fs.protected_hardlinks = 1
fs.protected_fifos = 1
fs.protected_regular = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_timestamps = 1
HARDENING_EOF

    sysctl --system > /dev/null 2>&1 || true
    sysctl -p /etc/sysctl.d/99-zzz-server-hardening.conf > /dev/null 2>&1 || true

    if [ "$SYSTEM_TYPE" = "SBC_Armbian" ] && [ -f /etc/systemd/system.conf ]; then
        sed -i -E 's/^\s*#?\s*RuntimeWatchdogSec=.*/RuntimeWatchdogSec=15s/' /etc/systemd/system.conf
        if ! grep -q "^RuntimeWatchdogSec=" /etc/systemd/system.conf; then
            echo "RuntimeWatchdogSec=15s" >> /etc/systemd/system.conf
        fi
        silent_run systemctl daemon-reexec
        echo -e "${C_GREEN} Аппаратный таймер защиты от зависаний (Watchdog 15s) для мини-ПК активирован.${C_RESET}"
    fi

    echo -e "${C_GREEN} Защита ядра, буферы 16 МБ, лимиты дескрипторов (512000), TCP BBR и защита DNS после перезагрузки применены.${C_RESET}"
}

# 8. Firewall UFW (сохраняет правила личного DERP, Каскада
# NaiveProxy/WARP/WG-Cascade и открывает 41641/udp при наличии Tailscale)
mod_ufw() {
    echo -e "${C_CYAN} === НАСТРОЙКА БРАНДМАУЭРА ===${C_RESET}"
    DEFAULT_WAN_IF=$(get_wan_if)
    
    local active_ssh_port="22"
    local sshd_cmd=$(get_sshd_cmd)
    if [ -n "$sshd_cmd" ]; then
        active_ssh_port=$($sshd_cmd -T 2>/dev/null | grep -i "^port " | awk '{print $2}' | head -n 1 || echo "22")
    fi
    active_ssh_port="${active_ssh_port//[^0-9]/}"
    local port="${active_ssh_port:-22}"

    echo -e "${C_BLUE} Автоматически определен порт SSH: $port${C_RESET}"

    remove_ufw_docker_protection
    silent_run ufw delete allow in on tailscale0
    silent_run ufw delete allow 41641/udp
    silent_run ufw --force reset
    rm -f /etc/ufw/user.rules.* /etc/ufw/user6.rules.* /etc/ufw/before.rules.* /etc/ufw/after.rules.* /etc/ufw/before6.rules.* /etc/ufw/after6.rules.* 2>/dev/null || true

    disable_ufw_strict_rpfilter
    silent_run ufw default deny incoming
    silent_run ufw default allow outgoing

    local netdev="$DEFAULT_WAN_IF"
    local allow_routed=false
    if prompt_yn "Разрешить сквозную маршрутизацию трафика между интерфейсами?" "true"; then
        allow_routed=true
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        silent_run ufw default allow routed
        silent_run sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
        if [ -n "$netdev" ]; then
            select_and_apply_routed_interfaces "$netdev"
            apply_wan_exit_nat "$netdev"
            ensure_ufw_mangle_tcpmss
        fi
    else
        silent_run ufw default deny routed
        silent_run sed -i 's/DEFAULT_FORWARD_POLICY="ACCEPT"/DEFAULT_FORWARD_POLICY="DROP"/' /etc/default/ufw
    fi

    local is_ts_restricted_in_mod6=false
    local is_public_in_mod6=false
    if grep -q "SSH via Tailscale only" /etc/ssh/sshd_config.d/00-bobarev-security.conf 2>/dev/null; then
        is_ts_restricted_in_mod6=true
    elif grep -q "SSH Public Access" /etc/ssh/sshd_config.d/00-bobarev-security.conf 2>/dev/null; then
        is_public_in_mod6=true
    fi

    local do_restrict=false
    if [ "$is_ts_restricted_in_mod6" = true ]; then
        echo -e "${C_BLUE} Ограничение удаленного доступа применено автоматически.${C_RESET}"
        do_restrict=true
    elif [ "$is_public_in_mod6" = true ]; then
        echo -e "${C_BLUE} Публичный доступ к SSH сохранен автоматически.${C_RESET}"
        do_restrict=false
    elif prompt_yn "Разрешить вход по SSH только через закрытую сеть (с полной изоляцией остальных портов)?" "true"; then
        do_restrict=true
        bobarev_ts_accept
    else
        bobarev_ts_decline
    fi

    local chosen_nf_mode=""
    if command -v tailscale &>/dev/null; then
        silent_run ufw allow 41641/udp comment 'Tailscale Direct P2P'
        ensure_ufw_mangle_tcpmss
        if is_tailscale_web_active; then
            silent_run ufw allow in on tailscale0 to any port 5252 proto tcp comment 'Tailscale Web UI'
            echo -e "${C_BLUE} Обнаружен активный веб-интерфейс: открыт порт 5252/tcp на tailscale0.${C_RESET}"
        fi
        if prompt_yn "Передать приоритет управления сетевыми правилами системе (UFW)?" "true"; then
            chosen_nf_mode="off"
        else
            chosen_nf_mode="on"
        fi
        echo "TS_NETFILTER_MODE=\"$chosen_nf_mode\"" > /etc/default/bobarev-netfilter
    fi

    if [ -f /etc/default/bobarev-derp ] || is_derp_active; then
        silent_run ufw allow 443/tcp comment 'DERP HTTPS Relay'
        silent_run ufw allow 3478/udp comment 'DERP Local STUN'
        echo -e "${C_BLUE} Восстановлены правила UFW для личного ретранслятора DERP (443/tcp и 3478/udp).${C_RESET}"
    fi


    if [ -f /etc/wireguard/wg0.conf ] || is_wg0_active; then
        silent_run ufw route allow in on tailscale0 out on wg0 comment 'Tailscale to wg0 exit'
        silent_run ufw route allow in on wg0 out on tailscale0 comment 'wg0 to Tailscale return'
        ensure_ufw_nat_rule "-A POSTROUTING -o wg0 -j MASQUERADE"
        echo -e "${C_BLUE} Восстановлены правила транзита UFW и NAT для шлюза WireGuard (wg0).${C_RESET}"
    fi

    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        if [ -n "${HYSTERIA_PORT:-}" ] && { [ "${CASCADE_ROLE:-}" = "foreign_hysteria_exit" ] || systemctl is-active --quiet hysteria-server.service 2>/dev/null; }; then
            silent_run ufw allow "${HYSTERIA_PORT}/udp" comment 'Hysteria 2 QUIC UDP'
            silent_run ufw allow "${HYSTERIA_PORT}/tcp" comment 'Hysteria 2 TCP'
        fi
        if [ -n "${XRAY_PORT:-}" ] && [ "${CASCADE_ROLE:-}" = "foreign_xray_exit" ]; then
            silent_run ufw allow "${XRAY_PORT}/tcp" comment 'Xray REALITY TCP'
        fi
        if [ -n "${MULLVAD_VLESS_PORT:-}" ]; then
            silent_run ufw allow "${MULLVAD_VLESS_PORT}/tcp" comment 'Xray VLESS REALITY Mullvad'
        fi
        if [ -n "${YGG_PORT:-}" ] && [ "${CASCADE_ROLE:-}" = "foreign_ygg_exit" ]; then
            silent_run ufw allow "${YGG_PORT}/tcp" comment 'Yggdrasil TLS Peer'
        fi
        if [ -n "${S2_YGG_XRAY_PORT:-}" ] && [ "${CASCADE_ROLE:-}" = "foreign_ygg_exit" ]; then
            silent_run ufw allow in on ygg0 to any port "${S2_YGG_XRAY_PORT}" proto tcp comment 'Xray over ygg0'
        fi
    fi

    if ip link show usque0 >/dev/null 2>&1 || systemctl is-active --quiet bobarev-usque-tun.service 2>/dev/null; then
        if command -v tailscale &>/dev/null; then
            silent_run ufw route allow in on tailscale0 out on usque0 comment 'Tailscale to usque0 MASQUE'
            silent_run ufw route allow in on usque0 out on tailscale0 comment 'usque0 MASQUE to Tailscale'
        fi
    fi

    if ip link show ygg0 >/dev/null 2>&1 || systemctl is-active --quiet yggdrasil.service 2>/dev/null; then
        if command -v tailscale &>/dev/null; then
            silent_run ufw route allow in on tailscale0 out on ygg0 comment 'Tailscale to ygg0'
            silent_run ufw route allow in on ygg0 out on tailscale0 comment 'ygg0 to Tailscale'
        fi
        if systemctl is-enabled --quiet bobarev-ygg-net.service 2>/dev/null; then
            silent_run systemctl restart bobarev-ygg-net.service
        fi
    fi

    if [ -r /etc/bobarev-router-v2/config ]; then
        (
            # shellcheck disable=SC1091
            source /etc/bobarev-router-v2/config
            for r_lan in "${LANS[@]}"; do
                [ -z "$r_lan" ] && continue
                [ "${DHCP:-true}" = "true" ] && silent_run ufw allow in on "$r_lan" to any port 67 proto udp comment 'LAN DHCP'
                silent_run ufw allow in on "$r_lan" to any port 53 proto udp comment 'LAN DNS UDP'
                silent_run ufw allow in on "$r_lan" to any port 53 proto tcp comment 'LAN DNS TCP'
                if [ -n "${OUT:-}" ]; then
                    silent_run ufw route allow in on "$r_lan" out on "$OUT" comment "LAN $r_lan to $OUT"
                    silent_run ufw route allow in on "$OUT" out on "$r_lan" comment "$OUT to LAN $r_lan"
                fi
            done
            echo -e "${C_BLUE} Восстановлены правила UFW для локального маршрутизатора v2 (LAN: ${LANS[*]} -> ${OUT:-N/A}).${C_RESET}"
        )
    elif [ -f /etc/default/bobarev-router ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-router
        if [ -n "${ROUTER_LAN_IF:-}" ] && [ -n "${ROUTER_OUT_IF:-}" ]; then
            silent_run ufw allow in on "$ROUTER_LAN_IF" to any port 67 proto udp comment 'LAN DHCP'
            silent_run ufw allow in on "$ROUTER_LAN_IF" to any port 53 comment 'LAN DNS (UDP/TCP)'
            silent_run ufw route allow in on "$ROUTER_LAN_IF" out on "$ROUTER_OUT_IF" comment "LAN to $ROUTER_OUT_IF"
            silent_run ufw route allow in on "$ROUTER_OUT_IF" out on "$ROUTER_LAN_IF" comment "$ROUTER_OUT_IF to LAN"
            ensure_ufw_nat_rule "-A POSTROUTING -o $ROUTER_OUT_IF -j MASQUERADE"
            ensure_ufw_mangle_tcpmss
            local ks_human="выключена"
            if [ "${ROUTER_KILLSWITCH:-false}" = "true" ] && [ -n "$netdev" ] && [ "$netdev" != "$ROUTER_OUT_IF" ] && [ "$netdev" != "$ROUTER_LAN_IF" ]; then
                silent_run ufw route deny in on "$ROUTER_LAN_IF" out on "$netdev" comment 'Kill Switch'
                ks_human="включена"
            fi
            echo -e "${C_BLUE} Восстановлен профиль роутера: сеть $ROUTER_LAN_IF направлена в $ROUTER_OUT_IF (защита от утечки IP: $ks_human).${C_RESET}"
        fi
    fi

    if [ -n "$netdev" ]; then
        if prompt_yn "Запретить контейнерам Docker обходить брандмауэр из внешней сети?" "true"; then
            apply_ufw_docker_protection "$netdev"
            echo -e "${C_GREEN} Защита контейнеров Docker снаружи включена.${C_RESET}"
        fi
    fi

    if [ "$do_restrict" = true ]; then
        if ensure_tailscale_installed && is_tailscale_authenticated; then
            silent_run ufw allow 41641/udp comment 'Tailscale Direct P2P'
            silent_run ufw allow in on tailscale0 to any port "$port" proto tcp comment 'SSH via Tailscale only'
            silent_run ufw delete allow in on tailscale0
            silent_run ufw delete allow "$port"/tcp
            echo -e "${C_GREEN} Полная изоляция (Zero-Trust): открыт только порт SSH ($port/tcp) внутри закрытой сети.${C_RESET}"
        else
            silent_run ufw allow "$port"/tcp comment 'SSH Public Port'
            echo -e "${C_YELLOW} Узел Tailscale не авторизован! Во избежание потери доступа порт SSH ($port) оставлен открытым публично.${C_RESET}"
        fi
    else
        silent_run ufw allow "$port"/tcp comment 'SSH Public Port'
        echo -e "${C_GREEN} Брандмауэр настроен: порт SSH ($port) открыт публично.${C_RESET}"
    fi

    if is_naive_active; then
        silent_run ufw allow 80/tcp comment 'NaiveProxy ACME HTTP'
        silent_run ufw allow 443/tcp comment 'NaiveProxy HTTPS'
        silent_run ufw allow 443/udp comment 'NaiveProxy HTTP3 QUIC'
    fi

    # Preserve foreign NAT chains.
    :
    silent_run ufw --force enable
    silent_run ufw delete allow in on tailscale0
    if ! command -v tailscale &>/dev/null; then
        silent_run ufw delete allow 41641/udp
    fi
    silent_run ufw reload
    if [ -n "$chosen_nf_mode" ]; then
        set_tailscale_netfilter_priority "$chosen_nf_mode"
    elif [ -n "$netdev" ] && [ "$allow_routed" = true ]; then
        apply_wan_exit_nat "$netdev" "true" || true
    fi
    silent_run ufw logging off
    disable_ufw_strict_rpfilter
    if [ -x /usr/local/bin/bobarev-cascade-ru.sh ]; then
        /usr/local/bin/bobarev-cascade-ru.sh || true
    fi
    if [ -x /usr/local/sbin/bobarev-router-v2 ] && [ -f /etc/bobarev-router-v2/config ]; then
        /usr/local/sbin/bobarev-router-v2 start || true
    elif [ -x /usr/local/bin/bobarev-router-up.sh ]; then
        /usr/local/bin/bobarev-router-up.sh || true
    fi
    echo -e "${C_GREEN} Межсетевой экран (UFW) включен и активно защищает систему.${C_RESET}"
    print_network_health_summary
}

# 9. Блокировка Root
mod_lock_root() {
    local mode="${1:-}"
    if [ "$mode" = "auto" ]; then
        if prompt_yn "Заблокировать прямой доступ для суперпользователя (root)?" "true"; then
            if [ $(getent group sudo | cut -d: -f4 | tr ',' ' ' | wc -w) -gt 0 ]; then
                silent_run passwd -l root
                echo -e "${C_GREEN} Доступ для суперпользователя заблокирован.${C_RESET}"
            fi
        fi
        return 0
    fi

    echo -e "${C_CYAN} === УПРАВЛЕНИЕ СИСТЕМНЫМ ДОСТУПОМ ===${C_RESET}"
    
    local root_choice
    if ! smart_menu "Системный доступ" "Выберите желаемое действие:" 12 $WT_WIDTH 2 "root_choice" \
    "1" " Заблокировать" \
    "2" " Разблокировать"; then
        MODULE_CANCELED=true
        return 0
    fi

    case "$root_choice" in
        1)
            if [ $(getent group sudo | cut -d: -f4 | tr ',' ' ' | wc -w) -gt 0 ]; then
                silent_run passwd -l root
                echo -e "${C_GREEN} Доступ для суперпользователя заблокирован.${C_RESET}"
            else
                echo -e "${C_YELLOW} В системе нет других администраторов! Блокировка отменена для сохранения контроля.${C_RESET}"
            fi
            ;;
        2) silent_run passwd -u root; echo -e "${C_GREEN} Доступ для суперпользователя разблокирован.${C_RESET}" ;;
    esac
}
mod_lock_root_auto() { mod_lock_root "auto"; }

# 10. Tailscale (включая пункт 9 DERP и пункт 10 Каскад NaiveProxy +
# Tailscale + WARP)
ts42_wait_running() {
 local i state
 for i in {1..60}; do
  state=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null) || state=''
  [[ "$state" == Running ]] && return 0
  sleep 2
 done
 echo 'Нет Running за 120 секунд.' >&2
 return 1
}
ts42_current_exit() {
 tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(next((ip for p in (d.get("Peer") or {}).values() if p.get("ExitNode") for ip in p.get("TailscaleIPs",[]) if ":" not in ip),""))'
}
ts42_ipv4() {
 local v url
 for url in https://1.1.1.1/cdn-cgi/trace https://api.ipify.org; do
  v=$(curl -q --noproxy '*' -4 -fsS --connect-timeout 5 --max-time 12 "$url" 2>/dev/null) || continue
  if python3 - "$v" <<'TS42_IP'
import sys,ipaddress
s=sys.argv[1].strip();s=next((x[3:] for x in s.splitlines() if x.startswith('ip=')),s)
try:
 a=ipaddress.ip_address(s);assert a.version==4 and a.is_global
except (ValueError,AssertionError):sys.exit(1)
print('IPv4: '+str(a))
TS42_IP
  then return 0; fi
 done
 echo 'IPv4 не работает; автоматического переключения на WAN нет.' >&2
 return 1
}
ts42_wait_default() {
 local i
 for i in {1..30}; do
  ip -4 route show table 52 default 2>/dev/null | grep -Eq '^default dev tailscale0([[:space:]]|$)' && return 0
  sleep 2
 done
 echo 'Нет default через tailscale0 за 60 секунд.' >&2
 return 1
}
ts42_control() {
 local answer env file=/etc/systemd/system/tailscaled.service.d/90-control-443.conf backup='' state_human='Стандартный режим'
 env=$(systemctl show tailscaled --property=Environment --value 2>/dev/null || true)
 if [[ " $env " == *' TS_FORCE_NOISE_443=true '* ]]; then
  state_human='Включён (принудительный TCP 443)'
 fi
 smart_menu 'Tailscale: обход блокировок через TCP 443' "Текущий статус: $state_human

Режим TS_FORCE_NOISE_443=true переводит управляющее соединение Tailscale на порт TCP 443 (помогает при жестких блокировках DPI/ТСПУ)." 16 "${WT_WIDTH:-85}" 3 answer   ENABLE 'Включить принудительный TCP 443'   DISABLE 'Отключить (вернуть стандартный режим)'   0 '⬅ Назад' || return 0
 case "$answer" in
  ENABLE)
   [[ " $env " != *' TS_FORCE_NOISE_443=true '* ]] || { echo 'Режим TCP 443 уже включён.'; return 0; }
   nm_yes 'Включить TCP 443 и перезапустить tailscaled?' || return 0
   mkdir -p /etc/systemd/system/tailscaled.service.d || return 1
   if [[ -e "$file" ]]; then
    [[ -f "$file" && ! -L "$file" ]] || return 1
    backup=$(mktemp /root/bobarev-443.XXXXXX) || return 1
    cp -a "$file" "$backup" || return 1
   fi
   printf '[Service]
Environment="TS_FORCE_NOISE_443=true"
' > "$file" || return 1
   if [ -f /etc/default/tailscaled ]; then
       if grep -q "^FLAGS=" /etc/default/tailscaled; then
           sed -i 's/^FLAGS=.*/FLAGS="--port=443"/' /etc/default/tailscaled
       else
           echo 'FLAGS="--port=443"' >> /etc/default/tailscaled
       fi
   else
       echo 'FLAGS="--port=443"' > /etc/default/tailscaled
   fi
   if systemctl daemon-reload && systemctl restart tailscaled && ts42_wait_running; then
    echo -e "${C_GREEN} Принудительный режим TCP/UDP 443 успешно активирован (порт 443 зафиксирован в /etc/default/tailscaled).${C_RESET}"
    return 0
   fi
   if [[ -n "$backup" ]]; then cp -a "$backup" "$file" || return 1; else rm -f "$file"; fi
   systemctl daemon-reload || true; systemctl restart tailscaled || true
   return 1
   ;;
  DISABLE)
   [[ -f "$file" ]] || { echo 'Принудительный режим TCP 443 не был включён.'; return 0; }
   nm_yes 'Отключить принудительный TCP 443 и перезапустить tailscaled?' || return 0
   rm -f "$file"
   if [ -f /etc/default/tailscaled ]; then
       sed -i 's/^FLAGS="--port=443"/FLAGS=""/' /etc/default/tailscaled
   fi
   systemctl daemon-reload && systemctl restart tailscaled && ts42_wait_running
   echo -e "${C_GREEN} Возвращён стандартный режим управления Tailscale (стандартный порт 41641).${C_RESET}"
   ;;
 esac
}

ts43_router_set_exit() {
 local mode=$1 node=${2:-} wan='' gw='' tmp
 [[ -r /etc/bobarev-router-v2/config ]] || return 0
 if [[ "$mode" == wan ]]; then
  wan=$(ip -4 route show default 2>/dev/null | awk '$1=="default"{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
  [[ -n "$wan" && "$wan" != tailscale0 ]] || { echo 'Не найден WAN помимо tailscale0.'; return 1; }
  gw=$(ip -4 route show default dev "$wan" 2>/dev/null | awk '/via/{print $3;exit}')
 fi
 tmp=$(mktemp /root/bobarev-router-exit.XXXXXX) || return 1
 (
 source /etc/bobarev-router-v2/config
 if [[ "$mode" == wan ]]; then
  OUT=$wan; GATEWAY=$gw; EXIT_NODE=''
 else
  [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || exit 1
  OUT=tailscale0; GATEWAY=''; EXIT_NODE=$node
 fi
 printf 'LANS=('; printf ' %q' "${LANS[@]}"; printf ' )
'
 printf 'ADDRS=('; printf ' %q' "${ADDRS[@]}"; printf ' )
'
 printf 'STARTS=('; printf ' %q' "${STARTS[@]}"; printf ' )
'
 printf 'ENDS=('; printf ' %q' "${ENDS[@]}"; printf ' )
'
 printf 'OUT=%q
GATEWAY=%q
DHCP=%q
EXIT_NODE=%q
DHCP_OWNER=%q
' "$OUT" "$GATEWAY" "${DHCP:-false}" "$EXIT_NODE" "${DHCP_OWNER:-managed}"
 ) > "$tmp" || { rm -f "$tmp"; return 1; }
 install -m 600 "$tmp" /etc/bobarev-router-v2/config || { rm -f "$tmp"; return 1; }
 rm -f "$tmp"
 systemctl restart bobarev-router-v2.service || return 1
}

ts43_install_exit_restore() {
 local node=$1
 [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || { echo 'Нужен явный IP/hostname, не пустая строка.'; return 1; }
 install -d -m 700 /etc/bobarev-tailscale || return 1
 printf '%s
' "$node" > /etc/bobarev-tailscale/exit-node || return 1
 chmod 600 /etc/bobarev-tailscale/exit-node
 cat > /usr/local/sbin/bobarev-tailscale-exit-restore <<'TS42_RESTORE'
#!/bin/bash
set -euo pipefail
if [ -r /etc/default/bobarev-cascade ]; then
    # shellcheck disable=SC1091
    source /etc/default/bobarev-cascade || true
    if [ "${CASCADE_ROLE:-}" = "ru_entry" ] && [ -n "${EXIT_TS_IP:-}" ]; then
        exit 0
    fi
fi
[[ -r /etc/bobarev-tailscale/exit-node ]] || exit 0
read -r node < /etc/bobarev-tailscale/exit-node
[[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || exit 1
for i in {1..60}; do
 state=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null) || state=''
 [[ "$state" == Running ]] && break
 sleep 2
done
[[ "${state:-}" == Running ]] || { echo 'Control plane не готов; exit node не сбрасываем.'; exit 1; }
current=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(next((ip for p in (d.get("Peer") or {}).values() if p.get("ExitNode") for ip in p.get("TailscaleIPs",[]) if ":" not in ip),""))') || current=''
if [[ "$current" != "$node" ]]; then
 tailscale set --exit-node="$node" --exit-node-allow-lan-access=true
fi
for i in {1..30}; do
 if ip -4 route show table 52 default 2>/dev/null | grep -Eq '^default dev tailscale0([[:space:]]|$)'; then
  if ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1; then
   actual=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(next((p.get("HostName", "?") for p in (d.get("Peer") or {}).values() if p.get("ExitNode")),"не определён"))') || actual='не определён'
   echo "Настройка выхода применена: $node; peer=$actual."
   exit 0
  fi
 fi
 sleep 2
done
echo "Предупреждение: exit-node ${node} пока не отвечает по ICMP, но оставлен в приоритете (не сбрасывается)." >&2
exit 0
TS42_RESTORE
 chmod 700 /usr/local/sbin/bobarev-tailscale-exit-restore || return 1
 cat > /etc/systemd/system/bobarev-tailscale-exit-restore.service <<'TS42_UNIT'
[Unit]
Description=Restore explicitly selected Tailscale exit node
Wants=network-online.target tailscaled.service
After=network-online.target tailscaled.service
Before=bobarev-router-v2.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bobarev-tailscale-exit-restore
TimeoutStartSec=195
[Install]
WantedBy=multi-user.target
TS42_UNIT
 systemctl daemon-reload || return 1
 systemctl enable bobarev-tailscale-exit-restore.service || return 1
}

ts_smart_connect_exit_node() {
 local node='' saved='' current=''
 current=$(ts42_current_exit 2>/dev/null) || current=''
 [[ -r /etc/bobarev-tailscale/exit-node ]] && saved=$(cat /etc/bobarev-tailscale/exit-node 2>/dev/null) || saved=''
 echo -e "${C_CYAN}=== ДОСТУПНЫЕ ШЛЮЗЫ (EXIT NODES) В СЕТИ TAILSCALE ===${C_RESET}"
 tailscale exit-node list 2>/dev/null || echo "Список exit-node пуст или недоступен."
 echo ""
 tailscale exit-node suggest 2>/dev/null || true
 echo ""
 br26_input 'Введите IP или имя (hostname) удалённого шлюза из списка выше:' "${current:-$saved}" node || return 0
 [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || { echo -e "${C_RED}Некорректный адрес узла.${C_RESET}"; return 1; }
 nm_yes "Направить интернет-трафик через шлюз $node и закрепить его автозапуск при загрузке?" || return 0
 ts42_wait_running || return 1
 if [ "$(tailscale get advertise-exit-node 2>/dev/null || echo false)" = "true" ]; then
  mkdir -p /etc/default
  echo 'SAVED_ADVERTISE_EXIT="true"' > /etc/default/bobarev-tailscale-state
  tailscale set --advertise-exit-node=false --exit-node="$node" --exit-node-allow-lan-access=true || return 1
 else
  tailscale set --exit-node="$node" --exit-node-allow-lan-access=true || return 1
 fi
 if ! ts42_wait_default || ! ts42_ipv4; then
  echo -e "${C_RED}Шлюз $node не отвечает или нет выхода в интернет. Возвращаю прямой выход...${C_RESET}" >&2
  tailscale set --exit-node= 2>/dev/null || true
  return 1
 fi
 ts43_install_exit_restore "$node" || return 1
 if [[ -r /etc/bobarev-router-v2/config ]]; then
  if nm_yes "Обнаружен локальный LAN-роутер. Перевести клиентов локальной сети (LAN) тоже на выход через этот VPN-шлюз ($node)?"; then
   ts43_router_set_exit tailscale0 "$node" || return 1
  fi
 fi
 echo -e "${C_GREEN}Шлюз $node успешно подключён и закреплён при перезагрузке!${C_RESET}"
}

ts_smart_disconnect_exit_node() {
 local exit_now='' router_out=''
 exit_now=$(ts42_current_exit 2>/dev/null) || exit_now=''
 if [[ -r /etc/bobarev-router-v2/config ]]; then
  router_out=$(grep -E '^OUT=' /etc/bobarev-router-v2/config 2>/dev/null | cut -d= -f2- | tr -d '"' || true)
 fi
 nm_yes "Отключить VPN-шлюз (${exit_now:-активный}) и переключить выход в интернет напрямую через провайдера (WAN)?" || return 0
 if [[ "$router_out" == tailscale0 ]]; then
  echo "Переключение локального маршрутизатора (LAN) на прямой WAN..."
  ts43_router_set_exit wan || return 1
 fi
 systemctl disable --now bobarev-tailscale-exit-restore.service 2>/dev/null || true
 tailscale set --exit-node= 2>/dev/null || true
 if [ -f /etc/default/bobarev-tailscale-state ] && grep -q 'SAVED_ADVERTISE_EXIT="true"' /etc/default/bobarev-tailscale-state 2>/dev/null; then
  rm -f /etc/default/bobarev-tailscale-state
  if prompt_yn "Вернуть этому серверу раздачу собственного интернета (Advertise Exit-Node), которая была активна до подключения к шлюзу?" "true"; then
   tailscale set --advertise-exit-node=true 2>/dev/null || true
   echo -e "${C_GREEN} Раздача собственного интернета (Advertise Exit-Node) восстановлена.${C_RESET}"
  fi
 fi
 echo -e "${C_GREEN}VPN-шлюз отключён. Устройство работает через прямой интернет (WAN).${C_RESET}"
 ts42_ipv4 || true
}

ts_full_diagnostic() {
 local exit_now='' router_out='' router_exit='' route='' v6_ip=''
 exit_now=$(ts42_current_exit 2>/dev/null) || exit_now=''
 if [[ -r /etc/bobarev-router-v2/config ]]; then
  router_out=$(grep -E '^OUT=' /etc/bobarev-router-v2/config 2>/dev/null | cut -d= -f2- | tr -d '"' || true)
  router_exit=$(grep -E '^EXIT_NODE=' /etc/bobarev-router-v2/config 2>/dev/null | cut -d= -f2- | tr -d '"' || true)
 fi
 route=$(ip route get 1.1.1.1 2>/dev/null | head -n 1 || true)
 echo -e "${C_CYAN}=== 1. СТАТУС ШЛЮЗА И МАРШРУТИЗАЦИИ ===${C_RESET}"
 echo "Хост:                        $(hostname)"
 echo "IPv4 Forwarding:             $(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
 echo "Текущий Exit Node Tailscale: ${exit_now:-нет (прямой WAN)}"
 if [[ -n "$router_out" ]]; then
  echo "Режим LAN-роутера (OUT):     ${router_out} (EXIT_NODE: ${router_exit:-нет})"
  if [[ "$router_out" == tailscale0 && -z "$exit_now" ]]; then
   echo -e "${C_YELLOW}ВНИМАНИЕ: LAN-роутер настроен на tailscale0, но exit node сейчас не выбран!${C_RESET}"
  elif [[ "$router_out" == tailscale0 && "$exit_now" != "$router_exit" ]]; then
   echo -e "${C_YELLOW}ВНИМАНИЕ: Текущий exit node ($exit_now) отличается от сохранённого в роутере ($router_exit).${C_RESET}"
  fi
 fi
 echo "Маршрут до 1.1.1.1:          ${route:-не определён}"

 echo -e "
${C_CYAN}=== 2. ВНЕШНИЙ IP-АДРЕС НА ВЫХОДЕ ===${C_RESET}"
 ts42_ipv4 || true
 v6_ip=$(curl -q --noproxy '*' -6 -fsS --connect-timeout 4 --max-time 8 https://api6.ipify.org 2>/dev/null || true)
 [[ -n "$v6_ip" ]] && echo "IPv6: $v6_ip" || echo "IPv6: не используется / недоступен"

 echo -e "
${C_CYAN}=== 3. ПРОВЕРКА СВЯЗНОСТИ И NAT (NETCHECK) ===${C_RESET}"
 tailscale netcheck 2>/dev/null || echo "Не удалось выполнить netcheck."

 echo -e "
${C_CYAN}=== 4. РЕКОМЕНДУЕМЫЙ ВЫХОДНОЙ УЗЕЛ ===${C_RESET}"
 tailscale exit-node suggest 2>/dev/null || echo "Нет доступных рекомендаций."

 echo -e "
${C_CYAN}=== 5. АКТИВНЫЕ ПРАВИЛА NAT (POSTROUTING) ===${C_RESET}"
 iptables -t nat -S POSTROUTING 2>/dev/null || true
}

br48_dnsmasq_range() {
 local f
 for f in /etc/dnsmasq.d/*.conf /etc/dnsmasq.conf; do
  [[ -r "$f" ]] || continue
  awk '/^[[:space:]]*dhcp-range=/ {print; exit}' "$f" | head -n1 | awk -F'[=,]' '{print $2, $3}'
 done | head -n1
}

ts42_tools() {
 local c target='' port='' endpoints='' val='' sub_c=''
 while true; do
  smart_menu 'Tailscale: диагностика и управление выходом' \
    'Все основные инструменты диагностики, переключения VPN-шлюза и обхода блокировок:' \
    18 "${WT_WIDTH:-85}" 7 c \
    1 'Полная диагностика: Статус, внешний IP, Netcheck и NAT' \
    2 'Пинг узла: проверка прямого соединения Direct / DERP' \
    3 'Подключить VPN-выход: Exit Node + автозапуск' \
    4 'Отключить VPN-выход: Прямой интернет через WAN' \
    5 'Обход блокировок: принудительный TCP 443 Вкл / Выкл' \
    6 'Дополнительно: Peer Relay и Автообновления' \
    0 '⬅ Назад' || return 0
  case "$c" in
   0) return 0 ;;
   1) clear; ts_full_diagnostic ;;
   2) clear
      echo -e "${C_CYAN}=== СПИСОК УЗЛОВ В ВАШЕЙ СЕТИ TAILSCALE ===${C_RESET}"
      tailscale status 2>/dev/null || true
      echo ""
      br26_input 'Введите IP или имя узла (peer) для проверки связи:' "$target" target || continue
      [[ "$target" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] && tailscale ping --c=5 "$target" || true ;;
   3) clear; ts_smart_connect_exit_node || true ;;
   4) clear; ts_smart_disconnect_exit_node || true ;;
   5) clear; ts42_control || true ;;
   6)
      if ! smart_menu 'Дополнительные параметры Tailscale' 'Выберите настройку:' 14 "${WT_WIDTH:-85}" 3 sub_c \
        1 'Настроить UDP Peer Relay: прямой ретранслятор' \
        2 'Автообновления клиента Tailscale: Вкл / Выкл' \
        0 '⬅ Назад'; then
       continue
      fi
      case "$sub_c" in
       1)
          if ! tailscale set --help 2>&1 | grep -q -- --relay-server-port; then
           echo 'Установленная версия Tailscale не поддерживает Peer Relay.'
          else
           br26_input 'UDP-порт Peer Relay (1024..65535):' '40000' port || continue
           if [[ "$port" =~ ^[0-9]{4,5}$ ]] && ((10#$port>=1024 && 10#$port<=65535)); then
            if nm_yes "Включить Peer Relay на порту UDP $port?"; then
             tailscale set --relay-server-port="$port" || true
             if command -v ufw >/dev/null 2>&1 && nm_yes 'Открыть этот UDP-порт в брандмауэре UFW?'; then
              ufw allow "$port/udp" comment 'Tailscale Peer Relay' || true
             fi
             if nm_yes 'Задать статические внешние адреса (static endpoints)?'; then
              br26_input 'Список IP:порт через запятую (например 203.0.113.1:40000):' '' endpoints || continue
              tailscale set --relay-server-static-endpoints="$endpoints" || true
             fi
            fi
           fi
          fi ;;
       2)
          if smart_menu 'Автообновления Tailscale' 'Выберите режим автоматического обновления пакета Tailscale:' 14 "${WT_WIDTH:-85}" 2 val            true 'Включить автообновления'            false 'Выключить автообновления'; then
           tailscale set --auto-update="$val" || true
           echo -e "${C_GREEN}Настройка auto-update=$val применена.${C_RESET}"
          fi ;;
       0) continue ;;
      esac ;;
  esac
  pause_enter
 done
}

mod_tailscale() {
    local mode="${1:-}"
    DEFAULT_WAN_IF=$(get_wan_if)
    if [ "$mode" = "auto" ]; then
        if command -v tailscale &>/dev/null; then
            echo -e "${C_BLUE} Пакет Tailscale уже установлен. Применение дополнительных настроек...${C_RESET}"
            ensure_tailscale_installed || true
            enable_routing_optimizations || true
        else
            # Вопрос про Tailscale задаётся ТОЛЬКО ОДИН РАЗ за запуск мастера.
            # Если пользователь уже ответил «нет» (в модуле SSH или UFW) — не
            # спрашиваем снова.
            local ts_saved_answer=""
            ts_saved_answer=$(bobarev_answer_get TS_INSTALL 2>/dev/null || echo "")
            if [ -n "$BOBAREV_TS_DECLINED" ]; then
                echo -e "${C_BLUE} Установка Tailscale пропущена: в этом запуске вы уже ответили «нет» (вопрос про закрытую сеть).${C_RESET}"
                echo -e "${C_BLUE} Установить позже: меню → Закрытая сеть Tailscale → Авторизация и подключение узла.${C_RESET}"
                return 0
            elif [ "$ts_saved_answer" = "declined" ]; then
                echo -e "${C_BLUE} Установка Tailscale пропущена: сохранён ваш предыдущий ответ «нет» (файл /etc/default/bobarev-answers).${C_RESET}"
                echo -e "${C_BLUE} Установить позже: меню → Закрытая сеть Tailscale → Авторизация и подключение узла.${C_RESET}"
                return 0
            fi
            if prompt_yn "Установить и настроить закрытую сеть Tailscale на этом сервере?" "true"; then
                bobarev_ts_accept
                ensure_tailscale_installed || true
                enable_routing_optimizations || true
            else
                bobarev_ts_decline
                if command -v ufw &>/dev/null; then
                    silent_run ufw delete allow 41641/udp
                fi
                echo -e "${C_YELLOW} Установка Tailscale пропущена пользователем (ответ запомнен).${C_RESET}"
                return 0
            fi
        fi
        if command -v tailscale &>/dev/null; then
            if [ -f /etc/default/bobarev-netfilter ]; then
                local saved_nf=$(get_tailscale_netfilter_mode)
                set_tailscale_netfilter_priority "$saved_nf" "true"
            else
                if prompt_yn "Передать приоритет управления сетевыми правилами системе (UFW)?" "true"; then
                    set_tailscale_netfilter_priority "off"
                else
                    set_tailscale_netfilter_priority "on"
                fi
            fi
        fi
        return 0
    fi

    while true; do
        MODULE_CANCELED=false
        DEFAULT_WAN_IF=$(get_wan_if)
        local nf_cur=$(get_tailscale_netfilter_mode)

        local ts_choice
        if ! smart_menu "🔒 Закрытая сеть Tailscale" "Выберите раздел управления сетью Tailscale:" 20 $WT_WIDTH 11 "ts_choice" \
        "1" " Авторизация и подключение узла" \
        "2" " Настройка шлюза (Exit Node: раздача / подключение)" \
        "3" " Маршруты подсетей (Раздача LAN и приём маршрутов)" \
        "4" " Стелс-режим (Фильтрация входящих пакетов)" \
        "5" " Ускорение сети и фиксация MTU (MSS Clamping)" \
        "6" " Локальная веб-панель управления (порт 5252)" \
        "7" " Приоритет сетевых правил (UFW / Tailscale NAT)" \
        "8" " Личный DERP-ретранслятор и свой сервер Headscale" \
        "9" " Диагностика, обход TCP 443 и автозапуск шлюза" \
        "10" " Полный сброс настроек Tailscale" \
        "0" " ⬅ Назад"; then
            break
        fi

        if [ "$ts_choice" = "0" ]; then break; fi
        clear

        case "$ts_choice" in
            9) ts42_tools ;;
            1)
                if is_tailscale_authenticated; then
                    if prompt_yn "Узел уже находится в сети. Желаете выполнить повторную привязку?" "false"; then
                        local authkey=""
                        prompt_clean "Ключ авторизации (Оставьте пустым для входа по ссылке)" authkey
                        if [ "$MODULE_CANCELED" = true ]; then
                            MODULE_CANCELED=false
                        elif [ -n "$authkey" ]; then
                            tailscale up --authkey="$authkey" --force-reauth || true
                        else
                            echo -e "${C_BLUE} Запрос ссылки авторизации... Скопируйте ссылку ниже и подтвердите вход в браузере:${C_RESET}"
                            tailscale up --force-reauth || true
                        fi
                        if is_tailscale_authenticated; then
                            local new_ts_ip
                            new_ts_ip=$(tailscale ip -4 2>/dev/null || echo "100.x.x.x")
                            echo -e "${C_GREEN} Узел успешно авторизован в сети Tailscale (IP: $new_ts_ip).${C_RESET}"
                        fi
                    fi
                else
                    ensure_tailscale_installed || true
                fi
                pause_enter
                ;;
            2)
                local en_choice
                if smart_menu "Настройка шлюза (Exit Node)" "Выберите режим работы шлюза:" 14 $WT_WIDTH 5 "en_choice" \
                "1" " Сделать ЭТОТ сервер выходным шлюзом (раздавать интернет)" \
                "2" " Отключить раздачу интернета с этого сервера" \
                "3" " Подключиться к удаленному шлюзу (Exit Node + автозапуск)" \
                "4" " Отключиться от удаленного шлюза (Прямой интернет WAN)" \
                "0" " ⬅ Назад"; then
                    case "$en_choice" in
                        1) 
                            echo -e "${C_BLUE} Настройка сервера в качестве сетевого шлюза...${C_RESET}"
                            sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
                            disable_ufw_strict_rpfilter

                            local active_nf=$(get_tailscale_netfilter_mode)
                            [ "$active_nf" = "none" ] && active_nf="off"

                            run_tailscale_set_checked --advertise-exit-node=true || true

                            local wan_dev=$(get_wan_if)
                            if [ -n "$wan_dev" ]; then
                                apply_wan_exit_nat "$wan_dev"
                                ensure_ufw_mangle_tcpmss

                                if command -v ufw &>/dev/null; then
                                    silent_run ufw default allow routed
                                    silent_run sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
                                    for r_if in $(ip -br link show 2>/dev/null | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' | grep -vE "^(lo|${wan_dev}|docker.*|veth.*|br-.*)$" || true); do
                                        silent_run ufw route allow in on "$r_if" out on "$wan_dev" comment "Route $r_if to $wan_dev"
                                        silent_run ufw route allow in on "$wan_dev" out on "$r_if" comment "Route $wan_dev to $r_if"
                                    done
                                fi
                            fi
                            set_tailscale_netfilter_priority "$active_nf" "true"
                            disable_ufw_strict_rpfilter

                            echo -e "${C_GREEN} Сервер успешно настроен как шлюз (правила защищены от перезагрузки)!${C_RESET}"
                            print_network_health_summary
                            
                            whiptail --title " ВАЖНО: Активация в панели Tailscale" --msgbox \
"Сервер объявлен шлюзом, форвардинг и правила NAT/SNAT закреплены!\n\nОстался финальный шаг в веб-панели:\n1. Откройте: https://login.tailscale.com/admin/machines\n2. Напротив этого сервера нажмите [...] -> Edit route settings...\n3. Включите переключатель 'Use as exit node'!\n\n Если интернет через шлюз не открывается на клиентах,\nпереподключите Tailscale на клиентском устройстве." 16 $WT_WIDTH
                            pause_enter
                            ;;
                        2) 
                            silent_run tailscale set --advertise-exit-node=false
                            local wan_dev=$(get_wan_if)
                            if [ -n "$wan_dev" ] && ! ip link show tun0 >/dev/null 2>&1; then
                                iptables -t nat -D POSTROUTING -o "$wan_dev" -j MASQUERADE 2>/dev/null || true
                                local pub_ip=$(ip -4 -o addr show dev "$wan_dev" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || echo "")
                                [ -n "$pub_ip" ] && iptables -t nat -D POSTROUTING -o "$wan_dev" -j SNAT --to-source "$pub_ip" 2>/dev/null || true
                                if [ -f /etc/ufw/before.rules ]; then
                                    sed -i "/-o ${wan_dev} -j MASQUERADE/d" /etc/ufw/before.rules 2>/dev/null || true
                                    sed -i "/-o ${wan_dev} -j SNAT/d" /etc/ufw/before.rules 2>/dev/null || true
                                    silent_run ufw reload
                                fi
                            fi
                            remove_wan_exit_ipv6_nft "$wan_dev" || true
                            echo -e "${C_GREEN} Функция шлюза Tailscale отключена.${C_RESET}"
                            pause_enter
                            ;;
                        3)
                            ts_smart_connect_exit_node || true
                            pause_enter
                            ;;
                        4)
                            ts_smart_disconnect_exit_node || true
                            pause_enter
                            ;;
                    esac
                fi
                ;;
            3)
                local tr_choice
                if smart_menu "Маршруты подсетей (Subnet Router)" "Управление трансляцией и приёмом локальных подсетей:" 15 $WT_WIDTH 6 "tr_choice" \
                "1" " Включить раздачу локальной подсети (Advertise Routes)" \
                "2" " Отключить раздачу локальной подсети" \
                "3" " Разрешить приём маршрутов от других узлов (Accept Routes)" \
                "4" " Отключить приём маршрутов от других узлов (защита от петли)" \
                "5" " Диагностика Subnet Router (таблица 52 + tcpdump ICMP)" \
                "0" " ⬅ Назад"; then
                    case "$tr_choice" in
                        1)
                            local sub=$(get_interface_subnet "$DEFAULT_WAN_IF")
                            local r_input=""
                            MODULE_CANCELED=false
                            prompt_default "Сетевой диапазон для трансляции:" "${sub}.0/24" r_input
                            if [ "$MODULE_CANCELED" = false ] && [ -n "$r_input" ]; then
                                if [[ "$r_input" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.0/24$ ]]; then
                                    local r_prefix="${BASH_REMATCH[1]}"
                                    local dev_cnt="" prio_choice=""
                                    if smart_menu "Устройства в домашней сети" "Сколько устройств одновременно анонсируют ${r_prefix}.0/24?" 15 $WT_WIDTH 5 "dev_cnt" \
                                    "1" " 1 устройство (только этот сервер — обычный /24)" \
                                    "2" " 2 устройства (иерархия /25 -> /24)" \
                                    "3" " 3 устройства (иерархия /26 -> /25 -> /24)" \
                                    "4" " 4 устройства (иерархия /27 -> /26 -> /25 -> /24)" \
                                    "0" " ⬅ Отмена"; then
                                        if [ "$dev_cnt" = "0" ]; then
                                            MODULE_CANCELED=true
                                        elif [ "$dev_cnt" -ge 2 ] 2>/dev/null; then
                                            local max_cidr=$((24 + dev_cnt - 1))
                                            local prio_opts=()
                                            local p=1
                                            while (( p <= dev_cnt )); do
                                                local p_cidr=$((max_cidr - p + 1))
                                                local p_cnt=$((1 << (p_cidr - 24)))
                                                local p_lbl=""
                                                if (( p == 1 )); then
                                                    p_lbl=" Приоритет 1 (Основной — /${p_cidr}, ${p_cnt} подсет.)"
                                                elif (( p == dev_cnt )); then
                                                    p_lbl=" Приоритет ${p} (Последний резерв — /24)"
                                                else
                                                    p_lbl=" Приоритет ${p} (Резерв $((p - 1)) — /${p_cidr}, ${p_cnt} подсет.)"
                                                fi
                                                prio_opts+=("$p" "$p_lbl")
                                                p=$((p + 1))
                                            done
                                            prio_opts+=("0" " ⬅ Отмена")
                                            if smart_menu "Приоритет этого устройства" "Роль этого сервера для ${r_prefix}.0/24 (Longest Prefix Match):" 15 $WT_WIDTH $((dev_cnt + 1)) "prio_choice" "${prio_opts[@]}"; then
                                                if [ "$prio_choice" = "0" ]; then
                                                    MODULE_CANCELED=true
                                                else
                                                    local chosen_cidr=$((max_cidr - prio_choice + 1))
                                                    r_input=$(calc_tailscale_lpm_routes "$r_prefix" "$chosen_cidr")
                                                    echo -e "${C_CYAN} Приоритет ${prio_choice} из ${dev_cnt} (/${chosen_cidr}): ${r_input}${C_RESET}"
                                                fi
                                            else
                                                MODULE_CANCELED=true
                                            fi
                                        fi
                                    else
                                        MODULE_CANCELED=true
                                    fi
                                fi
                            fi
                            if [ "$MODULE_CANCELED" = false ] && [ -n "$r_input" ]; then
                                local acc_flag=""
                                if prompt_yn "Отключить прием чужих маршрутов (--accept-routes=false), чтобы избежать петли маршрутизации (Routing Loop)?" "true"; then
                                    acc_flag="--accept-routes=false"
                                fi
                                sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
                                sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
                                disable_ufw_strict_rpfilter
                                ensure_tailscale_cgnat_rule
                                silent_run tailscale set --advertise-routes="$r_input" --snat-subnet-routes=true $acc_flag
                                if command -v ufw &>/dev/null; then
                                    silent_run ufw route allow in on tailscale0 comment "Tailscale subnet in"
                                    silent_run ufw route allow out on tailscale0 comment "Tailscale subnet out"
                                    if LC_ALL=C ufw status | grep -qw "active"; then
                                        silent_run ufw reload
                                        ensure_tailscale_nat_jumps
                                    fi
                                else
                                    iptables -C FORWARD -i tailscale0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i tailscale0 -j ACCEPT 2>/dev/null || true
                                    iptables -C FORWARD -o tailscale0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -o tailscale0 -j ACCEPT 2>/dev/null || true
                                fi
                                if iptables -L DOCKER-USER -n >/dev/null 2>&1; then
                                    iptables -C DOCKER-USER -i tailscale0 -j RETURN 2>/dev/null || iptables -I DOCKER-USER 1 -i tailscale0 -j RETURN 2>/dev/null || true
                                    iptables -C DOCKER-USER -o tailscale0 -j RETURN 2>/dev/null || iptables -I DOCKER-USER 1 -o tailscale0 -j RETURN 2>/dev/null || true
                                fi
                                echo -e "${C_GREEN} Диапазон ($r_input) транслируется с активным SNAT и транзитом для tailscale0.${C_RESET}"
                                [ -n "$acc_flag" ] && echo -e "${C_BLUE} Прием чужих маршрутов отключен (--accept-routes=false) для защиты от петли.${C_RESET}"
                                echo -e "${C_YELLOW} Не забудьте одобрить маршруты ($r_input) в админке Tailscale: Machines -> Edit route settings!${C_RESET}"
                            fi
                            pause_enter
                            ;;
                        2)
                            silent_run tailscale set --advertise-routes=""
                            echo -e "${C_GREEN} Трансляция локальных сетей успешно отключена.${C_RESET}"
                            pause_enter
                            ;;
                        3)
                            silent_run tailscale set --accept-routes=true
                            echo -e "${C_GREEN} Принятие маршрутов от других устройств включено.${C_RESET}"
                            pause_enter
                            ;;
                        4)
                            silent_run tailscale set --accept-routes=false
                            echo -e "${C_BLUE} Принятие маршрутов отключено.${C_RESET}"
                            pause_enter
                            ;;
                        5)
                            echo -e "${C_CYAN} === ДИАГНОСТИКА SUBNET ROUTER ===${C_RESET}"
                            echo -e "${C_BLUE} Текущие флаги Tailscale:${C_RESET}"
                            echo "   advertise-routes: $(tailscale get advertise-routes 2>/dev/null || echo 'n/a')"
                            echo "   accept-routes:    $(tailscale get accept-routes 2>/dev/null || echo 'n/a')"
                            echo "   snat-subnet:      $(tailscale get snat-subnet-routes 2>/dev/null || echo 'n/a')"
                            echo -e "${C_BLUE} Проверка петли в таблице 52 (локальные подсети через tailscale0):${C_RESET}"
                            local t52_lan
                            t52_lan=$(ip route show table 52 2>/dev/null | grep -E "^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)" || true)
                            if [ -n "$t52_lan" ]; then
                                echo -e "${C_RED} Обнаружены маршруты LAN в таблице 52 (возможна петля при --accept-routes=true):${C_RESET}"
                                echo "$t52_lan"
                            else
                                echo -e "${C_GREEN} Петли в таблице 52 не обнаружено.${C_RESET}"
                            fi
                            if command -v tcpdump &>/dev/null && prompt_yn "Запустить перехват ICMP (tcpdump -i any icmp -n) на 15 секунд для проверки пинга с iPhone?" "false"; then
                                echo -e "${C_YELLOW} Пингуйте внутренний IP роутера с iPhone (через сотовую сеть)...${C_RESET}"
                                timeout 15 tcpdump -i any icmp -n 2>/dev/null || true
                            fi
                            pause_enter
                            ;;
                    esac
                fi
                ;;
            4)
                if prompt_yn "Включить скрытый режим работы (отбрасывание нежелательного входящего трафика)?" "true"; then
                    silent_run tailscale set --stateful-filtering=true; echo -e "${C_GREEN} Скрытый режим работы активирован.${C_RESET}"
                else
                    silent_run tailscale set --stateful-filtering=false; echo -e "${C_BLUE} Скрытый режим отключен.${C_RESET}"
                fi
                pause_enter
                ;;
            5)
                if prompt_yn "Активировать аппаратное ускорение и нативную фиксацию MTU (MSS Clamping)?" "true"; then enable_routing_optimizations; fi
                pause_enter
                ;;
            6)
                if prompt_yn "Включить встроенную панель управления в браузере (порт 5252/tcp)?" "true"; then
                    silent_run tailscale set --webclient=true
                    if command -v ufw &>/dev/null; then
                        silent_run ufw allow in on tailscale0 to any port 5252 proto tcp comment 'Tailscale Web UI'
                    fi
                    local ts_ip_now=$(tailscale ip -4 2>/dev/null | head -n 1 || echo "100.x.x.x")
                    echo -e "${C_GREEN} Веб-интерфейс запущен, порт 5252/tcp открыт в UFW.${C_RESET}"
                    echo -e "${C_BLUE} Адрес панели: http://${ts_ip_now}:5252${C_RESET}"
                else
                    silent_run tailscale set --webclient=false
                    if command -v ufw &>/dev/null; then
                        silent_run ufw delete allow in on tailscale0 to any port 5252 proto tcp
                    fi
                    echo -e "${C_BLUE} Панель управления остановлена, порт 5252/tcp закрыт в UFW.${C_RESET}"
                fi
                pause_enter
                ;;
            7)
                local nf_choice
                if smart_menu "Приоритет сетевых правил" "Действие:" 13 $WT_WIDTH 4 "nf_choice" \
                "1" " Приоритет брандмауэра UFW (системный режим)" \
                "2" " Приоритет Tailscale (встроенный авто-режим)" \
                "3" " Выбрать интерфейсы для сквозного транзита" \
                "4" " Очистить дубликаты NAT и перезагрузить UFW"; then
                    case "$nf_choice" in
                        1) set_tailscale_netfilter_priority "off" ;;
                        2) set_tailscale_netfilter_priority "on" ;;
                        3)
                            local wan_dev=$(get_wan_if)
                            if [ -n "$wan_dev" ]; then
                                select_and_apply_routed_interfaces "$wan_dev"
                                flush_and_reload_nat
                                echo -e "${C_GREEN} Правила сквозного транзита для выбранных интерфейсов обновлены.${C_RESET}"
                            fi
                            ;;
                        4)
                            flush_and_reload_nat
                            [ "$(get_tailscale_netfilter_mode)" = "off" ] && clean_tailscale_iptables_chains
                            echo -e "${C_GREEN} Таблица NAT очищена от дубликатов, правила UFW перезагружены.${C_RESET}"
                            ;;
                    esac
                    print_network_health_summary
                    pause_enter
                fi
                ;;
            8)
                manage_derp_and_headscale
                ;;
            10)
                if prompt_yn "Полностью сбросить все сетевые параметры к заводским значениям?" "false"; then
                    systemctl disable --now bobarev-tailscale-exit-restore.service 2>/dev/null || true
                    remove_wan_exit_ipv6_nft "$(get_wan_if)" || true
                    tailscale up --reset 2>&1 | grep -v "accept-routes" || true
                    rm -f /etc/default/bobarev-netfilter /etc/default/bobarev-tailscale-state 2>/dev/null || true
                    if command -v ufw &>/dev/null; then
                        silent_run ufw delete allow in on tailscale0 to any port 5252 proto tcp
                    fi
                    if prompt_yn "Выйти из текущего аккаунта Tailscale (tailscale logout) для полной перепривязки узла?" "true"; then
                        tailscale logout 2>/dev/null || true
                        echo -e "${C_GREEN} Выход из аккаунта выполнен. Для новой авторизации выберите пункт 1.${C_RESET}"
                    else
                        echo -e "${C_GREEN} Сетевые параметры очищены (привязка к аккаунту сохранена).${C_RESET}"
                    fi
                fi
                pause_enter
                ;;
        esac
    done
}
mod_tailscale_auto() { mod_tailscale "auto"; }

# 11. Управление логированием (Интерактивный менеджер)
mod_logging_manager() {
    echo -e "${C_CYAN} === УПРАВЛЕНИЕ СИСТЕМНЫМИ ЖУРНАЛАМИ ===${C_RESET}"
    
    local cur_usage="N/A"
    if command -v journalctl &>/dev/null; then
        cur_usage=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[[:space:]]*[KMGTBkmgtb]+' | head -n 1 || echo "N/A")
        [ -z "$cur_usage" ] && cur_usage="N/A"
    fi
    
    local cur_mode="Стандартный"
    if [ -f /etc/systemd/system/clean-logs-boot.service ] || [ -f /usr/local/bin/disable-logging.sh ]; then
        cur_mode=" Отключены (Stealth)"
    elif grep -qE "^\s*SystemMaxUse=" /etc/systemd/journald.conf 2>/dev/null; then
        local cur_lim=$(grep -E "^\s*SystemMaxUse=" /etc/systemd/journald.conf 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)
        cur_mode=" Ограничены (${cur_lim})"
    fi
    
    local msg="\nТекущее состояние журналов:
   Занято на диске: $cur_usage
   Текущий режим:   $cur_mode

Выберите желаемое действие:"
    
    local log_choice=""
    if ! smart_menu "Управление системными журналами" "$msg" 16 $WT_WIDTH 4 "log_choice" \
    "1" " Ограничить размер (100 МБ, 1 месяц)" \
    "2" " Задать собственный лимит размера" \
    "3" " Отключить ведение логов (Stealth)" \
    "0" " Вернуться назад" || [ "$log_choice" = "0" ] || [ -z "$log_choice" ]; then
        MODULE_CANCELED=true
        return 0
    fi
    
    backup_file "/etc/systemd/journald.conf"
    
    if [ "$log_choice" = "1" ] || [ "$log_choice" = "2" ]; then
        local log_size="100M"
        if [ "$log_choice" = "2" ]; then
            prompt_default "Введите максимальный размер логов (например: 50M, 200M, 1G):" "100M" log_size
            [ "$MODULE_CANCELED" = true ] && return 0
        fi
        
        echo -e "${C_BLUE} Применение лимита журналов ($log_size)...${C_RESET}"
        silent_run sed -i -E '/^\s*#?\s*(\[Journal\]|Storage=|ForwardToSyslog=|ForwardToKMsg=|ForwardToConsole=|ForwardToWall=|SystemMaxUse=|MaxRetentionSec=)/d' /etc/systemd/journald.conf
        cat << CONF >> /etc/systemd/journald.conf
[Journal]
SystemMaxUse=$log_size
MaxRetentionSec=1month
CONF
        
        silent_run systemctl restart systemd-journald
        silent_run systemctl disable clean-logs-boot.service 2>/dev/null || true
        rm -f /usr/local/bin/disable-logging.sh /etc/systemd/system/clean-logs-boot.service
        silent_run systemctl daemon-reload
        
        journalctl --vacuum-size="$log_size" >/dev/null 2>&1 || true
        local new_usage=$(journalctl --disk-usage 2>/dev/null || echo "")
        
        echo -e "${C_GREEN} Системные журналы успешно ограничены объемом $log_size (хранение до 1 месяца).${C_RESET}"
        [ -n "$new_usage" ] && echo -e "   ${C_BLUE}$new_usage${C_RESET}"
    
    elif [ "$log_choice" = "3" ]; then
        echo -e "${C_BLUE} Включение режима Stealth и отключение системных журналов...${C_RESET}"
        cat << 'DISABLE_LOGS_EOF' > /usr/local/bin/disable-logging.sh
#!/bin/bash
set -euo pipefail
sed -i -E '/^\s*#?\s*(\[Journal\]|Storage=|ForwardToSyslog=|ForwardToKMsg=|ForwardToConsole=|ForwardToWall=|SystemMaxUse=|MaxRetentionSec=)/d' /etc/systemd/journald.conf
cat << 'CONF' >> /etc/systemd/journald.conf
[Journal]
Storage=none
ForwardToSyslog=no
ForwardToKMsg=no
ForwardToConsole=no
ForwardToWall=no
CONF

journalctl --rotate 2>/dev/null || true
journalctl --vacuum-time=1s 2>/dev/null || true
systemctl restart systemd-journald

for svc in rsyslog auditd armbian-hardware-monitor; do
  if systemctl list-unit-files | grep -q "^${svc}.service"; then
    systemctl stop "$svc" 2>/dev/null || true
    systemctl disable "$svc" 2>/dev/null || true
    systemctl mask "$svc" 2>/dev/null || true
  fi
done
[ -x "$(command -v auditctl)" ] && auditctl -e 0 2>/dev/null || true
[ -x "$(command -v warp-cli)" ] && warp-cli log disable 2>/dev/null || true
[ -x "$(command -v ufw)" ] && ufw logging off >/dev/null 2>&1 || true

mkdir -p /etc/apt/apt.conf.d
cat << 'APT_CLEAN_EOF' > /etc/apt/apt.conf.d/99clean-logs
DPkg::Post-Invoke {"truncate -s 0 /var/log/dpkg.log /var/log/alternatives.log /var/log/apt/*.log 2>/dev/null || true";};
APT_CLEAN_EOF

find /var/log -type f \( -name "*.log*" -o -name "syslog*" -o -name "auth.log*" -o -name "kern.log*" -o -name "ufw.log*" -o -name "dpkg*" -o -name "wtmp*" -o -name "btmp*" -o -name "lastlog*" \) -exec truncate -s 0 {} + 2>/dev/null || true
find /var/log -type f \( -name "*.[0-9]" -o -name "*.gz" \) -delete 2>/dev/null || true
rm -rf /var/log/journal /run/log/journal 2>/dev/null || true
journalctl --vacuum-size=1M 2>/dev/null || true
DISABLE_LOGS_EOF

        chmod +x /usr/local/bin/disable-logging.sh

        tee /etc/systemd/system/clean-logs-boot.service > /dev/null << 'BOOT_CLEAN_SVC_EOF'
[Unit]
Description=Automated System Log Cleanup on Boot
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/disable-logging.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
BOOT_CLEAN_SVC_EOF

        silent_run systemctl daemon-reload
        silent_run systemctl enable clean-logs-boot.service
        /usr/local/bin/disable-logging.sh
        echo -e "${C_GREEN} Полное отключение системного журналирования успешно активировано (режим Stealth).${C_RESET}"
        echo -e "   ${C_BLUE}Служба journald переведена в режим Storage=none${C_RESET}"
        echo -e "   ${C_BLUE}Службы rsyslog/auditd отключены, логи очищены${C_RESET}"
    fi
}
mod_logging_manager_auto() {
    silent_run sed -i -E '/^\s*#?\s*(\[Journal\]|Storage=|ForwardToSyslog=|ForwardToKMsg=|ForwardToConsole=|ForwardToWall=|SystemMaxUse=|MaxRetentionSec=)/d' /etc/systemd/journald.conf
    cat << 'CONF' >> /etc/systemd/journald.conf
[Journal]
SystemMaxUse=100M
MaxRetentionSec=1month
CONF
    silent_run systemctl restart systemd-journald
}

# 12. Оптимизация RAM / Flash (с префиксом 99-zzz-)
mod_ram_flash_opt() {
    echo -e "${C_CYAN} === ОПТИМИЗАЦИЯ ПАМЯТИ И НАКОПИТЕЛЕЙ ===${C_RESET}"
    backup_file "/etc/fstab"

    local target_swappiness=1
    local target_page_cluster=3
    if swapon --show 2>/dev/null | grep -q "zram"; then
        target_swappiness=100
        target_page_cluster=0
        echo -e "${C_BLUE} Обнаружен активный zRAM: установлен vm.swappiness=100 и page-cluster=0 для сжатия в ОЗУ.${C_RESET}"
    fi

    mkdir -p /etc/sysctl.d
    rm -f /etc/sysctl.d/99-ram-opt.conf 2>/dev/null || true
    cat << EOF > /etc/sysctl.d/99-zzz-ram-opt.conf
vm.swappiness=$target_swappiness
vm.page-cluster=$target_page_cluster
vm.vfs_cache_pressure=50
vm.dirty_writeback_centisecs=1500
vm.dirty_background_ratio=5
vm.dirty_ratio=10
kernel.dmesg_restrict=1
EOF
    sysctl --system > /dev/null 2>&1 || true

    local root_fs=$(df -T / 2>/dev/null | awk 'NR==2 {print $2}' || echo "unknown")
    if [ "$root_fs" = "ext3" ] || [ "$root_fs" = "ext4" ]; then
        awk '
        BEGIN { OFS="\t" }
        !/^#/ && $2 == "/" {
            if ($4 !~ /(^|,)noatime(,|$)/) $4 = $4 ",noatime"
            if ($4 !~ /(^|,)commit=120(,|$)/) $4 = $4 ",commit=120"
        }
        { print }' /etc/fstab > /tmp/fstab.tmp && cat /tmp/fstab.tmp > /etc/fstab && rm -f /tmp/fstab.tmp

        local root_dev=$(df / 2>/dev/null | awk 'NR==2 {print $1}' || echo "")
        if [ -n "$root_dev" ] && command -v tune2fs >/dev/null 2>&1; then
            silent_run tune2fs -E mount_opts=commit=120 "$root_dev"
        fi
        silent_run mount -o remount,noatime,commit=120 /
        echo -e "${C_GREEN} Настройки noatime и commit=120 успешно применены (ФС: $root_fs).${C_RESET}"
    else
        awk '
        BEGIN { OFS="\t" }
        !/^#/ && $2 == "/" {
            if ($4 !~ /(^|,)noatime(,|$)/) $4 = $4 ",noatime"
        }
        { print }' /etc/fstab > /tmp/fstab.tmp && cat /tmp/fstab.tmp > /etc/fstab && rm -f /tmp/fstab.tmp
        silent_run mount -o remount,noatime /
        echo -e "${C_YELLOW} Файловая система '$root_fs' не поддерживает commit=120. Применен только noatime.${C_RESET}"
    fi

    for dev_sched in /sys/block/sd*/queue/scheduler /sys/block/mmcblk*/queue/scheduler; do
        if [ -f "$dev_sched" ]; then echo "mq-deadline" > "$dev_sched" 2>/dev/null || true; fi
    done
    for nvme_sched in /sys/block/nvme*/queue/scheduler; do
        if [ -f "$nvme_sched" ]; then echo "none" > "$nvme_sched" 2>/dev/null || true; fi
    done

    mkdir -p /etc/udev/rules.d
    cat << 'UDEV_EOF' > /etc/udev/rules.d/60-ioscheduler.rules
ACTION=="add|change", KERNEL=="sd[a-z]|mmcblk[0-9]*", ATTR{queue/scheduler}="mq-deadline"
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none"
UDEV_EOF
    silent_run udevadm control --reload-rules

    local mem_mb=0 has_mmc=false
    mem_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    if ls /sys/block/mmcblk* >/dev/null 2>&1; then
        has_mmc=true
    fi

    # /var/tmp по стандарту должен оставаться на диске (tmpfs 15% на 1 ГБ RAM срывает update-initramfs)
    if grep -q -E '^[[:space:]]*tmpfs[[:space:]]+/var/tmp[[:space:]]' /etc/fstab 2>/dev/null; then
        sed -i 's|^[[:space:]]*tmpfs[[:space:]]\+/var/tmp[[:space:]]|# tmpfs /var/tmp |' /etc/fstab
        silent_run systemctl daemon-reload
        if mountpoint -q /var/tmp 2>/dev/null; then
            umount /var/tmp 2>/dev/null || umount -l /var/tmp 2>/dev/null || true
            chmod 1777 /var/tmp 2>/dev/null || true
        fi
        echo -e "${C_YELLOW} ↺ /var/tmp возвращён из tmpfs на диск (защита от сбоев обновления ядра/initramfs).${C_RESET}"
    fi

    # /tmp в tmpfs добавляем только на SD/eMMC-устройствах (NanoPi/SBC) или при RAM >= ~2 ГБ
    if [ "$has_mmc" = "true" ] || [ "$mem_mb" -ge 1800 ]; then
        if ! grep -q -E '^[[:space:]]*[^#].*[[:space:]]/tmp[[:space:]]' /etc/fstab 2>/dev/null; then
            mkdir -p /tmp
            echo "tmpfs /tmp tmpfs defaults,noatime,nosuid,nodev,size=25% 0 0" >> /etc/fstab
            echo -e "${C_GREEN} ✔ /tmp вынесен в tmpfs (size=25%).${C_RESET}"
        fi
    else
        echo -e "${C_BLUE} ℹ RAM ${mem_mb} МБ (<1800 МБ, не SD/eMMC) — /tmp оставлен на диске без урезания памяти.${C_RESET}"
    fi

    # На SD/eMMC переводим journald-логи в память (volatile), чтобы не изнашивать флешку
    if [ "$has_mmc" = "true" ] && command -v systemctl >/dev/null 2>&1; then
        mkdir -p /etc/systemd/journald.conf.d
        cat << 'JRN_EOF' > /etc/systemd/journald.conf.d/99-bobarev-volatile.conf
[Journal]
Storage=volatile
RuntimeMaxUse=32M
JRN_EOF
        silent_run systemctl restart systemd-journald
        echo -e "${C_GREEN} ✔ Обнаружен SD/eMMC (mmcblk): journald-логи переведены в RAM (Storage=volatile, лимит 32M).${C_RESET}"
    fi

    silent_run systemctl daemon-reload
    silent_run mount -a
}

# 13. Менеджер Swap
mod_swap_manager() {
    local swap_choice
    if ! smart_menu "Файл подкачки (Swap)" "Управление виртуальной памятью:" 12 $WT_WIDTH 3 "swap_choice" \
    "1" " Создать базовый объем (2 ГБ)" \
    "2" " Указать собственный объем" \
    "3" " Полностью отключить файл подкачки" || [ "$swap_choice" = "0" ]; then
        MODULE_CANCELED=true
        return 0
    fi

    clear
    case "$swap_choice" in
        1|2)
            local swap_size="2G"
            if [ "$swap_choice" = "2" ]; then
                prompt_default "Желаемый объем памяти (например: 2G, 4G, 1024M):" "4G" swap_size
                [ "$MODULE_CANCELED" = true ] && return 0
                if [[ ! "$swap_size" =~ ^[0-9]+[GgMm]$ ]]; then
                    echo -e "${C_RED} Ошибка: Неверный формат объема. Используйте G или M (например, 2G или 2048M).${C_RESET}"
                    pause_enter
                    return 1
                fi
            fi
            silent_run swapoff /swap.img 2>/dev/null
            silent_run swapoff /swapfile 2>/dev/null
            rm -f /swap.img /swapfile

            local root_fs=$(df -T / 2>/dev/null | awk 'NR==2 {print $2}' || echo "unknown")
            if [ "$root_fs" = "btrfs" ] && command -v btrfs &>/dev/null; then
                btrfs filesystem mkswapfile --size "$swap_size" /swapfile
            else
                if ! fallocate -l "$swap_size" /swapfile 2>/dev/null; then
                    local num="${swap_size%[GgMm]}"
                    local unit="${swap_size: -1}"
                    case "$unit" in
                        [Gg]) num=$((num * 1024)) ;;
                        [Mm]) ;;
                        *) num=2048 ;;
                    esac
                    dd if=/dev/zero of=/swapfile bs=1M count="$num" status=progress
                fi
                chmod 600 /swapfile
                mkswap /swapfile
            fi

            swapon /swapfile
            sed -i '/[[:space:]]swap[[:space:]]/d' /etc/fstab
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
            echo -e "${C_GREEN} Файл подкачки размером $swap_size успешно инициализирован!${C_RESET}"
            ;;
        3)
            silent_run swapoff /swapfile 2>/dev/null
            silent_run swapoff /swap.img 2>/dev/null
            sed -i '/[[:space:]]swap[[:space:]]/d' /etc/fstab
            rm -f /swapfile /swap.img
            echo -e "${C_GREEN} Дисковый файл подкачки отключен.${C_RESET}"
            ;;
    esac
}

# 14. Системные утилиты и режим процессора
mod_desktop_apps() {
    echo -e "${C_CYAN} === СИСТЕМНЫЕ УТИЛИТЫ И РЕЖИМ ПРОЦЕССОРА ===${C_RESET}"

    local gov_choice
    if smart_menu "Управление питанием процессора" "\nВыберите желаемый режим работы:\n\nТекущий режим напрямую влияет на скорость\nработы, нагрев и энергопотребление." 17 $WT_WIDTH 4 "gov_choice" \
    "1" " Performance (Максимальный)" \
    "2" " Ondemand / Schedutil (Сбалансированный)" \
    "3" " Powersave (Эко-режим)" \
    "0" " Без изменений" && [ "$gov_choice" != "0" ]; then
        local selected_gov="ondemand"
        local gov_name="Сбалансированный"
        local avail_govs=""
        [ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors ] && avail_govs=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || echo "")

        case "$gov_choice" in
            1) selected_gov="performance"; gov_name="Максимальный (Performance)" ;;
            2)
                if echo "$avail_govs" | grep -qw "ondemand"; then
                    selected_gov="ondemand"; gov_name="Сбалансированный (Ondemand)"
                elif echo "$avail_govs" | grep -qw "schedutil"; then
                    selected_gov="schedutil"; gov_name="Сбалансированный (Schedutil)"
                else
                    selected_gov="powersave"; gov_name="Динамический P-State (Powersave)"
                fi
                ;;
            3) selected_gov="powersave"; gov_name="Эко-режим (Powersave)" ;;
        esac

        echo -e "${C_BLUE} Установка режима процессора: $gov_name...${C_RESET}"
        export DEBIAN_FRONTEND=noninteractive
        silent_run apt-get update
        silent_run apt-get install -yq cpufrequtils
        
        echo "GOVERNOR=$selected_gov" > /etc/default/cpufrequtils
        silent_run systemctl restart cpufrequtils 2>/dev/null || true
        
        for cpu in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
            [ -f "$cpu" ] && echo "$selected_gov" > "$cpu" 2>/dev/null || true
        done
        echo -e "${C_GREEN} Режим процессора успешно изменен на $gov_name.${C_RESET}"
    else
        echo -e "${C_YELLOW} Настройка режима процессора пропущена.${C_RESET}"
    fi

    if whiptail --title "Графическое окружение" --yesno "\nУстановить трей-апплеты (сеть, звук, bluetooth, батарея) и добавить их в автозапуск?\n\n(Имеет смысл только для систем с графическим рабочим столом)." 13 $WT_WIDTH; then
        echo -e "${C_BLUE} Установка утилит для графического интерфейса...${C_RESET}"
        export DEBIAN_FRONTEND=noninteractive
        silent_run apt-get update
        silent_run apt-get install -yq network-manager-gnome pasystray blueman cbatticon

        local target_user=$(get_active_user)
        local target_home=$(getent passwd "$target_user" | cut -d: -f6)
        [ -z "$target_home" ] && target_home="/home/$target_user"

        local autostart_dir="$target_home/.config/autostart"
        mkdir -p "$autostart_dir"

        cat <<EOF > "$autostart_dir/nm-applet.desktop"
[Desktop Entry]
Type=Application
Name=Network Manager
Exec=nm-applet
X-GNOME-Autostart-enabled=true
EOF
        cat <<EOF > "$autostart_dir/pasystray.desktop"
[Desktop Entry]
Type=Application
Name=PulseAudio Tray
Exec=pasystray
X-GNOME-Autostart-enabled=true
EOF
        cat <<EOF > "$autostart_dir/blueman.desktop"
[Desktop Entry]
Type=Application
Name=Bluetooth Manager
Exec=blueman-applet
X-GNOME-Autostart-enabled=true
EOF
        cat <<EOF > "$autostart_dir/cbatticon.desktop"
[Desktop Entry]
Type=Application
Name=Battery Icon
Exec=cbatticon
X-GNOME-Autostart-enabled=true
EOF

        silent_run chown -R "$target_user:$target_user" "$target_home/.config"
        echo -e "${C_GREEN} Инструменты графического окружения добавлены в автозапуск для $target_user.${C_RESET}"
    else
        echo -e "${C_YELLOW} Установка графических утилит пропущена.${C_RESET}"
    fi
}

# 15. Универсальный программный сброс HDMI (DRM/KMS EDID + X11 xrandr)
write_universal_hdmi_reset_script() {
    cat << 'HDMI_EOF' > /usr/local/bin/reset-hdmi.sh
#!/bin/bash
# Универсальный сброс HDMI: уровень ядра DRM/KMS (EDID) + X11 (xrandr)
set +e

# 1. Уровень ядра (DRM/KMS): работает в консоли, Wayland, X11, на мини-ПК и Raspberry Pi
shopt -s nullglob
drm_statuses=(/sys/class/drm/card*-HDMI-A-*/status)
shopt -u nullglob

if [ "${#drm_statuses[@]}" -gt 0 ]; then
    for st in "${drm_statuses[@]}"; do
        [ -w "$st" ] && echo off > "$st" 2>/dev/null || true
    done
    sleep 2
    for st in "${drm_statuses[@]}"; do
        [ -w "$st" ] && echo detect > "$st" 2>/dev/null || true
    done
fi

# 2. Уровень X11 (xrandr): если активна графическая сессия X11 / LightDM
if command -v xrandr >/dev/null 2>&1 && [ -n "${DISPLAY:-}" ]; then
    HDMI_OUTPUT=$(xrandr 2>/dev/null | grep -E "^HDMI-[0-9A-Z-]+ connected" | awk '{print $1}' | head -n 1 || true)
    if [ -n "$HDMI_OUTPUT" ]; then
        sleep 1
        xrandr --output "$HDMI_OUTPUT" --off 2>/dev/null || true
        sleep 1
        xrandr --output "$HDMI_OUTPUT" --auto 2>/dev/null || true
    fi
fi
exit 0
HDMI_EOF
    chmod +x /usr/local/bin/reset-hdmi.sh
}

mod_hdmi_reset() {
    echo -e "${C_CYAN} === УНИВЕРСАЛЬНЫЙ СБРОС ВИДЕОВЫХОДА HDMI (DRM/EDID + X11) ===${C_RESET}"
    local h_choice=""
    if ! smart_menu "Сброс видеовыхода HDMI (для всех систем)" "
Выберите действие для /sys/class/drm (EDID) и X11 (xrandr):" 16 "$WT_WIDTH" 4 "h_choice"         "1" " Сбросить HDMI прямо сейчас (off -> 2с -> detect + xrandr)"         "2" " Настроить автосброс при старте (systemd + LightDM при наличии)"         "3" " Выполнить сейчас И включить автосброс при старте"         "4" " Отключить автосброс HDMI (удалить systemd-сервис и хук LightDM)"; then
        return 0
    fi

    if [ "$h_choice" = "4" ]; then
        systemctl disable --now bobarev-hdmi-reset.service >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/bobarev-hdmi-reset.service /usr/local/bin/reset-hdmi.sh
        systemctl daemon-reload >/dev/null 2>&1 || true
        if [ -f /etc/lightdm/lightdm.conf ]; then
            sed -i '\|display-setup-script=/usr/local/bin/reset-hdmi.sh|d' /etc/lightdm/lightdm.conf 2>/dev/null || true
        fi
        echo -e "${C_GREEN} ✔ Автосброс HDMI отключён и удалён.${C_RESET}"
        return 0
    fi

    write_universal_hdmi_reset_script

    if [ "$h_choice" = "1" ] || [ "$h_choice" = "3" ]; then
        echo -e "${C_BLUE} Выполняю программный сброс HDMI (off -> 2s -> detect)...${C_RESET}"
        /usr/local/bin/reset-hdmi.sh || true
        shopt -s nullglob
        local drm_list=(/sys/class/drm/card*-HDMI-A-*/status)
        shopt -u nullglob
        if [ "${#drm_list[@]}" -gt 0 ]; then
            local st
            for st in "${drm_list[@]}"; do
                echo -e "   ${C_CYAN}${st}:${C_RESET} $(cat "$st" 2>/dev/null || echo 'unknown')"
            done
        else
            echo -e "${C_YELLOW} ⚠ Интерфейсы /sys/class/drm/card*-HDMI-A-*/status не найдены (возможно, виртуальный VPS без видеовыхода).${C_RESET}"
        fi
    fi

    if [ "$h_choice" = "2" ] || [ "$h_choice" = "3" ]; then
        cat << 'SVC_EOF' > /etc/systemd/system/bobarev-hdmi-reset.service
[Unit]
Description=Universal HDMI DRM/EDID Reset
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/reset-hdmi.sh

[Install]
WantedBy=multi-user.target
SVC_EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable bobarev-hdmi-reset.service >/dev/null 2>&1 || true
        echo -e "${C_GREEN} ✔ Системный автосброс DRM/EDID включён (bobarev-hdmi-reset.service).${C_RESET}"

        if [ -f /etc/lightdm/lightdm.conf ]; then
            backup_file "/etc/lightdm/lightdm.conf"
            if ! grep -q "display-setup-script=/usr/local/bin/reset-hdmi.sh" /etc/lightdm/lightdm.conf; then
                if grep -q "\[Seat:\*\]" /etc/lightdm/lightdm.conf; then
                    silent_run sed -i '/\[Seat:\*\]/a display-setup-script=/usr/local/bin/reset-hdmi.sh' /etc/lightdm/lightdm.conf
                else
                    echo -e "\n[Seat:*]\ndisplay-setup-script=/usr/local/bin/reset-hdmi.sh" >> /etc/lightdm/lightdm.conf
                fi
            fi
            echo -e "${C_GREEN} ✔ Дополнительно подключено к LightDM (X11 xrandr).${C_RESET}"
        fi
    fi
}

# 16. Диагностика времени загрузки
mod_boot_diag() {
    echo -e "${C_CYAN} === АНАЛИЗ ВРЕМЕНИ ЗАГРУЗКИ СИСТЕМЫ ===${C_RESET}"
    if [ "$(cat /proc/1/comm 2>/dev/null)" != "systemd" ]; then
        echo -e "${C_RED} Ошибка: система запущена без systemd. Диагностика невозможна.${C_RESET}"
        return
    fi

    local target_user=$(get_active_user)
    local target_home=$(getent passwd "$target_user" | cut -d: -f6)
    [ -z "$target_home" ] && target_home="/home/$target_user"

    local output_dir="$target_home/Downloads"
    mkdir -p "$output_dir"
    local timestamp=$(date +"%Y%m%d_%H%M%S")
    local report_file="$output_dir/boot_report_${timestamp}.txt"
    local svg_file="$output_dir/boot_${timestamp}.svg"

    echo " Сбор данных о загрузке системы..."
    echo "--- 1. Общее время старта ---" | tee "$report_file"
    systemd-analyze | tee -a "$report_file"
    echo "" | tee -a "$report_file"

    echo "--- 2. Топ тяжелых сервисов (Top 15) ---" | tee -a "$report_file"
    systemd-analyze blame | head -n 15 | tee -a "$report_file"
    echo "" | tee -a "$report_file"

    echo "--- 3. Цепочка блокировок (Critical Chain) ---" | tee -a "$report_file"
    systemd-analyze critical-chain | tee -a "$report_file"
    echo "" | tee -a "$report_file"

    silent_run systemd-analyze plot > "$svg_file"
    silent_run chown -R "$target_user:$target_user" "$output_dir"
    
    echo -e "${C_GREEN} Диагностика успешно завершена.${C_RESET}"
    echo " Текстовый отчёт сохранен: $report_file"
    echo " SVG-график сохранен:      $svg_file"
}

# 17. Полный аудит сервера (с проверкой ретранслятора DERP и обоих типов
# каскада)

# Audit-only: inspect direct POSTROUTING rules; never alter firewall.
audit_nat_output() {
    if ! command -v python3 >/dev/null 2>&1; then
        audit_human_row 'Подмена адреса (NAT):' "${C_YELLOW}Не удалось проверить: нужен Python 3${C_RESET}"
        return 0
    fi
    python3 -c 'import subprocess,json,shlex,re
import sys
iface=sys.argv[1]
def run(args):
    try:
        p=subprocess.run(args,text=True,capture_output=True,timeout=5)
        return p.returncode,p.stdout
    except (OSError,subprocess.TimeoutExpired):return 127,'"'"''"'"'
def row(label,value,warn=False):
    value=re.sub(r'"'"'[\x00-\x1f\x7f]'"'"','"'"' '"'"',value)
    print('"'"'   '"'"'+label+'"'"' '"'"'*max(1,28-len(label))+('"'"'\033[0;33m'"'"' if warn else '"'"'\033[0;34m'"'"')+value+'"'"'\033[0m'"'"')
def inspect(text,dev):
    seen={};kinds=set();restricted=False
    for line in text.splitlines():
        try:t=shlex.split(line)
        except ValueError:continue
        if len(t)<3 or t[:2]!=['"'"'-A'"'"','"'"'POSTROUTING'"'"']:continue
        if '"'"'-o'"'"' not in t or '"'"'-j'"'"' not in t:continue
        oi=t.index('"'"'-o'"'"');ji=t.index('"'"'-j'"'"')
        if oi+1>=len(t) or ji+1>=len(t):continue
        if t[oi+1]!=dev or (oi>0 and t[oi-1]=='"'"'!'"'"'):continue
        kind=t[ji+1]
        if kind not in ('"'"'SNAT'"'"','"'"'MASQUERADE'"'"'):continue
        key=tuple(t);seen[key]=seen.get(key,0)+1;kinds.add(kind)
        if any(x in t for x in ('"'"'-s'"'"','"'"'-d'"'"','"'"'-p'"'"','"'"'--sport'"'"','"'"'--dport'"'"','"'"'-m'"'"','"'"'--mark'"'"','"'"'--ctstate'"'"')):restricted=True
    return seen,kinds,restricted
def show(family,dev,command):
    rc,text=run([command,'"'"'-t'"'"','"'"'nat'"'"','"'"'-S'"'"','"'"'POSTROUTING'"'"'])
    label='"'"'Подмена адреса (NAT '"'"'+family+'"'"'):'"'"'
    if rc!=0:row(label,'"'"'Не удалось проверить'"'"',True);return
    seen,kinds,restricted=inspect(text,dev)
    if not seen:row(label,'"'"'Прямые правила для '"'"'+dev+'"'"' не найдены'"'"');return
    if kinds=={'"'"'MASQUERADE'"'"'}:value='"'"'Адрес интерфейса '"'"'+dev
    elif kinds=={'"'"'SNAT'"'"'}:value='"'"'Заданный адрес через '"'"'+dev
    else:value='"'"'Несколько способов через '"'"'+dev
    if restricted:value+='"'"' (по условиям правил)'"'"'
    repeats=sum(n-1 for n in seen.values())
    if not repeats:value+='"'"'; повторов нет'"'"'
    row(label,value)
    if repeats:row('"'"'Повторы правил NAT '"'"'+family+'"'"':'"'"',str(repeats)+'"'"' — лишние копии'"'"',True)
show('"'"'IPv4'"'"',iface,'"'"'iptables'"'"')
rc,text=run(['"'"'ip'"'"','"'"'-j'"'"','"'"'-6'"'"','"'"'address'"'"','"'"'show'"'"','"'"'scope'"'"','"'"'global'"'"'])
if rc!=0:row('"'"'Подмена адреса (NAT IPv6):'"'"','"'"'Не удалось проверить наличие IPv6'"'"',True)
else:
    try:
        links=json.loads(text);devices=[]
        for link in links:
            if '"'"'UP'"'"' not in link.get('"'"'flags'"'"',[]):continue
            addresses=[x for x in link.get('"'"'addr_info'"'"',[]) if x.get('"'"'family'"'"')=='"'"'inet6'"'"' and x.get('"'"'scope'"'"')=='"'"'global'"'"' and not any(f in x.get('"'"'flags'"'"',[]) for f in ('"'"'tentative'"'"','"'"'dadfailed'"'"')) and not x.get('"'"'tentative'"'"',False) and not x.get('"'"'dadfailed'"'"',False)]
            if addresses and link.get('"'"'ifname'"'"'):devices.append(link['"'"'ifname'"'"'])
        if devices:
            rc,routes=run(['"'"'ip'"'"','"'"'-j'"'"','"'"'-6'"'"','"'"'route'"'"','"'"'show'"'"','"'"'default'"'"'])
            try:preferred=[x.get('"'"'dev'"'"') for x in json.loads(routes)] if rc==0 else []
            except ValueError:preferred=[]
            selected=next((d for d in preferred if d in devices),iface if iface in devices else devices[0])
            show('"'"'IPv6'"'"',selected,'"'"'ip6tables'"'"')
    except (ValueError,TypeError,KeyError):row('"'"'Подмена адреса (NAT IPv6):'"'"','"'"'Не удалось прочитать состояние IPv6'"'"',True)
' "$1"
}

# Счётчик пунктов, отмеченных жёлтым/красным — для итоговой сводки аудита.
AUDIT_NOTES=()

audit_human_row() {
    local label="$1" value="$2" gap
    case "$value" in
        *"$C_YELLOW"*|*"$C_RED"*) AUDIT_NOTES+=("$label") ;;
    esac
    gap=$((30-${#label})); [ "$gap" -gt 0 ] || gap=1
    printf '   %s%*s%b\n' "$label" "$gap" '' "$value"
}

# Красивый заголовок раздела аудита: ─── 1. НАЗВАНИЕ ───────────
audit_section() {
    local num="$1" title="$2"
    local head=" $num. $title "
    local h=${#head}
    local right=$((62 - h))
    [ "$right" -lt 2 ] && right=2
    local rd='' i
    for ((i=0; i<right; i++)); do rd+='─'; done
    echo -e "\n${C_BOLD}${C_CYAN}────$head$rd${C_RESET}"
}

audit_profile_state() {
    local label="$1" file="$2" key expected actual norm_exp norm_act total=0 matched=0 missing=0
    local -a diff_keys=()
    if [ ! -r "$file" ]; then
        audit_human_row "$label" "${C_BLUE}Не применялся (включается в разделе 1)${C_RESET}"
        return 0
    fi
    while read -r key expected; do
        [ -n "$key" ] || continue
        total=$((total+1))
        if actual=$(sysctl -n "$key" 2>/dev/null); then
            norm_exp=$(printf '%s' "$expected" | tr '\t\n\r' '   ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')
            norm_act=$(printf '%s' "$actual" | tr '\t\n\r' '   ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')
            if [ "$norm_act" = "$norm_exp" ]; then
                matched=$((matched+1))
            else
                diff_keys+=("${key##*.}=${norm_act}")
            fi
        else
            missing=$((missing+1))
        fi
    done < <(awk -F= '/^[[:space:]]*[a-zA-Z0-9_.]+[[:space:]]*=/ {gsub(/[[:space:]]/,"",$1);sub(/#.*/,"",$2);gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2);print $1,$2}' "$file")
    if [ "$total" -eq 0 ]; then
        audit_human_row "$label" "${C_BLUE}Нет параметров для проверки${C_RESET}"
    elif [ "$matched" -eq "$total" ]; then
        audit_human_row "$label" "${C_GREEN}✔ Полностью применён (все $total параметров активны)${C_RESET}"
    else
        local diff_hint=""
        if [ "${#diff_keys[@]}" -gt 0 ]; then
            local joined_diffs
            joined_diffs=$(printf '%s, ' "${diff_keys[@]:0:3}")
            joined_diffs="${joined_diffs%, }"
            [ "${#diff_keys[@]}" -gt 3 ] && joined_diffs="${joined_diffs} ..."
            diff_hint=" (отличаются: ${joined_diffs})"
        fi
        audit_human_row "$label" "${C_GREEN}✔ Активен ($matched из $total)${C_RESET}${C_BLUE}${diff_hint}${C_RESET}"
    fi
}

bobarev_network_human_audit() {
    local mode="$1" iface='' value='' q='' link mtu flags handshakes last=0 stamp now
    if [ "$mode" = kernel ]; then
        value=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
        case "$value" in
            fq) value='Раздельные очереди соединений (fq)' ;;
            '') value='Не удалось определить' ;;
            *) value="Алгоритм очереди: $value" ;;
        esac
        audit_human_row 'Обработка сетевого трафика:' "${C_BLUE}$value${C_RESET}"
        value=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || true)
        case "$value" in
            0) value='Автовосстановление отключено' ;;
            1) value='Автовосстановление при проблемах' ;;
            2) value='Автовосстановление включено постоянно' ;;
            *) value='Не удалось определить' ;;
        esac
        audit_human_row 'Подбор размера TCP-пакетов:' "${C_BLUE}$value${C_RESET}"
    elif [ "$mode" = scheme ]; then
        for link in wg0 tailscale0; do
            [ -r "/sys/class/net/$link/mtu" ] || continue
            mtu=$(cat "/sys/class/net/$link/mtu" 2>/dev/null || true)
            flags=$(cat "/sys/class/net/$link/flags" 2>/dev/null || true)
            value='состояние не определено'
            if [[ "$flags" =~ ^0x[0-9a-fA-F]+$ ]]; then
                if (( flags & 1 )); then value='поднят'; else value='выключен'; fi
            fi
            audit_human_row "Туннель $link:" "${C_BLUE}MTU ${mtu:-?}; $value${C_RESET}"
            if [ "$link" != tailscale0 ] && command -v wg >/dev/null 2>&1; then
                if handshakes=$(wg show "$link" latest-handshakes 2>/dev/null); then
                    last=$(printf '%s\n' "$handshakes" | awk '$2>m{m=$2} END{print m+0}')
                    if [ "$last" -gt 0 ]; then
                        now=$(date +%s);stamp=$((now-last));[ "$stamp" -ge 0 ] || stamp=0
                        audit_human_row '  Последний обмен:' "${C_BLUE}$stamp сек. назад${C_RESET}"
                    else audit_human_row '  Последний обмен:' "${C_YELLOW}Ещё не зарегистрирован${C_RESET}"; fi
                else audit_human_row '  Последний обмен:' "${C_YELLOW}Не удалось проверить${C_RESET}"; fi
            fi
        done
    elif [ "$mode" = network ]; then
        iface=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);exit}}' || true)
        audit_human_row 'Маршрут самого сервера:' "${C_BLUE}${iface:-Не удалось определить}${C_RESET}"
        if [ -n "$iface" ]; then
            mtu=$(cat "/sys/class/net/$iface/mtu" 2>/dev/null || true)
            audit_human_row 'MTU этого интерфейса:' "${C_BLUE}${mtu:-Не определён} байт${C_RESET}"
            q=$(tc qdisc show dev "$iface" 2>/dev/null | awk '/ root /{print $2}' | sort -u | paste -sd ',' - || true)
            [ -z "$q" ] || audit_human_row 'Очередь этого интерфейса:' "${C_BLUE}$q${C_RESET}"
        fi
        local tool family rules='' parsed='' all='' ok=0 count=0 scope kind
        for tool in iptables ip6tables; do
            family=IPv4;[ "$tool" != ip6tables ] || family=IPv6
            if rules=$("$tool" -t mangle -S 2>/dev/null); then
                ok=$((ok+1))
                parsed=$(printf '%s\n' "$rules" | awk -v family="$family" '
                  $1=="-A" {
                    target="";kind="";scope=family "; "
                    if($2=="FORWARD")scope=scope "пересылаемый трафик"
                    else if($2=="OUTPUT")scope=scope "запросы сервера"
                    else scope=scope "цепочка " $2
                    for(i=3;i<=NF;i++){
                      if($i=="-j")target=$(i+1)
                      if($i=="--clamp-mss-to-pmtu")kind="Автоматически по маршруту"
                      if($i=="--set-mss")kind="Ограничение " $(i+1) " байт"
                      if($i=="-o" || $i=="-i")scope=scope "; " ($i=="-o"?"выход ":"вход ") ($(i-1)=="!"?"не ":"") $(i+1)
                      if($i=="-s" || $i=="-d" || $i=="--dport" || $i=="--sport")scope=scope "; есть условия отбора"
                    }
                    if(target=="TCPMSS")print (kind==""?"Значение не распознано":kind) "|" scope
                  }')
                [ -z "$parsed" ] || all="${all}${parsed}"$'\n'
            fi
        done
        if command -v nft &>/dev/null && nft list table ip6 bobarev_ip6_opt >/dev/null 2>&1; then
            ok=2
            local nft_mss
            nft_mss=$(nft list table ip6 bobarev_ip6_opt 2>/dev/null | awk '/maxseg size set/{for(i=1;i<=NF;i++) if($i=="set") {print $(i+1); exit}}' || true)
            if [ -n "$nft_mss" ]; then
                all="${all}Ограничение ${nft_mss} байт (nftables ip6)|IPv6; двусторонний PREROUTING/FORWARD/POSTROUTING tailscale0"$'\n'
            fi
        fi
        while IFS='|' read -r kind scope; do
            [ -n "$kind" ] || continue
            count=$((count+1))
            if [ "$count" -le 4 ]; then
                audit_human_row 'Ограничение MSS:' "${C_BLUE}$kind${C_RESET}"
                audit_human_row '  Применение:' "${C_BLUE}$scope${C_RESET}"
            fi
        done <<< "$all"
        [ "$count" -le 4 ] || audit_human_row 'Другие правила MSS:' "${C_BLUE}$((count-4)); см. сетевую диагностику${C_RESET}"
        if [ "$count" -eq 0 ]; then
            if [ "$ok" -gt 0 ]; then value='В прочитанных правилах не найдено'; else value='Не удалось прочитать правила'; fi
            audit_human_row 'Ограничение MSS:' "${C_BLUE}$value${C_RESET}"
        fi
        [ "$ok" -eq 2 ] || audit_human_row 'Проверка MSS:' "${C_YELLOW}Часть правил недоступна${C_RESET}"
    fi
    return 0
}

mod_server_audit() {
    clear
    AUDIT_NOTES=()
    local audit_host=$(hostname)
    local audit_now=$(date '+%d.%m.%Y %H:%M')
    local audit_up=$(uptime -p 2>/dev/null | sed 's/^up //;s/,/ /' || echo "неизвестно")
    echo -e "${C_CYAN}=================================================================${C_RESET}"
    echo -e "${C_BOLD}        АУДИТ СИСТЕМЫ (ПОЛНЫЙ ИНТЕЛЛЕКТУАЛЬНЫЙ)${C_RESET}"
    echo -e "${C_BLUE}  Хост: ${C_BOLD}$audit_host${C_RESET}${C_BLUE} | Bobarev Shell v${SCRIPT_VERSION} | $audit_now${C_RESET}"
    echo -e "${C_BLUE}  Время работы: $audit_up | Ядер: $(nproc 2>/dev/null || echo '?') | Открытых процессов: $(ps -e --no-headers 2>/dev/null | wc -l || echo '?')${C_RESET}"
    echo -e "${C_CYAN}=================================================================${C_RESET}"

    local active_user=$(get_active_user)
    local wan_if=$(get_wan_if)

    audit_section '1' 'Базовая система, хост и обновления'
    local current_tz=$(timedatectl show --property=Timezone --value 2>/dev/null || echo "UTC")
    current_tz="${current_tz#Etc/}"
    local ntp_sync=$(timedatectl show --property=NTPSynchronized --value 2>/dev/null || echo "no")
    local ntp_str="${C_YELLOW}  Нет синхронизации точного времени${C_RESET}"
    [ "$ntp_sync" = "yes" ] && ntp_str="${C_GREEN} Время синхронизировано${C_RESET}"

    local sys_type_human=$(get_system_type_human)
    local boot_target=$(systemctl get-default 2>/dev/null || echo "multi-user.target")
    local boot_target_human="${C_BLUE}Консольный (без рабочего стола, экономия ОЗУ)${C_RESET}"
    [ "$boot_target" = "graphical.target" ] && boot_target_human="${C_BLUE}Графический рабочий стол${C_RESET}"

    audit_human_row 'Часовой пояс и время:' "${C_GREEN}$current_tz${C_RESET} ($ntp_str)"
    audit_human_row 'Имя сервера (хост):' "${C_GREEN}$(hostname)${C_RESET}"
    audit_human_row 'Тип устройства:' "${C_BLUE}$sys_type_human${C_RESET}"
    audit_human_row 'Режим работы системы:' "$boot_target_human"
    
    if systemctl is-active --quiet unattended-upgrades 2>/dev/null; then
        audit_human_row 'Фоновые обновления:' "${C_GREEN} Включены (авто-установка обновлений защиты)${C_RESET}"
    else
        audit_human_row 'Фоновые обновления:' "${C_RED} Отключены${C_RESET}"
    fi

    local os_pretty=$(grep -m1 '^PRETTY_NAME' /etc/os-release 2>/dev/null | cut -d'"' -f2 || echo "неизвестно")
    local kernel_ver=$(uname -r 2>/dev/null || echo "?")
    audit_human_row 'Система и ядро:' "${C_BLUE}$os_pretty (ядро $kernel_ver)${C_RESET}"

    local updates_pending=""
    if command -v apt-get &>/dev/null; then
        updates_pending=$(apt list --upgradable 2>/dev/null | grep -c 'upgradable' || true)
        if [ "${updates_pending:-0}" -gt 0 ] 2>/dev/null; then
            audit_human_row 'Ожидают обновления:' "${C_YELLOW} $updates_pending пакетов (apt upgrade)${C_RESET}"
        else
            audit_human_row 'Ожидают обновления:' "${C_GREEN} Все пакеты актуальны${C_RESET}"
        fi
    fi
    if [ -f /var/run/reboot-required ]; then
        audit_human_row 'Требуется перезагрузка:' "${C_YELLOW} Да (обновлены компоненты ядра)${C_RESET}"
    else
        audit_human_row 'Требуется перезагрузка:' "${C_GREEN} Нет${C_RESET}"
    fi

    audit_section '2' 'Аппаратная часть и Детектор оверселлинга'
    local cpu_temp="Нет датчика"
    if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
        local raw_temp=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo "")
        if [ -n "$raw_temp" ] && [ "$raw_temp" -gt 0 ]; then
            cpu_temp=$(LC_ALL=C awk "BEGIN {printf \"%.1f°C\", $raw_temp/1000}")
            if [ "$raw_temp" -gt 75000 ]; then
                cpu_temp="${C_RED} $cpu_temp (Критический перегрев / Снижение частот!)${C_RESET}"
            elif [ "$raw_temp" -gt 60000 ]; then
                cpu_temp="${C_YELLOW}  $cpu_temp (Повышенный нагрев)${C_RESET}"
            else
                cpu_temp="${C_GREEN}  $cpu_temp (В норме)${C_RESET}"
            fi
        fi
    fi

    local cpu_gov="Неизвестно"
    [ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ] && cpu_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "Неизвестно")
    local cpu_gov_human="${C_BLUE}$cpu_gov${C_RESET}"
    case "$cpu_gov" in
        performance) cpu_gov_human="${C_BLUE}Максимальная производительность (performance)${C_RESET}" ;;
        ondemand|schedutil) cpu_gov_human="${C_BLUE}Автоматический сбалансированный ($cpu_gov)${C_RESET}" ;;
        powersave)   cpu_gov_human="${C_BLUE}Энергосберегающий (powersave)${C_RESET}" ;;
        *)
            if [ "$SYSTEM_TYPE" = "Cloud_VPS" ]; then
                cpu_gov_human="${C_BLUE}Управляется гипервизором VPS${C_RESET}"
            fi
            ;;
    esac

    local cpu_freq="Неизвестно"
    if [ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]; then
        local raw_freq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || echo "")
        [ -n "$raw_freq" ] && cpu_freq="$(LC_ALL=C awk "BEGIN {printf \"%d МГц\", $raw_freq/1000}")"
    elif [ -f /proc/cpuinfo ]; then
        local proc_mhz=$(LC_ALL=C awk -F: '/cpu MHz/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); printf "%.0f", $2; exit}' /proc/cpuinfo 2>/dev/null || echo "")
        if [ -n "$proc_mhz" ]; then
            cpu_freq="${proc_mhz} МГц"
        fi
    fi
    if [ "$cpu_freq" = "Неизвестно" ] && [ "$SYSTEM_TYPE" = "Cloud_VPS" ]; then
        cpu_freq="Динамическая (VPS)"
    fi
    
    local load_avg=$(uptime | awk -F'load average:' '{ print $2 }' | sed 's/^[ \t]*//')
    local disk_usage=$(df -h / 2>/dev/null | awk 'NR==2 {print $3 " из " $2 " (занято " $5 ")"}' || echo "N/A")

    local steal_status="${C_BLUE}Неприменимо (физическое железо)${C_RESET}"
    local cpu_speed_status="${C_BLUE}Стандартная${C_RESET}"
    local disk_io_status="${C_BLUE}Не проверялся${C_RESET}"
    local psi_status="${C_GREEN} 0.0% (очередей ожидания нет)${C_RESET}"
    local oversell_score=0

    local stat_line1=$(grep '^cpu ' /proc/stat 2>/dev/null || echo "")
    local t_cpu1=$(LC_ALL=C date +%s.%N 2>/dev/null || awk '{print $1}' /proc/uptime)
    LC_ALL=C awk 'BEGIN {for(i=0;i<2000000;i++){x=i*1.5}}' >/dev/null 2>&1 || true
    local t_cpu2=$(LC_ALL=C date +%s.%N 2>/dev/null || awk '{print $1}' /proc/uptime)

    local cpu_bench_ms=$(LC_ALL=C awk -v t1="$t_cpu1" -v t2="$t_cpu2" 'BEGIN {d=(t2-t1)*1000; if(d<1) d=1; printf "%d", d}')
    if [ "$cpu_bench_ms" -lt 150 ]; then
        cpu_speed_status="${C_GREEN} Быстрый (${cpu_bench_ms} мс — короткий тест)${C_RESET}"
    elif [ "$cpu_bench_ms" -lt 350 ]; then
        cpu_speed_status="${C_GREEN} Нормальный (${cpu_bench_ms} мс — стандартное ядро)${C_RESET}"
    else
        cpu_speed_status="${C_YELLOW}  Замедлен (${cpu_bench_ms} мс — хостер лимитирует ядро!)${C_RESET}"
        oversell_score=$((oversell_score + 1))
    fi

    local io_test_file="/root/.bobarev_io_test_$$"
    local t_io1=$(LC_ALL=C date +%s.%N 2>/dev/null || awk '{print $1}' /proc/uptime)
    if dd if=/dev/zero of="$io_test_file" bs=4k count=40 oflag=dsync status=none 2>/dev/null; then
        local t_io2=$(LC_ALL=C date +%s.%N 2>/dev/null || awk '{print $1}' /proc/uptime)
        rm -f "$io_test_file" 2>/dev/null || true
        local io_parsed=$(LC_ALL=C awk -v t1="$t_io1" -v t2="$t_io2" 'BEGIN {
            el = t2 - t1;
            if (el <= 0.0001) el = 0.001;
            lat = (el * 1000) / 40;
            iops = int(40 / el);
            printf "%.2f|%d|%d", lat, iops, int(lat);
        }')
        local io_lat=$(echo "$io_parsed" | cut -d'|' -f1)
        local io_iops=$(echo "$io_parsed" | cut -d'|' -f2)
        local io_lat_int=$(echo "$io_parsed" | cut -d'|' -f3)

        if [ "$io_lat_int" -lt 3 ]; then
            disk_io_status="${C_GREEN} Быстрый (отклик ${io_lat} мс, ~${io_iops} IOPS)${C_RESET}"
        elif [ "$io_lat_int" -lt 12 ]; then
            disk_io_status="${C_GREEN} Нормальный (отклик ${io_lat} мс, ~${io_iops} IOPS)${C_RESET}"
        else
            disk_io_status="${C_YELLOW}  Медленный отклик (${io_lat} мс, ~${io_iops} IOPS — диск занят!)${C_RESET}"
            oversell_score=$((oversell_score + 1))
        fi
    else
        rm -f "$io_test_file" 2>/dev/null || true
    fi

    sleep 0.3
    local stat_line2=$(grep '^cpu ' /proc/stat 2>/dev/null || echo "")

    if [ -n "$stat_line1" ] && [ -n "$stat_line2" ]; then
        local parsed_stat=$(LC_ALL=C awk -v s1="$stat_line1" -v s2="$stat_line2" 'BEGIN {
            split(s1, a, " "); split(s2, b, " ");
            t1 = a[2]+a[3]+a[4]+a[5]+a[6]+a[7]+a[8]+a[9];
            t2 = b[2]+b[3]+b[4]+b[5]+b[6]+b[7]+b[8]+b[9];
            td = t2 - t1;
            if (td > 0) {
                st = ((b[9] - a[9]) * 100) / td;
                if (st < 0) st = 0;
                printf "%.1f|%d", st, int(st);
            } else {
                print "0.0|0";
            }
        }')
        local steal_pct="${parsed_stat%|*}"
        local steal_int="${parsed_stat#*|}"

        if [ "$steal_int" -eq 0 ]; then
            steal_status="${C_GREEN} 0.0% под нагрузкой (за время проверки)${C_RESET}"
        elif [ "$steal_int" -lt 5 ]; then
            steal_status="${C_GREEN} Низкий (${steal_pct}% — минимальное влияние соседей)${C_RESET}"
        elif [ "$steal_int" -lt 15 ]; then
            steal_status="${C_YELLOW}  Умеренный (${steal_pct}% — заметная очередь за процессором)${C_RESET}"
            oversell_score=$((oversell_score + 1))
        else
            steal_status="${C_RED} ВЫСОКИЙ (${steal_pct}% — жесткий оверселлинг CPU на ноде!)${C_RESET}"
            oversell_score=$((oversell_score + 2))
        fi
    fi

    if [ -f /proc/pressure/cpu ] && [ -f /proc/pressure/io ]; then
        local psi_cpu=$(LC_ALL=C awk '/^some/ {for(i=1;i<=NF;i++) if($i ~ /^avg60=/) {split($i,a,"="); print a[2]}}' /proc/pressure/cpu 2>/dev/null || echo "0.00")
        local psi_io=$(LC_ALL=C awk '/^some/ {for(i=1;i<=NF;i++) if($i ~ /^avg60=/) {split($i,a,"="); print a[2]}}' /proc/pressure/io 2>/dev/null || echo "0.00")
        psi_cpu="${psi_cpu:-0.00}"
        psi_io="${psi_io:-0.00}"
        local psi_bad_flag=$(LC_ALL=C awk -v c="$psi_cpu" -v d="$psi_io" 'BEGIN {if (c+0 > 5.0 || d+0 > 10.0) print 1; else print 0}')
        if [ "${psi_bad_flag:-0}" -eq 1 ]; then
            psi_status="${C_YELLOW}  Замечены простои в очереди (CPU: ${psi_cpu}%, Диск: ${psi_io}%)${C_RESET}"
            oversell_score=$((oversell_score + 1))
        else
            psi_status="${C_GREEN} В норме (CPU: ${psi_cpu}%, Диск: ${psi_io}% за минуту)${C_RESET}"
        fi
    fi

    local verdict_human="${C_GREEN} По короткому тесту не определяется${C_RESET}"
    if [ "$oversell_score" -eq 1 ]; then
        verdict_human="${C_YELLOW} Есть задержки; причина не установлена${C_RESET}"
    elif [ "$oversell_score" -ge 2 ]; then
        verdict_human="${C_RED} Жесткий оверселлинг! (хостер урезает железо)${C_RESET}"
    fi

    audit_human_row 'Температура процессора:' "$cpu_temp"

    local cpu_model=$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^[ \t]*//;s/(R)//g;s/(TM)//g;s/@.*//' || echo "неизвестно")
    local cpu_cores=$(nproc 2>/dev/null || echo "?")
    audit_human_row 'Процессор:' "${C_BLUE}$cpu_model — ядер: $cpu_cores${C_RESET}"

    local mem_total_kb=$(grep -m1 '^MemTotal' /proc/meminfo 2>/dev/null | awk '{print $2}' || true)
    local mem_avail_kb=$(grep -m1 '^MemAvailable' /proc/meminfo 2>/dev/null | awk '{print $2}' || true)
    if [ -n "$mem_total_kb" ] && [ -n "$mem_avail_kb" ] && [ "$mem_total_kb" -gt 0 ] 2>/dev/null; then
        local mem_used_mb=$(( (mem_total_kb - mem_avail_kb) / 1024 ))
        local mem_total_mb=$(( mem_total_kb / 1024 ))
        [ "$mem_total_mb" -lt 1 ] && mem_total_mb=1
        local mem_pct=$(( (mem_used_mb * 100) / mem_total_mb ))
        local mem_color="$C_GREEN"
        if [ "$mem_pct" -ge 92 ]; then
            mem_color="$C_RED"
        elif [ "$mem_pct" -ge 80 ]; then
            mem_color="$C_YELLOW"
        fi
        audit_human_row 'Оперативная память:' "${mem_color}${mem_used_mb} МБ из ${mem_total_mb} МБ (занято ${mem_pct}%)${C_RESET}"
    fi
    audit_human_row 'Режим питания процессора:' "$cpu_gov_human"
    audit_human_row 'Текущая частота ядер:' "${C_BLUE}$cpu_freq${C_RESET}"
    audit_human_row 'Вычислительная нагрузка:' "${C_BLUE}$load_avg${C_RESET}"
    audit_human_row 'Занято места на диске:' "${C_BLUE}$disk_usage${C_RESET}"
    audit_human_row 'Отклик ядра (Троттлинг):' "$cpu_speed_status"
    audit_human_row 'Кража CPU под нагрузкой:' "$steal_status"
    audit_human_row 'Реальный отклик диска:' "$disk_io_status"
    audit_human_row 'Ожидание ресурсов (PSI):' "$psi_status"
    audit_human_row 'Вердикт по оверселлингу:' "$verdict_human"

    audit_section '3' 'Учетные записи, пользователи и Sudo'
    local in_sudo_group="нет"
    if id -nG "$active_user" 2>/dev/null | grep -qw "sudo"; then
        in_sudo_group="в группе sudo"
    fi
    audit_human_row 'Основной администратор:' "${C_GREEN}$active_user ($in_sudo_group)${C_RESET}"

    local sudo_effective_line=$(sudo -l -U "$active_user" 2>/dev/null | grep -E "NOPASSWD|ALL" | tail -n 1 || echo "")
    if echo "$sudo_effective_line" | grep -q "NOPASSWD"; then
        audit_human_row 'Повышение прав (Sudo):' "${C_GREEN} Без запроса пароля (NOPASSWD активен)${C_RESET}"
    elif [ -f "/etc/sudoers.d/99-zzz-$active_user" ] || [ -f "/etc/sudoers.d/$active_user" ]; then
        audit_human_row 'Повышение прав (Sudo):' "${C_YELLOW}  Файл NOPASSWD есть, но перебит другим правилом (перезапустите п. 4)${C_RESET}"
    else
        audit_human_row 'Повышение прав (Sudo):' "${C_BLUE}  Стандартный запрос пароля${C_RESET}"
    fi

    local root_pw_state root_pw_human
    root_pw_state=$(passwd -S root 2>/dev/null | awk '{print $2}' || true)
    case "$root_pw_state" in
        L|LK) root_pw_human="${C_GREEN}Пароль заблокирован${C_RESET}" ;;
        P|PS) root_pw_human="${C_YELLOW}Пароль установлен${C_RESET}" ;;
        NP) root_pw_human="${C_YELLOW}Пароль не задан${C_RESET}" ;;
        *) root_pw_human="${C_YELLOW}Не удалось определить${C_RESET}" ;;
    esac
    audit_human_row 'Учётная запись root:' "$root_pw_human"

    # Проверки политики безопасности по стандарту vps-audit (Журналирование
    # sudo, парольная политика, SUID)
    if grep -qrE "^[[:space:]]*Defaults.*logfile" /etc/sudoers /etc/sudoers.d 2>/dev/null; then
        audit_human_row 'Журнал команд Sudo:' "${C_GREEN}✔ Ведется отдельный аудит-лог команд sudo${C_RESET}"
    else
        audit_human_row 'Журнал команд Sudo:' "${C_BLUE}Стандартный системный журнал (journald)${C_RESET}"
    fi

    if [ -f /etc/security/pwquality.conf ]; then
        local minlen_val
        minlen_val=$(grep -E '^[[:space:]]*minlen[[:space:]]*=' /etc/security/pwquality.conf 2>/dev/null | tail -n 1 | cut -d= -f2 | tr -d '[:space:]' || true)
        if [[ "$minlen_val" =~ ^[0-9]+$ ]] && [ "$minlen_val" -ge 12 ]; then
            audit_human_row 'Сложность паролей (PAM):' "${C_GREEN}✔ Строгая (minlen=${minlen_val})${C_RESET}"
        elif [[ "$minlen_val" =~ ^[0-9]+$ ]]; then
            audit_human_row 'Сложность паролей (PAM):' "${C_BLUE}Базовая (minlen=${minlen_val})${C_RESET}"
        fi
    fi

    local suid_suspect=0
    suid_suspect=$(find /tmp /var/tmp /home /root /opt /srv -xdev -type f -perm -4000 2>/dev/null | wc -l || echo 0)
    if [ "${suid_suspect:-0}" -eq 0 ] 2>/dev/null; then
        audit_human_row 'Контроль SUID-бинарников:' "${C_GREEN}✔ Подозрительных SUID в пользовательских папках нет${C_RESET}"
    else
        audit_human_row 'Контроль SUID-бинарников:' "${C_YELLOW}⚠ Найдено ${suid_suspect} нестандартных SUID-файлов${C_RESET}"
    fi

    audit_section '4' 'Безопасность и конфигурация SSH'
    local ssh_port=unknown sshd_cmd ssh_eff='' root_text pass_text key_text valid_text
    sshd_cmd=$(get_sshd_cmd)
    valid_text="${C_YELLOW}Не удалось проверить${C_RESET}"
    if [ -n "$sshd_cmd" ]; then
        if "$sshd_cmd" -t >/dev/null 2>&1; then
            valid_text="${C_GREEN}Ошибок не обнаружено${C_RESET}"
            ssh_eff=$("$sshd_cmd" -T 2>/dev/null || true)
        else valid_text="${C_RED}Обнаружена ошибка конфигурации${C_RESET}"; fi
    fi
    ssh_port=$(printf '%s\n' "$ssh_eff" | awk '$1=="port"{print $2;exit}')
    ssh_port=${ssh_port:-unknown}
    local root_policy pass_policy key_policy
    root_policy=$(printf '%s\n' "$ssh_eff" | awk '$1=="permitrootlogin"{print $2;exit}')
    pass_policy=$(printf '%s\n' "$ssh_eff" | awk '$1=="passwordauthentication"{print $2;exit}')
    key_policy=$(printf '%s\n' "$ssh_eff" | awk '$1=="pubkeyauthentication"{print $2;exit}')
    case "$root_policy" in
        yes) root_text="${C_YELLOW}Разрешён настройками SSH${C_RESET}" ;;
        no) root_text="${C_GREEN}Запрещён${C_RESET}" ;;
        prohibit-password|without-password) root_text="${C_BLUE}Без входа по паролю${C_RESET}" ;;
        forced-commands-only) root_text="${C_BLUE}Только заданные команды${C_RESET}" ;;
        *) root_text="${C_YELLOW}Не удалось определить${C_RESET}" ;;
    esac
    case "$pass_policy" in
        yes) pass_text="${C_YELLOW}Разрешён настройками SSH${C_RESET}" ;;
        no) pass_text="${C_GREEN}Отключён${C_RESET}" ;;
        *) pass_text="${C_YELLOW}Не удалось определить${C_RESET}" ;;
    esac
    case "$key_policy" in
        yes) key_text="${C_GREEN}Разрешён настройками SSH${C_RESET}" ;;
        no) key_text="${C_YELLOW}Отключён${C_RESET}" ;;
        *) key_text="${C_YELLOW}Не удалось определить${C_RESET}" ;;
    esac
    local port_text="${C_BLUE}${ssh_port} (по настройкам)${C_RESET}"
    if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then
        if ss -Hltnp 2>/dev/null | awk -v p="$ssh_port" '$4 ~ (":"p"$") && /sshd/ {found=1} END{exit !found}'; then
            port_text="${C_GREEN}${ssh_port} (слушается)${C_RESET}"
        fi
    fi
    audit_human_row 'Используемый порт SSH:' "$port_text"
    audit_human_row 'Вход для root по SSH:' "$root_text"
    audit_human_row 'Вход по паролю:' "$pass_text"
    audit_human_row 'Вход по ключам:' "$key_text"
    audit_human_row 'Конфигурация SSH:' "$valid_text"
    local user_home_key
    user_home_key=$(getent passwd "$active_user" | cut -d: -f6)
    if [ -n "$user_home_key" ] && [ -s "$user_home_key/.ssh/authorized_keys" ]; then
        audit_human_row 'Ключи администратора:' "${C_BLUE}Файл ключей заполнен ($active_user)${C_RESET}"
    else
        audit_human_row 'Ключи администратора:' "${C_BLUE}В стандартном файле не найдены${C_RESET}"
    fi
    local guards='' journal_ssh='' protection
    systemctl is-active --quiet sshguard.service 2>/dev/null && guards=sshguard
    if systemctl is-active --quiet fail2ban.service 2>/dev/null; then guards="${guards:+$guards и }fail2ban"; fi
    journal_ssh=$(journalctl -b -n 1 -o cat --no-pager _COMM=sshd + _COMM=sshd-session 2>/dev/null || true)
    if [ -z "$guards" ]; then protection="${C_YELLOW}Не установлена (доступно в разделе 1 -> п. 7)${C_RESET}"
    elif [ -n "$journal_ssh" ] && [ "$journal_ssh" != '-- No entries --' ]; then protection="${C_GREEN}✔ Активна (${guards}, журнал SSH контролируется)${C_RESET}"
    else protection="${C_GREEN}✔ Активна (${guards})${C_RESET}"; fi
        audit_human_row 'Защита от перебора:' "$protection"
    # Проверка совпадения порта SSH и правил Fail2ban (по методике
    # nuver-labs/vps-audit)
    if systemctl is-active --quiet fail2ban.service 2>/dev/null && [ -d /etc/fail2ban ] && [[ "$ssh_port" =~ ^[0-9]+$ ]]; then
        local f2b_port="" f2b_banaction="" f2b_file=""
        for f2b_file in /etc/fail2ban/jail.conf /etc/fail2ban/jail.d/*.conf /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.local; do
            [ -f "$f2b_file" ] || continue
            local p_val b_val
            p_val=$(awk '$0 ~ /^\[sshd\]/{in_s=1;next} $0 ~ /^\[/{in_s=0} in_s && $0 ~ /^[[:space:]]*port[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); print $0}' "$f2b_file" 2>/dev/null | tail -n 1 || true)
            b_val=$(awk '$0 ~ /^\[(sshd|DEFAULT)\]/{in_s=1;next} $0 ~ /^\[/{in_s=0} in_s && $0 ~ /^[[:space:]]*banaction[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); print $0}' "$f2b_file" 2>/dev/null | tail -n 1 || true)
            [ -n "$p_val" ] && f2b_port="$p_val"
            [ -n "$b_val" ] && f2b_banaction="$b_val"
        done
        [ -z "$f2b_port" ] && f2b_port="ssh"
        if [[ "$f2b_banaction" == *allports* ]] || [[ "$f2b_port" == *"$ssh_port"* ]] || { [ "$ssh_port" = "22" ] && [[ "$f2b_port" == *"ssh"* ]]; }; then
            audit_human_row 'Синхронизация порта Fail2Ban:' "${C_GREEN}✔ Джейл [sshd] защищает активный порт SSH (${ssh_port}/tcp)${C_RESET}"
        else
            audit_human_row 'Синхронизация порта Fail2Ban:' "${C_RED}⚠ Джейл [sshd] настроен на '${f2b_port}', а SSH слушает ${ssh_port}/tcp!${C_RESET}"
        fi
    fi
    if [ -n "$journal_ssh" ] && [ "$journal_ssh" != '-- No entries --' ]; then
        audit_human_row 'Системные журналы:' "${C_GREEN}События SSH доступны${C_RESET}"
    else audit_human_row 'Системные журналы:' "${C_YELLOW}События SSH не найдены / нет доступа${C_RESET}"; fi
    if systemctl is-enabled --quiet clean-logs-boot.service 2>/dev/null; then
        audit_human_row 'Очистка логов при старте:' "${C_YELLOW}Включена — проверьте совместимость с защитой${C_RESET}"
    else audit_human_row 'Очистка логов при старте:' "${C_BLUE}Не включена${C_RESET}"; fi

    local failed_logins=0
    failed_logins=$(journalctl -b --no-pager 2>/dev/null | grep -cE 'Failed password|Invalid user|Connection closed by authenticating' || true)
    if [ "${failed_logins:-0}" -gt 0 ] 2>/dev/null; then
        if [ "${failed_logins:-0}" -gt 20 ]; then
            audit_human_row 'Неудачные попытки входа:' "${C_RED} $failed_logins с момента загрузки (идёт перебор!)${C_RESET}"
        else
            audit_human_row 'Неудачные попытки входа:' "${C_YELLOW} $failed_logins с момента загрузки${C_RESET}"
        fi
    else
        audit_human_row 'Неудачные попытки входа:' "${C_GREEN} Не зафиксировано с момента загрузки${C_RESET}"
    fi
    local last_login=""
    last_login=$(last -1 -n 1 --time-format short 2>/dev/null | head -n1 | awk '{print $1, $3, $4, $5}' || true)
    [ -n "$last_login" ] && audit_human_row 'Последний вход по SSH:' "${C_BLUE}$last_login${C_RESET}" || true

    audit_section '5' 'Защита ядра и сетевые оптимизации'
    check_param() {
        local param="$1" expected="$2" label="$3" ok_msg="$4" err_msg="$5"
        local val=$(sysctl -n "$param" 2>/dev/null || echo "N/A")
        if [ "$param" = "net.core.rmem_max" ]; then
            if [ "$val" != "N/A" ] && [ "$val" -ge 16777216 ] 2>/dev/null; then
                audit_human_row "$label" "${C_GREEN}Активны (оптимизированы 16M+ под BBR/XHTTP, сейчас: $val)${C_RESET}"
                return
            fi
        fi
        if [ "$val" = "$expected" ]; then
            audit_human_row "$label" "${C_GREEN}$ok_msg${C_RESET}"
        else
            audit_human_row "$label" "${C_YELLOW}$err_msg (сейчас: $val)${C_RESET}"
        fi
    }
    check_param "kernel.dmesg_restrict"           "1"        "Защита журнала ядра:" "Включена" "Отключена"
    check_param "net.ipv4.ip_forward"             "1"        "Пересылка пакетов (IPv4):" "Разрешена в ядре" "Отключен"
    local v6_forward v6_off v6_text
    v6_forward=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || true)
    v6_off=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || true)
    if [ "$v6_off" = 1 ]; then v6_text="${C_BLUE}IPv6 отключён общей настройкой${C_RESET}"
    elif [ "$v6_forward" = 1 ]; then v6_text="${C_BLUE}Разрешена в ядре${C_RESET}"
    elif [ "$v6_forward" = 0 ]; then v6_text="${C_BLUE}Отключена${C_RESET}"
    else v6_text="${C_YELLOW}Не удалось определить${C_RESET}"; fi
    audit_human_row 'Пересылка пакетов (IPv6):' "$v6_text"
    check_param "net.ipv4.tcp_syncookies"         "1"        "Защита от флуда (SYN):" "Включена" "Отключена"
    check_param "net.ipv4.tcp_congestion_control" "bbr"      "Ускорение сети TCP BBR:" "Активно" "Стандартное"
    check_param "net.core.rmem_max"               "16777216" "Расширенные буферы TCP/UDP:" "Активны (16 МБ под BBR и XHTTP)" "Стандартные"
    check_param "net.ipv4.tcp_tw_reuse"           "1"        "Переиспользование TIME_WAIT:" "Включено (tcp_tw_reuse = 1)" "Отключено"
    check_param "net.ipv4.tcp_fin_timeout"        "15"       "Таймаут закрытия FIN:" "Оптимизирован (15 сек)" "Стандартный"
    local nofile_cur
    nofile_cur=$(ulimit -n 2>/dev/null || echo "1024")
    if [ "${nofile_cur:-0}" -ge 512000 ] 2>/dev/null || [ -f /etc/security/limits.d/99-bobarev-nofile.conf ]; then
        audit_human_row 'Лимит дескрипторов (NOFILE):' "${C_GREEN}Расширен (ulimit: 512000, Xray/Hysteria: 1048576)${C_RESET}"
    else
        audit_human_row 'Лимит дескрипторов (NOFILE):' "${C_YELLOW}Стандартный ($nofile_cur — рекомендуется п. 1 -> 8)${C_RESET}"
    fi
    if systemctl is-enabled --quiet bobarev-dns-guard.service 2>/dev/null || [ -f /etc/systemd/resolved.conf.d/99-bobarev-universal-dns.conf ]; then
        audit_human_row 'Защита DNS после ребута:' "${C_GREEN}✔ Активна (FallbackDNS + Boot Watchdog)${C_RESET}"
    else
        audit_human_row 'Защита DNS после ребута:' "${C_YELLOW}Не закреплена (включается в п. 1 -> 8)${C_RESET}"
    fi

    audit_profile_state 'Профиль защиты ядра:' /etc/sysctl.d/99-zzz-server-hardening.conf
    local ping_state
    ping_state=$(sysctl -n net.ipv4.icmp_echo_ignore_all 2>/dev/null || true)
    case "$ping_state" in
        0) audit_human_row 'Ответы на ping:' "${C_BLUE}Разрешены${C_RESET}" ;;
        1) audit_human_row 'Ответы на ping:' "${C_BLUE}Отключены${C_RESET}" ;;
        *) audit_human_row 'Ответы на ping:' "${C_YELLOW}Не удалось определить${C_RESET}" ;;
    esac

    bobarev_network_human_audit kernel
    audit_section '6' 'Межсетевой экран (UFW), Изоляция и Режим роутера'
    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        local ufw_out=$(LC_ALL=C ufw status 2>/dev/null || echo "")
        audit_human_row 'Статус брандмауэра:' "${C_GREEN} Включен и защищает сервер${C_RESET}"
        
        local fwd_policy=$(grep -E "^DEFAULT_FORWARD_POLICY=" /etc/default/ufw 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "DROP")
        if [ "$fwd_policy" = "ACCEPT" ]; then
            audit_human_row 'Пересылка трафика (Шлюз):' "${C_GREEN} Разрешена (сервер может раздавать интернет)${C_RESET}"
        else
            audit_human_row 'Пересылка трафика (Шлюз):' "${C_YELLOW}  Запрещена (только локальные подключения)${C_RESET}"
        fi

        # BOBAREV AUDIT BEGIN — UFW permissions, not external connectivity.
        local audit_rules ssh_public ssh_via_ts ts_ports ts_all
        audit_rules=$(printf '%s\n' "$ufw_out" | awk '
            {
                sub(/[[:space:]]*#.*/, ""); port=$1
                if (port !~ /^[0-9]+(:[0-9]+)?(\/(tcp|udp))?$/ && port != "Anywhere") next
                sub(/^[^[:space:]]+[[:space:]]+/, ""); sub(/^\(v6\)[[:space:]]+/, "")
                if ($0 ~ /^ALLOW[[:space:]]+(IN[[:space:]]+)?Anywhere([[:space:]]|$)/) print "public",port
                if ($0 ~ /^on[[:space:]]+tailscale0[[:space:]]+ALLOW[[:space:]]+(IN[[:space:]]+)?Anywhere([[:space:]]|$)/) print "tailscale",port
            }
        ')
        ssh_public=$(printf '%s\n' "$audit_rules" | awk -v p="$ssh_port" '$1=="public" && ($2==p "/tcp" || $2==p || $2=="Anywhere") {print "yes"}')
        ssh_via_ts=$(printf '%s\n' "$audit_rules" | awk -v p="$ssh_port" '$1=="tailscale" && ($2==p "/tcp" || $2==p) {print "yes"}')
        if [ -n "$ssh_public" ]; then
            audit_human_row 'Доступ к порту SSH:' "${C_YELLOW}Открыт снаружи ($ssh_port/tcp)${C_RESET}"
        elif [ -n "$ssh_via_ts" ]; then
            audit_human_row 'Доступ к порту SSH:' "${C_BLUE}Разрешён через Tailscale ($ssh_port/tcp)${C_RESET}"
        else
            audit_human_row 'Доступ к порту SSH:' "${C_YELLOW}Требует проверки${C_RESET}"
        fi
        if command -v tailscale &>/dev/null; then
            ts_all=$(printf '%s\n' "$audit_rules" | awk '$1=="tailscale" && $2=="Anywhere" {print "yes"}')
            ts_ports=$(printf '%s\n' "$audit_rules" | awk '$1=="tailscale" && $2!="Anywhere" {print $2}' | LC_ALL=C sort -u | tr '\n' ' ')
            ts_ports="${ts_ports% }"
            if [ -n "$ts_all" ]; then
                audit_human_row 'Доступ через Tailscale:' "${C_YELLOW}Разрешён ко всем портам${C_RESET}"
            elif [ "$ts_ports" = "$ssh_port/tcp" ]; then
                audit_human_row 'Доступ через Tailscale:' "${C_BLUE}Разрешён для SSH ($ssh_port/tcp)${C_RESET}"
            elif [ -n "$ts_ports" ]; then
                audit_human_row 'Доступ через Tailscale:' "${C_BLUE}Разрешён к портам: $ts_ports${C_RESET}"
            else
                audit_human_row 'Доступ через Tailscale:' "${C_BLUE}Отдельные разрешения UFW не найдены${C_RESET}"
            fi
        fi
        # BOBAREV AUDIT END

        if [ -n "$wan_if" ]; then
            audit_nat_output "$wan_if"
        else
            audit_human_row 'Трансляция NAT на выходе:' "${C_BLUE}  Выходной интерфейс не определён; проверка не выполнена${C_RESET}"
        fi

        if [ -r /etc/bobarev-router-v2/config ]; then
            (
                # shellcheck disable=SC1091
                source /etc/bobarev-router-v2/config
                local r_lan="${LANS[*]:-не задан}"
                local r_ip="${ADDRS[*]:-не задан}"
                local r_out="${OUT:-не задан}"
                local r_out_human="${C_GREEN}Через сетевой канал $r_out${C_RESET}"
                case "$r_out" in
                    wg*)        r_out_human="${C_GREEN} Через защищенный туннель WireGuard ($r_out)${C_RESET}" ;;
                    tailscale0) r_out_human="${C_GREEN} Через закрытую сеть Tailscale (Exit Node: ${EXIT_NODE:-авто})${C_RESET}" ;;
                    tun*|utun*) r_out_human="${C_GREEN} Через прокси-туннель ($r_out)${C_RESET}" ;;
                    "$wan_if")  r_out_human="${C_BLUE} Напрямую через провайдера ($r_out, без VPN)${C_RESET}" ;;
                esac
                audit_human_row 'Режим локального роутера:' "${C_GREEN} Активен v2 (LAN: $r_lan, шлюз: $r_ip)${C_RESET}"
                audit_human_row 'Интернет для клиентов LAN:' "$r_out_human"
                audit_human_row 'Защита от утечки IP:' "${C_GREEN} Включена (изолированная таблица + BR42_WAIT + unreachable metric)${C_RESET}"
            )
        elif [ -f /etc/default/bobarev-router ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-router
            local r_lan="${ROUTER_LAN_IF:-не задан}"
            local r_ip="${ROUTER_LAN_IP:-192.168.199.1}"
            local r_out="${ROUTER_OUT_IF:-не задан}"

            local r_out_human="${C_GREEN}Через сетевой канал $r_out${C_RESET}"
            case "$r_out" in
                wg*)        r_out_human="${C_GREEN} Через защищенный туннель WireGuard ($r_out)${C_RESET}" ;;
                tailscale0) r_out_human="${C_GREEN} Через закрытую сеть Tailscale${C_RESET}" ;;
                tun*|utun*) r_out_human="${C_GREEN} Через прокси-туннель ($r_out)${C_RESET}" ;;
                "$wan_if")  r_out_human="${C_BLUE} Напрямую через провайдера ($r_out, без VPN)${C_RESET}" ;;
            esac

            local r_host_human="${C_BLUE}Идет напрямую через провайдера (мимо VPN)${C_RESET}"
            if [ "${ROUTER_ROUTE_HOST:-false}" = "true" ]; then
                r_host_human="${C_GREEN} Тоже защищен и идет через $r_out${C_RESET}"
            fi

            local r_ks_human="${C_YELLOW}  Выключена (при сбое VPN трафик пойдет напрямую)${C_RESET}"
            if [ "${ROUTER_KILLSWITCH:-false}" = "true" ]; then
                r_ks_human="${C_GREEN} Включена (блокирует утечку IP в обход VPN)${C_RESET}"
            elif [ "$r_out" = "$wan_if" ]; then
                r_ks_human="${C_BLUE}Не требуется (выбран прямой выход без VPN)${C_RESET}"
            fi

            audit_human_row 'Режим локального роутера:' "${C_GREEN} Активен (раздает сеть в порт $r_lan, шлюз $r_ip)${C_RESET}"
            audit_human_row 'Интернет для клиентов LAN:' "$r_out_human"
            audit_human_row 'Трафик самого сервера:' "$r_host_human"
            audit_human_row 'Защита от утечки IP:' "$r_ks_human"
        fi

        if [ -f /etc/ufw/after.rules ] && grep -q "BEGIN UFW AND DOCKER" /etc/ufw/after.rules; then
            audit_human_row 'Защита контейнеров Docker:' "${C_GREEN} Включена (доступ к портам Docker извне закрыт)${C_RESET}"
        fi
    else
        audit_human_row 'Статус брандмауэра:' "${C_RED} Выключен (сервер не защищен)${C_RESET}"
    fi

    audit_section '7' 'Закрытая меш-сеть Tailscale и Каскадные туннели'
    local cascade_status="${C_BLUE}Не настроен${C_RESET}"
    local audit_saved_role="" audit_out_mode=""
    if [[ -r /etc/default/bobarev-cascade ]]; then
        audit_saved_role=$(awk -F= '$1=="CASCADE_ROLE" {v=$2;gsub(/[\042\047[:space:]]/,"",v);if(v ~ /^[a-zA-Z0-9_]+$/)print v;exit}' /etc/default/bobarev-cascade)
        audit_out_mode=$(awk -F= '$1=="VLESS_OUT_MODE" || $1=="NAIVE_OUT_MODE" {v=$2;gsub(/[\042\047[:space:]]/,"",v);if(v ~ /^[a-zA-Z0-9_]+$/)print v;exit}' /etc/default/bobarev-cascade)
    fi

    if systemctl is-active --quiet xraymesh.service 2>/dev/null; then
        cascade_status="${C_GREEN}Каскад XRayMesh — локальные службы запущены${C_RESET}"
    elif is_vless_active && { systemctl is-active --quiet wg-quick@wg0 2>/dev/null || ip link show wg0 >/dev/null 2>&1; }; then
        cascade_status="${C_GREEN}Гибридный шлюз (VLESS-REALITY XTLS Vision + Tailscale Exit Node -> WireGuard wg0 активен)${C_RESET}"
    elif is_vless_active; then
        case "$audit_saved_role" in
            ru_hysteria_entry)
                if systemctl is-active --quiet hysteria-client.service 2>/dev/null; then
                    local h_srv=$(awk -F= '$1=="HYSTERIA_SERVER" {gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
                    cascade_status="${C_GREEN}Сервер 1 (VLESS-REALITY -> Hysteria 2 QUIC активен${h_srv:+, выход: $h_srv})${C_RESET}"
                else
                    cascade_status="${C_YELLOW}VLESS-REALITY запущен, но служба hysteria-client остановлена${C_RESET}"
                fi
                ;;
            ru_xray_entry)
                local x_srv=$(awk -F= '$1=="XRAY_SERVER" {gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
                cascade_status="${C_GREEN}Сервер 1 (VLESS-REALITY XTLS Vision -> Finalmask -> Сервер 2${x_srv:+ $x_srv} активен)${C_RESET}"
                ;;
            standalone_vless|standalone_naive)
                if [ "$audit_out_mode" = "masque" ] || systemctl is-active --quiet usque.service 2>/dev/null; then
                    if systemctl is-active --quiet usque.service 2>/dev/null; then
                        cascade_status="${C_GREEN}Автономный VLESS-REALITY (XTLS Vision) -> Cloudflare MASQUE (Usque 127.0.0.1:1080 активен)${C_RESET}"
                    else
                        cascade_status="${C_YELLOW}Автономный VLESS-REALITY (режим MASQUE, но служба usque остановлена)${C_RESET}"
                    fi
                elif [ "$audit_out_mode" = "mullvad_ts" ]; then
                    cascade_status="${C_GREEN}Шлюз Mullvad Exit Node (VLESS-REALITY XTLS Vision активен)${C_RESET}"
                else
                    cascade_status="${C_GREEN}Автономный VLESS-REALITY (XTLS Vision) — прямой выход с этого VPS${C_RESET}"
                fi
                ;;
            foreign_xray_exit)
                if is_usque_active; then
                    cascade_status="${C_GREEN}Сервер 2 (VLESS-REALITY XTLS Vision -> Cloudflare MASQUE активен)${C_RESET}"
                else
                    cascade_status="${C_GREEN}Сервер 2 (VLESS-REALITY XTLS Vision -> Чистый IP активен)${C_RESET}"
                fi
                ;;
            ru_ygg_entry)
                local y_srv=$(awk -F= '$1=="S2_YGG_IPV6" {gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
                if systemctl is-active --quiet yggdrasil.service 2>/dev/null; then
                    cascade_status="${C_GREEN}Сервер 1 (VLESS-XHTTP -> Yggdrasil TLS${y_srv:+ [$y_srv]} активен)${C_RESET}"
                else
                    cascade_status="${C_YELLOW}VLESS-XHTTP запущен, но служба yggdrasil остановлена${C_RESET}"
                fi
                ;;
            foreign_ygg_exit)
                if is_usque_active; then
                    cascade_status="${C_GREEN}Сервер 2 (Yggdrasil TLS -> Xray X25519 -> Cloudflare MASQUE активен)${C_RESET}"
                else
                    cascade_status="${C_GREEN}Сервер 2 (Yggdrasil TLS -> Xray X25519 -> Чистый IP активен)${C_RESET}"
                fi
                ;;
            ygg_gateway)
                cascade_status="${C_GREEN}Шлюз Yggdrasil (ygg0 + Tailscale 200::/7) + VLESS-XHTTP активен${C_RESET}"
                ;;
            *)
                if is_usque_active; then
                    cascade_status="${C_GREEN}VLESS-REALITY (XTLS Vision) -> Cloudflare MASQUE активен${C_RESET}"
                else
                    cascade_status="${C_GREEN}VLESS-REALITY (XTLS Vision) активен${C_RESET}"
                fi
                ;;
        esac
    elif systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
        if is_usque_active; then
            cascade_status="${C_GREEN}Сервер 2 (Hysteria 2 QUIC -> Cloudflare MASQUE активен)${C_RESET}"
        else
            cascade_status="${C_GREEN}Сервер 2 (Hysteria 2 QUIC -> Чистый IP активен)${C_RESET}"
        fi
    elif is_usque_active; then
        cascade_status="${C_GREEN}Выход через Cloudflare MASQUE (Usque 127.0.0.1:1080 активен)${C_RESET}"
    elif systemctl is-active --quiet wg-quick@wg0 2>/dev/null || ip link show wg0 >/dev/null 2>&1; then
        cascade_status="${C_GREEN}Шлюз WireGuard wg0 активен (таблица 150)${C_RESET}"
    fi
    audit_human_row 'Активный режим каскада:' "$cascade_status"

    if command -v tailscale &>/dev/null; then
        audit_human_row 'Служба Tailscale:' "${C_GREEN} Установлена и работает${C_RESET}"
        local ts_name ts_ip ts_exit ts_adv_exit ts_accept ts_stealth
        IFS="|" read -r ts_name _ <<< "$(get_tailscale_whoami)"
        ts_ip=$(tailscale ip -4 2>/dev/null | head -n 1 || echo "Не авторизован")
        
        ts_exit=$(tailscale get exit-node 2>/dev/null || echo "")
        local ts_exit_human
        if [ -z "$ts_exit" ] || [ "$ts_exit" = "none" ] || [ "$ts_exit" = "false" ]; then
            if [ -f /etc/default/bobarev-router ]; then
                # shellcheck disable=SC1091
                source /etc/default/bobarev-router
                if [ "${ROUTER_ROUTE_HOST:-false}" = "true" ] && [ -n "${ROUTER_OUT_IF:-}" ] && [ "${ROUTER_OUT_IF:-}" != "tailscale0" ]; then
                    ts_exit_human="Отключен (интернет идет через туннель ${ROUTER_OUT_IF})"
                else
                    ts_exit_human="Отключен (используется собственный маршрут)"
                fi
            else
                ts_exit_human="Отключен (используется собственный интернет)"
            fi
        else
            ts_exit_human="Активен (трафик идет через узел $ts_exit)"
        fi
        
        ts_adv_exit=$(tailscale get advertise-exit-node 2>/dev/null || echo "false")
        local ts_adv_exit_human
        [ "$ts_adv_exit" = "true" ] && ts_adv_exit_human="${C_GREEN}Да (раздает свой интернет другим устройствам)${C_RESET}" || ts_adv_exit_human="${C_BLUE}Нет${C_RESET}"
        
        ts_accept=$(tailscale get accept-routes 2>/dev/null || echo "false")
        local ts_accept_human
        [ "$ts_accept" = "true" ] && ts_accept_human="${C_GREEN}Включен (видит подсети других устройств)${C_RESET}" || ts_accept_human="${C_BLUE}Выключен${C_RESET}"
        
        ts_stealth=$(tailscale get stateful-filtering 2>/dev/null || echo "false")
        local ts_stealth_human
        [ "$ts_stealth" = "true" ] && ts_stealth_human="${C_GREEN}Включен (отбрасывает входящие из сети)${C_RESET}" || ts_stealth_human="${C_BLUE}Выключен (открыт для своих устройств)${C_RESET}"

        local ts_nf_mode=$(get_tailscale_netfilter_mode)
        local ts_nf_human="${C_BLUE}Tailscale (встроенный авто-режим)${C_RESET}"
        [ "$ts_nf_mode" = "off" ] && ts_nf_human="${C_GREEN} Брандмауэр UFW (системный режим)${C_RESET}"

        local ts_web_human="${C_BLUE}Отключена (порт 5252 закрыт)${C_RESET}"
        if is_tailscale_web_active; then
            if LC_ALL=C ufw status 2>/dev/null | awk '!/ALLOW FWD/ && (/^5252\/tcp[[:space:]]+on[[:space:]]+tailscale0[[:space:]]+ALLOW/ || /^Anywhere[[:space:]]+on[[:space:]]+tailscale0[[:space:]]+ALLOW/)' | grep -q .; then
                ts_web_human="${C_GREEN} Активна (http://${ts_ip}:5252 — порт 5252/tcp открыт в UFW)${C_RESET}"
            else
                ts_web_human="${C_YELLOW}  Включена, но порт 5252/tcp закрыт в UFW (перевключите п. 10 -> 7)${C_RESET}"
            fi
        fi

        local ts_derp_human="${C_BLUE}Не настроен${C_RESET}"
        if is_derp_active; then
            ts_derp_human="${C_GREEN} Работает (443/tcp и STUN 3478/udp открыты)${C_RESET}"
        elif [ -f /etc/systemd/system/derper.service ]; then
            ts_derp_human="${C_YELLOW}  Установлен, но служба derper остановлена${C_RESET}"
        fi

        audit_human_row 'Имя устройства в сети:' "${C_BLUE}$ts_name${C_RESET}"
        audit_human_row 'Внутренний IP-адрес:' "${C_BLUE}$ts_ip${C_RESET}"
        audit_human_row 'Внешний шлюз Tailscale:' "${C_BLUE}$ts_exit_human${C_RESET}"
        audit_human_row 'Раздает свой интернет:' "$ts_adv_exit_human"
        audit_human_row 'Доступ к чужим подсетям:' "$ts_accept_human"
        audit_human_row 'Скрытый режим (Stealth):' "$ts_stealth_human"
        audit_human_row 'Приоритет правил фаервола:' "$ts_nf_human"
        audit_human_row 'Личный ретранслятор DERP:' "$ts_derp_human"
        audit_human_row 'Веб-панель (порт 5252):' "$ts_web_human"

        if systemctl is-active --quiet tailscale-gro.service 2>/dev/null; then
            audit_human_row 'Аппаратное ускорение GRO:' "${C_GREEN} Включено${C_RESET}"
        else
            audit_human_row 'Аппаратное ускорение GRO:' "${C_YELLOW}  Отключено${C_RESET}"
        fi
    else
        audit_human_row 'Служба Tailscale:' "${C_YELLOW}  Не установлена${C_RESET}"
    fi

    bobarev_network_human_audit scheme
    audit_section '8' 'Сетевые интерфейсы, Соединения и Открытые порты'
    local running_svcs=0 active_conns=0
    running_svcs=$(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | wc -l || echo 0)
    active_conns=$(ss -Htun state established 2>/dev/null | wc -l || echo 0)
    audit_human_row 'Активные службы и сессии:' "${C_BLUE}Запущено служб: ${running_svcs} | Установлено соединений: ${active_conns}${C_RESET}" 
    local active_ifs=$(ip -br link show | grep -v "DOWN" | awk '{print $1}' | sed 's/@.*//' || echo "")
    for iface in $active_ifs; do
        local mtu=$(cat /sys/class/net/"$iface"/mtu 2>/dev/null || echo "N/A")
        local speed=$(cat /sys/class/net/"$iface"/speed 2>/dev/null || echo "N/A")
        
        if [ "$speed" != "N/A" ] && [ "$speed" -gt 0 ] 2>/dev/null; then
            speed="${speed} Мбит/с"
        elif [ "$iface" = "tailscale0" ] || [[ "$iface" == *"wg"* ]] || [[ "$iface" == *"warp"* ]] || [[ "$iface" == *"tun"* ]] || [[ "$iface" == *"lo"* ]]; then
            speed="Виртуальный канал"
        else
            speed="Не определена"
        fi
        
        local rx_err=$(cat /sys/class/net/"$iface"/statistics/rx_errors 2>/dev/null || echo "0")
        local tx_err=$(cat /sys/class/net/"$iface"/statistics/tx_errors 2>/dev/null || echo "0")
        local rx_drop=$(cat /sys/class/net/"$iface"/statistics/rx_dropped 2>/dev/null || echo "0")
        local tx_drop=$(cat /sys/class/net/"$iface"/statistics/tx_dropped 2>/dev/null || echo "0")
        
        local total_err=$((rx_err + tx_err))
        local total_drop=$((rx_drop + tx_drop))
        
        local err_str="${C_GREEN}0 ${C_RESET}"
        if [ "$total_err" -gt 0 ]; then err_str="${C_RED}$total_err ${C_RESET}"; fi
        
        local drop_str="${C_GREEN}0 ${C_RESET}"
        if [ "$total_drop" -gt 0 ]; then drop_str="${C_YELLOW}$total_drop ${C_RESET}"; fi

        echo -e "   Интерфейс ${C_BLUE}$iface${C_RESET}  (MTU: ${C_GREEN}$mtu${C_RESET} | Скорость: ${C_GREEN}$speed${C_RESET})"
        audit_human_row '  Пакеты:' "Ошибки = $err_str | Потери = $drop_str"
    done

    # Compact interface summary; detailed helper retained.

    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        local ufw_ports_list
        ufw_ports_list=$(LC_ALL=C ufw status 2>/dev/null | awk '
            {
                sub(/[[:space:]]*#.*/, ""); port=$1
                if (port !~ /^[0-9]+(:[0-9]+)?(\/(tcp|udp))?$/ && port != "Anywhere") next
                sub(/^[^[:space:]]+[[:space:]]+/, ""); sub(/^\(v6\)[[:space:]]+/, "")
                if ($0 ~ /^ALLOW[[:space:]]+(IN[[:space:]]+)?Anywhere([[:space:]]|$)/) print port
            }
        ' | LC_ALL=C sort -u | paste -sd ',' - || true)
        if [ -z "$ufw_ports_list" ]; then ufw_ports_list="Разрешения Anywhere не найдены"; fi
        audit_human_row 'Открытые наружу порты:' "${C_BLUE}${ufw_ports_list}${C_RESET}"
        if command -v ss &>/dev/null; then
            local port_procs=""
            port_procs=$(ss -Hltunp 2>/dev/null | awk -v p="$ssh_port" '
                $4 !~ /^127\./ && $4 !~ /^\[::1\]/ {
                    n = split($4, a, ":");
                    if (a[n] ~ /^[0-9]+$/ && a[n] != p) {
                        port = a[n];
                        proc = "";
                        for (i = 1; i <= NF; i++) {
                            if ($i ~ /users:\(\("/) {
                                if (match($i, /users:\(\("[^"]+"/)) {
                                    proc = substr($i, RSTART + 9, RLENGTH - 10);
                                }
                            }
                        }
                        if (proc != "") printf "%s=%s\n", port, proc;
                    }
                }
            ' | LC_ALL=C sort -t= -k1,1n -u | awk -F= '{printf "%s(%s) ", $1, $2}' | sed 's/ $//' || true)
            if [ -n "$port_procs" ]; then
                audit_human_row 'Службы на этих портах:' "${C_BLUE}$port_procs${C_RESET}"
            fi
        fi
    elif command -v ss &>/dev/null; then
        local listen_ports=""
        listen_ports=$(ss -tlnH 2>/dev/null | awk '$4 !~ /^127\./ && $4 !~ /^\[::1\]/ {print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | sort -nu | tr '\n' ' ' || echo "")
        if [ -n "$listen_ports" ]; then
            audit_human_row 'Открытые порты (без UFW):' "${C_YELLOW}$listen_ports${C_RESET}"
        fi
    fi

    audit_section '9' 'Оптимизация памяти, накопителей и подкачки'
    
    audit_profile_state 'Профиль памяти:' /etc/sysctl.d/99-zzz-ram-opt.conf
    local vm_swappiness=$(sysctl -n vm.swappiness 2>/dev/null || echo "N/A")
    local swappiness_human
    if [ "$vm_swappiness" = "1" ]; then
        swappiness_human="${C_GREEN} 1 (Максимальная защита флеш-памяти от износа)${C_RESET}"
    elif [ "$vm_swappiness" = "100" ] && swapon --show 2>/dev/null | grep -q "zram"; then
        swappiness_human="${C_GREEN} 100 (Активное сжатие данных в быстрой ОЗУ zRAM)${C_RESET}"
    elif [ "$vm_swappiness" = "60" ]; then
        swappiness_human="${C_YELLOW}  60 (Заводское значение, частая запись на диск)${C_RESET}"
    elif [ "$vm_swappiness" = "N/A" ]; then
        swappiness_human="${C_RED} Ошибка чтения${C_RESET}"
    else
        swappiness_human="${C_BLUE}$vm_swappiness (Пользовательское значение)${C_RESET}"
    fi
    audit_human_row 'Режим подкачки памяти:' "$swappiness_human"

    if mount | grep " / " | grep -q "noatime"; then
        audit_human_row 'Запись времени чтения:' "${C_GREEN} Отключена (noatime — снижен износ накопителя)${C_RESET}"
    else
        audit_human_row 'Запись времени чтения:' "${C_YELLOW}  Включена (лишняя нагрузка на диск)${C_RESET}"
    fi

    if mount | grep " / " | grep -q "commit=120"; then
        audit_human_row 'Буферизация записи диска:' "${C_GREEN} 120 сек. (бережет флеш-память от частых записей)${C_RESET}"
    else
        audit_human_row 'Буферизация записи диска:' "${C_YELLOW}  Стандартная (5 сек.)${C_RESET}"
    fi

    local swap_human_list=()
    while read -r sw_dev sw_size; do
        [ -z "$sw_dev" ] && continue
        if [[ "$sw_dev" == *"zram"* ]]; then
            swap_human_list+=("zRAM ($sw_size)")
        else
            swap_human_list+=("Диск ($sw_size)")
        fi
    done < <(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '{print $1, $2}')

    if [ "${#swap_human_list[@]}" -gt 0 ]; then
        local joined_swap=$(printf "%s, " "${swap_human_list[@]}")
        joined_swap="${joined_swap%, }"
        audit_human_row 'Виртуальная память:' "${C_GREEN} $joined_swap${C_RESET}"
    else
        audit_human_row 'Виртуальная память:' "${C_YELLOW}Отключена${C_RESET}"
    fi

    # --- 10. Профиль Bobarev Shell: что уже настроено на этом сервере ---
    audit_section '10' 'Профиль Bobarev Shell (что настроено скриптом)'
    local feat_on="${C_GREEN}✔ Настроено${C_RESET}"
    local feat_off="${C_BLUE}— Не настроено${C_RESET}"

    # 1. Единый понятный статус: настроен ли сервер/SBC как локальный роутер
    if [ -r /etc/bobarev-router-v2/config ] || [ -f /etc/default/bobarev-router ]; then
        if systemctl is-active --quiet bobarev-router-v2.service 2>/dev/null || systemctl is-active --quiet bobarev-router.service 2>/dev/null; then
            audit_human_row 'Роутер SBC (раздача в LAN):' "${C_GREEN}✔ Настроен (активен)${C_RESET}"
        else
            audit_human_row 'Роутер SBC (раздача в LAN):' "${C_YELLOW}✔ Настроен (служба остановлена)${C_RESET}"
        fi
    else
        audit_human_row 'Роутер SBC (раздача в LAN):' "${C_BLUE}— Не настроен${C_RESET}"
    fi

    # 2. Защита SSH от перебора паролей
    if [ -n "${guards:-}" ]; then
        audit_human_row 'Защита SSH от перебора:' "${C_GREEN}✔ Настроено (${guards})${C_RESET}"
    else
        audit_human_row 'Защита SSH от перебора:' "$feat_off"
    fi

    # 3. Прокси VLESS / XHTTP (SplitHTTP + REALITY)
    local vless_mode_desc="VLESS / XHTTP"
    if [ -f /etc/xray/config.json ] && grep -q '"network"[[:space:]]*:[[:space:]]*"xhttp"' /etc/xray/config.json 2>/dev/null; then
        vless_mode_desc="VLESS / XHTTP (SplitHTTP)"
    elif [ -f /etc/xray/config.json ]; then
        vless_mode_desc="VLESS / REALITY"
    fi
    local self_steal_tag=""
    if [ -f /etc/xray/config.json ] && grep -q '127.0.0.1:8443' /etc/xray/config.json 2>/dev/null; then
        self_steal_tag=" + Self-Steal SNI"
    fi
    if is_vless_active; then
        audit_human_row "Прокси ${vless_mode_desc}:" "${C_GREEN}✔ Настроено (активен${self_steal_tag})${C_RESET}"
    elif [ -f "/etc/xray/config.json" ]; then
        audit_human_row "Прокси ${vless_mode_desc}:" "${C_YELLOW}✔ Настроено (остановлен${self_steal_tag})${C_RESET}"
    else
        audit_human_row "Прокси ${vless_mode_desc}:" "$feat_off"
    fi

    # 4. Cloudflare MASQUE (Usque)
    if systemctl is-active --quiet usque.service 2>/dev/null; then
        audit_human_row 'Cloudflare MASQUE (Usque):' "${C_GREEN}✔ Настроено (активен, 127.0.0.1:1080)${C_RESET}"
    elif [ -s /etc/usque/config.json ]; then
        audit_human_row 'Cloudflare MASQUE (Usque):' "${C_YELLOW}✔ Настроено (остановлен)${C_RESET}"
    else
        audit_human_row 'Cloudflare MASQUE (Usque):' "$feat_off"
    fi

    # 5. Каскадные протоколы (Xray / Hysteria 2 / XRayMesh)
    local casc_feat="$feat_off"
    if systemctl is-active --quiet bobarev-xray.service 2>/dev/null; then
        if [ -f /etc/xray/config.json ] && grep -q '"network"[[:space:]]*:[[:space:]]*"xhttp"' /etc/xray/config.json 2>/dev/null; then
            casc_feat="${C_GREEN}✔ Настроено (Xray VLESS / XHTTP)${C_RESET}"
        else
            casc_feat="${C_GREEN}✔ Настроено (Xray VLESS / REALITY)${C_RESET}"
        fi
    elif systemctl is-active --quiet hysteria-client.service 2>/dev/null || systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
        casc_feat="${C_GREEN}✔ Настроено (Hysteria 2 QUIC)${C_RESET}"
    elif systemctl is-active --quiet xraymesh.service 2>/dev/null; then
        casc_feat="${C_GREEN}✔ Настроено (XRayMesh)${C_RESET}"
    elif [ -f /etc/default/bobarev-cascade ]; then
        local c_role_chk=$(awk -F= '$1=="CASCADE_ROLE"{gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
        if [ -n "$c_role_chk" ] && [ "$c_role_chk" != "standalone_naive" ]; then
            casc_feat="${C_GREEN}✔ Настроено (${c_role_chk})${C_RESET}"
        fi
    fi
    audit_human_row 'Каскадный мост (Сервер 1↔2):' "$casc_feat"

    # 6. WireGuard wg0 (Dual-Gateway)
    if systemctl is-active --quiet wg-quick@wg0 2>/dev/null || ip link show wg0 >/dev/null 2>&1; then
        audit_human_row 'WireGuard wg0 (свой туннель):' "${C_GREEN}✔ Настроено (активен)${C_RESET}"
    elif [ -f /etc/wireguard/wg0.conf ]; then
        audit_human_row 'WireGuard wg0 (свой туннель):' "$feat_on"
    else
        audit_human_row 'WireGuard wg0 (свой туннель):' "$feat_off"
    fi

    # 7. Tailscale и личный DERP
    if command -v tailscale &>/dev/null && tailscale status >/dev/null 2>&1; then
        audit_human_row 'Закрытая сеть Tailscale:' "${C_GREEN}✔ Настроено (подключена)${C_RESET}"
    elif command -v tailscale &>/dev/null; then
        audit_human_row 'Закрытая сеть Tailscale:' "${C_YELLOW}✔ Установлена (не авторизована)${C_RESET}"
    else
        audit_human_row 'Закрытая сеть Tailscale:' "$feat_off"
    fi

    if is_derp_active; then
        audit_human_row 'Личный DERP-ретранслятор:' "${C_GREEN}✔ Настроено (активен)${C_RESET}"
    elif [ -f /etc/systemd/system/derper.service ]; then
        audit_human_row 'Личный DERP-ретранслятор:' "$feat_on"
    else
        audit_human_row 'Личный DERP-ретранслятор:' "$feat_off"
    fi

    # 8. Системные оптимизации и безопасность
    [ -f /etc/sysctl.d/99-zzz-server-hardening.conf ] && audit_human_row 'Тюнинг ядра и TCP BBR:' "$feat_on" || audit_human_row 'Тюнинг ядра и TCP BBR:' "$feat_off"
    [ -f /etc/sysctl.d/99-zzz-ram-opt.conf ] && audit_human_row 'Тюнинг памяти и zRAM:' "$feat_on" || audit_human_row 'Тюнинг памяти и zRAM:' "$feat_off"
    if [ -f /etc/ufw/after.rules ] && grep -q "BEGIN UFW AND DOCKER" /etc/ufw/after.rules 2>/dev/null; then
        audit_human_row 'Изоляция Docker в UFW:' "$feat_on"
    else
        audit_human_row 'Изоляция Docker в UFW:' "$feat_off"
    fi
    audit_human_row 'Не настроенное доступно:' "${C_BLUE}в главном меню скрипта (разделы 1–5)${C_RESET}"

    # --- Итоговая сводка: пункты, отмеченные жёлтым/красным ---
    echo ""
    echo -e "${C_CYAN}=================================================================${C_RESET}"
    local notes_count=${#AUDIT_NOTES[@]}
    if [ "$notes_count" -eq 0 ]; then
        echo -e "${C_BOLD} ИТОГ АУДИТА:${C_RESET} ${C_GREEN}замечаний нет — сервер в отличной форме${C_RESET}"
    else
        echo -e "${C_BOLD} ИТОГ АУДИТА:${C_RESET} ${C_YELLOW}${notes_count} пункт(ов) требуют внимания${C_RESET}"
        local note_idx
        for note_idx in "${AUDIT_NOTES[@]}"; do
            echo -e "   ${C_YELLOW}•${C_RESET} $note_idx"
        done
    fi
    echo -e "${C_CYAN}=================================================================${C_RESET}"
}

# 18. Универсальный режим локального маршрутизатора (с поддержкой
# SBC-клиента WireGuard/WARP)
br26_input() {
 local _v
 _v=$(whiptail --inputbox "$1" 12 "${WT_WIDTH:-85}" "$2" 3>&1 1>&2 2>&3) || return 1
 printf -v "$3" '%s' "$_v"
}
br26_apply() {
 local p=/etc/bobarev-router-v2/pending dev i lan table pref occupied
 [[ -f "$p/config" ]] || { echo 'Нет отложенной конфигурации'; return 1; }
 # Use a subshell so staged configuration cannot overwrite wizard variables.
 (
 source "$p/config"
 DHCP_OWNER=${DHCP_OWNER:-managed}
 MSS_CLAMP=${MSS_CLAMP:-true}
 DNS_REDIRECT=${DNS_REDIRECT:-false}
 [[ "$DHCP_OWNER" == existing || "$DHCP_OWNER" == managed ]] || exit 1
 if [[ "$DHCP_OWNER" == existing ]]; then
  systemctl is-active --quiet dnsmasq.service || exit 1
  [[ $(systemctl is-enabled dnsmasq.service 2>/dev/null) == enabled ]] || { echo 'Сохраняемый dnsmasq должен быть enabled'; exit 1; }
 fi
 local old_dns_active=false old_dns_enabled=false committed=false
 systemctl is-active --quiet dnsmasq.service && old_dns_active=true
 [[ $(systemctl is-enabled dnsmasq.service 2>/dev/null) == enabled ]] && old_dns_enabled=true
 restore_dhcp_on_failure() {
  local rc=$?
  if [[ "$rc" != 0 && "$DHCP_OWNER" == managed && "$old_dns_active" == true && "$committed" == false ]]; then
   systemctl disable --now bobarev-router-dhcp.service 2>/dev/null || true
   [[ "$old_dns_enabled" != true ]] || systemctl enable dnsmasq.service || true
   systemctl start dnsmasq.service || true
   echo 'Старый DHCP возвращён; полного сетевого отката нет.' >&2
  fi
 }
 trap restore_dhcp_on_failure EXIT
 for dev in "${LANS[@]}" "$OUT"; do
  ip link show dev "$dev" >/dev/null 2>&1 || { echo "Конфигурация сохранена. Интерфейс $dev отсутствует; применение отложено."; exit 1; }
 done
 for i in "${!LANS[@]}"; do
  pref=$((5100+i));table=$((199+i));lan=${LANS[i]}
  occupied=$(ip -4 rule show | awk -v p="$pref:" '$1==p {print}')
  [[ -z "$occupied" || "$occupied" == *"iif $lan lookup $table"* ]] || { echo "Приоритет $pref занят"; exit 1; }
 done
 echo '[1/6] Проверка интерфейсов, правил и networkd'
 local -a networkd_pairs=()
 for i in "${!LANS[@]}"; do networkd_pairs+=("${LANS[i]}=${ADDRS[i]}"); done
 python3 "$p/routes.py" check "${networkd_pairs[@]}" || exit 1
 python3 "$p/networkd.py" check "${networkd_pairs[@]}" || exit 1
 if [[ "$OUT" == tailscale0 ]]; then
  if [[ -n "$EXIT_NODE" ]]; then
   tailscale set --exit-node="$EXIT_NODE" --exit-node-allow-lan-access=true --accept-routes=false || exit 1
  else
   tailscale set --exit-node-allow-lan-access=true || exit 1
  fi
  ts42_wait_running || exit 1
  ts42_wait_default || { echo 'Нет default tailscale0'; exit 1; }
  ts42_ipv4 || exit 1
  [[ -n "$EXIT_NODE" ]] || { echo 'Для загрузки нужен явный EXIT_NODE'; exit 1; }
  ts43_install_exit_restore "$EXIT_NODE" || exit 1
 fi
 echo '[2/6] Проверка пакетов и DHCP-конфигурации'
 apt-get install -y dnsmasq-base iptables iproute2 || exit 1
 if [[ "$DHCP_OWNER" == managed ]]; then dnsmasq --test --conf-file="$p/dhcp.conf" || exit 1; else dnsmasq --test || exit 1; fi
 systemctl disable --now bobarev-router-watchdog.timer bobarev-tailscale-bootfix.timer 2>/dev/null || true
 systemctl stop bobarev-router-watchdog.service bobarev-tailscale-bootfix.service 2>/dev/null || true
 echo '[3/6] Применение LAN-конфигурации'
 systemctl stop bobarev-router-dhcp.service bobarev-router-v2.service 2>/dev/null || true
 if [[ "$DHCP_OWNER" == managed && "$old_dns_active" == true ]]; then
  local bd
  bd=$(mktemp -d /root/bobarev-dhcp.XXXXXX) || exit 1
  cp -a /etc/dnsmasq.conf "$bd/" || exit 1
  [[ ! -d /etc/dnsmasq.d ]] || cp -a /etc/dnsmasq.d "$bd/" || exit 1
  [[ ! -f /var/lib/misc/dnsmasq.leases ]] || cp -a /var/lib/misc/dnsmasq.leases "$bd/" || exit 1
  echo "DHCP backup: $bd"
  touch /etc/bobarev-router-dnsmasq-was-active
  systemctl disable --now dnsmasq.service || exit 1
 elif [[ "$DHCP_OWNER" == existing ]]; then
  systemctl disable --now bobarev-router-dhcp.service 2>/dev/null || true
  python3 - <<'DEDUP_DNSMASQ' || true
import pathlib, re
files = [pathlib.Path('/etc/dnsmasq.conf')]
d_dir = pathlib.Path('/etc/dnsmasq.d')
if d_dir.is_dir():
    files.extend(sorted(d_dir.glob('*.conf')))
seen_opts = set()
changed = False
for fp in files:
    if not fp.is_file():
        continue
    lines = fp.read_text(errors='ignore').splitlines(keepends=True)
    new_lines = []
    file_changed = False
    for line in lines:
        m = re.match(r'^\s*dhcp-option\s*=\s*(?:tag:[^,]+,\s*)?(3|6|option:router|option:dns-server)\s*,', line)
        if m:
            key = m.group(0).split(',')[0].strip() + ':' + m.group(1)
            if key in seen_opts:
                file_changed = True
                continue
            seen_opts.add(key)
        new_lines.append(line)
    if file_changed:
        fp.write_text(''.join(new_lines))
        changed = True
if changed:
    import subprocess
    subprocess.run(['systemctl', 'restart', 'dnsmasq.service'], check=False)
DEDUP_DNSMASQ
 fi
 # Migrate the exact legacy rules owned by this module.
 if [[ -f /etc/bobarev-router-v2/config ]]; then
  bash <<'BR26_LEGACY'
source /etc/bobarev-router-v2/config
for lan in "${LANS[@]:-${LAN:-}}"; do
 [[ -n "$lan" ]] || continue
 for spec in '5100 199' '11990 52' '11991 199'; do
  read -r pref table <<< "$spec"
  while ip -4 rule del pref "$pref" iif "$lan" lookup "$table" 2>/dev/null; do :; done
 done
 if [[ -n "${ADDR:-}" ]]; then
  while ip -4 rule del pref 11989 to "${ADDR%.*}.0/24" lookup 199 2>/dev/null; do :; done
  for proto in udp tcp; do
   while iptables -w 5 -t nat -D PREROUTING -i "$lan" -p "$proto" --dport 53 -j DNAT --to-destination "$ADDR:53" 2>/dev/null; do :; done
  done
 fi
 done
BR26_LEGACY
 fi
 install -m 600 "$p/config" /etc/bobarev-router-v2/config
 install -m 600 "$p/dhcp.conf" /etc/bobarev-router-v2/dhcp.conf
 install -m 700 "$p/runtime" /usr/local/sbin/bobarev-router-v2
 install -m 700 "$p/performance" /usr/local/sbin/bobarev-router-performance
 install -m 700 "$p/networkd.py" /usr/local/sbin/bobarev-router-networkd.py
 install -m 700 "$p/routes.py" /usr/local/sbin/bobarev-router-routes.py
 python3 /usr/local/sbin/bobarev-router-networkd.py apply "${networkd_pairs[@]}" || exit 1
 python3 /usr/local/sbin/bobarev-router-routes.py ensure "${networkd_pairs[@]}" || exit 1
 echo '[4/6] Установка служб и правил доступа'

 rm -f /etc/systemd/system/bobarev-router-v2.service.d/override.conf
 cat > /etc/systemd/system/bobarev-router-v2.service <<'UNIT'
[Unit]
Description=Local IPv4 router
After=network-online.target tailscaled.service ufw.service bobarev-usque-tun.service
Wants=network-online.target tailscaled.service
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=325
ExecStart=/usr/local/sbin/bobarev-router-v2 start
ExecStop=/usr/local/sbin/bobarev-router-v2 stop
[Install]
WantedBy=multi-user.target
UNIT
 if [[ "$DHCP_OWNER" == managed ]]; then
  cat > /etc/systemd/system/bobarev-router-dhcp.service <<'UNIT'
[Unit]
Description=Local DHCP and DNS
Requires=bobarev-router-v2.service
After=bobarev-router-v2.service
[Service]
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=/etc/bobarev-router-v2/dhcp.conf
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
 else
  systemctl disable --now bobarev-router-dhcp.service 2>/dev/null || true
  rm -f /etc/systemd/system/bobarev-router-dhcp.service
 fi
 if command -v ufw >/dev/null && LC_ALL=C ufw status | grep -E '^Status: active' >/dev/null; then
  for lan in "${LANS[@]}"; do
   [[ "$DHCP" == true ]] && ufw allow in on "$lan" to any port 67 proto udp
   ufw allow in on "$lan" to any port 53 proto udp || exit 1
   ufw allow in on "$lan" to any port 53 proto tcp || exit 1
  done
 fi
 echo '[5/6] Запуск маршрутизатора и DHCP/DNS'
 systemctl daemon-reload || exit 1
 systemctl enable bobarev-router-v2.service || exit 1
 if [[ "$DHCP_OWNER" == managed ]]; then systemctl enable bobarev-router-dhcp.service || exit 1; fi
 if ! systemctl restart bobarev-router-v2.service; then
  journalctl -u bobarev-router-v2.service -n 40 --no-pager || true
  echo 'Ошибка применения. Бэкапы и автоматический откат отключены.'; exit 1
 fi
 if [[ "$DHCP_OWNER" == managed ]]; then
  systemctl restart bobarev-router-dhcp.service || exit 1
  sleep 2
  systemctl is-active --quiet bobarev-router-dhcp.service || exit 1
 else
  systemctl is-active --quiet dnsmasq.service || exit 1
 fi
 echo '[6/6] Проверка исходящего и обратного маршрутов' 
 python3 /usr/local/sbin/bobarev-router-routes.py verify "${networkd_pairs[@]}" --out "$OUT" || exit 1
 committed=true
 rm -rf "$p"
 echo 'Применено. Маршруты в обе стороны проверены. Откройте сайт и проверьте IP с LAN-клиента.' 
 )
}

# ============================================================================
# L2 VXLAN BRIDGE (VPS <-> SBC поверх Tailscale или WireGuard) + QOS / IRQ / FAILOVER / DNS
# ============================================================================

l2_vxlan_tune_cpu_irq() {
    local lan_if="${1:-}"
    local wan_if="${2:-}"
    local cpu_perf="${3:-1}"

    # Set CPU governor to performance on SBC if supported
    if [[ "$cpu_perf" == "1" ]]; then
        local gov
        for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
            [[ -w "$gov" ]] && echo "performance" > "$gov" 2>/dev/null || true
        done
    fi

    # Spread NIC IRQs across CPU cores (cpu1 for LAN, cpu2 for WAN) when multi-core
    local ncpus=1
    ncpus=$(nproc 2>/dev/null || echo 1)
    if [[ "$ncpus" =~ ^[0-9]+$ && "$ncpus" -gt 1 ]]; then
        local mask_lan="2" mask_wan="2"
        if (( ncpus >= 3 )); then
            mask_wan="4"
        fi
        local irq
        if [[ -n "$lan_if" ]]; then
            for irq in $(grep -E "[[:space:]]${lan_if}" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
                [[ -w "/proc/irq/${irq}/smp_affinity" ]] && echo "$mask_lan" > "/proc/irq/${irq}/smp_affinity" 2>/dev/null || true
            done
        fi
        if [[ -n "$wan_if" ]]; then
            for irq in $(grep -E "[[:space:]]${wan_if}" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
                [[ -w "/proc/irq/${irq}/smp_affinity" ]] && echo "$mask_wan" > "/proc/irq/${irq}/smp_affinity" 2>/dev/null || true
            done
        fi
    fi
}

l2_vxlan_apply_optimizations() {
    local role="${1:-sbc}"
    local lan_if="${2:-}"
    local bw_down="${3:-0}"
    local bw_up="${4:-0}"
    local cpu_perf="${5:-1}"

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_cake 2>/dev/null || true
    modprobe vxlan 2>/dev/null || true

    cat > /etc/sysctl.d/99-bobarev-l2.conf <<SYSCTL_L2
# Bobarev Shell L2 VXLAN Bridge Optimizations (v3.22.34)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
SYSCTL_L2
    if [[ "$role" == "vps" ]]; then
        echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/99-bobarev-l2.conf
    fi
    sysctl -p /etc/sysctl.d/99-bobarev-l2.conf >/dev/null 2>&1 || true

    local wan_if=""
    wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')

    # Disable rp_filter on active L2/underlay interfaces
    for ifn in vxlan0 br0 tailscale0 wg-l2 awg-l2 "$lan_if" "$wan_if"; do
        [[ -n "$ifn" && -d "/sys/class/net/$ifn" ]] || continue
        sysctl -w "net.ipv4.conf.${ifn}.rp_filter=0" >/dev/null 2>&1 || true
    done

    # Bridge netfilter bypass so UFW/iptables never drops L2 frames inside br0
    if [[ -d /sys/class/net/br0/bridge ]]; then
        echo 0 > /sys/class/net/br0/bridge/nf_call_iptables 2>/dev/null || true
        echo 0 > /sys/class/net/br0/bridge/nf_call_ip6tables 2>/dev/null || true
    fi

    # Shorten txqueuelen on tunnel interfaces to cut bufferbloat
    for ifn in vxlan0 br0 wg-l2 awg-l2; do
        [[ -d "/sys/class/net/$ifn" ]] || continue
        ip link set dev "$ifn" txqueuelen 500 2>/dev/null || true
    done

    # Enable NIC offloads + ring buffers on BOTH LAN and WAN ports
    if command -v ethtool >/dev/null 2>&1; then
        for ifn in "$lan_if" "$wan_if"; do
            [[ -n "$ifn" && -d "/sys/class/net/$ifn" ]] || continue
            ethtool -K "$ifn" gro on gso on tso on 2>/dev/null || true
            ethtool -G "$ifn" rx 1024 tx 1024 2>/dev/null || true
        done
    fi

    # CPU governor & SMP IRQ affinity on SBC
    if [[ "$role" == "sbc" ]]; then
        l2_vxlan_tune_cpu_irq "$lan_if" "$wan_if" "$cpu_perf"
    fi

    # Apply CAKE (with ack-filter / nat) or fq_codel on vxlan0, br0, underlay, and WAN
    local tc_has_cake=0
    if modprobe sch_cake 2>/dev/null || tc qdisc help 2>&1 | grep -qi cake; then
        tc_has_cake=1
    fi

    for ifn in vxlan0 br0 tailscale0 wg-l2 awg-l2 "$wan_if"; do
        [[ -n "$ifn" && -d "/sys/class/net/$ifn" ]] || continue
        if [[ "$tc_has_cake" -eq 1 ]]; then
            local bw_arg="" extra_args="besteffort"
            if [[ "$role" == "sbc" && "${bw_up:-0}" =~ ^[0-9]+$ && "${bw_up:-0}" -gt 0 ]]; then
                if [[ "$ifn" == "vxlan0" || "$ifn" == "tailscale0" || "$ifn" == "wg-l2" || "$ifn" == "awg-l2" || "$ifn" == "$wan_if" ]]; then
                    bw_arg="bandwidth ${bw_up}mbit"
                    extra_args="besteffort"
                fi
            elif [[ "$role" == "vps" && "${bw_down:-0}" =~ ^[0-9]+$ && "${bw_down:-0}" -gt 0 && "$ifn" == "vxlan0" ]]; then
                bw_arg="bandwidth ${bw_down}mbit"
                extra_args="besteffort"
            elif [[ "$role" == "vps" && "$ifn" == "$wan_if" ]]; then
                extra_args="besteffort nat"
            fi
            # shellcheck disable=SC2086
            tc qdisc replace dev "$ifn" root cake ${extra_args} ${bw_arg} 2>/dev/null || \
                tc qdisc replace dev "$ifn" root cake besteffort ${bw_arg} 2>/dev/null || \
                tc qdisc replace dev "$ifn" root fq_codel 2>/dev/null || true
        else
            tc qdisc replace dev "$ifn" root fq_codel 2>/dev/null || true
        fi
    done
}

l2_vxlan_pick_peer_ip() {
    local prompt_label="${1:-Tailscale IPv4 удалённого узла}"
    local default_ip="${2:-}"
    local out_var="${3:-L2_PEER_IP}"
    local chosen=""

    if command -v tailscale >/dev/null 2>&1; then
        local peers_raw=""
        peers_raw=$(tailscale status --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for p in (d.get("Peer") or {}).values():
        ips = [ip for ip in (p.get("TailscaleIPs") or []) if "." in ip]
        if ips:
            name = p.get("HostName") or p.get("DNSName", "").split(".")[0] or "peer"
            st = "online" if p.get("Online") else "offline"
            print(f"{ips[0]}|{name} ({st})")
except Exception:
    pass
' 2>/dev/null || true)

        if [[ -n "$peers_raw" ]]; then
            local menu_items=()
            while IFS='|' read -r pip pdesc; do
                [[ -n "$pip" ]] || continue
                menu_items+=("$pip" "$pdesc")
            done <<< "$peers_raw"
            menu_items+=("MANUAL" "Ввести Tailscale IPv4 вручную")
            if chosen=$(whiptail --title "Выбор Tailscale-узла" \
                --menu "Выберите удалённый узел для VXLAN-туннеля:" 18 "${WT_WIDTH:-85}" 8 \
                "${menu_items[@]}" 3>&1 1>&2 2>&3); then
                if [[ "$chosen" != "MANUAL" && -n "$chosen" ]]; then
                    printf -v "$out_var" '%s' "$chosen"
                    return 0
                fi
            else
                return 1
            fi
        fi
    fi

    prompt_default "${prompt_label} (например, 100.x.y.z):" "$default_ip" chosen
    [[ "$MODULE_CANCELED" == true ]] && return 1
    [[ -n "$chosen" ]] || return 1
    printf -v "$out_var" '%s' "$chosen"
    return 0
}

l2_vxlan_write_runtime_vps() {
    cat > /usr/local/sbin/bobarev-l2-vps <<'L2_VPS_BIN'
#!/usr/bin/env bash
set -euo pipefail
CONFIG="/etc/bobarev-l2/config"
[[ -r "$CONFIG" ]] || { echo "Missing $CONFIG" >&2; exit 1; }
# shellcheck source=/dev/null
source "$CONFIG"

wait_for_ts() {
    local i=0 ts_ip=""
    while (( i < 45 )); do
        ts_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -n "$ts_ip" ]] && ip link show dev tailscale0 >/dev/null 2>&1; then
            echo "$ts_ip"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

start_l2() {
    local transport="${L2_TRANSPORT:-tailscale}"
    local vni="${L2_VNI:-42}"
    local mtu="${L2_MTU:-1220}"
    local mss="${L2_MSS:-1180}"
    local gw_cidr="${L2_GW_CIDR:-10.77.0.1/24}"
    local subnet="${L2_SUBNET:-10.77.0.0/24}"
    local dhcp_start="${L2_DHCP_START:-10.77.0.50}"
    local dhcp_end="${L2_DHCP_END:-10.77.0.150}"
    local dns_list="${L2_DNS:-1.1.1.1,8.8.8.8}"
    local wan_if="${L2_WAN_IF:-}"
    [[ -n "$wan_if" ]] || wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')

    local underlay_dev="tailscale0"
    local local_underlay_ip=""
    local -a peer_underlay_ips=()

    if [[ "$transport" == "wireguard" || "$transport" == "wg-wstunnel" ]]; then
        underlay_dev="wg-l2"
        local_underlay_ip="${WG_LOCAL_IP:-10.78.0.1}"
        ip link del wg-l2 2>/dev/null || true
        ip link add wg-l2 type wireguard
        wg set wg-l2 listen-port "${WG_PORT:-51822}" private-key /etc/bobarev-l2/wg.key
        local -a wg_pubs=() wg_ips=()
        IFS=',' read -ra wg_pubs <<< "${WG_PEER_PUB:-}"
        IFS=',' read -ra wg_ips <<< "${WG_PEER_IP:-}"
        local idx=0 pub="" p_ip=""
        for pub in "${wg_pubs[@]}"; do
            pub="${pub//[[:space:]]/}"
            [[ -z "$pub" ]] && continue
            p_ip="${wg_ips[$idx]:-}"
            p_ip="${p_ip//[[:space:]]/}"
            [[ -z "$p_ip" ]] && p_ip="10.78.0.$((idx + 2))"
            wg set wg-l2 peer "$pub" allowed-ips "${p_ip}/32" persistent-keepalive 25
            peer_underlay_ips+=("$p_ip")
            idx=$((idx + 1))
        done
        true
        ip addr replace "${local_underlay_ip}/24" dev wg-l2
        ip link set dev wg-l2 mtu 1420 txqueuelen 500 up
    elif [[ "$transport" == "amneziawg" ]]; then
        underlay_dev="awg-l2"
        local_underlay_ip="${AWG_LOCAL_IP:-10.78.0.1}"
        ip link del awg-l2 2>/dev/null || true
        pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
        modprobe amneziawg 2>/dev/null || true
        if ! ip link add awg-l2 type amneziawg 2>/dev/null; then
            local awg_go_bin
            awg_go_bin=$(command -v amneziawg-go || echo /usr/local/bin/amneziawg-go)
            [[ -x "$awg_go_bin" ]] || { echo "amneziawg kernel module and amneziawg-go unavailable" >&2; exit 1; }
            "$awg_go_bin" awg-l2 >/dev/null 2>&1 &
            local i=0
            while (( i < 20 )) && ! ip link show dev awg-l2 >/dev/null 2>&1; do
                sleep 0.25
                i=$((i + 1))
            done
        fi
        local priv_key
        priv_key=$(cat /etc/bobarev-l2/awg.key)
        cat > /etc/bobarev-l2/awg-l2.conf <<EOF_AWG_L2
[Interface]
PrivateKey = ${priv_key}
ListenPort = ${AWG_PORT:-51823}
Jc = ${AWG_JC:-6}
Jmin = ${AWG_JMIN:-50}
Jmax = ${AWG_JMAX:-650}
S1 = ${AWG_S1:-45}
S2 = ${AWG_S2:-90}
H1 = ${AWG_H1:-101234567}
H2 = ${AWG_H2:-301234567}
H3 = ${AWG_H3:-501234567}
H4 = ${AWG_H4:-701234567}
EOF_AWG_L2
        local -a awg_pubs=() awg_ips=()
        IFS=',' read -ra awg_pubs <<< "${AWG_PEER_PUB:-}"
        IFS=',' read -ra awg_ips <<< "${AWG_PEER_IP:-}"
        local idx=0 pub="" p_ip=""
        for pub in "${awg_pubs[@]}"; do
            pub="${pub//[[:space:]]/}"
            [[ -z "$pub" ]] && continue
            p_ip="${awg_ips[$idx]:-}"
            p_ip="${p_ip//[[:space:]]/}"
            [[ -z "$p_ip" ]] && p_ip="10.78.0.$((idx + 2))"
            cat >> /etc/bobarev-l2/awg-l2.conf <<EOF_AWG_PEER

[Peer]
PublicKey = ${pub}
AllowedIPs = ${p_ip}/32
PersistentKeepalive = 25
EOF_AWG_PEER
            peer_underlay_ips+=("$p_ip")
            idx=$((idx + 1))
        done
        true
        chmod 600 /etc/bobarev-l2/awg-l2.conf
        awg setconf awg-l2 /etc/bobarev-l2/awg-l2.conf
        ip addr replace "${local_underlay_ip}/24" dev awg-l2
        ip link set dev awg-l2 mtu 1420 txqueuelen 500 up
    else
        local_underlay_ip="${TS_LOCAL_IP:-}"
        local detected_ts_ip=""
        detected_ts_ip=$(wait_for_ts || true)
        [[ -n "$detected_ts_ip" ]] && local_underlay_ip="$detected_ts_ip"
        local -a ts_ips=()
        IFS=',' read -ra ts_ips <<< "${TS_PEER_IP:-}"
        local p_ip=""
        for p_ip in "${ts_ips[@]}"; do
            p_ip="${p_ip//[[:space:]]/}"
            [[ -n "$p_ip" ]] && peer_underlay_ips+=("$p_ip")
        done
        [[ -n "$local_underlay_ip" && ${#peer_underlay_ips[@]} -gt 0 ]] || { echo "Tailscale IPs not ready" >&2; exit 1; }
    fi

    ip link del vxlan0 2>/dev/null || true
    if (( ${#peer_underlay_ips[@]} == 1 )); then
        ip link add vxlan0 type vxlan id "$vni" local "$local_underlay_ip" remote "${peer_underlay_ips[0]}" dstport 4789 dev "$underlay_dev"
    else
        ip link add vxlan0 type vxlan id "$vni" local "$local_underlay_ip" dstport 4789 dev "$underlay_dev"
    fi
    ip link set dev vxlan0 mtu "$mtu" txqueuelen 500 up
    if (( ${#peer_underlay_ips[@]} > 1 )); then
        local p_ip=""
        for p_ip in "${peer_underlay_ips[@]}"; do
            bridge fdb append 00:00:00:00:00:00 dev vxlan0 dst "$p_ip"
        done
    fi
    ip addr replace "$gw_cidr" dev vxlan0

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.vxlan0.rp_filter=0 >/dev/null 2>&1 || true
    [[ -d "/sys/class/net/${underlay_dev}" ]] && sysctl -w "net.ipv4.conf.${underlay_dev}.rp_filter=0" >/dev/null 2>&1 || true
    sysctl -p /etc/sysctl.d/99-bobarev-l2.conf >/dev/null 2>&1 || true

    local out_if="${L2_OUT_IF:-$wan_if}"
    if [[ "$out_if" == "usque0" ]] && ip link show dev usque0 >/dev/null 2>&1; then
        ip -4 route replace default dev usque0 table 178
        ip -4 rule del iif vxlan0 lookup 178 priority 178 2>/dev/null || true
        ip -4 rule add iif vxlan0 lookup 178 priority 178
        iptables -t nat -C POSTROUTING -s "$subnet" -o usque0 -j MASQUERADE 2>/dev/null || \
            iptables -t nat -A POSTROUTING -s "$subnet" -o usque0 -j MASQUERADE
    else
        ip -4 rule del iif vxlan0 lookup 178 priority 178 2>/dev/null || true
        ip -4 route flush table 178 2>/dev/null || true
        if [[ -n "$wan_if" ]]; then
            iptables -t nat -C POSTROUTING -s "$subnet" -o "$wan_if" -j MASQUERADE 2>/dev/null || \
                iptables -t nat -A POSTROUTING -s "$subnet" -o "$wan_if" -j MASQUERADE
        fi
    fi
    iptables -C FORWARD -i vxlan0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i vxlan0 -j ACCEPT
    iptables -C FORWARD -o vxlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        iptables -I FORWARD 1 -o vxlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT
    iptables -t mangle -C FORWARD -o vxlan0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
        iptables -t mangle -A FORWARD -o vxlan0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
    iptables -t mangle -C FORWARD -i vxlan0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
        iptables -t mangle -A FORWARD -i vxlan0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"

    # QoS CAKE / fq_codel
    local bw_arg=""
    if [[ "${L2_BW_DOWN:-0}" =~ ^[0-9]+$ && "${L2_BW_DOWN:-0}" -gt 0 ]]; then
        bw_arg="bandwidth ${L2_BW_DOWN}mbit"
    fi
    if modprobe sch_cake 2>/dev/null || tc qdisc help 2>&1 | grep -qi cake; then
        # shellcheck disable=SC2086
        tc qdisc replace dev vxlan0 root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev vxlan0 root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev vxlan0 root fq_codel 2>/dev/null || true
        tc qdisc replace dev "$underlay_dev" root cake besteffort 2>/dev/null || tc qdisc replace dev "$underlay_dev" root fq_codel 2>/dev/null || true
        [[ -n "$wan_if" ]] && { tc qdisc replace dev "$wan_if" root cake besteffort nat 2>/dev/null || tc qdisc replace dev "$wan_if" root fq_codel 2>/dev/null || true; }
    else
        tc qdisc replace dev vxlan0 root fq_codel 2>/dev/null || true
        tc qdisc replace dev "$underlay_dev" root fq_codel 2>/dev/null || true
    fi

    pkill -f "dnsmasq.*bobarev-l2-dnsmasq.pid" 2>/dev/null || true
    rm -f /run/bobarev-l2-dnsmasq.pid
    mkdir -p /var/lib/misc
    exec /usr/sbin/dnsmasq \
        --keep-in-foreground \
        --pid-file=/run/bobarev-l2-dnsmasq.pid \
        --port=0 \
        --interface=vxlan0 \
        --bind-interfaces \
        --dhcp-range="${dhcp_start},${dhcp_end},12h" \
        --dhcp-option="option:router,${gw_cidr%%/*}" \
        --dhcp-option="option:dns-server,${dns_list}" \
        --dhcp-option="26,${mtu}" \
        --dhcp-leasefile=/var/lib/misc/bobarev-l2-dnsmasq.leases \
        --log-facility=-
}

stop_l2() {
    pkill -f "dnsmasq.*bobarev-l2-dnsmasq.pid" 2>/dev/null || true
    ip -4 rule del iif vxlan0 lookup 178 priority 178 2>/dev/null || true
    ip -4 route flush table 178 2>/dev/null || true
    ip link del vxlan0 2>/dev/null || true
    ip link del wg-l2 2>/dev/null || true
    ip link del awg-l2 2>/dev/null || true
    pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
}

case "${1:-start}" in
    start) start_l2 ;;
    stop) stop_l2 ;;
    *) echo "Usage: $0 {start|stop}" >&2; exit 1 ;;
esac
L2_VPS_BIN
    chmod 755 /usr/local/sbin/bobarev-l2-vps
}

l2_vxlan_write_runtime_sbc() {
    cat > /usr/local/sbin/bobarev-l2-bridge <<'L2_SBC_BIN'
#!/usr/bin/env bash
set -euo pipefail
CONFIG="/etc/bobarev-l2/config"
[[ -r "$CONFIG" ]] || { echo "Missing $CONFIG" >&2; exit 1; }
# shellcheck source=/dev/null
source "$CONFIG"

wait_for_ts() {
    local i=0 ts_ip=""
    while (( i < 45 )); do
        ts_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -n "$ts_ip" ]] && ip link show dev tailscale0 >/dev/null 2>&1; then
            echo "$ts_ip"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

start_l2() {
    local transport="${L2_TRANSPORT:-tailscale}"
    local vni="${L2_VNI:-42}"
    local mtu="${L2_MTU:-1220}"
    local lan_if="${L2_LAN_IF:-}"
    [[ -n "$lan_if" ]] || { echo "L2_LAN_IF missing" >&2; exit 1; }

    local underlay_dev="tailscale0"
    local local_underlay_ip=""
    local remote_underlay_ip=""

    if [[ "$transport" == "wireguard" || "$transport" == "wg-wstunnel" ]]; then
        underlay_dev="wg-l2"
        local_underlay_ip="${WG_LOCAL_IP:-10.78.0.2}"
        remote_underlay_ip="${WG_PEER_IP:-10.78.0.1}"
        ip link del wg-l2 2>/dev/null || true
        ip link add wg-l2 type wireguard
        wg set wg-l2 private-key /etc/bobarev-l2/wg.key \
            peer "${WG_PEER_PUB}" endpoint "${WG_ENDPOINT}" allowed-ips "${remote_underlay_ip}/32" persistent-keepalive 20
        ip addr replace "${local_underlay_ip}/24" dev wg-l2
        ip link set dev wg-l2 mtu 1420 txqueuelen 500 up
    elif [[ "$transport" == "amneziawg" ]]; then
        underlay_dev="awg-l2"
        local_underlay_ip="${AWG_LOCAL_IP:-10.78.0.2}"
        remote_underlay_ip="${AWG_PEER_IP:-10.78.0.1}"
        ip link del awg-l2 2>/dev/null || true
        pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
        modprobe amneziawg 2>/dev/null || true
        if ! ip link add awg-l2 type amneziawg 2>/dev/null; then
            local awg_go_bin
            awg_go_bin=$(command -v amneziawg-go || echo /usr/local/bin/amneziawg-go)
            [[ -x "$awg_go_bin" ]] || { echo "amneziawg kernel module and amneziawg-go unavailable" >&2; exit 1; }
            "$awg_go_bin" awg-l2 >/dev/null 2>&1 &
            local i=0
            while (( i < 20 )) && ! ip link show dev awg-l2 >/dev/null 2>&1; do
                sleep 0.25
                i=$((i + 1))
            done
        fi
        local priv_key
        priv_key=$(cat /etc/bobarev-l2/awg.key)
        cat > /etc/bobarev-l2/awg-l2.conf <<EOF_AWG_L2
[Interface]
PrivateKey = ${priv_key}
Jc = ${AWG_JC:-6}
Jmin = ${AWG_JMIN:-50}
Jmax = ${AWG_JMAX:-650}
S1 = ${AWG_S1:-45}
S2 = ${AWG_S2:-90}
H1 = ${AWG_H1:-101234567}
H2 = ${AWG_H2:-301234567}
H3 = ${AWG_H3:-501234567}
H4 = ${AWG_H4:-701234567}

[Peer]
PublicKey = ${AWG_PEER_PUB}
Endpoint = ${AWG_ENDPOINT}
AllowedIPs = ${remote_underlay_ip}/32
PersistentKeepalive = 20
EOF_AWG_L2
        chmod 600 /etc/bobarev-l2/awg-l2.conf
        awg setconf awg-l2 /etc/bobarev-l2/awg-l2.conf
        ip addr replace "${local_underlay_ip}/24" dev awg-l2
        ip link set dev awg-l2 mtu 1420 txqueuelen 500 up
    else
        local_underlay_ip="${TS_LOCAL_IP:-}"
        local detected_ts_ip=""
        detected_ts_ip=$(wait_for_ts || true)
        [[ -n "$detected_ts_ip" ]] && local_underlay_ip="$detected_ts_ip"
        remote_underlay_ip="${TS_PEER_IP:-}"
        [[ -n "$local_underlay_ip" && -n "$remote_underlay_ip" ]] || { echo "Tailscale IPs not ready" >&2; exit 1; }
    fi

    ip addr flush dev "$lan_if" 2>/dev/null || true
    ip link del br0 2>/dev/null || true
    ip link del vxlan0 2>/dev/null || true

    ip link add vxlan0 type vxlan id "$vni" local "$local_underlay_ip" remote "$remote_underlay_ip" dstport 4789 dev "$underlay_dev"
    ip link add name br0 type bridge stp_state 0 forward_delay 0

    ip link set dev "$lan_if" mtu "$mtu" master br0 up
    ip link set dev vxlan0 mtu "$mtu" txqueuelen 500 master br0 up
    ip link set dev br0 mtu "$mtu" txqueuelen 500 up

    if [[ -d /sys/class/net/br0/bridge ]]; then
        echo 0 > /sys/class/net/br0/bridge/nf_call_iptables 2>/dev/null || true
        echo 0 > /sys/class/net/br0/bridge/nf_call_ip6tables 2>/dev/null || true
    fi

    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.vxlan0.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.br0.rp_filter=0 >/dev/null 2>&1 || true
    [[ -d "/sys/class/net/${underlay_dev}" ]] && sysctl -w "net.ipv4.conf.${underlay_dev}.rp_filter=0" >/dev/null 2>&1 || true
    sysctl -p /etc/sysctl.d/99-bobarev-l2.conf >/dev/null 2>&1 || true

    iptables -C FORWARD -i br0 -o br0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i br0 -o br0 -j ACCEPT

    local wan_if=""
    wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')

    if command -v ethtool >/dev/null 2>&1; then
        for ifn in "$lan_if" "$wan_if"; do
            [[ -n "$ifn" && -d "/sys/class/net/$ifn" ]] || continue
            ethtool -K "$ifn" gro on gso on tso on 2>/dev/null || true
            ethtool -G "$ifn" rx 1024 tx 1024 2>/dev/null || true
        done
    fi

    # CPU governor & SMP IRQ affinity
    if [[ "${L2_CPU_PERF:-1}" == "1" ]]; then
        local gov
        for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
            [[ -w "$gov" ]] && echo "performance" > "$gov" 2>/dev/null || true
        done
    fi
    local ncpus=1
    ncpus=$(nproc 2>/dev/null || echo 1)
    if [[ "$ncpus" =~ ^[0-9]+$ && "$ncpus" -gt 1 ]]; then
        local mask_lan="2" mask_wan="2"
        (( ncpus >= 3 )) && mask_wan="4"
        local irq
        for irq in $(grep -E "[[:space:]]${lan_if}" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
            [[ -w "/proc/irq/${irq}/smp_affinity" ]] && echo "$mask_lan" > "/proc/irq/${irq}/smp_affinity" 2>/dev/null || true
        done
        if [[ -n "$wan_if" ]]; then
            for irq in $(grep -E "[[:space:]]${wan_if}" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
                [[ -w "/proc/irq/${irq}/smp_affinity" ]] && echo "$mask_wan" > "/proc/irq/${irq}/smp_affinity" 2>/dev/null || true
            done
        fi
    fi

    local bw_arg=""
    if [[ "${L2_BW_UP:-0}" =~ ^[0-9]+$ && "${L2_BW_UP:-0}" -gt 0 ]]; then
        bw_arg="bandwidth ${L2_BW_UP}mbit"
    fi
    if modprobe sch_cake 2>/dev/null || tc qdisc help 2>&1 | grep -qi cake; then
        # shellcheck disable=SC2086
        tc qdisc replace dev vxlan0 root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev vxlan0 root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev vxlan0 root fq_codel 2>/dev/null || true
        tc qdisc replace dev br0 root cake besteffort 2>/dev/null || tc qdisc replace dev br0 root fq_codel 2>/dev/null || true
        # shellcheck disable=SC2086
        tc qdisc replace dev "$underlay_dev" root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev "$underlay_dev" root cake besteffort ${bw_arg} 2>/dev/null || \
            tc qdisc replace dev "$underlay_dev" root fq_codel 2>/dev/null || true
        if [[ -n "$wan_if" ]]; then
            # shellcheck disable=SC2086
            tc qdisc replace dev "$wan_if" root cake besteffort ${bw_arg} 2>/dev/null || \
                tc qdisc replace dev "$wan_if" root cake besteffort ${bw_arg} 2>/dev/null || \
                tc qdisc replace dev "$wan_if" root fq_codel 2>/dev/null || true
        fi
    else
        for ifn in vxlan0 br0 "$underlay_dev" "$wan_if"; do
            [[ -n "$ifn" && -d "/sys/class/net/$ifn" ]] && tc qdisc replace dev "$ifn" root fq_codel 2>/dev/null || true
        done
    fi

    # Bounce LAN port briefly so connected router (e.g. Google Wi-Fi) requests fresh DHCP lease from VPS
    ip link set dev "$lan_if" down 2>/dev/null || true
    sleep 2
    ip link set dev "$lan_if" up
}

stop_l2() {
    ip link del br0 2>/dev/null || true
    ip link del vxlan0 2>/dev/null || true
    ip link del wg-l2 2>/dev/null || true
    ip link del awg-l2 2>/dev/null || true
    pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
}

case "${1:-start}" in
    start) start_l2 ;;
    stop) stop_l2 ;;
    *) echo "Usage: $0 {start|stop}" >&2; exit 1 ;;
esac
L2_SBC_BIN
    chmod 755 /usr/local/sbin/bobarev-l2-bridge

    cat > /usr/local/sbin/bobarev-l2-watchdog <<'L2_WD_BIN'
#!/usr/bin/env bash
set -euo pipefail
CONFIG="/etc/bobarev-l2/config"
[[ -r "$CONFIG" ]] || exit 0
# shellcheck source=/dev/null
source "$CONFIG"

FAIL_FILE="/run/bobarev-l2-watchdog.fails"
FAILOVER_MARK="/run/bobarev-l2-failover.active"
fails=0
[[ -r "$FAIL_FILE" ]] && fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
[[ "$fails" =~ ^[0-9]+$ ]] || fails=0

peer_check_ip="${TS_PEER_IP:-}"
if [[ "${L2_TRANSPORT:-tailscale}" == "wireguard" || "${L2_TRANSPORT:-tailscale}" == "wg-wstunnel" ]]; then
    peer_check_ip="${WG_PEER_IP:-10.78.0.1}"
elif [[ "${L2_TRANSPORT:-tailscale}" == "amneziawg" ]]; then
    peer_check_ip="${AWG_PEER_IP:-10.78.0.1}"
fi

# If currently in temporary L3 failover, check whether VPS came back
if [[ -f "$FAILOVER_MARK" ]]; then
    local_probe_ip="$peer_check_ip"
    [[ "${L2_TRANSPORT:-tailscale}" == "wireguard" && -n "${WG_ENDPOINT:-}" ]] && local_probe_ip="${WG_ENDPOINT%%:*}"
    [[ "${L2_TRANSPORT:-tailscale}" == "wg-wstunnel" && -n "${WS_REMOTE_HOST:-}" ]] && local_probe_ip="${WS_REMOTE_HOST}"
    [[ "${L2_TRANSPORT:-tailscale}" == "amneziawg" && -n "${AWG_ENDPOINT:-}" ]] && local_probe_ip="${AWG_ENDPOINT%%:*}"
    if [[ -n "$local_probe_ip" ]] && ping -c 2 -W 2 "$local_probe_ip" >/dev/null 2>&1; then
        logger -t bobarev-l2-watchdog "VPS peer $local_probe_ip recovered; switching back from L3 failover to L2 bridge"
        systemctl stop bobarev-router-dhcp.service bobarev-router-v2.service 2>/dev/null || true
        if [[ -n "${L2_LAN_IF:-}" && -f "/etc/systemd/network/05-bobarev-lan-${L2_LAN_IF}.network" ]]; then
            mkdir -p /etc/bobarev-l2/backup
            mv "/etc/systemd/network/05-bobarev-lan-${L2_LAN_IF}.network" "/etc/bobarev-l2/backup/05-bobarev-lan-${L2_LAN_IF}.network.bak"
            networkctl reload 2>/dev/null || true
        fi
        rm -f "$FAILOVER_MARK"
        echo 0 > "$FAIL_FILE"
        systemctl start bobarev-l2-bridge.service || true
    fi
    exit 0
fi

if ! ip link show dev vxlan0 >/dev/null 2>&1 || ! ip link show dev br0 >/dev/null 2>&1; then
    fails=$((fails + 1))
elif [[ -n "$peer_check_ip" ]] && ping -c 2 -W 2 "$peer_check_ip" >/dev/null 2>&1; then
    echo 0 > "$FAIL_FILE"
    exit 0
else
    fails=$((fails + 1))
fi

echo "$fails" > "$FAIL_FILE"
if (( fails == 3 || fails == 6 )); then
    logger -t bobarev-l2-watchdog "L2 bridge unreachable ($fails consecutive checks); restarting bobarev-l2-bridge.service"
    [[ "${L2_TRANSPORT:-}" == "wg-wstunnel" ]] && systemctl restart bobarev-wstunnel.service 2>/dev/null || true
    systemctl restart bobarev-l2-bridge.service || true
elif (( fails >= 10 )) && [[ "${L2_AUTO_FAILOVER:-0}" == "1" ]] && [[ -f /etc/bobarev-router-v2/config ]]; then
    logger -t bobarev-l2-watchdog "VPS unreachable for $fails checks (~10m); activating temporary L3 failover (bobarev-router-v2)"
    systemctl stop bobarev-l2-bridge.service 2>/dev/null || true
    if [[ -n "${L2_LAN_IF:-}" && -f "/etc/bobarev-l2/backup/05-bobarev-lan-${L2_LAN_IF}.network.bak" ]]; then
        mv "/etc/bobarev-l2/backup/05-bobarev-lan-${L2_LAN_IF}.network.bak" "/etc/systemd/network/05-bobarev-lan-${L2_LAN_IF}.network"
        networkctl reload 2>/dev/null || true
    fi
    systemctl start bobarev-router-v2.service 2>/dev/null || true
    [[ -f /etc/systemd/system/bobarev-router-dhcp.service ]] && systemctl start bobarev-router-dhcp.service 2>/dev/null || true
    touch "$FAILOVER_MARK"
    echo 0 > "$FAIL_FILE"
fi
L2_WD_BIN
    chmod 755 /usr/local/sbin/bobarev-l2-watchdog
}


l2_vxlan_write_runtime_ru() {
    cat > /usr/local/sbin/bobarev-l2-ru <<'L2_RU_BIN'
#!/usr/bin/env bash
set -euo pipefail
CONFIG="/etc/bobarev-l2/config"
[[ -r "$CONFIG" ]] || { echo "Missing $CONFIG" >&2; exit 1; }
# shellcheck source=/dev/null
source "$CONFIG"

wait_for_ts() {
    local i=0 ts_ip=""
    while (( i < 45 )); do
        ts_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -n "$ts_ip" ]] && ip link show dev tailscale0 >/dev/null 2>&1; then
            echo "$ts_ip"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

start_l2() {
    local transport="${L2_TRANSPORT:-tailscale}"
    local vni="${L2_VNI:-42}"
    local mtu="${L2_MTU:-1220}"
    local ru_ip="${L2_RU_IP:-10.77.0.2}"
    local gw_ip="${L2_GW_IP:-10.77.0.1}"

    local underlay_dev="tailscale0"
    local local_underlay_ip=""
    local remote_underlay_ip=""

    if [[ "$transport" == "wireguard" || "$transport" == "wg-wstunnel" ]]; then
        underlay_dev="wg-l2"
        local_underlay_ip="${WG_LOCAL_IP:-10.78.0.2}"
        remote_underlay_ip="${WG_PEER_IP:-10.78.0.1}"
        ip link del wg-l2 2>/dev/null || true
        ip link add wg-l2 type wireguard
        wg set wg-l2 private-key /etc/bobarev-l2/wg.key \
            peer "${WG_PEER_PUB}" endpoint "${WG_ENDPOINT}" allowed-ips "${remote_underlay_ip}/32" persistent-keepalive 20
        ip addr replace "${local_underlay_ip}/24" dev wg-l2
        ip link set dev wg-l2 mtu 1420 txqueuelen 500 up
    elif [[ "$transport" == "amneziawg" ]]; then
        underlay_dev="awg-l2"
        local_underlay_ip="${AWG_LOCAL_IP:-10.78.0.2}"
        remote_underlay_ip="${AWG_PEER_IP:-10.78.0.1}"
        ip link del awg-l2 2>/dev/null || true
        pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
        modprobe amneziawg 2>/dev/null || true
        if ! ip link add awg-l2 type amneziawg 2>/dev/null; then
            local awg_go_bin
            awg_go_bin=$(command -v amneziawg-go || echo /usr/local/bin/amneziawg-go)
            [[ -x "$awg_go_bin" ]] || { echo "amneziawg kernel module and amneziawg-go unavailable" >&2; exit 1; }
            "$awg_go_bin" awg-l2 >/dev/null 2>&1 &
            local i=0
            while (( i < 20 )) && ! ip link show dev awg-l2 >/dev/null 2>&1; do
                sleep 0.25
                i=$((i + 1))
            done
        fi
        local priv_key
        priv_key=$(cat /etc/bobarev-l2/awg.key)
        cat > /etc/bobarev-l2/awg-l2.conf <<EOF_AWG_L2
[Interface]
PrivateKey = ${priv_key}
Jc = ${AWG_JC:-6}
Jmin = ${AWG_JMIN:-50}
Jmax = ${AWG_JMAX:-650}
S1 = ${AWG_S1:-45}
S2 = ${AWG_S2:-90}
H1 = ${AWG_H1:-101234567}
H2 = ${AWG_H2:-301234567}
H3 = ${AWG_H3:-501234567}
H4 = ${AWG_H4:-701234567}

[Peer]
PublicKey = ${AWG_PEER_PUB}
Endpoint = ${AWG_ENDPOINT}
AllowedIPs = ${remote_underlay_ip}/32
PersistentKeepalive = 20
EOF_AWG_L2
        chmod 600 /etc/bobarev-l2/awg-l2.conf
        awg setconf awg-l2 /etc/bobarev-l2/awg-l2.conf
        ip addr replace "${local_underlay_ip}/24" dev awg-l2
        ip link set dev awg-l2 mtu 1420 txqueuelen 500 up
    else
        local_underlay_ip="${TS_LOCAL_IP:-}"
        local detected_ts_ip=""
        detected_ts_ip=$(wait_for_ts || true)
        [[ -n "$detected_ts_ip" ]] && local_underlay_ip="$detected_ts_ip"
        remote_underlay_ip="${TS_PEER_IP:-}"
        [[ -n "$local_underlay_ip" && -n "$remote_underlay_ip" ]] || { echo "Tailscale IPs not ready" >&2; exit 1; }
    fi

    ip link del vxlan0 2>/dev/null || true
    ip link add vxlan0 type vxlan id "$vni" local "$local_underlay_ip" remote "$remote_underlay_ip" dstport 4789 dev "$underlay_dev"
    ip link set dev vxlan0 mtu "$mtu" txqueuelen 500 up
    ip addr replace "${ru_ip}/24" dev vxlan0

    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.vxlan0.rp_filter=0 >/dev/null 2>&1 || true
    [[ -d "/sys/class/net/${underlay_dev}" ]] && sysctl -w "net.ipv4.conf.${underlay_dev}.rp_filter=0" >/dev/null 2>&1 || true
    sysctl -p /etc/sysctl.d/99-bobarev-l2.conf >/dev/null 2>&1 || true

    # Policy routing table 177: only traffic bound to L2_RU_IP (Xray sendThrough) exits via L2 VXLAN
    ip -4 route replace default via "$gw_ip" dev vxlan0 table 177
    ip -4 rule del from "$ru_ip" lookup 177 priority 177 2>/dev/null || true
    ip -4 rule add from "$ru_ip" lookup 177 priority 177

    if modprobe sch_cake 2>/dev/null || tc qdisc help 2>&1 | grep -qi cake; then
        tc qdisc replace dev vxlan0 root cake besteffort 2>/dev/null || tc qdisc replace dev vxlan0 root fq_codel 2>/dev/null || true
        tc qdisc replace dev "$underlay_dev" root cake besteffort 2>/dev/null || tc qdisc replace dev "$underlay_dev" root fq_codel 2>/dev/null || true
    else
        tc qdisc replace dev vxlan0 root fq_codel 2>/dev/null || true
        tc qdisc replace dev "$underlay_dev" root fq_codel 2>/dev/null || true
    fi
}

stop_l2() {
    if [[ -r /etc/bobarev-l2/config ]]; then
        # shellcheck source=/dev/null
        source /etc/bobarev-l2/config || true
        [[ -n "${L2_RU_IP:-}" ]] && ip -4 rule del from "${L2_RU_IP}" lookup 177 priority 177 2>/dev/null || true
    fi
    ip -4 route flush table 177 2>/dev/null || true
    ip link del vxlan0 2>/dev/null || true
    ip link del wg-l2 2>/dev/null || true
    ip link del awg-l2 2>/dev/null || true
    pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
}

case "${1:-start}" in
    start) start_l2 ;;
    stop) stop_l2 ;;
    *) echo "Usage: $0 {start|stop}" >&2; exit 1 ;;
esac
L2_RU_BIN
    chmod 755 /usr/local/sbin/bobarev-l2-ru

    cat > /usr/local/sbin/bobarev-l2-ru-watchdog <<'L2_RU_WD'
#!/usr/bin/env bash
set -euo pipefail
CONFIG="/etc/bobarev-l2/config"
[[ -r "$CONFIG" ]] || exit 0
# shellcheck source=/dev/null
source "$CONFIG"
[[ "${ROLE:-}" == "ru-relay" ]] || exit 0

FAIL_FILE="/run/bobarev-l2-ru-wd.fails"
fails=0
[[ -r "$FAIL_FILE" ]] && fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
[[ "$fails" =~ ^[0-9]+$ ]] || fails=0

gw_ip="${L2_GW_IP:-10.77.0.1}"
ru_ip="${L2_RU_IP:-10.77.0.2}"

if ip link show dev vxlan0 >/dev/null 2>&1 && ping -c 2 -W 2 -I "$ru_ip" "$gw_ip" >/dev/null 2>&1; then
    echo 0 > "$FAIL_FILE"
    exit 0
fi

fails=$((fails + 1))
echo "$fails" > "$FAIL_FILE"
if (( fails >= 2 )); then
    logger -t bobarev-l2-ru-watchdog "L2 cascade gateway $gw_ip unreachable (${fails}x); restarting bobarev-l2-ru.service"
    echo 0 > "$FAIL_FILE"
    [[ "${L2_TRANSPORT:-}" == "wg-wstunnel" ]] && systemctl restart bobarev-wstunnel.service 2>/dev/null || true
    systemctl restart bobarev-l2-ru.service || true
fi
L2_RU_WD
    chmod 755 /usr/local/sbin/bobarev-l2-ru-watchdog
}

l2_vxlan_bind_xray() {
    local bind_ip="${1:-}"
    local cfg="/etc/xray/config.json"
    [[ -f "$cfg" ]] || return 1
    cp -a "$cfg" "${cfg}.l2bak" 2>/dev/null || true
    python3 - "$cfg" "$bind_ip" <<'PY_XRAY_L2'
import json, sys
cfg_path, bind_ip = sys.argv[1], sys.argv[2]
with open(cfg_path, "r", encoding="utf-8") as f:
    data = json.load(f)
changed = False
for ob in data.get("outbounds", []):
    if ob.get("protocol") == "freedom":
        if bind_ip:
            if ob.get("sendThrough") != bind_ip:
                ob["sendThrough"] = bind_ip
                changed = True
        else:
            if "sendThrough" in ob:
                del ob["sendThrough"]
                changed = True
if changed:
    with open(cfg_path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
PY_XRAY_L2
    if systemctl is-active --quiet bobarev-xray.service 2>/dev/null || systemctl is-enabled --quiet bobarev-xray.service 2>/dev/null; then
        systemctl restart bobarev-xray.service 2>/dev/null || true
    fi
}

ensure_wstunnel_installed() {
    if command -v wstunnel >/dev/null 2>&1 || [[ -x /usr/local/bin/wstunnel ]]; then
        return 0
    fi
    local arch=""
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armhf) arch="armv7" ;;
        *) echo -e "${C_RED}Неподдерживаемая архитектура для wstunnel: $(uname -m)${C_RESET}"; return 1 ;;
    esac
    echo -e "${C_BLUE}Загрузка актуального релиза wstunnel (${arch})...${C_RESET}"
    local ver="" tmp_dir=""
    ver=$(curl -fsSL --max-time 15 "https://api.github.com/repos/erebe/wstunnel/releases/latest" 2>/dev/null | grep -oP '"tag_name": "\K[^"]+' | head -n1 || true)
    [[ -n "$ver" ]] || ver="v10.1.7"
    tmp_dir=$(mktemp -d)
    local url="https://github.com/erebe/wstunnel/releases/download/${ver}/wstunnel_${ver#v}_linux_${arch}.tar.gz"
    if ! curl -fsSL --max-time 60 "$url" -o "${tmp_dir}/wstunnel.tar.gz" 2>/dev/null; then
        rm -rf "$tmp_dir"
        echo -e "${C_RED}Не удалось скачать wstunnel (${url}).${C_RESET}"
        return 1
    fi
    tar -xzf "${tmp_dir}/wstunnel.tar.gz" -C "$tmp_dir" wstunnel
    install -m 755 "${tmp_dir}/wstunnel" /usr/local/bin/wstunnel
    rm -rf "$tmp_dir"
    echo -e "${C_GREEN}wstunnel ${ver} установлен в /usr/local/bin/wstunnel${C_RESET}"
}

l2_vxlan_prepare_clean_slate() {
    local keep_wstunnel="${1:-0}"
    echo -e "${C_BLUE}Очистка предыдущего L2-слоя (tailscale0 и SSH остаются активны)...${C_RESET}"
    systemctl stop bobarev-l2-watchdog.timer bobarev-l2-ru-watchdog.timer 2>/dev/null || true
    systemctl stop bobarev-l2-vps.service bobarev-l2-dns.service bobarev-l2-bridge.service bobarev-l2-ru.service 2>/dev/null || true
    if [[ "$keep_wstunnel" != "1" ]]; then
        systemctl disable --now bobarev-wstunnel.service 2>/dev/null || true
    else
        systemctl stop bobarev-wstunnel.service 2>/dev/null || true
    fi
    pkill -f "dnsmasq.*bobarev-l2-dnsmasq.pid" 2>/dev/null || true
    pkill -f "amneziawg-go.*awg-l2" 2>/dev/null || true
    ip link del vxlan0 2>/dev/null || true
    ip link del wg-l2 2>/dev/null || true
    ip link del awg-l2 2>/dev/null || true
    ip -4 rule del iif vxlan0 lookup 178 priority 178 2>/dev/null || true
    ip -4 route flush table 178 2>/dev/null || true
    ip -4 route flush table 177 2>/dev/null || true
}

l2_vxlan_setup_wstunnel_service() {
    local role="$1" wg_port="$2" ws_port="$3" ws_token="$4" ws_remote_host="${5:-}"
    local exec_cmd=""
    if [[ "$role" == "vps" ]]; then
        exec_cmd="/usr/local/bin/wstunnel server --restrict-to 127.0.0.1:${wg_port} --restrict-http-upgrade-path-prefix ${ws_token} wss://0.0.0.0:${ws_port}"
    else
        exec_cmd="/usr/local/bin/wstunnel client --http-upgrade-path-prefix ${ws_token} -L udp://${wg_port}:127.0.0.1:${wg_port}?timeout_sec=0 wss://${ws_remote_host}:${ws_port}"
    fi
    cat > /etc/systemd/system/bobarev-wstunnel.service <<UNIT_WS
[Unit]
Description=Bobarev wstunnel TCP/WSS transport for L2 (${role})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT_WS
    systemctl daemon-reload
    systemctl unmask bobarev-wstunnel.service 2>/dev/null || true
    systemctl enable bobarev-wstunnel.service
    systemctl restart bobarev-wstunnel.service
}

l2_vxlan_setup_ru_relay() {
    echo -e "${C_CYAN}=== НАСТРОЙКА VPS РФ (КАСКАД: VLESS-XRAY -> L2 VXLAN -> ЗАРУБЕЖНЫЙ VPS) ===${C_RESET}"
    local t_choice="tailscale"
    smart_menu "Транспорт под L2 VXLAN (VPS РФ)" "Выберите нижний шифрованный транспорт:" 16 "${WT_WIDTH:-85}" 4 t_choice \
        "tailscale" "Tailscale P2P (простой, NAT traversal, MTU 1220)" \
        "amneziawg" "AmneziaWG (обфускация от ТСПУ/DPI, 1 UDP-порт, MTU 1370)" \
        "wireguard" "Ядерный WireGuard (макс. скорость, MTU 1370)" \
        "wg-wstunnel" "WireGuard + wstunnel (TCP 8443, если убили UDP)" || return 0

    local ts_local="" peer_ip="" wg_pub="" wg_peer_pub="" wg_endpoint="" wg_local_ip="10.78.0.2" wg_port="51822"
    local ws_port="8443" ws_token="" ws_remote_host=""
    local awg_pub="" awg_peer_pub="" awg_endpoint="" awg_params="" awg_local_ip="10.78.0.2"
    local awg_s1="45" awg_s2="90" awg_h1="101234567" awg_h2="301234567" awg_h3="501234567" awg_h4="701234567"
    local default_mtu="1220"

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        ensure_wstunnel_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        echo -e "Публичный ключ WireGuard этого VPS РФ: ${C_GREEN}${wg_pub}${C_RESET}"
        prompt_default "IP или домен Зарубежного VPS (для wss://):" "" ws_remote_host
        [[ "$MODULE_CANCELED" == true || -z "$ws_remote_host" ]] && return 0
        prompt_default "TCP-порт wstunnel на Зарубежном VPS:" "8443" ws_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        prompt_default "Секретный токен wstunnel (WS_TOKEN с Зарубежного VPS):" "" ws_token
        [[ "$MODULE_CANCELED" == true || -z "$ws_token" ]] && return 0
        prompt_default "Публичный ключ WireGuard Зарубежного VPS:" "" wg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$wg_peer_pub" ]] && return 0
        prompt_default "Локальный UDP-порт WireGuard (совпадает с сервером):" "51822" wg_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        wg_endpoint="127.0.0.1:${wg_port}"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" wg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    elif [[ "$t_choice" == "wireguard" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        echo -e "Публичный ключ WireGuard этого VPS РФ: ${C_GREEN}${wg_pub}${C_RESET}"
        prompt_default "Публичный ключ WireGuard Зарубежного VPS:" "" wg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$wg_peer_pub" ]] && return 0
        prompt_default "Endpoint Зарубежного VPS (IP:51822):" "" wg_endpoint
        [[ "$MODULE_CANCELED" == true || -z "$wg_endpoint" ]] && return 0
        local wg_local_ip="10.78.0.2"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" wg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    elif [[ "$t_choice" == "amneziawg" ]]; then
        default_mtu="1370"
        ensure_amneziawg_31_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/awg.key ]]; then
            awg genkey | tee /etc/bobarev-l2/awg.key >/dev/null
            chmod 600 /etc/bobarev-l2/awg.key
        fi
        awg_pub=$(awg pubkey < /etc/bobarev-l2/awg.key)
        echo -e "Публичный ключ AmneziaWG этого VPS РФ: ${C_GREEN}${awg_pub}${C_RESET}"
        prompt_default "Публичный ключ AmneziaWG Зарубежного VPS:" "" awg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$awg_peer_pub" ]] && return 0
        prompt_default "Endpoint Зарубежного VPS (IP:51823):" "" awg_endpoint
        [[ "$MODULE_CANCELED" == true || -z "$awg_endpoint" ]] && return 0
        prompt_default "Параметры обфускации Зарубежного VPS (S1:S2:H1:H2:H3:H4):" "" awg_params
        [[ "$MODULE_CANCELED" == true || -z "$awg_params" ]] && return 0
        IFS=':' read -r awg_s1 awg_s2 awg_h1 awg_h2 awg_h3 awg_h4 <<< "$awg_params"
        local awg_local_ip="10.78.0.2"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" awg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    else
        if ! command -v tailscale >/dev/null 2>&1; then
            echo -e "${C_RED}Tailscale не установлен. Сначала настройте пункт 3 (Tailscale).${C_RESET}"
            return 1
        fi
        ts_local=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -z "$ts_local" ]]; then
            echo -e "${C_RED}У этого VPS нет Tailscale IPv4. Подключите Tailscale.${C_RESET}"
            return 1
        fi
        echo -e "Локальный Tailscale IPv4 VPS РФ: ${C_GREEN}${ts_local}${C_RESET}"
        l2_vxlan_pick_peer_ip "Tailscale IPv4 Зарубежного VPS (L2 Master)" "" peer_ip || return 0
    fi

    local old_ru_ip=""
    if [[ -r /etc/bobarev-l2/config ]]; then
        old_ru_ip=$(grep -E '^L2_RU_IP=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    fi
    local vni="42" mtu="$default_mtu" ru_ip="${old_ru_ip:-10.77.0.2}" gw_ip="10.77.0.1"
    prompt_default "VXLAN VNI (должен совпадать с Зарубежным VPS):" "42" vni
    [[ "$MODULE_CANCELED" == true ]] && return 0

    if [[ -z "$old_ru_ip" && "$t_choice" == "tailscale" && -n "$ts_local" && -n "$peer_ip" ]]; then
        echo -e "${C_BLUE}Сканирование занятых L2-адресов на Зарубежном VPS (10.77.0.2..15, до 3 сек)...${C_RESET}"
        if command -v ufw >/dev/null 2>&1; then
            ufw allow in on tailscale0 proto udp to any port 4789 >/dev/null 2>&1 || true
        fi
        sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv4.conf.tailscale0.rp_filter=0 >/dev/null 2>&1 || true
        ip link del vxlan0-probe 2>/dev/null || true
        if ip link add vxlan0-probe type vxlan id "$vni" local "$ts_local" remote "$peer_ip" dstport 4789 dev tailscale0 2>/dev/null; then
            sysctl -w net.ipv4.conf.vxlan0-probe.rp_filter=0 >/dev/null 2>&1 || true
            ip link set dev vxlan0-probe mtu "$default_mtu" up 2>/dev/null || true
            ip addr replace 10.77.0.250/24 dev vxlan0-probe 2>/dev/null || true
            if ping -c 4 -i 0.5 -W 1 10.77.0.1 >/dev/null 2>&1; then
                local _oct _busy_list="" _free_ip=""
                for _oct in $(seq 2 15); do
                    ping -c 2 -i 0.4 -W 1 "10.77.0.${_oct}" >/dev/null 2>&1 &
                done
                wait
                for _oct in $(seq 2 15); do
                    if ip neigh show dev vxlan0-probe 2>/dev/null | grep -qE "^10\.77\.0\.${_oct}[[:space:]].*lladdr"; then
                        _busy_list="${_busy_list} 10.77.0.${_oct}"
                    elif [[ -z "$_free_ip" ]]; then
                        _free_ip="10.77.0.${_oct}"
                    fi
                done
                if [[ -n "$_free_ip" ]]; then
                    ru_ip="$_free_ip"
                    [[ -n "$_busy_list" ]] && echo -e "Заняты в L2:${C_YELLOW}${_busy_list}${C_RESET}"
                    echo -e "Рекомендуемый свободный адрес: ${C_GREEN}${ru_ip}${C_RESET}"
                fi
            else
                echo -e "${C_YELLOW}Шлюз 10.77.0.1 пока не ответил — оставлю адрес по умолчанию (${ru_ip}).${C_RESET}"
            fi
            ip link del vxlan0-probe 2>/dev/null || true
        fi
    fi

    prompt_default "Локальный L2-адрес этого VPS РФ (вне DHCP-пула .50-.150):" "$ru_ip" ru_ip
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "Шлюз Зарубежного VPS (L2 Master):" "10.77.0.1" gw_ip
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "MTU для vxlan0 (${default_mtu} оптимально):" "$default_mtu" mtu
    [[ "$MODULE_CANCELED" == true ]] && return 0

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_prepare_clean_slate 1
    else
        l2_vxlan_prepare_clean_slate 0
    fi

    mkdir -p /etc/bobarev-l2
    cat > /etc/bobarev-l2/config <<CONF_L2_RU
ROLE="ru-relay"
L2_TRANSPORT="${t_choice}"
TS_LOCAL_IP="${ts_local}"
TS_PEER_IP="${peer_ip}"
WG_LOCAL_IP="${wg_local_ip}"
WG_PEER_IP="10.78.0.1"
WG_PORT="${wg_port}"
WG_PEER_PUB="${wg_peer_pub}"
WG_ENDPOINT="${wg_endpoint}"
WS_PORT="${ws_port}"
WS_TOKEN="${ws_token}"
WS_REMOTE_HOST="${ws_remote_host}"
AWG_LOCAL_IP="${awg_local_ip}"
AWG_PEER_IP="10.78.0.1"
AWG_PEER_PUB="${awg_peer_pub}"
AWG_ENDPOINT="${awg_endpoint}"
AWG_JC="6"
AWG_JMIN="50"
AWG_JMAX="650"
AWG_S1="${awg_s1}"
AWG_S2="${awg_s2}"
AWG_H1="${awg_h1}"
AWG_H2="${awg_h2}"
AWG_H3="${awg_h3}"
AWG_H4="${awg_h4}"
L2_VNI="${vni}"
L2_MTU="${mtu}"
L2_RU_IP="${ru_ip}"
L2_GW_IP="${gw_ip}"
L2_BW_DOWN="0"
L2_BW_UP="0"
CONF_L2_RU
    chmod 600 /etc/bobarev-l2/config

    l2_vxlan_write_runtime_ru

    if command -v ufw >/dev/null 2>&1; then
        ufw allow in on tailscale0 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on wg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on awg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
    fi

    cat > /etc/systemd/system/bobarev-l2-ru.service <<'UNIT_L2_RU'
[Unit]
Description=Bobarev L2 VXLAN RU Relay (vxlan0 + table 177 for Xray)
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/bobarev-l2-ru start
ExecStop=/usr/local/sbin/bobarev-l2-ru stop

[Install]
WantedBy=multi-user.target
UNIT_L2_RU

    cat > /etc/systemd/system/bobarev-l2-ru-watchdog.service <<'UNIT_L2_RU_WD'
[Unit]
Description=Bobarev L2 VXLAN RU Relay Watchdog Check
After=bobarev-l2-ru.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bobarev-l2-ru-watchdog
UNIT_L2_RU_WD

    cat > /etc/systemd/system/bobarev-l2-ru-watchdog.timer <<'TIMER_L2_RU_WD'
[Unit]
Description=Bobarev L2 VXLAN RU Relay Watchdog Timer (every 60s)

[Timer]
OnBootSec=90s
OnUnitActiveSec=60s
AccuracySec=10s

[Install]
WantedBy=timers.target
TIMER_L2_RU_WD

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_setup_wstunnel_service "ru-relay" "$wg_port" "$ws_port" "$ws_token" "$ws_remote_host"
    fi
    l2_vxlan_apply_optimizations "sbc" "" "0" "0" "0"
    systemctl daemon-reload
    systemctl unmask bobarev-l2-ru.service 2>/dev/null || true
    systemctl enable bobarev-l2-ru.service
    systemctl restart bobarev-l2-ru.service
    systemctl enable bobarev-l2-ru-watchdog.timer
    systemctl restart bobarev-l2-ru-watchdog.timer

    if [[ -f /etc/xray/config.json ]]; then
        l2_vxlan_bind_xray "$ru_ip"
        echo -e "${C_GREEN}Xray (/etc/xray/config.json) привязан к L2-выходу (${ru_ip}) и перезапущен!${C_RESET}"
    else
        echo -e "${C_YELLOW}Файл /etc/xray/config.json не найден. Установите VLESS (Пункт 2 -> 1) и повторно запустите этот пункт для привязки Xray.${C_RESET}"
    fi

    echo -e "${C_BLUE}Проверка выхода в интернет через L2 VXLAN (${ru_ip} -> ${gw_ip}):${C_RESET}"
    local ext_ip=""
    ext_ip=$(curl -4 -sS --max-time 6 --interface "$ru_ip" https://ifconfig.me 2>/dev/null || true)
    if [[ -n "$ext_ip" ]]; then
        echo -e "Внешний IP через L2-каскад: ${C_GREEN}${ext_ip}${C_RESET}"
    else
        echo -e "${C_YELLOW}Не удалось получить ответ через ${ru_ip} — проверьте, что на Зарубежном VPS запущен L2 Master (пункт 1).${C_RESET}"
    fi
}

l2_vxlan_setup_adblock_dns_vps() {
    echo -e "${C_CYAN}=== ФИЛЬТРУЮЩИЙ DNS НА 10.77.0.1 (VPS) ===${C_RESET}"
    if ! command -v dnsmasq >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsmasq-base >/dev/null
    fi
    mkdir -p /etc/bobarev-l2
    local hosts_file="/etc/bobarev-l2/adblock.hosts"
    echo -e "${C_BLUE}Загрузка списка блокировки рекламы/трекеров (StevenBlack hosts)...${C_RESET}"
    if curl -fsSL --max-time 20 "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts" -o "${hosts_file}.tmp" 2>/dev/null && [[ -s "${hosts_file}.tmp" ]]; then
        grep -E '^0\.0\.0\.0[[:space:]]+' "${hosts_file}.tmp" | grep -vE '0\.0\.0\.0$' > "$hosts_file" || mv "${hosts_file}.tmp" "$hosts_file"
        rm -f "${hosts_file}.tmp"
    else
        echo -e "${C_YELLOW}Не удалось скачать внешний список; создан пустой ${hosts_file} (можно пополнять вручную).${C_RESET}"
        touch "$hosts_file"
    fi

    local upstream1="1.1.1.1" upstream2="9.9.9.9"
    prompt_default "Upstream DNS #1:" "1.1.1.1" upstream1
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "Upstream DNS #2:" "9.9.9.9" upstream2
    [[ "$MODULE_CANCELED" == true ]] && return 0

    cat > /etc/bobarev-l2/dns.conf <<DNS_CONF
listen-address=10.77.0.1
bind-interfaces
port=53
no-resolv
server=${upstream1}
server=${upstream2}
cache-size=4096
addn-hosts=${hosts_file}
DNS_CONF

    cat > /etc/systemd/system/bobarev-l2-dns.service <<'UNIT_L2_DNS'
[Unit]
Description=Bobarev L2 Filtering DNS on 10.77.0.1
After=bobarev-l2-vps.service
Requires=bobarev-l2-vps.service

[Service]
Type=simple
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --pid-file=/run/bobarev-l2-dns.pid --conf-file=/etc/bobarev-l2/dns.conf
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT_L2_DNS

    if command -v ufw >/dev/null 2>&1; then
        ufw allow in on vxlan0 proto udp to 10.77.0.1 port 53 >/dev/null 2>&1 || true
        ufw allow in on vxlan0 proto tcp to 10.77.0.1 port 53 >/dev/null 2>&1 || true
    fi

    if [[ -f /etc/bobarev-l2/config ]]; then
        if grep -qE '^L2_DNS=' /etc/bobarev-l2/config; then
            sed -i 's|^L2_DNS=.*|L2_DNS="10.77.0.1"|' /etc/bobarev-l2/config
        else
            echo 'L2_DNS="10.77.0.1"' >> /etc/bobarev-l2/config
        fi
    fi

    systemctl daemon-reload
    systemctl enable bobarev-l2-dns.service
    systemctl restart bobarev-l2-vps.service 2>/dev/null || true
    systemctl restart bobarev-l2-dns.service

    local count=0
    count=$(wc -l < "$hosts_file" 2>/dev/null || echo 0)
    echo -e "${C_GREEN}Фильтрующий DNS на 10.77.0.1:53 запущен (загружено правил: ${count})!${C_RESET}"
}

l2_vxlan_setup_vps() {
    echo -e "${C_CYAN}=== НАСТРОЙКА L2 VXLAN MASTER (VPS) ===${C_RESET}"
    local old_ts_peers="" old_wg_peers="" old_awg_peers="" old_wg_port="51822" old_awg_port="51823"
    local old_ws_port="8443" old_ws_token=""
    local old_vni="42" old_mtu="" old_dns="1.1.1.1,8.8.8.8" old_bw_down="0" old_transport=""
    if [[ -r /etc/bobarev-l2/config ]]; then
        old_transport=$(grep -E '^L2_TRANSPORT=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_ts_peers=$(grep -E '^TS_PEER_IP=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_wg_peers=$(grep -E '^WG_PEER_PUB=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_awg_peers=$(grep -E '^AWG_PEER_PUB=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_wg_port=$(grep -E '^WG_PORT=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_awg_port=$(grep -E '^AWG_PORT=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_ws_port=$(grep -E '^WS_PORT=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_ws_token=$(grep -E '^WS_TOKEN=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_vni=$(grep -E '^L2_VNI=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_mtu=$(grep -E '^L2_MTU=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_dns=$(grep -E '^L2_DNS=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        old_bw_down=$(grep -E '^L2_BW_DOWN=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        local live_vxlan_ips=""
        live_vxlan_ips=$(ip -4 neigh show dev vxlan0 2>/dev/null | awk '{print $1 " (" $NF ")"}' | tr '\n' ' ' || true)
        [[ -n "$old_transport" ]] && echo -e "Текущий транспорт: ${C_YELLOW}${old_transport}${C_RESET}"
        [[ -n "$live_vxlan_ips" ]] && echo -e "Активные L2-соседи (vxlan0): ${C_GREEN}${live_vxlan_ips}${C_RESET}"
    fi

    local t_choice="tailscale"
    smart_menu "Транспорт под L2 VXLAN (VPS)" "Выберите нижний шифрованный транспорт:" 16 "${WT_WIDTH:-85}" 4 t_choice \
        "tailscale" "Tailscale P2P (простой, NAT traversal, MTU 1220)" \
        "amneziawg" "AmneziaWG (обфускация от ТСПУ/DPI, 1 UDP-порт, MTU 1370)" \
        "wireguard" "Ядерный WireGuard (макс. скорость на ARM, MTU 1370)" \
        "wg-wstunnel" "WireGuard + wstunnel (TCP 8443, если убили UDP)" || return 0

    local ts_local="" peer_ip="" wg_pub="" wg_peer_pub="" wg_port="${old_wg_port:-51822}"
    local ws_port="${old_ws_port:-8443}" ws_token="${old_ws_token:-}"
    local awg_pub="" awg_peer_pub="" awg_port="${old_awg_port:-51823}"
    local awg_s1="" awg_s2="" awg_h1="" awg_h2="" awg_h3="" awg_h4=""
    local default_mtu="1220"

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        ensure_wstunnel_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        [[ -z "$ws_token" ]] && ws_token=$(openssl rand -hex 16 2>/dev/null || head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
        echo -e "Публичный ключ WireGuard этого VPS: ${C_GREEN}${wg_pub}${C_RESET}"
        echo -e "Секретный токен wstunnel (WS_TOKEN): ${C_CYAN}${ws_token}${C_RESET}"
        prompt_default "TCP-порт wstunnel (wss://):" "${ws_port:-8443}" ws_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        prompt_default "Внутренний UDP-порт WireGuard (127.0.0.1):" "${wg_port:-51822}" wg_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        if [[ -n "$old_wg_peers" ]]; then
            local -a _warr=()
            IFS=',' read -ra _warr <<< "$old_wg_peers"
            local _wn=${#_warr[@]}
            echo -e "Уже настроено WG-пиров: ${C_CYAN}${_wn}${C_RESET} (заняты 10.78.0.2..10.78.0.$((_wn + 1))). Следующий свободный: ${C_GREEN}10.78.0.$((_wn + 2))${C_RESET}"
            if prompt_yn "Добавить новый ключ WireGuard к существующим (не удаляя старых)?" "true"; then
                local new_wg_pub=""
                prompt_default "Новый публичный ключ WG (получит 10.78.0.$((_wn + 2))):" "" new_wg_pub
                [[ "$MODULE_CANCELED" == true ]] && return 0
                new_wg_pub="${new_wg_pub//[[:space:]]/}"
                if [[ -n "$new_wg_pub" ]]; then
                    wg_peer_pub="${old_wg_peers},${new_wg_pub}"
                else
                    wg_peer_pub="$old_wg_peers"
                fi
            fi
        fi
        if [[ -z "$wg_peer_pub" ]]; then
            prompt_default "Публичный ключ(и) клиентов WG (Enter = пропустить и добавить после настройки клиента):" "" wg_peer_pub
            [[ "$MODULE_CANCELED" == true ]] && return 0
            wg_peer_pub="${wg_peer_pub//[[:space:]]/}"
        fi
    elif [[ "$t_choice" == "wireguard" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        echo -e "Публичный ключ WireGuard этого VPS: ${C_GREEN}${wg_pub}${C_RESET}"
        prompt_default "Порт UDP для WireGuard L2:" "${wg_port:-51822}" wg_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        if [[ -n "$old_wg_peers" ]]; then
            local -a _warr=()
            IFS=',' read -ra _warr <<< "$old_wg_peers"
            local _wn=${#_warr[@]}
            echo -e "Уже настроено WG-пиров: ${C_CYAN}${_wn}${C_RESET} (заняты 10.78.0.2..10.78.0.$((_wn + 1))). Следующий свободный: ${C_GREEN}10.78.0.$((_wn + 2))${C_RESET}"
            if prompt_yn "Добавить новый ключ WireGuard к существующим (не удаляя старых)?" "true"; then
                local new_wg_pub=""
                prompt_default "Новый публичный ключ WG (получит 10.78.0.$((_wn + 2))):" "" new_wg_pub
                [[ "$MODULE_CANCELED" == true ]] && return 0
                new_wg_pub="${new_wg_pub//[[:space:]]/}"
                if [[ -n "$new_wg_pub" ]]; then
                    wg_peer_pub="${old_wg_peers},${new_wg_pub}"
                else
                    wg_peer_pub="$old_wg_peers"
                fi
            fi
        fi
        if [[ -z "$wg_peer_pub" ]]; then
            prompt_default "Публичный ключ(и) клиентов WG (Enter = пропустить и добавить после настройки клиента):" "" wg_peer_pub
            [[ "$MODULE_CANCELED" == true ]] && return 0
            wg_peer_pub="${wg_peer_pub//[[:space:]]/}"
        fi
    elif [[ "$t_choice" == "amneziawg" ]]; then
        default_mtu="1370"
        ensure_amneziawg_31_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/awg.key ]]; then
            awg genkey | tee /etc/bobarev-l2/awg.key >/dev/null
            chmod 600 /etc/bobarev-l2/awg.key
        fi
        awg_pub=$(awg pubkey < /etc/bobarev-l2/awg.key)
        if [[ -r /etc/bobarev-l2/config ]]; then
            awg_s1=$(grep -E '^AWG_S1=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
            awg_s2=$(grep -E '^AWG_S2=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
            awg_h1=$(grep -E '^AWG_H1=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
            awg_h2=$(grep -E '^AWG_H2=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
            awg_h3=$(grep -E '^AWG_H3=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
            awg_h4=$(grep -E '^AWG_H4=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
        fi
        if [[ -z "$awg_s1" || -z "$awg_h1" ]]; then
            awg_s1=$(( (RANDOM % 70) + 20 ))
            awg_s2=$(( (RANDOM % 70) + 25 ))
            [[ $((awg_s1 + 56)) -eq "$awg_s2" ]] && awg_s2=$((awg_s2 + 7))
            awg_h1=$(( 100000000 + RANDOM * 1000 + (RANDOM % 999) ))
            awg_h2=$(( 300000000 + RANDOM * 1000 + (RANDOM % 999) ))
            awg_h3=$(( 500000000 + RANDOM * 1000 + (RANDOM % 999) ))
            awg_h4=$(( 700000000 + RANDOM * 1000 + (RANDOM % 999) ))
        fi
        echo -e "Публичный ключ AmneziaWG этого VPS: ${C_GREEN}${awg_pub}${C_RESET}"
        echo -e "Параметры обфускации (S1:S2:H1:H2:H3:H4): ${C_CYAN}${awg_s1}:${awg_s2}:${awg_h1}:${awg_h2}:${awg_h3}:${awg_h4}${C_RESET}"
        prompt_default "Порт UDP для AmneziaWG L2:" "${awg_port:-51823}" awg_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        if [[ -n "$old_awg_peers" ]]; then
            local -a _aarr=()
            IFS=',' read -ra _aarr <<< "$old_awg_peers"
            local _an=${#_aarr[@]}
            echo -e "Уже настроено AWG-пиров: ${C_CYAN}${_an}${C_RESET} (заняты 10.78.0.2..10.78.0.$((_an + 1))). Следующий свободный: ${C_GREEN}10.78.0.$((_an + 2))${C_RESET}"
            if prompt_yn "Добавить новый ключ AmneziaWG к существующим (не удаляя старых)?" "true"; then
                local new_awg_pub=""
                prompt_default "Новый публичный ключ AWG (получит 10.78.0.$((_an + 2))):" "" new_awg_pub
                [[ "$MODULE_CANCELED" == true ]] && return 0
                new_awg_pub="${new_awg_pub//[[:space:]]/}"
                if [[ -n "$new_awg_pub" ]]; then
                    awg_peer_pub="${old_awg_peers},${new_awg_pub}"
                else
                    awg_peer_pub="$old_awg_peers"
                fi
            fi
        fi
        if [[ -z "$awg_peer_pub" ]]; then
            prompt_default "Публичный ключ(и) клиентов AWG (Enter = пропустить и добавить после настройки клиента):" "" awg_peer_pub
            [[ "$MODULE_CANCELED" == true ]] && return 0
            awg_peer_pub="${awg_peer_pub//[[:space:]]/}"
        fi
    else
        if ! command -v tailscale >/dev/null 2>&1; then
            echo -e "${C_RED}Tailscale не установлен. Сначала настройте пункт 3 (Tailscale).${C_RESET}"
            return 1
        fi
        ts_local=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -z "$ts_local" ]]; then
            echo -e "${C_RED}У этого VPS нет Tailscale IPv4. Подключите Tailscale.${C_RESET}"
            return 1
        fi
        echo -e "Локальный Tailscale IPv4 VPS: ${C_GREEN}${ts_local}${C_RESET}"
        if [[ -n "$old_ts_peers" ]]; then
            echo -e "Текущие пиры Tailscale на L2 Master: ${C_CYAN}${old_ts_peers}${C_RESET}"
            if prompt_yn "Добавить ещё одного Tailscale-пира к существующим?" "true"; then
                local add_ts_peer=""
                l2_vxlan_pick_peer_ip "Выберите нового Tailscale-пира для добавления" "" add_ts_peer || return 0
                if [[ ",${old_ts_peers}," == *",${add_ts_peer},"* ]]; then
                    peer_ip="$old_ts_peers"
                else
                    peer_ip="${old_ts_peers},${add_ts_peer}"
                fi
            fi
        fi
        if [[ -z "$peer_ip" ]]; then
            l2_vxlan_pick_peer_ip "Tailscale IPv4 основного пира (NanoPi/SBC или VPS РФ)" "" peer_ip || return 0
            local extra_ts_peers=""
            prompt_default "Доп. Tailscale IPv4 других пиров через запятую (Enter = только один):" "" extra_ts_peers
            [[ "$MODULE_CANCELED" == true ]] && return 0
            extra_ts_peers="${extra_ts_peers//[[:space:]]/}"
            [[ -n "$extra_ts_peers" ]] && peer_ip="${peer_ip},${extra_ts_peers}"
        fi
    fi

    [[ -n "$old_mtu" && "$old_transport" == "$t_choice" ]] && default_mtu="$old_mtu"
    local vni="${old_vni:-42}" mtu="$default_mtu" gw_cidr="10.77.0.1/24" dhcp_start="10.77.0.50" dhcp_end="10.77.0.150" dns_list="${old_dns:-1.1.1.1,8.8.8.8}" bw_down="${old_bw_down:-0}"
    prompt_default "VXLAN VNI (идентификатор туннеля):" "${vni}" vni
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "MTU для vxlan0 (${default_mtu} оптимально):" "$default_mtu" mtu
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "DNS для клиентов (1.1.1.1,8.8.8.8 или 10.77.0.1 для фильтра):" "${dns_list}" dns_list
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "Ограничение исходящего канала CAKE к дому (Мбит/с, 0 = без лимита):" "${bw_down}" bw_down
    [[ "$MODULE_CANCELED" == true ]] && return 0

    local mss=$((mtu - 40))
    local wan_if=""
    wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    local out_if="$wan_if"
    if ip link show dev usque0 >/dev/null 2>&1 || [[ -s /etc/usque/config.json ]]; then
        local out_choice="wan"
        smart_menu "Выход L2-трафика в интернет (VPS)" "Через какой интерфейс выпускать клиентов L2 (vxlan0):" 14 "${WT_WIDTH:-85}" 2 out_choice \
            "wan" "Прямой IP сервера (${wan_if:-WAN})" \
            "usque0" "Cloudflare WARP / MASQUE L3 (usque0)" || return 0
        [[ "$out_choice" == "usque0" ]] && out_if="usque0"
    fi

    if ! command -v dnsmasq >/dev/null 2>&1; then
        echo -e "${C_BLUE}Установка dnsmasq-base (без конфликтующего системного сервиса)...${C_RESET}"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsmasq-base >/dev/null
    fi

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_prepare_clean_slate 1
    else
        l2_vxlan_prepare_clean_slate 0
    fi

    mkdir -p /etc/bobarev-l2
    cat > /etc/bobarev-l2/config <<CONF_L2_VPS
ROLE="vps"
L2_TRANSPORT="${t_choice}"
TS_LOCAL_IP="${ts_local}"
TS_PEER_IP="${peer_ip}"
WG_LOCAL_IP="10.78.0.1"
WG_PEER_IP="10.78.0.2"
WG_PORT="${wg_port}"
WG_PEER_PUB="${wg_peer_pub}"
WS_PORT="${ws_port}"
WS_TOKEN="${ws_token}"
AWG_LOCAL_IP="10.78.0.1"
AWG_PEER_IP="10.78.0.2"
AWG_PORT="${awg_port}"
AWG_PEER_PUB="${awg_peer_pub}"
AWG_JC="6"
AWG_JMIN="50"
AWG_JMAX="650"
AWG_S1="${awg_s1}"
AWG_S2="${awg_s2}"
AWG_H1="${awg_h1}"
AWG_H2="${awg_h2}"
AWG_H3="${awg_h3}"
AWG_H4="${awg_h4}"
L2_VNI="${vni}"
L2_MTU="${mtu}"
L2_MSS="${mss}"
L2_GW_CIDR="${gw_cidr}"
L2_SUBNET="10.77.0.0/24"
L2_DHCP_START="${dhcp_start}"
L2_DHCP_END="${dhcp_end}"
L2_DNS="${dns_list}"
L2_WAN_IF="${wan_if}"
L2_OUT_IF="${out_if}"
L2_BW_DOWN="${bw_down}"
L2_BW_UP="0"
CONF_L2_VPS
    chmod 600 /etc/bobarev-l2/config

    l2_vxlan_write_runtime_vps

    if command -v ufw >/dev/null 2>&1; then
        ufw allow in on tailscale0 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on wg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on awg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
        [[ "$t_choice" == "wireguard" ]] && ufw allow "${wg_port}/udp" >/dev/null 2>&1 || true
        [[ "$t_choice" == "amneziawg" ]] && ufw allow "${awg_port}/udp" >/dev/null 2>&1 || true
        if [[ "$t_choice" == "wg-wstunnel" ]]; then
            ufw allow "${ws_port}/tcp" >/dev/null 2>&1 || true
            ufw delete allow "${wg_port}/udp" >/dev/null 2>&1 || true
            ufw delete allow "${awg_port}/udp" >/dev/null 2>&1 || true
        fi
        ufw allow in on vxlan0 proto udp to any port 67:68 >/dev/null 2>&1 || true
        ufw route allow in on vxlan0 >/dev/null 2>&1 || true
    fi

    cat > /etc/systemd/system/bobarev-l2-vps.service <<'UNIT_L2_VPS'
[Unit]
Description=Bobarev L2 VXLAN VPS Master (vxlan0 + dnsmasq DHCP + NAT + QoS)
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/bobarev-l2-vps start
ExecStop=/usr/local/sbin/bobarev-l2-vps stop
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT_L2_VPS

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_setup_wstunnel_service "vps" "$wg_port" "$ws_port" "$ws_token"
    fi
    l2_vxlan_apply_optimizations "vps" "" "$bw_down" "0" "0"
    systemctl daemon-reload
    systemctl unmask bobarev-l2-vps.service 2>/dev/null || true
    systemctl enable bobarev-l2-vps.service
    systemctl restart bobarev-l2-vps.service

    echo -e "${C_GREEN}L2 VXLAN Master на VPS запущен и перезагружен с новыми параметрами!${C_RESET}"
    if [[ "$t_choice" == "wg-wstunnel" || "$t_choice" == "wireguard" || "$t_choice" == "amneziawg" ]]; then
        echo -e "${C_CYAN}=== ДАННЫЕ ЭТОГО VPS ДЛЯ КЛИЕНТА (NanoPi / VPS РФ) ===${C_RESET}"
        if [[ "$t_choice" == "wg-wstunnel" ]]; then
            echo -e "  TCP-порт wstunnel:  ${C_GREEN}${ws_port}${C_RESET}"
            echo -e "  Секретный WS_TOKEN: ${C_GREEN}${ws_token}${C_RESET}"
            echo -e "  Публичный ключ WG:  ${C_GREEN}${wg_pub}${C_RESET}"
        elif [[ "$t_choice" == "wireguard" ]]; then
            echo -e "  UDP-порт WG:        ${C_GREEN}${wg_port}${C_RESET}"
            echo -e "  Публичный ключ WG:  ${C_GREEN}${wg_pub}${C_RESET}"
        else
            echo -e "  UDP-порт AWG:       ${C_GREEN}${awg_port}${C_RESET}"
            echo -e "  Публичный ключ AWG: ${C_GREEN}${awg_pub}${C_RESET}"
            echo -e "  Обфускация:         ${C_GREEN}${awg_s1}:${awg_s2}:${awg_h1}:${awg_h2}:${awg_h3}:${awg_h4}${C_RESET}"
        fi
        if [[ -z "$wg_peer_pub" && -z "$awg_peer_pub" ]]; then
            echo -e "${C_YELLOW}Следующий шаг: настрой NanoPi / VPS РФ (введи данные выше), скопируй его ключ и запусти этот пункт на VPS ещё раз, чтобы вписать ключ клиента.${C_RESET}"
        fi
    fi
    systemctl --no-pager -l status bobarev-l2-vps.service | head -n 14 || true
}

l2_vxlan_setup_sbc() {
    echo -e "${C_CYAN}=== НАСТРОЙКА L2 VXLAN BRIDGE (SBC / NanoPi) ===${C_RESET}"
    local t_choice="tailscale"
    smart_menu "Транспорт под L2 VXLAN (SBC)" "Выберите нижний шифрованный транспорт:" 16 "${WT_WIDTH:-85}" 4 t_choice \
        "tailscale" "Tailscale P2P (простой, NAT traversal, MTU 1220)" \
        "amneziawg" "AmneziaWG (обфускация от ТСПУ/DPI, 1 UDP-порт, MTU 1370)" \
        "wireguard" "Ядерный WireGuard (макс. скорость на ARM, MTU 1370)" \
        "wg-wstunnel" "WireGuard + wstunnel (TCP 8443, если убили UDP)" || return 0

    local ts_local="" peer_ip="" wg_pub="" wg_peer_pub="" wg_endpoint="" wg_local_ip="10.78.0.2" wg_port="51822"
    local ws_port="8443" ws_token="" ws_remote_host=""
    local awg_pub="" awg_peer_pub="" awg_endpoint="" awg_params="" awg_local_ip="10.78.0.2"
    local awg_s1="45" awg_s2="90" awg_h1="101234567" awg_h2="301234567" awg_h3="501234567" awg_h4="701234567"
    local default_mtu="1220"

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        ensure_wstunnel_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        echo -e "Публичный ключ WireGuard этого SBC: ${C_GREEN}${wg_pub}${C_RESET}"
        prompt_default "IP или домен Зарубежного VPS (для wss://):" "" ws_remote_host
        [[ "$MODULE_CANCELED" == true || -z "$ws_remote_host" ]] && return 0
        prompt_default "TCP-порт wstunnel на Зарубежном VPS:" "8443" ws_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        prompt_default "Секретный токен wstunnel (WS_TOKEN с Зарубежного VPS):" "" ws_token
        [[ "$MODULE_CANCELED" == true || -z "$ws_token" ]] && return 0
        prompt_default "Публичный ключ WireGuard VPS:" "" wg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$wg_peer_pub" ]] && return 0
        prompt_default "Локальный UDP-порт WireGuard (совпадает с сервером):" "51822" wg_port
        [[ "$MODULE_CANCELED" == true ]] && return 0
        wg_endpoint="127.0.0.1:${wg_port}"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" wg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    elif [[ "$t_choice" == "wireguard" ]]; then
        default_mtu="1370"
        if ! command -v wg >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wireguard-tools >/dev/null
        fi
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/wg.key ]]; then
            wg genkey | tee /etc/bobarev-l2/wg.key >/dev/null
            chmod 600 /etc/bobarev-l2/wg.key
        fi
        wg_pub=$(wg pubkey < /etc/bobarev-l2/wg.key)
        echo -e "Публичный ключ WireGuard этого SBC: ${C_GREEN}${wg_pub}${C_RESET}"
        prompt_default "Публичный ключ WireGuard VPS:" "" wg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$wg_peer_pub" ]] && return 0
        prompt_default "Endpoint VPS (IP:51822):" "" wg_endpoint
        [[ "$MODULE_CANCELED" == true || -z "$wg_endpoint" ]] && return 0
        local wg_local_ip="10.78.0.2"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" wg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    elif [[ "$t_choice" == "amneziawg" ]]; then
        default_mtu="1370"
        ensure_amneziawg_31_installed || return 1
        mkdir -p /etc/bobarev-l2
        if [[ ! -s /etc/bobarev-l2/awg.key ]]; then
            awg genkey | tee /etc/bobarev-l2/awg.key >/dev/null
            chmod 600 /etc/bobarev-l2/awg.key
        fi
        awg_pub=$(awg pubkey < /etc/bobarev-l2/awg.key)
        echo -e "Публичный ключ AmneziaWG этого SBC: ${C_GREEN}${awg_pub}${C_RESET}"
        prompt_default "Публичный ключ AmneziaWG VPS:" "" awg_peer_pub
        [[ "$MODULE_CANCELED" == true || -z "$awg_peer_pub" ]] && return 0
        prompt_default "Endpoint VPS (IP:51823):" "" awg_endpoint
        [[ "$MODULE_CANCELED" == true || -z "$awg_endpoint" ]] && return 0
        prompt_default "Параметры обфускации (S1:S2:H1:H2:H3:H4):" "" awg_params
        [[ "$MODULE_CANCELED" == true || -z "$awg_params" ]] && return 0
        IFS=':' read -r awg_s1 awg_s2 awg_h1 awg_h2 awg_h3 awg_h4 <<< "$awg_params"
        local awg_local_ip="10.78.0.2"
        prompt_default "Туннельный IP этого узла (.2 для 1-го, .3 для 2-го и т.д.):" "10.78.0.2" awg_local_ip
        [[ "$MODULE_CANCELED" == true ]] && return 0
    else
        if ! command -v tailscale >/dev/null 2>&1; then
            echo -e "${C_RED}Tailscale не установлен. Сначала настройте пункт 3 (Tailscale).${C_RESET}"
            return 1
        fi
        ts_local=$(tailscale ip -4 2>/dev/null | head -n1 || true)
        if [[ -z "$ts_local" ]]; then
            echo -e "${C_RED}У этого узла нет Tailscale IPv4. Подключите Tailscale.${C_RESET}"
            return 1
        fi
        echo -e "Локальный Tailscale IPv4 шлюза: ${C_GREEN}${ts_local}${C_RESET}"
        l2_vxlan_pick_peer_ip "Tailscale IPv4 VPS-сервера" "" peer_ip || return 0
    fi

    local wan_if=""
    wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    local default_lan=""
    default_lan=$(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -Ev "^(lo|${wan_if:-none}|tailscale0|wg-l2|awg-l2|br0|vxlan0|usque0|docker.*|veth.*)$" | head -n1 || true)

    local lan_if=""
    prompt_default "Физический LAN-порт к роутеру/клиенту (кроме WAN ${wan_if:-?}):" "${default_lan:-enP1p17s0}" lan_if
    [[ "$MODULE_CANCELED" == true ]] && return 0
    if [[ -z "$lan_if" || ! -d "/sys/class/net/$lan_if" ]]; then
        echo -e "${C_RED}Интерфейс '$lan_if' не найден.${C_RESET}"
        return 1
    fi
    if [[ "$lan_if" == "$wan_if" ]]; then
        echo -e "${C_RED}Нельзя добавлять WAN-интерфейс ($wan_if) в L2-мост!${C_RESET}"
        return 1
    fi

    local vni="42" mtu="$default_mtu" bw_up="0" auto_failover="0"
    prompt_default "VXLAN VNI (должен совпадать с VPS):" "42" vni
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "MTU моста br0/vxlan0 (должен совпадать с VPS):" "$default_mtu" mtu
    [[ "$MODULE_CANCELED" == true ]] && return 0
    prompt_default "Ограничение аплоада CAKE (Мбит/с, напр. 92 для канала 99 Мбит/с, 0 = без лимита):" "0" bw_up
    [[ "$MODULE_CANCELED" == true ]] && return 0

    if [[ -f /etc/bobarev-router-v2/config ]] && prompt_yn "Включить авто-откат на L3 через 10 мин при падении VPS (и авто-возврат)?" "true"; then
        auto_failover="1"
    fi

    mkdir -p /etc/bobarev-l2/backup

    # Cleanly stop & disable competing L3 & previous L2 services so they never conflict with br0
    systemctl disable --now bobarev-router-dhcp.service bobarev-router-v2.service dnsmasq.service bobarev-usque-tun.service bobarev-usque-watchdog.timer 2>/dev/null || true
    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_prepare_clean_slate 1
    else
        l2_vxlan_prepare_clean_slate 0
    fi

    # Back up systemd-networkd LAN unit if present and drop stale L3 IP/rule
    local net_unit="/etc/systemd/network/05-bobarev-lan-${lan_if}.network"
    if [[ -f "$net_unit" ]]; then
        mv "$net_unit" "/etc/bobarev-l2/backup/05-bobarev-lan-${lan_if}.network.bak"
        networkctl reload 2>/dev/null || true
    fi
    local old_ip=""
    old_ip=$(ip -4 addr show dev "$lan_if" 2>/dev/null | awk '/inet /{print $2; exit}' || true)
    if [[ -n "$old_ip" ]]; then
        local old_net="${old_ip%.*}.0/24"
        ip -4 rule del to "$old_net" lookup main 2>/dev/null || true
        ip addr del "$old_ip" dev "$lan_if" 2>/dev/null || true
    fi

    cat > /etc/bobarev-l2/config <<CONF_L2_SBC
ROLE="sbc"
L2_TRANSPORT="${t_choice}"
TS_LOCAL_IP="${ts_local}"
TS_PEER_IP="${peer_ip}"
WG_LOCAL_IP="${wg_local_ip}"
WG_PEER_IP="10.78.0.1"
WG_PORT="${wg_port}"
WG_PEER_PUB="${wg_peer_pub}"
WG_ENDPOINT="${wg_endpoint}"
WS_PORT="${ws_port}"
WS_TOKEN="${ws_token}"
WS_REMOTE_HOST="${ws_remote_host}"
AWG_LOCAL_IP="${awg_local_ip}"
AWG_PEER_IP="10.78.0.1"
AWG_PEER_PUB="${awg_peer_pub}"
AWG_ENDPOINT="${awg_endpoint}"
AWG_JC="6"
AWG_JMIN="50"
AWG_JMAX="650"
AWG_S1="${awg_s1}"
AWG_S2="${awg_s2}"
AWG_H1="${awg_h1}"
AWG_H2="${awg_h2}"
AWG_H3="${awg_h3}"
AWG_H4="${awg_h4}"
L2_LAN_IF="${lan_if}"
L2_VNI="${vni}"
L2_MTU="${mtu}"
L2_BW_DOWN="0"
L2_BW_UP="${bw_up}"
L2_CPU_PERF="1"
L2_AUTO_FAILOVER="${auto_failover}"
CONF_L2_SBC
    chmod 600 /etc/bobarev-l2/config

    l2_vxlan_write_runtime_sbc

    if command -v ufw >/dev/null 2>&1; then
        ufw allow in on tailscale0 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on wg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on awg-l2 proto udp to any port 4789 >/dev/null 2>&1 || true
        ufw allow in on vxlan0 proto udp to any port 67:68 >/dev/null 2>&1 || true
    fi

    cat > /etc/systemd/system/bobarev-l2-bridge.service <<'UNIT_L2_SBC'
[Unit]
Description=Bobarev L2 VXLAN Transparent Bridge (vxlan0 + LAN -> br0)
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/bobarev-l2-bridge start
ExecStop=/usr/local/sbin/bobarev-l2-bridge stop

[Install]
WantedBy=multi-user.target
UNIT_L2_SBC

    cat > /etc/systemd/system/bobarev-l2-watchdog.service <<'UNIT_L2_WD'
[Unit]
Description=Bobarev L2 VXLAN Bridge Watchdog Check
After=bobarev-l2-bridge.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bobarev-l2-watchdog
UNIT_L2_WD

    cat > /etc/systemd/system/bobarev-l2-watchdog.timer <<'TIMER_L2_WD'
[Unit]
Description=Bobarev L2 VXLAN Bridge Watchdog Timer (every 60s)

[Timer]
OnBootSec=90s
OnUnitActiveSec=60s
AccuracySec=10s

[Install]
WantedBy=timers.target
TIMER_L2_WD

    if [[ "$t_choice" == "wg-wstunnel" ]]; then
        l2_vxlan_setup_wstunnel_service "sbc" "$wg_port" "$ws_port" "$ws_token" "$ws_remote_host"
    fi
    l2_vxlan_apply_optimizations "sbc" "$lan_if" "0" "$bw_up" "1"
    systemctl daemon-reload
    systemctl unmask bobarev-l2-bridge.service 2>/dev/null || true
    systemctl enable bobarev-l2-bridge.service
    systemctl restart bobarev-l2-bridge.service
    systemctl enable bobarev-l2-watchdog.timer
    systemctl restart bobarev-l2-watchdog.timer

    echo -e "${C_GREEN}L2 VXLAN Bridge на SBC запущен, оптимизирован и защищён watchdog-таймером!${C_RESET}"
    bridge link show 2>/dev/null || true
}

l2_vxlan_status_diag() {
    echo -e "${C_CYAN}=== СТАТУС И ДИАГНОСТИКА L2 VXLAN МОСТА ===${C_RESET}"
    if [[ -r /etc/bobarev-l2/config ]]; then
        echo "--- Конфигурация (/etc/bobarev-l2/config) ---"
        cat /etc/bobarev-l2/config
    else
        echo "Конфигурация /etc/bobarev-l2/config не найдена."
    fi
    echo "--- Службы ---"
    local u st
    for u in bobarev-wstunnel.service bobarev-l2-vps.service bobarev-l2-dns.service bobarev-l2-bridge.service bobarev-l2-ru.service bobarev-l2-watchdog.timer bobarev-l2-ru-watchdog.timer; do
        st=$(systemctl is-active "$u" 2>/dev/null) || [[ -n "$st" ]] || st="inactive"
        printf "%-30s %s\n" "$u" "$st"
    done
    echo "--- Мост и VXLAN ---"
    bridge link show 2>/dev/null || true
    ip -d -s link show vxlan0 2>/dev/null || echo "vxlan0 отсутствует"
    echo "--- FDB (MAC-таблица VXLAN) ---"
    bridge fdb show dev vxlan0 2>/dev/null || true
    echo "--- QoS / TCP ---"
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_mtu_probing 2>/dev/null || true
    for ifn in vxlan0 br0 tailscale0 wg-l2 awg-l2; do
        [[ -d "/sys/class/net/$ifn" ]] && tc qdisc show dev "$ifn" 2>/dev/null || true
    done
    if ip link show dev awg-l2 >/dev/null 2>&1 && command -v awg >/dev/null 2>&1; then
        echo "--- AmneziaWG (awg-l2) ---"
        awg show awg-l2 2>/dev/null || true
    fi
    if [[ -f /var/lib/misc/bobarev-l2-dnsmasq.leases ]]; then
        echo "--- Активные DHCP-лизы (VPS) ---"
        cat /var/lib/misc/bobarev-l2-dnsmasq.leases
    fi
    if [[ -r /etc/bobarev-l2/config ]]; then
        local peer_ip="" mtu_val="1220"
        # shellcheck source=/dev/null
        source /etc/bobarev-l2/config || true
        mtu_val="${L2_MTU:-1220}"
        if [[ "${L2_TRANSPORT:-tailscale}" == "wireguard" || "${L2_TRANSPORT:-tailscale}" == "wg-wstunnel" ]]; then
            peer_ip="${WG_PEER_IP:-}"
        elif [[ "${L2_TRANSPORT:-tailscale}" == "amneziawg" ]]; then
            peer_ip="${AWG_PEER_IP:-}"
        else
            peer_ip="${TS_PEER_IP:-}"
        fi
        if [[ -n "$peer_ip" ]]; then
            local df_size=$((mtu_val - 28))
            local -a p_list=()
            IFS=',' read -ra p_list <<< "$peer_ip"
            local p_one=""
            for p_one in "${p_list[@]}"; do
                p_one="${p_one//[[:space:]]/}"
                [[ -z "$p_one" ]] && continue
                echo "--- Тест пира ($p_one) и Path MTU (${mtu_val}B) ---"
                ping -c 3 -W 2 "$p_one" 2>/dev/null || true
                ping -M do -s "$df_size" -c 2 -W 2 "$p_one" 2>/dev/null || true
            done
        fi
    fi
}

l2_vxlan_switch_to_l3() {
    if ! prompt_yn "Остановить L2 VXLAN мост и (если настроен) вернуть штатный L3-маршрутизатор?" "false"; then
        return 0
    fi
    systemctl disable --now bobarev-l2-watchdog.timer bobarev-l2-ru-watchdog.timer bobarev-l2-bridge.service bobarev-l2-ru.service bobarev-l2-dns.service bobarev-l2-vps.service bobarev-wstunnel.service 2>/dev/null || true
    [[ -f /etc/xray/config.json ]] && l2_vxlan_bind_xray "" 2>/dev/null || true
    rm -f /run/bobarev-l2-failover.active /run/bobarev-l2-watchdog.fails
    if [[ -r /etc/bobarev-l2/config ]]; then
        # shellcheck source=/dev/null
        source /etc/bobarev-l2/config || true
        if [[ -n "${L2_LAN_IF:-}" && -f "/etc/bobarev-l2/backup/05-bobarev-lan-${L2_LAN_IF}.network.bak" ]]; then
            mv "/etc/bobarev-l2/backup/05-bobarev-lan-${L2_LAN_IF}.network.bak" "/etc/systemd/network/05-bobarev-lan-${L2_LAN_IF}.network"
            networkctl reload 2>/dev/null || true
        fi
    fi
    if [[ -f /etc/bobarev-router-v2/config ]]; then
        systemctl enable --now bobarev-router-v2.service 2>/dev/null || true
        [[ -f /etc/systemd/system/bobarev-router-dhcp.service ]] && systemctl enable --now bobarev-router-dhcp.service 2>/dev/null || true
        echo -e "${C_GREEN}L2 отключён, L3-маршрутизатор (bobarev-router-v2) запущен.${C_RESET}"
    else
        echo -e "${C_YELLOW}L2-мост остановлен и отключён.${C_RESET}"
    fi
}

l2_vxlan_toggle_exit() {
    if [[ ! -r /etc/bobarev-l2/config ]]; then
        echo -e "${C_YELLOW}Конфигурация /etc/bobarev-l2/config не найдена.${C_RESET}"
        return 1
    fi
    local role="" cur_out="" wan_if=""
    role=$(grep -E '^ROLE=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    if [[ "$role" != "vps" ]]; then
        echo -e "${C_YELLOW}Переключение выхода доступно только на выходном VPS (L2 Master).${C_RESET}"
        return 1
    fi
    cur_out=$(grep -E '^L2_OUT_IF=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    wan_if=$(grep -E '^L2_WAN_IF=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    [[ -n "$wan_if" ]] || wan_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')

    if ! ip link show dev usque0 >/dev/null 2>&1 && [[ ! -s /etc/usque/config.json ]]; then
        echo -e "${C_YELLOW}Интерфейс usque0 (Cloudflare MASQUE) не найден на этом VPS.${C_RESET}"
        return 1
    fi

    local out_choice="wan"
    smart_menu "Выход L2 Master (текущий: ${cur_out:-$wan_if})" "Выберите интерфейс выхода в интернет для клиентов vxlan0:" 14 "${WT_WIDTH:-85}" 2 out_choice \
        "wan" "Прямой IP сервера (${wan_if:-WAN})" \
        "usque0" "Cloudflare WARP / MASQUE L3 (usque0)" || return 0

    local new_out="${wan_if:-eth0}"
    [[ "$out_choice" == "usque0" ]] && new_out="usque0"
    python3 - /etc/bobarev-l2/config "$new_out" <<'PY_OUT'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
val = sys.argv[2]
txt = p.read_text(encoding="utf-8")
if re.search(r'^L2_OUT_IF=', txt, re.M):
    txt = re.sub(r'^L2_OUT_IF=.*$', f'L2_OUT_IF="{val}"', txt, flags=re.M)
else:
    txt += f'\nL2_OUT_IF="{val}"\n'
p.write_text(txt, encoding="utf-8")
PY_OUT
    systemctl restart bobarev-l2-vps.service
    echo -e "${C_GREEN}Выход L2 Master переключён на '${new_out}' и применён!${C_RESET}"
}

l2_vxlan_remove_peer() {
    if [[ ! -r /etc/bobarev-l2/config ]]; then
        echo -e "${C_YELLOW}Конфигурация /etc/bobarev-l2/config не найдена.${C_RESET}"
        return 1
    fi
    local role="" transport="" field="" raw=""
    role=$(grep -E '^ROLE=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    if [[ "$role" != "vps" ]]; then
        echo -e "${C_YELLOW}Управление пирами доступно только на выходном VPS (L2 Master).${C_RESET}"
        return 1
    fi
    transport=$(grep -E '^L2_TRANSPORT=' /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    transport="${transport:-tailscale}"
    case "$transport" in
        wireguard|wg-wstunnel) field="WG_PEER_PUB" ;;
        amneziawg) field="AWG_PEER_PUB" ;;
        *) field="TS_PEER_IP" ;;
    esac
    raw=$(grep -E "^${field}=" /etc/bobarev-l2/config | cut -d'"' -f2 || true)
    local -a items=() menu_args=()
    IFS=',' read -ra items <<< "$raw"
    local -a clean_items=()
    local it=""
    for it in "${items[@]}"; do
        it="${it//[[:space:]]/}"
        [[ -n "$it" ]] && clean_items+=("$it")
    done
    if (( ${#clean_items[@]} <= 1 )); then
        echo -e "${C_YELLOW}В списке всего ${#clean_items[@]} пир (${clean_items[0]:-нет}). Для полного отключения используйте «Остановить L2 мост».${C_RESET}"
        return 0
    fi
    local i=0 label=""
    for it in "${clean_items[@]}"; do
        if [[ "$transport" == "tailscale" ]]; then
            label="Tailscale IP: $it"
        else
            label="10.78.0.$((i + 2)) (${it:0:14}...)"
        fi
        menu_args+=("$i" "$label")
        i=$((i + 1))
    done
    local pick=""
    smart_menu "Удалить пира с L2 Master (${transport})" "Выберите пира для удаления:" 16 "${WT_WIDTH:-85}" "${#clean_items[@]}" pick "${menu_args[@]}" || return 0
    if ! prompt_yn "Удалить выбранного пира и перезапустить L2 Master?" "false"; then
        return 0
    fi
    local -a updated=()
    i=0
    for it in "${clean_items[@]}"; do
        [[ "$i" == "$pick" ]] || updated+=("$it")
        i=$((i + 1))
    done
    local new_val=""
    new_val=$(IFS=','; echo "${updated[*]}")
    python3 - /etc/bobarev-l2/config "$field" "$new_val" <<'PY_REM'
import pathlib, re, sys
p, fld, val = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
txt = p.read_text(encoding="utf-8")
txt = re.sub(rf'^{fld}=.*$', f'{fld}="{val}"', txt, flags=re.M)
p.write_text(txt, encoding="utf-8")
PY_REM
    systemctl restart bobarev-l2-vps.service
    echo -e "${C_GREEN}Пир удалён, bobarev-l2-vps.service перезапущен.${C_RESET}"
}

manage_l2_vxlan_bridge_menu() {
    local l2_choice=""
    while true; do
        if ! smart_menu "L2 VXLAN мост (VPS <-> SBC)" "Прозрачный Ethernet-мост для LAN/SBC (Tailscale/AWG/WG + CAKE + IRQ + Failover):" 20 "${WT_WIDTH:-85}" 9 l2_choice \
            1 "Настроить VPS-сервер (L2 Master: VXLAN + DHCP + NAT + QoS)" \
            2 "Настроить SBC/NanoPi (L2 Bridge: VXLAN + br0 + Watchdog + IRQ)" \
            3 "Статус, пинг, FDB/DHCP и диагностика MTU" \
            4 "Переприменить оптимизации (BBR + CAKE + IRQ + ethtool)" \
            5 "Настроить фильтрующий DNS на 10.77.0.1 (VPS Adblock)" \
            6 "Остановить L2 мост / Вернуться на L3 маршрутизатор" \
            7 "Переключить выход L2 Master (Прямой WAN <-> usque0)" \
            8 "Удалить пира с L2 Master" \
            0 "Назад"; then
            return 0
        fi
        case "$l2_choice" in
            0) return 0 ;;
            1) l2_vxlan_setup_vps || true; pause_enter ;;
            2) l2_vxlan_setup_sbc || true; pause_enter ;;
            3) l2_vxlan_status_diag || true; pause_enter ;;
            4)
                if [[ -r /etc/bobarev-l2/config ]]; then
                    # shellcheck source=/dev/null
                    source /etc/bobarev-l2/config || true
                    l2_vxlan_apply_optimizations "${ROLE:-sbc}" "${L2_LAN_IF:-}" "${L2_BW_DOWN:-0}" "${L2_BW_UP:-0}" "${L2_CPU_PERF:-1}"
                else
                    l2_vxlan_apply_optimizations "sbc" "" "0" "0" "1"
                fi
                echo -e "${C_GREEN}Оптимизации (BBR, CAKE/nat, IRQ, ethtool, sysctl) применены.${C_RESET}"
                pause_enter
                ;;
            5) l2_vxlan_setup_adblock_dns_vps || true; pause_enter ;;
            6) l2_vxlan_switch_to_l3 || true; pause_enter ;;
            7) l2_vxlan_toggle_exit || true; pause_enter ;;
            8) l2_vxlan_remove_peer || true; pause_enter ;;
        esac
    done
}

manage_l2_vxlan_cascade_menu() {
    local c_choice=""
    while true; do
        if ! smart_menu "Каскад: VLESS-XHTTP + L2 VXLAN (TS/AWG/WG)" "Цепочка: Клиент -> VLESS (VPS РФ) -> L2 VXLAN -> Зарубежный VPS:" 18 "${WT_WIDTH:-85}" 7 c_choice \
            1 "Настроить Зарубежный VPS (L2 Master: VXLAN + NAT + QoS)" \
            2 "Настроить VPS РФ (Каскад: VLESS-Xray -> L2 VXLAN -> Зарубеж)" \
            3 "Переключить выход L2 Master (Прямой WAN <-> usque0)" \
            4 "Удалить пира с L2 Master" \
            5 "Статус, пинг, FDB и диагностика MTU" \
            6 "Отвязать Xray / Остановить L2-каскад" \
            0 "Назад"; then
            return 0
        fi
        case "$c_choice" in
            0) return 0 ;;
            1) l2_vxlan_setup_vps || true; pause_enter ;;
            2) l2_vxlan_setup_ru_relay || true; pause_enter ;;
            3) l2_vxlan_toggle_exit || true; pause_enter ;;
            4) l2_vxlan_remove_peer || true; pause_enter ;;
            5) l2_vxlan_status_diag || true; pause_enter ;;
            6) l2_vxlan_switch_to_l3 || true; pause_enter ;;
        esac
    done
}

mod_router_sbc() {
 local choice=''
 while true; do
  smart_menu 'Режим локального маршрутизатора' 'Выберите режим L3 или L2 VXLAN мост.' 15 "${WT_WIDTH:-85}" 4 choice 1 'Статус L3 маршрутизатора' 2 'Настроить L3 маршрутизатор' 3 'L2 VXLAN мост (VPS <-> SBC поверх Tailscale/AWG/WG)' 0 'Назад' || return 0
  case "$choice" in
   0) return 0 ;;
   1) if [[ -f /etc/bobarev-router-v2/config ]]; then
       cat /etc/bobarev-router-v2/config
       ip -4 rule show
       iptables -w 5 -nvL BR2_FWD --line-numbers 2>/dev/null || true
       local dhcp_svc="bobarev-router-dhcp.service"
       if grep -qE '^DHCP_OWNER=["'"'"']?existing["'"'"']?$' /etc/bobarev-router-v2/config 2>/dev/null; then
        dhcp_svc="dnsmasq.service"
       fi
       systemctl --no-pager -l status bobarev-router-v2.service "$dhcp_svc" || true
      else echo 'Маршрутизатор не настроен. Выберите «Настроить».'; fi
      pause_enter ;;
   2) mod_router_sbc_setup || true; pause_enter ;;
   3) manage_l2_vxlan_bridge_menu || true ;;
  esac
 done
}
br29_scan() {
 python3 - "$@" <<'BR29_SCAN'
import sys,json,subprocess,ipaddress,re,pathlib

def get(args):
 try:return json.loads(subprocess.check_output(args,stderr=subprocess.DEVNULL,text=True))
 except (subprocess.SubprocessError,ValueError,OSError):return []

def suggest(links,routes,selected,preferred=None):
 blocked=[]
 for r in routes:
  dst=r.get('dst','default')
  if dst=='default' or r.get('type')=='throw':continue
  try:n=ipaddress.ip_network(dst,strict=False)
  except ValueError:continue
  if n.version!=4:continue
  # Host/local entries for selected LAN are allowed when reusing its
  # connected network.
  if r.get('dev') in selected:continue
  blocked.append(n)
 for l in links:
  if l['ifname'] in selected:continue
  for a in l.get('addr_info',[]):
   if a.get('family')=='inet':blocked.append(ipaddress.ip_network(a['local']+'/'+str(a['prefixlen']),strict=False))
 used=[];result=[]
 for index,name in enumerate(selected):
  existing=[]
  for l in links:
   if l['ifname']==name:
    existing=[a['local'] for a in l.get('addr_info',[]) if a.get('family')=='inet' and a.get('prefixlen')==24]
  choices=[]
  if preferred and name in preferred:choices.append(preferred[name])
  choices+=existing
  choices += [f'192.168.{i}.1' for i in range(50,255)]
  choices += [f'10.77.{i}.1' for i in range(256)]
  chosen=None
  for addr in choices:
   try:x=ipaddress.IPv4Interface(addr+'/24')
   except ValueError:continue
   if not x.ip.is_private or x.ip in (x.network.network_address,x.network.broadcast_address):continue
   if any(x.network.overlaps(n) for n in blocked+used):continue
   chosen=x;break
  if chosen is None:raise ValueError('Нет свободной предложенной подсети; требуется ручной выбор')
  used.append(chosen.network);host=int(str(chosen.ip).split('.')[-1]);prefix=str(chosen.network.network_address).rsplit('.',1)[0]
  if not 50<=host<=200:lo,hi=50,200
  elif 254-host>=host-1:lo,hi=host+1,254
  else:lo,hi=1,host-1
  result.append([name,str(chosen.ip),f'{prefix}.{lo}',f'{prefix}.{hi}'])
 return result

def main():
 links=get(['ip','-j','-4','addr','show']); mainroutes=get(['ip','-j','-4','route','show','table','main']); routes=get(['ip','-j','-4','route','show','table','all'])
 wans=list(dict.fromkeys(r['dev'] for r in mainroutes if r.get('dst')=='default' and r.get('dev') and not re.match(r'^(tailscale|wg|tun|tap|warp)',r['dev'])))
 dns=[]
 try:
  text=pathlib.Path('/etc/bobarev-router-v2/dhcp.conf').read_text()
  dns=re.findall(r'^server=([0-9.]+)$',text,re.M)
 except OSError:pass
 # Stored subnet preferences are parsed as data, not executed.
 preferred={};saved=[]
 try:
  text=pathlib.Path('/etc/bobarev-router-v2/config').read_text()
  ls=re.search(r'^LANS=\(([^\n]*)\)',text,re.M);ads=re.search(r'^ADDRS=\(([^\n]*)\)',text,re.M)
  if ls and ads:
   names=re.findall(r'[A-Za-z0-9_.-]+',ls[1]);addresses=re.findall(r'\d+\.\d+\.\d+\.\d+',ads[1]);preferred=dict(zip(names,addresses));saved=names
  else:
   l=re.search(r'^LAN=([A-Za-z0-9_.-]+)',text,re.M);a=re.search(r'^ADDR=([0-9.]+)',text,re.M)
   if l and a:preferred[l[1]]=a[1];saved=[l[1]]
 except OSError:pass
 inventory=[]
 for l in links:
  n=l['ifname'];state=l.get('operstate','UNKNOWN').lower();addrs=[a['local']+'/'+str(a['prefixlen']) for a in l.get('addr_info',[]) if a.get('family')=='inet']
  path=pathlib.Path('/sys/class/net',n)
  kind='physical' if (path/'device').exists() else 'bridge' if (path/'bridge').exists() else 'virtual'
  tunnel=bool(re.match(r'^(tailscale|wg|tun|tap|warp)',n))
  role='WAN: найден основной выход' if n in wans else 'VPN: виртуальный туннель' if tunnel else 'порт/мост для клиентской сети' if kind in ('physical','bridge') else 'виртуальный интерфейс'
  status='есть линк' if state=='up' else 'нет Ethernet-статуса (для VPN нормально)' if state=='unknown' else state
  inventory.append({'name':n,'kind':kind,'tunnel':tunnel,'wan':n in wans,'saved':n in saved,'description':role+'; '+status+'; IPv4 '+(','.join(addrs) or 'нет')})
 data={'links':links,'routes':routes,'interfaces':inventory,'wans':wans,'preferred':preferred,'dns':','.join(dict.fromkeys(dns)) or '1.1.1.1,8.8.8.8','dhcp': bool(re.search(r'^dhcp-range=', pathlib.Path('/etc/bobarev-router-v2/dhcp.conf').read_text(), re.M)) if pathlib.Path('/etc/bobarev-router-v2/dhcp.conf').exists() else True}
 if sys.argv[1:2]==['suggest']:
  incoming=json.loads(sys.argv[2]);print(json.dumps(suggest(incoming['links'],incoming['routes'],sys.argv[3:],incoming.get('preferred')),ensure_ascii=False))
 else:print(json.dumps(data,ensure_ascii=False))
if __name__=='__main__':main()
BR29_SCAN
}

mod_router_sbc_setup() {
 local selected='' custom='' out='' gw='' dns='' dhcp=true node='' dev='' state='' addr='' first='' last='' mode='' answer='' p='' rows='[]' i=0 scan='' suggestions='' row='' role='' flag='' preferred='' wanted='' detected=''
 local -a options=() lans=() addrs=() starts=() ends=() exits=() fields=()
 scan=$(br29_scan) || return 1
 dns=$(python3 -c 'import json,sys;print(json.loads(sys.argv[1])["dns"])' "$scan") || return 1
 smart_menu 'Режим локального маршрутизатора' 'Шаг 1. КУДА отправлять интернет-трафик клиентов? После этого выберем порт, КУДА подключены сами клиенты.' 18 "${WT_WIDTH:-85}" 3 mode WAN 'Прямо через WAN — чистый IP' EXISTING 'Через VPN / другой существующий интерфейс' CUSTOM 'Через интерфейс, который укажу вручную' || return 0
 if [[ "$mode" == CUSTOM ]]; then
  br26_input 'Имя выходного интерфейса. Если его ещё нет, применение будет отложено.' '' out || return 0
 else
  while IFS=$'\t' read -r dev role; do
   [[ -n "$dev" ]] && exits+=("$dev" "$role")
  done < <(python3 - "$scan" "$mode" <<'BR29_OUTPUTS'
import json,sys
d=json.loads(sys.argv[1])
for x in d['interfaces']:
 if x['name']=='lo':continue
 if sys.argv[2]=='WAN' and not x['wan']:continue
 print(x['name']+'\t'+x['description'])
BR29_OUTPUTS
 )
  ((${#exits[@]})) || { echo 'WAN не обнаружен. Выберите CUSTOM и укажите интерфейс и шлюз вручную.'; return 1; }
  smart_menu 'Режим локального маршрутизатора' 'Выход в интернет. WAN определён по основному маршруту системы. Для VPN состояние unknown само по себе не является ошибкой.' 21 "${WT_WIDTH:-85}" 8 out "${exits[@]}" || return 0
 fi
 [[ "$out" =~ ^[A-Za-z0-9_.-]{1,15}$ && "$out" != lo ]] || { echo 'Неверное имя выхода'; return 1; }
 if [[ "$out" == tailscale0 ]]; then
  detected=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(next((p.get("HostName","")+" "+next((ip for ip in p.get("TailscaleIPs",[]) if ":" not in ip),"") for p in d.get("Peer",{}).values() if p.get("ExitNode")),"не выбран"))' 2>/dev/null) || detected='не определён'
  br26_input "Exit node сейчас: $detected. Пустое поле — оставить текущий. Для смены укажите IP или имя." '' node || return 0
  [[ "$node" != -* && "$node" != *[[:space:]]* ]] || return 1
  if [[ -z "$node" ]]; then node=$(ts42_current_exit) || node=''; fi
  [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || { echo 'Нет выбранного выхода. Укажите явный IP/hostname; пустое значение не сохраняется.'; return 1; }
  nm_yes "Сохраняем выход $node и восстанавливаем при загрузке? Для отмены позже используйте раздел Tailscale." || return 0

 else
  gw=$(ip -4 route show table main default dev "$out" 2>/dev/null | awk '/via/ && !found {print $3;found=1}') || true
  br26_input "Шлюз выхода $out. Найденный адрес уже подставлен. Для VPN без шлюза оставьте пустым." "$gw" gw || return 0
  [[ "$mode" != WAN || -n "$gw" ]] || { echo 'Для WAN нужен IPv4 шлюз'; return 1; }
 fi
 while IFS=$'\t' read -r dev role flag; do
  [[ -n "$dev" ]] && options+=("$dev" "$role" "$flag")
 done < <(python3 - "$scan" "$out" <<'BR29_LANS'
import json,sys
d=json.loads(sys.argv[1]);out=sys.argv[2]
xs=[x for x in d['interfaces'] if x['name'] not in ('lo',out) and not x['wan'] and not x['tunnel'] and x['kind'] in ('physical','bridge')]
for x in xs:
 on=x['saved'] or (len(xs)==1)
 print(x['name']+'\t'+x['description']+'\t'+('ON' if on else 'OFF'))
BR29_LANS
 )
 options+=(CUSTOM 'Ручной LAN (расширенный вариант)' OFF)
 selected=$(whiptail --checklist --separate-output "Шаг 2. ОТКУДА приходит трафик? Выберите порт к клиентам/коммутатору/второму роутеру (обычно LAN на корпусе). Выход $out исключён. Пробел = [*]. Надпись на корпусе по имени Linux достоверно не определяется; сверяйте адреса/линк. VPN и найденный WAN скрыты." 24 "${WT_WIDTH:-85}" 8 "${options[@]}" 3>&1 1>&2 2>&3) || return 0
 while IFS= read -r dev; do
  [[ -n "$dev" ]] || continue
  if [[ "$dev" == CUSTOM ]]; then
   br26_input 'LAN-интерфейсы через пробел. Ручной выбор: проверьте, что это не ваш выход в интернет/SSH.' '' custom || return 0
   local -a manual=(); read -ra manual <<< "$custom";lans+=("${manual[@]}")
  else lans+=("$dev");fi
 done <<< "$selected"
 ((${#lans[@]}>=1 && ${#lans[@]}<=16)) || { echo 'Выберите хотя бы один LAN (не более 16)'; return 1; }
 for dev in "${lans[@]}"; do
  [[ "$dev" =~ ^[A-Za-z0-9_.-]{1,15}$ && "$dev" != lo && "$dev" != "$out" ]] || { echo 'LAN и выход должны быть разными'; return 1; }
 done
 # Warn for manual reassignment of known WAN/VPN rather than silently
 # treating it as LAN.
 wanted=$(python3 - "$scan" "${lans[@]}" <<'BR29_WARN'
import json,sys
names=set(sys.argv[2:]);d=json.loads(sys.argv[1])
print(', '.join(x['name'] for x in d['interfaces'] if x['name'] in names and (x['wan'] or x['tunnel'])))
BR29_WARN
 )
 if [[ -n "$wanted" ]]; then
  echo "Автоматическое назначение WAN/VPN ролью LAN запрещено: $wanted"; return 1
 fi
 suggestions=$(br29_scan suggest "$scan" "${lans[@]}") || return 1
 for i in "${!lans[@]}"; do
  dev=${lans[i]}; mapfile -t fields < <(python3 -c 'import json,sys;print("\n".join(json.loads(sys.argv[1])[int(sys.argv[2])][1:]))' "$suggestions" "$i")
  br26_input "LAN $dev → выход $out. Это локальный адрес маршрутизатора, НЕ публичный IP. Предложение по найденным сетям: ${fields[0]}/24. Enter — принять." "${fields[0]}" addr || return 0
  if [[ "$addr" == "${fields[0]}" ]]; then first=${fields[1]};last=${fields[2]}
  else
   row=$(python3 - "$addr" <<'BR29_POOL'
import sys,ipaddress
x=ipaddress.IPv4Interface(sys.argv[1]+'/24');h=int(str(x.ip).split('.')[-1]);p=str(x.network.network_address).rsplit('.',1)[0]
if not 50<=h<=200:a,b=50,200
elif 254-h>=h-1:a,b=h+1,254
else:a,b=1,h-1
print(f'{p}.{a} {p}.{b}')
BR29_POOL
 ) || return 1
   read -r first last <<< "$row"
  fi
  br26_input "LAN $dev: начало адресов, выдаваемых клиентам (DHCP)." "$first" first || return 0
  br26_input "LAN $dev: конец адресов, выдаваемых клиентам (DHCP)." "$last" last || return 0
  addrs+=("$addr");starts+=("$first");ends+=("$last")
 done
 local dhcp_owner=managed
 if systemctl is-active --quiet dnsmasq.service; then
  smart_menu 'Владелец DHCP/DNS' 'Сохранить работающий dnsmasq? LAN/адреса должны соответствовать его конфигу. Миграция использует новый DNS/MTU и отдельные аренды.' 18 "${WT_WIDTH:-85}" 2 dhcp_owner existing 'Сохранить существующий (рекомендуется)' managed 'Использовать отдельный DHCP/DNS скрипта' || return 0
 fi
 if [[ "$dhcp_owner" == existing ]]; then
  local dr r_start r_end answer
  dr=$(br48_dnsmasq_range) || dr=''
  if [[ "$dr" =~ ^[0-9.]+[[:space:]]+[0-9.]+$ && ${#lans[@]} -eq 1 ]]; then
   read -r r_start r_end <<< "$dr"
   if [[ "$r_start" != "${starts[0]}" || "$r_end" != "${ends[0]}" ]]; then
    smart_menu 'DHCP: диапазон dnsmasq' "В работающем dnsmasq найден диапазон: $r_start - $r_end.
В мастере указан: ${starts[0]} - ${ends[0]}.
Для режима «Сохранить существующий» рекомендуется использовать диапазон dnsmasq." 20 "${WT_WIDTH:-85}" 2 answer adopt 'Использовать диапазон dnsmasq (рекомендуется)' keep 'Оставить значения мастера' || return 0
    if [[ "$answer" == adopt ]]; then starts[0]=$r_start; ends[0]=$r_end; fi
   fi
  fi
 fi
 local mss=true dns_redirect=false
 smart_menu 'MSS clamping' 'Подрезка MSS для TCP через туннель. Уменьшает риск зависаний из-за фрагментации при MTU 1420.' 20 "${WT_WIDTH:-85}" 2 mss true 'Включить (рекомендуется)' false 'Выключить' || return 0
 smart_menu 'DNS-redirect' 'Перенаправлять UDP/TCP 53 клиентов на этот шлюз? Полезно, если на клиентах жёстко прописан DNS. Работает только в режиме маршрутизатора.' 20 "${WT_WIDTH:-85}" 2 dns_redirect true 'Включить' false 'Выключить (по умолчанию)' || return 0
 if [[ "$dhcp_owner" == managed ]]; then
 local -a dhcp_options=()
 if [[ $(python3 -c 'import json,sys;print(json.loads(sys.argv[1])["dhcp"])' "$scan") == False ]]; then
  dhcp_options=(no 'Нет — сохранить ручную адресацию' yes 'Да — включить DHCP')
 else dhcp_options=(yes 'Да — DHCP (обычный вариант)' no 'Нет — адреса клиентов задам вручную'); fi
 smart_menu 'Режим локального маршрутизатора' 'Выдавать клиентам адреса автоматически? Прежний режим предложен первым.' 16 "${WT_WIDTH:-85}" 2 answer "${dhcp_options[@]}" || return 0
 [[ "$answer" == no ]] && dhcp=false
 br26_input 'DNS для клиентов: ранее настроенные адреса или стандартное предложение. Enter — принять.' "$dns" dns || return 0;dns=${dns// /}
 else
  dhcp=true
  echo "Существующие DHCP/DNS/MTU не изменяются."
 fi
 rows=$(python3 - "${lans[*]}" "${addrs[*]}" "${starts[*]}" "${ends[*]}" <<'BR26_ROWS'
import sys,json
print(json.dumps(list(zip(*(s.split() for s in sys.argv[1:])))))
BR26_ROWS
 ) || return 1
 python3 - "$out" "$gw" "$dns" "$dhcp" "$rows" <<'BR26_VALIDATE'
import ipaddress,json,subprocess,sys,re
out,gw,dns,enable,config=sys.argv[1:]
d=json.loads(config);nets=[]
valid=lambda n:bool(re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',n)) and n!='lo'
if not valid(out):raise SystemExit('Неверное имя выхода')
if not 1<=len(d)<=16:raise SystemExit('Выберите от 1 до 16 LAN')
for n in dns.split(','):ipaddress.IPv4Address(n.strip())
if gw:ipaddress.IPv4Address(gw)
seen=set()
for row in d:
 lan,addr,start,end=row
 if not valid(lan) or lan==out or lan in seen:raise SystemExit('LAN и выход должны быть разными, без повторов')
 seen.add(lan);x=ipaddress.IPv4Interface(addr+'/24');a,b=map(ipaddress.IPv4Address,(start,end))
 if x.ip in (x.network.network_address,x.network.broadcast_address):raise SystemExit('Адрес LAN совпадает с сетью/broadcast')
 if not (a in x.network and b in x.network and int(a)<=int(b)):raise SystemExit('Неверный диапазон DHCP')
 if a==x.network.network_address or b==x.network.broadcast_address or int(a)<=int(x.ip)<=int(b):raise SystemExit('Пул включает адрес LAN/сети/broadcast')
 if any(x.network.overlaps(n) for n in nets):raise SystemExit('Сети LAN пересекаются')
 nets.append(x.network)
for link in json.loads(subprocess.check_output(['ip','-j','-4','addr','show'])):
 if link['ifname'] in seen:continue
 for a in link.get('addr_info',[]):
  n=ipaddress.ip_network(a['local']+'/'+str(a['prefixlen']),strict=False)
  if any(n.overlaps(x) for x in nets):raise SystemExit('LAN пересекается с '+link['ifname'])
for route in json.loads(subprocess.check_output(['ip','-j','-4','route','show','table','all'])):
 if route.get('dev') in seen or route.get('type')=='throw' or route.get('dst','default')=='default':continue
 try:n=ipaddress.ip_network(route['dst'],strict=False)
 except (ValueError,KeyError):continue
 if any(n.overlaps(x) for x in nets):raise SystemExit('LAN пересекается с видимым маршрутом '+str(n))

BR26_VALIDATE
 [[ $? == 0 ]] || return 1
 nm_yes "Сохранить и применить? LAN: ${lans[*]}; адреса: ${addrs[*]}; выход: $out; шлюз: ${gw:-нет}; DHCP: $dhcp; DNS: $dns. IPv6 клиентов блокируется. Нет авто-WAN, бэкапов и автоотката. Закреплены PMTU=1, очереди/RPS/XPS f, DHCP MTU=1280, MSS clamp и возврат LAN по правилу 5090 -> main. Отсутствующие интерфейсы НЕ создаются: применение отложится. Автоподбор проверяет только видимые ОС сети, не скрытые подсети за другими роутерами. LAN закрепляется в networkd. Применение может кратковременно прервать LAN и SSH; на старых networkctl reload может затронуть WAN. Смена exit node влияет на выход хоста." || return 0
 install -d -m 700 /etc/bobarev-router-v2/pending
 p=/etc/bobarev-router-v2/pending
 {
  printf 'LANS=('; printf ' %q' "${lans[@]}"; printf ' )\n'
  printf 'ADDRS=('; printf ' %q' "${addrs[@]}"; printf ' )\n'
  printf 'STARTS=('; printf ' %q' "${starts[@]}"; printf ' )\n'
  printf 'ENDS=('; printf ' %q' "${ends[@]}"; printf ' )\n'
  printf 'OUT=%q\nGATEWAY=%q\nDHCP=%q\nEXIT_NODE=%q\n' "$out" "$gw" "$dhcp" "$node"
  printf 'DHCP_OWNER=%q\n' "$dhcp_owner"
  printf 'MSS_CLAMP=%q\n' "${mss:-true}"
  printf 'DNS_REDIRECT=%q\n' "${dns_redirect:-false}"
 } > "$p/config"
 {
  printf 'port=53\nbind-dynamic\nno-resolv\ndhcp-leasefile=/var/lib/misc/bobarev-router.leases\n'
  if [[ "$dhcp" == true ]]; then printf 'dhcp-option=26,1280\n'; fi
  for i in "${!lans[@]}"; do
   printf 'interface=%s\n' "${lans[i]}"
   if [[ "$dhcp" == true ]]; then
    printf 'dhcp-range=set:lan%s,%s,%s,255.255.255.0,12h\n' "$i" "${starts[i]}" "${ends[i]}"
    printf 'dhcp-option=tag:lan%s,3,%s\n' "$i" "${addrs[i]}"
    printf 'dhcp-option=tag:lan%s,6,%s\n' "$i" "$dns"
   fi
  done
  local -a resolvers=(); IFS=',' read -ra resolvers <<< "$dns"
  for dev in "${resolvers[@]}"; do printf 'server=%s\n' "$dev"; done
 } > "$p/dhcp.conf"
 cat > "$p/performance" <<'BR32_PERFORMANCE'
#!/bin/bash
set -euo pipefail
PERF_SYSCTL=/etc/sysctl.d/99-router-performance.conf
mkdir -p /etc/sysctl.d
cat > "$PERF_SYSCTL" <<'FIXED_SYSCTL'
# Fixed local-router performance settings
net.ipv4.ip_forward = 1
net.ipv4.ip_forward_use_pmtu = 1
net.ipv4.ip_no_pmtu_disc = 0
net.ipv4.tcp_mtu_probing = 1
net.core.netdev_max_backlog = 10000
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
FIXED_SYSCTL
profile_errors=0
if ! sysctl -p "$PERF_SYSCTL"; then echo 'Часть sysctl не применена.' >&2; profile_errors=1; fi
source /etc/bobarev-router-v2/config
all_devs=("${LANS[@]}" "$OUT")
while read -r dev; do [[ -n "$dev" ]] && all_devs+=("$dev"); done < <(ip -4 route show table main default | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')
[[ -d /sys/class/net/tailscale0 ]] && all_devs+=(tailscale0)
cpu_mask=$(python3 -c "import os; n=os.cpu_count() or 1; print(hex((1<<min(max(n,1),64))-1)[2:])" 2>/dev/null || echo "f")
declare -A seen=()
for dev in "${all_devs[@]}"; do
 [[ -n "$dev" && "$dev" != lo && -z "${seen[$dev]:-}" ]] || continue
 seen[$dev]=1
 [[ -d "/sys/class/net/$dev" ]] || continue
 if ! ip link set dev "$dev" txqueuelen 10000; then profile_errors=1; fi
 for q in /sys/class/net/"$dev"/queues/rx-*; do
  [[ -d "$q" && -e "$q/rps_cpus" ]] || continue
  if ! { printf '%s\n' "$cpu_mask" > "$q/rps_cpus"; } 2>/dev/null; then echo "RPS недоступен: $q" >&2; profile_errors=1; fi
 done
 if [[ "$dev" != tailscale* && "$dev" != tun* && "$dev" != wg* && "$dev" != warp* ]]; then
  for q in /sys/class/net/"$dev"/queues/tx-*; do
   [[ -d "$q" && -w "$q/xps_cpus" ]] || continue
   { printf '%s\n' "$cpu_mask" > "$q/xps_cpus"; } 2>/dev/null || true
  done
  if command -v tc >/dev/null 2>&1; then
   if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '')" == "bbr" ]]; then
    tc qdisc replace dev "$dev" root fq limit 30000 flow_limit 10000 2>/dev/null || tc qdisc replace dev "$dev" root fq_codel 2>/dev/null || true
   else
    tc qdisc replace dev "$dev" root fq_codel 2>/dev/null || true
   fi
  fi
 fi
 done
if ! iptables -w 5 -t mangle -C FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; then
 iptables -w 5 -t mangle -I FORWARD 1 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
fi
if ((profile_errors)); then echo 'Профиль применён частично; предупреждения выше. Автоотката нет.' >&2; exit 1; fi
echo 'Фиксированные параметры применены; скорость проверьте отдельно.'
BR32_PERFORMANCE
 cat > "$p/networkd.py" <<'BR33_NETWORKD'
#!/usr/bin/env python3
import argparse,ipaddress,os,pathlib,re,subprocess,sys
ROOT=pathlib.Path('/etc/systemd/network')
MARK='# BOBAREV_ROUTER_NETWORKD_33'
def run(args):return subprocess.run(args,text=True,capture_output=True,env=dict(os.environ,LC_ALL='C',SYSTEMD_COLORS='0'))
def rows(values):
 result=[];nets=[];seen=set()
 for value in values:
  dev,addr=value.split('=',1);x=ipaddress.IPv4Interface(addr+'/24')
  if not re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',dev) or dev=='lo' or dev in seen:raise ValueError('Неверный LAN')
  if x.ip in (x.network.network_address,x.network.broadcast_address) or any(x.network.overlaps(n) for n in nets):raise ValueError('Неверная/пересекающаяся сеть')
  result.append((dev,str(x.ip)));nets.append(x.network);seen.add(dev)
 if not result:raise ValueError('Нет LAN')
 return result
def filename(dev):return '05-bobarev-lan-'+dev+'.network'
def content(dev,addr):
 net=str(ipaddress.ip_interface(addr+'/24').network)
 return f'''{MARK}
[Match]
Name={dev}

[Link]
RequiredForOnline=no

[Network]
Address={addr}/24
DHCP=no
IPv6AcceptRA=no
LinkLocalAddressing=no
ConfigureWithoutCarrier=yes
IgnoreCarrierLoss=yes

[RoutingPolicyRule]
To={net}
Table=main
Priority=5090
'''
def current_file(dev):
 p=run(['networkctl','status',dev,'--no-pager']);m=re.search(r'^\s*Network File:\s*(.+)$',p.stdout,re.M)
 return pathlib.Path(m[1].strip()) if m and m[1].strip().startswith('/') else None

def check(data):
 if run(['systemctl','is-active','--quiet','systemd-networkd.service']).returncode:raise ValueError('systemd-networkd не активен; текущая настройка не изменена.')
 if run(['systemctl','is-active','--quiet','NetworkManager.service']).returncode==0:
  for dev,addr in data:
   p=run(['nmcli','-g','GENERAL.NM-MANAGED','device','show',dev])
   if p.returncode or p.stdout.strip().lower() not in ('no','нет'):raise ValueError('LAN управляется NetworkManager либо статус неизвестен: '+dev)
 for dev,addr in data:
  f=ROOT/filename(dev)
  if f.exists() and MARK not in f.read_text():raise ValueError('Файл занят чужой конфигурацией: '+str(f))
  old=current_file(dev)
  if old and old.name<filename(dev) and old!=f:raise ValueError('Более ранний .network перекрывает LAN: '+str(old))

def apply(data):
 check(data);ROOT.mkdir(parents=True,exist_ok=True);changed=[]
 for dev,addr in data:
  f=ROOT/filename(dev);text=content(dev,addr)
  if not f.exists() or f.read_text()!=text:f.write_text(text);f.chmod(0o644);changed.append(dev)
 if not changed:print('LAN .network уже актуальны; reload networkd не выполняется.');return
 args=['networkctl','reload']
 if '--no-reconfigure' in run(['networkctl','--help']).stdout:args.append('--no-reconfigure')
 else:print('Внимание: reload старого networkctl может затронуть другие изменённые сетевые файлы.')
 p=run(args)
 if p.returncode:raise RuntimeError(p.stderr.strip())
 for dev in changed:
  p=run(['networkctl','reconfigure',dev])
  if p.returncode:raise RuntimeError(p.stderr.strip())
  f=current_file(dev)
  if f is None or f.name!=filename(dev):raise RuntimeError('Не подтверждён LAN-файл '+dev+'; автоотката нет.')
  print('LAN networkd: '+dev+'; '+str(ROOT/filename(dev)))
def main():
 p=argparse.ArgumentParser();p.add_argument('action',choices=['check','apply']);p.add_argument('pairs',nargs='+');a=p.parse_args();data=rows(a.pairs)
 if a.action=='check':check(data);print('Проверка networkd пройдена')
 else:apply(data)
if __name__=='__main__':
 try:main()
 except (ValueError,RuntimeError,OSError) as e:print('ОШИБКА networkd: '+str(e),file=sys.stderr);sys.exit(1)
BR33_NETWORKD
 cat > "$p/routes.py" <<'BR34_ROUTES'
#!/usr/bin/env python3
import argparse,ipaddress,json,pathlib,re,subprocess,sys
ROOT=pathlib.Path('/etc/systemd/network')
MARK='# BOBAREV_ROUTER_NETWORKD_33'
PREF=5090
def run(args):return subprocess.run(args,text=True,capture_output=True)
def ipjson(args):
 p=run(['ip','-j','-4']+args)
 if p.returncode:raise RuntimeError(p.stderr.strip())
 return json.loads(p.stdout)
def prefix(rule,field):
 raw=rule.get(field,'all');length=rule.get(field+'len')
 try:
  if raw in ('all','default',None,''):
   return ipaddress.IPv4Network('0.0.0.0/0') if length is None or int(length)==0 else None
  raw=str(raw)
  if '/' in raw:
   value=ipaddress.IPv4Network(raw,strict=False)
   if length is not None and value.prefixlen!=int(length):return None
   return value
  return ipaddress.IPv4Network(raw+'/'+str(32 if length is None else int(length)),strict=False)
 except (ValueError,TypeError):return None

def table(rule):
 value=rule.get('table');return 'main' if value in ('main',254,'254') else str(value)
def priority(rule):
 try:return int(rule.get('priority',-1))
 except (ValueError,TypeError):return -1
def plain(rule,allowed):
 return not(set(rule)-allowed) and not rule.get('flags') and rule.get('action','to_tbl') in ('to_tbl','lookup')
def matches(rule,net):
 allowed={'priority','src','srclen','dst','dstlen','table','protocol','flags','action','family'}
 return (priority(rule)==PREF and prefix(rule,'src')==ipaddress.IPv4Network('0.0.0.0/0')
 and prefix(rule,'dst')==ipaddress.IPv4Network(net,strict=False) and table(rule)=='main' and plain(rule,allowed))
def outgoing_matches(rule,lan,index):
 allowed={'priority','src','srclen','table','iif','iifname','protocol','flags','action','family'}
 iface=rule.get('iif',rule.get('iifname'))
 if 'iif' in rule and 'iifname' in rule and rule['iif']!=rule['iifname']:return False
 return (priority(rule)==5100+index and iface==lan and table(rule)==str(199+index)
 and prefix(rule,'src')==ipaddress.IPv4Network('0.0.0.0/0') and plain(rule,allowed))
def parse(pairs):
 result=[];seen=set();nets=[]
 for item in pairs:
  lan,addr=item.split('=',1);x=ipaddress.IPv4Interface(addr+'/24')
  if not re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',lan) or lan=='lo' or lan in seen:raise ValueError('Неверное имя LAN')
  if x.ip in (x.network.network_address,x.network.broadcast_address) or any(x.network.overlaps(n) for n in nets):raise ValueError('Неверная/пересекающаяся сеть LAN')
  result.append((lan,str(x.ip),str(x.network)));seen.add(lan);nets.append(x.network)
 if not result:raise ValueError('Нет LAN')
 return result
def owned_nets():
 result=set()
 for f in ROOT.glob('05-bobarev-lan-*.network'):
  text=f.read_text()
  if MARK not in text:continue
  for addr in re.findall(r'^Address=([0-9.]+/24)\s*$',text,re.M):result.add(str(ipaddress.ip_interface(addr).network))
 return result

def check(data):
 rules=ipjson(['rule','show']);allowed={row[2] for row in data}|owned_nets()
 for r in rules:
  if priority(r)==5090 and not any(matches(r,n) for n in allowed):raise ValueError('Приоритет 5090 занят другим правилом: '+json.dumps(r,ensure_ascii=False)+'. Ничего не удаляется.')
 for i,(lan,addr,net) in enumerate(data):
  for r in rules:
   if priority(r)==5100+i and not outgoing_matches(r,lan,i):raise ValueError('Занят приоритет '+str(5100+i)+': '+json.dumps(r,ensure_ascii=False))
 return rules

def ensure(data):
 rules=check(data)
 for lan,addr,net in data:
  if not any(matches(r,net) for r in rules):
   p=run(['ip','-4','rule','add','pref','5090','to',net,'lookup','main'])
   if p.returncode:raise RuntimeError(p.stderr.strip())
   rules.append({'priority':5090,'src':'all','dst':net,'table':'main'})
  print('Возврат LAN: '+net+' -> main, приоритет 5090')
def verify(data,out):
 for lan,addr,net in data:
  n=ipaddress.ip_network(net);client=str(n.network_address+50)
  if client==addr:client=str(n.network_address+51)
  for mark in (None,'0x40000'):
   args=['route','get',client,'from','1.1.1.1','iif',out]
   if mark:args+=['mark',mark]
   r=ipjson(args)
   if not r or r[0].get('dev')!=lan:raise RuntimeError('Неверный обратный маршрут: '+json.dumps(r))
   print('Возврат '+client+(' mark='+mark if mark else '')+' -> '+lan+': OK')
  r=ipjson(['route','get','1.1.1.1','from',client,'iif',lan])
  if not r or r[0].get('dev')!=out:raise RuntimeError('Неверный исходящий маршрут: '+json.dumps(r))
  print('Выход '+lan+' -> '+out+': OK')
def main():
 p=argparse.ArgumentParser();p.add_argument('action',choices=['check','ensure','verify']);p.add_argument('--out');p.add_argument('pairs',nargs='+');a=p.parse_args();data=parse(a.pairs)
 if a.action=='check':check(data);print('Приоритеты правил проверены')
 elif a.action=='ensure':ensure(data)
 else:
  if not a.out:raise ValueError('Нужен --out')
  verify(data,a.out)
if __name__=='__main__':
 try:main()
 except (ValueError,RuntimeError,OSError) as e:print('ОШИБКА маршрутизации: '+str(e),file=sys.stderr);sys.exit(1)
BR34_ROUTES
 cat > "$p/runtime" <<'BR26_RUNTIME'
#!/bin/bash
set -euo pipefail
[[ -r /etc/bobarev-router-v2/config ]] || { echo 'Маршрутизатор не настроен. Выберите «Настроить».' >&2; exit 1; }
source /etc/bobarev-router-v2/config
networkd_pairs=()
for i in "${!LANS[@]}"; do networkd_pairs+=("${LANS[i]}=${ADDRS[i]}"); done
clean() {
 for spec in 'filter FORWARD BR2_FWD' 'nat POSTROUTING BR2_NAT' 'mangle FORWARD BR2_MSS'; do
  read -r table parent chain <<< "$spec"
  while iptables -w 5 -t "$table" -D "$parent" -j "$chain" 2>/dev/null; do :; done
  iptables -w 5 -t "$table" -F "$chain" 2>/dev/null || true
  iptables -w 5 -t "$table" -X "$chain" 2>/dev/null || true
 done
 while iptables -w 5 -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
 for i in "${!LANS[@]}"; do
  for proto in udp tcp; do
   while iptables -w 5 -t nat -D PREROUTING -i "${LANS[i]}" -p "$proto" --dport 53 -j DNAT --to-destination "${ADDRS[i]}" 2>/dev/null; do :; done
  done
 done
 for i in "${!LANS[@]}"; do
  lan=${LANS[i]}; table=$((199+i)); pref=$((5100+i))
  while ip -4 rule del pref "$pref" iif "$lan" lookup "$table" 2>/dev/null; do :; done
  ip -4 route flush table "$table" 2>/dev/null || true
  while ip6tables -w 5 -D FORWARD -i "$lan" -j DROP 2>/dev/null; do :; done
 done
}
if [[ ${1:-} == stop ]]; then clean; exit 0; fi
# Fail-closed guard for forwarded LAN traffic during startup; INPUT
# remains available.
guard_clean() {
 for bin in iptables ip6tables; do
  while "$bin" -w 5 -D FORWARD -j BR42_WAIT 2>/dev/null; do :; done
  "$bin" -w 5 -F BR42_WAIT 2>/dev/null || true
  "$bin" -w 5 -X BR42_WAIT 2>/dev/null || true
 done
}
for bin in iptables ip6tables; do
 "$bin" -w 5 -N BR42_WAIT 2>/dev/null || "$bin" -w 5 -S BR42_WAIT >/dev/null
 for lan in "${LANS[@]}"; do
  "$bin" -w 5 -C BR42_WAIT -i "$lan" -j DROP 2>/dev/null || "$bin" -w 5 -A BR42_WAIT -i "$lan" -j DROP
 done
 while "$bin" -w 5 -D FORWARD -j BR42_WAIT 2>/dev/null; do :; done
 "$bin" -w 5 -I FORWARD 1 -j BR42_WAIT
done
if [[ "$OUT" == tailscale0 ]]; then
 [[ -n "${EXIT_NODE:-}" ]] || { echo 'EXIT_NODE пуст: откройте мастер и сохраните явный выход.'; guard_clean; exit 1; }
 for attempt in {1..60}; do
  state=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null) || state=''
  [[ "$state" == Running ]] && break
  sleep 2
 done
 [[ "${state:-}" == Running ]] || { echo 'Нет Running. Guard снят: без правил forwarding LAN не получит интернет, но и не останется в чёрной дыре.'; guard_clean; exit 1; }
 peer_ready=false
 for attempt in {1..60}; do
  tailscale status 2>/dev/null | grep -q -- "$EXIT_NODE" && { peer_ready=true; break; }
  sleep 2
 done
 [[ "$peer_ready" == true ]] || { echo 'Exit node не появился в netmap за 120 секунд. Guard снят; повторите позже или используйте WAN-режим.'; guard_clean; exit 1; }
 current=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(next((ip for p in (d.get("Peer") or {}).values() if p.get("ExitNode") for ip in p.get("TailscaleIPs",[]) if ":" not in ip),""))') || current=''
 if [[ "$current" != "$EXIT_NODE" ]]; then
  tailscale set --exit-node="$EXIT_NODE" --exit-node-allow-lan-access=true || { echo 'Не удалось применить exit node. Guard снят.'; guard_clean; exit 1; }
 fi
 ready=false
 for attempt in {1..60}; do
  if ip -4 route show table 52 default 2>/dev/null | grep -Eq '^default dev tailscale0([[:space:]]|$)'; then ready=true; break; fi
  sleep 2
 done
 [[ "$ready" == true ]] || { echo 'Нет маршрута exit node. Guard снят.'; guard_clean; exit 1; }
fi
if [[ "$OUT" == usque0 ]]; then
 usque_ready=false
 for attempt in {1..45}; do
  if ip link show dev usque0 >/dev/null 2>&1 && ip -4 -o addr show dev usque0 2>/dev/null | grep -q 'inet '; then
   usque_ready=true
   break
  fi
  sleep 2
 done
 [[ "$usque_ready" == true ]] || { echo 'Интерфейс usque0 не поднялся за 90 секунд. Guard снят.' >&2; guard_clean; exit 1; }
fi
# Missing custom interfaces are not created implicitly.
for dev in "${LANS[@]}" "$OUT"; do ip link show dev "$dev" >/dev/null || { echo "Отсутствует интерфейс $dev. Сначала создайте его."; exit 1; }; done
if [[ "$OUT" == tailscale0 ]]; then
 ip -4 route show table 52 default | grep -E '^default[[:space:]]+dev[[:space:]]+tailscale0([[:space:]]|$)' >/dev/null || { echo 'Exit node не активен'; exit 1; }
fi
python3 /usr/local/sbin/bobarev-router-routes.py check "${networkd_pairs[@]}"
sysctl -w net.ipv4.ip_forward=1 >/dev/null
for dev in all "${LANS[@]}" "$OUT"; do sysctl -w "net.ipv4.conf.$dev.rp_filter=0" >/dev/null; done
clean
iptables -w 5 -N BR2_FWD
iptables -w 5 -t nat -N BR2_NAT
iptables -w 5 -t mangle -N BR2_MSS
for i in "${!LANS[@]}"; do
 lan=${LANS[i]}; addr=${ADDRS[i]}; net=${addr%.*}.0/24; table=$((199+i))
 ip link set dev "$lan" up
 ip address replace "$addr/24" dev "$lan"
 ip -4 route replace table "$table" "$net" dev "$lan" scope link
 if [[ -n "$GATEWAY" ]]; then
  ip -4 route replace table "$table" default via "$GATEWAY" dev "$OUT" onlink
 else
  ip -4 route replace table "$table" default dev "$OUT"
 fi
 ip -4 route add table "$table" unreachable default metric 32760
 iptables -w 5 -A BR2_FWD -i "$lan" -o "$OUT" -s "$net" -j ACCEPT
 iptables -w 5 -A BR2_FWD -i "$lan" -j DROP
 iptables -w 5 -A BR2_FWD -o "$lan" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
 iptables -w 5 -t nat -A BR2_NAT -s "$net" -o "$OUT" -j MASQUERADE
 ip6tables -w 5 -I FORWARD 1 -i "$lan" -j DROP
 done
iptables -w 5 -I FORWARD 2 -j BR2_FWD
iptables -w 5 -t nat -I POSTROUTING 1 -j BR2_NAT
iptables -w 5 -t mangle -I FORWARD 1 -j BR2_MSS
if [[ "$OUT" != usque0 ]]; then
 for lan_if in "${LANS[@]}"; do
  while ip -4 rule del priority 113 iif "$lan_if" lookup 208 2>/dev/null; do :; done
 done
 if [[ -f /usr/local/bin/bobarev-usque-tun-up.sh ]] && grep -q '^ROUTE_LAN="true"' /usr/local/bin/bobarev-usque-tun-up.sh 2>/dev/null; then
  sed -i 's/^ROUTE_LAN="true"/ROUTE_LAN="false"/' /usr/local/bin/bobarev-usque-tun-up.sh 2>/dev/null || true
 fi
fi
python3 /usr/local/sbin/bobarev-router-routes.py ensure "${networkd_pairs[@]}"
for i in "${!LANS[@]}"; do
 ip -4 rule add pref "$((5100+i))" iif "${LANS[i]}" lookup "$((199+i))"
 ip -4 route get 1.1.1.1 from "${STARTS[i]}" iif "${LANS[i]}"
done
if ip link show tailscale0 >/dev/null 2>&1; then
 while ip -4 rule del to 100.64.0.0/10 lookup 52 priority 95 2>/dev/null; do :; done
 ip -4 rule add to 100.64.0.0/10 lookup 52 priority 95 2>/dev/null || true
fi
if ! /usr/local/sbin/bobarev-router-performance; then
 echo 'ВНИМАНИЕ: профиль производительности применён частично; основная маршрутизация настроена.' >&2
fi
python3 /usr/local/sbin/bobarev-router-routes.py verify "${networkd_pairs[@]}" --out "$OUT"
for bin in iptables ip6tables; do
 while "$bin" -w 5 -D FORWARD -j BR42_WAIT 2>/dev/null; do :; done
 "$bin" -w 5 -F BR42_WAIT
 "$bin" -w 5 -X BR42_WAIT
done
if [[ "${MSS_CLAMP:-true}" == true ]]; then
 iptables -w 5 -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -w 5 -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
else
 while iptables -w 5 -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
fi
if [[ "${DNS_REDIRECT:-false}" == true ]]; then
 for i in "${!LANS[@]}"; do
  for proto in udp tcp; do
   iptables -w 5 -t nat -C PREROUTING -i "${LANS[$i]}" -p "$proto" --dport 53 -j DNAT --to-destination "${ADDRS[$i]}" 2>/dev/null || iptables -w 5 -t nat -A PREROUTING -i "${LANS[$i]}" -p "$proto" --dport 53 -j DNAT --to-destination "${ADDRS[$i]}"
  done
 done
else
 for i in "${!LANS[@]}"; do
  for proto in udp tcp; do
   while iptables -w 5 -t nat -D PREROUTING -i "${LANS[$i]}" -p "$proto" --dport 53 -j DNAT --to-destination "${ADDRS[$i]}" 2>/dev/null; do :; done
  done
 done
fi
BR26_RUNTIME
 chmod 600 "$p/config" "$p/dhcp.conf" "$p/runtime" "$p/performance" "$p/networkd.py" "$p/routes.py"
 br26_apply
}

br_snapshot() {
 local d="/root/bobarev-network-backup-$(date +%Y%m%d-%H%M%S)-$$"
 mkdir -m 700 "$d" || return 1
 cp -a /etc/ufw "$d/" 2>/dev/null || true
 cp -a /etc/dnsmasq.conf /etc/dnsmasq.d /etc/bobarev-router-v2 "$d/" 2>/dev/null || true
 iptables-save > "$d/iptables.txt"
 ip6tables-save > "$d/ip6tables.txt"
 ip -4 rule > "$d/ip-rule.txt"
 ip -4 route show table all > "$d/routes.txt"
 systemctl list-unit-files > "$d/units.txt"
 command -v tailscale >/dev/null && tailscale debug prefs > "$d/tailscale-prefs.json" 2>/dev/null || true
 echo "Резервная копия: $d (содержит приватные настройки; не публикуйте)"
}

# Унифицированные обертки шлюза / каскада VLESS-XHTTP + Tailscale / Mullvad
install_bobarev_mullvad_runtime() {
    write_bobarev_cascade_ru_script
}

setup_vless_reality_mullvad_inbound() {
    setup_cascade_server1_ru "$@"
}

manage_naive_mullvad_menu() {
    manage_cascade_naive_ts_warp "$@"
}

mod_network_reset() {
 local selected='' item='' unit='' ts_exit='' ts_adv=''
 local -a items=()
 echo 'Сканирование сетевых настроек...'
 echo '--- Интерфейсы ---'
 ip -br address || true
 echo '--- IPv4 policy routing ---'
 ip -4 rule || true
 echo '--- NAT / MASQUERADE ---'
 iptables -t nat -S POSTROUTING 2>/dev/null | grep -E 'MASQUERADE|SNAT' || true
 echo '--- Активные сетевые службы ---'
 for unit in bobarev-router-v2 bobarev-router-dhcp bobarev-l2-bridge bobarev-l2-vps bobarev-l2-ru bobarev-l2-dns bobarev-cascade-ru bobarev-xray yggdrasil bobarev-ygg-net bobarev-usque-tun hysteria-client hysteria-server usque naive-mesh-bridge xray-mesh-socks xraymesh; do
  [[ -f "/etc/systemd/system/$unit.service" ]] || continue
  printf '%-32s %s\n' "$unit" "$(systemctl is-active "$unit.service" 2>/dev/null || echo unknown)"
 done
 if command -v tailscale >/dev/null; then
  ts_exit="$(tailscale get exit-node 2>/dev/null || echo '')"
  ts_adv="$(tailscale get advertise-exit-node 2>/dev/null || echo false)"
  echo "--- Tailscale exit node: ${ts_exit:-не выбран} ---"
  echo "--- Анонсирование exit node: $ts_adv ---"
 fi
 echo ''
 echo 'Базовая ОС, SSH, пользователи, ключи и авторизация VPN сохраняются.'
 echo 'Это не заводской сброс. Неизвестные старые правила показываются, но автоматически не удаляются.'
 echo ''
 if [[ -f /etc/systemd/system/bobarev-router-v2.service ]]; then
  items+=('LAN_ROUTER' 'Отключить LAN-маршрутизатор, DHCP и его NAT/MASQUERADE' OFF)
 fi
 if command -v tailscale >/dev/null; then
  if [[ -n "$ts_exit" && "$ts_exit" != "none" && "$ts_exit" != "false" ]]; then
   items+=('TS_EXIT' 'Отключить выбранный Tailscale exit node' OFF)
  fi
  if [[ "$ts_adv" == "true" ]]; then
   items+=('TS_ADV' 'Отключить анонсирование сервера как exit node' OFF)
  fi
 fi
 for unit in bobarev-l2-bridge bobarev-l2-vps bobarev-l2-ru bobarev-l2-dns bobarev-cascade-ru bobarev-xray yggdrasil bobarev-ygg-net bobarev-usque-tun hysteria-client hysteria-server usque naive-mesh-bridge xray-mesh-socks xraymesh; do
  [[ -f "/etc/systemd/system/$unit.service" ]] || continue
  local state
  state="$(systemctl is-active "$unit.service" 2>/dev/null || echo unknown)"
  items+=("$unit" "Остановить службу [$state]" OFF)
 done
 ((${#items[@]})) || { echo 'Нет распознанных компонентов для безопасного отключения.'; return 0; }
 selected=$(whiptail --title 'Сброс сетевых настроек' --checklist \
  'Пробел — выбрать. Отключаются только выбранные маршрутизация, NAT/MASQUERADE и службы. Конфиги, пакеты, SSH и авторизация VPN сохраняются.' \
  24 "$WT_WIDTH" 12 "${items[@]}" 3>&1 1>&2 2>&3) || return 0
 [[ -n "$selected" ]] || return 0
 echo 'Будут отключены:'
 for item in $selected; do echo "  ${item//\"/}"; done
 nm_yes 'Подтвердить выбранный сброс?' || return 0
 br_snapshot || return 1
 for item in $selected; do
  item=${item//\"/}
  case "$item" in
   LAN_ROUTER)
    systemctl disable --now bobarev-router-dhcp.service bobarev-router-v2.service || true
    if [[ -f /etc/bobarev-router-dnsmasq-was-active ]]; then
     systemctl start dnsmasq.service || true
     rm -f /etc/bobarev-router-dnsmasq-was-active
    fi
    echo 'LAN-маршрутизатор, DHCP и его NAT/MASQUERADE отключены.' ;;
   TS_EXIT)
    tailscale set --exit-node="" || true
    echo 'Tailscale exit node отключён.' ;;
   TS_ADV)
    tailscale set --advertise-exit-node=false || true
    echo 'Анонсирование exit node отключено.' ;;
   *)
    systemctl disable --now "$item.service" || true
    echo "Служба $item остановлена и отключена." ;;
  esac
 done
 echo 'Сброс завершён. Конфигурации сохранены для повторного включения.'
}

mod_backup_manager() {
    echo -e "${C_CYAN} === ЭКСПОРТ И ИМПОРТ НАСТРОЕК ===${C_RESET}"
    local target_user=$(get_active_user)
    local target_home=$(getent passwd "$target_user" | cut -d: -f6)
    [ -z "$target_home" ] && target_home="/root"

    local b_choice
    if ! smart_menu "Экспорт и импорт настроек" "Выберите действие:" 13 $WT_WIDTH 3 "b_choice" \
    "1" " Сохранить настройки в архив (Экспорт)" \
    "2" " Восстановить настройки из архива (Импорт)" \
    "0" " Отмена" || [ "$b_choice" = "0" ]; then
        MODULE_CANCELED=true
        return 0
    fi

    if [ "$b_choice" = "1" ]; then
        local archive_path="${target_home}/bobarev_backup_$(hostname)_$(date +%Y%m%d_%H%M%S).tar.gz"
        local files_to_pack=()
        for item in /etc/sudoers /etc/sudoers.d /etc/ssh/sshd_config /etc/ssh/sshd_config.d \
            /etc/sysctl.d /etc/ufw /etc/default/ufw /etc/default/bobarev-router \
            /etc/bobarev-router-v2 /etc/bobarev-l2 /etc/bobarev-tailscale /etc/systemd/system/bobarev-l2-bridge.service /etc/systemd/system/bobarev-l2-vps.service /etc/systemd/system/bobarev-l2-ru.service /etc/systemd/system/bobarev-wstunnel.service /usr/local/bin/wstunnel /usr/local/sbin/bobarev-l2-ru /etc/systemd/system/bobarev-l2-dns.service /etc/systemd/system/bobarev-l2-watchdog.service /etc/systemd/system/bobarev-l2-watchdog.timer /usr/local/sbin/bobarev-l2-bridge /usr/local/sbin/bobarev-l2-vps /usr/local/sbin/bobarev-l2-watchdog /etc/sysctl.d/99-bobarev-l2.conf /var/lib/bobarev-shell-mullvad/config \
            /var/lib/bobarev-shell-mullvad/client-links.txt /var/lib/bobarev-shell-mullvad/vless-links.txt \
            /usr/local/lib/bobarev-shell /etc/systemd/system/bobarev-shell-return.service \
            /etc/systemd/system/bobarev-shell-dns.service /etc/default/bobarev-netfilter \
            /etc/default/bobarev-derp /etc/default/bobarev-cascade /etc/derp /etc/wireguard \
            /etc/caddy /etc/naiveproxy /etc/usque /etc/hysteria /etc/xray /etc/yggdrasil \
            /etc/systemd/system/bobarev-ygg-net.service /usr/local/bin/bobarev-ygg-net.sh \
            /etc/sysctl.d/99-yggdrasil-forward.conf \
            /etc/systemd/system/usque.service /etc/systemd/system/hysteria-server.service \
            /etc/systemd/system/hysteria-client.service /etc/systemd/system/bobarev-xray.service \
            /etc/systemd/system/bobarev-router-v2.service /etc/systemd/system/bobarev-router-dhcp.service \
            /etc/systemd/system/bobarev-tailscale-exit-restore.service /etc/systemd/system/derper.service \
            /etc/systemd/system/caddy.service /etc/systemd/system/bobarev-cascade-ru.service \
            /usr/local/bin/bobarev-cascade-ru.sh /usr/local/sbin/bobarev-router-v2 \
            /usr/local/sbin/bobarev-router-performance /usr/local/sbin/bobarev-router-networkd.py \
            /usr/local/sbin/bobarev-router-routes.py /usr/local/sbin/bobarev-tailscale-exit-restore \
            /usr/local/bin/bobarev-router-up.sh /etc/systemd/system/bobarev-router.service \
            /etc/dnsmasq.conf /etc/default/zramswap /etc/systemd/journald.conf \
            /etc/udev/rules.d/60-ioscheduler.rules; do
            [ -e "$item" ] && files_to_pack+=("$item")
        done

        tar -czf "$archive_path" "${files_to_pack[@]}" 2>/dev/null || true
        silent_run chown "$target_user:$target_user" "$archive_path"
        echo -e "${C_GREEN} Архив настроек успешно сохранен:${C_RESET} ${C_BLUE}$archive_path${C_RESET}"
    elif [ "$b_choice" = "2" ]; then
        local import_path=""
        prompt_default "Введите полный путь к архиву .tar.gz для восстановления:" "${target_home}/" import_path
        [ "$MODULE_CANCELED" = true ] && return 0

        if [ ! -f "$import_path" ]; then
            echo -e "${C_RED} Файл не найден: $import_path${C_RESET}"
            return 0
        fi

        if prompt_yn "Восстановить системные настройки из архива $import_path и перезапустить службы?" "false"; then
            tar -xzf "$import_path" -C / 2>/dev/null
            silent_run systemctl daemon-reload 2>/dev/null || true
            sysctl --system >/dev/null 2>&1 || true
            if [ -x /usr/local/sbin/bobarev-router-v2 ] && [ -f /etc/bobarev-router-v2/config ]; then
                silent_run systemctl restart bobarev-router-v2.service
            elif [ -x /usr/local/bin/bobarev-router-up.sh ]; then
                /usr/local/bin/bobarev-router-up.sh
            fi
            [ -x /usr/local/bin/bobarev-cascade-ru.sh ] && /usr/local/bin/bobarev-cascade-ru.sh
            [ -f /etc/systemd/system/derper.service ] && [ -x /usr/local/bin/derper ] && silent_run systemctl restart derper.service
            is_naive_active && silent_run systemctl restart caddy.service
            [ -f /etc/systemd/system/usque.service ] && [ -s /etc/usque/config.json ] && silent_run systemctl restart usque.service
            silent_run systemctl restart systemd-journald
            silent_run systemctl restart sshd || silent_run systemctl restart ssh
            command -v ufw &>/dev/null && flush_and_reload_nat
            disable_ufw_strict_rpfilter
            echo -e "${C_GREEN} Настройки успешно восстановлены и применены!${C_RESET}"
        fi
    fi
}

# 21. Универсальный аудит сети, протоколов обхода ТСПУ и каскадных пар
# (network-audit v3.1)
install_network_audit_tool() {
    if ! command -v tcpdump &>/dev/null || ! command -v mtr &>/dev/null || ! command -v conntrack &>/dev/null; then
        echo -e "${C_BLUE} Доустановка диагностических утилит (tcpdump, mtr-tiny, conntrack) для глубокого перехвата пакетов...${C_RESET}"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null 2>&1 || true
        apt-get install -yq tcpdump mtr-tiny conntrack >/dev/null 2>&1 || true
    fi
    cat << 'NET_AUDIT_EOF' > /usr/local/bin/bobarev-network-audit.sh
#!/bin/bash
# ==============================================================================
# УНИВЕРСАЛЬНЫЙ СКРИПТ АУДИТА СЕТИ, ПРОТОКОЛОВ ОБХОДА ТСПУ И КАСКАДНЫХ ПАР
# (v3.1)
# ------------------------------------------------------------------------------
# Поддерживает 4 режима работы (через интерактивное меню или флаги CLI):
# Режим 1: Автономный срез сервера и "жизни" уже работающего каскада
# (постфактум).
# Режим 2: Активное тестирование ПАРЫ серверов (PMTU, TCP MSS, MTR, порты,
# iperf3).
# Режим 3: МОНИТОРИНГ В РЕАЛЬНОМ ВРЕМЕНИ ("Черный ящик" / Fail-Safe Live
# Recorder)
#            Записывает в реальном времени все новые/активные сессии, пакеты,
# дельту ретрансмитов и ошибок. Безотказно финализирует отчет как при
# нажатии Ctrl+C / Enter / 'q', так и при внезапном обрыве SSH-канала!
#   Режим 4: Полный комбо-режим (Режим 1 + Режим 2).
# ==============================================================================

export LC_ALL=C

HOST_NAME=$(hostname)
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

# Определение домашней директории реально залогиненного пользователя (даже
# при запуске через sudo)
if [ -n "$SUDO_USER" ]; then
    USER_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
else
    USER_HOME="$HOME"
fi

# Если домашняя папка найдена и доступна на запись — сохраняем туда, иначе
# в текущую директорию
if [ -d "$USER_HOME" ] && [ -w "$USER_HOME" ]; then
    OUT_DIR="$USER_HOME"
else
    OUT_DIR="$(pwd)"
fi

# Значения по умолчанию
MODE="" # 1 = standalone/post-factum, 2 = pair test, 3 = real-time recorder, 4 = combo (1+2)
TARGETS=()
TCP_PORTS="22,80,443,8080,8443"
UDP_PORTS="53,443,51820,1194"
IPERF_PORT="5201"
DO_PCAP=1
LIVE_DURATION=15
LIVE_FILTER=""
MAX_RT_TIME=3600       # Страховочный лимит времени для Режима 3 (в секундах, по умолчанию 1 час)
RT_SAMPLE_INTERVAL=5   # Интервал опроса сокетов/счетчиков в Режиме 3 (сек)

usage() {
    cat <<EOF
Использование: sudo $0 [ОПЦИИ]

Режимы работы (если не указаны, откроется интерактивное меню):
  -m, --mode MODE           Режим работы:
                              1 - Автономный срез сервера и "жизни соединения" (постфактум)
                              2 - Активная проверка каскадной пары (до указанных IP)
                              3 - Мониторинг в РЕАЛЬНОМ ВРЕМЕНИ (до нажатия Стоп или обрыва SSH)
                              4 - Полный аудит (Режим 1 + Режим 2)

Опции для Режима 1 и 3 (Срез / Реальное время):
  -d, --duration SEC        Для Режима 1: длительность записи tcpdump (по умолчанию: $LIVE_DURATION сек)
                            Для Режима 3: макс. страховочное время записи (по умолчанию: $MAX_RT_TIME сек)
  -f, --filter "BPF"        Фильтр tcpdump/мониторинга (например, IP второго узла: "host 185.x.x.x")

Опции для Режима 2 (Активная проверка пары):
  -t, --targets "IP1 IP2"   Список целевых IP для проверки пары
  -p, --tcp-ports PORTS     TCP-порты через запятую (по умолчанию: $TCP_PORTS)
  -u, --udp-ports PORTS     UDP-порты через запятую (по умолчанию: $UDP_PORTS)
  -i, --iperf-port PORT     Порт iperf3 (по умолчанию: $IPERF_PORT)

Общие опции:
  -o, --out-dir DIR         Директория сохранения отчета (по умолчанию: $OUT_DIR)
  --no-pcap                 Отключить перехват пакетов tcpdump
  -h, --help                Показать справку

Примеры запуска:
  1) Запуск с удобным интерактивным меню:
     sudo $0
  2) Включить запись в РЕАЛЬНОМ ВРЕМЕНИ (Режим 3) с фильтром по IP второго сервера:
     sudo $0 -m 3 -f "host 185.10.20.30"
  3) Снять данные постфактум на сервере (Режим 1, 20 сек):
     sudo $0 -m 1 -d 20
  4) Проверить каскадную пару до зарубежных серверов (Режим 2):
     sudo $0 -m 2 -t "185.10.20.30 91.20.30.40"
EOF
    exit 0
}

# Разбор аргументов командной строки
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m|--mode)
            MODE="$2"
            shift 2
            ;;
        -d|--duration)
            LIVE_DURATION="$2"
            MAX_RT_TIME="$2"
            shift 2
            ;;
        -f|--filter)
            LIVE_FILTER="$2"
            shift 2
            ;;
        -t|--targets)
            for ip in $2; do TARGETS+=("$ip"); done
            shift 2
            ;;
        -p|--tcp-ports)
            TCP_PORTS="$2"
            shift 2
            ;;
        -u|--udp-ports)
            UDP_PORTS="$2"
            shift 2
            ;;
        -i|--iperf-port)
            IPERF_PORT="$2"
            shift 2
            ;;
        -o|--out-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        --no-pcap)
            DO_PCAP=0
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            TARGETS+=("$1")
            shift
            ;;
    esac
done

# Интерактивное меню, если режим не задан флагом
if [ -z "$MODE" ]; then
    if [ -t 0 ]; then
        echo "=========================================================================="
        echo " УНИВЕРСАЛЬНЫЙ АУДИТ СЕТИ, ТУННЕЛЕЙ И КАСКАДНЫХ СОЕДИНЕНИЙ v3.1 ($HOST_NAME)"
        echo "=========================================================================="
        echo "Выберите режим работы скрипта:"
        echo ""
        echo "  [1] Автономный срез сервера и «жизни соединения» (Постфактум)"
        echo "      -> Снимает текущую картину на сервере: все типы VPN/прокси/туннелей,"
        echo "         живые TCP/UDP сессии (MSS, PMTU, RTT, CWND, ретрансмиты), conntrack"
        echo "         и записывает срез пакетов за короткое фиксированное время ($LIVE_DURATION сек)."
        echo ""
        echo "  [2] Активная проверка каскадной «пары» серверов (Тест связки РФ <-> Зарубеж)"
        echo "      -> Активно тестирует маршрут до указанных IP: ищет точный Path MTU и TCP MSS,"
        echo "         гоняет MTR (ICMP/TCP/UDP), проверяет открытость портов, TLS и скорость iperf3."
        echo ""
        echo "  [3] МОНИТОРИНГ В РЕАЛЬНОМ ВРЕМЕНИ («Черный ящик» / Запись под нагрузкой)"
        echo "      -> Включает живую запись пакетов, сокетов, колебаний RTT/CWND и потерь."
        echo "         Вы пользуетесь каскадом сколько нужно. Скрипт БЕЗОТКАЗНО сохранит"
        echo "         полный отчет и сводку: а) при нажатии СТОП (Enter / q / Ctrl+C),"
        echo "         б) даже если ваш SSH-канал внезапно оборвется!"
        echo ""
        echo "  [4] Полный комбо-аудит (Выполнить Пункт 1 + Пункт 2 последовательно)"
        echo ""
        echo "  [0] Выход"
        echo "--------------------------------------------------------------------------"
        read -r -p "Ваш выбор [1/2/3/4/0] (по умолчанию 1): " MENU_CHOICE
        MENU_CHOICE=${MENU_CHOICE:-1}

        case "$MENU_CHOICE" in
            1)
                MODE=1
                echo ""
                read -r -p "Сколько секунд записывать срез IP-пакетов? [по умолчанию $LIVE_DURATION]: " INPUT_DUR
                [ -n "$INPUT_DUR" ] && LIVE_DURATION="$INPUT_DUR"
                read -r -p "Укажите IP второго узла каскада для фильтрации (или Enter, чтобы снимать ВЕСЬ трафик): " INPUT_FLT
                if [ -n "$INPUT_FLT" ]; then
                    if [[ "$INPUT_FLT" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                        LIVE_FILTER="host $INPUT_FLT"
                    else
                        LIVE_FILTER="$INPUT_FLT"
                    fi
                fi
                ;;
            2)
                MODE=2
                if [ ${#TARGETS[@]} -eq 0 ]; then
                    echo ""
                    read -r -p "Введите IP целевого сервера(ов) через пробел: " INPUT_IPS
                    for ip in $INPUT_IPS; do TARGETS+=("$ip"); done
                fi
                read -r -p "TCP порты для проверки [по умолчанию $TCP_PORTS]: " INPUT_TCP
                [ -n "$INPUT_TCP" ] && TCP_PORTS="$INPUT_TCP"
                read -r -p "UDP порты для проверки [по умолчанию $UDP_PORTS]: " INPUT_UDP
                [ -n "$INPUT_UDP" ] && UDP_PORTS="$INPUT_UDP"
                ;;
            3)
                MODE=3
                echo ""
                read -r -p "Укажите IP второго узла каскада/клиента для фильтра (или Enter, чтобы мониторить ВЕСЬ трафик кроме SSH): " INPUT_FLT
                if [ -n "$INPUT_FLT" ]; then
                    if [[ "$INPUT_FLT" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                        LIVE_FILTER="host $INPUT_FLT"
                    else
                        LIVE_FILTER="$INPUT_FLT"
                    fi
                fi
                read -r -p "Интервал снятия метрик сокетов (сек) [по умолчанию $RT_SAMPLE_INTERVAL]: " INPUT_INT
                [ -n "$INPUT_INT" ] && RT_SAMPLE_INTERVAL="$INPUT_INT"
                read -r -p "Максимальный страховочный таймер авто-остановки (сек) [по умолчанию $MAX_RT_TIME (1 час)]: " INPUT_MAX
                [ -n "$INPUT_MAX" ] && MAX_RT_TIME="$INPUT_MAX"
                ;;
            4)
                MODE=4
                echo ""
                read -r -p "Сколько секунд записывать срез IP-пакетов в Режиме 1? [по умолчанию $LIVE_DURATION]: " INPUT_DUR
                [ -n "$INPUT_DUR" ] && LIVE_DURATION="$INPUT_DUR"
                if [ ${#TARGETS[@]} -eq 0 ]; then
                    read -r -p "Введите IP целевого сервера(ов) через пробел для Режима 2: " INPUT_IPS
                    for ip in $INPUT_IPS; do TARGETS+=("$ip"); done
                fi
                ;;
            0)
                echo "Выход."
                exit 0
                ;;
            *)
                echo "[!] Неверный выбор, запускается Режим 1."
                MODE=1
                ;;
        esac
        echo "=========================================================================="
    else
        if [ ${#TARGETS[@]} -gt 0 ]; then
            MODE=4
        else
            MODE=1
        fi
    fi
fi

mkdir -p "$OUT_DIR"

case "$MODE" in
    1) MODE_TAG="standalone-postfactum" ;;
    2) MODE_TAG="pair-test" ;;
    3) MODE_TAG="realtime-recorder" ;;
    4) MODE_TAG="full-combo" ;;
    *) MODE_TAG="audit" ;;
esac

OUTPUT_FILE="${OUT_DIR}/network-debug-${HOST_NAME}-${MODE_TAG}-${TIMESTAMP}.txt"

# Функция безопасного вызова команд
run_cmd() {
    local title="$1"
    shift
    echo "=== $title ==="
    if command -v "$1" >/dev/null 2>&1; then
        "$@"
    else
        echo "[!] Утилита '$1' не установлена. Пропуск."
    fi
    echo ""
}

# ==============================================================================
# ФУНКЦИЯ 1: БАЗОВЫЙ ЛОКАЛЬНЫЙ СРЕЗ СЕТИ (ОБЩИЙ ДЛЯ ВСЕХ РЕЖИМОВ)
# ==============================================================================
collect_base_system_info() {
    echo "##################################################################"
    echo "# БЛОК 1: ЛОКАЛЬНЫЙ СРЕЗ СЕТИ, СТЕКА TCP/IP И ПРАВИЛ ФАЙРВОЛА"
    echo "##################################################################"
    echo ""

    echo "=== [1.0] Время работы сервера (uptime) и нагрузка ==="
    uptime
    echo ""

    run_cmd "[1.1] Активные слушающие сокеты и порты (ss -tulpn)" ss -tulpn
    run_cmd "[1.2] Сводка по сокетам и соединениям (ss -s)" ss -s
    run_cmd "[1.3] Сетевые интерфейсы, IP, виртуальные туннели и их MTU (ip -d a)" ip -d a
    run_cmd "[1.4] Статистика пакетов, ошибок, дропов и коллизий на интерфейсах (ip -s -s link)" ip -s -s link
    run_cmd "[1.5] Основная таблица маршрутизации (ip r)" ip r
    run_cmd "[1.6] Правила политики маршрутизации (ip rule show)" ip rule show
    run_cmd "[1.7] Все таблицы маршрутизации, включая таблицы туннелей/fwmark (ip route show table all)" ip route show table all
    run_cmd "[1.8] Кэш маршрутов и вычисленных PMTU ядра (ip -s route show cache)" ip -s route show cache

    echo "=== [1.9] Ключевые параметры стека ядра (sysctl: BBR, MTU probing, буферы, conntrack) ==="
    sysctl -a 2>/dev/null | grep -E "net\.ipv4\.(ip_forward|ip_no_pmtu_disc|tcp_mtu_probing|tcp_base_mss|tcp_congestion_control|tcp_available_congestion_control|tcp_ecn|tcp_fastopen|tcp_rmem|tcp_wmem|tcp_window_scaling|tcp_timestamps|tcp_sack|tcp_tw_reuse|tcp_fin_timeout|tcp_keepalive_time|tcp_max_syn_backlog|tcp_syncookies)|net\.core\.(default_qdisc|rmem_max|wmem_max|rmem_default|wmem_default|netdev_max_backlog|somaxconn)|net\.netfilter\.nf_conntrack_(max|count|tcp_timeout_established|udp_timeout|udp_timeout_stream)" | sort
    echo ""

    run_cmd "[1.10] Дисциплины очередей и шейпинг трафика (tc -s qdisc show)" tc -s qdisc show
    run_cmd "[1.11] iptables (filter)" iptables -L -v -n --line-numbers
    run_cmd "[1.12] iptables (nat)" iptables -t nat -L -v -n --line-numbers
    run_cmd "[1.13] iptables (mangle - проверка правил TCPMSS clamping и маркировки fwmark)" iptables -t mangle -L -v -n --line-numbers
    run_cmd "[1.14] iptables (raw)" iptables -t raw -L -v -n --line-numbers
    run_cmd "[1.15] nftables ruleset" nft list ruleset
}

# ==============================================================================
# ФУНКЦИЯ 1.B: ГЛУБОКАЯ ИНСПЕКЦИЯ ВСЕХ ТИПОВ ТУННЕЛЕЙ, VPN И ПРОКСИ КАСКАДА
# ==============================================================================
collect_all_tunnels_and_proxies() {
    echo "=== [2.1] Полная ревизия всех протоколов туннелирования, VPN, прокси и сетевых интерфейсов каскада ==="

    echo "--- [A] Виртуальные и туннельные интерфейсы ядра (tun, tap, wg, amnezia, gre, ipip, sit, vxlan, geneve, l2tp, ppp, vti, xfrm, tailscale, zt) ---"
    ip -d -s link show | grep -B 1 -A 6 -E "tun|tap|wg|awg|gre|gretap|erspan|ipip|sit|vxlan|geneve|l2tp|ppp|vti|xfrm|tailscale|zt|nebula|warp|utun" || echo "Туннельных сетевых интерфейсов на уровне L2/L3 не обнаружено (возможно, используется L4/L7 проксирование без виртуального интерфейса)."
    echo ""

    echo "--- [B] WireGuard / AmneziaWG / BoringTun (интерфейсы, пиры, ключи, свежие хендшейки, трафик) ---"
    if command -v wg >/dev/null 2>&1; then
        WG_OUT=$(wg show all 2>/dev/null)
        if [ -n "$WG_OUT" ]; then
            echo "$WG_OUT"
        else
            echo "Активных интерфейсов WireGuard не найдено."
        fi
    else
        echo "Утилита wg не установлена."
    fi
    if command -v awg >/dev/null 2>&1; then
        echo "[AmneziaWG (awg show all)]:"
        awg show all 2>/dev/null
    fi
    echo ""

    echo "--- [C] Политики и состояния шифрования ядра XFRM / IPsec / StrongSwan / Libreswan (ip xfrm) ---"
    echo "[XFRM Policy]:"
    ip -s xfrm policy 2>/dev/null || true
    echo "[XFRM State]:"
    ip -s xfrm state 2>/dev/null || true
    if command -v ipsec >/dev/null 2>&1; then
        ipsec statusall 2>/dev/null || true
    fi
    if command -v swanctl >/dev/null 2>&1; then
        swanctl --list-sas 2>/dev/null || true
    fi
    echo ""

    echo "--- [D] L3/L2 туннели ядра (IPIP, GRE, SIT, VXLAN, L2TP) ---"
    ip -s tunnel show 2>/dev/null || true
    if command -v ip >/dev/null 2>&1; then
        ip l2tp show tunnel 2>/dev/null || true
        ip l2tp show session 2>/dev/null || true
    fi
    echo ""

    echo "--- [E] Прокси-серверы и средства обхода ТСПУ (Xray, V2Ray, Sing-box, Hysteria2, Tuic, Trojan, Shadowsocks, OpenVPN, Cloak, ShadowTLS, Reality, Gost, Socat, HAProxy, Nginx, Caddy, Chisel, Frp, Rathole, Tor, SSH-туннели, MTProto) ---"
    echo "[Активные процессы и их аргументы запуска]:"
    ps -eo pid,user,pcpu,pmem,etime,args | grep -E "xray|v2ray|sing-box|hysteria|tuic|trojan|ss-server|ss-local|ss-redir|ss-tunnel|shadowsocks|v2ray-plugin|xray-plugin|obfs-server|obfs-local|ck-server|ck-client|cloak|shadow-tls|naive|brook|mieru|juicity|openvpn|ocserv|softether|wg-quick|boringtun|amnezia|gost|socat|haproxy|nginx|envoy|caddy|traefik|rathole|frps|frpc|chisel|wstunnel|stunnel|sslh|sniproxy|nebula|tailscaled|zerotier-one|cloudflared|warp-svc|tor|mtproto|mtg|telemt|3proxy|tinyproxy|squid|danted|microsocks|badvpn|udpgw|udp2raw|udpspeeder|kcptun|ipt2socks|tun2socks|redsocks|tpws|nfqws|zapret|byedpi|goodbyedpi|spoofdpi" | grep -v "grep -E" || echo "Ни одного известного процесса прокси/туннеля/DPI-обхода в списке процессов не найдено."
    echo ""

    echo "--- [F] Системные службы systemd, связанные с VPN / Прокси / Туннелями ---"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl list-units --type=service --state=running --no-pager 2>/dev/null | grep -iE "vpn|wg|wireguard|amnezia|xray|v2ray|sing-box|hysteria|tuic|trojan|shadowsocks|ss-|gost|socat|haproxy|nginx|caddy|envoy|frp|rathole|chisel|stunnel|sslh|cloak|tailscale|zerotier|nebula|warp|tor|3proxy|dante|zapret|docker|containerd" || echo "Соответствующих активных systemd-служб не найдено."
    fi
    echo ""

    echo "--- [G] Запущенные Docker / Podman контейнеры ---"
    if command -v docker >/dev/null 2>&1; then
        docker ps --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null || echo "Docker демон недоступен или нет контейнеров."
    elif command -v podman >/dev/null 2>&1; then
        podman ps --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null || true
    else
        echo "Docker / Podman не установлены."
    fi
    echo ""

    echo "--- [H] Активные SSH-туннели (Port Forwarding / ProxyJump / SOCKS -D / tun -w) ---"
    ps -eo pid,user,etime,args | grep -E "ssh .*(-L|-R|-D|-W|-w|notty)" | grep -v "grep" || echo "Активных пробросов портов через SSH не обнаружено."
    echo ""
}

# ==============================================================================
# ФУНКЦИЯ 2: СНЯТИЕ ДАННЫХ О «ЖИЗНИ СОЕДИНЕНИЯ» ПОСТФАКТУМ (РЕЖИМ 1)
# ==============================================================================
collect_live_cascade_state() {
    echo "##################################################################"
    echo "# БЛОК 2: АНАЛИЗ «ЖИЗНИ СОЕДИНЕНИЯ» И РАБОТАЮЩЕГО КАСКАДА (ПОСТФАКТУМ)"
    echo "##################################################################"
    echo ""

    collect_all_tunnels_and_proxies

    echo "=== [2.2] Детальная анатомия ВСЕХ активных TCP-соединений (ss -tinpe) ==="
    ss -tinpe state established
    echo ""

    echo "=== [2.3] Активные UDP-потоки и сокеты (ss -uapne) ==="
    ss -uapne
    echo ""

    echo "=== [2.4] ТОП-30 IP-адресов по количеству открытых соединений с этим сервером ==="
    ss -ntu state established | awk 'NR>1 {print $5}' | sed 's/:[^:]*$//' | sort | uniq -c | sort -nr | head -n 30
    echo ""

    echo "=== [2.5] Глобальные накопительные счетчики сетевого стека за время жизни сервера (nstat -az) ==="
    if command -v nstat >/dev/null 2>&1; then
        nstat -az | grep -E "Ip|Icmp|Tcp|Udp|TcpExt"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -s
    else
        cat /proc/net/snmp
        echo ""
        cat /proc/net/netstat
    fi
    echo ""

    echo "=== [2.6] Таблица отслеживания соединений Netfilter Conntrack ==="
    if [ -f /proc/sys/net/netfilter/nf_conntrack_count ]; then
        echo "Заполнено записей conntrack: $(cat /proc/sys/net/netfilter/nf_conntrack_count) из $(cat /proc/sys/net/netfilter/nf_conntrack_max)"
    fi
    if command -v conntrack >/dev/null 2>&1 && [ "$EUID" -eq 0 ]; then
        echo "--- Статистика conntrack (-S) ---"
        conntrack -S 2>/dev/null
        echo ""
        echo "--- Выборка топ-50 активных потоков conntrack (-L) ---"
        conntrack -L 2>/dev/null | grep -E "ESTABLISHED|ASSURED" | head -n 50
    elif [ -f /proc/net/nf_conntrack ]; then
        echo "--- Выборка топ-50 активных потоков из /proc/net/nf_conntrack ---"
        grep -E "ESTABLISHED|ASSURED" /proc/net/nf_conntrack | head -n 50
    else
        echo "[!] Утилита conntrack и /proc/net/nf_conntrack недоступны."
    fi
    echo ""

    if [ "$DO_PCAP" -eq 1 ] && command -v tcpdump >/dev/null 2>&1 && [ "$EUID" -eq 0 ]; then
        echo "=== [2.7] Снимок ЖИВОГО движения IP-пакетов на сервере за ${LIVE_DURATION} секунд (tcpdump) ==="
        SSH_PORT=$( echo "$SSH_CLIENT" | awk '{print $3}' )
        if [ -n "$LIVE_FILTER" ]; then
            BPF_EXPR="$LIVE_FILTER"
        elif [ -n "$SSH_PORT" ]; then
            BPF_EXPR="not port $SSH_PORT"
        else
            BPF_EXPR=""
        fi

        LIVE_PCAP_LOG=$(mktemp /tmp/live_pcap_XXXXXX.log)
        if [ -n "$BPF_EXPR" ]; then
            timeout "$LIVE_DURATION" tcpdump -i any -nn -v -tt -c 500 "$BPF_EXPR" > "$LIVE_PCAP_LOG" 2>&1
        else
            timeout "$LIVE_DURATION" tcpdump -i any -nn -v -tt -c 500 > "$LIVE_PCAP_LOG" 2>&1
        fi

        cat "$LIVE_PCAP_LOG"
        echo "------------------------------------------------------------------"
        echo ""
        analyze_pcap_log "$LIVE_PCAP_LOG" "2.8"
        rm -f "$LIVE_PCAP_LOG"
    else
        echo "=== [2.7] Снимок живого движения IP-пакетов пропущен (требуется root и установленный tcpdump) ==="
        echo ""
    fi
}

analyze_pcap_log() {
    local pcap_file="$1"
    local sec_num="$2"
    echo "=== [$sec_num] Сводная аналитика по перехваченным IP-пакетам ==="
    echo "--- Распределение пакетов по интерфейсам и направлениям (In / Out) ---"
    grep -E " In | Out " "$pcap_file" | awk '{print $2, $3}' | sort | uniq -c | sort -nr | head -n 25
    echo ""
    echo "--- Топ-25 самых крупных размеров пакетов в потоке ---"
    grep -oE "length [0-9]+" "$pcap_file" | awk '{print $2}' | sort -nr | uniq -c | head -n 25
    echo ""
    echo "--- Обнаруженные согласования TCP MSS в рукопожатиях [SYN / SYN-ACK] ---"
    grep -E "Flags \[S\]|Flags \[S\.\]" "$pcap_file" | grep -oE "IP [^:]+: .* options \[[^]]+\]" | head -n 40 || echo "Новых TCP SYN рукопожатий не зафиксировано."
    echo ""
    echo "--- Пакеты сброса/ошибок: TCP RST [R] и ICMP Unreachable / Fragmentation Needed ---"
    grep -E "Flags \[R|ICMP .* unreachable|ICMP .* need to frag|mtu [0-9]+" "$pcap_file" | head -n 40 || echo "Пакетов TCP RST или ошибок фрагментации ICMP за время записи не обнаружено."
    echo ""
}

# ==============================================================================
# ФУНКЦИЯ 3: МОНИТОРИНГ В РЕАЛЬНОМ ВРЕМЕНИ С ЗАЩИТОЙ ОТ ОБРЫВА SSH (РЕЖИМ 3)
# ==============================================================================
run_realtime_fail_safe_recorder() {
    RT_WORK_DIR=$(mktemp -d /tmp/net_rt_recorder_XXXXXX)
    RT_PCAP_TEXT="${RT_WORK_DIR}/tcpdump_realtime.log"
    RT_SAMPLES_LOG="${RT_WORK_DIR}/socket_samples.log"
    RT_NSTAT_BEFORE="${RT_WORK_DIR}/nstat_before.log"
    RT_NSTAT_AFTER="${RT_WORK_DIR}/nstat_after.log"
    RT_LINKS_BEFORE="${RT_WORK_DIR}/links_before.log"
    RT_LINKS_AFTER="${RT_WORK_DIR}/links_after.log"

    FINALIZED=0
    RT_START_EPOCH=$(date +%s)
    RT_START_HUMAN=$(date)
    STOP_REASON="User Stop"

    SSH_PORT=$( echo "$SSH_CLIENT" | awk '{print $3}' )
    SSH_CLIENT_IP=$( echo "$SSH_CLIENT" | awk '{print $1}' )
    if [ -n "$LIVE_FILTER" ]; then
        BPF_EXPR="$LIVE_FILTER"
    elif [ -n "$SSH_PORT" ] && [ -n "$SSH_CLIENT_IP" ]; then
        BPF_EXPR="not (host $SSH_CLIENT_IP and port $SSH_PORT)"
    elif [ -n "$SSH_PORT" ]; then
        BPF_EXPR="not port $SSH_PORT"
    else
        BPF_EXPR=""
    fi

    finalize_realtime_report() {
        [ "$FINALIZED" -eq 1 ] && return
        FINALIZED=1

        trap '' INT TERM HUP QUIT PIPE

        RT_END_EPOCH=$(date +%s)
        RT_END_HUMAN=$(date)
        RT_ELAPSED=$((RT_END_EPOCH - RT_START_EPOCH))

        [ -n "$RT_TCPDUMP_PID" ] && kill -INT "$RT_TCPDUMP_PID" 2>/dev/null
        [ -n "$RT_SAMPLER_PID" ] && kill -TERM "$RT_SAMPLER_PID" 2>/dev/null
        sleep 1
        [ -n "$RT_TCPDUMP_PID" ] && kill -9 "$RT_TCPDUMP_PID" 2>/dev/null
        [ -n "$RT_SAMPLER_PID" ] && kill -9 "$RT_SAMPLER_PID" 2>/dev/null

        if command -v nstat >/dev/null 2>&1; then
            nstat -az > "$RT_NSTAT_AFTER" 2>/dev/null
        else
            cat /proc/net/snmp /proc/net/netstat > "$RT_NSTAT_AFTER" 2>/dev/null
        fi
        ip -s -s link > "$RT_LINKS_AFTER" 2>/dev/null

        {
            echo "##################################################################"
            echo "# БЛОК 2: ОТЧЕТ МОНИТОРИНГА В РЕАЛЬНОМ ВРЕМЕНИ («ЧЕРНЫЙ ЯЩИК»)   #"
            echo "##################################################################"
            echo "  Старт записи:        $RT_START_HUMAN"
            echo "  Остановка записи:    $RT_END_HUMAN"
            echo "  Длительность сессии: ${RT_ELAPSED} секунд"
            echo "  Причина остановки:   $STOP_REASON"
            echo "  Фильтр перехвата:    ${BPF_EXPR:-ВЕСЬ ТРАФИК}"
            echo "=================================================================="
            echo ""

            echo "=== [2.1] Сравнение счетчиков стека ДО и ПОСЛЕ сессии (ДЕЛЬТА за ${RT_ELAPSED} сек) ==="
            if [ -f "$RT_NSTAT_BEFORE" ] && [ -f "$RT_NSTAT_AFTER" ]; then
                awk '
                    NR==FNR { before[$1]=$2; next }
                    ($1 in before) {
                        delta = $2 - before[$1];
                        if (delta > 0 && $1 ~ /Ip|Icmp|Tcp|Udp/) {
                            printf "  %-38s : +%d (было: %d -> стало: %d)\n", $1, delta, before[$1], $2
                        }
                    }
                ' "$RT_NSTAT_BEFORE" "$RT_NSTAT_AFTER"
            fi
            echo ""

            echo "=== [2.2] Состояние интерфейсов и счетчиков дропов ПОСЛЕ завершения теста ==="
            cat "$RT_LINKS_AFTER"
            echo ""

            echo "=== [2.3] Срез сокетов и активных туннелей на момент завершения записи ==="
            collect_all_tunnels_and_proxies

            echo "=== [2.4] Журнал периодического опроса активных соединений во время теста ==="
            if [ -f "$RT_SAMPLES_LOG" ]; then
                cat "$RT_SAMPLES_LOG"
            else
                echo "Нет записей сэмплера."
            fi
            echo ""

            if [ -f "$RT_PCAP_TEXT" ] && [ -s "$RT_PCAP_TEXT" ]; then
                analyze_pcap_log "$RT_PCAP_TEXT" "2.5"

                echo "=== [2.6] Хронологический лог перехваченных IP-пакетов ==="
                TOTAL_LINES=$(wc -l < "$RT_PCAP_TEXT")
                echo "Всего зафиксировано строк в дампе пакетов: $TOTAL_LINES"
                echo ""
                if [ "$TOTAL_LINES" -le 3000 ]; then
                    cat "$RT_PCAP_TEXT"
                else
                    echo "--- [НАЧАЛО ЗАПИСИ ПАКЕТОВ (первые 1500 строк)] ---"
                    head -n 1500 "$RT_PCAP_TEXT"
                    echo ""
                    echo "... [пропущено $((TOTAL_LINES - 3000)) промежуточных строк] ..."
                    echo ""
                    echo "--- [КОНЕЦ ЗАПИСИ ПАКЕТОВ ПЕРЕД ОСТАНОВКОЙ (последние 1500 строк)] ---"
                    tail -n 1500 "$RT_PCAP_TEXT"
                fi
            else
                echo "=== [2.5] Лог tcpdump пуст или перехват был отключен ==="
            fi
            echo ""
            echo "=================================================================="
            echo " ЗАПИСЬ В РЕАЛЬНОМ ВРЕМЕНИ УСПЕШНО СОХРАНЕНА: $(date)"
            echo "=================================================================="
        } >> "$OUTPUT_FILE" 2>&1

        rm -rf "$RT_WORK_DIR"

        echo "" >&2
        echo "==========================================================================" >&2
        echo "[+] ЗАПИСЬ ОСТАНОВЛЕНА ($STOP_REASON). Длительность: ${RT_ELAPSED} сек." >&2
        echo "[+] Полный отчет реального времени надежно сохранен в файл:" >&2
        echo "    $OUTPUT_FILE" >&2
        echo "==========================================================================" >&2
        exit 0
    }

    trap 'STOP_REASON="Ручная остановка пользователем (SIGINT / Ctrl+C)"; finalize_realtime_report' INT QUIT
    trap 'STOP_REASON="Сигнал завершения процесса (SIGTERM)"; finalize_realtime_report' TERM
    trap 'STOP_REASON="Обрыв SSH-канала управления (SIGHUP Fail-Safe)"; finalize_realtime_report' HUP
    trap 'STOP_REASON="Разрыв потока терминала (SIGPIPE Fail-Safe)"; finalize_realtime_report' PIPE
    trap 'STOP_REASON="Завершение скрипта (EXIT)"; finalize_realtime_report' EXIT

    {
        echo "=================================================================="
        echo " SERVER NETWORK & CASCADE DIAGNOSTIC REPORT (v3.1 - REAL-TIME MODE)"
        echo " Date:     $RT_START_HUMAN"
        echo " Hostname: $HOST_NAME"
        echo " Kernel:   $(uname -a)"
        echo " Mode:     3 (Real-Time Fail-Safe Recorder)"
        echo " Filter:   ${BPF_EXPR:-ALL (excluding current SSH)}"
        echo "=================================================================="
        echo ""
        collect_base_system_info
    } > "$OUTPUT_FILE" 2>&1

    if command -v nstat >/dev/null 2>&1; then
        nstat -az > "$RT_NSTAT_BEFORE" 2>/dev/null
    else
        cat /proc/net/snmp /proc/net/netstat > "$RT_NSTAT_BEFORE" 2>/dev/null
    fi
    ip -s -s link > "$RT_LINKS_BEFORE" 2>/dev/null

    RT_TCPDUMP_PID=""
    if [ "$DO_PCAP" -eq 1 ] && command -v tcpdump >/dev/null 2>&1 && [ "$EUID" -eq 0 ]; then
        if [ -n "$BPF_EXPR" ]; then
            tcpdump -i any -nn -v -tt -l "$BPF_EXPR" > "$RT_PCAP_TEXT" 2>&1 &
        else
            tcpdump -i any -nn -v -tt -l > "$RT_PCAP_TEXT" 2>&1 &
        fi
        RT_TCPDUMP_PID=$!
    fi

    (
        SAMPLE_NUM=0
        while true; do
            SAMPLE_NUM=$((SAMPLE_NUM + 1))
            {
                echo ">>> [СЭМПЛ #${SAMPLE_NUM} | Время: $(date +%H:%M:%S) (+$(( $(date +%s) - RT_START_EPOCH ))s)] <<<"
                echo "[Активные TCP-соединения с ненулевой очередью или трафиком]:"
                if [ -n "$LIVE_FILTER" ]; then
                    CLEAN_IP=$(echo "$LIVE_FILTER" | grep -oE "[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+" | head -n 1 || true)
                    if [ -n "$CLEAN_IP" ]; then
                        ss -tin state established | grep -A 1 -E "${CLEAN_IP}|10\.200\.200\.|100\.|172\.16\.|:443 " | head -n 40 || echo "  (нет активных TCP-соединений каскада в эту секунду)"
                    else
                        ss -tin state established | head -n 30
                    fi
                else
                    if [ -n "$SSH_PORT" ]; then
                        ss -tin state established | grep -v -B 0 -A 1 ":$SSH_PORT " | head -n 40
                    else
                        ss -tin state established | head -n 40
                    fi
                fi
                echo ""
                echo "[Сводка сокетов (ss -s) и conntrack]:"
                ss -s | grep -E "Total:|TCP:|UDP:"
                if [ -f /proc/sys/net/netfilter/nf_conntrack_count ]; then
                    echo "Conntrack active: $(cat /proc/sys/net/netfilter/nf_conntrack_count)"
                fi
                echo "------------------------------------------------------------------"
            } >> "$RT_SAMPLES_LOG" 2>&1
            sleep "$RT_SAMPLE_INTERVAL"
        done
    ) &
    RT_SAMPLER_PID=$!

    echo ""
    echo "=========================================================================="
    echo " [!] РЕЖИМ МОНИТОРИНГА В РЕАЛЬНОМ ВРЕМЕНИ АКТИВИРОВАН!"
    echo "--------------------------------------------------------------------------"
    echo "  * Файл отчета:        $OUTPUT_FILE"
    echo "  * Фильтр пакетов:     ${BPF_EXPR:-весь трафик}"
    echo "  * Интервал сэмплов:   каждые ${RT_SAMPLE_INTERVAL} сек."
    echo "  * Авто-таймаут:       ${MAX_RT_TIME} сек."
    echo "--------------------------------------------------------------------------"
    echo "  ТЕПЕРЬ ВЫ МОЖЕТЕ ПОЛЬЗОВАТЬСЯ КАСКАДОМ / ТЕСТИРОВАТЬ СОЕДИНЕНИЕ."
    echo ""
    echo "  Как остановить запись и сохранить отчет:"
    echo "    Способ Б (Штатный):  Нажмите [ENTER], введите 'q' или нажмите [Ctrl+C]"
    echo "    Способ А (Аварийный): Обрыв SSH-канала перехватится автоматически!"
    echo "=========================================================================="

    ELAPSED_WAIT=0
    while [ "$ELAPSED_WAIT" -lt "$MAX_RT_TIME" ]; do
        if [ -t 0 ]; then
            if read -r -t 2 USER_CMD; then
                STOP_REASON="Пользователь нажал Enter / ввел команду остановки ('$USER_CMD')"
                finalize_realtime_report
            fi
            READ_STATUS=$?
            if [ "$READ_STATUS" -eq 1 ]; then
                STOP_REASON="Обнаружено закрытие входного потока SSH (EOF на stdin)"
                finalize_realtime_report
            fi
        else
            sleep 2
        fi
        ELAPSED_WAIT=$((ELAPSED_WAIT + 2))
        if [ $((ELAPSED_WAIT % 10)) -eq 0 ]; then
            PKT_CNT=0
            [ -f "$RT_PCAP_TEXT" ] && PKT_CNT=$(wc -l < "$RT_PCAP_TEXT")
            echo -ne "\r[*] Идет запись: ${ELAPSED_WAIT} сек. | Перехвачено строк пакетов: ${PKT_CNT} ... (Нажмите Enter или Ctrl+C для СТОП) "
        fi
    done

    STOP_REASON="Достигнут максимальный страховочный таймер (${MAX_RT_TIME} сек)"
    finalize_realtime_report
}

# ==============================================================================
# ФУНКЦИЯ 4: АКТИВНОЕ ТЕСТИРОВАНИЕ КАСКАДНОЙ ПАРЫ СЕРВЕРОВ (РЕЖИМ 2)
# ==============================================================================
collect_active_pair_tests() {
    if [ ${#TARGETS[@]} -eq 0 ]; then
        echo "##################################################################"
        echo "# БЛОК 3: АКТИВНОЕ ТЕСТИРОВАНИЕ ПАРЫ ПРОПУЩЕНО (НЕ УКАЗАНЫ IP)   #"
        echo "##################################################################"
        echo ""
        return
    fi

    echo "##################################################################"
    echo "# БЛОК 3: АКТИВНАЯ ПРОВЕРКА КАСКАДНОЙ ПАРЫ ДО ЦЕЛЕВЫХ СЕРВЕРОВ"
    echo "##################################################################"
    echo ""

    IFS=',' read -r -a T_PORTS <<< "$TCP_PORTS"
    IFS=',' read -r -a U_PORTS <<< "$UDP_PORTS"

    for TARGET in "${TARGETS[@]}"; do
        echo "=================================================================="
        echo " >>> АНАЛИЗ КАСКАДНОЙ ПАРЫ: $HOST_NAME  <===>  $TARGET"
        echo "=================================================================="
        echo ""

        echo "--- [3.1] Маршрут ядра и кэш PMTU до $TARGET ---"
        ip -d route get "$TARGET"
        echo ""

        echo "--- [3.2] Проверка ICMP Ping ---"
        ping -c 10 -i 0.2 -W 2 "$TARGET"
        echo ""

        echo "--- [3.3] Поиск реального Path MTU (PMTU Discovery с флагом DF) ---"
        FOUND_MTU=0
        for PAYLOAD in 1472 1464 1452 1422 1392 1372 1332 1252; do
            MTU_VAL=$((PAYLOAD + 28))
            if ping -c 2 -M do -s "$PAYLOAD" -W 1 "$TARGET" >/dev/null 2>&1; then
                echo "  [+] УСПЕХ: Payload ${PAYLOAD} байт -> Path MTU >= ${MTU_VAL} (TCP MSS <= $((MTU_VAL - 40)))"
                if [ "$FOUND_MTU" -eq 0 ]; then
                    FOUND_MTU=$MTU_VAL
                fi
                break
            else
                echo "  [-] БЛОК/ФРАГМЕНТАЦИЯ: Payload ${PAYLOAD} байт (MTU ${MTU_VAL}) НЕ проходит"
            fi
        done
        echo ""

        echo "--- [3.4] Трассировка маршрута (MTR / Traceroute) ---"
        if command -v mtr >/dev/null 2>&1; then
            mtr -r -w -c 10 -n "$TARGET"
        elif command -v traceroute >/dev/null 2>&1; then
            traceroute -n -I -q 2 -w 2 "$TARGET"
        else
            echo "[!] Не найдены mtr или traceroute."
        fi
        echo ""

        echo "--- [3.5] Проверка открытости TCP и UDP портов ---"
        for P in "${T_PORTS[@]}"; do
            if timeout 2 bash -c "</dev/tcp/$TARGET/$P" 2>/dev/null; then
                echo "  [TCP $P] ОТКРЫТ"
            else
                echo "  [TCP $P] НЕДОСТУПЕН/ЗАКРЫТ"
            fi
        done
        echo ""

        echo "--- [3.7] Проверка TLS Handshake и HTTP/HTTPS (порт 443) ---"
        if command -v curl >/dev/null 2>&1; then
            curl -I -k -s -S --connect-timeout 3 -m 5 \
                -w "\n[Метрики Curl] DNS: %{time_namelookup}s | TCP: %{time_connect}s | TLS: %{time_appconnect}s | Total: %{time_total}s\n" \
                "https://${TARGET}:443" 2>&1
        else
            echo "[!] Утилита curl не установлена."
        fi
        echo ""

        echo "--- [3.8] Тестирование пропускной способности (iperf3 на порт $IPERF_PORT) ---"
        if command -v iperf3 >/dev/null 2>&1; then
            iperf3 -c "$TARGET" -p "$IPERF_PORT" -P 2 -t 3 --connect-timeout 2000 2>&1 || echo "  [!] iperf3 сервер недоступен."
        else
            echo "[!] Утилита iperf3 не установлена."
        fi
        echo ""
    done
}

# ==============================================================================
# ГЛАВНЫЙ ПЕРЕКЛЮЧАТЕЛЬ РЕЖИМОВ
# ==============================================================================

if [ "$MODE" = "3" ]; then
    run_realtime_fail_safe_recorder
    exit 0
fi

echo "[*] Хост: $HOST_NAME | Выбран режим: $MODE ($MODE_TAG)"
echo "[*] Папка сохранения отчетов: $OUT_DIR"
echo "[*] Файл отчета: $OUTPUT_FILE"

{
    echo "=================================================================="
    echo " SERVER NETWORK & CASCADE DIAGNOSTIC REPORT (v3.1)"
    echo " Date:     $(date)"
    echo " Hostname: $HOST_NAME"
    echo " Kernel:   $(uname -a)"
    echo " Mode:     $MODE ($MODE_TAG)"
    if [ "$MODE" = "1" ] || [ "$MODE" = "4" ]; then
        echo " Live Capture Duration: ${LIVE_DURATION}s | Filter: ${LIVE_FILTER:-ALL}"
    fi
    if [ "$MODE" = "2" ] || [ "$MODE" = "4" ]; then
        echo " Target Pair IPs:       ${TARGETS[*]:-None}"
    fi
    echo "=================================================================="
    echo ""

    if [ "$EUID" -ne 0 ]; then
        echo "[ВНИМАНИЕ] Скрипт запущен БЕЗ прав root (sudo)!"
        echo ""
    fi

    collect_base_system_info

    case "$MODE" in
        1)
            collect_live_cascade_state
            ;;
        2)
            collect_active_pair_tests
            ;;
        4)
            collect_live_cascade_state
            collect_active_pair_tests
            ;;
    esac

    echo "=================================================================="
    echo " ДИАГНОСТИКА ЗАВЕРШЕНА: $(date)"
    echo "=================================================================="

} > "$OUTPUT_FILE" 2>&1

echo "[+] Готово! Отчет сохранен в файл:"
echo "    $OUTPUT_FILE"
NET_AUDIT_EOF
    chmod +x /usr/local/bin/bobarev-network-audit.sh
    ln -sf /usr/local/bin/bobarev-network-audit.sh /usr/local/bin/network-audit 2>/dev/null || true
}

mod_network_cascade_audit() {
    install_network_audit_tool
    while true; do
        MODULE_CANCELED=false
        local default_peer_ip="" default_capture_ip=""
        if [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            if [ -n "${FOREIGN_WG_ENDPOINT:-}" ]; then
                default_peer_ip=$(echo "$FOREIGN_WG_ENDPOINT" | cut -d: -f1)
                default_capture_ip="$default_peer_ip"
            elif [ -n "${EXIT_TS_IP:-}" ]; then
                default_peer_ip="$EXIT_TS_IP"
                if [[ ! "$EXIT_TS_IP" =~ ^100\. ]]; then
                    default_capture_ip="$EXIT_TS_IP"
                fi
            fi
        fi

        local na_choice=""
        if ! smart_menu " Аудит сети и каскадных пар" "\nВыберите режим диагностики сети, туннелей и обхода ТСПУ:\n(Отчет сохраняется в домашнюю директорию пользователя)" 19 $WT_WIDTH 6 "na_choice" \
        "1" " Срез состояния системы" \
        "2" " Тест связи между серверами" \
        "3" " Мониторинг трафика Live" \
        "4" " Полный комплексный аудит" \
        "5" " Запуск консольного меню" \
        "0" " Вернуться в главное меню" || [ "$na_choice" = "0" ]; then
            break
        fi

        clear
        case "$na_choice" in
            1)
                local dur="15"
                prompt_default "Сколько секунд записывать срез живых IP-пакетов (tcpdump)?" "15" dur
                if [ "$MODULE_CANCELED" = true ]; then continue; fi
                dur="${dur//[^0-9]/}"
                [ -z "$dur" ] && dur="15"

                local flt=""
                prompt_default "IP второго узла для фильтрации (оставьте пустым для записи ВСЕГО трафика):" "$default_capture_ip" flt
                if [ "$MODULE_CANCELED" = true ]; then continue; fi

                if [ -n "$flt" ]; then
                    if [[ "$flt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                        flt="host $flt"
                    fi
                    /usr/local/bin/bobarev-network-audit.sh -m 1 -d "$dur" -f "$flt" || true
                else
                    /usr/local/bin/bobarev-network-audit.sh -m 1 -d "$dur" || true
                fi
                pause_enter
                ;;
            2)
                local target_ips=""
                prompt_default "Введите IP целевого сервера(ов) через пробел для проверки пары:" "$default_peer_ip" target_ips
                if [ "$MODULE_CANCELED" = true ] || [ -z "$target_ips" ]; then continue; fi

                local t_ports="22,80,443,8080,8443,51888"
                prompt_default "TCP-порты для проверки открытости (через запятую):" "$t_ports" t_ports
                if [ "$MODULE_CANCELED" = true ]; then continue; fi

                local u_ports="53,443,51820,51888,1194"
                prompt_default "UDP-порты для проверки (через запятую):" "$u_ports" u_ports
                if [ "$MODULE_CANCELED" = true ]; then continue; fi

                /usr/local/bin/bobarev-network-audit.sh -m 2 -t "$target_ips" -p "$t_ports" -u "$u_ports" || true
                pause_enter
                ;;
            3)
                local flt_rt=""
                prompt_default "IP второго узла/клиента для фильтрации (пусто — весь трафик кроме SSH):" "$default_capture_ip" flt_rt
                if [ "$MODULE_CANCELED" = true ]; then continue; fi

                local max_rt="3600"
                prompt_default "Максимальный страховочный таймер авто-остановки (сек):" "3600" max_rt
                if [ "$MODULE_CANCELED" = true ]; then continue; fi
                max_rt="${max_rt//[^0-9]/}"
                [ -z "$max_rt" ] && max_rt="3600"

                if [ -n "$flt_rt" ]; then
                    if [[ "$flt_rt" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                        flt_rt="host $flt_rt"
                    fi
                    /usr/local/bin/bobarev-network-audit.sh -m 3 -d "$max_rt" -f "$flt_rt" || true
                else
                    /usr/local/bin/bobarev-network-audit.sh -m 3 -d "$max_rt" || true
                fi
                pause_enter
                ;;
            4)
                local dur_c="15"
                prompt_default "Сколько секунд записывать срез IP-пакетов в Режиме 1?" "15" dur_c
                if [ "$MODULE_CANCELED" = true ]; then continue; fi
                dur_c="${dur_c//[^0-9]/}"
                [ -z "$dur_c" ] && dur_c="15"

                local target_ips_c=""
                prompt_default "Введите IP целевого сервера(ов) через пробел для Режима 2:" "$default_peer_ip" target_ips_c
                if [ "$MODULE_CANCELED" = true ] || [ -z "$target_ips_c" ]; then continue; fi

                /usr/local/bin/bobarev-network-audit.sh -m 4 -d "$dur_c" -t "$target_ips_c" || true
                pause_enter
                ;;
            5)
                /usr/local/bin/bobarev-network-audit.sh || true
                pause_enter
                ;;
        esac
    done
}

run_full_auto_setup() {
    echo " ЗАПУСК ПОСЛЕДОВАТЕЛЬНОЙ НАСТРОЙКИ ВСЕХ КОМПОНЕНТОВ..."
    local local_aborted=false
    for m in mod_timezone mod_hostname mod_apt_update mod_user_setup mod_ssh_key mod_ssh_config mod_hardening mod_ufw mod_lock_root_auto mod_tailscale_auto mod_logging_manager_auto mod_ram_flash_opt; do
        MODULE_CANCELED=false
        $m
        if [ "$MODULE_CANCELED" = true ]; then
            echo -e "${C_YELLOW} Автоматическая настройка прервана.${C_RESET}"
            local_aborted=true
            break
        fi
    done
    if [ "$local_aborted" = false ]; then echo -e "\n${C_GREEN} ВСЕ ЭТАПЫ НАСТРОЙКИ УСПЕШНО ЗАВЕРШЕНЫ!${C_RESET}"; fi
    MODULE_CANCELED=false
}

nm_bound() {
    return 1
}

nm_yes() {
    prompt_yn "$1" "${2:-false}"
}

# Автоматическое самовосстановление DNS и приоритета IPv4 при каждом
# запуске скрипта
if [ "$(id -u 2>/dev/null || echo 1)" = "0" ]; then
    ensure_ipv4_precedence_and_host_dns 2>/dev/null || true
fi

# ==============================================================================
# ОБРАБОТКА CLI-АРГУМЕНТОВ И БЫСТРЫХ КОМАНД
# ==============================================================================
bobarev_cli_status() {
    echo "=== BOBAREV CLI STATUS ==="
    echo "Версия: $SCRIPT_VERSION"
    if command -v systemctl >/dev/null 2>&1; then
        for u in bobarev-xray.service yggdrasil.service bobarev-ygg-net.service bobarev-usque-tun.service usque.service hysteria-server.service hysteria-client.service wg-quick@wg0 derper.service bobarev-router-v2.service; do
            if systemctl list-unit-files "$u" >/dev/null 2>&1; then
                printf '%-32s %s
' "$u" "$(systemctl is-active "$u" 2>/dev/null || echo unknown)"
            fi
        done
    fi
    if command -v tailscale >/dev/null 2>&1; then
        echo "Tailscale: $(tailscale status >/dev/null 2>&1 && echo active || echo inactive)"
    fi
    if command -v ufw >/dev/null 2>&1; then
        echo "UFW: $(ufw status | head -n 1)"
    fi
    return 0
}

bobarev_cli_vless_status() {
    echo "=== BOBAREV VLESS / XHTTP STATUS ==="
    if [ -f /etc/default/bobarev-cascade ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-cascade
        echo "Роль: ${CASCADE_ROLE:-unknown}"
        echo "Порт: ${XRAY_PORT:-443}/tcp"
        echo "SNI:  ${XRAY_SNI:-www.microsoft.com}"
        echo "Выход: ${VLESS_OUT_MODE:-${FOREIGN_EXIT_MODE:-direct}}"
    else
        echo "Конфигурация не найдена."
    fi
    if systemctl is-active --quiet bobarev-xray.service; then
        echo "Xray VLESS / XHTTP: активен"
    else
        echo "Xray VLESS / XHTTP: не активен"
    fi
    return 0
}

bobarev_cli_tailscale_status() {
    echo "=== BOBAREV TAILSCALE STATUS ==="
    if command -v tailscale >/dev/null 2>&1; then
        tailscale status || true
    else
        echo "Tailscale не установлен."
    fi
    return 0
}

bobarev_cli_router_status() {
    echo "=== BOBAREV ROUTER STATUS ==="
    echo "IP forward: $(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
    echo "WAN: $(get_wan_if 2>/dev/null || echo unknown)"
    if command -v ufw >/dev/null 2>&1; then
        echo "UFW: $(ufw status | head -n 1)"
    fi
    return 0
}

if [ "${1:-}" != "" ]; then
    case "${1:-}" in
        --bobarev-mullvad)
            manage_cascade_naive_ts_warp
            exit $?
            ;;
        --audit|-a)
            mod_server_audit
            exit 0
            ;;
        --net-audit|-n)
            install_network_audit_tool
            shift
            /usr/local/bin/bobarev-network-audit.sh "$@"
            exit 0
            ;;
        --update|-u)
            mod_apt_update
            exit 0
            ;;
        --backup|-b)
            mod_backup_manager
            exit 0
            ;;
        --auto)
            run_full_auto_setup
            exit 0
            ;;
        status)
            bobarev_cli_status
            exit 0
            ;;
        vless-status|naive-status)
            bobarev_cli_vless_status
            exit 0
            ;;
        tailscale-status)
            bobarev_cli_tailscale_status
            exit 0
            ;;
        router-status)
            bobarev_cli_router_status
            exit 0
            ;;
        --help|-h)
            echo -e "${C_BOLD}BOBAREV SHELL v${SCRIPT_VERSION} (Clean Server & Tailscale-First — VLESS-REALITY XTLS Vision Edition)${C_RESET}"
            echo "Использование: $0 [опция]"
            echo "  (без опций)       Запуск интерактивного меню"
            echo "  --audit, -a       Интеллектуальный аудит состояния сервера"
            echo "  --net-audit, -n   Глубокий аудит сети, ТСПУ и каскадных пар"
            echo "  --update, -u      Обновление пакетов, приоритет IPv4 и настройка zRAM"
            echo "  --backup, -b      Экспорт или импорт настроек сервера"
            echo "  --auto            Последовательная первичная настройка сервера (Шаги 1-12)"
            echo "  status            Краткая сводка состояния служб, Tailscale и UFW"
            echo "  vless-status      Статус конфигурации VLESS-REALITY (XTLS Vision)"
            echo "  tailscale-status  Статус узлов Tailscale"
            echo "  router-status     Статус маршрутизации (IP forward, WAN, UFW)"
            echo "  --help, -h        Показать эту справку"
            exit 0
            ;;
        *)
            echo -e "${C_RED}Неизвестный параметр: $1${C_RESET} (используйте --help для справки)" >&2
            exit 1
            ;;
    esac
fi

# ==============================================================================
# СИСТЕМА МЕНЮ (ОПТИМИЗИРОВАННАЯ ДЛЯ ЧИСТОГО СЕРВЕРА С ПРИОРИТЕТОМ TAILSCALE)
# ==============================================================================
menu_server_security() {
    while true; do
        MODULE_CANCELED=false
        local choice=""
        if ! smart_menu "🛠 БАЗОВАЯ НАСТРОЙКА И БЕЗОПАСНОСТЬ" "Выберите этап настройки сервера:" 23 "$WT_WIDTH" 16 choice \
            "1" "Часовой пояс" \
            "2" "Имя сервера - Hostname" \
            "3" "Обновление пакетов, защита DNS и zRAM" \
            "4" "Создание и настройка пользователя" \
            "5" "Привязка SSH-ключа безопасности" \
            "6" "Конфигурация SSH - порт, ключи, доступ" \
            "7" "Защита от перебора паролей SSH - SSHGuard / Fail2Ban" \
            "8" "Защита ядра и сетевой стек TCP BBR - Sysctl" \
            "9" "Управление брандмауэром - UFW" \
            "10" "Блокировка пароля суперпользователя - root" \
            "11" "Оптимизация RAM и Flash-памяти" \
            "12" "Управление файлом подкачки - Swap" \
            "13" "Утилиты ПК и режим процессора - CPU" \
            "14" "Сброс видеовыхода HDMI" \
            "A" "Выполнить первичную настройку целиком: Шаги 1-12" \
            "0" "⬅ Назад"; then
            return 0
        fi
        if [ -z "$choice" ] || [ "$choice" = "0" ]; then return 0; fi
        clear
        case "$choice" in
            1) mod_timezone || true; pause_enter ;;
            2) mod_hostname || true; pause_enter ;;
            3) mod_apt_update || true; pause_enter ;;
            4) mod_user_setup || true; pause_enter ;;
            5) mod_ssh_key || true; pause_enter ;;
            6) mod_ssh_config || true; pause_enter ;;
            7) mod_ssh_bruteforce_guard || true ;;
            8) mod_hardening || true; pause_enter ;;
            9) manage_ufw_menu || true ;;
            10) mod_lock_root || true; pause_enter ;;
            11) mod_ram_flash_opt || true; pause_enter ;;
            12) mod_swap_manager || true; pause_enter ;;
            13) mod_desktop_apps || true; pause_enter ;;
            14) mod_hdmi_reset || true; pause_enter ;;
            A) run_full_auto_setup || true; pause_enter ;;
        esac
    done
}


# ==============================================================================
# МОДУЛЬ AMNEZIAWG 3.1 (L3-VPN ТУННЕЛЬ ДЛЯ OPENWRT И СМАРТФОНОВ)
# ==============================================================================
ensure_amneziawg_31_installed() {
    if command -v awg >/dev/null 2>&1 && command -v amneziawg-go >/dev/null 2>&1; then
        return 0
    fi
    echo -e "${C_BLUE} Установка AmneziaWG 3.1 (amneziawg-go + awg-tools)...${C_RESET}"
    if grep -qi 'ubuntu' /etc/os-release 2>/dev/null && command -v add-apt-repository >/dev/null 2>&1; then
        add-apt-repository -y ppa:amnezia/ppa >/dev/null 2>&1 || true
        apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq amneziawg-tools amneziawg >/dev/null 2>&1 || true
    fi
    if ! command -v awg >/dev/null 2>&1 || ! command -v amneziawg-go >/dev/null 2>&1; then
        echo -e "${C_BLUE} Сборка актуальных amneziawg-go и amneziawg-tools из официального GitHub...${C_RESET}"
        apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git make gcc golang-go iproute2 iptables >/dev/null 2>&1 || {
            echo -e "${C_RED} Ошибка установки зависимостей для сборки AmneziaWG 3.1.${C_RESET}"
            return 1
        }
        local build_dir="/tmp/awg31_build_$$"
        rm -rf "$build_dir" && mkdir -p "$build_dir"
        if ! command -v amneziawg-go >/dev/null 2>&1; then
            if git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-go.git "$build_dir/go" >/dev/null 2>&1 &&                (cd "$build_dir/go" && make >/dev/null 2>&1 && install -m 0755 amneziawg-go /usr/local/bin/amneziawg-go); then
                :
            else
                echo -e "${C_RED} Не удалось собрать amneziawg-go.${C_RESET}"
                rm -rf "$build_dir"
                return 1
            fi
        fi
        if ! command -v awg >/dev/null 2>&1; then
            if git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git "$build_dir/tools" >/dev/null 2>&1 &&                (cd "$build_dir/tools/src" && make >/dev/null 2>&1 && make install >/dev/null 2>&1); then
                :
            else
                echo -e "${C_RED} Не удалось собрать amneziawg-tools (awg / awg-quick).${C_RESET}"
                rm -rf "$build_dir"
                return 1
            fi
        fi
        rm -rf "$build_dir"
    fi
    if command -v awg >/dev/null 2>&1; then
        echo -e "${C_GREEN} ✔ AmneziaWG 3.1 установлен и готов к работе.${C_RESET}"
        return 0
    fi
    return 1
}

add_amneziawg_31_client_interactive() {
    local cfg_file="/etc/amnezia/amneziawg/awg0.conf"
    local env_file="/etc/amnezia/amneziawg/awg31.env"
    if [ ! -s "$cfg_file" ] || [ ! -s "$env_file" ]; then
        echo -e "${C_YELLOW} Сначала разверните сервер AmneziaWG 3.1 (Пункт 1).${C_RESET}"
        return 1
    fi
    # shellcheck disable=SC1090
    source "$env_file"

    local cname=""
    prompt_default "Введите имя нового клиента AmneziaWG 3.1 (латиница, без пробелов):" "phone" cname
    [ "$MODULE_CANCELED" = true ] && return 0
    cname=$(printf '%s' "$cname" | tr -cd 'A-Za-z0-9_-')
    [ -z "$cname" ] && cname="client_$(date +%s)"

    local next_octet=2
    while grep -q "10\.66\.66\.${next_octet}/32" "$cfg_file" 2>/dev/null; do
        next_octet=$((next_octet + 1))
        if [ "$next_octet" -ge 254 ]; then
            echo -e "${C_RED} Свободные IP в подсети 10.66.66.0/24 закончились.${C_RESET}"
            return 1
        fi
    done

    local c_priv c_pub
    c_priv=$(awg genkey)
    c_pub=$(printf '%s' "$c_priv" | awg pubkey)

    cat << EOF_PEER >> "$cfg_file"

# Client: ${cname}
[Peer]
PublicKey = ${c_pub}
AllowedIPs = 10.66.66.${next_octet}/32
EOF_PEER

    if systemctl is-active --quiet awg-quick@awg0.service 2>/dev/null; then
        awg syncconf awg0 <(awg-quick strip awg0) 2>/dev/null || safe_restart_systemd_service awg-quick@awg0.service
    fi

    mkdir -p /etc/amnezia/amneziawg/clients
    local out_conf="/etc/amnezia/amneziawg/clients/${cname}.conf"
    cat << EOF_CLIENT > "$out_conf"
[Interface]
PrivateKey = ${c_priv}
Address = 10.66.66.${next_octet}/32
DNS = 1.1.1.1, 8.8.8.8
MTU = 1280
HeaderProtectionKey = ${AWG_HEADER_KEY}
RandomTrailers = true
DisableCookies = true
S1 = ${AWG_S_VAL}
S2 = ${AWG_S_VAL}
S3 = ${AWG_S_VAL}
S4 = ${AWG_S_VAL}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}
ContentPaddingAddition = 0-113
Jc = 6
Jmin = 50
Jmax = 650
RekeyAfterTime = 115-135
RekeyTimeout = 4-7
RejectAfterTime = 180-220
KeepaliveTimeout = 10-15
I1 = <b 0xc00000000108><r 16-32><t><c><r 40-100>
I2 = <b 0x000100002112a442><r 12><rc 8-16>

[Peer]
PublicKey = ${AWG_SRV_PUB}
Endpoint = ${AWG_PUB_IP}:${AWG_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 22-30
EOF_CLIENT
    chmod 600 "$out_conf"

    echo -e "
${C_GREEN} ✔ Клиент '${cname}' (10.66.66.${next_octet}) добавлен на лету без разрыва текущих сессий!${C_RESET}"
    echo -e "${C_CYAN} Файл конфига: ${out_conf}${C_RESET}
"
    cat "$out_conf"
}

setup_amneziawg_31_server() {
    echo -e "${C_CYAN} === НАСТРОЙКА РЕЗЕРВНОГО L3-VPN AMNEZIAWG 3.1 (AWG0) ===${C_RESET}"
    ensure_amneziawg_31_installed || return 1

    local awg_port="51820"
    prompt_default "Введите UDP-порт для сервера AmneziaWG 3.1 (например, 51820 или 4443):" "51820" awg_port
    [ "$MODULE_CANCELED" = true ] && return 0
    awg_port=$(printf '%s' "$awg_port" | tr -cd '0-9')
    [ -z "$awg_port" ] && awg_port="51820"

    local wan_dev pub_ip
    wan_dev=$(get_wan_if)
    pub_ip=$(ip -4 -o addr show dev "${wan_dev:-eth0}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)
    [ -z "$pub_ip" ] && pub_ip=$(curl -4 -fsS -m 5 https://api.ipify.org 2>/dev/null || true)

    mkdir -p /etc/amnezia/amneziawg /etc/systemd/system/awg-quick@awg0.service.d
    local srv_priv srv_pub hdr_key s_val h1 h2 h3 h4
    srv_priv=$(awg genkey)
    srv_pub=$(printf '%s' "$srv_priv" | awg pubkey)
    hdr_key=$(openssl rand -base64 32)
    s_val=$(( (RANDOM % 25) + 28 ))
    h1="100000-200000"
    h2="300000-400000"
    h3="500000-600000"
    h4="700000-800000"

    cat << EOF_SRV > /etc/amnezia/amneziawg/awg0.conf
[Interface]
Address = 10.66.66.1/24
ListenPort = ${awg_port}
PrivateKey = ${srv_priv}
HeaderProtectionKey = ${hdr_key}
RandomTrailers = true
DisableCookies = true
S1 = ${s_val}
S2 = ${s_val}
S3 = ${s_val}
S4 = ${s_val}
H1 = ${h1}
H2 = ${h2}
H3 = ${h3}
H4 = ${h4}
ContentPaddingAddition = 0-113
Jc = 6
Jmin = 50
Jmax = 650
RekeyAfterTime = 115-135
RekeyTimeout = 4-7
RejectAfterTime = 180-220
KeepaliveTimeout = 10-15
I1 = <b 0xc00000000108><r 16-32><t><c><r 40-100>
I2 = <b 0x000100002112a442><r 12><rc 8-16>
PostUp = sysctl -w net.ipv4.ip_forward=1 >/dev/null; iptables -t nat -A POSTROUTING -s 10.66.66.0/24 -o ${wan_dev:-eth0} -j MASQUERADE; iptables -t mangle -A FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -t nat -D POSTROUTING -s 10.66.66.0/24 -o ${wan_dev:-eth0} -j MASQUERADE 2>/dev/null || true; iptables -t mangle -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
EOF_SRV
    chmod 600 /etc/amnezia/amneziawg/awg0.conf

    cat << EOF_ENV > /etc/amnezia/amneziawg/awg31.env
AWG_PORT="${awg_port}"
AWG_PUB_IP="${pub_ip}"
AWG_SRV_PUB="${srv_pub}"
AWG_HEADER_KEY="${hdr_key}"
AWG_S_VAL="${s_val}"
AWG_H1="${h1}"
AWG_H2="${h2}"
AWG_H3="${h3}"
AWG_H4="${h4}"
EOF_ENV
    chmod 600 /etc/amnezia/amneziawg/awg31.env

    if [ -x /usr/local/bin/amneziawg-go ]; then
        cat << 'EOF_DROPIN' > /etc/systemd/system/awg-quick@awg0.service.d/override.conf
[Service]
Environment="WG_QUICK_USERSPACE_IMPLEMENTATION=/usr/local/bin/amneziawg-go"
EOF_DROPIN
        systemctl daemon-reload
    fi

    if command -v ufw >/dev/null 2>&1; then
        ufw allow "${awg_port}/udp" comment 'AmneziaWG 3.1' >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
    fi

    systemctl enable awg-quick@awg0.service >/dev/null 2>&1 || true
    safe_restart_systemd_service awg-quick@awg0.service
    echo -e "${C_GREEN} ✔ Сервер AmneziaWG 3.1 запущен на порту ${awg_port}/udp (интерфейс awg0).${C_RESET}"
    add_amneziawg_31_client_interactive
}

manage_amneziawg_31_menu() {
    while true; do
        MODULE_CANCELED=false
        local awg_state="Не настроен"
        if systemctl is-active --quiet awg-quick@awg0.service 2>/dev/null; then
            awg_state="Активен (awg0)"
        fi
        local ch=""
        if ! smart_menu "🛡 AMNEZIAWG 3.1 (РЕЗЕРВНЫЙ L3-VPN ПО UDP)" "Состояние: ${awg_state}
Параметры: HeaderProtectionKey + RandomTrailers + S1-S4>=12 + Range Timers" 18 "$WT_WIDTH" 4 "ch"             "1" " Развернуть / пересоздать сервер AmneziaWG 3.1 (awg0)"             "2" " Добавить нового клиента (.conf без обрыва сессий)"             "3" " Статус пиров и хендшейков (awg show awg0)"             "4" " Остановить и отключить AmneziaWG 3.1 (awg0)"; then
            return 0
        fi
        case "$ch" in
            1) setup_amneziawg_31_server || true; pause_enter ;;
            2) add_amneziawg_31_client_interactive || true; pause_enter ;;
            3) awg show awg0 2>/dev/null || echo "Интерфейс awg0 не активен."; pause_enter ;;
            4)
                if prompt_yn "Остановить и отключить AmneziaWG 3.1 (awg0)?" "false"; then
                    systemctl stop awg-quick@awg0.service 2>/dev/null || true
                    systemctl disable awg-quick@awg0.service 2>/dev/null || true
                    echo -e "${C_GREEN} ✔ AmneziaWG 3.1 остановлен.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}

# ==============================================================================
# МОДУЛЬ YGGDRASIL NETWORK (ygg0, TLS+SNI, X25519 КАСКАД И ШЛЮЗ 200::/7)
# ==============================================================================

ensure_yggdrasil_installed() {
    if command -v yggdrasil &>/dev/null && command -v yggdrasilctl &>/dev/null; then
        return 0
    fi
    echo -e "${C_BLUE} Установка Yggdrasil из официального репозитория Debian...${C_RESET}"
    apt-get update -qq
    apt-get install -y -qq curl gpg python3 iproute2 nftables ca-certificates
    mkdir -p /usr/local/apt-keys /etc/yggdrasil
    if ! curl -fsSL https://neilalexander.s3.dualstack.eu-west-2.amazonaws.com/deb/key.txt \
        | gpg --yes --dearmor -o /usr/local/apt-keys/yggdrasil-keyring.gpg; then
        echo -e "${C_RED} Ошибка загрузки GPG-ключа репозитория Yggdrasil.${C_RESET}"
        return 1
    fi
    cat << 'EOF' > /etc/apt/sources.list.d/yggdrasil.list
deb [signed-by=/usr/local/apt-keys/yggdrasil-keyring.gpg] http://neilalexander.s3.dualstack.eu-west-2.amazonaws.com/deb/ debian yggdrasil
EOF
    apt-get update -qq || true
    apt-get install -y -qq yggdrasil
}

init_yggdrasil_conf_json() {
    local regen="${1:-false}"
    mkdir -p /etc/yggdrasil
    local conf="/etc/yggdrasil/yggdrasil.conf"
    if [ "$regen" = "true" ] || [ ! -s "$conf" ]; then
        if [ -s "$conf" ]; then
            cp "$conf" "${conf}.bak.$(date +%s)"
        fi
        yggdrasil -genconf -json > "$conf"
    else
        local tmp_json
        tmp_json=$(mktemp)
        if yggdrasil -useconffile "$conf" -normaliseconf -json > "$tmp_json" 2>/dev/null; then
            mv "$tmp_json" "$conf"
        else
            rm -f "$tmp_json"
            cp "$conf" "${conf}.bak.$(date +%s)"
            yggdrasil -genconf -json > "$conf"
        fi
    fi
    chmod 640 "$conf"
}

get_yggdrasil_ipv6() {
    local addr=""
    if command -v yggdrasilctl &>/dev/null; then
        addr=$(yggdrasilctl -json getSelf 2>/dev/null \
            | python3 -c "import sys,json; print(json.load(sys.stdin).get('address',''))" 2>/dev/null || true)
        if [ -z "$addr" ]; then
            addr=$(yggdrasilctl getSelf 2>/dev/null | awk '/IPv6 address:/ {print $NF; exit}' || true)
        fi
    fi
    if [ -z "$addr" ] && ip link show ygg0 >/dev/null 2>&1; then
        addr=$(ip -6 -o addr show dev ygg0 scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    fi
    echo "$addr"
}

apply_yggdrasil_net_nft() {
    local enable_nat66="${1:-false}"
    mkdir -p /usr/local/bin /etc/sysctl.d
    cat << 'EOF' > /etc/sysctl.d/99-yggdrasil-forward.conf
net.ipv6.conf.all.forwarding=1
EOF
    sysctl -p /etc/sysctl.d/99-yggdrasil-forward.conf >/dev/null 2>&1 || true

    cat << EOF > /usr/local/bin/bobarev-ygg-net.sh
#!/bin/bash
set -euo pipefail
ENABLE_NAT66="${enable_nat66}"
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
nft delete table ip6 bobarev_ygg_opt 2>/dev/null || true
nft add table ip6 bobarev_ygg_opt
nft add chain ip6 bobarev_ygg_opt forward '{ type filter hook forward priority mangle; policy accept; }'
nft add rule ip6 bobarev_ygg_opt forward oifname "ygg0" tcp flags syn / syn,rst counter tcp option maxseg size set 1220
nft add rule ip6 bobarev_ygg_opt forward iifname "ygg0" tcp flags syn / syn,rst counter tcp option maxseg size set 1220
if [ "\$ENABLE_NAT66" = "true" ]; then
    nft add chain ip6 bobarev_ygg_opt postrouting '{ type nat hook postrouting priority srcnat; policy accept; }'
    nft add rule ip6 bobarev_ygg_opt postrouting oifname "ygg0" ip6 saddr != 200::/7 counter masquerade
fi
EOF
    chmod 755 /usr/local/bin/bobarev-ygg-net.sh

    cat << 'EOF' > /etc/systemd/system/bobarev-ygg-net.service
[Unit]
Description=Bobarev Yggdrasil nftables MSS Clamping & NAT66
After=network-online.target yggdrasil.service
Wants=yggdrasil.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/bobarev-ygg-net.sh
ExecStop=/bin/sh -c 'nft delete table ip6 bobarev_ygg_opt 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable bobarev-ygg-net.service >/dev/null 2>&1 || true
    systemctl restart bobarev-ygg-net.service

    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        if command -v tailscale &>/dev/null; then
            silent_run ufw route allow in on tailscale0 out on ygg0 comment 'Tailscale to ygg0'
            silent_run ufw route allow in on ygg0 out on tailscale0 comment 'ygg0 to Tailscale'
        fi
    fi
}

remove_yggdrasil_net_nft() {
    systemctl disable --now bobarev-ygg-net.service 2>/dev/null || true
    rm -f /etc/systemd/system/bobarev-ygg-net.service /usr/local/bin/bobarev-ygg-net.sh
    nft delete table ip6 bobarev_ygg_opt 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
}

tailscale_advertise_yggdrasil_route() {
    if ! command -v tailscale &>/dev/null || ! tailscale status >/dev/null 2>&1; then
        echo -e "${C_YELLOW} Tailscale не активен — анонс подсети 200::/7 пропущен.${C_RESET}"
        return 1
    fi
    local cur_routes new_routes
    cur_routes=$(tailscale get advertise-routes 2>/dev/null | tr -d ' \n' || true)
    new_routes=$(python3 - "$cur_routes" << 'PY_TS_ROUTES'
import sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
items = [x.strip() for x in raw.split(",") if x.strip() and x.strip() != "none"]
if "200::/7" not in items:
    items.append("200::/7")
print(",".join(items))
PY_TS_ROUTES
)
    if tailscale set --advertise-routes="$new_routes" >/dev/null 2>&1; then
        echo -e "${C_GREEN} ✔ Tailscale анонсирует маршруты: ${C_BOLD}${new_routes}${C_RESET}"
        echo -e "${C_YELLOW}   Важно: подтвердите маршрут 200::/7 в Tailscale Admin Console -> Machines -> Edit route settings.${C_RESET}"
        if type ensure_tailscale_cgnat_rule &>/dev/null; then
            ensure_tailscale_cgnat_rule || true
        fi
        return 0
    else
        echo -e "${C_RED} Не удалось обновить advertise-routes в Tailscale.${C_RESET}"
        return 1
    fi
}

ensure_xray_200_direct_if_ygg() {
    local force_dns="${1:-auto}"
    [ -s /etc/xray/config.json ] || return 0
    if ! ip link show ygg0 >/dev/null 2>&1 && ! systemctl is-active --quiet yggdrasil.service 2>/dev/null; then
        return 0
    fi
    local cascade_role=""
    if [ -f /etc/default/bobarev-cascade ]; then
        cascade_role=$(awk -F= '$1=="CASCADE_ROLE"{gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
    fi
    if [ "$cascade_role" = "foreign_ygg_exit" ] || [ "$cascade_role" = "ru_ygg_entry" ]; then
        return 0
    fi
    local enable_ygg_dns="false"
    if [ "$force_dns" = "true" ]; then
        enable_ygg_dns="true"
    elif [ "$force_dns" = "auto" ]; then
        if ! command -v tailscale >/dev/null 2>&1 || ! tailscale status >/dev/null 2>&1; then
            enable_ygg_dns="true"
        elif [ -f /etc/default/bobarev-cascade ] && grep -q '^YGG_XRAY_DNS="true"' /etc/default/bobarev-cascade 2>/dev/null; then
            enable_ygg_dns="true"
        fi
    fi
    local up_dns="${XRAY_UPSTREAM_DNS:-}"
    if [ -z "$up_dns" ] && [ -r /etc/xray/bobarev-vless-global.env ]; then
        up_dns=$(awk -F= '$1=="XRAY_UPSTREAM_DNS"{gsub(/["\047[:space:]]/,"",$2);print $2;exit}' /etc/xray/bobarev-vless-global.env 2>/dev/null || true)
    fi
    python3 - "$enable_ygg_dns" "$up_dns" << 'PY_XRAY_200'
import json, os, sys
enable_dns = (sys.argv[1] == "true")
up_dns = sys.argv[2] if len(sys.argv) > 2 else ""
p = "/etc/xray/config.json"
if not os.path.exists(p):
    raise SystemExit(0)
with open(p, "r", encoding="utf-8") as f:
    cfg = json.load(f)

outbounds = cfg.setdefault("outbounds", [])
if not any(o.get("tag") == "ygg-direct" for o in outbounds):
    outbounds.append({
        "tag": "ygg-direct",
        "protocol": "freedom",
        "streamSettings": {
            "sockopt": {"domainStrategy": "UseIPv6", "tcpNoDelay": True}
        }
    })

if enable_dns:
    dns_cfg = cfg.setdefault("dns", {})
    servers = dns_cfg.setdefault("servers", [])
    alfis_ip = "200:4621:9455:1994:2299:4809:4596:7257"
    has_alfis = any(
        (isinstance(sv, dict) and sv.get("address") == alfis_ip) or sv == alfis_ip
        for sv in servers
    )
    if not has_alfis:
        servers.insert(0, {
            "address": alfis_ip,
            "port": 53,
            "domains": ["domain:ygg"],
            "skipFallback": True
        })
    fallback_dns = up_dns if up_dns else "1.1.1.1"
    if not any(sv == fallback_dns or (isinstance(sv, dict) and sv.get("address") == fallback_dns) for sv in servers):
        servers.append(fallback_dns)

routing = cfg.setdefault("routing", {"domainStrategy": "AsIs", "rules": []})
rules = routing.setdefault("rules", [])
rules = [r for r in rules if not (r.get("outboundTag") == "direct" and r.get("ip") == ["200::/7"])]

insert_idx = 0
for idx, r in enumerate(rules):
    if r.get("port") == 53 or r.get("outboundTag") == "keenetic-dns-out":
        insert_idx = idx + 1

if not any(r.get("outboundTag") == "ygg-direct" and "200::/7" in r.get("ip", []) for r in rules):
    rules.insert(insert_idx, {
        "type": "field",
        "ip": ["200::/7"],
        "outboundTag": "ygg-direct"
    })
    insert_idx += 1

if enable_dns and not any(r.get("outboundTag") == "ygg-direct" and "domain:ygg" in r.get("domain", []) for r in rules):
    rules.insert(insert_idx, {
        "type": "field",
        "domain": ["domain:ygg"],
        "outboundTag": "ygg-direct"
    })

routing["rules"] = rules
with open(p, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
PY_XRAY_200
}

fetch_live_yggdrasil_tls_peers() {
    python3 - << 'PY_FETCH_PEERS'
import re, socket, ssl, time, urllib.request, urllib.parse
ssl_ctx = ssl.create_default_context()
ssl_ctx.check_hostname = False
ssl_ctx.verify_mode = ssl.CERT_NONE

fallback = [
    "tls://dc.txlyre.website:1337",
    "tls://5.252.118.13:443",
    "tls://de.wwire.su:2231",
    "tls://vix.duckdns.org:36014",
    "tls://mskaeza.i113d.ru:12632",
    "tls://kem.txlyre.website:14437",
]

candidates = []
try:
    req = urllib.request.Request(
        "https://publicpeers.neilalexander.dev/",
        headers={"User-Agent": "BobarevShell/3.20.77"}
    )
    html = urllib.request.urlopen(req, timeout=6).read().decode("utf-8", "ignore")
    # Parse table rows: strip tags per row and match tls://... + online + 99%/100%
    rows = re.findall(r"<tr[^>]*>(.*?)</tr>", html, re.S | re.I)
    for row in rows:
        txt = re.sub(r"<[^>]+>", " ", row)
        txt = re.sub(r"\s+", " ", txt).strip()
        m_uri = re.search(r"(tls://[^\s<]+)", txt)
        if not m_uri:
            continue
        uri = m_uri.group(1)
        if "online" not in txt.lower():
            continue
        if not ("100%" in txt or "99%" in txt):
            continue
        if uri not in candidates:
            candidates.append(uri)
except Exception:
    pass

# Prioritize verified nearby peers first, then online candidates from the live page
pool = []
for u in fallback + candidates:
    if u not in pool:
        pool.append(u)

alive = []
for uri in pool[:24]:
    try:
        parsed = urllib.parse.urlparse(uri)
        host = parsed.hostname
        port = parsed.port
        if not host or not port:
            continue
        t0 = time.monotonic()
        with socket.create_connection((host, int(port)), timeout=1.8) as raw_sock:
            with ssl_ctx.wrap_socket(raw_sock, server_hostname=host):
                rtt = time.monotonic() - t0
        alive.append((rtt, uri))
    except Exception:
        continue

alive.sort(key=lambda x: x[0])
selected = [u for _, u in alive[:3]]
if not selected:
    selected = fallback[:3]
print(",".join(selected))
PY_FETCH_PEERS
}

render_xray_ygg_exit_config() {
    local ygg_ipv6="$1"
    local ygg_xray_port="$2"
    local x_uuid="$3"
    local dec_key="$4"
    local out_mode="${5:-direct}"
    local x_path="${6:-/bbrv-stream}"
    local block_ru="${7:-${EXIT_BLOCK_RU:-false}}"
    [[ "$x_path" != /* ]] && x_path="/${x_path}"
    local ru_block_rule=""
    if [ "$block_ru" = "true" ]; then
        ru_block_rule=',
      {
        "type": "field",
        "ip": ["geoip:ru"],
        "outboundTag": "block"
      }'
    fi

    mkdir -p /etc/xray
    [ -s /etc/xray/config.json ] && cp /etc/xray/config.json "/etc/xray/config.json.bak.$(date +%s)"

    local outbounds_json=""
    local default_rule_block=""
    if [ "$out_mode" = "masque" ] || [ "$out_mode" = "warp" ]; then
        if is_usque_tun_active; then
            outbounds_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "mark": 520,
          "domainStrategy": "UseIPv4",
          "tcpNoDelay": true
        }
      }
    },
    { "tag": "block", "protocol": "blackhole" }'
            default_rule_block=',
      {
        "type": "field",
        "inboundTag": ["yggdrasil-in"],
        "network": "tcp,udp",
        "outboundTag": "masque-out"
      }'
        else
            outbounds_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "dialerProxy": "usque-raw",
          "domainStrategy": "UseIPv4",
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "usque-raw",
      "protocol": "socks",
      "settings": {
        "servers": [{ "address": "127.0.0.1", "port": 1080 }]
      }
    },
    {
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": { "domainStrategy": "AsIs", "tcpNoDelay": true }
      }
    },
    { "tag": "block", "protocol": "blackhole" }'
            default_rule_block=',
      {
        "type": "field",
        "inboundTag": ["yggdrasil-in"],
        "network": "udp",
        "outboundTag": "direct"
      },
      {
        "type": "field",
        "inboundTag": ["yggdrasil-in"],
        "network": "tcp",
        "outboundTag": "masque-out"
      }'
        fi
    else
        outbounds_json='{
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": { "domainStrategy": "UseIPv4v6", "tcpNoDelay": true }
      }
    },
    { "tag": "block", "protocol": "blackhole" }'
    fi

    cat << EOF > /etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "yggdrasil-in",
      "listen": "${ygg_ipv6}",
      "port": ${ygg_xray_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${x_uuid}" }],
        "decryption": "${dec_key}"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "path": "${x_path}",
          "mode": "stream-one"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    ${outbounds_json}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "protocol": ["bittorrent"],
        "outboundTag": "block"
      }${ru_block_rule}${default_rule_block}
    ]
  }
}
EOF
    chmod 600 /etc/xray/config.json
}

render_xray_ygg_entry_config() {
    local c_port="$1"
    local c_uuid="$2"
    local c_priv="$3"
    local c_short_id="$4"
    local c_sni="${5:-www.microsoft.com}"
    local c_path="${6:-/xhttp-stream}"
    local c_dest="${7:-${c_sni}:443}"
    local exit_ygg_ipv6="$8"
    local ygg_xray_port="$9"
    local enc_key="${10}"
    local ygg_direct_200="${11:-true}"
    local ygg_path="${12:-/bbrv-stream}"
    local s2_ygg_uuid="${13:-$c_uuid}"
    [[ "$c_path" != /* ]] && c_path="/${c_path}"
    [[ "$ygg_path" != /* ]] && ygg_path="/${ygg_path}"

    local sec_type="reality"
    local srv_names_json="\"${c_sni}\", \"www.microsoft.com\""
    if [[ "$c_dest" == 127.0.0.1:* ]] || [[ "$c_sni" == "www.microsoft.com" ]]; then
        srv_names_json="\"${c_sni}\""
    fi
    local sec_settings_json="\"realitySettings\": {
          \"show\": false,
          \"dest\": \"${c_dest}\",
          \"xver\": 0,
          \"serverNames\": [${srv_names_json}],
          \"privateKey\": \"${c_priv}\",
          \"shortIds\": [\"${c_short_id}\", \"\"]
        }"
    if [ "$c_dest" = "TLS_DIRECT" ] || [ "${XRAY_SEC_MODE:-reality}" = "tls" ]; then
        sec_type="tls"
        sec_settings_json="\"tlsSettings\": {
          \"serverName\": \"${c_sni}\",
          \"alpn\": [\"h2\", \"http/1.1\"],
          \"certificates\": [
            {
              \"certificateFile\": \"/etc/letsencrypt/live/${c_sni}/fullchain.pem\",
              \"keyFile\": \"/etc/letsencrypt/live/${c_sni}/privkey.pem\"
            }
          ]
        }"
    fi

    local ygg_200_rule=""
    if [ "$ygg_direct_200" = "true" ]; then
        ygg_200_rule='{
        "type": "field",
        "ip": ["200::/7"],
        "outboundTag": "direct"
      },
      '
    fi

    mkdir -p /etc/xray
    [ -s /etc/xray/config.json ] && cp /etc/xray/config.json "/etc/xray/config.json.bak.$(date +%s)"

    cat << EOF > /etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-xhttp-in",
      "port": ${c_port},
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "${c_uuid}" }],
        "decryption": "${XRAY_VLESS_DEC:-none}"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "${sec_type}",
        "xhttpSettings": {
          "path": "${c_path}",
          "mode": "auto",
$(render_xhttp_extra_json "          ")
        },
        ${sec_settings_json}
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "to-exit-yggdrasil",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${exit_ygg_ipv6}",
            "port": ${ygg_xray_port},
            "users": [
              {
                "id": "${s2_ygg_uuid}",
                "encryption": "${enc_key}"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "path": "${ygg_path}",
          "mode": "stream-one"
        }
      }
    },
    {
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": { "domainStrategy": "UseIPv4v6", "tcpNoDelay": true }
      }
    },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      ${ygg_200_rule}{
        "type": "field",
        "inboundTag": ["vless-xhttp-in"],
        "outboundTag": "to-exit-yggdrasil"
      }
    ]
  }
}
EOF
    chmod 600 /etc/xray/config.json
}

manage_cascade_yggdrasil_menu() {
    while true; do
        MODULE_CANCELED=false
        local cur_role="Не настроен"
        if [ -f /etc/default/bobarev-cascade ]; then
            local r_tmp
            r_tmp=$(awk -F= '$1=="CASCADE_ROLE"{gsub(/["\\047[:space:]]/,"",$2);print $2;exit}' /etc/default/bobarev-cascade 2>/dev/null || true)
            [ -n "$r_tmp" ] && cur_role=$(get_cascade_role_human "$r_tmp")
        fi
        local ygg_st="Не активен"
        if systemctl is-active --quiet yggdrasil.service 2>/dev/null; then
            local my_ygg
            my_ygg=$(get_yggdrasil_ipv6)
            ygg_st="Активен (${my_ygg:-ygg0})"
        fi

        local y_choice=""
        if ! smart_menu "🌐 YGGDRASIL (TLS + SNI) И XRAY КАСКАД / ШЛЮЗ" "\nРежим: ${cur_role}\nYggdrasil (ygg0): ${ygg_st}\nВыберите действие:" 24 "$WT_WIDTH" 10 y_choice \
            "1" " Сервер 2 (Зарубеж): Yggdrasil TLS + Xray X25519 -> Выход" \
            "2" " Сервер 1 (РФ / Дом): VLESS (REALITY / Direct TLS) -> Exit" \
            "3" " Одиночный шлюз: ygg0 + Tailscale 200::/7 + NAT66 + Xray" \
            "4" " Показать токен Exit-узла / ссылки VLESS (Shadowrocket)" \
            "5" " Управление входом VLESS-XHTTP (порт, SNI, REALITY / Direct TLS)" \
            "6" " Переключить выход Сервера 2: Чистый IP <-> Cloudflare MASQUE" \
            "7" " Статус, пиры (getPeers) и диагностика Yggdrasil" \
            "8" " Добавить живые публичные TLS-пиры в текущий yggdrasil.conf" \
            "9" " Остановить и отключить службы Yggdrasil" \
            "0" " ⬅ Назад"; then
            return 0
        fi
        [ -z "$y_choice" ] || [ "$y_choice" = "0" ] && return 0
        clear

        case "$y_choice" in
            1)
                echo -e "${C_CYAN} === СЦЕНАРИЙ 2: ЗАРУБЕЖНЫЙ ВЫХОДНОЙ УЗЕЛ (YGGDRASIL TLS + XRAY X25519) ===${C_RESET}\n"
                ensure_yggdrasil_installed || { pause_enter; continue; }
                ensure_xray_installed || { pause_enter; continue; }

                local y_port="9443" y_xport="10444" regen_y="false"
                prompt_default "1/3. Внешний порт пиринга Yggdrasil TLS:" "9443" y_port
                [ "$MODULE_CANCELED" = true ] && continue
                prompt_default "2/3. Внутренний порт Xray внутри Yggdrasil (ygg0):" "10444" y_xport
                [ "$MODULE_CANCELED" = true ] && continue

                if [ -s /etc/yggdrasil/yggdrasil.conf ]; then
                    if prompt_yn "Найден существующий конфиг Yggdrasil. Пересоздать ключи (сменится IPv6 200::/7)?" "false"; then
                        regen_y="true"
                    fi
                fi
                init_yggdrasil_conf_json "$regen_y"
                python3 - "/etc/yggdrasil/yggdrasil.conf" "$y_port" << 'PY_YGG_EXIT_CONF'
import json, sys
p, port = sys.argv[1], sys.argv[2]
with open(p, "r", encoding="utf-8") as f:
    d = json.load(f)
d["Peers"] = []
d["Listen"] = [f"tls://0.0.0.0:{port}", f"tls://[::]:{port}"]
d["IfName"] = "ygg0"
d["IfMTU"] = 1280
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
PY_YGG_EXIT_CONF
                systemctl enable --now yggdrasil.service
                systemctl restart yggdrasil.service
                sleep 2

                local exit_ygg_ip
                exit_ygg_ip=$(get_yggdrasil_ipv6)
                if [ -z "$exit_ygg_ip" ]; then
                    echo -e "${C_RED} Ошибка: не удалось определить IPv6-адрес Yggdrasil (ygg0).${C_RESET}"
                    pause_enter
                    continue
                fi

                local out_mode="direct"
                if prompt_yn "3/3. Направить трафик Сервера 2 через Cloudflare MASQUE (usque)?" "false"; then
                    if is_usque_tun_active; then
                        echo -e "${C_GREEN} ✔ Обнаружен активный L3-шлюз usque0 — TCP и UDP пойдут через usque0 (mark 520).${C_RESET}"
                        out_mode="masque"
                    elif install_and_setup_usque "l4-socks"; then
                        out_mode="masque"
                    else
                        echo -e "${C_YELLOW} Usque не настроен — используется прямой выход (Direct).${C_RESET}"
                    fi
                fi

                local y_uuid enc_algo dec_key enc_key
                y_uuid=$(generate_vless_base62_id)
                local enc_pair
                enc_pair=$(generate_vless_pqc_keys)
                IFS='|' read -r enc_algo dec_key enc_key <<< "$enc_pair"
                if [ -z "$dec_key" ] || [ -z "$enc_key" ]; then
                    echo -e "${C_RED} Ошибка генерации ключей VLESS Encryption (ML-KEM-768 / X25519) через xray vlessenc.${C_RESET}"
                    pause_enter
                    continue
                fi
                echo -e "${C_GREEN} ✔ Сгенерирован VLESS Encryption (${enc_algo}).${C_RESET}"

                local block_ru="false"
                if [ -s /usr/local/share/xray/geoip.dat ] || [ -s /usr/share/xray/geoip.dat ]; then
                    if prompt_yn "Запретить возврат трафика в РФ (geoip:ru -> block) на этом зарубежном Exit-узле?" "true"; then
                        block_ru="true"
                    fi
                fi
                render_xray_ygg_exit_config "$exit_ygg_ip" "$y_xport" "$y_uuid" "$dec_key" "$out_mode" "/bbrv-stream" "$block_ru"
                if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
                    echo -e "${C_RED} Ошибка проверки /etc/xray/config.json.${C_RESET}"
                    pause_enter
                    continue
                fi
                write_xray_service
                safe_restart_systemd_service bobarev-xray.service

                if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
                    silent_run ufw allow "${y_port}/tcp" comment 'Yggdrasil TLS Peer'
                    silent_run ufw allow in on ygg0 to any port "${y_xport}" proto tcp comment 'Xray over ygg0'
                fi

                local ext_ip4 ext_ip6 peer_host token_raw token_b64
                ext_ip4=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
                ext_ip6=$(curl -6 -s --max-time 4 https://api64.ipify.org 2>/dev/null || echo "")
                peer_host="${ext_ip4:-$ext_ip6}"
                token_raw="YGG|${peer_host}|${y_port}|${exit_ygg_ip}|${y_xport}|${y_uuid}|${enc_key}|${ext_ip6}"
                token_b64=$(printf '%s' "$token_raw" | base64 | tr -d '\n')

                cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="foreign_ygg_exit"
YGG_PORT="${y_port}"
S2_YGG_IPV6="${exit_ygg_ip}"
S2_YGG_XRAY_PORT="${y_xport}"
S2_YGG_UUID="${y_uuid}"
S2_YGG_ENC_KEY="${enc_key}"
FOREIGN_EXIT_MODE="${out_mode}"
EXIT_BLOCK_RU="${block_ru}"
VLESS_OUT_MODE="${out_mode}"
YGG_TOKEN="${token_b64}"
EOF
                chmod 600 /etc/default/bobarev-cascade

                echo -e "\n${C_GREEN} ✔ Зарубежный Exit-узел Yggdrasil + Xray X25519 готов!${C_RESET}"
                echo -e "   Внешний IPv4 / IPv6  : ${C_BOLD}${ext_ip4:-нет}${C_RESET} / ${ext_ip6:-нет}"
                echo -e "   Yggdrasil IPv6 (ygg0): ${C_BOLD}${exit_ygg_ip}${C_RESET}"
                echo -e "   Порт Yggdrasil TLS   : ${C_BOLD}${y_port}/tcp${C_RESET}"
                echo -e "   Внутренний Xray      : ${C_BOLD}[${exit_ygg_ip}]:${y_xport}${C_RESET} (Выход: ${out_mode})"
                echo -e "\n${C_YELLOW} Скопируйте токен для Сервера 1 (Пункт 2):${C_RESET}"
                echo -e "${C_WHITE}${token_b64}${C_RESET}\n"
                pause_enter
                ;;
            2)
                echo -e "${C_CYAN} === СЦЕНАРИЙ 2: ВХОДНОЙ УЗЕЛ (РФ VPS / ДОМАШНИЙ SBC -> YGGDRASIL TLS) ===${C_RESET}\n"
                ensure_yggdrasil_installed || { pause_enter; continue; }
                ensure_xray_installed || { pause_enter; continue; }

                local token_in="" s2_peer_ip="" y_port="9443" exit_ygg_ip="" y_xport="10444" s2_uuid="" enc_key=""
                prompt_default "Вставьте токен Exit-узла (или оставьте пустым для ручного ввода):" "" token_in
                [ "$MODULE_CANCELED" = true ] && continue
                if [ -n "$token_in" ]; then
                    local decoded
                    decoded=$(printf '%s' "$token_in" | tr -d ' \n' | base64 -d 2>/dev/null || true)
                    if [[ "$decoded" == YGG\|* ]]; then
                        IFS='|' read -r _ s2_peer_ip y_port exit_ygg_ip y_xport s2_uuid enc_key _ <<< "$decoded"
                        echo -e "${C_GREEN} ✔ Токен распознан: Exit=${s2_peer_ip}:${y_port}, ygg0=${exit_ygg_ip}${C_RESET}"
                    else
                        echo -e "${C_YELLOW} Токен не распознан — переходим к ручному вводу.${C_RESET}"
                    fi
                fi
                if [ -z "$s2_peer_ip" ]; then
                    prompt_default "Внешний IP выходного сервера (IPv4 или IPv6):" "" s2_peer_ip
                    [ "$MODULE_CANCELED" = true ] || [ -z "$s2_peer_ip" ] && continue
                    prompt_default "Порт Yggdrasil TLS на выходном сервере:" "9443" y_port
                    prompt_default "Yggdrasil IPv6 выходного узла (2xx::/7):" "" exit_ygg_ip
                    prompt_default "Внутренний порт Xray на выходном сервере:" "10444" y_xport
                    prompt_default "Внутренний UUID с выходного сервера:" "" s2_uuid
                    prompt_default "VLESS Encryption ключ (X25519) с выходного сервера:" "" enc_key
                fi
                s2_peer_ip=$(echo "$s2_peer_ip" | tr -d ' []')
                exit_ygg_ip=$(echo "$exit_ygg_ip" | tr -d ' []')
                local peer_uri_host="$s2_peer_ip"
                [[ "$peer_uri_host" == *:* ]] && peer_uri_host="[${peer_uri_host}]"

                if ! timeout 3 bash -c "</dev/tcp/${s2_peer_ip}/${y_port}" 2>/dev/null; then
                    echo -e "${C_YELLOW} Предупреждение: ${s2_peer_ip}:${y_port} не ответил за 3с. Проверьте фаервол Exit-узла.${C_RESET}"
                fi

                if load_global_vless_credentials 2>/dev/null; then
                    if ! prompt_yn "Найден вход VLESS-XHTTP (${XRAY_PORT}/tcp, SNI: ${XRAY_SNI}, Path: ${XRAY_XHTTP_PATH}).\n\nОставить текущие параметры VLESS без изменений?" "true"; then
                        rotate_vless_credentials_interactive "params_only" || continue
                    fi
                else
                    ensure_or_init_global_vless_inbound_interactive "Входной клиентский VLESS-XHTTP (REALITY или Direct TLS)" || continue
                fi
                load_global_vless_credentials || continue

                local ygg_sni=""
                if [ "${XRAY_SEC_MODE:-reality}" = "tls" ] || [ "${XRAY_REALITY_DEST:-}" = "TLS_DIRECT" ]; then
                    echo -e "${C_BLUE} Режим входа VLESS: Direct TLS (Let's Encrypt) на домене ${C_BOLD}${XRAY_SNI:-}${C_RESET}"
                else
                    echo -e "${C_BLUE} Режим входа VLESS: REALITY (SNI: ${C_BOLD}${XRAY_SNI:-}${C_RESET})"
                fi
                prompt_default "SNI для Yggdrasil TLS к Exit-узлу (Enter = без SNI, рекомендуется):" "" ygg_sni
                [ "$MODULE_CANCELED" = true ] && continue
                local peer_uri_final="tls://${peer_uri_host}:${y_port}"
                [ -n "$ygg_sni" ] && peer_uri_final="${peer_uri_final}?sni=${ygg_sni}"

                init_yggdrasil_conf_json "false"
                python3 - "/etc/yggdrasil/yggdrasil.conf" "$peer_uri_final" << 'PY_YGG_ENTRY_CONF'
import json, sys
p, peer_url = sys.argv[1], sys.argv[2]
with open(p, "r", encoding="utf-8") as f:
    d = json.load(f)
d["Peers"] = [peer_url]
d["Listen"] = []
d["IfName"] = "ygg0"
d["IfMTU"] = 1280
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
PY_YGG_ENTRY_CONF
                systemctl enable --now yggdrasil.service
                systemctl restart yggdrasil.service

                local adv_ts="false" nat66_ygg="false" ygg_dir_200="true"
                if command -v tailscale &>/dev/null && tailscale status >/dev/null 2>&1; then
                    if prompt_yn "Анонсировать подсеть Yggdrasil 200::/7 в Tailscale (для доступа с устройств без клиента)?" "true"; then
                        adv_ts="true"
                        nat66_ygg="true"
                    fi
                fi
                apply_yggdrasil_net_nft "$nat66_ygg"
                [ "$adv_ts" = "true" ] && tailscale_advertise_yggdrasil_route || true

                render_xray_ygg_entry_config "$XRAY_PORT" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "$XRAY_SNI" "$XRAY_XHTTP_PATH" "$XRAY_REALITY_DEST" "$exit_ygg_ip" "$y_xport" "$enc_key" "$ygg_dir_200" "/bbrv-stream" "$s2_uuid"
                if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
                    echo -e "${C_RED} Ошибка проверки /etc/xray/config.json.${C_RESET}"
                    pause_enter
                    continue
                fi
                write_xray_service
                safe_restart_systemd_service bobarev-xray.service

                if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
                    silent_run ufw allow "${XRAY_PORT}/tcp" comment 'VLESS XHTTP Yggdrasil Entry'
                fi

                cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_ygg_entry"
XRAY_PORT="${XRAY_PORT}"
XRAY_SNI="${XRAY_SNI}"
YGG_PEER_HOST="${s2_peer_ip}"
YGG_PORT="${y_port}"
S2_YGG_IPV6="${exit_ygg_ip}"
S2_YGG_XRAY_PORT="${y_xport}"
S2_YGG_UUID="${s2_uuid}"
S2_YGG_ENC_KEY="${enc_key}"
YGG_DIRECT_200="${ygg_dir_200}"
VLESS_OUT_MODE="yggdrasil"
EOF
                chmod 600 /etc/default/bobarev-cascade

                echo -e "\n${C_GREEN} ✔ Входной узел каскада Yggdrasil + Xray готов!${C_RESET}"
                echo -e "${C_BLUE} Если это домашний одноплатник за роутером (статический IP): пробросьте TCP-порт ${C_BOLD}${XRAY_PORT}${C_RESET}${C_BLUE} на локальный IP этого устройства.${C_RESET}"
                for _ in 1 2 3 4 5 6; do
                    yggdrasilctl getPeers 2>/dev/null | grep -q "Up" && break
                    sleep 1
                done
                yggdrasilctl getPeers 2>/dev/null || true
                print_vless_shadowrocket_links
                pause_enter
                ;;
            3)
                echo -e "${C_CYAN} === СЦЕНАРИЙ 1: ОДИНОЧНЫЙ ШЛЮЗ YGGDRASIL (ygg0 + TAILSCALE 200::/7 + NAT66) ===${C_RESET}\n"
                ensure_yggdrasil_installed || { pause_enter; continue; }
                init_yggdrasil_conf_json "false"

                echo -e "${C_BLUE} Поиск живых TLS-пиров на publicpeers.neilalexander.dev и проверка TCP-доступа...${C_RESET}"
                local pub_peers_default=""
                pub_peers_default=$(fetch_live_yggdrasil_tls_peers)
                local pub_peers_in=""
                echo -e "${C_BLUE} Подобранные живые пиры (можно оставить или указать свои через запятую):${C_RESET}"
                prompt_default "Список Peers:" "$pub_peers_default" pub_peers_in
                [ "$MODULE_CANCELED" = true ] && continue

                python3 - "/etc/yggdrasil/yggdrasil.conf" "$pub_peers_in" << 'PY_YGG_GW_CONF'
import json, sys
p, raw = sys.argv[1], sys.argv[2]
peers = [x.strip() for x in raw.split(",") if x.strip()]
with open(p, "r", encoding="utf-8") as f:
    d = json.load(f)
d["Peers"] = peers
d["IfName"] = "ygg0"
d["IfMTU"] = 1280
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
PY_YGG_GW_CONF
                systemctl enable --now yggdrasil.service
                systemctl restart yggdrasil.service
                sleep 2

                apply_yggdrasil_net_nft "true"
                local use_xray_ygg_dns="false"
                if command -v tailscale &>/dev/null && tailscale status >/dev/null 2>&1; then
                    tailscale_advertise_yggdrasil_route || true
                    if prompt_yn "Добавить также встроенный Alfis DNS для .ygg прямо в Xray (для клиентов вне Tailscale)?" "false"; then
                        use_xray_ygg_dns="true"
                    fi
                else
                    echo -e "${C_BLUE} Tailscale не обнаружен (чистый VPS) — включаем встроенный Alfis DNS (.ygg) в Xray.${C_RESET}"
                    use_xray_ygg_dns="true"
                fi

                if [ -s /etc/xray/config.json ]; then
                    ensure_xray_200_direct_if_ygg "$use_xray_ygg_dns" || true
                    if $XRAY_BIN run -test -c /etc/xray/config.json >/dev/null 2>&1; then
                        safe_restart_systemd_service bobarev-xray.service
                        echo -e "${C_GREEN} ✔ В активный Xray (/etc/xray/config.json) добавлены ygg-direct (200::/7) и DNS .ygg.${C_RESET}"
                    fi
                elif prompt_yn "Настроить на этом сервере также локальный/внешний VLESS-XHTTP (REALITY или Direct TLS)?" "false"; then
                    setup_standalone_vless_unified || true
                    ensure_xray_200_direct_if_ygg "$use_xray_ygg_dns" || true
                    if [ -s /etc/xray/config.json ] && $XRAY_BIN run -test -c /etc/xray/config.json >/dev/null 2>&1; then
                        safe_restart_systemd_service bobarev-xray.service
                    fi
                fi

                if [ ! -f /etc/default/bobarev-cascade ]; then
                    cat << EOF > /etc/default/bobarev-cascade
CASCADE_ROLE="ygg_gateway"
YGG_XRAY_DNS="${use_xray_ygg_dns}"
EOF
                    chmod 600 /etc/default/bobarev-cascade
                else
                    sed -i '/^YGG_XRAY_DNS=/d' /etc/default/bobarev-cascade
                    echo "YGG_XRAY_DNS=\"${use_xray_ygg_dns}\"" >> /etc/default/bobarev-cascade
                fi

                local my_ygg
                my_ygg=$(get_yggdrasil_ipv6)
                echo -e "\n${C_GREEN} ✔ Одиночный шлюз Yggdrasil готов!${C_RESET}"
                echo -e "   Ваш адрес ygg0 (200::/7): ${C_BOLD}${my_ygg:-не определён}${C_RESET}"
                echo -e "   NAT66 + TCPMSS 1220     : ${C_GREEN}активны (bobarev-ygg-net.service)${C_RESET}"
                yggdrasilctl getPeers 2>/dev/null || true
                pause_enter
                ;;
            4)
                if [ -f /etc/default/bobarev-cascade ]; then
                    # shellcheck disable=SC1091
                    source /etc/default/bobarev-cascade
                    if [ "${CASCADE_ROLE:-}" = "foreign_ygg_exit" ] && [ -n "${YGG_TOKEN:-}" ]; then
                        echo -e "${C_CYAN} Токен Exit-узла Yggdrasil:${C_RESET}\n${C_WHITE}${YGG_TOKEN}${C_RESET}\n"
                    fi
                fi
                if load_global_vless_credentials 2>/dev/null; then
                    print_vless_shadowrocket_links
                else
                    echo -e "${C_YELLOW} Глобальный профиль VLESS-XHTTP еще не создан.${C_RESET}"
                fi
                pause_enter
                ;;
            5)
                echo -e "${C_CYAN} === УПРАВЛЕНИЕ ВХОДОМ VLESS-XHTTP (YGGDRASIL НЕ ЗАТРАГИВАЕТСЯ) ===${C_RESET}\n"
                rotate_vless_credentials_interactive "full" || true
                pause_enter
                ;;
            6)
                if [ ! -f /etc/default/bobarev-cascade ]; then
                    echo -e "${C_YELLOW} Файл /etc/default/bobarev-cascade не найден.${C_RESET}"
                    pause_enter
                    continue
                fi
                # shellcheck disable=SC1091
                source /etc/default/bobarev-cascade
                if [ "${CASCADE_ROLE:-}" != "foreign_ygg_exit" ]; then
                    echo -e "${C_YELLOW} Переключение выхода доступно только на Сервере 2 (foreign_ygg_exit).${C_RESET}"
                    pause_enter
                    continue
                fi
                local new_out="masque"
                [ "${FOREIGN_EXIT_MODE:-direct}" = "masque" ] && new_out="direct"
                if [ "$new_out" = "masque" ]; then
                    if is_usque_tun_active; then echo -e "${C_GREEN} ✔ Используется активный L3-шлюз usque0 (mark 520).${C_RESET}"; else install_and_setup_usque "l4-socks" || { pause_enter; continue; }; fi
                fi
                local dec_key
                dec_key=$(python3 -c "import json; print(json.load(open('/etc/xray/config.json'))['inbounds'][0]['settings']['decryption'])" 2>/dev/null || true)
                if [ -z "$dec_key" ]; then
                    echo -e "${C_RED} Не удалось прочитать ключ decryption из /etc/xray/config.json.${C_RESET}"
                    pause_enter
                    continue
                fi
                render_xray_ygg_exit_config "$S2_YGG_IPV6" "${S2_YGG_XRAY_PORT:-10444}" "$S2_YGG_UUID" "$dec_key" "$new_out" "/bbrv-stream" "${EXIT_BLOCK_RU:-false}"
                $XRAY_BIN run -test -c /etc/xray/config.json && safe_restart_systemd_service bobarev-xray.service
                sed -i "s/^FOREIGN_EXIT_MODE=.*/FOREIGN_EXIT_MODE=\"${new_out}\"/" /etc/default/bobarev-cascade
                sed -i "s/^VLESS_OUT_MODE=.*/VLESS_OUT_MODE=\"${new_out}\"/" /etc/default/bobarev-cascade
                echo -e "${C_GREEN} ✔ Выход Сервера 2 переключен на: ${C_BOLD}${new_out}${C_RESET}"
                pause_enter
                ;;
            7)
                echo -e "${C_CYAN} === ДИАГНОСТИКА YGGDRASIL И XRAY ===${C_RESET}\n"
                ip -br -6 addr show dev ygg0 2>/dev/null || echo "Интерфейс ygg0 не поднят."
                echo ""
                yggdrasilctl getSelf 2>/dev/null || echo "yggdrasilctl getSelf недоступен."
                echo ""
                yggdrasilctl getPeers 2>/dev/null || echo "yggdrasilctl getPeers недоступен."
                echo ""
                nft list table ip6 bobarev_ygg_opt 2>/dev/null || echo "Таблица nft ip6 bobarev_ygg_opt не активна."
                echo ""
                systemctl status yggdrasil.service bobarev-ygg-net.service bobarev-xray.service --no-pager 2>&1 | head -n 45 || true
                pause_enter
                ;;
            8)
                if [ ! -s /etc/yggdrasil/yggdrasil.conf ]; then
                    echo -e "${C_RED} Файл /etc/yggdrasil/yggdrasil.conf не найден. Сначала настройте узел (пункты 1–3).${C_RESET}"
                    pause_enter
                    continue
                fi
                echo -e "${C_BLUE} Поиск живых публичных TLS-пиров (publicpeers.neilalexander.dev)...${C_RESET}"
                local pub_peers_default="" pub_peers_in=""
                pub_peers_default=$(fetch_live_yggdrasil_tls_peers)
                echo -e "${C_BLUE} Подобранные живые пиры (можно оставить или указать свои через запятую):${C_RESET}"
                prompt_default "Добавить в Peers:" "$pub_peers_default" pub_peers_in
                [ "$MODULE_CANCELED" = true ] || [ -z "$pub_peers_in" ] && continue
                python3 - "/etc/yggdrasil/yggdrasil.conf" "$pub_peers_in" << 'PY_YGG_MERGE_PEERS'
import json, sys
p, raw = sys.argv[1], sys.argv[2]
with open(p, "r", encoding="utf-8") as f:
    cfg = json.load(f)
existing = cfg.get("Peers") or []
added = [x.strip() for x in raw.split(",") if x.strip()]
for item in added:
    if item not in existing:
        existing.append(item)
cfg["Peers"] = existing
with open(p, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
PY_YGG_MERGE_PEERS
                chmod 640 /etc/yggdrasil/yggdrasil.conf
                chown root:yggdrasil /etc/yggdrasil/yggdrasil.conf 2>/dev/null || true
                safe_restart_systemd_service yggdrasil.service
                echo -e "${C_BLUE} Ожидание подключения и отсев неживых пиров (5 сек)...${C_RESET}"
                sleep 5
                local pruned_out=""
                pruned_out=$(python3 - "/etc/yggdrasil/yggdrasil.conf" "$pub_peers_in" << 'PY_YGG_PRUNE'
import json, subprocess, sys
p, raw = sys.argv[1], sys.argv[2]
added = [x.strip() for x in raw.split(",") if x.strip()]
out = subprocess.run(["yggdrasilctl", "getPeers"], capture_output=True, text=True).stdout
up_uris = set()
for line in out.splitlines():
    if "Up" in line and "tls://" in line:
        for tok in line.split():
            if tok.startswith("tls://"):
                up_uris.add(tok)
with open(p, "r", encoding="utf-8") as f:
    cfg = json.load(f)
kept, removed = [], []
for u in (cfg.get("Peers") or []):
    base_u = u.split("?")[0]
    if u in added and base_u not in up_uris and u not in up_uris:
        removed.append(u)
        subprocess.run(["yggdrasilctl", "removePeer", f"uri={u}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        kept.append(u)
if removed:
    cfg["Peers"] = kept
    with open(p, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
print(",".join(removed))
PY_YGG_PRUNE
)
                [ -n "$pruned_out" ] && echo -e "${C_YELLOW} Отсеяны не ответившие пиры: ${pruned_out}${C_RESET}"
                yggdrasilctl getPeers 2>/dev/null || true
                echo -e "${C_GREEN} ✔ Живые публичные пиры добавлены в /etc/yggdrasil/yggdrasil.conf без изменения ключей и Xray.${C_RESET}"
                pause_enter
                ;;
            9)
                if prompt_yn "Остановить службы Yggdrasil (yggdrasil, bobarev-ygg-net) и очистить правила nft?" "false"; then
                    systemctl disable --now yggdrasil.service 2>/dev/null || true
                    remove_yggdrasil_net_nft
                    echo -e "${C_GREEN} ✔ Службы Yggdrasil и NAT66/MSS отключены.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}


print_xdns_client_link() {
    if [ ! -f /etc/default/bobarev-xdns ]; then
        echo -e "${C_YELLOW} Аварийный XDNS ещё не настроен (выберите пункт 1).${C_RESET}"
        return 0
    fi
    # shellcheck disable=SC1091
    source /etc/default/bobarev-xdns
    local hname
    hname=$(hostname -s 2>/dev/null || echo "VPS")
    local resolver_host="${XDNS_RESOLVER%%:*}"
    local resolver_port="${XDNS_RESOLVER##*:}"
    [ "$resolver_host" = "$resolver_port" ] && resolver_port="53"
    local fm_json fm_enc xdns_link
    fm_json="{\"udp\":[{\"type\":\"xdns\",\"settings\":{\"resolvers\":[\"${XDNS_DOMAIN}+udp://${resolver_host}:${resolver_port}\"]}}]}"
    fm_enc=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$fm_json")
    xdns_link="vless://${XDNS_UUID}@${resolver_host}:${resolver_port}?security=none&encryption=none&fm=${fm_enc}&headerType=none&type=kcp&mtu=130#${hname}-XDNS"

    echo -e "\n${C_CYAN} === АВАРИЙНЫЙ КАНАЛ XDNS (VLESS + mKCP поверх DNS 53/udp) ===${C_RESET}"
    echo -e " NS-домен: ${C_BOLD}${C_GREEN}${XDNS_DOMAIN}${C_RESET} | Резолвер: ${resolver_host}:${resolver_port} | Выход: ${XDNS_OUT_MODE:-direct}"
    echo -e "\n ${C_GREEN}Ссылка для v2rayNG / v2rayN (ядро Xray v26.x+):${C_RESET}"
    echo -e " ${C_BOLD}${C_GREEN}${xdns_link}${C_RESET}"
    echo -e "\n${C_CYAN} Требования к DNS и клиенту:${C_RESET}"
    echo -e "  • A-запись: vps.<ваш_домен> -> ${XDNS_LISTEN_IP:-IP_VPS}"
    echo -e "  • NS-запись: ${XDNS_DOMAIN} -> vps.<ваш_домен>"
    echo -e "  • Клиент должен поддерживать параметр fm (finalmask xdns) и mKCP с mtu=130.\n"
}

setup_emergency_xdns_interactive() {
    ensure_xray_installed || return 1

    echo -e "${C_CYAN} === НАСТРОЙКА АВАРИЙНОГО КАНАЛА XDNS (53/udp) ===${C_RESET}"
    echo -e " Работает как отдельный сервис bobarev-xdns.service (/etc/xray/xdns.json)"
    echo -e " и не затрагивает ваш основной Xray/REALITY/Yggdrasil конфиг.\n"

    local def_dom="" def_res="1.1.1.1:53" cur_uuid=""
    if [ -f /etc/default/bobarev-xdns ]; then
        # shellcheck disable=SC1091
        source /etc/default/bobarev-xdns
        def_dom="${XDNS_DOMAIN:-}"
        def_res="${XDNS_RESOLVER:-1.1.1.1:53}"
        cur_uuid="${XDNS_UUID:-}"
    fi

    local xdns_dom=""
    read -r -p "Делегированный NS-домен (например, ns1.example.com)${def_dom:+ [$def_dom]}: " xdns_dom
    xdns_dom="${xdns_dom:-$def_dom}"
    xdns_dom="${xdns_dom// /}"
    if [ -z "$xdns_dom" ]; then
        echo -e "${C_RED} NS-домен не указан — отмена.${C_RESET}"
        return 1
    fi

    local xdns_res=""
    read -r -p "Публичный DNS-резолвер для клиентской ссылки [${def_res}]: " xdns_res
    xdns_res="${xdns_res:-$def_res}"
    xdns_res="${xdns_res// /}"
    [[ "$xdns_res" != *:* ]] && xdns_res="${xdns_res}:53"

    local pub_ip=""
    pub_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)
    [ -z "$pub_ip" ] && pub_ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    [ -z "$pub_ip" ] && pub_ip="0.0.0.0"

    local listen_ip="$pub_ip"
    local p53_busy=""
    p53_busy=$(ss -ulnp 2>/dev/null | grep -E '(:53\s)' || true)
    if echo "$p53_busy" | grep -qE "(0\.0\.0\.0:53|\*:53|${pub_ip}:53)"; then
        if echo "$p53_busy" | grep -q "systemd-resolved"; then
            echo -e "${C_YELLOW} Порт 53/udp занят systemd-resolved:${C_RESET}"
            echo "$p53_busy"
            if prompt_yn "Отключить DNSStubListener в systemd-resolved, чтобы освободить порт 53/udp?" "true"; then
                mkdir -p /etc/systemd/resolved.conf.d
                cat << 'RESCONF' > /etc/systemd/resolved.conf.d/99-bobarev-xdns.conf
[Resolve]
DNSStubListener=no
RESCONF
                systemctl restart systemd-resolved 2>/dev/null || true
                sleep 1
            else
                echo -e "${C_RED} Порт 53/udp занят — невозможно запустить XDNS.${C_RESET}"
                return 1
            fi
        else
            echo -e "${C_RED} Порт 53/udp уже занят другим процессом:${C_RESET}"
            echo "$p53_busy"
            return 1
        fi
    elif echo "$p53_busy" | grep -q "127.0.0.53:53"; then
        echo -e "${C_GREEN} ✔ systemd-resolved слушает только 127.0.0.53:53 — привязываем XDNS к ${listen_ip}:53 без конфликта.${C_RESET}"
    fi

    local xdns_uuid="$cur_uuid"
    [ -z "$xdns_uuid" ] && xdns_uuid=$(generate_vless_base62_id)

    local out_mode="direct"
    local out_json='{
      "tag": "direct",
      "protocol": "freedom",
      "settings": { "domainStrategy": "UseIPv4" }
    }'
    if is_usque_tun_active 2>/dev/null; then
        if prompt_yn "На этом сервере активен usque0 (MASQUE). Пустить выход XDNS через usque0?" "true"; then
            out_mode="masque"
            out_json='{
      "tag": "masque-out",
      "protocol": "freedom",
      "settings": { "domainStrategy": "UseIPv4" },
      "streamSettings": { "sockopt": { "mark": 520, "tcpNoDelay": true } }
    }'
        fi
    fi

    mkdir -p /etc/xray
    cat << XRAY_XDNS > /etc/xray/xdns.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "xdns-in",
      "port": 53,
      "listen": "${listen_ip}",
      "protocol": "vless",
      "sniffing": { "enabled": false },
      "settings": {
        "clients": [
          { "id": "${xdns_uuid}", "level": 0 }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "mkcp",
        "security": "none",
        "kcpSettings": {
          "mtu": 900,
          "tti": 20,
          "uplinkCapacity": 5,
          "downlinkCapacity": 20,
          "congestion": false,
          "readBufferSize": 2,
          "writeBufferSize": 2
        },
        "finalmask": {
          "udp": [
            {
              "type": "xdns",
              "settings": {
                "domains": ["${xdns_dom}:txt"]
              }
            }
          ]
        }
      }
    }
  ],
  "outbounds": [
    ${out_json},
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "block" }
    ]
  }
}
XRAY_XDNS
    chmod 600 /etc/xray/xdns.json

    if ! $XRAY_BIN run -test -c /etc/xray/xdns.json; then
        echo -e "${C_RED} Ошибка проверки /etc/xray/xdns.json (убедитесь, что установлен Xray-core v26.x+ с поддержкой xdns).${C_RESET}"
        return 1
    fi

    cat << XDNS_SVC > /etc/systemd/system/bobarev-xdns.service
[Unit]
Description=Bobarev Shell Emergency XDNS (VLESS + mKCP over DNS)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${XRAY_BIN} run -c /etc/xray/xdns.json
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
XDNS_SVC

    systemctl daemon-reload
    systemctl enable bobarev-xdns.service >/dev/null 2>&1 || true
    systemctl restart bobarev-xdns.service

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow 53/udp comment 'Bobarev XDNS' >/dev/null 2>&1 || true
    fi

    cat << XDNS_ENV > /etc/default/bobarev-xdns
XDNS_DOMAIN="${xdns_dom}"
XDNS_RESOLVER="${xdns_res}"
XDNS_LISTEN_IP="${listen_ip}"
XDNS_UUID="${xdns_uuid}"
XDNS_OUT_MODE="${out_mode}"
XDNS_ENV
    chmod 600 /etc/default/bobarev-xdns

    echo -e "${C_GREEN} ✔ Служба bobarev-xdns.service запущена на ${listen_ip}:53/udp.${C_RESET}"
    print_xdns_client_link
}

manage_emergency_xdns_menu() {
    while true; do
        MODULE_CANCELED=false
        local xdns_state="Не активен"
        if systemctl is-active --quiet bobarev-xdns.service 2>/dev/null; then
            local cur_d="" cur_ip=""
            if [ -f /etc/default/bobarev-xdns ]; then
                # shellcheck disable=SC1091
                source /etc/default/bobarev-xdns
                cur_d="${XDNS_DOMAIN:-}"
                cur_ip="${XDNS_LISTEN_IP:-0.0.0.0}"
            fi
            xdns_state="Активен (${cur_ip}:53/udp | NS: ${cur_d})"
        fi

        local x_choice=""
        if ! smart_menu "Аварийный канал XDNS (VLESS + mKCP поверх DNS 53/udp)" "
Статус: ${xdns_state}
Отдельный сервис bobarev-xdns.service для прохождения captive-порталов и белых списков:" 18 "$WT_WIDTH" 5 "x_choice"             "1" " Настроить / перезапустить аварийный XDNS (53/udp)"             "2" " Показать клиентскую ссылку vless://"             "3" " Проверить статус порта 53/udp и службы bobarev-xdns"             "4" " Остановить и удалить аварийный XDNS"             "0" " ⬅ Назад"; then
            return 0
        fi
        if [ -z "$x_choice" ] || [ "$x_choice" = "0" ]; then return 0; fi
        clear
        case "$x_choice" in
            1)
                setup_emergency_xdns_interactive || true
                pause_enter
                ;;
            2)
                print_xdns_client_link
                pause_enter
                ;;
            3)
                echo -e "${C_CYAN} === СТАТУС BOBAREV-XDNS ===${C_RESET}"
                systemctl status bobarev-xdns.service --no-pager -l 2>/dev/null || echo "Служба не установлена."
                echo -e "
${C_CYAN} Слушающие сокеты на порту 53:${C_RESET}"
                ss -ulnp 2>/dev/null | grep -E '(:53\s)' || echo "Нет активных сокетов на 53/udp."
                pause_enter
                ;;
            4)
                if prompt_yn "Остановить и удалить bobarev-xdns.service и /etc/xray/xdns.json?" "false"; then
                    systemctl disable --now bobarev-xdns.service 2>/dev/null || true
                    rm -f /etc/systemd/system/bobarev-xdns.service /etc/xray/xdns.json /etc/default/bobarev-xdns
                    systemctl daemon-reload
                    if command -v ufw >/dev/null 2>&1; then
                        ufw delete allow 53/udp >/dev/null 2>&1 || true
                    fi
                    echo -e "${C_GREEN} ✔ Аварийный XDNS остановлен и удалён.${C_RESET}"
                fi
                pause_enter
                ;;
        esac
    done
}


render_xray_transparent_relay_config() {
    local listen_port="${1:-443}"
    local target_addr="$2"
    local target_port="${3:-443}"
    local net_proto="${4:-tcp,udp}"
    target_addr="${target_addr#[}"
    target_addr="${target_addr%]}"

    mkdir -p /etc/xray
    [ -s /etc/xray/config.json ] && cp /etc/xray/config.json "/etc/xray/config.json.bak.$(date +%s)"

    cat << XRAY_RELAY > /etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "relay-in",
      "listen": "0.0.0.0",
      "port": ${listen_port},
      "protocol": "dokodemo-door",
      "settings": {
        "address": "${target_addr}",
        "port": ${target_port},
        "network": "${net_proto}",
        "followRedirect": false
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": { "domainStrategy": "AsIs" },
      "streamSettings": { "sockopt": { "tcpNoDelay": true } }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "inboundTag": ["relay-in"], "outboundTag": "direct" }
    ]
  }
}
XRAY_RELAY
    chmod 600 /etc/xray/config.json
}

print_transparent_relay_info() {
    if [ ! -f /etc/default/bobarev-cascade ]; then
        echo -e "${C_YELLOW} Прозрачный Xray-релей ещё не настроен.${C_RESET}"
        return 0
    fi
    # shellcheck disable=SC1091
    source /etc/default/bobarev-cascade
    if [ "${CASCADE_ROLE:-}" = "foreign_relay_exit" ]; then
        echo -e "\n${C_CYAN} === ТОКЕН ДЛЯ РОССИЙСКОГО ПРОЗРАЧНОГО РЕЛЕЯ ===${C_RESET}"
        echo -e " Зарубежный Exit: ${C_BOLD}${RELAY_TARGET_ADDR:-}:${RELAY_TARGET_PORT:-443}${C_RESET} (PQC: ${XRAY_VLESS_ALGO:-ML-KEM-768})"
        echo -e " Скопируйте этот токен и вставьте на РФ-сервере в пункте ${C_BOLD}2 -> 10 -> 2${C_RESET}:\n"
        echo -e "${C_BOLD}${C_GREEN}${RELAY_TOKEN:-}${C_RESET}\n"
        print_vless_client_info 2>/dev/null || true
    elif [ "${CASCADE_ROLE:-}" = "ru_xray_transparent_relay" ]; then
        local pub_ip4=""
        pub_ip4=$(curl -4 -s --max-time 3 https://api.ipify.org 2>/dev/null || ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)
        echo -e "\n${C_CYAN} === РОССИЙСКИЙ ПРОЗРАЧНЫЙ XRAY-РЕЛЕЙ ===${C_RESET}"
        echo -e " Вход: ${C_BOLD}${pub_ip4:-0.0.0.0}:${RELAY_LOCAL_PORT:-443}${C_RESET} -> Зарубеж: ${C_BOLD}${RELAY_TARGET_ADDR:-}:${RELAY_TARGET_PORT:-443}${C_RESET}"
        if [ -n "${RELAY_CLIENT_LINK:-}" ]; then
            echo -e "\n ${C_GREEN}Готовая клиентская ссылка (трафик идёт через РФ-релей -> Зарубеж с PQC):${C_RESET}"
            echo -e " ${C_BOLD}${C_GREEN}${RELAY_CLIENT_LINK}${C_RESET}"
        else
            echo -e " Используйте клиентскую ссылку с зарубежного сервера, заменив IP на ${C_BOLD}${pub_ip4:-IP_РФ_СЕРВЕРА}:${RELAY_LOCAL_PORT:-443}${C_RESET}."
        fi
        echo ""
    else
        echo -e "${C_YELLOW} Текущая роль сервера (${CASCADE_ROLE:-не задана}) не относится к меню 2 -> 10.${C_RESET}"
    fi
}

setup_transparent_relay_foreign_exit() {
    ensure_or_init_global_vless_inbound_interactive "Пункт 2 -> 10: Зарубежный Exit (PQC ML-KEM-768)" || return 1

    local out_mode="direct"
    if is_usque_tun_active 2>/dev/null; then
        if prompt_yn "На сервере активен usque0 (MASQUE). Пустить выход зарубежного Exit через usque0?" "true"; then
            out_mode="masque"
        fi
    fi

    render_xray_server_config "${XRAY_PORT:-443}" "$XRAY_UUID" "$XRAY_PRIV" "$XRAY_SHORT_ID" "${XRAY_SNI:-www.microsoft.com}" "$out_mode" "${XRAY_XHTTP_PATH:-/xhttp-stream}" "${XRAY_REALITY_DEST:-${XRAY_SNI:-www.microsoft.com}:443}"
    if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
        echo -e "${C_RED} Ошибка проверки /etc/xray/config.json.${C_RESET}"
        return 1
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${XRAY_PORT:-443}/tcp" comment 'Bobarev Relay Exit' >/dev/null 2>&1 || true
    fi

    local pub_v4="" pub_v6=""
    pub_v4=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null || true)
    pub_v6=$(curl -6 -s --max-time 4 https://api64.ipify.org 2>/dev/null || ip -6 addr show scope global 2>/dev/null | awk '/inet6/ {print $2}' | cut -d/ -f1 | grep -vE '^(fe80|fd|fc)' | head -n1 || true)

    local target_addr="${pub_v6:-$pub_v4}"
    if [ -n "$pub_v6" ] && [ -n "$pub_v4" ]; then
        if prompt_yn "У этого сервера есть IPv6 (${pub_v6}). Использовать IPv6 как основной адрес для РФ-релея?" "true"; then
            target_addr="$pub_v6"
        else
            target_addr="$pub_v4"
        fi
    fi

    local enc_q base_link token_b64 hname
    hname=$(hostname -s 2>/dev/null || echo "Exit")
    enc_q=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe='._-~'))" "${XRAY_VLESS_ENC:-none}")
    local enc_path
    enc_path=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "${XRAY_XHTTP_PATH:-/xhttp-stream}")
    if [ "${XRAY_SEC_MODE:-reality}" = "tls" ]; then
        base_link="vless://${XRAY_UUID}@${target_addr}:${XRAY_PORT:-443}?encryption=${enc_q}&security=tls&sni=${XRAY_SNI}&fp=firefox&alpn=h2%2Chttp%2F1.1&type=xhttp&path=${enc_path}&mode=stream-one#${hname}-Relay-PQC"
    else
        base_link="vless://${XRAY_UUID}@${target_addr}:${XRAY_PORT:-443}?encryption=${enc_q}&security=reality&sni=${XRAY_SNI}&fp=firefox&pbk=${XRAY_PUB}&sid=${XRAY_SHORT_ID}&type=xhttp&path=${enc_path}&mode=stream-one#${hname}-Relay-PQC"
    fi

    token_b64=$(printf '%s|%s|%s|%s' "$target_addr" "${XRAY_PORT:-443}" "$base_link" "${pub_v4:-}" | base64 -w0 2>/dev/null || printf '%s|%s|%s|%s' "$target_addr" "${XRAY_PORT:-443}" "$base_link" "${pub_v4:-}" | base64)

    mkdir -p /etc/default
    cat << RELAY_ENV > /etc/default/bobarev-cascade
CASCADE_ROLE="foreign_relay_exit"
RELAY_TARGET_ADDR="${target_addr}"
RELAY_TARGET_PORT="${XRAY_PORT:-443}"
RELAY_TOKEN="${token_b64}"
VLESS_OUT_MODE="${out_mode}"
RELAY_ENV
    chmod 600 /etc/default/bobarev-cascade

    echo -e "${C_GREEN} ✔ Зарубежный Exit для прозрачного релея запущен (${target_addr}:${XRAY_PORT:-443}).${C_RESET}"
    print_transparent_relay_info
}

setup_transparent_relay_ru_entry() {
    ensure_xray_installed || return 1

    echo -e "${C_CYAN} === НАСТРОЙКА РФ-СЕРВЕРА КАК ПРОЗРАЧНОГО XRAY-РЕЛЕЯ (DOKODEMO-DOOR) ===${C_RESET}"
    echo -e " РФ-сервер принимает трафик на порт (например, 443) и без расшифровки"
    echo -e " транслирует его по IPv6 (или IPv4) на зарубежный Xray с PQC ML-KEM-768.\n"

    local raw_token="" target_addr="" target_port="443" base_link=""
    read -r -p "Вставьте токен с Зарубежного сервера (или Enter для ручного ввода IPv6/IPv4): " raw_token
    raw_token="${raw_token// /}"
    if [ -n "$raw_token" ]; then
        local decoded
        decoded=$(printf '%s' "$raw_token" | base64 -d 2>/dev/null || true)
        if [ -n "$decoded" ] && echo "$decoded" | grep -q "|"; then
            IFS='|' read -r target_addr target_port base_link _ <<< "$decoded"
            echo -e "${C_GREEN} ✔ Токен распознан: Зарубеж ${target_addr}:${target_port}${C_RESET}"
        else
            echo -e "${C_YELLOW} Не удалось декодировать токен — переходим к ручному вводу.${C_RESET}"
        fi
    fi

    if [ -z "$target_addr" ]; then
        prompt_default "Введите IPv6 (или IPv4) адрес Зарубежного сервера:" "" target_addr
        [ "$MODULE_CANCELED" = true ] || [ -z "$target_addr" ] && return 1
        target_addr="${target_addr// /}"
        target_addr="${target_addr#[}"
        target_addr="${target_addr%]}"
        prompt_default "Введите порт Xray на Зарубежном сервере:" "443" target_port
        [ "$MODULE_CANCELED" = true ] && return 1
        target_port="${target_port//[^0-9]/}"
        [ -z "$target_port" ] && target_port="443"
    fi

    local local_port="443"
    prompt_default "Введите входящий TCP/UDP порт на этом РФ-сервере:" "443" local_port
    [ "$MODULE_CANCELED" = true ] && return 1
    local_port="${local_port//[^0-9]/}"
    [ -z "$local_port" ] && local_port="443"

    if ! scan_and_warn_occupied_ports_interactive "Прозрачный Xray-релей" "xray" "${local_port}/tcp"; then
        return 1
    fi

    echo -e "${C_BLUE} Проверка TCP-доступности ${target_addr}:${target_port}...${C_RESET}"
    if timeout 4 python3 -c "import socket,sys; s=socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3); s.close()" "$target_addr" "$target_port" 2>/dev/null; then
        echo -e "${C_GREEN} ✔ Зарубежный Xray (${target_addr}:${target_port}) доступен!${C_RESET}"
    else
        echo -e "${C_YELLOW} ⚠ Не удалось подключиться к ${target_addr}:${target_port} — продолжаем настройку (проверьте UFW на зарубежном сервере).${C_RESET}"
    fi

    while ip rule del priority 101 2>/dev/null; do :; done
    while ip -6 rule del priority 101 2>/dev/null; do :; done
    if echo "$target_addr" | grep -q ":"; then
        ip -6 rule add to "$target_addr" lookup main priority 101 2>/dev/null || true
    else
        ip rule add to "$target_addr" lookup main priority 101 2>/dev/null || true
    fi

    render_xray_transparent_relay_config "$local_port" "$target_addr" "$target_port" "tcp,udp"
    if ! $XRAY_BIN run -test -c /etc/xray/config.json; then
        echo -e "${C_RED} Ошибка проверки /etc/xray/config.json.${C_RESET}"
        return 1
    fi
    write_xray_service
    safe_restart_systemd_service bobarev-xray.service

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${local_port}/tcp" comment 'Bobarev Transparent Relay' >/dev/null 2>&1 || true
    fi

    local pub_ip4="" client_link=""
    pub_ip4=$(curl -4 -s --max-time 4 https://api.ipify.org 2>/dev/null || ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)
    if [ -n "$base_link" ] && [ -n "$pub_ip4" ]; then
        client_link=$(python3 -c "import re,sys; u,ip,p=sys.argv[1],sys.argv[2],sys.argv[3]; print(re.sub(r'@(\[[^\]]+\]|[^:/?]+):\d+', f'@{ip}:{p}', u, count=1))" "$base_link" "$pub_ip4" "$local_port")
    fi

    mkdir -p /etc/default
    cat << RELAY_RU_ENV > /etc/default/bobarev-cascade
CASCADE_ROLE="ru_xray_transparent_relay"
RELAY_LOCAL_PORT="${local_port}"
RELAY_TARGET_ADDR="${target_addr}"
RELAY_TARGET_PORT="${target_port}"
RELAY_CLIENT_LINK="${client_link}"
RELAY_RU_ENV
    chmod 600 /etc/default/bobarev-cascade

    echo -e "${C_GREEN} ✔ Прозрачный Xray-релей запущен: 0.0.0.0:${local_port} -> ${target_addr}:${target_port}${C_RESET}"
    print_transparent_relay_info
}

manage_transparent_xray_relay_menu() {
    while true; do
        MODULE_CANCELED=false
        local r_state="Не активен"
        if systemctl is-active --quiet bobarev-xray.service 2>/dev/null && [ -f /etc/default/bobarev-cascade ]; then
            # shellcheck disable=SC1091
            source /etc/default/bobarev-cascade
            if [ "${CASCADE_ROLE:-}" = "ru_xray_transparent_relay" ]; then
                r_state="Активен РФ-релей: :${RELAY_LOCAL_PORT:-443} -> ${RELAY_TARGET_ADDR:-}:${RELAY_TARGET_PORT:-443}"
            elif [ "${CASCADE_ROLE:-}" = "foreign_relay_exit" ]; then
                r_state="Активен Зарубежный Exit (PQC): ${RELAY_TARGET_ADDR:-}:${RELAY_TARGET_PORT:-443}"
            fi
        fi

        local r_choice=""
        if ! smart_menu "Прозрачный Xray-релей (РФ 443 -> IPv6/IPv4 -> Зарубеж PQC)" "
Статус: ${r_state}
Схема без двойного шифрования: РФ-сервер пробрасывает сырой поток на зарубежный Xray (ML-KEM-768):" 19 "$WT_WIDTH" 6 "r_choice"             "1" " Зарубежный сервер (Exit): Xray + REALITY + PQC ML-KEM-768"             "2" " Российский сервер (Релей): dokodemo-door 443 -> IPv6/IPv4"             "3" " Показать токен релея и клиентскую ссылку"             "4" " Проверить TCP-связь с зарубежным узлом и статус Xray"             "5" " Остановить bobarev-xray.service"             "0" " ⬅ Назад"; then
            return 0
        fi
        if [ -z "$r_choice" ] || [ "$r_choice" = "0" ]; then return 0; fi
        clear
        case "$r_choice" in
            1) setup_transparent_relay_foreign_exit || true; pause_enter ;;
            2) setup_transparent_relay_ru_entry || true; pause_enter ;;
            3) print_transparent_relay_info; pause_enter ;;
            4)
                if [ -f /etc/default/bobarev-cascade ]; then
                    # shellcheck disable=SC1091
                    source /etc/default/bobarev-cascade
                    if [ -n "${RELAY_TARGET_ADDR:-}" ]; then
                        echo -e "${C_BLUE} Проверка TCP-соединения с ${RELAY_TARGET_ADDR}:${RELAY_TARGET_PORT:-443}...${C_RESET}"
                        if timeout 4 python3 -c "import socket,sys; s=socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3); s.close()" "$RELAY_TARGET_ADDR" "${RELAY_TARGET_PORT:-443}" 2>/dev/null; then
                            echo -e "${C_GREEN} ✔ Порт ${RELAY_TARGET_ADDR}:${RELAY_TARGET_PORT:-443} открыт и отвечает!${C_RESET}"
                        else
                            echo -e "${C_RED} ✘ Нет ответа от ${RELAY_TARGET_ADDR}:${RELAY_TARGET_PORT:-443}.${C_RESET}"
                        fi
                    fi
                fi
                echo ""
                systemctl status bobarev-xray.service --no-pager -l 2>/dev/null | head -n 18 || true
                pause_enter
                ;;
            5)
                systemctl stop bobarev-xray.service 2>/dev/null || true
                echo -e "${C_GREEN} ✔ Служба bobarev-xray.service остановлена.${C_RESET}"
                pause_enter
                ;;
        esac
    done
}

menu_connections_proxies() {
    while true; do
        MODULE_CANCELED=false
        local sub_choice=""
        if ! smart_menu "🌍 ПРОКСИ, VPN И КАСКАДЫ" "Выберите топологию (без остановки активных сервисов, SSH и Tailscale):" 23 "$WT_WIDTH" 12 sub_choice \
            "1" "Автономный сервер: VLESS-XHTTP (Чистый IP / MASQUE / WG)" \
            "2" "Каскад: VLESS-XHTTP + Finalmask (+ MASQUE)" \
            "3" "Каскад: VLESS-XHTTP + Hysteria 2 QUIC (+ MASQUE)" \
            "4" "Каскад / Шлюз: VLESS-XHTTP + Tailscale / Mullvad" \
            "5" "Зарубежный VPS за Cloudflare CDN: Nginx mTLS (XHTTP / WS)" \
            "6" "Резервный L3-VPN: AmneziaWG 3.1 (HeaderKey + RandomTrailers)" \
            "7" "Каскад / Шлюз: VLESS-XHTTP + Yggdrasil (TLS + 200::/7)" \
            "8" "Отдельный шлюз Cloudflare MASQUE (usque0 TUN + SOCKS5 :1080)" \
            "9" "Аварийный канал XDNS (VLESS + mKCP поверх DNS 53/udp)" \
            "10" "Прозрачный Xray-релей (РФ 443 -> IPv6/IPv4 -> Зарубеж PQC)" \
            "11" "Каскад / Шлюз: VLESS-XHTTP + L2 VXLAN (Tailscale)" \
            "0" "⬅ Назад"; then
            return 0
        fi
        if [ -z "$sub_choice" ] || [ "$sub_choice" = "0" ]; then return 0; fi
        clear
        case "$sub_choice" in
            1) setup_standalone_vless_unified || true ;;
            2) manage_cascade_xray_menu || true ;;
            3) manage_cascade_hysteria_menu || true ;;
            4) manage_cascade_naive_ts_warp || true ;;
            5) manage_cloudflare_cdn_vless_menu || true ;;
            6) manage_amneziawg_31_menu || true ;;
            7) manage_cascade_yggdrasil_menu || true ;;
            8) manage_standalone_masque_submenu || true ;;
            9) manage_emergency_xdns_menu || true ;;
            10) manage_transparent_xray_relay_menu || true ;;
            11) manage_l2_vxlan_cascade_menu || true ;;
        esac
    done
}

menu_diagnostics_maintenance() {
    while true; do
        MODULE_CANCELED=false
        local sub_choice=""
        if ! smart_menu "⚙️ ДИАГНОСТИКА, АУДИТ И ОБСЛУЖИВАНИЕ" "Выберите инструмент:" 18 "$WT_WIDTH" 7 sub_choice \
            "1" "Состояние сервера: Аудит ресурсов и безопасности" \
            "2" "Проверка сети, ТСПУ и каскадных пар" \
            "3" "Управление системными журналами: Логи" \
            "4" "Анализ времени загрузки системы" \
            "5" "Экспорт / Импорт настроек: Бэкап" \
            "6" "Выборочный сброс сетевых надстроек" \
            "0" "⬅ Назад"; then
            return 0
        fi
        if [ -z "$sub_choice" ] || [ "$sub_choice" = "0" ]; then return 0; fi
        clear
        case "$sub_choice" in
            1) mod_server_audit || true; pause_enter ;;
            2) mod_network_cascade_audit || true ;;
            3) mod_logging_manager || true; pause_enter ;;
            4) mod_boot_diag || true; pause_enter ;;
            5) mod_backup_manager || true; pause_enter ;;
            6) mod_network_reset || true; pause_enter ;;
        esac
    done
}

# --- ГЛАВНЫЙ ЦИКЛ ---
while true; do
    MODULE_CANCELED=false
    export TERM_COLS=$(tput cols 2>/dev/null || echo 85)
    export TERM_LINES=$(tput lines 2>/dev/null || echo 27)
    export WT_WIDTH=$((TERM_COLS < 85 ? TERM_COLS : 85))
    export WT_HEIGHT=$((TERM_LINES < 27 ? TERM_LINES : 27))

    ts_main_status="Отсутствует"
    if command -v tailscale &>/dev/null; then
        if is_derp_active; then
            ts_main_status="Активна + Личный DERP"
        elif is_tailscale_web_active; then
            ts_main_status="Активна (веб-панель)"
        elif tailscale status >/dev/null 2>&1; then
            ts_main_status="Активна"
        else
            ts_main_status="Установлена (не активна)"
        fi
    fi

    if command -v ufw &>/dev/null && LC_ALL=C ufw status | grep -qw "active"; then
        ufw_status="Активен"
    else
        ufw_status="Не активен"
    fi

    tz=$(timedatectl show --property=Timezone --value 2>/dev/null || echo "UTC")
    tz="${tz#Etc/}"

    host_label="" sys_short="" main_msg=""
    host_label=$(hostname 2>/dev/null || echo "server")
    sys_short=$(get_system_type_short)
    main_msg="\nХост: ${host_label} [${sys_short}] | Часовой пояс: ${tz}\nUFW: ${ufw_status} | Tailscale: ${ts_main_status}\n\nВыберите раздел:"
    if ! MAIN_CHOICE=$(whiptail --title "BOBAREV SHELL v${SCRIPT_VERSION}" \
        --menu "$main_msg" 20 "$WT_WIDTH" 6 \
        "1" "🛠 Базовая настройка и безопасность" \
        "2" "🌍 Прокси, VPN и Каскады: VLESS-XHTTP" \
        "3" "🔒 Приватная сеть Tailscale и DERP" \
        "4" "🖧 Локальный маршрутизатор: LAN / SBC" \
        "5" "⚙️ Диагностика, Аудит и Бэкап" \
        "0" "❌ Выход" 3>&1 1>&2 2>&3); then
        clear
        echo "Работа скрипта завершена."
        exit 0
    fi

    case "$MAIN_CHOICE" in
        1) menu_server_security || true ;;
        2) menu_connections_proxies || true ;;
        3) clear; mod_tailscale || true ;;
        4) clear; mod_router_sbc || true ;;
        5) menu_diagnostics_maintenance || true ;;
        0|"")
            clear
            echo "Работа скрипта завершена."
            exit 0
            ;;
    esac
done

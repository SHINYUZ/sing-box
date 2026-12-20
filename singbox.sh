#!/bin/bash
if [ -z "$BASH_VERSION" ]; then exec /bin/bash "$0" "$@"; fi

# =========================================================
# 脚本名称: Sing-box Script By Shinyuz (v1.9.5 - Bug Fixes)
# 版本: v1.9.5 (修复 Bug 1-11 及相关问题)
# =========================================================

# --- 基础配置 ---
WORKDIR="/etc/sing-box"
CONFIG_FILE="$WORKDIR/config.json"
PK_FILE="$WORKDIR/vless_pk.conf"
TG_CONF="$WORKDIR/tg_notify.conf"
SB_BIN="$WORKDIR/sing-box"
CADDY_BIN="/usr/bin/caddy"
CADDY_FILE="/etc/caddy/Caddyfile"
CADDY_SITES_DIR="/etc/caddy/sites"
MONITOR_SERVICE="/etc/systemd/system/singbox-traffic.service"
MONITOR_TIMER="/etc/systemd/system/singbox-traffic.timer"
SCRIPT_VERSION="v1.9.5"
FROM_MODIFY=false
NEED_RELOAD=false
VIEW_ONLY=false
MONITOR_INITIALIZED=false
IS_OPENWRT=false
[[ -f /etc/openwrt_release ]] && IS_OPENWRT=true
OPENWRT_SERVICE="singbox-nodes"
OPENWRT_MONITOR_SERVICE="singbox-nodes-traffic"
SB_SHORTCUT="/usr/bin/sb"
if [[ "$IS_OPENWRT" == "true" ]]; then
    WORKDIR="/etc/singbox-nodes"
    CONFIG_FILE="$WORKDIR/config.json"
    PK_FILE="$WORKDIR/vless_pk.conf"
    TG_CONF="$WORKDIR/tg_notify.conf"
    SB_BIN="$WORKDIR/sing-box"
fi

# --- 颜色定义 ---
RED='\e[0;31m'
GREEN='\e[0;32m'
YELLOW='\e[0;33m'
CYAN='\e[0;36m'
SKY='\e[0;36m'
PLAIN='\e[0m'

# OpenWrt 使用 procd、logread 和 /etc/crontabs/root；只在该系统上提供兼容入口。
if [[ "$IS_OPENWRT" == "true" ]]; then
    # 旧脚本内部使用的 nft 表名只在本实例内映射，避免碰现有 sing-box/防火墙表。
    nft() {
        local arg
        local -a args=()
        for arg in "$@"; do
            case "$arg" in
                singbox_stats) args+=(singbox_nodes_stats) ;;
                sb_block) args+=(singbox_nodes_block) ;;
                *) args+=("$arg") ;;
            esac
        done
        command nft "${args[@]}"
    }
    systemctl() {
        local action=$1 target="${@: -1}"
        case "$action" in
            is-active)
                "/etc/init.d/$OPENWRT_SERVICE" running >/dev/null 2>&1 || return 1
                [[ "$2" == "--quiet" ]] || echo active
                ;;
            show) echo 0 ;; # OpenWrt 不通过 systemd 获取 MainPID；apply_config 会走重启。
            start|stop|restart|reload|enable|disable)
                [[ "$target" == "sing-box" ]] || return 1
                "/etc/init.d/$OPENWRT_SERVICE" "$action"
                ;;
            daemon-reload) return 0 ;;
            *) return 1 ;;
        esac
    }
    journalctl() {
        local count=30 i
        for ((i=1; i<=$#; i++)); do
            if [[ "${!i}" == "-n" ]]; then
                local j=$((i+1))
                count="${!j}"
                break
            fi
        done
        logread 2>/dev/null | grep -E 'singbox-nodes|sing-box' | tail -n "$count"
    }
    crontab() {
        local file=/etc/crontabs/root tmp
        case "$1" in
            -l) [[ -f "$file" ]] && command cat "$file" ;;
            -)
                mkdir -p /etc/crontabs || return 1
                tmp=$(mktemp /etc/crontabs/.root.XXXXXX) || return 1
                command cat > "$tmp" && mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
                /etc/init.d/cron enable >/dev/null 2>&1
                /etc/init.d/cron restart >/dev/null 2>&1
                ;;
            *) return 1 ;;
        esac
    }
fi

install_openwrt_sb_service() {
    [[ "$IS_OPENWRT" == "true" ]] || return 1
    if [[ -e "/etc/init.d/$OPENWRT_SERVICE" && ! -f "$WORKDIR/.script_openwrt_service" ]]; then
        echo -e "${RED}检测到其他 $OPENWRT_SERVICE 服务，已停止安装以避免覆盖。${PLAIN}"
        return 1
    fi
    cat > "/etc/init.d/$OPENWRT_SERVICE" <<EOF
#!/bin/sh /etc/rc.common
START=95
STOP=05
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command "$SB_BIN" run -c "$CONFIG_FILE"
    procd_set_param respawn
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
    chmod 755 "/etc/init.d/$OPENWRT_SERVICE"
    touch "$WORKDIR/.script_openwrt_service"
    "/etc/init.d/$OPENWRT_SERVICE" enable
}

# =========================================================
# 核心函数
# =========================================================

# [Bug2 Fix] 辅助函数：根据 inbound 的本地端口找到其对应的 Caddy site 文件
find_caddy_site_by_port() {
    local port=$1
    [[ -z "$port" || ! -d "$CADDY_SITES_DIR" ]] && return 1
    grep -rl "reverse_proxy 127.0.0.1:${port}" "$CADDY_SITES_DIR" 2>/dev/null | head -n 1
}

# [Bug2 Fix] 辅助函数：根据本地端口读出对应的 domain
get_caddy_domain_by_port() {
    local port=$1
    local site_file
    site_file=$(find_caddy_site_by_port "$port")
    [[ -z "$site_file" ]] && return 1
    local fname
    fname=$(basename "$site_file" .caddy)
    if [[ -n "$fname" ]]; then
        echo "$fname"
        return 0
    fi
    grep -oP '^[^ {]+(?= \{)' "$site_file" 2>/dev/null | head -n 1
}

# [Bug6 Fix] 辅助函数：按匹配模式循环删除 nft 规则（防止一次性把多条 handle 传给 nft delete 导致语法错误）
sb_nft_del_all() {
    local table=$1 chain=$2 pattern=$3
    while nft -a list chain inet "$table" "$chain" 2>/dev/null | grep -qE "$pattern"; do
        local h
        h=$(nft -a list chain inet "$table" "$chain" 2>/dev/null | grep -E "$pattern" | head -n 1 | awk '{print $NF}')
        [[ -z "$h" ]] && break
        nft delete rule inet "$table" "$chain" handle "$h" 2>/dev/null || break
    done
}

# [Bug8 Fix] 出口节点常用校验：端口、非空字段
# 用法: is_valid_port "$port" && echo ok
is_valid_port() {
    local p=$1
    [[ "$p" =~ ^[0-9]+$ ]] && [[ "$p" -ge 1 ]] && [[ "$p" -le 65535 ]]
}

# 出口添加流程通用校验入口：端口 + 必填非空
# 用法: validate_outbound_basic "端口" "<可选必填字段1>" "<可选必填字段2>" ...
# 校验失败时打印错误并返回 1
validate_outbound_basic() {
    local port=$1
    shift
    if ! is_valid_port "$port"; then
        echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
        echo -e ""
        return 1
    fi
    local f
    for f in "$@"; do
        if [[ -z "$f" ]]; then
            echo -e "${RED}错误：必填字段不能为空${PLAIN}"
            echo -e ""
            return 1
        fi
    done
    return 0
}

# [Graceful Restart] 计算 config.json 中"真正影响 sing-box 进程行为"的字段的语义指纹
# 仅对 inbounds/outbounds/route/dns/endpoints/experimental/log/ntp 这些运行时相关字段做指纹
# 改 tag 显示、修注释等不影响运行的改动会被忽略；通过 jq -S 规范化 key 顺序，消除无意义抖动
_sb_runtime_fingerprint() {
    [[ ! -f "$CONFIG_FILE" ]] && { echo ""; return; }
    jq -S -c '{
        inbounds:     (.inbounds     // []),
        outbounds:    (.outbounds    // []),
        route:        (.route        // {}),
        dns:          (.dns          // {}),
        endpoints:    (.endpoints    // []),
        experimental: (.experimental // {}),
        log:          (.log          // {}),
        ntp:          (.ntp          // {})
    }' "$CONFIG_FILE" 2>/dev/null | sha256sum 2>/dev/null | awk '{print $1}'
}

# 记录"当前正在运行的 sing-box 所对应的配置指纹"
SB_FP_FILE="$WORKDIR/.running_fingerprint"

apply_config() {
    if [[ "$VIEW_ONLY" == "true" ]]; then
        return 0
    fi
    # [Bonus Fix] 先做静态校验
    local check_output
    check_output=$($SB_BIN check -c "$CONFIG_FILE" 2>&1)
    if [[ $? -ne 0 ]]; then
        echo -e "${RED}配置文件校验失败！sing-box 可能无法启动。${PLAIN}"
        echo -e ""
        echo -e "${PLAIN}$check_output${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
        return 1
    fi

    if [[ "$IS_OPENWRT" == "true" && -f "$WORKDIR/.manual_service_stop" ]]; then
        echo -e "${YELLOW}sing-box 已手动停止；配置已保存，将在下次启动服务时生效。${PLAIN}"
        init_nftables
        return 0
    fi

    # [Graceful Restart] 如果 config 的运行时部分没变 且 sing-box 还活着，就跳过 restart
    local new_fp old_fp
    new_fp=$(_sb_runtime_fingerprint)
    old_fp=""
    [[ -f "$SB_FP_FILE" ]] && old_fp=$(cat "$SB_FP_FILE" 2>/dev/null)

    if [[ -n "$new_fp" && "$new_fp" == "$old_fp" ]] && systemctl is-active --quiet sing-box; then
        # 配置无实质变化 且 sing-box 正在运行 —— 无需 restart
        init_nftables
        return 0
    fi

    # 优先用 SIGHUP 热重载
    if systemctl is-active --quiet sing-box; then
        local sb_pid
        sb_pid=$(systemctl show -p MainPID --value sing-box 2>/dev/null)
        if [[ -n "$sb_pid" && "$sb_pid" -gt 1 ]]; then
            kill -HUP "$sb_pid"
            sleep 1
            if systemctl is-active --quiet sing-box; then
                [[ -n "$new_fp" ]] && echo "$new_fp" > "$SB_FP_FILE"
                init_nftables
                return 0
            fi
            echo -e "${YELLOW}热重载失败，尝试完整重启...${PLAIN}"
        fi
    fi

    if ! systemctl restart sing-box; then
        echo -e "${RED}sing-box 启动失败！${PLAIN}"
        echo -e ""
        journalctl -u sing-box -n 20 --no-pager
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
        return 1
    fi
    sleep 1
    if ! systemctl is-active --quiet sing-box; then
        echo -e "${RED}sing-box 启动后立即退出，请查看日志：${PLAIN}"
        echo -e ""
        journalctl -u sing-box -n 30 --no-pager
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
        return 1
    fi

    # [Graceful Restart] restart 成功后，记下这份配置的指纹，供下次比对
    [[ -n "$new_fp" ]] && echo "$new_fp" > "$SB_FP_FILE"

    init_nftables
    return 0
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}错误: 必须使用 root 用户！${PLAIN}"
        exit 1
    fi
}

get_latest_version() {
    # 尝试抓取最新版本号，只等待3秒
    # 如果抓取不到（网络不通），这里会返回空字符串
    wget -qO- -T 3 -t 1 "https://api.github.com/repos/SagerNet/sing-box/releases/latest" | grep "tag_name" | head -n 1 | awk -F ":" '{print $2}' | sed 's/\"//g;s/,//g;s/ //g'
}

# 首次安装只对已列出的 Debian 版本使用固定核心版本；其他系统保持原有最新版本策略。
get_initial_sb_version() {
    local os_id="" os_version=""
    if [[ -r /etc/os-release ]]; then
        os_id=$( . /etc/os-release; printf '%s' "$ID" )
        os_version=$( . /etc/os-release; printf '%s' "$VERSION_ID" )
    fi
    if [[ "$os_id" == "debian" ]]; then
        case "${os_version%%.*}" in
            11) echo "v1.12.14" ;;
            12) echo "v1.13.12" ;;
            13) echo "v1.14.10" ;;
            *) echo -e "${RED}未配置 Debian ${os_version} 的首次安装核心版本，请更新脚本。${PLAIN}" >&2; return 1 ;;
        esac
    else
        get_latest_version
    fi
}

check_dependencies() {
    SB_FRESH_INSTALL=false
    if [[ "$IS_OPENWRT" == "true" ]]; then
        local openwrt_packages=()
        local openwrt_release=""
        openwrt_release=$( . /etc/openwrt_release; printf '%s' "$DISTRIB_RELEASE" )
        case "$openwrt_release:$(uname -m)" in
            23.05.*:x86_64|24.10.*:aarch64) ;;
            *) echo -e "${RED}目前仅适配 23.05.x x86_64 或 24.10.x aarch64 的 OpenWrt 系统；当前是 $openwrt_release/$(uname -m)。${PLAIN}"; return 1 ;;
        esac
        if ! command -v opkg >/dev/null 2>&1; then
            echo -e "${RED}当前 OpenWrt 没有 opkg，暂不支持自动安装依赖。${PLAIN}"
            return 1
        fi
        if [[ -e "/etc/init.d/$OPENWRT_SERVICE" && ! -f "$WORKDIR/.script_openwrt_service" ]] ||
           [[ -d "$WORKDIR" && ! -f "$WORKDIR/.script_openwrt_service" && ( -e "$SB_BIN" || -e "$CONFIG_FILE" ) ]]; then
            echo -e "${RED}检测到同名的独立实例文件，但没有本脚本的标记；为避免覆盖，已停止。${PLAIN}"
            return 1
        fi
        command -v jq >/dev/null 2>&1 || openwrt_packages+=(jq)
        command -v curl >/dev/null 2>&1 || openwrt_packages+=(curl)
        command -v openssl >/dev/null 2>&1 || openwrt_packages+=(openssl-util)
        if (( ${#openwrt_packages[@]} > 0 )); then
            opkg update && opkg install "${openwrt_packages[@]}" || {
                echo -e "${RED}OpenWrt 依赖安装失败：${openwrt_packages[*]}${PLAIN}"
                return 1
            }
        fi
        if [[ -z "$(type -P nft)" ]]; then
            echo -e "${RED}缺少 nft；请先安装 nftables，脚本不会改动现有防火墙。${PLAIN}"
            return 1
        fi
        if ! command -v uci >/dev/null 2>&1 || ! command -v fw4 >/dev/null 2>&1 ||
           [[ ! -x /etc/init.d/firewall || ! -x /etc/init.d/cron ]]; then
            echo -e "${RED}缺少 OpenWrt 的 UCI、fw4、firewall 或 cron 服务，无法安全管理端口。${PLAIN}"
            return 1
        fi
    fi
    # ==========================================
    # 1. 强力安装 jq (修复部分机器安装失败问题)
    # ==========================================
    if ! command -v jq &> /dev/null; then
        echo -e "${YELLOW}正在安装依赖 jq...${PLAIN}"
        echo -e "" # 【调整】空一行
        
        # [方案A] 尝试使用系统包管理器安装
        if [[ -f /etc/debian_version ]]; then
            apt-get update -y >/dev/null 2>&1
            apt-get install -y jq >/dev/null 2>&1
        elif [[ -f /etc/alpine-release ]]; then
            apk update >/dev/null 2>&1
            apk add jq >/dev/null 2>&1
        elif [[ -f /etc/arch-release ]]; then
            pacman -Sy --noconfirm jq >/dev/null 2>&1
        elif command -v dnf &> /dev/null; then
            dnf install -y jq >/dev/null 2>&1
        elif command -v yum &> /dev/null; then
            yum install -y jq >/dev/null 2>&1
        fi

        # [方案B] 强制模式：如果系统安装失败，直接下载二进制文件 (绝杀)
        if ! command -v jq &> /dev/null; then
            echo -e "${YELLOW}系统源安装失败，尝试强制下载 jq 二进制文件...${PLAIN}"
            echo -e "" # 【调整】空一行
            
            # 判断架构
            ARCH=$(uname -m)
            case $ARCH in
                x86_64) jq_arch="amd64" ;;
                aarch64) jq_arch="arm64" ;;
                *) echo -e "${RED}错误: 无法强制安装 jq，不支持的架构 $ARCH${PLAIN}"; exit 1 ;;
            esac

            # 直接下载官方编译好的文件 (使用 ghproxy 加速)
            wget -O /usr/bin/jq "https://ghproxy.net/https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-${jq_arch}" >/dev/null 2>&1
            chmod +x /usr/bin/jq
            
            echo -e "${GREEN}jq 强制安装完成${PLAIN}"
        else
            echo -e "${GREEN}jq 安装成功${PLAIN}"
        fi

        # [最终检查]
        if ! command -v jq &> /dev/null; then
            echo -e "${RED}错误：依赖 'jq' 彻底安装失败！脚本无法运行。${PLAIN}"
            exit 1
        fi
        echo -e ""
    fi

    # ==========================================
    # 2. 其他依赖 (nftables, cron)
    # ==========================================
    if [[ "$IS_OPENWRT" != "true" ]] && ! command -v nft &> /dev/null; then
        if [[ -f /etc/debian_version ]]; then
            apt-get install -y nftables >/dev/null 2>&1
        else
            yum install -y nftables >/dev/null 2>&1
        fi
        systemctl enable --now nftables >/dev/null 2>&1
    fi

    if [[ "$IS_OPENWRT" != "true" ]] && ! command -v crontab &> /dev/null; then
        if [[ -f /etc/debian_version ]]; then
            apt-get install -y cron >/dev/null 2>&1
        else
            yum install -y cronie >/dev/null 2>&1
        fi
        systemctl enable --now cron >/dev/null 2>&1
    fi

    # ==========================================
    # 3. sing-box 安装核心逻辑 (保持原样)
    # ==========================================
    if [[ ! -f "$SB_BIN" ]]; then
        echo -e "${YELLOW}正在准备安装 sing-box...${PLAIN}"
        echo -e ""  # [空行]
        
        # 1. 架构判断
        ARCH=$(uname -m)
        case $ARCH in
            x86_64) cputype="amd64" ;;
            aarch64) cputype="arm64" ;;
            *) echo -e "${RED}不支持的架构: $ARCH${PLAIN}"; exit 1 ;;
        esac
        [[ "$IS_OPENWRT" == "true" ]] && cputype="${cputype}-musl"
        
        # 2. 智能版本检测与策略选择
        echo -e "正在选择首次安装的核心版本..."
        echo -e ""  # [空行]
        
        if [[ "$IS_OPENWRT" == "true" ]]; then
            ONLINE_TAG="v1.14.10"
        else
            ONLINE_TAG=$(get_initial_sb_version) || exit 1
        fi
        
        if [[ -n "$ONLINE_TAG" ]]; then
            # 情况A: 成功获取到最新版本
            TAG="$ONLINE_TAG"
            echo -e "选定版本: ${GREEN}${TAG}${PLAIN}"
            echo -e ""  # [空行]
            echo -e "网络策略: ${GREEN}优先官方源${PLAIN}"
            echo -e ""  # [空行]
            USE_MIRROR_FIRST=false
        else
            # 非 Debian 系统获取最新版本失败时沿用保底版本
            TAG="v1.12.14" # 保底版本
            echo -e "${YELLOW}无法连接 GitHub API，切换至保底版本: ${TAG}${PLAIN}"
            echo -e ""  # [空行]
            echo -e "网络策略: ${YELLOW}优先镜像源${PLAIN}"
            echo -e ""  # [空行]
            USE_MIRROR_FIRST=true
        fi
        
        # 3. 定义下载地址
        VER_NO_V="${TAG#v}"
        FILENAME="sing-box-${VER_NO_V}-linux-${cputype}.tar.gz"
        URL_OFFICIAL="https://github.com/SagerNet/sing-box/releases/download/${TAG}/${FILENAME}"
        URL_MIRROR="https://gh-proxy.com/https://github.com/SagerNet/sing-box/releases/download/${TAG}/${FILENAME}"

        mkdir -p $WORKDIR
        DOWNLOAD_SUCCESS=0

        # 4. 执行下载
        if [[ "$USE_MIRROR_FIRST" == "true" ]]; then
            # === 策略B: 优先镜像 ===
            echo -e "正在下载..."
            echo -e ""  # [空行]
            wget -T 20 -t 2 -O sb.tar.gz "$URL_MIRROR"
            if [ $? -eq 0 ]; then
                DOWNLOAD_SUCCESS=1
            else
                echo -e "${YELLOW}镜像源失败，尝试官方源...${PLAIN}"
                wget -T 5 -t 1 -O sb.tar.gz "$URL_OFFICIAL"
                if [ $? -eq 0 ]; then DOWNLOAD_SUCCESS=1; fi
            fi
        else
            # === 策略A: 优先官方 ===
            echo -e "正在下载..."
            echo -e ""  # [空行]
            wget -T 10 -t 1 -O sb.tar.gz "$URL_OFFICIAL"
            if [ $? -eq 0 ]; then
                DOWNLOAD_SUCCESS=1
            else
                echo -e "${YELLOW}官方源超时，自动切换镜像源...${PLAIN}"
                wget -T 15 -t 2 -O sb.tar.gz "$URL_MIRROR"
                if [ $? -eq 0 ]; then DOWNLOAD_SUCCESS=1; fi
            fi
        fi

        if [ $DOWNLOAD_SUCCESS -eq 0 ]; then
            echo -e ""
            echo -e "${RED}下载失败！${PLAIN}"
            echo -e "请检查网络连接。如果是 IPv6 Only 机器，请确保 DNS 解析正常。"
            rm -f sb.tar.gz
            exit 1
        fi

        # 5. 解压安装
        echo -e "${GREEN}下载成功，正在安装...${PLAIN}"
        if ! tar -zxvf sb.tar.gz -C "$WORKDIR" >/dev/null 2>&1; then
            echo -e "${RED}解压失败，未安装 sing-box。${PLAIN}"
            rm -f sb.tar.gz
            exit 1
        fi
        
        # 智能查找解压后的目录
        EXTRACTED_DIR=$(tar -tf sb.tar.gz | head -1 | cut -f1 -d"/")
        if [[ -d "$WORKDIR/$EXTRACTED_DIR" && -f "$WORKDIR/$EXTRACTED_DIR/sing-box" ]]; then
            mv "$WORKDIR/$EXTRACTED_DIR/sing-box" "$SB_BIN"
        else
            echo -e "${RED}解压出错：找不到 sing-box 二进制文件${PLAIN}"
            rm -rf sb.tar.gz
            exit 1
        fi
        
        chmod +x "$SB_BIN"
        if ! "$SB_BIN" version >/dev/null 2>&1; then
            echo -e "${RED}所选 sing-box 核心无法在本机运行，安装已中止。${PLAIN}"
            rm -f "$SB_BIN" sb.tar.gz
            exit 1
        fi
        rm -rf sb.tar.gz $WORKDIR/sing-box-*
        rm -f $WORKDIR/geosite.db $WORKDIR/geoip.db
        
        # 写入 Service
        if [[ "$IS_OPENWRT" == "true" ]]; then
            install_openwrt_sb_service || return 1
        else
        cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Service
After=network.target
[Service]
User=root
WorkingDirectory=$WORKDIR
ExecStart=$SB_BIN run -c $CONFIG_FILE
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable sing-box >/dev/null 2>&1
        fi
        
        SB_FRESH_INSTALL=true
    fi
    if [[ "$IS_OPENWRT" == "true" && ! -e "/etc/init.d/$OPENWRT_SERVICE" ]]; then
        install_openwrt_sb_service || return 1
    fi
    
    # --- 配置文件检查 ---
    if [[ ! -f "$CONFIG_FILE" ]] || ! jq . "$CONFIG_FILE" >/dev/null 2>&1; then
        # [Bug10 Fix] sing-box v1.11+ 已弃用 type=block 出口，新规则用 action:reject 表示
        echo "{ \"log\": { \"level\": \"info\" }, \"inbounds\": [], \"outbounds\": [{\"type\":\"direct\",\"tag\":\"direct\"}], \"route\": {\"rules\": [], \"rule_set\": [], \"final\": \"direct\"} }" > $CONFIG_FILE
    else
        if [[ $(jq '.route' $CONFIG_FILE) == "null" ]]; then
             jq '. + {"route": {"rules": [], "rule_set": [], "final": "direct"}}' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        fi
        if [[ $(jq '.route.rule_set' $CONFIG_FILE) == "null" ]]; then
             jq '.route += {"rule_set": []}' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        fi
        # [Bug10 Fix] 自动把已有 rules 里 outbound==block 的项改成 action:reject，并删除 block 出口
        if jq -e '[.route.rules[]? | select(.outbound == "block")] | length > 0' $CONFIG_FILE >/dev/null 2>&1; then
            jq '.route.rules |= map(if .outbound == "block" then (. + {"action":"reject"} | del(.outbound)) else . end)' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        fi
        if [[ $(jq '[.outbounds[] | select(.tag == "block" or .type == "block")] | length' $CONFIG_FILE) -gt 0 ]]; then
            jq '.outbounds = [.outbounds[] | select(.tag != "block" and .type != "block")]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        fi
    fi
    
    # [Bug7 Fix] 自动迁移已有 config.json 中残留的旧 domain_strategy 字段到 domain_resolver（只保留一次）
    if jq -e '[.outbounds[] | select(.domain_strategy != null)] | length > 0' $CONFIG_FILE >/dev/null 2>&1; then
        jq '(.outbounds[] | select(.domain_strategy != null)) |= (. + {"domain_resolver": {"server": "local-dns", "strategy": .domain_strategy}} | del(.domain_strategy))' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    fi

    # [Bug1 Fix] 确保 dns.servers 中有 local-dns server（domain_resolver 需要）
    if [[ $(jq '[.dns.servers // [] | .[] | select(.tag == "local-dns")] | length' $CONFIG_FILE) -eq 0 ]]; then
        jq 'if .dns == null then . + {"dns": {"servers": []}} else . end | if .dns.servers == null then .dns.servers = [] else . end | .dns.servers += [{"type":"local","tag":"local-dns"}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    fi
    if [[ $(jq '[.outbounds[] | select(.tag == "ipv4-out")] | length' $CONFIG_FILE) -eq 0 ]]; then
          jq '.outbounds += [{"type":"direct","tag":"ipv4-out","domain_resolver":{"server":"local-dns","strategy":"ipv4_only"}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    fi
    if [[ $(jq '[.outbounds[] | select(.tag == "ipv6-out")] | length' $CONFIG_FILE) -eq 0 ]]; then
          jq '.outbounds += [{"type":"direct","tag":"ipv6-out","domain_resolver":{"server":"local-dns","strategy":"ipv6_only"}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    fi

    if [[ "$IS_OPENWRT" == "true" && -f "$WORKDIR/.manual_service_stop" ]]; then
        : # 用户在服务菜单中主动停止，不在返回主菜单时重新启动。
    elif ! systemctl is-active --quiet sing-box; then
        if ! systemctl start sing-box; then
            echo -e "${RED}sing-box 服务启动失败，请查看日志：${PLAIN}"
            journalctl -u sing-box -n 30 --no-pager
            return 1
        fi
        sleep 1
        if ! systemctl is-active --quiet sing-box; then
            echo -e "${RED}sing-box 服务启动后退出，请查看日志：${PLAIN}"
            journalctl -u sing-box -n 30 --no-pager
            return 1
        fi
    fi

    if [[ "$SB_FRESH_INSTALL" == "true" ]]; then
        echo -e ""
        echo -e "${GREEN}sing-box 安装完成，核心运行和服务状态正常！${PLAIN}"
        echo -e ""
    fi
    
    init_nftables
}

create_shortcut() {
    mkdir -p $WORKDIR
    current=$(readlink -f "${BASH_SOURCE[0]}")
    if [[ "$IS_OPENWRT" == "true" && ( -e "$SB_SHORTCUT" || -L "$SB_SHORTCUT" ) &&
          "$(readlink -f "$SB_SHORTCUT")" != "$current" ]]; then
        echo -e "${YELLOW}$SB_SHORTCUT 已被其他程序占用，未覆盖；仍可直接运行本脚本。${PLAIN}"
        return 0
    fi
    if [[ ! -f "$WORKDIR/.shortcut_fixed" ]]; then
        if [[ "$IS_OPENWRT" != "true" ]] && grep -q "alias sb=" ~/.bashrc; then
            sed -i '/alias sb=/d' ~/.bashrc
            unalias sb >/dev/null 2>&1
        fi
        if [[ "$current" != "$SB_SHORTCUT" ]]; then
            ln -sf "$current" "$SB_SHORTCUT"
            chmod +x "$SB_SHORTCUT"
        fi
        touch "$WORKDIR/.shortcut_fixed"
        NEED_RELOAD=true
    else
        if [[ "$(readlink -f "$SB_SHORTCUT")" != "$current" ]]; then
            ln -sf "$current" "$SB_SHORTCUT"
            chmod +x "$SB_SHORTCUT"
        fi
    fi
    # 清理此前 OpenWrt 版本创建的 sbn 软链；只删除指向本脚本的那条。
    if [[ "$IS_OPENWRT" == "true" && -L /usr/bin/sbn &&
          "$(readlink -f /usr/bin/sbn)" == "$current" ]]; then
        rm -f /usr/bin/sbn
    fi
}

get_random_port() {
    local port
    while true; do
        if command -v shuf &> /dev/null; then
            port=$(shuf -i 10000-65535 -n 1)
        else
            port=$(( $(od -An -N2 -i /dev/urandom | tr -d ' ') % 55536 + 10000 ))
        fi

        # 随机端口不能包含 2、4，也不能出现相邻的重复数字（如 11、55）。
        [[ "$port" == *2* || "$port" == *4* ]] && continue
        [[ "$port" =~ 00|11|22|33|44|55|66|77|88|99 ]] && continue

        echo "$port"
        return 0
    done
}

show_banner() {
    local v=$($SB_BIN version | head -n 1 | awk '{print $3}')
    if [[ $(systemctl is-active sing-box) == "active" ]]; then
        s="${GREEN}running${PLAIN}"
    else
        s="${RED}stopped${PLAIN}"
    fi
    echo -e "${GREEN}========= Sing-box Script ${SCRIPT_VERSION} By Shinyuz =========${PLAIN}"
    echo -e ""
    echo -e " sing-box: ${GREEN}${v}${PLAIN}"
    echo -e "" 
    echo -e " sing-box: ${s}"
    echo -e ""
    if [[ "$IS_OPENWRT" == "true" ]]; then
        echo -e " 独立实例: ${CYAN}$OPENWRT_SERVICE${PLAIN}（快捷命令 sb）"
        echo -e ""
    fi
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "" 
}

send_tg_msg() {
    if [[ -f "$TG_CONF" ]]; then
        source "$TG_CONF"
        if [[ -n "$TG_BOT_TOKEN" && -n "$TG_CHAT_ID" ]]; then
            curl -s -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" -d chat_id="${TG_CHAT_ID}" -d text="$1" >/dev/null 2>&1
        fi
    fi
}

ensure_block_chain() {
    if ! nft list table inet sb_block >/dev/null 2>&1; then
        nft add table inet sb_block
    fi
    if ! nft list chain inet sb_block input >/dev/null 2>&1; then
        nft add chain inet sb_block input { type filter hook input priority -300 \; }
    fi
}

is_manually_closed() {
    [[ -f "$WORKDIR/manual_block_$1.conf" ]]
}

sync_inbound_block() {
    local port=$1 limit total rx tx
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    ensure_block_chain || return 1
    if [[ -f "$WORKDIR/limit_${port}.conf" ]]; then
        limit=$(cat "$WORKDIR/limit_${port}.conf")
        if [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 0 )); then
            read -r rx tx <<< "$(get_quota_traffic "$port")"
            total=$((rx + tx))
            if (( total >= limit * 1024 * 1024 * 1024 )); then
                close_inbound_port_rules "$port"
                return
            fi
        fi
    fi
    if is_manually_closed "$port"; then
        close_inbound_port_rules "$port"
    else
        sb_nft_del_all sb_block input "tcp dport $port drop"
        sb_nft_del_all sb_block input "udp dport $port drop"
    fi
}

# 仅管理本脚本创建的 WAN 入站规则，不改动用户已有的防火墙条目。
sync_openwrt_firewall_ports() {
    [[ "$IS_OPENWRT" == "true" ]] || return 0
    command -v uci >/dev/null 2>&1 || { echo -e "${RED}缺少 uci，无法同步 WAN 端口规则。${PLAIN}"; return 1; }
    local port type listen proto section zone limit rx tx changed=false existing wan_found=false
    local -A wanted=()
    while IFS=$'\t' read -r port type listen; do
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        [[ "$listen" == "127.0.0.1" || "$listen" == "::1" ]] && continue
        [[ -f "$WORKDIR/manual_block_${port}.conf" ]] && continue
        if [[ -f "$WORKDIR/limit_${port}.conf" ]]; then
            limit=$(cat "$WORKDIR/limit_${port}.conf")
            if [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 0 )); then
                read -r rx tx <<< "$(get_quota_traffic "$port")"
                (( rx + tx >= limit * 1024 * 1024 * 1024 )) && continue
            fi
        fi
        case "$type" in
            hysteria2|tuic) proto=udp ;;
            shadowsocks|socks) proto='tcp udp' ;;
            *) proto=tcp ;;
        esac
        wanted["sbn_node_${port}"]="$proto"
    done < <(jq -r '.inbounds[]? | select(.listen_port != null) | [.listen_port, .type, (.listen // "")] | @tsv' "$CONFIG_FILE" 2>/dev/null)

    existing=$(uci -q show firewall | sed -n 's/^firewall\.\(sbn_node_[0-9]*\)=rule$/\1/p')
    if (( ${#wanted[@]} == 0 )) && [[ -z "$existing" ]]; then return 0; fi
    if [[ -n "$(uci changes firewall 2>/dev/null)" ]]; then
        echo -e "${YELLOW}防火墙存在尚未提交的其他修改；为避免合并提交，暂不自动同步 sing-box 端口。${PLAIN}"
        return 1
    fi
    while read -r zone; do
        [[ -n "$zone" && "$(uci -q get "firewall.${zone}.name")" == "wan" ]] && wan_found=true
    done < <(uci -q show firewall | sed -n 's/^firewall\.\([^=]*\)=zone$/\1/p')
    if (( ${#wanted[@]} > 0 )) && [[ "$wan_found" != "true" ]]; then
        echo -e "${YELLOW}未找到名为 wan 的防火墙区域；节点已创建，但 WAN 端口需手动放行。${PLAIN}"
        return 1
    fi

    while read -r section; do
        [[ -n "$section" ]] || continue
        [[ "$(uci -q get "firewall.${section}.name")" == "singbox-nodes port ${section#sbn_node_}" ]] || continue
        if [[ -z "${wanted[$section]+x}" ]]; then
            uci -q delete "firewall.$section" || return 1
            changed=true
        fi
    done <<< "$existing"

    for section in "${!wanted[@]}"; do
        port=${section#sbn_node_}
        proto=${wanted[$section]}
        if [[ -n "$(uci -q get "firewall.${section}" 2>/dev/null)" ]] &&
           [[ "$(uci -q get "firewall.${section}.name")" != "singbox-nodes port $port" ]]; then
            echo -e "${RED}防火墙条目 $section 已被其他配置占用，未覆盖。${PLAIN}"
            return 1
        fi
        if [[ "$(uci -q get "firewall.${section}.proto")" != "$proto" ]] ||
           [[ "$(uci -q get "firewall.${section}.dest_port")" != "$port" ]] ||
           [[ "$(uci -q get "firewall.${section}.src")" != "wan" ]] ||
           [[ "$(uci -q get "firewall.${section}.target")" != "ACCEPT" ]]; then
            uci set "firewall.$section=rule" || return 1
            uci set "firewall.${section}.name=singbox-nodes port $port" || return 1
            uci set "firewall.${section}.src=wan" || return 1
            uci set "firewall.${section}.proto=$proto" || return 1
            uci set "firewall.${section}.dest_port=$port" || return 1
            uci set "firewall.${section}.target=ACCEPT" || return 1
            changed=true
        fi
    done
    if [[ "$changed" == "true" ]]; then
        uci commit firewall && /etc/init.d/firewall reload || {
            echo -e "${RED}防火墙规则更新失败，请检查 fw4 日志。${PLAIN}"
            return 1
        }
    fi
}

close_inbound_port_rules() {
    local port=$1
    nft list chain inet sb_block input | grep -q "tcp dport $port drop" || nft add rule inet sb_block input tcp dport "$port" drop
    nft list chain inet sb_block input | grep -q "udp dport $port drop" || nft add rule inet sb_block input udp dport "$port" drop
}

close_inbound_port() {
    local idx=$1
    local port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    touch "$WORKDIR/manual_block_${port}.conf" || return 1
    sync_inbound_block "$port" || return 1
    sync_openwrt_firewall_ports || return 1
    ensure_monitor_timer
}

open_inbound_port() {
    local idx=$1
    local port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    rm -f "$WORKDIR/manual_block_${port}.conf" || return 1
    sync_inbound_block "$port"
    sync_openwrt_firewall_ports
}

init_nftables() {
    # 1. 建立基础表和链（如果不存在）
    if ! nft list table inet singbox_stats >/dev/null 2>&1; then
        nft add table inet singbox_stats
    fi
    if ! nft list chain inet singbox_stats input_counter >/dev/null 2>&1; then
        nft add chain inet singbox_stats input_counter { type filter hook input priority 0 \; }
    fi
    if ! nft list chain inet singbox_stats output_counter >/dev/null 2>&1; then
        nft add chain inet singbox_stats output_counter { type filter hook output priority 0 \; }
    fi

    # 2. 【核心修复】自动扫描当前配置文件中的所有节点端口并添加监控规则
    if [[ -f "$CONFIG_FILE" ]]; then
        # 提取所有入站端口
        local ports=$(jq -r '.inbounds[].listen_port' "$CONFIG_FILE" 2>/dev/null)
        
        if [[ -n "$ports" ]]; then
            for port in $ports; do
                # 确保端口是数字
                if [[ "$port" =~ ^[0-9]+$ ]]; then
                    # 检查入站规则是否存在，不存在则添加
                    if ! nft list chain inet singbox_stats input_counter | grep -E "tcp dport $port([^0-9]|$)" >/dev/null 2>&1; then
                        nft add rule inet singbox_stats input_counter tcp dport $port counter
                    fi
                    # 检查出站规则是否存在，不存在则添加
                    if ! nft list chain inet singbox_stats output_counter | grep -E "tcp sport $port([^0-9]|$)" >/dev/null 2>&1; then
                        nft add rule inet singbox_stats output_counter tcp sport $port counter
                    fi
                    # UDP 计数
                    if ! nft list chain inet singbox_stats input_counter | grep -E "udp dport $port([^0-9]|$)" >/dev/null 2>&1; then
                        nft add rule inet singbox_stats input_counter udp dport $port counter
                    fi
                    if ! nft list chain inet singbox_stats output_counter | grep -E "udp sport $port([^0-9]|$)" >/dev/null 2>&1; then
                        nft add rule inet singbox_stats output_counter udp sport $port counter
                    fi
                fi
            done
        fi
    fi
    # 旧版 Shadowsocks 关闭端口只写 nftables 规则；首次升级时将其转成持久标记。
    # 已达到流量限额的端口属于自动封禁，不转成手动关闭。
    if [[ -f "$CONFIG_FILE" && ! -f "$WORKDIR/.port_block_migration_done" ]]; then
        for port in $ports; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            if nft list chain inet sb_block input 2>/dev/null | grep -Eq "(tcp|udp) dport $port drop"; then
                local quota_reached=false limit rx tx
                if [[ -f "$WORKDIR/limit_${port}.conf" ]]; then
                    limit=$(cat "$WORKDIR/limit_${port}.conf")
                    if [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 0 )); then
                        read -r rx tx <<< "$(get_quota_traffic "$port")"
                        (( rx + tx >= limit * 1024 * 1024 * 1024 )) && quota_reached=true
                    fi
                fi
                [[ "$quota_reached" == "false" ]] && touch "$WORKDIR/manual_block_${port}.conf"
            fi
        done
        touch "$WORKDIR/.port_block_migration_done"
    fi
    # nftables 规则可能因系统重启丢失，按持久状态恢复手动关闭和流量限额。
    for port in $ports; do
        [[ "$port" =~ ^[0-9]+$ ]] && sync_inbound_block "$port"
    done
    sync_openwrt_firewall_ports
}

get_port_traffic() {
    local port=$1
    if ! nft list chain inet singbox_stats input_counter | grep -E "tcp dport $port([^0-9]|$)" >/dev/null 2>&1; then
        nft add rule inet singbox_stats input_counter tcp dport $port counter
    fi
    if ! nft list chain inet singbox_stats output_counter | grep -E "tcp sport $port([^0-9]|$)" >/dev/null 2>&1; then
        nft add rule inet singbox_stats output_counter tcp sport $port counter
    fi
    if ! nft list chain inet singbox_stats input_counter | grep -E "udp dport $port([^0-9]|$)" >/dev/null 2>&1; then
        nft add rule inet singbox_stats input_counter udp dport $port counter
    fi
    if ! nft list chain inet singbox_stats output_counter | grep -E "udp sport $port([^0-9]|$)" >/dev/null 2>&1; then
        nft add rule inet singbox_stats output_counter udp sport $port counter
    fi
    rx_tcp=$(nft list chain inet singbox_stats input_counter | LC_ALL=C awk -v p="$port" '$0 ~ "tcp dport " p "([^0-9]|$)" {for(i=1;i<=NF;i++) if($i=="bytes") sum+=$(i+1)} END {printf "%.0f\n", sum+0}')
    tx_tcp=$(nft list chain inet singbox_stats output_counter | LC_ALL=C awk -v p="$port" '$0 ~ "tcp sport " p "([^0-9]|$)" {for(i=1;i<=NF;i++) if($i=="bytes") sum+=$(i+1)} END {printf "%.0f\n", sum+0}')
    rx_udp=$(nft list chain inet singbox_stats input_counter | LC_ALL=C awk -v p="$port" '$0 ~ "udp dport " p "([^0-9]|$)" {for(i=1;i<=NF;i++) if($i=="bytes") sum+=$(i+1)} END {printf "%.0f\n", sum+0}')
    tx_udp=$(nft list chain inet singbox_stats output_counter | LC_ALL=C awk -v p="$port" '$0 ~ "udp sport " p "([^0-9]|$)" {for(i=1;i<=NF;i++) if($i=="bytes") sum+=$(i+1)} END {printf "%.0f\n", sum+0}')
    rx=$(( ${rx_tcp:-0} + ${rx_udp:-0} ))
    tx=$(( ${tx_tcp:-0} + ${tx_udp:-0} ))
    echo "${rx:-0} ${tx:-0}"
}

# 限额只统计上次自动重置后的流量；页面仍使用 get_port_traffic 显示累计值。
get_quota_traffic() {
    local port=$1 rx tx base_rx=0 base_tx=0 baseline_file
    baseline_file="$WORKDIR/quota_baseline_${port}.conf"
    read -r rx tx <<< "$(get_port_traffic "$port")"
    if [[ -f "$baseline_file" ]]; then
        read -r base_rx base_tx < "$baseline_file"
        [[ "$base_rx" =~ ^[0-9]+$ ]] || base_rx=0
        [[ "$base_tx" =~ ^[0-9]+$ ]] || base_tx=0
    fi
    # nftables 在系统重启或手动清零后会重新从 0 计数。
    if (( rx < base_rx || tx < base_tx )); then
        base_rx=0
        base_tx=0
        printf '0 0\n' > "$baseline_file"
    fi
    printf '%s %s\n' "$((rx - base_rx))" "$((tx - base_tx))"
}

format_bytes() {
    local b=$1
    if [[ $b -lt 1024 ]]; then
        echo "${b} B"
    elif [[ $b -lt 1048576 ]]; then
        echo "$((b/1024)) KB"
    elif [[ $b -lt 1073741824 ]]; then
        echo "$((b/1048576)) MB"
    else
        echo "$((b/1073741824)) GB"
    fi
}

get_visual_length() {
    local s=$1
    local c=$(echo -e "$s" | sed "s/\x1B\[[0-9;]*[a-zA-Z]//g")
    echo $(( ${#c} + ( $(echo -n "$c" | wc -c) - ${#c} ) / 2 ))
}

get_padding() {
    local length=$1
    if [[ -z "$length" || ! "$length" =~ ^[0-9]+$ ]]; then length=1; fi
    if [[ "$length" -lt 1 ]]; then length=1; fi
    printf "%${length}s" ""
}

ensure_monitor_timer() {
    # 使用 BASH_SOURCE 而非 $0，兼容通过 sb 软链调用。
    local self_path
    self_path=$(readlink -f "${BASH_SOURCE[0]}")
    if [[ "$IS_OPENWRT" == "true" ]]; then
        if [[ -e "/etc/init.d/$OPENWRT_MONITOR_SERVICE" && ! -f "$WORKDIR/.script_openwrt_monitor" ]]; then
            echo -e "${RED}已有其他 $OPENWRT_MONITOR_SERVICE 服务，未覆盖。${PLAIN}"
            return 1
        fi
        cat > "/etc/init.d/$OPENWRT_MONITOR_SERVICE" <<EOF
#!/bin/sh /etc/rc.common
START=96
STOP=04
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command /bin/bash "$self_path" monitor_loop
    procd_set_param respawn
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
        chmod 755 "/etc/init.d/$OPENWRT_MONITOR_SERVICE"
        touch "$WORKDIR/.script_openwrt_monitor"
        "/etc/init.d/$OPENWRT_MONITOR_SERVICE" enable && "/etc/init.d/$OPENWRT_MONITOR_SERVICE" restart
        return $?
    fi
    cat > "$MONITOR_SERVICE" <<EOF
[Unit]
Description=Singbox Traffic Monitor

[Service]
Type=oneshot
ExecStart=/bin/bash ${self_path} monitor
EOF

    cat > "$MONITOR_TIMER" <<EOF
[Unit]
Description=Singbox Traffic Monitor Timer

[Timer]
OnBootSec=10s
OnUnitActiveSec=10s
AccuracySec=1s
Unit=singbox-traffic.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now singbox-traffic.timer >/dev/null 2>&1
}

check_tag_exists() {
    local t=$1
    local exists=$(jq --arg t "$t" '[.inbounds[].tag, .outbounds[].tag] | index($t)' $CONFIG_FILE)
    if [[ "$exists" != "null" ]]; then
        return 0 
    else
        return 1 
    fi
}

rename_inbound_in_rules() {
    local old_tag=$1
    local new_tag=$2
    [[ -z "$old_tag" || -z "$new_tag" || "$old_tag" == "$new_tag" ]] && return 0
    jq --arg old "$old_tag" --arg new "$new_tag" '
        .route.rules |= map(
            if has("inbound") then
                .inbound |= map(if . == $old then $new else . end)
            else . end
        )' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
}

# [Bug1 Fix] 检查端口是否已被现有 inbound 占用
openwrt_redirect_uses_port() {
    [[ "$IS_OPENWRT" == "true" ]] || return 1
    local port=$1 section src enabled target spec token start end
    while read -r section; do
        [[ -n "$section" ]] || continue
        src=$(uci -q get "firewall.${section}.src")
        [[ -n "$src" && "$src" != "wan" ]] && continue
        enabled=$(uci -q get "firewall.${section}.enabled")
        [[ "$enabled" == "0" ]] && continue
        target=$(uci -q get "firewall.${section}.target")
        [[ "$target" == "SNAT" ]] && continue
        spec=$(uci -q get "firewall.${section}.src_dport")
        if [[ -z "$spec" ]]; then
            PORT_CONFLICT_REASON="现有 WAN 全端口映射"
            return 0
        fi
        spec=${spec//,/ }
        for token in $spec; do
            if [[ "$token" == "$port" ]]; then
                PORT_CONFLICT_REASON="现有 WAN 端口映射"
                return 0
            fi
            if [[ "$token" =~ ^([0-9]+)[-:]([0-9]+)$ ]]; then
                start=${BASH_REMATCH[1]}
                end=${BASH_REMATCH[2]}
                if (( port >= start && port <= end )); then
                    PORT_CONFLICT_REASON="现有 WAN 端口映射范围"
                    return 0
                fi
            fi
        done
    done < <(uci -q show firewall | sed -n 's/^firewall\.\([^=]*\)=redirect$/\1/p')
    return 1
}

openwrt_other_instance_uses_port() {
    [[ "$IS_OPENWRT" == "true" ]] || return 1
    local port=$1 hex file
    # 只读取现有 sing-box 配置和内核套接字；绝不修改另一实例。
    if [[ -r /etc/sing-box/config.json ]] &&
       jq -e --argjson p "$port" 'any(.inbounds[]?; .listen_port == $p)' /etc/sing-box/config.json >/dev/null 2>&1; then
        PORT_CONFLICT_REASON="现有 sing-box 实例"
        return 0
    fi
    printf -v hex '%04X' "$port"
    for file in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
        [[ -r "$file" ]] || continue
        if awk -v port_hex="$hex" 'NR > 1 {split($2, local_addr, ":"); if (toupper(local_addr[2]) == port_hex) exit 10}' "$file"; then
            :
        else
            PORT_CONFLICT_REASON="本机其他监听服务"
            return 0
        fi
    done
    return 1
}

check_port_exists() {
    local p=$1
    PORT_CONFLICT_REASON=""
    [[ -z "$p" || ! "$p" =~ ^[0-9]+$ ]] && return 1
    local exists=$(jq --argjson p "$p" '[.inbounds[].listen_port] | index($p)' $CONFIG_FILE 2>/dev/null)
    if [[ "$exists" != "null" && -n "$exists" ]]; then
        PORT_CONFLICT_REASON="其他节点"
        return 0
    fi
    openwrt_redirect_uses_port "$p" && return 0
    openwrt_other_instance_uses_port "$p" && return 0
    return 1
}

# [Bug3 Fix] 迁移端口相关的限额/限速/nftables/cron/tc 资源（改端口时用）
migrate_port_resources() {
    local old_port=$1
    local new_port=$2
    [[ -z "$old_port" || -z "$new_port" || "$old_port" == "$new_port" ]] && return 0

    # 1. 迁移流量限额/限速配置文件
    [[ -f "$WORKDIR/limit_${old_port}.conf" ]] && mv "$WORKDIR/limit_${old_port}.conf" "$WORKDIR/limit_${new_port}.conf"
    [[ -f "$WORKDIR/limit_rate_${old_port}.conf" ]] && mv "$WORKDIR/limit_rate_${old_port}.conf" "$WORKDIR/limit_rate_${new_port}.conf"
    [[ -f "$WORKDIR/manual_block_${old_port}.conf" ]] && mv "$WORKDIR/manual_block_${old_port}.conf" "$WORKDIR/manual_block_${new_port}.conf"
    [[ -f "$WORKDIR/quota_baseline_${old_port}.conf" ]] && mv "$WORKDIR/quota_baseline_${old_port}.conf" "$WORKDIR/quota_baseline_${new_port}.conf"

    # 2. 清理旧端口的 nftables 计数器（新端口会在 init_nftables 时自动补上）
    if nft list table inet singbox_stats >/dev/null 2>&1; then
        while nft -a list chain inet singbox_stats input_counter 2>/dev/null | grep -qE "dport $old_port"; do
            local h=$(nft -a list chain inet singbox_stats input_counter 2>/dev/null | grep -E "dport $old_port" | head -n 1 | awk '{print $NF}')
            [[ -z "$h" ]] && break
            nft delete rule inet singbox_stats input_counter handle $h 2>/dev/null || break
        done
        while nft -a list chain inet singbox_stats output_counter 2>/dev/null | grep -qE "sport $old_port"; do
            local h=$(nft -a list chain inet singbox_stats output_counter 2>/dev/null | grep -E "sport $old_port" | head -n 1 | awk '{print $NF}')
            [[ -z "$h" ]] && break
            nft delete rule inet singbox_stats output_counter handle $h 2>/dev/null || break
        done
    fi

    # 3. 清理旧端口的 sb_block 封禁规则
    if nft list table inet sb_block >/dev/null 2>&1; then
        while nft -a list chain inet sb_block input 2>/dev/null | grep -qE "dport $old_port drop"; do
            local h=$(nft -a list chain inet sb_block input 2>/dev/null | grep -E "dport $old_port drop" | head -n 1 | awk '{print $NF}')
            [[ -z "$h" ]] && break
            nft delete rule inet sb_block input handle $h 2>/dev/null || break
        done
    fi

    # 4. 迁移 cron 自动重置任务（把老端口引用替换为新端口）
    if command -v crontab &> /dev/null; then
        crontab -l 2>/dev/null | sed "s|reset_port_exec $old_port |reset_port_exec $new_port |g; s|# reset_${old_port}$|# reset_${new_port}|g" | crontab - 2>/dev/null
    fi

    # 5. 清理 tc 限速（新端口下次用户自己重新设置）
    local dev=$(ip route 2>/dev/null | grep default | head -n1 | awk '{print $5}')
    if [[ "$IS_OPENWRT" != "true" && -n "$dev" ]]; then
        tc filter del dev $dev parent 1:0 protocol ip prio 1 u32 match ip sport $old_port 0xffff >/dev/null 2>&1
        tc class del dev $dev parent 1:1 classid 1:$(printf "%x" $old_port) >/dev/null 2>&1
    fi
}

# [Bug3 Fix] 改端口前的通用校验：验证端口格式 + 冲突检查
# 用法: validate_new_port "新端口" "当前端口"
# 返回 0 表示校验通过，返回 1 表示校验失败（已打印错误信息）
validate_new_port() {
    local new_p=$1
    local cur_p=$2
    if [[ ! "$new_p" =~ ^[0-9]+$ ]] || [[ "$new_p" -lt 1 ]] || [[ "$new_p" -gt 65535 ]]; then
        echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
        return 1
    fi
    if [[ "$new_p" != "$cur_p" ]] && check_port_exists "$new_p"; then
        echo -e "${RED}错误：端口 $new_p 已被${PORT_CONFLICT_REASON}占用${PLAIN}"
        return 1
    fi
    return 0
}

# [Bug5 Fix] 改备注前的通用校验：检查新 tag 是否与其他节点冲突
# 用法: validate_new_tag "新tag" "旧tag"
# 返回 0 通过，1 失败
validate_new_tag() {
    local new_t=$1
    local old_t=$2
    if [[ "$new_t" != "$old_t" ]] && check_tag_exists "$new_t"; then
        echo -e "${RED}错误：备注 '$new_t' 已存在${PLAIN}"
        return 1
    fi
    return 0
}

update_sb_core() {
    echo -e "${CYAN}>>> 开始检查 sing-box 核心版本...${PLAIN}"
    echo -e "" # 空一行

    local arch cputype tag current_ver confirm ver_no_v filename url_official url_mirror
    local update_dir candidate backup_dir backup_bin was_active=false new_bin
    arch=$(uname -m)
    case "$arch" in
        x86_64) cputype="amd64" ;;
        aarch64) cputype="arm64" ;;
        *) echo -e "${RED}错误：不支持的系统架构 ($arch)${PLAIN}"; return 1 ;;
    esac
    [[ "$IS_OPENWRT" == "true" ]] && cputype="${cputype}-musl"

    tag=$(get_latest_version)
    if [[ -z "$tag" ]]; then
        echo -e "${RED}错误：无法获取最新版本信息，请检查网络或稍后再试。${PLAIN}"
        return 1
    fi

    current_ver=$("$SB_BIN" version | head -n 1 | awk '{print $3}')
    echo -e "当前版本: ${YELLOW}${current_ver}${PLAIN}"
    echo -e "" # 空一行
    echo -e "最新版本: ${GREEN}${tag}${PLAIN}"
    echo -e "" # 空一行

    read -p "是否确认更新? (y/n): " confirm
    echo -e "" # 空一行
    if [[ "$confirm" != "y" ]]; then
        echo -e "${YELLOW}已取消${PLAIN}"
        return
    fi

    # 下载和检查新核心时不停止旧服务，避免网络故障中断当前节点。
    ver_no_v="${tag#v}"
    filename="sing-box-${ver_no_v}-linux-${cputype}.tar.gz"
    url_official="https://github.com/SagerNet/sing-box/releases/download/${tag}/${filename}"
    url_mirror="https://gh-proxy.com/https://github.com/SagerNet/sing-box/releases/download/${tag}/${filename}"
    update_dir=$(mktemp -d "$WORKDIR/.core-update.XXXXXX") || return 1

    echo -e "${CYAN}正在下载...${PLAIN}"
    echo -e "" # 空一行
    if ! wget -T 5 -t 1 -O "$update_dir/sb.tar.gz" "$url_official" >/dev/null 2>&1; then
        echo -e "${YELLOW}官方源失败，尝试镜像源...${PLAIN}"
        echo -e ""
        if ! wget -T 15 -t 2 -O "$update_dir/sb.tar.gz" "$url_mirror"; then
            echo -e "${RED}下载失败，旧核心和服务未受影响。${PLAIN}"
            rm -rf -- "$update_dir"
            return 1
        fi
    fi
    if ! tar -xzf "$update_dir/sb.tar.gz" -C "$update_dir"; then
        echo -e "${RED}解压失败，旧核心和服务未受影响。${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi
    candidate="$update_dir/sing-box-${ver_no_v}-linux-${cputype}/sing-box"
    if [[ ! -f "$candidate" ]]; then
        echo -e "${RED}压缩包中找不到预期的核心文件，旧服务未受影响。${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi
    chmod +x "$candidate"
    if ! "$candidate" version >/dev/null 2>&1; then
        echo -e "${RED}新核心无法在本机运行，旧服务未受影响。${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi
    if ! (cd "$WORKDIR" && "$candidate" check -c "$CONFIG_FILE"); then
        echo -e "${RED}当前配置与新核心不兼容，旧服务未受影响。${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi

    # 保留旧核心和配置的持久备份；更新不修改配置，回滚时只恢复核心。
    backup_dir="$WORKDIR/core-backups/$(date +%Y%m%d-%H%M%S)-$$"
    if ! install -d -m 700 "$WORKDIR/core-backups" || ! mkdir -m 700 "$backup_dir" || ! cp -p "$SB_BIN" "$backup_dir/sing-box" || ! cp -p "$CONFIG_FILE" "$backup_dir/config.json"; then
        echo -e "${RED}备份失败，旧核心和服务未受影响。${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi
    backup_bin="$backup_dir/sing-box"
    if systemctl is-active --quiet sing-box; then was_active=true; fi
    if [[ "$was_active" == "true" ]] && ! systemctl stop sing-box; then
        echo -e "${RED}无法停止旧服务，取消更新。备份位于: $backup_dir${PLAIN}"
        rm -rf -- "$update_dir"
        return 1
    fi

    new_bin="$WORKDIR/.sing-box.new.$$"
    if ! cp -p "$candidate" "$new_bin" || ! mv -f "$new_bin" "$SB_BIN"; then
        echo -e "${RED}替换核心失败，正在恢复旧版本...${PLAIN}"
        rm -f "$new_bin"
        if cp -p "$backup_bin" "$new_bin" && mv -f "$new_bin" "$SB_BIN"; then
            if [[ "$was_active" == "true" ]] && ! systemctl start sing-box; then
                echo -e "${RED}旧核心已恢复，但服务未启动，请检查日志。${PLAIN}"
                journalctl -u sing-box -n 30 --no-pager
            fi
        else
            echo -e "${RED}自动恢复旧核心失败！请使用备份手动恢复：$backup_dir${PLAIN}"
        fi
        rm -rf -- "$update_dir"
        return 1
    fi

    if [[ "$was_active" == "true" ]]; then
        local start_ok=true
        if ! systemctl start sing-box; then
            echo -e "${RED}新核心启动失败，正在回滚...${PLAIN}"
            start_ok=false
        else
            sleep 2
        fi
        if [[ "$start_ok" != "true" ]] || ! systemctl is-active --quiet sing-box; then
            journalctl -u sing-box -n 20 --no-pager
            systemctl stop sing-box >/dev/null 2>&1
            if cp -p "$backup_bin" "$new_bin" && mv -f "$new_bin" "$SB_BIN"; then
                if systemctl start sing-box && systemctl is-active --quiet sing-box; then
                    echo -e "${YELLOW}已恢复旧核心和服务。备份位于: $backup_dir${PLAIN}"
                else
                    echo -e "${RED}旧核心已恢复，但服务仍未启动！请检查日志：$backup_dir${PLAIN}"
                    journalctl -u sing-box -n 30 --no-pager
                fi
            else
                echo -e "${RED}自动恢复旧核心失败！请使用备份手动恢复：$backup_dir${PLAIN}"
            fi
            rm -rf -- "$update_dir"
            return 1
        fi
    fi

    rm -rf -- "$update_dir"
    echo -e "${GREEN}核心更新成功。旧核心与配置备份: $backup_dir${PLAIN}"
    echo -e "" # 空一行
    if [[ "$was_active" != "true" ]]; then
        echo -e "${YELLOW}服务原本未运行，更新后保持停止；未进行在线启动验证。${PLAIN}"
        echo -e ""
    fi
    read -n 1 -s -r -p "按任意键返回..."
    echo -e ""
    echo -e ""
    menu
}

install_caddy() {
    if [[ "$IS_OPENWRT" == "true" ]]; then
        echo -e "${RED}OpenWrt 模式不支持 Caddy 节点。${PLAIN}"
        return 1
    fi
    # --- 内部函数：获取最新版本 ---
    get_latest_caddy_ver() {
        wget -qO- -T 3 -t 1 "https://api.github.com/repos/caddyserver/caddy/releases/latest" | grep "tag_name" | head -n 1 | awk -F ":" '{print $2}' | sed 's/\"//g;s/,//g;s/ //g'
    }

    if ! command -v caddy &> /dev/null; then
        echo -e "正在检查 Caddy... 未安装"
        echo -e ""
        
        # 1. 版本获取逻辑
        echo -e "正在检测 Caddy 最新版本..."
        CADDY_TAG=$(get_latest_caddy_ver)
        
        # 【修复排版】这里增加空行
        echo -e "" 

        if [[ -z "$CADDY_TAG" ]]; then
            CADDY_TAG="v2.10.2" # 默认保底版本
            echo -e "${YELLOW}无法连接 GitHub API，使用保底版本: ${CADDY_TAG}${PLAIN}"
        else
            echo -e "检测到最新版本: ${GREEN}${CADDY_TAG}${PLAIN}"
        fi
        
        CADDY_VER_NO_V="${CADDY_TAG#v}"

        # 2. 架构判断 (ARM/AMD 适配)
        ARCH=$(uname -m)
        case $ARCH in
            x86_64) caddy_arch="amd64" ;;
            aarch64) caddy_arch="arm64" ;;
            *) echo -e "${RED}不支持的架构用于 Caddy: $ARCH${PLAIN}"; return ;;
        esac

        # 【修复排版】这里增加空行
        echo -e "" 

        # 3. 定义 双源下载链接
        URL_OFFICIAL="https://github.com/caddyserver/caddy/releases/download/${CADDY_TAG}/caddy_${CADDY_VER_NO_V}_linux_${caddy_arch}.tar.gz"
        URL_MIRROR="https://gh-proxy.com/https://github.com/caddyserver/caddy/releases/download/${CADDY_TAG}/caddy_${CADDY_VER_NO_V}_linux_${caddy_arch}.tar.gz"

        # 【核心修复】创建下载目录 (之前漏了这行导致报错)
        mkdir -p "$WORKDIR/tmp_caddy"

        echo -e "正在下载 Caddy (${CADDY_TAG} - ${caddy_arch})..."
        echo -e ""

        # 4. 下载逻辑
        DOWNLOAD_SUCCESS=0
        
        # 尝试官方源
        wget -T 5 -t 1 -O "$WORKDIR/tmp_caddy/caddy.tar.gz" "$URL_OFFICIAL" >/dev/null 2>&1
        if [ $? -eq 0 ]; then
            echo -e "${GREEN}官方源下载成功${PLAIN}"
            DOWNLOAD_SUCCESS=1
        else
            echo -e "${YELLOW}官方源连接失败，切换镜像源...${PLAIN}"
            echo -e ""
            # 尝试镜像源
            wget -T 20 -t 2 -O "$WORKDIR/tmp_caddy/caddy.tar.gz" "$URL_MIRROR"
            if [ $? -eq 0 ]; then
                echo -e "${GREEN}镜像源下载成功${PLAIN}"
                DOWNLOAD_SUCCESS=1
            fi
        fi

        if [ $DOWNLOAD_SUCCESS -eq 0 ]; then
             echo -e ""
             echo -e "${RED}Caddy 下载彻底失败！${PLAIN}"
             rm -rf "$WORKDIR/tmp_caddy"
             return
        fi

        # 5. 解压安装
        tar -zxvf "$WORKDIR/tmp_caddy/caddy.tar.gz" -C "$WORKDIR/tmp_caddy" >/dev/null 2>&1
        mv "$WORKDIR/tmp_caddy/caddy" "$CADDY_BIN"
        chmod +x "$CADDY_BIN"
        rm -rf "$WORKDIR/tmp_caddy"
        
        # 6. Systemd 配置
        cat > /etc/systemd/system/caddy.service <<EOF
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target
[Service]
Type=notify
User=root
Group=root
ExecStart=$CADDY_BIN run --environ --config $CADDY_FILE
ExecReload=$CADDY_BIN reload --config $CADDY_FILE
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE
[Install]
WantedBy=multi-user.target
EOF
        mkdir -p /etc/caddy
        systemctl daemon-reload
        systemctl enable caddy >/dev/null 2>&1

        # 【修复排版】这里增加空行
        echo -e ""
        echo -e "安装 Caddy 成功"
        echo -e ""
    else
        echo -e "正在检查 Caddy... 已安装"
        echo -e ""
    fi
}

# =========================================================
# 1. 添加配置 (Inbound)
# =========================================================

add_config() {
    echo -e "${CYAN}------------ 添加配置 (Add Config) ------------${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} Shadowsocks"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} VLESS-REALITY"
    echo -e ""
    [[ "$IS_OPENWRT" != "true" ]] && echo -e " ${GREEN}3.${PLAIN} VLESS-WS-TLS"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} Hysteria2"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} Tuic-V5"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} Trojan"
    echo -e ""
    echo -e " ${GREEN}7.${PLAIN} AnyTLS"
    echo -e ""
    echo -e " ${GREEN}8.${PLAIN} Socks5"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回上一页"
    echo -e ""
    read -p " 请选择协议[0-8]: " type_choice
    echo -e ""
    case "$type_choice" in
        1) add_ss ;;
        2) add_vless ;;
        3) if [[ "$IS_OPENWRT" == "true" ]]; then echo -e "${RED}OpenWrt 模式不提供 Caddy 节点。${PLAIN}"; add_config; else add_vless_ws_tls; fi ;;
        4) add_hy2 ;;
        5) add_tuic ;;
        6) add_trojan ;;
        7) add_anytls ;;
        8) add_socks ;;
        0) 
           if [[ "$FROM_MODIFY" == "true" ]]; then
               modify_config
           else
               menu
           fi 
           ;;
        *) 
           echo -e "${RED}无效选择${PLAIN}"
           add_config 
           ;;
    esac
}

add_ss() {
    echo -e "${CYAN}>>> 配置 Shadowsocks ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(回车随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    echo -e ""
    while true; do
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="Shadowsocks-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    while true; do
        echo -e "请选择加密方式:"
        echo -e ""
        echo -e " ${GREEN}1.${PLAIN} aes-128-gcm"
        echo -e ""
        echo -e " ${GREEN}2.${PLAIN} aes-256-gcm"
        echo -e ""
        echo -e " ${GREEN}3.${PLAIN} chacha20-ietf-poly1305"
        echo -e ""
        echo -e " ${GREEN}4.${PLAIN} xchacha20-ietf-poly1305"
        echo -e ""
        echo -e " ${GREEN}5.${PLAIN} 2022-blake3-aes-128-gcm"
        echo -e ""
        echo -e " ${GREEN}6.${PLAIN} 2022-blake3-aes-256-gcm"
        echo -e ""
        echo -e " ${GREEN}7.${PLAIN} 2022-blake3-chacha20-poly1305"
        echo -e ""
        echo -e " ${GREEN}0.${PLAIN} 返回"
        echo -e ""
        read -p "请选择[0-7]: " m_opt
        echo -e ""
        if [[ -z "$m_opt" ]]; then continue; fi
        if [[ "$m_opt" == "0" ]]; then add_config; return; fi
        is_2022=false
        k_len=0
        case "$m_opt" in
            1) method="aes-128-gcm"; break ;; 
            2) method="aes-256-gcm"; break ;;
            3) method="chacha20-ietf-poly1305"; break ;; 
            4) method="xchacha20-ietf-poly1305"; break ;;
            5) method="2022-blake3-aes-128-gcm"; k_len=16; is_2022=true; break ;;
            6) method="2022-blake3-aes-256-gcm"; k_len=32; is_2022=true; break ;;
            7) method="2022-blake3-chacha20-poly1305"; k_len=32; is_2022=true; break ;;
            *) continue;; 
        esac
        break
    done
    if [[ "$is_2022" == "true" ]]; then 
        password=$($SB_BIN generate rand --base64 $k_len)
    else 
        password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
    fi
    jq --argjson p "$port" --arg pwd "$password" --arg tag "$name" --arg m "$method" \
        '.inbounds += [{"type":"shadowsocks","tag":$tag,"listen":"::","listen_port":$p,"method":$m,"password":$pwd}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    ss_base=$(echo -n "${method}:${password}" | base64 -w 0)
    ss_link="ss://${ss_base}@${server_ip}:${port}#${name}"
    if apply_config; then show_ss_info_display "$server_ip" "$port" "$password" "$method" "$name" "$ss_link"; fi
}

show_ss_info_display() {
    echo -e "${PLAIN}-------------- Shadowsocks-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "shadowsocks"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "加密 (encryption)" "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_vless() {
    echo -e "${CYAN}>>> 配置 VLESS-REALITY ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(回车随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="VLESS-REALITY-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    # Bash 内置 RANDOM 已提供随机值（OpenWrt 的 date 不保证支持 %N）。
    domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
    random_sni=${domains[$RANDOM % ${#domains[@]}]}
    read -p "请输入SNI(回车随机 ${random_sni}): " sni
    echo -e ""
    if [[ -z "$sni" ]]; then sni="$random_sni"; fi
    uuid=$($SB_BIN generate uuid)
    kp=$($SB_BIN generate reality-keypair)
    pk=$(echo "$kp" | grep "Private" | awk -F: '{print $2}' | tr -d ' ')
    pub=$(echo "$kp" | grep "Public" | awk -F: '{print $2}' | tr -d ' ')
    sid=$($SB_BIN generate rand --hex 8)
    touch $PK_FILE
    sed -i "/^$name:/d" $PK_FILE
    echo "${name}:${pub}" >> $PK_FILE
    jq --argjson p "$port" --arg u "$uuid" --arg n "$name" --arg sn "$sni" --arg pk "$pk" --arg sid "$sid" \
        '.inbounds += [{"type":"vless","tag":$n,"listen":"::","listen_port":$p,"users":[{"uuid":$u,"name":$n,"flow":"xtls-rprx-vision"}],"tls":{"enabled":true,"server_name":$sn,"reality":{"enabled":true,"handshake":{"server":$sn,"server_port":443},"private_key":$pk,"short_id":[$sid]}}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="vless://${uuid}@${server_ip}:${port}?encryption=none&security=reality&flow=xtls-rprx-vision&type=tcp&sni=${sni}&pbk=${pub}&fp=chrome&sid=${sid}#${name}"
    if apply_config; then show_vless_info_display "$server_ip" "$port" "$uuid" "$sni" "$pub" "$sid" "$name" "$link"; fi
}

show_vless_info_display() {
    echo -e "${PLAIN}-------------- VLESS-REALITY-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "vless-reality"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "用户ID (id)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "流控 (flow)" "xtls-rprx-vision"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "传输 (TLS)" "reality"
    echo -e ""
    printf " %-22s = ${PLAIN}%s${PLAIN}\n" "SNI (ServerName)"    "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "公钥 (PublicKey)"     "$5"
    echo -e ""
    printf " %-22s = ${PLAIN}%s${PLAIN}\n" "ShortId"              "$6"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)"           "$7"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$8${PLAIN}"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

# --- VLESS-WS-TLS (Caddy) ---
add_vless_ws_tls() {
    echo -e "${CYAN}>>> 配置 VLESS-WS-TLS${PLAIN}"
    echo -e ""
    while true; do
        read -p "请输入域名: " domain
        echo -e ""
        if [[ -z "$domain" ]]; then
            echo -e "${RED}错误：域名不能为空${PLAIN}"
            echo -e ""
            continue
        fi
        # [Bug3 Fix] 同一域名不允许重复添加
        if [[ -f "$CADDY_SITES_DIR/${domain}.caddy" ]]; then
            echo -e "${RED}错误：域名 '$domain' 已被添加过，请换一个${PLAIN}"
            echo -e ""
            continue
        fi
        break
    done
    install_caddy
    # [Bug3 Fix] 确保随机生成的内部端口不冲突
    local_port=$(get_random_port)
    while check_port_exists "$local_port"; do
        local_port=$(get_random_port)
    done
    uuid=$($SB_BIN generate uuid)
    rand_str=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 40)
    ws_path="/${rand_str}"

    # [Bug3 Fix] 不再硬编码 tag，允许自定义并校验唯一
    while true; do
        read -p "请输入备注(回车默认 VLESS-WS-TLS-<域名>): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then
            name="VLESS-WS-TLS-${domain}"
        else
            name="${input_name}-${domain}"
        fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done

    jq --argjson p "$local_port" --arg u "$uuid" --arg n "$name" --arg path "$ws_path" \
        '.inbounds += [{"type":"vless","tag":$n,"listen":"127.0.0.1","listen_port":$p,"users":[{"uuid":$u,"name":$n}],"transport":{"type":"ws","path":$path}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE

    # [Bug2 Fix] 每个域名写成独立的 site 文件，由主 Caddyfile import，避免覆盖已有配置
    mkdir -p "$CADDY_SITES_DIR"
    cat > "$CADDY_SITES_DIR/${domain}.caddy" <<EOF
$domain {
    reverse_proxy 127.0.0.1:$local_port
}
EOF
    # 确保主 Caddyfile 里有 import 指令
    mkdir -p /etc/caddy
    if [[ ! -f "$CADDY_FILE" ]] || ! grep -q "import ${CADDY_SITES_DIR}/" "$CADDY_FILE" 2>/dev/null; then
        echo "import ${CADDY_SITES_DIR}/*.caddy" > "$CADDY_FILE"
    fi
    systemctl restart caddy >/dev/null 2>&1
    link="vless://${uuid}@${domain}:443?encryption=none&security=tls&type=ws&host=${domain}&sni=${domain}&fp=chrome&path=${ws_path}#${name}"
    if apply_config; then
        show_vless_ws_info_display "$domain" "443" "$uuid" "$ws_path" "$name" "$link"
    fi
}

show_vless_ws_info_display() {
    echo -e "${PLAIN}-------------- VLESS-WS-TLS.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "vless"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "用户ID (uuid)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "传输 (transport)" "ws"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "路径 (path)" "$4"
    echo -e ""
    printf " %-26s = ${PLAIN}%s${PLAIN}\n" "伪装域名 (host)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "安全 (security)" "tls"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "注意！这是真实证书，客户端【不需要】开启“跳过证书验证”。"
    echo -e ""
    echo -e "若直连不通，请检查域名解析是否生效，或 Caddy 服务状态。"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_hy2() {
    echo -e "${CYAN}>>> 配置 Hysteria2 ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(默认随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="Hysteria2-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
    k="$WORKDIR/hy2_$port.key"
    c="$WORKDIR/hy2_$port.crt"
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=bing.com" >/dev/null 2>&1
    jq --argjson p "$port" --arg pwd "$password" --arg tag "$name" --arg k "$k" --arg c "$c" \
        '.inbounds += [{"type":"hysteria2","tag":$tag,"listen":"::","listen_port":$p,"users":[{"password":$pwd,"name":$tag}],"tls":{"enabled":true,"certificate_path":$c,"key_path":$k}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="hysteria2://${password}@${server_ip}:${port}?alpn=h3&insecure=1#${name}"
    if apply_config; then show_hy2_info_display "$server_ip" "$port" "$password" "$name" "$link"; fi
}

show_hy2_info_display() {
    echo -e "${PLAIN}-------------- Hysteria2-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "hysteria2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "传输 (TLS)" "tls"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$4"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$5${PLAIN}"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_tuic() {
    echo -e "${CYAN}>>> 配置 Tuic-V5 ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(默认随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="Tuic-V5-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    uuid=$($SB_BIN generate uuid)
    password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
    k="$WORKDIR/tuic_${port}.key"
    c="$WORKDIR/tuic_${port}.crt"
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=bing.com" >/dev/null 2>&1
    jq --argjson p "$port" --arg u "$uuid" --arg pwd "$password" --arg n "$name" --arg k "$k" --arg c "$c" \
        '.inbounds += [{"type":"tuic","tag":$n,"listen":"::","listen_port":$p,"users":[{"uuid":$u,"password":$pwd,"name":$n}],"congestion_control":"bbr","tls":{"enabled":true,"certificate_path":$c,"key_path":$k,"alpn":["h3"]}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="tuic://${uuid}:${password}@${server_ip}:${port}?congestion_control=bbr&alpn=h3&sni=bing.com&allow_insecure=1#${name}"
    if apply_config; then show_tuic_info_display "$server_ip" "$port" "$uuid" "$password" "$name" "$link"; fi
}

show_tuic_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        uuid=$(jq -r ".inbounds[$idx].users[0].uuid" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        link="tuic://${uuid}:${password}@${server_ip}:${port}?congestion_control=bbr&alpn=h3&sni=bing.com&allow_insecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_tuic_info_display "$server_ip" "$port" "$uuid" "$password" "$name" "$link"
    fi
}

show_tuic_info_display() {
    echo -e "${PLAIN}-------------- Tuic-V5-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "tuic"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-22s = ${PLAIN}%s${PLAIN}\n" "UUID" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "安全 (security)" "tls"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "注意！有些客户端如(V2rayN 等)导入链接后需要手动把“跳过证书验证(allowInsecure)”设置为 true"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_trojan() {
    echo -e "${CYAN}>>> 配置 Trojan ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(默认随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="Trojan-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
    # Bash 内置 RANDOM 已提供随机值（OpenWrt 的 date 不保证支持 %N）。
    domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
    random_sni=${domains[$RANDOM % ${#domains[@]}]}
    read -p "请输入SNI(回车随机 ${random_sni}): " sni
    echo -e ""
    if [[ -z "$sni" ]]; then sni="$random_sni"; fi
    k="$WORKDIR/trojan_${port}.key"
    c="$WORKDIR/trojan_${port}.crt"
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=${sni}" >/dev/null 2>&1
    jq --argjson p "$port" --arg pwd "$password" --arg n "$name" --arg k "$k" --arg c "$c" --arg sn "$sni" \
        '.inbounds += [{"type":"trojan","tag":$n,"listen":"::","listen_port":$p,"users":[{"password":$pwd,"name":$n}],"tls":{"enabled":true,"server_name":$sn,"certificate_path":$c,"key_path":$k}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="trojan://${password}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1#${name}"
    if apply_config; then show_trojan_info_display "$server_ip" "$port" "$password" "$sni" "$name" "$link"; fi
}

show_trojan_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        sni=$(jq -r ".inbounds[$idx].tls.server_name" $CONFIG_FILE)
        link="trojan://${password}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_trojan_info_display "$server_ip" "$port" "$password" "$sni" "$name" "$link"
    fi
}

show_trojan_info_display() {
    echo -e "${PLAIN}-------------- Trojan-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "trojan"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "安全 (security)" "tls"
    echo -e ""
    printf " %-22s = ${PLAIN}%s${PLAIN}\n" "SNI (ServerName)" "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "注意！有些客户端如(V2rayN 等)导入链接后需要手动把“跳过证书验证(allowInsecure)”设置为 true"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_anytls() {
    echo -e "${CYAN}>>> 配置 AnyTLS ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(默认随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="AnyTLS-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
    # Bash 内置 RANDOM 已提供随机值（OpenWrt 的 date 不保证支持 %N）。
    domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
    random_sni=${domains[$RANDOM % ${#domains[@]}]}
    read -p "请输入SNI(回车随机 ${random_sni}): " sni
    echo -e ""
    if [[ -z "$sni" ]]; then sni="$random_sni"; fi
    k="$WORKDIR/anytls_${port}.key"
    c="$WORKDIR/anytls_${port}.crt"
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=${sni}" >/dev/null 2>&1
    jq --argjson p "$port" --arg pwd "$password" --arg tag "$name" --arg k "$k" --arg c "$c" --arg sn "$sni" \
        '.inbounds += [{"type":"anytls","tag":$tag,"listen":"::","listen_port":$p,"users":[{"password":$pwd,"name":$tag}],"tls":{"enabled":true,"server_name":$sn,"certificate_path":$c,"key_path":$k}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="anytls://${password}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1#${name}"
    if apply_config; then show_anytls_info_display "$server_ip" "$port" "$password" "$sni" "$name" "$link"; fi
}

show_anytls_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        sni=$(jq -r ".inbounds[$idx].tls.server_name" $CONFIG_FILE)
        link="anytls://${password}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_anytls_info_display "$server_ip" "$port" "$password" "$sni" "$name" "$link"
    fi
}

show_anytls_info_display() {
    echo -e "${PLAIN}-------------- AnyTLS-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "Anytls"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "安全 (security)" "tls"
    echo -e ""
    printf " %-22s = ${PLAIN}%s${PLAIN}\n" "SNI (ServerName)" "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "注意！有些客户端如(V2rayN 等)导入链接后需要手动把“跳过证书验证(allowInsecure)”设置为 true"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

add_socks() {
    echo -e "${CYAN}>>> 配置 Socks5 ${PLAIN}"
    server_ip=$(curl -s4 ipv4.icanhazip.com)
    if [[ -z "$server_ip" ]]; then server_ip="你的服务器IP"; fi
    echo -e ""
    while true; do
        read -p "请输入端口(回车随机): " port
        echo -e ""
        if [[ -z "$port" ]]; then port=$(get_random_port); fi
        if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 ]] || [[ "$port" -gt 65535 ]]; then
            echo -e "${RED}错误：端口必须是 1-65535 之间的数字${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        if check_port_exists "$port"; then
            echo -e "${RED}错误：端口 $port 已被${PORT_CONFLICT_REASON}占用，请换一个${PLAIN}"
            echo -e ""
            port=""
            continue
        fi
        break
    done
    echo -e "${GREEN}使用端口: $port${PLAIN}"
    while true; do
        echo -e ""
        read -p "请输入备注(回车默认协议+端口): " input_name
        echo -e ""
        if [[ -z "$input_name" ]]; then name="Socks5-${port}"; else name="${input_name}-${port}"; fi
        if check_tag_exists "$name"; then
            echo -e "${RED}错误：备注 '$name' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请设置用户名(回车随机): " u
    echo -e ""
    if [[ -z "$u" ]]; then u=$($SB_BIN generate rand --hex 10); fi
    read -p "请设置密码(回车随机): " socks_pwd
    echo -e ""
    if [[ -z "$socks_pwd" ]]; then socks_pwd=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40); fi
    jq --argjson p "$port" --arg u "$u" --arg pwd "$socks_pwd" --arg tag "$name" \
        '.inbounds += [{"type":"socks","tag":$tag,"listen":"::","listen_port":$p,"users":[{"username":$u,"password":$pwd}]}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    link="socks://$(echo -n "${u}:${socks_pwd}" | base64 -w 0)@${server_ip}:${port}#${name}"
    if apply_config; then show_socks_info_display "$server_ip" "$port" "$u" "$socks_pwd" "$name" "$link"; fi
}

show_socks_info_display() {
    echo -e "${PLAIN}-------------- Socks5-${2}.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "socks5"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "用户名 (username)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "密码 (password)" "$4"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

# =========================================================
# 5. 分流规则管理 (Part 2 Starts Here)
# =========================================================

route_menu() {
    echo -e "${CYAN}------------ 分流规则管理 (Routing) ------------${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 添加分流出口 (添加节点)"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 添加域名规则 (指定分流)"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 屏蔽/恢复 大陆"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 查看/删除 配置"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回上一页"
    echo -e ""
    read -p "请选择[0-4]: " opt
    echo -e ""
    case "$opt" in
        1) add_outbound_menu ;;
        2) add_route_rule ;;
        3) block_cn_manager ;;
        4) view_del_route ;;
        0) menu ;;
        *) route_menu ;;
    esac
}

add_outbound_menu() {
    echo -e "${CYAN}>>> 添加分流出口 (Outbound)${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} Shadowsocks"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} VLESS-REALITY"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} VLESS-WS-TLS"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} Hysteria2"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} Tuic-V5"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} Trojan"
    echo -e ""
    echo -e " ${GREEN}7.${PLAIN} AnyTLS"
    echo -e ""
    echo -e " ${GREEN}8.${PLAIN} Socks5"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-8]: " type
    echo -e ""
    case "$type" in
        1) add_outbound_ss ;;
        2) add_outbound_vless ;;
        3) add_outbound_vless_ws ;;
        4) add_outbound_hy2 ;;
        5) add_outbound_tuic ;;
        6) add_outbound_trojan ;;
        7) add_outbound_anytls ;;
        8) add_outbound_socks ;;
        0) route_menu ;;
        *) add_outbound_menu ;;
    esac
}

# --- 5.x Outbounds ---
add_outbound_ss() {
    while true; do
        read -p "请输入出口备注(回车默认 Shadowsocks-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="Shadowsocks-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入密码: " pwd
    echo -e ""
    # [Bug8 Fix] 端口/必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$pwd"; then
        sleep 1
        route_menu
        return
    fi
    while true; do
        echo -e "请选择加密方式:"
        echo -e ""
        echo -e " ${GREEN}1.${PLAIN} aes-128-gcm"
        echo -e ""
        echo -e " ${GREEN}2.${PLAIN} aes-256-gcm"
        echo -e ""
        echo -e " ${GREEN}3.${PLAIN} chacha20-ietf-poly1305"
        echo -e ""
        echo -e " ${GREEN}4.${PLAIN} xchacha20-ietf-poly1305"
        echo -e ""
        echo -e " ${GREEN}5.${PLAIN} 2022-blake3-aes-128-gcm"
        echo -e ""
        echo -e " ${GREEN}6.${PLAIN} 2022-blake3-aes-256-gcm"
        echo -e ""
        echo -e " ${GREEN}7.${PLAIN} 2022-blake3-chacha20-poly1305"
        echo -e ""
        echo -e " ${GREEN}0.${PLAIN} 返回"
        echo -e ""
        read -p "请选择[0-7]: " m_opt
        echo -e ""
        if [[ -z "$m_opt" ]]; then continue; fi
        if [[ "$m_opt" == "0" ]]; then route_menu; return; fi
        case "$m_opt" in 
            1) method="aes-128-gcm"; break ;; 
            2) method="aes-256-gcm"; break ;;
            3) method="chacha20-ietf-poly1305"; break ;; 
            4) method="xchacha20-ietf-poly1305"; break ;;
            5) method="2022-blake3-aes-128-gcm"; break ;;
            6) method="2022-blake3-aes-256-gcm"; break ;;
            7) method="2022-blake3-chacha20-poly1305"; break ;;
            *) echo -e "${RED}无效选择${PLAIN}"; echo -e ""; continue ;;
        esac
        # [Bug4 Fix] 只有 case 命中有效分支后才会 break，无效输入会 continue 回到开头
    done
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg m "$method" --arg pwd "$pwd" \
        '.outbounds += [{"type":"shadowsocks","tag":$t,"server":$s,"server_port":$p,"method":$m,"password":$pwd}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_vless() {
    while true; do
        read -p "请输入出口备注(回车默认 VLESS-REALITY-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="VLESS-REALITY-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入UUID: " uuid
    echo -e ""
    read -p "请输入SNI: " sni
    echo -e ""
    read -p "请输入Public Key: " pk
    echo -e ""
    read -p "请输入Short ID (可选,回车跳过不填写): " sid
    echo -e ""
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$uuid" "$sni" "$pk"; then
        sleep 1
        route_menu
        return
    fi
    if [[ -n "$sid" ]]; then
        jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg u "$uuid" --arg sn "$sni" --arg pk "$pk" --arg sid "$sid" \
            '.outbounds += [{"type":"vless","tag":$t,"server":$s,"server_port":$p,"uuid":$u,"flow":"xtls-rprx-vision","tls":{"enabled":true,"server_name":$sn,"utls":{"enabled":true,"fingerprint":"chrome"},"reality":{"enabled":true,"public_key":$pk,"short_id":$sid}}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    else
        jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg u "$uuid" --arg sn "$sni" --arg pk "$pk" \
            '.outbounds += [{"type":"vless","tag":$t,"server":$s,"server_port":$p,"uuid":$u,"flow":"xtls-rprx-vision","tls":{"enabled":true,"server_name":$sn,"utls":{"enabled":true,"fingerprint":"chrome"},"reality":{"enabled":true,"public_key":$pk,"short_id":""}}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    fi
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_vless_ws() {
    while true; do
        read -p "请输入出口备注(回车默认 VLESS-WS-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="VLESS-WS-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入UUID: " uuid
    echo -e ""
    read -p "请输入Path: " path
    if [[ -z "$path" ]]; then path="/"; fi
    if [[ "${path:0:1}" != "/" ]]; then path="/${path}"; fi
    echo -e ""
    read -p "请输入SNI (TLS ServerName): " sni
    echo -e ""
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$uuid" "$sni"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg u "$uuid" --arg path "$path" --arg sni "$sni" \
        '.outbounds += [{"type":"vless","tag":$t,"server":$s,"server_port":$p,"uuid":$u,"tls":{"enabled":true,"server_name":$sni,"insecure":false},"transport":{"type":"ws","path":$path}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_hy2() {
    while true; do
        read -p "请输入出口备注(回车默认 Hysteria2-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="Hysteria2-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入密码: " pwd
    echo -e ""
    read -p "请输入SNI: " sni
    echo -e ""
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$pwd" "$sni"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg pwd "$pwd" --arg sn "$sni" \
        '.outbounds += [{"type":"hysteria2","tag":$t,"server":$s,"server_port":$p,"password":$pwd,"tls":{"enabled":true,"server_name":$sn,"insecure":true}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_tuic() {
    while true; do
        read -p "请输入出口备注(回车默认 Tuic-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="Tuic-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入UUID: " uuid
    echo -e ""
    read -p "请输入密码: " pwd
    echo -e ""
    read -p "请输入SNI: " sni
    echo -e ""
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$uuid" "$pwd" "$sni"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg u "$uuid" --arg pwd "$pwd" --arg sni "$sni" \
        '.outbounds += [{"type":"tuic","tag":$t,"server":$s,"server_port":$p,"uuid":$u,"password":$pwd,"congestion_control":"bbr","tls":{"enabled":true,"server_name":$sni,"insecure":true,"alpn":["h3"]}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_trojan() {
    while true; do
        read -p "请输入出口备注(回车默认 Trojan-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="Trojan-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入密码: " pwd
    echo -e ""
    read -p "请输入SNI: " sni
    echo -e ""
    if [[ -z "$sni" ]]; then echo -e "${RED}SNI不能为空${PLAIN}"; route_menu; return; fi
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$pwd"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg pwd "$pwd" --arg sni "$sni" \
        '.outbounds += [{"type":"trojan","tag":$t,"server":$s,"server_port":$p,"password":$pwd,"tls":{"enabled":true,"server_name":$sni,"insecure":true}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_anytls() {
    while true; do
        read -p "请输入出口备注(回车默认 AnyTLS-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="AnyTLS-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入密码: " pwd
    echo -e ""
    read -p "请输入SNI: " sni
    echo -e ""
    if [[ -z "$sni" ]]; then echo -e "${RED}SNI不能为空${PLAIN}"; route_menu; return; fi
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$pwd"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson p "$port" --arg pwd "$pwd" --arg sn "$sni" \
        '.outbounds += [{"type":"anytls","tag":$t,"server":$s,"server_port":$p,"password":$pwd,"tls":{"enabled":true,"server_name":$sn,"insecure":true}}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

add_outbound_socks() {
    while true; do
        read -p "请输入出口备注(回车默认 Socks5-Out): " tag
        echo -e ""
        if [[ -z "$tag" ]]; then tag="Socks5-Out"; fi
        if check_tag_exists "$tag"; then
            echo -e "${RED}错误：备注 '$tag' 已存在，请换一个名字。${PLAIN}"
            echo -e ""
        else
            break
        fi
    done
    read -p "请输入服务器IP/域名: " addr
    echo -e ""
    read -p "请输入端口: " port
    echo -e ""
    read -p "请输入用户名: " u
    echo -e ""
    read -p "请输入密码: " p
    echo -e ""
    # [Bug8 Fix] 端口和必填字段校验
    if ! validate_outbound_basic "$port" "$addr" "$u" "$p"; then
        sleep 1
        route_menu
        return
    fi
    jq --arg t "$tag" --arg s "$addr" --argjson port "$port" --arg u "$u" --arg p "$p" \
        '.outbounds += [{"type":"socks","tag":$t,"server":$s,"server_port":$port,"username":$u,"password":$p}]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}[成功] 已添加出口: $tag${PLAIN}"
    sleep 1
    echo -e "" 
    route_menu
}

block_cn_manager() {
    # [Bug10+Bonus13 Fix] 使用 action:"reject" 代替已废弃的 outbound:"block"，并避免 rule_set 为 null 时 index() 报错
    is_blocked=$(jq '.route.rules[]? | select(((.outbound // "") == "block" or (.action // "") == "reject") and ((((.rule_set) // []) | index("geoip-cn") != null) or (((.rule_set) // []) | index("geosite-cn") != null)))' $CONFIG_FILE 2>/dev/null)

    echo -e "${CYAN}>>> 屏蔽/恢复 大陆管理${PLAIN}"
    echo -e ""

    if [[ -n "$is_blocked" ]]; then
        echo -e "当前状态: ${GREEN}已屏蔽大陆${PLAIN}"
        echo -e ""
        read -p "是否恢复大陆流量? (y/n): " c
        
        if [[ "$c" == "y" ]]; then
            jq 'del(.route.rules[] | select(((.outbound // "") == "block" or (.action // "") == "reject") and ((((.rule_set) // []) | index("geoip-cn") != null) or (((.rule_set) // []) | index("geosite-cn") != null))))' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            # 【Bug修复】清理不再被任何规则引用的孤立 rule_set 条目（含 geoip-cn / geosite-cn）
            jq '([ .route.rules[]?.rule_set? // [] ] | add // []) as $used | .route.rule_set = [ .route.rule_set[]? | select( .tag as $t | ($used | index($t)) != null ) ]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            apply_config
            
            echo -e "" 
            echo -e "${GREEN}已恢复大陆访问，现在可以正常访问${PLAIN}"
            echo -e "" 
            
            read -n 1 -s -r -p "按任意键返回..."
            echo -e "" 
            echo -e "" 
            route_menu
        else
            echo -e "" 
            echo -e "${YELLOW}已取消操作${PLAIN}"
            echo -e "" 
            read -n 1 -s -r -p "按任意键返回..."
            echo -e "" 
            echo -e "" 
            route_menu
        fi
    else
        echo -e "当前状态: ${GREEN}未屏蔽大陆${PLAIN}"
        echo -e ""
        read -p "是否屏蔽大陆流量? (y/n): " c

        if [[ "$c" == "y" ]]; then
            rs_ip=$(jq '.route.rule_set[]? | select(.tag == "geoip-cn")' $CONFIG_FILE)
            if [[ -z "$rs_ip" ]]; then
                jq --arg t "geoip-cn" --arg u "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs" \
                   '.route.rule_set += [{"tag": $t, "type": "remote", "format": "binary", "url": $u, "download_detour": "direct"}]' \
                   $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            fi

            rs_site=$(jq '.route.rule_set[]? | select(.tag == "geosite-cn")' $CONFIG_FILE)
            if [[ -z "$rs_site" ]]; then
                jq --arg t "geosite-cn" --arg u "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs" \
                   '.route.rule_set += [{"tag": $t, "type": "remote", "format": "binary", "url": $u, "download_detour": "direct"}]' \
                   $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            fi

            jq '.route.rules = [{"rule_set": ["geoip-cn", "geosite-cn"], "action": "reject"}] + .route.rules' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            
            apply_config
            
            echo -e "" 
            echo -e "${GREEN}已屏蔽大陆访问，相关流量已被阻断${PLAIN}"
            echo -e "" 
            
            read -n 1 -s -r -p "按任意键返回..."
            echo -e "" 
            echo -e "" 
            route_menu
        else
            echo -e "" 
            echo -e "${YELLOW}已取消操作${PLAIN}"
            echo -e "" 
            read -n 1 -s -r -p "按任意键返回..."
            echo -e "" 
            echo -e "" 
            route_menu
        fi
    fi
}

view_del_route() {
    echo -e "${CYAN}------------ Current Rules ------------${PLAIN}"
    echo -e ""
    rcount=$(jq '.route.rules | length' $CONFIG_FILE)
    if [[ $rcount -eq 0 ]]; then
        echo -e "${YELLOW}暂无分流规则${PLAIN}"
        echo -e ""
    else
        for ((i=0; i<$rcount; i++)); do
            out=$(jq -r ".route.rules[$i].outbound // .route.rules[$i].action // \"\"" $CONFIG_FILE)
            dom=$(jq -r ".route.rules[$i].domain // [] | join(\", \")" $CONFIG_FILE)
            rs=$(jq -r ".route.rules[$i].rule_set // [] | join(\", \")" $CONFIG_FILE)
            inb=$(jq -r ".route.rules[$i].inbound // [] | join(\", \")" $CONFIG_FILE)

            rule_display=""
            if [[ -n "$dom" && -n "$rs" ]]; then
                rsdisplay=$(echo "$rs" | sed 's/geosite-/geosite:/g' | sed 's/geoip-/geoip:/g')
                rule_display="${dom}, ${rsdisplay}"
            elif [[ -n "$dom" ]]; then
                rule_display="$dom"
            elif [[ -n "$rs" ]]; then
                rule_display=$(echo "$rs" | sed 's/geosite-/geosite:/g' | sed 's/geoip-/geoip:/g')
            fi

            printf " ${GREEN}%d.${PLAIN}  %-6s: ${YELLOW}%s${PLAIN}\n" "$((i+1))" "出口" "$out"
            echo -e ""
            printf "     %-6s: ${SKY}%s${PLAIN}\n" "规则" "$rule_display"
            echo -e ""
            if [[ -n "$inb" ]]; then
                printf "     %-6s: ${PLAIN}%s${PLAIN}\n" "入站" "$inb"
                echo -e ""
            fi
        done
    fi
    echo -e "${CYAN}------------ Outbounds ------------${PLAIN}"
    echo -e ""
    ocount=$(jq '.outbounds | length' $CONFIG_FILE)
    for ((i=0; i<$ocount; i++)); do
        tag=$(jq -r ".outbounds[$i].tag" $CONFIG_FILE)
        type=$(jq -r ".outbounds[$i].type" $CONFIG_FILE)
        if [[ "$type" == "vless" ]]; then
            if [[ $(jq -r ".outbounds[$i].tls.reality.enabled // false" $CONFIG_FILE) == "true" ]]; then
                display_type="vless-reality"
            elif [[ $(jq -r ".outbounds[$i].transport.type // empty" $CONFIG_FILE) == "ws" ]]; then
                display_type="vless-ws"
            else
                display_type="vless"
            fi
        else
            display_type="$type"
        fi
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${YELLOW}${tag}${PLAIN} ${display_type}"
        echo -e ""
    done
    echo -e "------------------------------------------------------"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 删除规则 (输入序号, 如 1、2...)"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 删除出口节点 (输入序号, 如 1、2...)"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p " 请选择[0-2]: " op
    echo -e ""
    if [[ "$op" == "0" ]]; then route_menu; return; fi

    if [[ "$op" == "1" ]]; then
        read -p "请输入要删除的规则序号: " delidx
        echo -e ""
        realidx=$((delidx-1))
        jq "del(.route.rules[$realidx])" $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        jq '([.route.rules[]? | .rule_set? // [] | .[]] | unique) as $used | .route.rule_set = [.route.rule_set[]? | select(.tag as $t | ($used | index($t)) != null)]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        apply_config
        echo -e "${GREEN}已删除规则 $delidx${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        view_del_route
    fi

    if [[ "$op" == "2" ]]; then
        read -p "请输入要删除的出口序号: " delidx
        echo -e ""
        realidx=$((delidx-1))
        tag=$(jq -r ".outbounds[$realidx].tag" $CONFIG_FILE)
        if [[ "$tag" == "direct" || "$tag" == "block" ]]; then
            echo -e "${RED}direct 和 block 不可删除${PLAIN}"
            sleep 1
            echo -e ""
            view_del_route
            return
        fi
        inuse=$(jq --arg t "$tag" '.route.rules[] | select(.outbound == $t)' $CONFIG_FILE)
        if [[ -n "$inuse" ]]; then
            echo -e "${RED}该出口节点正在被规则使用，请先删除对应规则${PLAIN}"
            sleep 2
            echo -e ""
            view_del_route
            return
        fi
        jq "del(.outbounds[$realidx])" $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
        apply_config
        echo -e "${GREEN}已删除出口节点: $tag${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        view_del_route
    fi
}

add_route_rule() {
    echo -e "${CYAN}>>> 添加分流规则${PLAIN}"
    echo -e ""
    read -p "请输入目标域名 (多个用逗号分隔, 支持 geosite:xxx): " domains
    echo -e ""

    inb_count=$(jq '.inbounds | length' $CONFIG_FILE)
    selected_inbounds="[]"

    if [[ "$inb_count" -gt 0 ]]; then
        echo -e "此规则应用于哪些入站节点？"
        echo -e ""
        echo -e " ${GREEN}1.${PLAIN} 所有节点都生效"
        echo -e ""
        echo -e " ${GREEN}2.${PLAIN} 只对指定节点生效"
        echo -e ""
        read -p "请选择[1-2]: " inb_opt
        echo -e ""

        if [[ "$inb_opt" == "2" ]]; then
            echo -e "请选择入站节点 (多个用逗号分隔，如 1,3):"
            echo -e ""
            for ((i=0; i<$inb_count; i++)); do
                itag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
                echo -e " ${GREEN}$((i+1)).${PLAIN} $itag"
                echo -e ""
            done
            read -p "请输入序号: " inb_selection
            echo -e ""

            IFS=',' read -ra INB_ITEMS <<< "$inb_selection"
            for inb_idx in "${INB_ITEMS[@]}"; do
                inb_idx=$(echo "$inb_idx" | tr -d ' ')
                if [[ "$inb_idx" =~ ^[0-9]+$ ]] && [[ "$inb_idx" -ge 1 ]] && [[ "$inb_idx" -le "$inb_count" ]]; then
                    inb_tag=$(jq -r ".inbounds[$((inb_idx-1))].tag" $CONFIG_FILE)
                    selected_inbounds=$(echo "$selected_inbounds" | jq --arg v "$inb_tag" '. + [$v]')
                fi
            done
        fi
    fi

    echo -e "请选择流量去向 (Target Outbound):"
    echo -e ""
    count=$(jq '.outbounds | length' $CONFIG_FILE)
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".outbounds[$i].tag" $CONFIG_FILE)
        type=$(jq -r ".outbounds[$i].type" $CONFIG_FILE)
        if [[ "$type" == "direct" || "$type" == "block" ]]; then
            display_info="($type)"
        else
            port=$(jq -r ".outbounds[$i].server_port // empty" $CONFIG_FILE)
            if [[ "$type" == "vless" ]]; then
                if [[ $(jq -r ".outbounds[$i].tls.reality.enabled" $CONFIG_FILE) == "true" ]]; then
                    display_type="vless-reality"
                elif [[ $(jq -r ".outbounds[$i].transport.type" $CONFIG_FILE) == "ws" ]]; then
                    display_type="vless-ws"
                else
                    display_type="vless"
                fi
            elif [[ "$type" == "anytls" ]]; then
                display_type="Anytls"
            else
                display_type="$type"
            fi
            if [[ -n "$port" ]]; then
                display_info="(${display_type}-${port})"
            else
                display_info="(${display_type})"
            fi
        fi
        tag_line=" ${GREEN}$((i+1)).${PLAIN} ${tag}"
        vis=$(get_visual_length "$tag_line")
        pad=$(get_padding $((28 - vis)))
        echo -e "${tag_line}${pad}${display_info}"
        echo -e ""
    done

    read -p "请选择[1-$count]: " idx
    echo -e ""

    if [[ ! "$idx" =~ ^[0-9]+$ ]] || [[ "$idx" -lt 1 ]] || [[ "$idx" -gt "$count" ]]; then
        echo -e "${RED}无效选择${PLAIN}"
        route_menu
        return
    fi

    target_tag=$(jq -r ".outbounds[$((idx-1))].tag" $CONFIG_FILE)

    domain_json="[]"
    rule_set_json="[]"

    IFS=',' read -ra ITEMS <<< "$domains"
    for item in "${ITEMS[@]}"; do
        item=$(echo "$item" | xargs)
        if [[ -z "$item" ]]; then
            continue
        fi
        if [[ "$item" == geosite:* ]]; then
            site_name=${item#geosite:}
            tag_name="geosite-${site_name}"
            url="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-${site_name}.srs"
            exists=$(jq --arg t "$tag_name" '.route.rule_set[]? | select(.tag == $t)' $CONFIG_FILE)
            if [[ -z "$exists" ]]; then
                jq --arg t "$tag_name" --arg u "$url" \
                    '.route.rule_set += [{"tag": $t, "type": "remote", "format": "binary", "url": $u, "download_detour": "direct"}]' \
                    $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
            fi
            rule_set_json=$(echo "$rule_set_json" | jq --arg v "$tag_name" '. + [$v]')
        else
            domain_json=$(echo "$domain_json" | jq --arg v "$item" '. + [$v]')
        fi
    done

    rule_obj="{ \"outbound\": \"$target_tag\" }"

    d_len=$(echo "$domain_json" | jq 'length')
    rs_len=$(echo "$rule_set_json" | jq 'length')
    inb_len=$(echo "$selected_inbounds" | jq 'length')

    if [[ "$d_len" -gt 0 ]]; then
        rule_obj=$(echo "$rule_obj" | jq --argjson d "$domain_json" '. + { "domain": $d }')
    fi
    if [[ "$rs_len" -gt 0 ]]; then
        rule_obj=$(echo "$rule_obj" | jq --argjson rs "$rule_set_json" '. + { "rule_set": $rs }')
    fi
    if [[ "$inb_len" -gt 0 ]]; then
        rule_obj=$(echo "$rule_obj" | jq --argjson inb "$selected_inbounds" '. + { "inbound": $inb }')
    fi

    jq --argjson r "$rule_obj" '.route.rules = [$r] + .route.rules' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE

    apply_config
    echo -e "${GREEN}[成功] 已添加规则: [$domains] -> [$target_tag]${PLAIN}"
    sleep 1
    echo -e ""
    route_menu
}

modify_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then echo -e "${RED}配置文件不存在${PLAIN}"; sleep 1; menu; fi
    echo -e "${CYAN}------------ 更改配置 (Modify Config) ------------${PLAIN}"
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    if [[ "$count" -eq 0 ]]; then
        echo -e "${RED}当前没有节点配置！${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
    fi
    echo -e ""
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}.json"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回上一页"
    echo -e ""
    read -p "请选择要更改的配置[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then menu; fi
    if [[ ! "$idx" =~ ^[0-9]+$ ]] || [[ "$idx" -lt 1 ]] || [[ "$idx" -gt "$count" ]]; then
        echo -e "${RED}无效输入${PLAIN}"
        modify_config
    fi
    real_idx=$((idx-1))
    target_type=$(jq -r ".inbounds[$real_idx].type" $CONFIG_FILE)
    case "$target_type" in
        "shadowsocks") mod_ss_menu "$real_idx" ;;
        "vless")       
             is_ws=$(jq -r ".inbounds[$real_idx].transport.type // empty" $CONFIG_FILE)
             is_reality=$(jq -r ".inbounds[$real_idx].tls.reality.enabled // false" $CONFIG_FILE)
             if [[ "$is_ws" == "ws" ]]; then
                 mod_vless_ws_menu "$real_idx"
             elif [[ "$is_reality" == "true" ]]; then
                 mod_vless_menu "$real_idx"
             else
                 echo -e "${RED}未知 VLESS 类型${PLAIN}"; modify_config
             fi
             ;;
        "hysteria2")   mod_hy2_menu "$real_idx" ;;
        "tuic")        mod_tuic_menu "$real_idx" ;;
        "trojan")      mod_trojan_menu "$real_idx" ;;
        "socks")       mod_socks_menu "$real_idx" ;;
        "anytls")      mod_anytls_menu "$real_idx" ;;
        *) echo -e "${RED}未知或暂不支持修改的协议: $target_type${PLAIN}"; modify_config ;;
    esac
}

change_protocol_logic() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    # [Bug6 Fix] 改协议会删除原节点，先要求用户确认，避免误删
    echo -e "${YELLOW}警告：更改协议会删除原节点 '${tag}' 的所有配置，无法恢复${PLAIN}"
    echo -e ""
    read -p "确认继续? (y/n): " confirm
    echo -e ""
    if [[ "$confirm" != "y" ]]; then
        echo -e "${YELLOW}已取消${PLAIN}"
        sleep 1
        modify_config
        return
    fi
    local old_tag="$tag"
    jq "del(.inbounds[$idx])" $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    jq --arg t "$old_tag" '
        .route.rules = [.route.rules[] |
            if has("inbound") then
                (.inbound |= map(select(. != $t))) |
                select(.inbound | length > 0)
            else . end
        ]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    FROM_MODIFY=true
    add_config
}

mod_ss_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    local port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
    local p_status="${GREEN}running${PLAIN}"
    if is_manually_closed "$port"; then
        p_status="${RED}stopped${PLAIN}"
    fi
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " 端口: ${port}  状态: ${p_status}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改加密方式"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} 打开端口"
    echo -e ""
    echo -e " ${GREEN}7.${PLAIN} 关闭端口"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-7]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_ss_menu "$idx"
               return
           fi
           new_tag="Shadowsocks-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_ss_info "$idx" "端口及备注已更新" 
           ;;
        3) 
           m=$(jq -r ".inbounds[$idx].method" $CONFIG_FILE)
           echo -e "${YELLOW}生成新密码...${PLAIN}"
           if [[ "$m" == *"2022"* ]]; then
               if [[ "$m" == *"128"* ]]; then k_len=16; else k_len=32; fi
               p=$($SB_BIN generate rand --base64 $k_len)
           else
               p=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
           fi
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_ss_info "$idx" "密码已更新" 
           ;;
        4) 
           while true; do
               echo -e "请选择加密方式:"
               echo -e "" 
               echo -e " ${GREEN}1.${PLAIN} aes-128-gcm"
               echo -e ""
               echo -e " ${GREEN}2.${PLAIN} aes-256-gcm"
               echo -e ""
               echo -e " ${GREEN}3.${PLAIN} chacha20-ietf-poly1305"
               echo -e ""
               echo -e " ${GREEN}4.${PLAIN} xchacha20-ietf-poly1305"
               echo -e ""
               echo -e " ${GREEN}5.${PLAIN} 2022-blake3-aes-128-gcm"
               echo -e ""
               echo -e " ${GREEN}6.${PLAIN} 2022-blake3-aes-256-gcm"
               echo -e ""
               echo -e " ${GREEN}7.${PLAIN} 2022-blake3-chacha20-poly1305"
               echo -e ""
               echo -e " ${GREEN}0.${PLAIN} 返回"
               echo -e ""
               read -p "请选择[0-7]: " m_opt
               echo -e ""
               if [[ -z "$m_opt" ]]; then continue; fi
               if [[ "$m_opt" == "0" ]]; then mod_ss_menu "$idx"; return; fi
               
               need_key=false
               k_len=0
               case $m_opt in 
                   1) m="aes-128-gcm";; 
                   2) m="aes-256-gcm";; 
                   3) m="chacha20-ietf-poly1305";; 
                   4) m="xchacha20-ietf-poly1305";; 
                   5) m="2022-blake3-aes-128-gcm"; need_key=true; k_len=16;; 
                   6) m="2022-blake3-aes-256-gcm"; need_key=true; k_len=32;; 
                   7) m="2022-blake3-chacha20-poly1305"; need_key=true; k_len=32;; 
                   *) continue;; 
               esac
               break
           done
           
           if [[ "$need_key" == "true" ]]; then
               p=$($SB_BIN generate rand --base64 $k_len)
               jq --arg m "$m" --arg p "$p" --argjson i "$idx" '.inbounds[$i].method = $m | .inbounds[$i].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               show_ss_info "$idx" "加密已更新 (密码已自动重置以匹配协议)"
           else
               jq --arg m "$m" --argjson i "$idx" '.inbounds[$i].method = $m' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               show_ss_info "$idx" "加密已更新" 
           fi
           ;;
        5) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_ss_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_ss_info "$idx" "备注已更新"
           else
               mod_ss_menu "$idx"
           fi 
           ;;
        6)
           if open_inbound_port "$idx"; then echo -e "${GREEN}端口已开启！${PLAIN}"; else echo -e "${RED}操作失败${PLAIN}"; fi
           echo -e ""
           read -n 1 -s -r -p "按任意键返回..."
           echo -e ""
           echo -e ""
           mod_ss_menu "$idx"
           ;;
        7)
           if close_inbound_port "$idx"; then echo -e "${GREEN}端口已关闭！${PLAIN}"; else echo -e "${RED}操作失败${PLAIN}"; fi
           echo -e ""
           read -n 1 -s -r -p "按任意键返回..."
           echo -e ""
           echo -e ""
           mod_ss_menu "$idx"
           ;;
        0) modify_config ;;
        *) mod_ss_menu "$idx" ;;
    esac
}

show_ss_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].password" $CONFIG_FILE)
        method=$(jq -r ".inbounds[$idx].method" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        ss_link="ss://$(echo -n "${method}:${password}" | base64 -w 0)@${server_ip}:${port}#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_ss_info_display "$server_ip" "$port" "$password" "$method" "$name" "$ss_link"
    fi
}

mod_hy2_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-4]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_hy2_menu "$idx"
               return
           fi
           new_tag="Hysteria2-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_hy2_info "$idx" "端口及备注已更新" 
           ;;
        3) 
           echo -e "${YELLOW}生成密码...${PLAIN}"
           p=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].users[0].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_hy2_info "$idx" "密码已更新" 
           ;;
        4) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_hy2_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_hy2_info "$idx" "备注已更新"	
           else
               mod_hy2_menu "$idx"
           fi 
           ;;
        0) modify_config ;;
        *) mod_hy2_menu "$idx" ;;
    esac
}

show_hy2_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        link="hysteria2://${password}@${server_ip}:${port}?alpn=h3&insecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_hy2_info_display "$server_ip" "$port" "$password" "$name" "$link"
    fi
}

mod_tuic_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改UUID"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_tuic_menu "$idx"
               return
           fi
           new_tag="Tuic-V5-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_tuic_info "$idx" "端口及备注已更新" 
           ;;
        3) 
           read -p "UUID(回车随机生成): " u
           if [[ -z "$u" ]]; then u=$($SB_BIN generate uuid); fi
           jq --arg u "$u" --argjson i "$idx" '.inbounds[$i].users[0].uuid = $u' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_tuic_info "$idx" "UUID已更新" 
           ;;
        4) 
           echo -e "${YELLOW}生成新密码...${PLAIN}"
           p=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].users[0].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_tuic_info "$idx" "密码已更新" 
           ;;
        5) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_tuic_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_tuic_info "$idx" "备注已更新"
           else
               mod_tuic_menu "$idx"
           fi 
           ;;
        0) modify_config ;;
        *) mod_tuic_menu "$idx" ;;
    esac
}

mod_trojan_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改 SNI"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_trojan_menu "$idx"
               return
           fi
           new_tag="Trojan-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_trojan_info "$idx" "端口及备注已更新" 
           ;;
        3) 
           p=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].users[0].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_trojan_info "$idx" "密码已更新" 
           ;;
        4) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_trojan_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_trojan_info "$idx" "备注已更新"
           else
               mod_trojan_menu "$idx"
           fi 
           ;;
        5) 
           # 使用 Bash 内置 RANDOM。
           domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
           random_sni=${domains[$RANDOM % ${#domains[@]}]}
           read -p "请输入SNI(回车随机 ${random_sni}): " sni
           if [[ -z "$sni" ]]; then sni="$random_sni"; fi
           k=$(jq -r ".inbounds[$idx].tls.key_path" $CONFIG_FILE)
           c=$(jq -r ".inbounds[$idx].tls.certificate_path" $CONFIG_FILE)
           openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=${sni}" >/dev/null 2>&1
           jq --arg s "$sni" --argjson i "$idx" '.inbounds[$i].tls.server_name = $s' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_trojan_info "$idx" "SNI 已更新 (证书已重置)" 
           ;;
        0) modify_config ;;
        *) mod_trojan_menu "$idx" ;;
    esac
}

mod_anytls_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改 SNI"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_anytls_menu "$idx"
               return
           fi
           new_tag="AnyTLS-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_anytls_info "$idx" "端口及备注已更新" 
           ;;
        3) 
           echo -e "${YELLOW}生成新密码...${PLAIN}"
           p=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 40)
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].users[0].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_anytls_info "$idx" "密码已更新" 
           ;;
        4) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_anytls_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_anytls_info "$idx" "备注已更新"
           else
               mod_anytls_menu "$idx"
           fi 
           ;;
        5) 
           # 使用 Bash 内置 RANDOM。
           domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
           random_sni=${domains[$RANDOM % ${#domains[@]}]}
           read -p "请输入SNI(回车随机 ${random_sni}): " sni
           if [[ -z "$sni" ]]; then sni="$random_sni"; fi
           k=$(jq -r ".inbounds[$idx].tls.key_path" $CONFIG_FILE)
           c=$(jq -r ".inbounds[$idx].tls.certificate_path" $CONFIG_FILE)
           openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -keyout "$k" -out "$c" -subj "/CN=${sni}" >/dev/null 2>&1
           jq --arg s "$sni" --argjson i "$idx" '.inbounds[$i].tls.server_name = $s' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_anytls_info "$idx" "SNI 已更新 (证书已重置)" 
           ;;
        0) modify_config ;;
        *) mod_anytls_menu "$idx" ;;
    esac
}

mod_vless_ws_menu() {
    if [[ "$IS_OPENWRT" == "true" ]]; then
        echo -e "${RED}OpenWrt 模式不支持修改依赖 Caddy 的节点。${PLAIN}"
        return 1
    fi
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改域名 (会自动重置证书)"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改 UUID"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改路径"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新域名: " d
           if [[ -n "$d" ]]; then
               local_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               # [Bug2 Fix] 只更新/替换当前节点对应的 site 文件，不动其它域名
               mkdir -p "$CADDY_SITES_DIR"
               old_site=$(find_caddy_site_by_port "$local_port")
               [[ -n "$old_site" && -f "$old_site" ]] && rm -f "$old_site"
               cat > "$CADDY_SITES_DIR/${d}.caddy" <<EOF
$d {
    reverse_proxy 127.0.0.1:$local_port
}
EOF
               if [[ ! -f "$CADDY_FILE" ]] || ! grep -q "import ${CADDY_SITES_DIR}/" "$CADDY_FILE" 2>/dev/null; then
                   echo "import ${CADDY_SITES_DIR}/*.caddy" > "$CADDY_FILE"
               fi
               systemctl restart caddy
               echo -e ""
               show_vless_ws_info "$idx" "域名已更新" 
           else
               mod_vless_ws_menu "$idx"
           fi
           ;;
        3) 
           read -p "UUID(回车随机生成): " u
           if [[ -z "$u" ]]; then u=$($SB_BIN generate uuid); fi
           jq --arg u "$u" --argjson i "$idx" '.inbounds[$i].users[0].uuid = $u' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_vless_ws_info "$idx" "UUID已更新" 
           ;;
        4) 
           read -p "请输入新路径: " path
           if [[ -z "$path" ]]; then path="/"; fi
           if [[ "${path:0:1}" != "/" ]]; then path="/${path}"; fi
           jq --arg p "$path" --argjson i "$idx" '.inbounds[$i].transport.path = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_vless_ws_info "$idx" "路径已更新" 
           ;;
        5) 
           read -p "请输入新备注: " p
           if [[ -n "$p" ]]; then
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-443"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_vless_ws_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_vless_ws_info "$idx" "备注已更新"
           else
               mod_vless_ws_menu "$idx"
           fi 
           ;;
        0) modify_config ;;
        *) mod_vless_ws_menu "$idx" ;;
    esac
}

show_vless_ws_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        local_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        # [Bug2 Fix] 按端口定位对应的 site 文件，避免多域名场景下拿错 domain
        domain=$(get_caddy_domain_by_port "$local_port")
        if [[ -z "$domain" ]]; then
            domain=$(grep -oP '(?<=^)[^ {]+(?= \{)' "$CADDY_FILE" 2>/dev/null | head -n 1)
        fi
        uuid=$(jq -r ".inbounds[$idx].users[0].uuid" $CONFIG_FILE)
        path=$(jq -r ".inbounds[$idx].transport.path" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        link="vless://${uuid}@${domain}:443?encryption=none&security=tls&type=ws&host=${domain}&sni=${domain}&fp=chrome&path=${path}#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_vless_ws_info_display "$domain" "443" "$uuid" "$path" "$name" "$link"
    fi
}

show_vless_ws_info_display() {
    echo -e "${PLAIN}-------------- VLESS-WS-TLS.json -------------${PLAIN}"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "协议 (protocol)" "vless"
    echo -e ""
    # 24s 强制向右回调两格对齐
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "地址 (address)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "端口 (port)" "$2"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "用户ID (uuid)" "$3"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "传输 (transport)" "ws"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "路径 (path)" "$4"
    echo -e ""
    printf " %-26s = ${PLAIN}%s${PLAIN}\n" "伪装域名 (host)" "$1"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "安全 (security)" "tls"
    echo -e ""
    printf " %-24s = ${PLAIN}%s${PLAIN}\n" "备注 (name)" "$5"
    echo -e ""
    echo -e "${PLAIN}------------- 链接 (URL) -------------${PLAIN}"
    echo -e ""
    echo -e "${SKY}$6${PLAIN}"
    echo -e ""
    echo -e "注意！这是真实证书，客户端【不需要】开启“跳过证书验证”。"
    echo -e ""
    echo -e "若直连不通，请检查域名解析是否生效，或 Caddy 服务状态。"
    echo -e ""
    echo -e "${PLAIN}------------- END -------------${PLAIN}"
    echo -e ""
    echo -e "${GREEN}操作完成${PLAIN}"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回主菜单..."
    echo -e ""
    echo -e ""
    menu
}

mod_vless_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改 UUID"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改密钥"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改 SNI"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-6]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "请输入新端口: " p
           echo -e ""
           old_tag=$(jq -r --argjson i "$idx" '.inbounds[$i].tag' $CONFIG_FILE)
           old_port=$(jq -r --argjson i "$idx" '.inbounds[$i].listen_port' $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_vless_menu "$idx"
               return
           fi
           new_tag="VLESS-REALITY-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           if [[ -f "$PK_FILE" ]]; then sed -i "s/^${old_tag}:/${new_tag}:/" $PK_FILE; fi
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_vless_info "$idx" "端口更新" 
           ;;
        3) 
           read -p "UUID(回车随机生成): " u
           if [[ -z "$u" ]]; then u=$($SB_BIN generate uuid); fi
           jq --arg u "$u" --argjson i "$idx" '.inbounds[$i].users[0].uuid = $u' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_vless_info "$idx" "UUID已更新" 
           ;;
        4) 
           echo -e "${YELLOW}重置密钥...${PLAIN}"
           kp=$($SB_BIN generate reality-keypair)
           pk=$(echo "$kp"|grep Private|awk -F: '{print $2}'|tr -d ' ')
           pub=$(echo "$kp"|grep Public|awk -F: '{print $2}'|tr -d ' ')
           new_sid=$($SB_BIN generate rand --hex 8)
           jq --arg pk "$pk" --arg sid "$new_sid" --argjson i "$idx" '.inbounds[$i].tls.reality.private_key = $pk | .inbounds[$i].tls.reality.short_id = [$sid]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           touch $PK_FILE
           sed -i "/^$tag:/d" $PK_FILE
           echo "${tag}:${pub}" >> $PK_FILE
           echo -e ""
           show_vless_info "$idx" "密钥已更新" "$pub" 
           ;;
        5) 
           # 使用 Bash 内置 RANDOM。
           current_sni=$(jq -r ".inbounds[$idx].tls.server_name" $CONFIG_FILE)
           domains=("www.paypal.com" "www.prada.com" "www.loewe.com" "www.rolex.com" "www.cartier.com")
           available=()
           for d in "${domains[@]}"; do
               [[ "$d" != "$current_sni" ]] && available+=("$d")
           done
           random_sni=${available[$RANDOM % ${#available[@]}]}
           read -p "SNI(回车随机生成): " sn
           if [[ -z "$sn" ]]; then sn="$random_sni"; fi
           jq --arg sn "$sn" --argjson i "$idx" '.inbounds[$i].tls.server_name = $sn | .inbounds[$i].tls.reality.handshake.server = $sn' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_vless_info "$idx" "SNI已更新" 
           ;;
        6) 
           read -p "新备注: " p
           if [[ -n "$p" ]]; then
               current=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old=$(jq -r --argjson i "$idx" '.inbounds[$i].tag' $CONFIG_FILE)
               t="${p}-${current}"
               if ! validate_new_tag "$t" "$old"; then
                   sleep 1
                   mod_vless_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               if [[ -f "$PK_FILE" ]]; then sed -i "s/^${old}:/${t}:/" $PK_FILE; fi
               rename_inbound_in_rules "$old" "$t"
               echo -e ""
               show_vless_info "$idx" "备注已更新"
           else
               mod_vless_menu "$idx"
           fi 
           ;;
        0) modify_config ;;
        *) mod_vless_menu "$idx" ;;
    esac
}

show_vless_info() {
    local idx=$1
    local msg=$2
    local temp_pub=$3
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        uuid=$(jq -r ".inbounds[$idx].users[0].uuid" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        sni=$(jq -r ".inbounds[$idx].tls.server_name" $CONFIG_FILE)
        sid=$(jq -r ".inbounds[$idx].tls.reality.short_id[0]" $CONFIG_FILE)
        
        if [[ -n "$temp_pub" ]]; then
            pub="$temp_pub"
        elif [[ -f "$PK_FILE" ]]; then
            pub=$(grep "^$name:" "$PK_FILE" | cut -d: -f2)
        fi
        
        if [[ -z "$pub" ]]; then pub="未知"; fi
        
        link="vless://${uuid}@${server_ip}:${port}?encryption=none&security=reality&flow=xtls-rprx-vision&type=tcp&sni=${sni}&pbk=${pub}&fp=chrome&sid=${sid}#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_vless_info_display "$server_ip" "$port" "$uuid" "$sni" "$pub" "$sid" "$name" "$link"
    fi
}

mod_socks_menu() {
    local idx=$1
    local tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
    echo -e "${CYAN}>>> 更改: ${tag} ${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 更改协议"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改端口"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 更改用户名"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更改密码"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 更改备注"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " opt
    echo -e ""
    case "$opt" in
        1) change_protocol_logic "$idx" ;;
        2) 
           read -p "新端口: " p
           echo -e ""
           old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
           old_port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
           if ! validate_new_port "$p" "$old_port"; then
               sleep 1
               mod_socks_menu "$idx"
               return
           fi
           new_tag="Socks5-${p}"
           jq --argjson p "$p" --arg t "$new_tag" --argjson i "$idx" '.inbounds[$i].listen_port = $p | .inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           rename_inbound_in_rules "$old_tag" "$new_tag"
           migrate_port_resources "$old_port" "$p"
           show_socks_info "$idx" "端口更新" 
           ;;
        3) 
           read -p "新用户名: " u
           jq --arg u "$u" --argjson i "$idx" '.inbounds[$i].users[0].username = $u' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_socks_info "$idx" "用户更新" 
           ;;
        4) 
           read -p "新密码: " p
           jq --arg p "$p" --argjson i "$idx" '.inbounds[$i].users[0].password = $p' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
           echo -e ""
           show_socks_info "$idx" "密码更新" 
           ;;
        5) 
           read -p "新备注: " p
           if [[ -n "$p" ]]; then
               port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
               old_tag=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
               t="${p}-${port}"
               if ! validate_new_tag "$t" "$old_tag"; then
                   sleep 1
                   mod_socks_menu "$idx"
                   return
               fi
               jq --arg t "$t" --argjson i "$idx" '.inbounds[$i].tag = $t' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
               rename_inbound_in_rules "$old_tag" "$t"
               echo -e ""
               show_socks_info "$idx" "备注更新"
           else
               mod_socks_menu "$idx"
           fi 
           ;;
        0) modify_config ;;
        *) mod_socks_menu "$idx" ;;
    esac
}

show_socks_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        user=$(jq -r ".inbounds[$idx].users[0].username" $CONFIG_FILE)
        pass=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        cred=$(echo -n "${user}:${pass}" | base64 -w 0)
        link="socks://${cred}@${server_ip}:${port}#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_socks_info_display "$server_ip" "$port" "$user" "$pass" "$name" "$link"
    fi
}

view_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then echo -e "${RED}无配置${PLAIN}"; sleep 1; menu; fi
    echo -e "${CYAN}------------ 查看配置 (View Config) ------------${PLAIN}"
    echo -e ""
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    if [[ "$count" -eq 0 ]]; then
        echo -e "${RED}当前没有节点配置！${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
    fi
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}.json"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回上一页"
    echo -e ""
    read -p "请选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then menu; fi
    if [[ ! "$idx" =~ ^[0-9]+$ || "$idx" -lt 1 || "$idx" -gt "$count" ]]; then
        echo -e "${RED}无效${PLAIN}"
        view_config
    fi
    real_idx=$((idx-1))
    VIEW_ONLY=true
    type=$(jq -r ".inbounds[$real_idx].type" $CONFIG_FILE)
    case "$type" in
        "shadowsocks") show_ss_info "$real_idx" "" ;; 
        "vless") 
             is_ws=$(jq -r ".inbounds[$real_idx].transport.type // empty" $CONFIG_FILE)
             is_reality=$(jq -r ".inbounds[$real_idx].tls.reality.enabled // false" $CONFIG_FILE)
             if [[ "$is_ws" == "ws" ]]; then
                 local_port=$(jq -r ".inbounds[$real_idx].listen_port" $CONFIG_FILE)
                 domain=$(get_caddy_domain_by_port "$local_port")
                 if [[ -z "$domain" ]]; then
                     domain=$(grep -oP '(?<=^)[^ {]+(?= \{)' "$CADDY_FILE" 2>/dev/null | head -n 1)
                 fi
                 uuid=$(jq -r ".inbounds[$real_idx].users[0].uuid" $CONFIG_FILE)
                 path=$(jq -r ".inbounds[$real_idx].transport.path" $CONFIG_FILE)
                 name=$(jq -r ".inbounds[$real_idx].tag" $CONFIG_FILE)
                 link="vless://${uuid}@${domain}:443?encryption=none&security=tls&type=ws&host=${domain}&sni=${domain}&fp=chrome&path=${path}#${name}"
                 show_vless_ws_info_display "$domain" "443" "$uuid" "$path" "$name" "$link"
             elif [[ "$is_reality" == "true" ]]; then
                 show_vless_info "$real_idx" "" 
             else
                 show_vless_info "$real_idx" ""
             fi
             ;; 
        "hysteria2") show_hy2_info "$real_idx" "" ;; 
        "tuic") show_tuic_info "$real_idx" "" ;; 
        "trojan") show_trojan_info "$real_idx" "" ;; 
        "socks") show_socks_info "$real_idx" "" ;;
        "anytls") show_anytls_info "$real_idx" "" ;;
    esac
}

show_tuic_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        uuid=$(jq -r ".inbounds[$idx].users[0].uuid" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        link="tuic://${uuid}:${password}@${server_ip}:${port}?congestion_control=bbr&alpn=h3&sni=bing.com&allow_insecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_tuic_info_display "$server_ip" "$port" "$uuid" "$password" "$name" "$link"
    fi
}

show_trojan_info() {
    local idx=$1
    local msg=$2
    if apply_config; then
        server_ip=$(curl -s4 ipv4.icanhazip.com)
        port=$(jq -r ".inbounds[$idx].listen_port" $CONFIG_FILE)
        password=$(jq -r ".inbounds[$idx].users[0].password" $CONFIG_FILE)
        name=$(jq -r ".inbounds[$idx].tag" $CONFIG_FILE)
        sni=$(jq -r ".inbounds[$idx].tls.server_name" $CONFIG_FILE)
        link="trojan://${password}@${server_ip}:${port}?security=tls&sni=${sni}&allowInsecure=1#${name}"
        if [[ -n "$msg" ]]; then
             echo -e "${GREEN}${msg}${PLAIN}"
             echo -e ""
        fi
        show_trojan_info_display "$server_ip" "$port" "$password" "$sni" "$name" "$link"
    fi
}

del_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then echo -e "${RED}无配置${PLAIN}"; sleep 1; menu; fi
    echo -e "${CYAN}------------ 删除配置 (Delete Config) ------------${PLAIN}"
    echo -e ""
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    if [[ "$count" -eq 0 ]]; then
        echo -e "${RED}当前没有节点配置！${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        menu
    fi
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then menu; fi
    if [[ ! "$idx" =~ ^[0-9]+$ || "$idx" -lt 1 || "$idx" -gt "$count" ]]; then del_config; fi
    real_idx=$((idx-1))
    tag=$(jq -r ".inbounds[$real_idx].tag" $CONFIG_FILE)
    echo -e " 选择: ${GREEN}${tag}${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 确认删除"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 取消"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-2]: " opt
    echo -e ""
    
    if [[ "$opt" == "1" ]]; then
        # [Bug2 Fix] 先记录所有要清理的信息（删除 inbound 前）
        del_tag=$(jq -r ".inbounds[$real_idx].tag" $CONFIG_FILE)
        del_port=$(jq -r ".inbounds[$real_idx].listen_port" $CONFIG_FILE)
        del_type=$(jq -r ".inbounds[$real_idx].type" $CONFIG_FILE)
        del_cert=$(jq -r ".inbounds[$real_idx].tls.certificate_path // empty" $CONFIG_FILE)
        del_key=$(jq -r ".inbounds[$real_idx].tls.key_path // empty" $CONFIG_FILE)
        del_transport=$(jq -r ".inbounds[$real_idx].transport.type // empty" $CONFIG_FILE)

        # 1. 删除 inbound
        jq "del(.inbounds[$real_idx])" $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE

        # 2. 清理 route.rules 里对该 tag 的引用
        jq --arg t "$del_tag" '
            .route.rules = [.route.rules[] |
                if has("inbound") then
                    (.inbound |= map(select(. != $t))) |
                    select(.inbound | length > 0)
                else . end
            ]' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE

        # 3. 清理流量限额/限速配置文件
        rm -f "$WORKDIR/manual_block_${del_port}.conf"
        rm -f "$WORKDIR/limit_${del_port}.conf"
        rm -f "$WORKDIR/limit_rate_${del_port}.conf"
        rm -f "$WORKDIR/quota_baseline_${del_port}.conf"

        # 4. 清理 nftables 计数器规则
        if nft list table inet singbox_stats >/dev/null 2>&1; then
            while nft -a list chain inet singbox_stats input_counter 2>/dev/null | grep -qE "dport $del_port"; do
                h=$(nft -a list chain inet singbox_stats input_counter 2>/dev/null | grep -E "dport $del_port" | head -n 1 | awk '{print $NF}')
                [[ -z "$h" ]] && break
                nft delete rule inet singbox_stats input_counter handle $h 2>/dev/null || break
            done
            while nft -a list chain inet singbox_stats output_counter 2>/dev/null | grep -qE "sport $del_port"; do
                h=$(nft -a list chain inet singbox_stats output_counter 2>/dev/null | grep -E "sport $del_port" | head -n 1 | awk '{print $NF}')
                [[ -z "$h" ]] && break
                nft delete rule inet singbox_stats output_counter handle $h 2>/dev/null || break
            done
        fi

        # 5. 清理 sb_block 封禁规则
        if nft list table inet sb_block >/dev/null 2>&1; then
            while nft -a list chain inet sb_block input 2>/dev/null | grep -qE "dport $del_port drop"; do
                h=$(nft -a list chain inet sb_block input 2>/dev/null | grep -E "dport $del_port drop" | head -n 1 | awk '{print $NF}')
                [[ -z "$h" ]] && break
                nft delete rule inet sb_block input handle $h 2>/dev/null || break
            done
        fi

        # 6. 清理 cron 自动重置任务
        if command -v crontab &> /dev/null; then
            (crontab -l 2>/dev/null | grep -v "# reset_${del_port}$") | crontab - 2>/dev/null
        fi

        # 7. 清理 tc 限速规则
        dev=$(ip route 2>/dev/null | grep default | head -n1 | awk '{print $5}')
        if [[ "$IS_OPENWRT" != "true" && -n "$dev" ]]; then
            tc filter del dev $dev parent 1:0 protocol ip prio 1 u32 match ip sport $del_port 0xffff >/dev/null 2>&1
            tc class del dev $dev parent 1:1 classid 1:$(printf "%x" $del_port) >/dev/null 2>&1
        fi

        # 8. 清理证书文件
        [[ -n "$del_cert" && -f "$del_cert" ]] && rm -f "$del_cert"
        [[ -n "$del_key" && -f "$del_key" ]] && rm -f "$del_key"

        # 9. 清理 VLESS-REALITY 公钥记录
        if [[ "$del_type" == "vless" && -f "$PK_FILE" ]]; then
            sed -i "/^${del_tag}:/d" "$PK_FILE"
        fi

        # 10. 如果是 VLESS-WS-TLS，只清理该节点对应的 site 文件
        if [[ "$IS_OPENWRT" != "true" && "$del_transport" == "ws" ]]; then
            old_site=$(find_caddy_site_by_port "$del_port")
            if [[ -n "$old_site" && -f "$old_site" ]]; then
                rm -f "$old_site"
            fi
            # 只有当没有任何 site 文件剩余时才重启（否则 reload 就够）
            if ls "$CADDY_SITES_DIR"/*.caddy >/dev/null 2>&1; then
                systemctl reload caddy >/dev/null 2>&1 || systemctl restart caddy >/dev/null 2>&1
            else
                systemctl restart caddy >/dev/null 2>&1
            fi
        fi

        apply_config

        echo -e "${GREEN}已删除${PLAIN}"
        echo -e ""

        read -n 1 -s -r -p "按任意键返回..."
        echo -e "" 
        echo -e "" # 下方空一行
        del_config
    elif [[ "$opt" == "0" ]]; then
        del_config
    else
        # 选 2 (取消) 或其他无效输入，都直接返回列表
        del_config
    fi
}

show_traffic() {
    local separator="--------------------------------------------------------------------------------------------------------------------"
    local title=" 流量监控与限制 (Traffic Monitor) "
    local sep_len=${#separator}
    local title_vis=$(get_visual_length "$title")
    local side=$(( (sep_len - title_vis) / 2 ))
    local left_dashes=$(printf '%0.s-' $(seq 1 $side))
    local right_dashes=$(printf '%0.s-' $(seq 1 $((sep_len - title_vis - side))))
    echo -e "${CYAN}${left_dashes}${title}${right_dashes}${PLAIN}"
    echo -e "$separator"
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    if [[ "$count" -eq 0 ]]; then
        echo -e "${YELLOW}暂无节点${PLAIN}"
    else
        for ((i=0; i<$count; i++)); do
            tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
            port=$(jq -r ".inbounds[$i].listen_port" $CONFIG_FILE)
            read rx tx <<< $(get_port_traffic "$port")
            total=$((rx + tx))
            rx_f=$(format_bytes $rx)
            tx_f=$(format_bytes $tx)
            total_f=$(format_bytes $total)
            status_text=""
            is_stopped=false
            if [[ -f "$WORKDIR/limit_${port}.conf" ]]; then
                limit=$(cat "$WORKDIR/limit_${port}.conf")
                l_bytes=$((limit * 1024 * 1024 * 1024))
                read quota_rx quota_tx <<< "$(get_quota_traffic "$port")"
                quota_total=$((quota_rx + quota_tx))
                if [[ $quota_total -ge $l_bytes ]]; then
                    status_text="${RED}已停用${PLAIN}"
                    is_stopped=true
                else
                    status_text="${YELLOW}限${limit}G${PLAIN}"
                fi
            fi
            if [[ -f "$WORKDIR/limit_rate_${port}.conf" && "$is_stopped" == "false" ]]; then
                rate=$(cat "$WORKDIR/limit_rate_${port}.conf")
                if [[ -n "$status_text" ]]; then
                    status_text="${status_text} ${YELLOW}限速${rate}M${PLAIN}"
                else
                    status_text="${YELLOW}限速${rate}M${PLAIN}"
                fi
            fi
            if [[ -z "$status_text" ]]; then status_text="${PLAIN}正常${PLAIN}"; fi
            if is_manually_closed "$port"; then
                status_text="${PLAIN}端口已关闭${PLAIN}"
            fi
            # 使用 ANSI 绝对列定位，避免中文、Emoji 等字符宽度差异导致各列错位。
            printf "${GREEN}%d.${PLAIN}    %s" "$((i+1))" "$tag"
            printf "\033[39G${PLAIN}出↑${PLAIN} %-12s" "$tx_f"
            printf "\033[59G${PLAIN}入↓${PLAIN} %-12s" "$rx_f"
            printf "\033[79G${PLAIN}总:${PLAIN} %-12s" "$total_f"
            printf "\033[99G%b\n" "$status_text"

            if [[ $i -lt $((count-1)) ]]; then echo -e ""; fi
        done
    fi
    echo -e "--------------------------------------------------------------------------------------------------------------------"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 刷新统计"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 设置流量限制"
    echo -e ""
    [[ "$IS_OPENWRT" != "true" ]] && echo -e " ${GREEN}3.${PLAIN} 设置端口限速"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 端口管理"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 重置流量统计数据"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} 设置 Telegram 通知"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回上一页"
    echo -e ""
    if [[ -t 0 && -t 1 ]]; then
        printf '\033[s'
    fi
    while true; do
        read -t 5 -p "选项[0-6]: " c
        local read_status=$?
        if (( read_status >= 128 )); then
            if [[ -t 0 && -t 1 ]]; then
                refresh_traffic_values "$count"
            fi
            continue
        fi
        (( read_status != 0 )) && return
        echo -e ""
        case "$c" in
            1) [[ -t 0 && -t 1 ]] && refresh_traffic_values "$count" ;;
            2) set_traffic_quota; return ;;
            3) if [[ "$IS_OPENWRT" == "true" ]]; then echo -e "${YELLOW}OpenWrt 上暂不启用 tc 限速，以免与 SQM/QoS 冲突。${PLAIN}"; show_traffic; else set_port_limit; fi; return ;;
            4) manage_inbound_port; return ;;
            5) reset_traffic_menu; return ;;
            6) setup_tg_notify; return ;;
            0) menu; return ;;
            *) continue ;;
        esac
    done
}

# 光标停在菜单提示行；仅更新已显示的流量行，避免整屏闪烁。
refresh_traffic_values() {
    local count=$1 i port rx tx total rx_f tx_f total_f status_text limit l_bytes rate up quota_rx quota_tx quota_total
    for ((i=0; i<count; i++)); do
        quota_total=0
        port=$(jq -r ".inbounds[$i].listen_port" "$CONFIG_FILE")
        read -r rx tx <<< "$(get_port_traffic "$port")"
        total=$((rx + tx))
        rx_f=$(format_bytes "$rx")
        tx_f=$(format_bytes "$tx")
        total_f=$(format_bytes "$total")
        status_text="${PLAIN}正常${PLAIN}"
        if [[ -f "$WORKDIR/limit_${port}.conf" ]]; then
            limit=$(cat "$WORKDIR/limit_${port}.conf")
            l_bytes=$((limit * 1024 * 1024 * 1024))
            read -r quota_rx quota_tx <<< "$(get_quota_traffic "$port")"
            quota_total=$((quota_rx + quota_tx))
            if (( quota_total >= l_bytes )); then
                status_text="${RED}已停用${PLAIN}"
            else
                status_text="${YELLOW}限${limit}G${PLAIN}"
            fi
        fi
        if [[ -f "$WORKDIR/limit_rate_${port}.conf" ]] && (( ${l_bytes:-0} == 0 || quota_total < l_bytes )); then
            rate=$(cat "$WORKDIR/limit_rate_${port}.conf")
            if [[ "$status_text" == "${PLAIN}正常${PLAIN}" ]]; then
                status_text="${YELLOW}限速${rate}M${PLAIN}"
            else
                status_text="${status_text} ${YELLOW}限速${rate}M${PLAIN}"
            fi
        fi
        is_manually_closed "$port" && status_text="${PLAIN}端口已关闭${PLAIN}"
        up=$((2 * count + 15 - 2 * i))
        printf '\033[u\033[%dA\033[39G出↑ %-12s\033[59G入↓ %-12s\033[79G总: %-12s\033[99G\033[K%b\033[u' \
            "$up" "$tx_f" "$rx_f" "$total_f" "$status_text"
        l_bytes=0
    done
}

manage_inbound_port() {
    local count idx port tag name i
    count=$(jq '.inbounds | length' "$CONFIG_FILE")
    echo -e "${YELLOW}------------ 端口管理 ------------${PLAIN}"
    echo -e ""
    if (( count == 0 )); then
        echo -e "${YELLOW}暂无规则${PLAIN}"
        echo -e ""
        read -n 1 -s -r -p "按任意键返回..."
        echo -e ""
        echo -e ""
        show_traffic
        return
    fi
    for ((i=0; i<count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" "$CONFIG_FILE")
        port=$(jq -r ".inbounds[$i].listen_port" "$CONFIG_FILE")
        name="${tag}-${port}"
        [[ "$tag" == *"-${port}" ]] && name="$tag"
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${name}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -r -p "选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == 0 ]]; then show_traffic; return; fi
    if [[ ! "$idx" =~ ^[0-9]+$ ]] || (( idx < 1 || idx > count )); then
        echo -e "${RED}无效序号${PLAIN}"
        echo -e ""
        manage_inbound_port
        return
    fi
    port_action_menu "$((idx-1))"
}

port_action_menu() {
    local idx=$1 port status opt
    port=$(jq -r ".inbounds[$idx].listen_port" "$CONFIG_FILE")
    status="${GREEN}running${PLAIN}"
    ensure_block_chain
    sync_inbound_block "$port"
    if nft list chain inet sb_block input 2>/dev/null | grep -Eq "(tcp|udp) dport $port drop"; then
        status="${RED}stopped${PLAIN}"
    fi
    echo -e "${YELLOW}------------ 端口管理 ------------${PLAIN}"
    echo -e ""
    echo -e " 端口: ${port}  状态: ${status}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 打开端口"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 关闭端口"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-2]: " opt
    case "$opt" in
        1) echo -e ""; if open_inbound_port "$idx"; then
               if nft list chain inet sb_block input 2>/dev/null | grep -Eq "(tcp|udp) dport $port drop"; then
                   echo -e "${YELLOW}端口流量已达上限，暂无法打开。${PLAIN}"
               else
                   echo -e "${GREEN}端口已开启！${PLAIN}"
               fi
           else echo -e "${RED}操作失败${PLAIN}"; fi ;;
        2) echo -e ""; if close_inbound_port "$idx"; then
               echo -e "${GREEN}端口已关闭！${PLAIN}"
           else echo -e "${RED}操作失败${PLAIN}"; fi ;;
        0) echo -e ""; manage_inbound_port; return ;;
        *) port_action_menu "$idx"; return ;;
    esac
    echo -e ""
    read -n 1 -s -r -p "按任意键返回..."
    echo -e ""
    echo -e ""
    port_action_menu "$idx"
}

setup_tg_notify() {
    echo -e "${CYAN}------------ 设置 Telegram 通知 ------------${PLAIN}"
    echo -e ""
    if [[ -f "$TG_CONF" ]]; then
        source "$TG_CONF"
        echo -e "当前 Token: ${GREEN}${TG_BOT_TOKEN:0:10}******${PLAIN}"
        echo -e "当前 ChatID: ${GREEN}${TG_CHAT_ID}${PLAIN}"
    else
        echo -e "当前状态: ${YELLOW}未配置${PLAIN}"
    fi
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 配置/修改"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 测试消息"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 清除配置"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "选项[0-3]: " o
    echo -e ""
    case "$o" in
        1) 
           read -p "Token: " t
           read -p "ChatID: " c
           echo "TG_BOT_TOKEN=\"$t\"" > "$TG_CONF"
           echo "TG_CHAT_ID=\"$c\"" >> "$TG_CONF"
           echo -e "${GREEN}保存成功${PLAIN}"
           echo -e ""
           read -n 1 -s -r -p "按键返回..."
           echo -e ""
           setup_tg_notify 
           ;;
        2) 
           echo -e "${YELLOW}发送中...${PLAIN}"
           send_tg_msg "Sing-box 通知测试"
           echo -e "${GREEN}发送完成${PLAIN}"
           echo -e ""
           read -n 1 -s -r -p "按键返回..."
           echo -e ""
           setup_tg_notify 
           ;;
        3) 
           rm -f "$TG_CONF"
           echo -e "${GREEN}已清除${PLAIN}"
           echo -e ""
           read -n 1 -s -r -p "按键返回..."
           echo -e ""
           setup_tg_notify 
           ;;
        0) show_traffic ;;
        *) setup_tg_notify ;;
    esac
}

set_traffic_quota() {
    echo -e "${CYAN}------------ 设置流量限制 ------------${PLAIN}"
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    echo -e ""
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then show_traffic; return; fi
    real=$((idx-1))
    port=$(jq -r ".inbounds[$real].listen_port" $CONFIG_FILE)
    read -p "流量配额(GB, 0取消): " gb
    echo -e ""
    if [[ "$gb" == "0" ]]; then
        rm -f "$WORKDIR/limit_${port}.conf"
        sync_inbound_block "$port"
        sync_openwrt_firewall_ports
        echo -e "${YELLOW}已取消限制${PLAIN}"
    else
        echo "$gb" > "$WORKDIR/limit_${port}.conf"
        ensure_block_chain
        ensure_monitor_timer
        sync_inbound_block "$port"
        sync_openwrt_firewall_ports

        echo -e "${GREEN}设置完成 (已启动后台自动监控)${PLAIN}"
    fi
    echo -e ""
    read -n 1 -s -r -p "按键返回..."
    echo -e ""
    echo -e ""
    show_traffic
}

if [[ "$1" == "monitor" ]]; then
    init_nftables
    ensure_block_chain
    for file in $WORKDIR/limit_*.conf; do
        if [[ -f "$file" ]]; then
            port=${file#*limit_}
            port=${port%.conf}
            limit_gb=$(cat "$file")
            read rx tx <<< $(get_quota_traffic "$port")
            total=$((rx + tx))
            limit_bytes=$((limit_gb * 1024 * 1024 * 1024))
            if [[ $total -ge $limit_bytes ]]; then
                is_blocked=$(nft list chain inet sb_block input | grep -E "tcp dport $port drop|udp dport $port drop")
                if [[ -z "$is_blocked" ]]; then
                    name=$(jq -r --argjson p "$port" '.inbounds[] | select(.listen_port == $p) | .tag' $CONFIG_FILE)
                    used_h=$(format_bytes $total)
                    msg="🚨 [流量耗尽] 节点 ${name} (${port}) 已自动停止 (已用 ${used_h} / 限额 ${limit_gb}GB)"
                    send_tg_msg "$msg"
                fi
            fi
            sync_inbound_block "$port"
        fi
    done
    exit 0
fi

if [[ "$1" == "monitor_loop" ]]; then
    while true; do
        /bin/bash "$(readlink -f "${BASH_SOURCE[0]}")" monitor
        sleep 10
    done
fi

set_port_limit() {
    if [[ "$IS_OPENWRT" == "true" ]]; then
        echo -e "${YELLOW}OpenWrt 上暂不启用 tc 限速，以免与 SQM/QoS 冲突。${PLAIN}"
        return 1
    fi
    echo -e "${CYAN}------------ 设置端口限速 ------------${PLAIN}"
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    echo -e ""
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then show_traffic; return; fi
    real=$((idx-1))
    port=$(jq -r ".inbounds[$real].listen_port" $CONFIG_FILE)
    dev=$(ip route|grep default|head -n1|awk '{print $5}')
    read -p "限速(Mbps, 0取消): " limit
    echo -e ""
    tc filter del dev $dev parent 1:0 protocol ip prio 1 u32 match ip sport $port 0xffff >/dev/null 2>&1
    tc class del dev $dev parent 1:1 classid 1:$(printf "%x" $port) >/dev/null 2>&1
    if [[ "$limit" == "0" ]]; then
        rm -f "$WORKDIR/limit_rate_${port}.conf"
        echo -e "${YELLOW}已取消限速${PLAIN}"
    else
        if ! tc qdisc show dev $dev | grep -q "htb 1:"; then
             tc qdisc add dev $dev root handle 1: htb default 10
             tc class add dev $dev parent 1: classid 1:1 htb rate 1000mbit
        fi
        k=$((limit*1000))
        class_id="1:$(printf "%x" $port)"
        tc class add dev $dev parent 1:1 classid $class_id htb rate ${k}kbit ceil ${k}kbit
        tc filter add dev $dev protocol ip parent 1:0 prio 1 u32 match ip sport $port 0xffff flowid $class_id
        echo "$limit" > "$WORKDIR/limit_rate_${port}.conf"
        echo -e "${GREEN}设置完成${PLAIN}"
    fi
    echo -e ""
    read -n 1 -s -r -p "按键返回..."
    echo -e ""
    echo -e ""
    show_traffic
}

reset_traffic_menu() {
    echo -e "${CYAN}------------ 重置流量统计 ------------${PLAIN}"
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    echo -e ""
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        port=$(jq -r ".inbounds[$i].listen_port" $CONFIG_FILE)
        cron=$(crontab -l 2>/dev/null | grep "# reset_${port}")
        if [[ -n "$cron" ]]; then st="${YELLOW}每月$(echo $cron|awk '{print $3}')号重置${PLAIN}"; else st="${PLAIN}未设置自动${PLAIN}"; fi
        v_len=$(get_visual_length "$tag")
        pad_len=$((35 - v_len))
        if [[ $pad_len -lt 1 ]]; then pad_len=1; fi
        padding=$(get_padding "$pad_len")
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}${padding}(${st})"
        echo -e ""
    done
    echo -e " ${GREEN}$((count+1)).${PLAIN} 重置所有"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-$((count+1))]: " idx 
    echo -e ""
    if [[ "$idx" == "0" ]]; then show_traffic; return; fi
    if [[ "$idx" == "$((count+1))" ]]; then
        nft flush chain inet singbox_stats input_counter
        nft flush chain inet singbox_stats output_counter
        init_nftables
        echo -e "${GREEN}已重置所有${PLAIN}"
        echo -e "" 
        read -n 1 -s -r -p "按键返回..."
        echo -e ""
        echo -e ""
        reset_traffic_menu
        return
    fi
    real=$((idx-1))
    port=$(jq -r ".inbounds[$real].listen_port" $CONFIG_FILE)
    name=$(jq -r ".inbounds[$real].tag" $CONFIG_FILE)
    echo -e " ${GREEN}1.${PLAIN} 立即清零"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 设置自动重置日"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-2]: " op 
    echo -e ""
    if [[ "$op" == "0" ]]; then reset_traffic_menu; return; fi
    if [[ "$op" == "1" ]]; then
        ensure_block_chain
        # [Bug6 Fix] 循环按单个 handle 删除，避免一次性传多个 handle
        sb_nft_del_all sb_block       input          "tcp dport $port drop"
        sb_nft_del_all sb_block       input          "udp dport $port drop"
        sb_nft_del_all singbox_stats  input_counter  "tcp dport $port"
        sb_nft_del_all singbox_stats  output_counter "tcp sport $port"
        sb_nft_del_all singbox_stats  input_counter  "udp dport $port"
        sb_nft_del_all singbox_stats  output_counter "udp sport $port"
        nft add rule inet singbox_stats input_counter tcp dport $port counter
        nft add rule inet singbox_stats output_counter tcp sport $port counter
        nft add rule inet singbox_stats input_counter udp dport $port counter
        nft add rule inet singbox_stats output_counter udp sport $port counter
        sync_inbound_block "$port"
        sync_openwrt_firewall_ports
        echo -e "${GREEN}已清零${PLAIN}"
        echo -e "" 
        read -n 1 -s -r -p "按键返回..."
        echo -e ""
        echo -e ""
        reset_traffic_menu
    elif [[ "$op" == "2" ]]; then
        read -p "每月几号(1-31, 0关闭): " d
        echo -e ""
        (crontab -l 2>/dev/null | grep -v "# reset_${port}") | crontab -
        if [[ "$d" != "0" ]]; then
            # [Bug11 Fix] 使用 BASH_SOURCE 而非 $0
            self_path=$(readlink -f "${BASH_SOURCE[0]}")
            (crontab -l 2>/dev/null; echo "0 0 $d * * /bin/bash ${self_path} reset_port_exec $port \"$name\" >/dev/null 2>&1 # reset_${port}") | crontab -
        fi
        echo -e "${GREEN}设置成功${PLAIN}"
        echo -e "" 
        read -n 1 -s -r -p "按键返回..."
        echo -e ""
        echo -e ""
        reset_traffic_menu
    fi
}

sb_service_mgr() {
    echo -e "${CYAN}------------ sing-box 服务管理 ------------${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 启动"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 停止"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 重启"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 更新"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 日志"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-5]: " o
    echo -e ""
    case $o in 
        1) 
            [[ "$IS_OPENWRT" == "true" ]] && rm -f "$WORKDIR/.manual_service_stop"
            systemctl start sing-box
            echo -e "${GREEN}服务已启动${PLAIN}"
            echo -e ""
            read -n 1 -s -r -p "按任意键返回..."
            echo -e ""
            echo -e "" 
            sb_service_mgr 
            ;; 
        2) 
            systemctl stop sing-box
            [[ "$IS_OPENWRT" == "true" ]] && touch "$WORKDIR/.manual_service_stop"
            echo -e "${RED}服务已停止${PLAIN}"
            echo -e ""
            read -n 1 -s -r -p "按任意键返回..."
            echo -e ""
            echo -e "" 
            sb_service_mgr 
            ;; 
        3) 
            [[ "$IS_OPENWRT" == "true" ]] && rm -f "$WORKDIR/.manual_service_stop"
            systemctl restart sing-box
            echo -e "${GREEN}服务已重启${PLAIN}"
            echo -e ""
            read -n 1 -s -r -p "按任意键返回..."
            echo -e ""
            echo -e "" 
            sb_service_mgr 
            ;; 
        4) update_sb_core; sb_service_mgr ;;
        5) 
            # 这里去掉了 -f (实时)，改成了 -n 100 (显示最后100行)，否则无法按键返回
            journalctl -u sing-box -n 100 --no-pager
            
            echo -e "" # 日志输出完后空一行
            read -n 1 -s -r -p "按任意键返回..."
            echo -e "" # 结束按键读取的光标
            echo -e "" # 【关键】下方空一行
            sb_service_mgr 
            ;; 
        0) menu ;; 
        *) echo -e "${RED}无效选择${PLAIN}"; sleep 1; sb_service_mgr ;; 
    esac
}

script_mgr() {
    echo -e " ${GREEN}1.${PLAIN} 开启 BBR"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更新脚本"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 卸载脚本"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-3]: " o
    echo -e ""
    case "$o" in
        1) 
             if [[ "$IS_OPENWRT" == "true" ]]; then
                 echo -e "${YELLOW}OpenWrt 上不修改全局队列算法，以免影响 SQM/QoS。${PLAIN}"
                 return 1
             fi
             if ! grep -q "net.core.default_qdisc=fq" /etc/sysctl.conf; then echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf; fi
             if ! grep -q "net.ipv4.tcp_congestion_control=bbr" /etc/sysctl.conf; then echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf; fi
             sysctl -p >/dev/null 2>&1
             if sysctl net.ipv4.tcp_congestion_control | grep -q "bbr"; then echo -e "${GREEN}BBR+FQ 开启成功！${PLAIN}"; else echo -e "${RED}开启失败，请检查内核版本是否 >= 4.9${PLAIN}"; fi
             ;;
        2) 
            echo -e "${GREEN}正在更新脚本...${PLAIN}"
            echo -e ""
            # 覆盖真实运行路径；OpenWrt 仅刷新独立实例的快捷命令。
            current_script=$(readlink -f "${BASH_SOURCE[0]}")
            if [[ -z "$current_script" ]]; then
                current_script="$(pwd)/singbox.sh"
            fi
            tmp_script="${current_script}.new"
            if { if [[ "$IS_OPENWRT" == "true" ]]; then
                     curl -fL --retry 2 -o "$tmp_script" "https://raw.githubusercontent.com/SHINYUZ/sing-box/main/singbox.sh"
                 else
                     wget -N --no-check-certificate -O "$tmp_script" "https://raw.githubusercontent.com/SHINYUZ/sing-box/main/singbox.sh"
                 fi; } \
               && [[ -s "$tmp_script" ]] \
               && head -n 1 "$tmp_script" | grep -q "^#!" \
               && /bin/bash -n "$tmp_script" \
               && { [[ "$IS_OPENWRT" != "true" ]] ||
                    { grep -q 'OPENWRT_SERVICE="singbox-nodes"' "$tmp_script" &&
                      grep -q 'WORKDIR="/etc/singbox-nodes"' "$tmp_script"; }; }; then
                mv "$tmp_script" "$current_script"
                chmod +x "$current_script"
                if [[ -f "$WORKDIR/.shortcut_fixed" && "$(readlink -f "$SB_SHORTCUT")" == "$current_script" ]]; then
                    ln -sf "$current_script" "$SB_SHORTCUT"
                fi
                echo -e "${GREEN}更新成功！正在重启脚本...${PLAIN}"
                echo -e ""
                sleep 1
                exec /bin/bash "$current_script"
            else
                rm -f "$tmp_script"
                if [[ "$IS_OPENWRT" == "true" ]]; then
                    echo -e "${RED}更新失败：下载、语法检查未通过，或 GitHub 脚本尚未包含 OpenWrt 适配。${PLAIN}"
                else
                    echo -e "${RED}更新失败！请检查网络连接，或手动下载脚本。${PLAIN}"
                fi
                echo -e ""
                read -n 1 -s -r -p "按任意键返回..."
                echo -e ""
                echo -e ""
            fi
            ;;
        3) uninstall ;;
    esac
    menu
}

uninstall() {
    # === 关键修复：第一步就获取脚本的绝对路径 ===
    # 使用 ${BASH_SOURCE[0]} 比 $0 更可靠，兼容 source 运行模式
    current_script=$(readlink -f "${BASH_SOURCE[0]}")

    read -p "确认卸载? (y/n): " c
    if [[ "$c" == "y" ]]; then
        echo -e "" 
        if [[ "$IS_OPENWRT" == "true" ]]; then
            local section fw_changed=false
            if [[ -n "$(uci changes firewall 2>/dev/null)" ]]; then
                echo -e "${YELLOW}防火墙还有未提交的其他修改；为避免一起提交，已取消卸载。请先自行处理这些修改。${PLAIN}"
                return 1
            fi
            if [[ -f "$WORKDIR/.script_openwrt_monitor" ]]; then
                "/etc/init.d/$OPENWRT_MONITOR_SERVICE" stop >/dev/null 2>&1
                "/etc/init.d/$OPENWRT_MONITOR_SERVICE" disable >/dev/null 2>&1
                rm -f "/etc/init.d/$OPENWRT_MONITOR_SERVICE"
            fi
            for section in $(uci -q show firewall | sed -n 's/^firewall\.\(sbn_node_[0-9]*\)=rule$/\1/p'); do
                if [[ "$(uci -q get "firewall.${section}.name")" == "singbox-nodes port ${section#sbn_node_}" ]]; then
                    uci -q delete "firewall.$section" || return 1
                    fw_changed=true
                fi
            done
            if [[ "$fw_changed" == "true" ]]; then
                uci commit firewall && /etc/init.d/firewall reload || return 1
            fi
        fi
        
        # 1. 停止并禁用 Sing-box 服务
        systemctl stop sing-box
        systemctl disable sing-box
        
        # 2. 删除 Sing-box 核心文件、配置和证书
        rm -rf "$WORKDIR"
        if [[ "$IS_OPENWRT" == "true" ]]; then
            rm -f "/etc/init.d/$OPENWRT_SERVICE"
        else
            rm -f /etc/systemd/system/sing-box.service
        fi
        if [[ "$(readlink -f "$SB_SHORTCUT")" == "$current_script" ]]; then
            rm -f "$SB_SHORTCUT"
        fi
        if [[ "$IS_OPENWRT" == "true" && -L /usr/bin/sbn &&
              "$(readlink -f /usr/bin/sbn)" == "$current_script" ]]; then
            rm -f /usr/bin/sbn
        fi
        rm -f "$WORKDIR/.shortcut_fixed"
        
        # 3. 如果安装了 Caddy，一并清理
        if [[ "$IS_OPENWRT" != "true" && -f "$CADDY_BIN" ]]; then
            systemctl stop caddy
            systemctl disable caddy
            rm -f /etc/systemd/system/caddy.service
            rm -f "$CADDY_BIN"
            rm -rf /etc/caddy
            rm -rf /root/.local/share/caddy
        fi
        
        # 4. 清理防火墙规则
        nft delete table inet singbox_stats >/dev/null 2>&1
        nft delete table inet sb_block >/dev/null 2>&1
        
        # 5. 清理定时任务
        # 使用刚才保存的 current_script 变量
        if command -v crontab &> /dev/null; then
             crontab -l 2>/dev/null | grep -v "$current_script" | crontab -
        fi

        if [[ "$IS_OPENWRT" != "true" ]]; then
            systemctl disable --now singbox-traffic.timer >/dev/null 2>&1
            rm -f "$MONITOR_SERVICE"
            rm -f "$MONITOR_TIMER"
            systemctl daemon-reload
        fi

        echo -e "" 
        echo -e "${GREEN}卸载完成 (全部清理)${PLAIN}"
        echo -e "" 
        
        # 6. 删除脚本自身
        # 双重保险：既删除计算出的路径，也尝试删除当前目录下的同名文件
        rm -f "$current_script"
        if [[ "$IS_OPENWRT" != "true" ]]; then rm -f "singbox.sh"; fi
        
        exit 0
    else
        echo -e "" 
        script_mgr 
    fi
}

if [[ "$1" == "reset_port_exec" ]]; then
    init_nftables
    ensure_block_chain
    # 仅更新限额周期的起点，不清空节点累计流量的 nftables 计数器。
    read -r reset_rx reset_tx <<< "$(get_port_traffic "$2")"
    if ! printf '%s %s\n' "$reset_rx" "$reset_tx" > "$WORKDIR/quota_baseline_${2}.conf.tmp" ||
       ! mv "$WORKDIR/quota_baseline_${2}.conf.tmp" "$WORKDIR/quota_baseline_${2}.conf"; then
        echo "无法保存端口 $2 的流量限额周期起点" >&2
        exit 1
    fi
    sync_inbound_block "$2"
    sync_openwrt_firewall_ports
    send_tg_msg "🔔 [流量重置] 节点 $3 ($2) 已自动重置"
    exit 0
fi

# [Bug5 Fix] 已移除此处重复的 monitor 块（完整版在上方 set_traffic_quota 之后）

ipv_menu() {
    echo -e "${CYAN}------------ IPv4/IPv6 优先级与策略 ------------${PLAIN}"
    echo -e ""
    global_s=$(jq -r '.outbounds[] | select(.tag == "direct") | .domain_resolver.strategy // "默认(prefer_ipv4)"' $CONFIG_FILE)
    echo -e " 当前全局默认: ${YELLOW}${global_s}${PLAIN}"
    echo -e ""
    echo -e " ${GREEN}1.${PLAIN} 修改全局默认: 优先 IPv4"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 修改全局默认: 优先 IPv6"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 指定节点 --> 强制 IPv4"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 指定节点 --> 强制 IPv6"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 查看节点偏好配置"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} 重置节点设置"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 返回主菜单"
    echo -e ""
    read -p "请选择[0-6]: " opt
    echo -e ""
    case "$opt" in
        1) set_global_strategy "prefer_ipv4" ;;
        2) set_global_strategy "prefer_ipv6" ;;
        3) set_node_strategy "ipv4-out" ;;
        4) set_node_strategy "ipv6-out" ;;
        5) view_node_strategy ;;
        6) clear_node_strategy ;;
        0) menu ;;
        *) ipv_menu ;;
    esac
}

set_global_strategy() {
    strategy=$1
    jq --arg s "$strategy" '(.outbounds[] | select(.tag == "direct")).domain_resolver = {"server":"local-dns","strategy":$s}' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}全局策略已设置为: $strategy${PLAIN}"
    echo -e ""
    sleep 1
    ipv_menu
}

set_node_strategy() {
    target_outbound=$1 
    echo -e "请选择要设置的入站节点 (Inbound):"
    echo -e ""
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    if [[ "$count" -eq 0 ]]; then echo -e "${RED}无节点${PLAIN}"; sleep 1; ipv_menu; return; fi
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then ipv_menu; return; fi
    if [[ ! "$idx" =~ ^[0-9]+$ ]] || [[ "$idx" -lt 1 ]] || [[ "$idx" -gt "$count" ]]; then ipv_menu; return; fi
    inbound_tag=$(jq -r ".inbounds[$((idx-1))].tag" $CONFIG_FILE)
    jq --arg t "$inbound_tag" 'del(.route.rules[] | select(.inbound[0] == $t))' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    new_rule="{ \"inbound\": [\"$inbound_tag\"], \"outbound\": \"$target_outbound\" }"
    jq --argjson r "$new_rule" '.route.rules = [$r] + .route.rules' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}设置成功: [${inbound_tag}] -> [${target_outbound}]${PLAIN}"
    echo -e ""
    sleep 1
    ipv_menu
}

clear_node_strategy() {
    echo -e "请选择要重置的入站节点 (Inbound):"
    echo -e ""
    count=$(jq '.inbounds | length' $CONFIG_FILE)
    for ((i=0; i<$count; i++)); do
        tag=$(jq -r ".inbounds[$i].tag" $CONFIG_FILE)
        echo -e " ${GREEN}$((i+1)).${PLAIN} ${tag}"
        echo -e ""
    done
    echo -e " ${GREEN}0.${PLAIN} 返回"
    echo -e ""
    read -p "请选择[0-$count]: " idx
    echo -e ""
    if [[ "$idx" == "0" ]]; then ipv_menu; return; fi
    if [[ ! "$idx" =~ ^[0-9]+$ ]] || [[ "$idx" -lt 1 ]] || [[ "$idx" -gt "$count" ]]; then ipv_menu; return; fi
    inbound_tag=$(jq -r ".inbounds[$((idx-1))].tag" $CONFIG_FILE)
    jq --arg t "$inbound_tag" 'del(.route.rules[] | select(.inbound[0] == $t))' $CONFIG_FILE > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" $CONFIG_FILE
    apply_config
    echo -e "${GREEN}已重置节点 [${inbound_tag}] 为默认策略${PLAIN}"
    echo -e ""
    sleep 1
    ipv_menu
}

view_node_strategy() {
    echo -e "---------------- 当前节点偏好列表 ----------------"
    echo -e ""
    echo -e "[强制 IPv4 的节点]:"
    v4_nodes=$(jq -r '.route.rules[] | select(.outbound=="ipv4-out") | .inbound[]' $CONFIG_FILE 2>/dev/null)
    if [[ -z "$v4_nodes" ]]; then echo -e " (无)"; else echo "$v4_nodes" | while read n; do echo -e " - ${SKY}$n${PLAIN}"; done; fi
    echo -e ""
    echo -e "[强制 IPv6 的节点]:"
    v6_nodes=$(jq -r '.route.rules[] | select(.outbound=="ipv6-out") | .inbound[]' $CONFIG_FILE 2>/dev/null)
    if [[ -z "$v6_nodes" ]]; then echo -e " (无)"; else echo "$v6_nodes" | while read n; do echo -e " - ${SKY}$n${PLAIN}"; done; fi
    echo -e ""
    echo -e "------------------------------------------------"
    echo -e ""
    read -n 1 -s -r -p "按任意键返回..."
    echo -e ""
    echo -e ""
    ipv_menu
}

menu() {
    FROM_MODIFY=false
    VIEW_ONLY=false
    check_root
    check_dependencies || return 1
    create_shortcut
    init_nftables
    # 首次进入脚本时安装开机/周期监控，页面关闭后内核仍继续计数。
    if [[ "$MONITOR_INITIALIZED" != "true" ]]; then
        if ensure_monitor_timer; then
            MONITOR_INITIALIZED=true
        else
            if [[ "$IS_OPENWRT" == "true" ]]; then
                echo -e "${YELLOW}警告：流量监控服务未能启动，请检查 $OPENWRT_MONITOR_SERVICE。${PLAIN}"
            else
                echo -e "${YELLOW}警告：流量监控定时任务未能启动，重启后需检查 singbox-traffic.timer${PLAIN}"
            fi
        fi
    fi
    show_banner
    echo -e " ${GREEN}1.${PLAIN} 添加配置"
    echo -e ""
    echo -e " ${GREEN}2.${PLAIN} 更改配置"
    echo -e ""
    echo -e " ${GREEN}3.${PLAIN} 查看配置"
    echo -e ""
    echo -e " ${GREEN}4.${PLAIN} 删除配置"
    echo -e ""
    echo -e " ${GREEN}5.${PLAIN} 分流规则管理"
    echo -e ""
    echo -e " ${GREEN}6.${PLAIN} IPv4/IPv6 优先级与策略"
    echo -e ""
    echo -e " ${GREEN}7.${PLAIN} 配置流量使用情况"
    echo -e "" 
    echo -e " ${GREEN}8.${PLAIN} sing-box管理"
    echo -e ""
    echo -e " ${GREEN}9.${PLAIN} 脚本管理"
    echo -e ""
    echo -e " ${GREEN}0.${PLAIN} 退出"
    echo -e ""
    read -p "请输入选项[0-9]: " choice
    echo -e ""
    case "$choice" in 
        1) add_config ;; 
        2) modify_config ;; 
        3) view_config ;; 
        4) del_config ;; 
        5) route_menu ;; 
        6) ipv_menu ;; 
        7) show_traffic ;; 
        8) sb_service_mgr ;; 
        9) script_mgr ;; 
        0) 
           if [[ "$NEED_RELOAD" == "true" ]]; then
               exec bash -l
           else
               exit 0
           fi
           ;; 
        *) menu ;; 
    esac
}

# 判断当前脚本是不是通过快捷命令运行的。
if [[ "$0" == *"/sb" ]]; then
    echo -e ""
fi

menu

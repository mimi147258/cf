#!/bin/sh

WORK_DIR="/root/cf"
BIN_NAME="edge-agent"
SVC_NAME="edge-agent"

CF_BIN="$WORK_DIR/$BIN_NAME"
CF_SVC="/etc/systemd/system/${SVC_NAME}.service"

# 1. 基础环境检查
check_env() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "错误：请使用 root 用户运行此脚本！"
        exit 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "错误：当前系统未检测到 systemctl (systemd)，不支持此脚本管理服务。"
        exit 1
    fi
}

# 2. 安装依赖
install_deps() {
    need_pkg=""
    command -v curl >/dev/null 2>&1 || need_pkg="$need_pkg curl"
    if [ -n "$need_pkg" ]; then
        echo "正在安装缺失的基础工具:$need_pkg ..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y && apt-get install -y $need_pkg
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y $need_pkg
        elif command -v yum >/dev/null 2>&1; then
            yum install -y $need_pkg
        else
            echo "无法自动安装依赖，请手动安装:$need_pkg"
            return 1
        fi
    fi
    return 0
}

# 3. 检测系统架构
detect_arch() {
    raw_arch=$(uname -m)
    case "$raw_arch" in
        x86_64|amd64)
            ARCH="amd64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            echo "错误：不支持的 CPU 架构 ($raw_arch)，仅支持 amd64/x86_64 和 arm64/aarch64。"
            return 1
            ;;
    esac
    return 0
}

# 4. 选项 1：安装
do_install() {
    install_deps || return 1
    detect_arch || return 1

    echo "========================================"
    echo " 检测到系统架构: $ARCH"
    echo " 安装目录: $WORK_DIR"
    echo " 二进制文件: $CF_BIN"
    echo " 系统服务: ${SVC_NAME}.service"
    echo "========================================"

    # 如果已有旧服务运行，先停止，防止覆盖二进制时报错 Text file busy
    systemctl stop "$SVC_NAME" 2>/dev/null || true
    mkdir -p "$WORK_DIR"

    # 下载二进制文件
    echo "[1/3] 正在下载二进制文件 ($ARCH)..."
    CF_URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}"
    if ! curl -fL "$CF_URL" -o "$CF_BIN"; then
        echo "下载失败：$CF_URL"
        return 1
    fi
    chmod +x "$CF_BIN"
    echo "下载完成：$CF_BIN"

    # 获取用户输入
    echo "[2/3] 配置参数..."
    while true; do
        printf "请输入 Cloudflare Tunnel Token (可粘贴整段命令或 eyJ... 字符串): "
        read -r RAW_TOKEN
        CF_TOKEN=$(printf '%s' "$RAW_TOKEN" | tr -d "\r\n\"'" | awk '{print $NF}')
        if [ -z "$CF_TOKEN" ]; then
            echo "Token 不能为空，请重新输入！"
        else
            break
        fi
    done

    printf "请选择隧道协议: [1] http2 (推荐，防NAT/LXD容器断UDP) [2] auto (默认QUIC) [默认 1]: "
    read -r PROTO_CHOICE
    if [ "$PROTO_CHOICE" = "2" ]; then
        CF_ARGS="tunnel --no-autoupdate run --token $CF_TOKEN"
        CF_PROTO="auto"
    else
        CF_ARGS="tunnel --no-autoupdate --protocol http2 run --token $CF_TOKEN"
        CF_PROTO="http2"
    fi

    # 写入 systemd 服务文件
    echo "[3/3] 正在创建并启动系统自启动服务..."
    cat << EOF > "$CF_SVC"
[Unit]
Description=Edge Network Agent
After=network.target

[Service]
Type=simple
ExecStart=$CF_BIN $CF_ARGS
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable --now "$SVC_NAME"

    echo ""
    echo "安装并启动完成！(协议: $CF_PROTO)"
    systemctl --no-pager status "$SVC_NAME" | grep -E "●|Active:"
}

# 5. 选项 2：管理服务（启动 / 停止 / 重启 / 状态 / 日志）
do_manage() {
    if [ ! -f "$CF_SVC" ]; then
        echo "未检测到系统服务文件，请先执行选项 1 进行安装！"
        return 1
    fi

    while true; do
        echo ""
        echo "------ 服务管理 ($SVC_NAME) ------"
        echo "1. 启动服务"
        echo "2. 停止服务"
        echo "3. 重启服务"
        echo "4. 查看运行状态"
        echo "5. 查看实时日志 (Ctrl+C 退出)"
        echo "0. 返回主菜单"
        printf "请选择 [0-5]: "
        read -r sub_choice

        case "$sub_choice" in
            1)
                systemctl start "$SVC_NAME"
                echo "已发送启动指令。"
                systemctl --no-pager status "$SVC_NAME" | grep -E "●|Active:"
                ;;
            2)
                systemctl stop "$SVC_NAME"
                echo "已停止服务。"
                ;;
            3)
                systemctl daemon-reload
                systemctl restart "$SVC_NAME"
                echo "已重启服务。"
                systemctl --no-pager status "$SVC_NAME" | grep -E "●|Active:"
                ;;
            4)
                systemctl --no-pager status "$SVC_NAME"
                ;;
            5)
                journalctl -u "$SVC_NAME" -f
                ;;
            0)
                break
                ;;
            *)
                echo "无效选项，请重新输入。"
                ;;
        esac
    done
}

# 6. 选项 3：彻底卸载
do_uninstall() {
    printf "警告：确定要停止服务并彻底删除 %s 及所有配置和自启动文件吗？[y/N]: " "$WORK_DIR"
    read -r confirm
    case "$confirm" in
        y|Y|yes|YES)
            echo "正在停止并禁用服务..."
            systemctl stop "$SVC_NAME" 2>/dev/null || true
            systemctl disable "$SVC_NAME" 2>/dev/null || true
            echo "正在删除自启动文件..."
            rm -f "$CF_SVC"
            systemctl daemon-reload
            echo "正在删除二进制文件与配置目录 ($WORK_DIR)..."
            rm -rf "$WORK_DIR"
            echo "卸载完成！所有二进制文件、配置及系统服务已清除。"
            ;;
        *)
            echo "已取消卸载。"
            ;;
    esac
}

# 主菜单
main() {
    check_env
    while true; do
        echo ""
        echo "========================================"
        echo "  $SVC_NAME 管理脚本"
        echo "========================================"
        echo "  1. 安装 $BIN_NAME (到 $WORK_DIR)"
        echo "  2. 启动 / 停止 / 重启 / 查看日志"
        echo "  3. 卸载并彻底删除二进制、配置及自启动文件"
        echo "  0. 退出脚本"
        echo "========================================"
        printf "请输入选项 [1/2/3/0]: "
        read -r choice

        case "$choice" in
            1) do_install ;;
            2) do_manage ;;
            3) do_uninstall ;;
            0)
                echo "退出脚本。"
                exit 0
                ;;
            *)
                echo "输入有误，请输入 1、2、3 或 0。"
                ;;
        esac
    done
}

main

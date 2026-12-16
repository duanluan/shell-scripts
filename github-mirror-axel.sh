#! /bin/bash
#===============================================================
# title:         github-mirror-axel.sh
# description:   一个 axel 包装脚本，用于通过镜像加速 GitHub 下载
# author:        duanluan<duanluan@outlook.com>
# date:          2026-12-16
# version:       v3.7
# usage:         github-mirror-axel.sh <output_file> <url>
#
# description_zh:
#   此脚本旨在替换或包装下载工具（如 axel）。
#   它会检查传入的 URL ($2)。如果 URL 是 github.com 或 raw.githubusercontent.com 域名，
#   它会从一个预定义的列表中随机选择一个镜像（支持 'prefix' 和 'replace' 模式）
#   来加速下载。其他 URL 则保持不变。
#
# changelog:
#   v3.7 (2026-12-16)：
#     - 修复: 低速检测改用文件已分配块数，避免 axel 多连接稀疏写入时误判正常下载为低速
#     - 修复: 切换镜像和失败时保留 .part 与 .st 并跨镜像续传，不再删除已下载进度
#     - 修复: 移除 axel 的 -k 参数（它表示跳过 HTTPS 证书校验，不是保留断点）
#     - 调整: 每个镜像最多尝试一次，直连最多尝试两次；141 仅确认文件完整时按成功处理
#     - 修复: 自更新改用唯一临时文件、curl --fail、bash -n 校验和原子替换；版本号按段比较
#   v3.6 (2026-07-07)：自我更新完成后，自动继续执行原下载参数
#   v3.5 (2026-07-03)：commit patch 直接使用原始 GitHub 地址；镜像全部失败后再尝试原始地址
#   v3.4 (2026-04-18)：修复 axel 下载到 100% 后以 141(SIGPIPE) 退出时被误判失败的问题
#   v3.3 (2026-02-03)：直连出现错误就不重试
#   v3.2 (2026-01-04)：直连且出现 403/404 错误，直接终止，不再尝试镜像
#   v3.0 (2025-12-30)：自我更新功能，运行 --self-update 即可通过镜像检测并更新脚本自身
#   v2.5 (2025-12-30)：
#     - 修复: 启动时若存在同名文件但无进度文件(.st)，会导致 axel 报错退出的问题 (改为自动备份旧文件)
#     - 修复: 非镜像（直连）模式下不再触发低速自动切换，避免非 GitHub 链接因网速慢被误杀
#   v2.4 (2025-12-22)：支持 raw.githubusercontent.com 域名的代理加速
#   v2.3 (2025-12-14)：
#     - 修复: 增加“兜底机制”，最后一次重试时即使速度慢也不中断，防止下载失败
#     - 优化: 延长速度检测窗口 (5s -> 15s) 以减少网络波动导致的误判
#     - 调整: 降低最低速度阈值 (100KB/s -> 50KB/s)，增加默认重试次数
#   v2.2 (2025-12-13)：
#     - 新增: 低速自动切换功能 (若5秒内均速 < 100KB/s 则重试)
#     - 新增: 智能重试机制 (最大2次，且自动避开刚刚失败的镜像)
#     - 优化: 恢复 axel 原生进度条显示 (监控逻辑静默运行)
#   v2.1 (2025-12-13)：
#     - 给变量添加引号，解决文件名或 URL 包含空格/特殊字符时的报错
#     - 移除 axel 硬编码路径 (/usr/bin/axel -> axel)，提高系统兼容性
#     - 增加代理列表判空检查，防止列表为空时脚本崩溃
#   v2.0 (2025-11-09)：引入多镜像随机选择，支持 "prefix" (前缀) 和 "replace" (替换) 两种镜像模式
#   v1.0 (2025-10-21)：初始版本，硬编码 gh-proxy.com
#===============================================================

# $1: 本地输出文件名
# $2: 原始下载 URL

OUTPUT_FILE="$1"
ORIGINAL_URL="$2"
MIN_SPEED_KB=50        # 最低速度阈值 KB/s
CHECK_INTERVAL=15      # 检查间隔 (秒)

# 更新相关配置
UPDATE_SOURCE_URL="https://raw.githubusercontent.com/duanluan/shell-scripts/refs/heads/main/github-mirror-axel.sh"
LAST_CHECK_FILE="$HOME/.cache/github-mirror-axel.last_check"
CHECK_COOLDOWN=86400  # 冷却时间：24小时 (秒)

# ===================================================
# 辅助函数: 获取文件大小 (兼容 Linux 和 macOS)
# ===================================================
get_file_size() {
    if [ ! -f "$1" ]; then echo 0; return; fi
    # macOS (BSD) 使用 -f %z, Linux 使用 -c %s
    if [[ "$OSTYPE" == "darwin"* ]]; then
        stat -f %z "$1"
    else
        stat -c %s "$1"
    fi
}

get_allocated_bytes() {
    if [ ! -f "$1" ]; then echo 0; return; fi
    local blocks
    # 已分配块数（512 字节单位）能反映真实写入量，稀疏空洞不计入
    if [[ "$OSTYPE" == "darwin"* ]]; then
        blocks=$(stat -f %b "$1" 2>/dev/null || echo 0)
    else
        blocks=$(stat -c %b "$1" 2>/dev/null || echo 0)
    fi
    if ! [[ "$blocks" =~ ^[0-9]+$ ]]; then
        blocks=0
    fi
    echo $((blocks * 512))
}

get_remote_file_size() {
    local url="$1"
    local size

    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi

    size=$(curl -fsSLI --connect-timeout 10 --max-time 30 "$url" 2>/dev/null \
        | tr -d '\r' \
        | awk 'BEGIN{IGNORECASE=1} /^HTTP\//{cl=""; next} /^Content-Length:/{cl=$2} END{if (cl ~ /^[0-9]+$/ && cl > 0) print cl}')

    if [ -n "$size" ]; then
        echo "$size"
        return 0
    fi

    return 1
}

is_download_complete() {
    local path="$1"
    local url="$2"
    local local_size
    local remote_size

    if [ ! -f "$path" ]; then
        return 1
    fi

    # 仍有进度文件说明 axel 还没下完或还没完成收尾
    if [ -f "$path.st" ]; then
        return 1
    fi

    local_size=$(get_file_size "$path")
    if ! [[ "$local_size" =~ ^[0-9]+$ ]] || [ "$local_size" -le 0 ]; then
        return 1
    fi

    remote_size=$(get_remote_file_size "$url" || true)
    if [ -z "$remote_size" ]; then
        # 拿不到远端大小时无法确认文件完整，不按成功处理
        return 1
    fi

    if [ "$local_size" -eq "$remote_size" ]; then
        return 0
    fi

    return 1
}

# ===================================================
# GitHub 镜像代理列表
# 格式: "类型:URL"
# 类型:
#   - prefix:  前缀模式 (例如: https://gh-proxy.com/https://github.com/...)
#   - replace: 替换模式 (例如: https://bgithub.xyz/user/repo...)
#
# 你可以按需添加或修改这个列表
# ===================================================
declare -a proxies=(
    "prefix:https://gh-proxy.com/"
    "prefix:https://ghproxy.net/"
    "prefix:https://ghfast.top/"
    "prefix:https://fastgit.cc/"
    # "replace:https://bgithub.xyz/"
    # 在这里添加更多...
)

# ===================================================
# 自我更新检查逻辑
# ===================================================
is_version_newer() {
    local local_ver="${1#v}"
    local remote_ver="${2#v}"
    awk -v l="$local_ver" -v r="$remote_ver" 'BEGIN {
        nl = split(l, L, ".");
        nr = split(r, R, ".");
        n = (nl > nr ? nl : nr);
        for (i = 1; i <= n; i++) {
            lv = (i <= nl ? L[i] + 0 : 0);
            rv = (i <= nr ? R[i] + 0 : 0);
            if (rv > lv) exit 0;
            if (rv < lv) exit 1;
        }
        exit 1;
    }'
}

check_self_update() {
    local force_check=$1
    shift
    local current_time last_check elapsed current_ver num_proxies random_index selected_entry
    local p_type p_url target_url tmp_script remote_ver install_tmp

    current_time=$(date +%s)

    # ---------------------------------------------------
    # 冷却检查逻辑
    # ---------------------------------------------------
    if [ "$force_check" != "true" ]; then
        if [ -f "$LAST_CHECK_FILE" ]; then
            last_check=$(cat "$LAST_CHECK_FILE" 2>/dev/null)
            if [[ "$last_check" =~ ^[0-9]+$ ]]; then
                elapsed=$((current_time - last_check))
                if [ "$elapsed" -ge 0 ] && [ "$elapsed" -lt "$CHECK_COOLDOWN" ]; then
                    # 仍在冷却时间内，跳过自动检查
                    return
                fi
            fi
        fi
    fi

    echo "🔍 正在检查更新..."

    # 获取当前版本
    current_ver=$(grep -m1 "# version:" "$0" | awk '{print $3}')

    # 随机选择一个代理来加速更新检测
    num_proxies=${#proxies[@]}
    selected_entry=""
    if [ "$num_proxies" -gt 0 ]; then
        random_index=$((RANDOM % num_proxies))
        selected_entry="${proxies[$random_index]}"
    fi

    # 构建代理 URL
    target_url="$UPDATE_SOURCE_URL"
    p_url="直连"
    if [ -n "$selected_entry" ]; then
        p_type=$(echo "$selected_entry" | cut -d':' -f1)
        p_url=$(echo "$selected_entry" | cut -d':' -f2-)
        if [ "$p_type" = "prefix" ]; then
            target_url="${p_url}${UPDATE_SOURCE_URL}"
        elif [ "$p_type" = "replace" ]; then
            target_url="${p_url}$(echo "$UPDATE_SOURCE_URL" | cut -f4- -d'/')"
        fi
    fi

    echo "☁️ 正在从远端获取版本信息 (代理: ${p_url})..."

    # 准备缓存目录
    mkdir -p "$(dirname "$LAST_CHECK_FILE")"

    # 下载到唯一临时文件
    tmp_script=$(mktemp "${TMPDIR:-/tmp}/github-mirror-axel.sh.XXXXXX") || {
        echo "❌ 检查更新失败：无法创建临时文件。"
        if [ "$force_check" = "true" ]; then exit 1; fi
        return
    }

    if ! curl -fsSL --connect-timeout 10 -o "$tmp_script" "$target_url"; then
        echo "❌ 检查更新失败：无法下载脚本文件。"
        rm -f "$tmp_script"
        # 即使失败也记录时间，避免频繁报错
        echo "$current_time" > "$LAST_CHECK_FILE"
        if [ "$force_check" = "true" ]; then exit 1; fi
        return
    fi

    # 记录最后检查时间
    echo "$current_time" > "$LAST_CHECK_FILE"

    # 提取远程版本并校验脚本完整性
    remote_ver=$(grep -m1 "# version:" "$tmp_script" | awk '{print $3}')
    if [ -z "$remote_ver" ] || ! bash -n "$tmp_script" >/dev/null 2>&1; then
        echo "❌ 检查更新失败：下载到的脚本无效。"
        rm -f "$tmp_script"
        if [ "$force_check" = "true" ]; then exit 1; fi
        return
    fi

    # 比较版本号
    if is_version_newer "$current_ver" "$remote_ver"; then
        echo "🎉 发现新版本: $remote_ver (当前: $current_ver)"
        echo "📦 正在更新..."
        install_tmp=$(mktemp "${0}.tmp.XXXXXX") || {
            echo "❌ 更新失败：无法创建临时文件。"
            rm -f "$tmp_script"
            if [ "$force_check" = "true" ]; then exit 1; fi
            return
        }
        if ! cp "$tmp_script" "$install_tmp" || ! bash -n "$install_tmp" >/dev/null 2>&1; then
            echo "❌ 更新失败：写入新脚本失败。"
            rm -f "$install_tmp" "$tmp_script"
            if [ "$force_check" = "true" ]; then exit 1; fi
            return
        fi
        chmod +x "$install_tmp"
        if ! mv -f "$install_tmp" "$0"; then
            echo "❌ 更新失败：无法替换当前脚本: $0"
            rm -f "$install_tmp" "$tmp_script"
            if [ "$force_check" = "true" ]; then exit 1; fi
            return
        fi
        rm -f "$tmp_script"
        if [ "$force_check" = "true" ]; then
            echo "✅ 更新成功！请重新运行脚本。"
            exit 0
        fi
        echo "✅ 更新成功！继续执行原参数..."
        exec "$0" "$@"
        echo "❌ 无法重新执行更新后的脚本: $0"
        exit 1
    else
        echo "✅ 当前已是最新版本 ($current_ver)。"
        rm -f "$tmp_script"
        if [ "$force_check" = "true" ]; then exit 0; fi
    fi
}

# ---------------------------------------------------
# 参数处理
# ---------------------------------------------------
if [ "$1" == "--self-update" ]; then
    check_self_update "true"
fi

# 默认执行自动更新检查 (受冷却机制保护)
check_self_update "false" "$@"

# 检查基本参数
if [ -z "$OUTPUT_FILE" ] || [ -z "$ORIGINAL_URL" ]; then
    echo "💡 用法: $0 <output_file> <url>"
    echo "💡 提示: 运行 $0 --self-update 可强制更新本脚本"
    exit 1
fi

# ===================================================
# 主逻辑 (镜像切换 / 断点续传 / 低速切换)
# ===================================================
domain=$(echo "$ORIGINAL_URL" | cut -f3 -d'/')
is_github_url=false
direct_github_patch=false
proxy_order=()
direct_attempts=1

if [[ "$domain" == *"github.com"* ]] || [[ "$domain" == "raw.githubusercontent.com" ]]; then
    is_github_url=true
fi

if [[ "$domain" == "github.com" ]] && [[ "$ORIGINAL_URL" == */commit/*.patch* ]]; then
    direct_github_patch=true
elif [ "$is_github_url" = true ]; then
    # 打乱镜像顺序，每个镜像最多尝试一次
    order_indexes=()
    for i in "${!proxies[@]}"; do
        order_indexes+=("$i")
    done
    count=${#order_indexes[@]}
    for ((i = count - 1; i > 0; i--)); do
        j=$((RANDOM % (i + 1)))
        tmp=${order_indexes[i]}
        order_indexes[i]=${order_indexes[j]}
        order_indexes[j]=$tmp
    done
    for i in "${order_indexes[@]}"; do
        proxy_order+=("${proxies[$i]}")
    done
    direct_attempts=2
fi

total_attempts=$(( ${#proxy_order[@]} + direct_attempts ))
attempt=0
success=false

while [ "$attempt" -lt "$total_attempts" ]; do

    # -----------------------------------------------
    # 1. 选择本次尝试的 URL
    # -----------------------------------------------
    selected_entry=""
    proxy_type=""
    proxy_url=""
    url="$ORIGINAL_URL"
    proxy_info=""

    if [ "$attempt" -lt "${#proxy_order[@]}" ]; then
        selected_entry="${proxy_order[$attempt]}"
        if [ -n "$selected_entry" ]; then
            proxy_type=$(echo "$selected_entry" | cut -d':' -f1)
            proxy_url=$(echo "$selected_entry" | cut -d':' -f2-)
        fi
        if [ "$proxy_type" = "prefix" ]; then
            url="${proxy_url}${ORIGINAL_URL}"
            proxy_info="镜像: ${proxy_url}"
        elif [ "$proxy_type" = "replace" ]; then
            others=$(echo "$ORIGINAL_URL" | cut -f4- -d'/')
            url="${proxy_url}${others}"
            proxy_info="镜像: ${proxy_url}"
        else
            proxy_type=""
            url="$ORIGINAL_URL"
            proxy_info="直连"
        fi
    else
        direct_index=$((attempt - ${#proxy_order[@]} + 1))
        if [ "$direct_github_patch" = true ]; then
            proxy_info="原始 GitHub 地址（commit patch）"
        elif [ "$is_github_url" = true ]; then
            if [ "$direct_index" -gt 1 ]; then
                proxy_info="原始 GitHub 地址（第 ${direct_index} 次尝试）"
            else
                proxy_info="原始 GitHub 地址"
            fi
        else
            proxy_info="直连"
        fi
    fi

    # -----------------------------------------------
    # 2. 输出状态信息
    # -----------------------------------------------
    if [ "$attempt" -eq 0 ]; then
        echo "🚀 开始下载 [$proxy_info]"
    else
        echo "--------------------------------------------------------"
        echo "🔄 第 $attempt 次重试 (切换 -> $proxy_info)"
    fi

    # -----------------------------------------------
    # 3. 准备输出文件: 处理残留文件、确认是否已完整
    # -----------------------------------------------
    if [ -f "$OUTPUT_FILE" ] && [ ! -f "$OUTPUT_FILE.st" ]; then
        if is_download_complete "$OUTPUT_FILE" "$url"; then
            echo "✅ 检测到已完整下载的文件，跳过下载。"
            success=true
            break
        fi
        echo "⚠️  检测到残留文件但无进度信息，且无法确认完整，正在备份并重新开始..."
        mv "$OUTPUT_FILE" "${OUTPUT_FILE}.bak.$(date +%s)"
    elif [ ! -f "$OUTPUT_FILE" ] && [ -f "$OUTPUT_FILE.st" ]; then
        echo "⚠️  检测到只有进度文件而没有输出文件，正在清理进度文件..."
        rm -f "$OUTPUT_FILE.st"
    fi

    # -----------------------------------------------
    # 4. 启动下载与监控
    # -----------------------------------------------
    download_failed=false
    axel_reaped=false

    if [ -n "$proxy_type" ]; then
        # 镜像下载: 后台启动 axel，按实际写入块数监控低速
        prev_bytes=$(get_allocated_bytes "$OUTPUT_FILE")
        axel -n 4 -a -o "$OUTPUT_FILE" "$url" &
        AXEL_PID=$!
        elapsed=0

        while kill -0 "$AXEL_PID" 2>/dev/null; do
            sleep 1
            elapsed=$((elapsed + 1))

            if ! kill -0 "$AXEL_PID" 2>/dev/null; then
                break
            fi

            if [ "$elapsed" -lt "$CHECK_INTERVAL" ]; then
                continue
            fi
            elapsed=0

            curr_bytes=$(get_allocated_bytes "$OUTPUT_FILE")
            diff=$((curr_bytes - prev_bytes))
            prev_bytes=$curr_bytes

            # 文件被截断重写时重置基准，避免负数误判
            if [ "$diff" -lt 0 ]; then
                continue
            fi

            min_bytes=$((MIN_SPEED_KB * 1024 * CHECK_INTERVAL))
            if [ "$diff" -lt "$min_bytes" ]; then
                echo ""
                echo "⚠️  检测到速度过低 (${CHECK_INTERVAL}s内实际写入均速 < ${MIN_SPEED_KB}KB/s)，准备切换..."
                kill "$AXEL_PID" 2>/dev/null
                wait "$AXEL_PID" 2>/dev/null
                axel_exit=$?
                axel_reaped=true
                # axel 被 SIGTERM 结束时也可能返回 0，需确认文件确实完整才算成功
                if [ "$axel_exit" -eq 0 ] && is_download_complete "$OUTPUT_FILE" "$url"; then
                    download_failed=false
                    exit_code=0
                else
                    download_failed=true
                fi
                break
            fi
        done

        if [ "$download_failed" = false ] && [ "$axel_reaped" = false ]; then
            wait "$AXEL_PID" 2>/dev/null
            exit_code=$?
        fi
    else
        # 直连/原始地址下载: 不按速度中断，等待 axel 结束
        axel -n 4 -a -o "$OUTPUT_FILE" "$url"
        exit_code=$?
    fi

    # -----------------------------------------------
    # 5. 结果判定
    # -----------------------------------------------
    if [ "$download_failed" = true ]; then
        # 保留 .part 与 .st，下一个镜像继续续传
        attempt=$((attempt + 1))
        continue
    fi

    if [ "$exit_code" -eq 0 ]; then
        success=true
        break
    fi

    if [ "$exit_code" -eq 141 ] && is_download_complete "$OUTPUT_FILE" "$url"; then
        echo ""
        echo "⚠️  axel 以 141(SIGPIPE) 退出，但文件已完整，按下载成功处理。"
        success=true
        break
    fi

    echo ""
    echo "❌ axel 异常退出 (代码: $exit_code)。"

    if [ "$attempt" -lt $((total_attempts - 1)) ]; then
        echo "⚠️  保留已下载进度，继续下一次尝试..."
    fi

    attempt=$((attempt + 1))
done

if [ "$success" = false ]; then
    echo "❌ 已达到最大尝试次数 ($total_attempts)，下载失败；已保留下载进度，可重新运行继续续传。"
    exit 1
fi

#!/bin/bash
# uniagent entrypoint：修正挂载目录属主 + 首次运行补齐 home 骨架
set -euo pipefail

# 按运行时 TZ 同步系统时区，确保不读 TZ 环境变量的程序也拿到一致时区
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
    ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime
    printf '%s\n' "${TZ}" > /etc/timezone
fi

USERNAME="${USERNAME:-user}"
HOME_DIR="/home/${USERNAME}"
UID_N="$(id -u "${USERNAME}")"
GID_N="$(id -g "${USERNAME}")"

mkdir -p "${HOME_DIR}"

# 宿主机挂进来的目录可能属主不对（例如 root:root），统一修回 user
if [ "$(stat -c %u "${HOME_DIR}")" != "${UID_N}" ]; then
    echo "[entrypoint] chown ${HOME_DIR} -> ${UID_N}:${GID_N}"
    chown "${UID_N}:${GID_N}" "${HOME_DIR}"
fi

# 首次挂载空目录时，把镜像里的 home 骨架（.bashrc / .local/bin / workspace）补进去
if [ -d /opt/home-skel ]; then
    shopt -s dotglob nullglob
    for src in /opt/home-skel/*; do
        dst="${HOME_DIR}/$(basename "${src}")"
        if [ ! -e "${dst}" ]; then
            echo "[entrypoint] seed $(basename "${src}")"
            cp -a "${src}" "${dst}"
            chown -R "${UID_N}:${GID_N}" "${dst}"
        fi
    done
    shopt -u dotglob nullglob
fi

# teleport agent 的状态目录：只有 command 改回 `teleport start`（回滚到 agent 模式）才用得上
mkdir -p /var/lib/teleport

# ---- sshd：容器唯一的 ssh 入口（Teleport agentless 节点 + 网关 / 机器直连）----
# 默认 CMD 就是 `sshd -D -e`：sshd 是主进程，挂了容器跟着重启。这里只备好运行目录和主机密钥。
# command 被换成别的（比如回滚时的 teleport start）时照旧在后台另起一个 sshd，失败只警告。
SSHD_MAIN=0
case "${1:-}" in /usr/sbin/sshd) SSHD_MAIN=1 ;; esac
if [ -x /usr/sbin/sshd ]; then
    mkdir -p /run/sshd /etc/ssh/keys
    chmod 755 /run/sshd
    # 主机密钥落在宿主机挂进来的目录里，重建镜像不换指纹（否则客户端的
    # known_hosts 每次 rebuild 都要重写）。
    if [ ! -f /etc/ssh/keys/ssh_host_ed25519_key ]; then
        echo "[entrypoint] 生成持久化 sshd 主机密钥"
        ssh-keygen -t ed25519 -N '' -C "uniagent-direct" \
            -f /etc/ssh/keys/ssh_host_ed25519_key || true
    fi
    chmod 600 /etc/ssh/keys/ssh_host_ed25519_key 2>/dev/null || true
    if [ "${SSHD_MAIN}" = 0 ]; then
        if /usr/sbin/sshd -t 2>&1; then
            # tini 是 PID 1，会负责收养和回收。sshd 意外退出不会被自动拉起 —— 容器重启即恢复。
            /usr/sbin/sshd
            echo "[entrypoint] sshd 已在后台启动 (pid $(cat /run/sshd.pid 2>/dev/null || echo '?'))"
        else
            echo "[entrypoint] !! sshd 配置校验失败，跳过 sshd（主进程不受影响）" >&2
        fi
    fi
fi

# ---- 一次性：agent-anywhere → fleetherd 改名迁移（fleetherd 3.0.0）----
# fleetherd 不读 agent-anywhere 名下的任何东西，所以 ~/.config/agent-anywhere 得先复制成
# 当前配置目录，下面那段「有没有 config.yaml」的判断才看得到配置。细节和为什么是复制不是移动，见
# fleetherd-daemon.sh 的 _migrate_from_agent_anywhere。以 user 身份跑：root 跑 sed -i 会把
# 0600 的 config.yaml 变成 root 所有，网关就读不了了。新目录已存在时什么都不做。
if [ -x /usr/local/bin/fleetherd-daemon.sh ]; then
    /usr/sbin/runuser -u "${USERNAME}" -- env HOME="${HOME_DIR}" \
        /usr/local/bin/fleetherd-daemon.sh migrate-from-agent-anywhere \
        || echo "[entrypoint] !! agent-anywhere → fleetherd 迁移失败" >&2
fi

# 配置目录：~/.config/fleetherd 存在就用它，否则沿用还在的 ~/.config/talkcode（3.0.0 兼容），
# 都没有就是新目录。这套判断只在 fleetherd-daemon.sh 里写一份，这里问它的 config-dir 子命令。
CONFIG_DIR="${HOME_DIR}/.config/fleetherd"
if [ -x /usr/local/bin/fleetherd-daemon.sh ]; then
    _cfg="$(env HOME="${HOME_DIR}" /usr/local/bin/fleetherd-daemon.sh config-dir 2>/dev/null || true)"
    if [ -n "${_cfg}" ]; then
        CONFIG_DIR="${_cfg}"
    fi
fi

# ---- 可选工具：各 coding agent + Go，装在持久卷 /opt/ua（见 /usr/local/bin/ua-tools）----
# 镜像里只有安装器。每次启动跑一遍 `ua-tools sync`：缺的装上（compose 的 UNIAGENT_TOOLS，没设
# 就是镜像的默认清单），钉死的版本（fleetherd / go / claude）对齐到这个镜像。
#
# 放后台：第一次要下 1-2 GB，而 sshd 是主进程、也是人和网关进来的入口，不能等它。平常
# 什么都不用装，几十毫秒就完；uniagent update 换容器前也会先用新镜像预装一遍。失败只告警：
# 装失败的工具不切 current，照旧用原来的版本。以 user 跑：装出来的文件得归 user，agy 要自更新。
UA_ROOT=/opt/ua
mkdir -p "${UA_ROOT}"
if [ "$(stat -c %u "${UA_ROOT}")" != "${UID_N}" ]; then
    echo "[entrypoint] chown ${UA_ROOT} -> ${UID_N}:${GID_N}"
    chown "${UID_N}:${GID_N}" "${UA_ROOT}"
fi
if ! mountpoint -q "${UA_ROOT}"; then
    echo "[entrypoint] !! ${UA_ROOT} 没挂持久卷：工具会装进容器层，每次重建都要重下（compose 加 ./tools:/opt/ua）" >&2
fi

# ---- fleetherd：IM 网关（Telegram ↔ claude/opencode/…）----
# 失败只警告、不退出 —— 主进程（sshd）不能被网关拖垮。
#
# 以 config.yaml 存在为前提：镜像里不含任何配置与 token，没配过的新机器直接跳过，
# 不会 crash-loop。配置只住在配置目录（bind mount；新名 ~/.config/fleetherd，旧的
# ~/.config/talkcode 在 3.0.0 下仍被沿用）。
# fleetherd 本身也是 ua-tools 装的，所以接在 sync 后面跑；没装就跳过。
#
# runuser 而不是直接跑：网关必须是 user（uid 1001），它复用的是 /home/user 下的
# claude/opencode 登录态。**HOME 必须显式传** —— runuser -u 不模拟登录、不改 HOME，
# 不传的话脚本会去 /root/.config 找配置，然后判定"缺配置"退出。
start_fleetherd() {
    if [ -x /usr/local/bin/fleetherd ] && [ -f "${CONFIG_DIR}/config.yaml" ]; then
        if /usr/sbin/runuser -u "${USERNAME}" -- env HOME="${HOME_DIR}" \
            /usr/local/bin/fleetherd-daemon.sh start; then
            :
        else
            echo "[entrypoint] !! fleetherd 启动失败（主进程不受影响）" >&2
        fi
    fi
}

(
    echo "[$(date '+%F %T')] sync (UNIAGENT_TOOLS=${UNIAGENT_TOOLS-<镜像默认>})" >> "${UA_ROOT}/sync.log"
    if /usr/sbin/runuser -u "${USERNAME}" -- env HOME="${HOME_DIR}" \
        /usr/local/bin/ua-tools sync >> "${UA_ROOT}/sync.log" 2>&1; then
        echo "[entrypoint] ua-tools sync 完成"
    else
        echo "[entrypoint] !! ua-tools sync 有失败，见 ${UA_ROOT}/sync.log（主进程不受影响）" >&2
    fi
    start_fleetherd
    # 常驻服务（runabout 等，定义在 /usr/local/lib/ua-service/）：接在 sync 后面，因为二进制是
    # ua-tools 装的。没配置的服务跳过；起不来只告警，保活和日志见 `ua-service status / logs`。
    if [ -x /usr/local/bin/ua-service ]; then
        /usr/sbin/runuser -u "${USERNAME}" -- env HOME="${HOME_DIR}" \
            /usr/local/bin/ua-service start-all \
            || echo "[entrypoint] !! ua-service start-all 有失败（主进程不受影响）" >&2
    fi
) &
echo "[entrypoint] ua-tools sync 已在后台开始（日志 ${UA_ROOT}/sync.log，进度 ua-tools list）"

# ---- ttyd：fleetherd webui 终端面板的后端 ----
# 同样的姿态：没装就跳过，失败只警告不退出，不做 crash-loop 重启（容器重启即恢复）。
#
# **默认关闭，要显式设 UNIAGENT_WEB_TERMINAL=1（在 docker-compose 里）。**
# 这不是谨慎，是它和别的东西不在一个量级上：webui 的那个 token 原本守的是「和智能体说
# 话」，打开它之后守的是「一个 shell」。权限上限没变（智能体本来就是全工具权限），但从
# token 泄漏到任意命令的距离短得多。
#
# 两个开关而不是一个，是因为它们回答两个不同的问题：config.yaml 里的 terminal.enabled 说
# 「页面上要不要有那个按钮」，这里的环境变量说「容器里要不要真的跑一个 shell 服务」。两边
# 不一致也不会静默 —— 按钮在、后端没起，代理会明确回 502「terminal backend is not running」。
#
# -i 是 unix socket 不是端口：网络上根本够不着，所以 fleetherd 那道 session 检查是
# 唯一入口，而不是两个入口之一。socket 默认落在 bind mount 的配置目录里，两边都以 user 跑。
# -b /term 必须和 fleetherd 的前缀路由一致；-a 允许 URL 传参，这是「每个 topic 一个
# 终端」的实现方式，传进来的东西两边各校验一次（代理比对 topic 表，wrapper 再比对正则）。
#
# UNIAGENT_WEB_TERMINAL_SOCK 改 socket 的位置（2026-10-29）：fleetherd 搬进自己的容器以后，
# 网关读不到这个容器的配置目录，socket 得放进一个两个容器都挂了的目录。
# 网关容器的 uid 必须也是 1001 —— socket 是 0600。
WEB_TERM_SOCK="${UNIAGENT_WEB_TERMINAL_SOCK:-${CONFIG_DIR}/webui-term.sock}"
if [ "${UNIAGENT_WEB_TERMINAL:-0}" = "1" ] && [ -x /usr/local/bin/ttyd ]; then
    # 上次容器退出留下的 socket 文件会让 bind 直接失败，而它并不代表有进程在听。
    rm -f "${WEB_TERM_SOCK}"
    mkdir -p "${CONFIG_DIR}" "$(dirname "${WEB_TERM_SOCK}")"
    chown "${UID_N}:${GID_N}" "${CONFIG_DIR}" "$(dirname "${WEB_TERM_SOCK}")" 2>/dev/null || true
    /usr/sbin/runuser -u "${USERNAME}" -- env HOME="${HOME_DIR}" \
        /usr/local/bin/ttyd \
            -i "${WEB_TERM_SOCK}" \
            -b /term \
            -W -a -O -P 30 \
            -T xterm-256color \
            -t 'theme={"background":"#131313","foreground":"#dcdcdc","cursor":"#dcdcdc","selectionBackground":"#3a5f86"}' \
            /usr/local/bin/aa-terminal.sh \
            >> "${CONFIG_DIR}/ttyd.log" 2>&1 &
    # ttyd 建的 socket 是 0660。收紧到 0600：同机其他用户否则能直连后端，绕开整道登录。
    # 后台起的进程，bind 需要一点时间，所以是等一下再改而不是立刻改。
    ( sleep 1; chmod 600 "${WEB_TERM_SOCK}" 2>/dev/null || true ) &
    echo "[entrypoint] ttyd 已启动 (socket ${WEB_TERM_SOCK})"
fi

echo "[entrypoint] ready: $(date '+%F %T %Z')  cmd: $*"
exec "$@"

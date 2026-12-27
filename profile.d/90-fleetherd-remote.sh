# fleetherd 远程 agent 的登录 shell：把网关下发的 CLI 放回 PATH 最前面。
#
# fleetherd-remote 起 agent 时已经把它的目录插在最前，但 /etc/profile 会重置 PATH，于是
# `bash -lc 'fleetherd …'`（codex 就这样跑命令）落到镜像自带的那份，版本和网关对不上。
# 文件名要排在 10-uniagent.sh 之后（它也往 PATH 前面插）；/bin/sh 也读这里，只用 POSIX 写法。
if [ -n "${FLEETHERD_REMOTE_SOCK:-}" ] && [ -f "${FLEETHERD_REMOTE_CLI:-}" ] && [ -x "${FLEETHERD_REMOTE_CLI}" ]; then
    case "${FLEETHERD_REMOTE_CLI}" in
        /*/fleetherd)
            case "${PATH}:" in
                "${FLEETHERD_REMOTE_CLI%/*}:"*) ;;
                *) export PATH="${FLEETHERD_REMOTE_CLI%/*}:${PATH}" ;;
            esac
            ;;
    esac
fi

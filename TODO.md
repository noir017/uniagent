# TODO

按优先级排列。标「需你定」的要先拍板再动手。

## P1

- [ ] **`uniagent update`：重建前识别正在跑的 agent，新容器健康后再清旧镜像**
  - 做什么：
    - 占用检查：除默认 tmux 外，再看 `tmux -L aa-web` 会话，以及 `fleetherd-remote daemon` 有没有子进程。不逐个列 agent 进程名，以后加新 agent 不用改脚本。有占用就要求 `--force`。
    - 健康检查：Dockerfile 加 `HEALTHCHECK`（sshd 在监听），各主机不用改 compose 就生效。update 等到 healthy（带超时）再清旧镜像；不健康就保留旧镜像，并打印回滚用的 `sha-` tag。
    - 验收：区分「没有 config.yaml」和「容器不可用」，后者不能报「完成」。
  - 为什么：
    - 网关经 ssh 起的 agent 都挂在 `fleetherd-remote daemon` 下，不在默认 tmux 里，现在 update 会不提示就把它们杀掉。
    - 新容器只要出现一次 running 就清旧镜像；`docker exec` 失败一律当成「没开内置网关」，容器起不来也报「完成」。
  - 出处：`uniagent:129-137`（只查默认 tmux）、`uniagent:157-165`（一次 running 即清镜像）、`uniagent:170-177`（exec 失败当成没开网关）。

## P2

- [ ] **fleetherd 版本与镜像解耦（需你定方案）**
  - 做什么，二选一：
    - ① bump 时比对 fleetherd 自带的 claude-agent-acp 锁定版本，没变就不 bump。
    - ② fleetherd 照 runabout 改成 latest 类工具（GitHub Release + SHA256SUMS 校验），升级走 `ua-tools update fleetherd`，不必重建；同时删掉 `FLEETHERD_*` ARG 和 bump-fleetherd 工作流。选 ② 要一并给 Claude Code 找一条不靠换镜像的升级路径。
  - 为什么：
    - fleetherd 每发一版就把 full、lite 两种镜像全部重建一遍。
    - 网关跑在独立容器时，这里的 fleetherd 只用来给 PATH 上的 `claude-agent-acp` 提供适配器；远程主机又不会跟着重建，「适配器与网关同步」的目的落空。
    - Claude Code 钉在构建当天的 npm 最新版，`ua-tools update` 不升钉了版本的工具，主机上的 claude 目前只能靠换镜像升级。
  - 出处：`.github/workflows/bump-fleetherd.yml`、`Dockerfile:178-199`、`bin/ua-tools:205-213`、`.github/workflows/docker.yml:150`；fleetherd 仓库 `AGENTS.md` 发版流程第 2 步。

- [ ] **GHCR 加保留策略（需你定保留个数 N）**
  - 做什么：按 `sha-` tag 保留最近 N 个版本。删某个 tag 时，连同它引用的单架构子清单一起删。不能按「未打 tag」批量删。
  - 为什么：
    - 包里的版本只增不减，已有 1050 个。
    - 每次构建推 2 个带 tag 的多架构清单和 4 个不带 tag 的单架构子清单，未打 tag 的 700 个正是这些子清单，直接删会让对应的 tag 拉不下来。
  - 出处：GHCR 包 `uniagent` 的版本列表。

- [ ] **CI 门禁：shellcheck 加构建后冒烟**
  - 做什么：
    - 加 shellcheck job，先只拦 error 级别。
    - build 与 merge 之间加冒烟：`docker run --rm -e UNIAGENT_TOOLS= <镜像> true` 能正常退出，才发布 `:latest`。`ua-tools list` 构建时已经跑过（`Dockerfile:202`），不用重复。
    - 删掉 `docker.yml` 里走不到的 pull_request 分支，或者加回 PR 触发。
  - 为什么：现在 push main 直接发布，entrypoint 等启动脚本出错要等目标机重建才发现。Dockerfile 只对 ua-tools、agents、ua-service 做 `bash -n`，`entrypoint.sh`、`bin/fleetherd-daemon.sh`、`uniagent` 都不检查。
  - 出处：`.github/workflows/docker.yml` 的 `on:` 段（没有 pull_request）与 `:129/159/164/171/182`。

- [ ] **entrypoint 非关键步骤失败只告警**
  - 做什么：时区同步、属主修正、home 骨架补齐这些步骤失败时打印告警后继续，不让脚本退出。
  - 为什么：`set -euo pipefail` 下任何一步出错，sshd 主进程都起不来，容器反复重启。这也和后面各段「失败只告警」的做法不一致。
  - 出处：`entrypoint.sh:3`、`entrypoint.sh:6-36`。

- [ ] **ua-tools 下载加超时与重试**
  - 做什么：
    - `agents/*.sh` 的 curl 加 `--connect-timeout`、`--retry` 和低速超时。
    - `flock` 等锁设上限。
    - 二进制已装好的常驻服务不必等 sync 跑完再启动。
  - 为什么：一次下载卡住会拖住整个 sync，排在它后面的 `ua-service start-all` 也起不来。
  - 出处：`agents/{agy,fleetherd,go,runabout}.sh` 的 curl、`bin/ua-tools:230`、`entrypoint.sh:128-144`。

- [ ] **`fleetherd-daemon.sh stop` 只清理自己起的进程**
  - 做什么：不再按名字 `pkill -f claude-agent-acp` / `opencode acp`，改成只杀内置网关自己的进程树，或者按 pidfile 杀。
  - 为什么：网关在独立容器、本机只当远程主机时，按名字杀会把网关远程起的 agent 一起杀掉，现在只靠 README 一句警告兜着。
  - 出处：`bin/fleetherd-daemon.sh:202-203`、`README.md:349`。

- [ ] **bump 时 SHA256SUMS 还没上传就等待重试**
  - 做什么：下载 Release 的 SHA256SUMS 遇到 404 时等待重试，不直接失败。
  - 为什么：fleetherd 刚发版就触发 bump 时，资产可能还没传完。2026-11-04 至 11-21 因此失败 7 次（含改名前的 Bump talkcode），之后没再出现，但流程上没兜住。
  - 出处：Actions 运行记录（2026-11-04 至 11-21）、`.github/workflows/bump-fleetherd.yml`。

- [ ] **Teleport 钉版跟到不高于集群 auth 的最新补丁版**
  - 做什么：把 `TELEPORT_VERSION` 更新到不高于集群 auth 版本的最新补丁版，同时改掉 `Dockerfile:12` 注释里写的「当前集群」版本。
  - 为什么：钉版应随集群的补丁版跟进，注释里的集群版本也已过时。
  - 出处：`Dockerfile:11-13`。

- [ ] **删除旧镜像兼容代码**
  - 做什么：去掉以下兼容逻辑：
    - 旧守护会话名 `talkcode-daemon`、`agent-anywhere-daemon`
    - `talkcode-daemon.sh` 回退
    - `/opt/ua/talkcode` 的版本回退
    - `fleetherd-daemon.sh` 里对 talkcode 安装路径的匹配
  - 为什么：这些只为从 3.0.0 之前的镜像升级而留，代码注释自己写着「等旧镜像不会再起时可删」。前提是没有主机还在跑 3.0.0 之前的镜像。
  - 出处：`uniagent:129-137`、`uniagent:184-186`、`uniagent:190-194`、`bin/fleetherd-daemon.sh:209-211`。

- [ ] **删除旧配置目录与旧名字兼容（需你定时机：各主机迁完配置目录之后）**
  - 做什么：各主机都从 `~/.config/talkcode` 迁到 `~/.config/fleetherd`、不再依赖 `~/.talkcode` 软链之后，删掉以下内容：
    - 配置目录回退
    - agent-anywhere 迁移
    - `.talkcode` 的 ssh 路径
    - ua-tools 的 talkcode 工具名别名
  - 为什么：兼容层散在 6 个文件里，每次启动还要跑一遍迁移检查。但目前仍有主机在用旧配置目录，现在删会断。
  - 出处：
    - `bin/fleetherd-daemon.sh:24-45`、`:78-125`、`:230-234`
    - `entrypoint.sh:68-79`、`:111`
    - `uniagent:170-173`
    - `Dockerfile:227-232`
    - `ssh/sshd_config.d/10-direct.conf:22-24`
    - `bin/ua-tools:75-86`、`:237`

- [ ] **codebuddy 是否归 ua-tools 管（需你定）**
  - 做什么，二选一：
    - 补 `agents/codebuddy.sh`，加进 `ALL_TOOLS` 和 README 的工具表。
    - 在 README 写明它不归 ua-tools 管，需要手装。
  - 为什么：手装进 `/opt/ua/codebuddy` 的 codebuddy 不受 ua-tools 管理，`list`、`update`、`remove` 都不认它，README 也没提。
  - 出处：`bin/ua-tools:35`。

- [ ] **文档修正**
  - README 补时区说明：写明 `TZ` 默认值，以及 entrypoint 会按 `TZ` 同步系统时区。代码已经实现（`Dockerfile:14`、`entrypoint.sh:5-9`、`docker-compose.yml`），README 没写。
  - `README.md:229` 和 `uniagent:34-35` 说每次留下「约 4.5GB」的 dangling 镜像，已过时，改成当前镜像的量级（实测约 1.8GB）。
  - `Dockerfile:1` 写的「arm64」改成 amd64 + arm64。
  - `README.md:38` 的 `ua-tools remove` 补半句：删默认清单里的工具，要同时改 compose 的 `UNIAGENT_TOOLS`，否则下次启动会装回来。
  - 「IM 网关」一节（`README.md:276-320`）仍以内置网关为主来写。要补上网关在独立容器、本机只当远程主机时的情况：PATH 首位是网关装的运行时，镜像里的 fleetherd 主要用来提供 `claude-agent-acp`。
  - `.github/workflows/docker.yml:28-30` 注释里的 COPY 清单补上 `services/` 和 `aa-terminal.tmux.conf`。
  - `docker-compose.yml:26-28` 的 `UNIAGENT_TOOLS` 可选项补上 runabout；示例 compose 补 cloudflared 网络（`README.md:271` 已要求）和内存上限的示例。

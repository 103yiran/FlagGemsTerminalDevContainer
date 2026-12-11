#!/usr/bin/env bash
# common/lib.sh — shared logic for nvidia/start.sh, hygon/start.sh, cambricon/start.sh,
#                 ascend/start.sh, metax/start.sh, iluvatar/start.sh, mthreads/start.sh,
#                 kunlunxin/start.sh, thead/start.sh, enflame/start.sh
#
# Callers must set before sourcing:
#   PLATFORM          nvidia | hygon | cambricon | metax | ascend | iluvatar | mthreads | kunlunxin | thead | enflame
#
# Callers may override defaults:
#   DEV_IMAGE         (default: flaggems-${PLATFORM}:dev)
#   CONTAINER_NAME    (default: flaggems-${PLATFORM}-dev-$(id -un))
#   BASE_IMAGE_TAG    (default: 2.3.0, except nvidia 2.2.0-0.3.0 and
#                      kunlunxin/thead which set their own)
#   BASE_IMAGE_NAME   (default: ${BASE_IMAGE_REGISTRY}/flagos-runtime-${PLATFORM}-${TOOLKIT_VERSION};
#                      nvidia uses flagos-app/vllm0.24.0-generic-13.3;
#                      ascend-910c/ascend-vllm/nvidia-vllm override it for
#                      their own non-flagos-runtime base images — see those
#                      start.sh)
#   TOOLKIT_VERSION   (optional: override toolkit version, passed as TOOLKIT build-arg)
#
# BASE_IMAGE_NAME and BASE_IMAGE_TAG are resolved into the final reference by
# base_image_ref() — use it rather than rebuilding the string by hand.
#
# After sourcing, callers must define:
#   platform_hardware_args   function — echoes platform-specific docker run flags
#
# Then call:  lib_main "$SCRIPT_DIR" "$REPO_ROOT" "$@"

set -euo pipefail

# ── Defaults ─────────────────────────────────────────────────────
DEV_IMAGE="${DEV_IMAGE:-flaggems-${PLATFORM}:dev}"
CONTAINER_NAME="${CONTAINER_NAME:-flaggems-${PLATFORM}-dev-$(id -un)}"

# Snapshot the default container name actually in effect (callers like
# ascend-910c/start.sh and ascend-vllm/start.sh override CONTAINER_NAME above
# with a platform-variant suffix before sourcing this file). _parse_args and
# show_help must compare/display *this* value, not a freshly recomputed
# flaggems-${PLATFORM}-dev-<user> — recomputing ignored any such override and
# caused `start.sh <name>` to be misdetected as "多余的参数" on every variant.
readonly _CONTAINER_NAME_DEFAULT="${CONTAINER_NAME}"

# nvidia and thead use a dedicated (non flagos-runtime) base image under a
# different registry path; both set BASE_IMAGE_TAG/REGISTRY/NAME themselves
# before sourcing this file, so this branch only needs to avoid clobbering
# BASE_IMAGE_TAG with the flagos-runtime default below.
if [[ "${PLATFORM}" == "nvidia" ]]; then
    BASE_IMAGE_TAG="${BASE_IMAGE_TAG:-2.2.0-0.3.0}"
    BASE_IMAGE_REGISTRY="${BASE_IMAGE_REGISTRY:-harbor.baai.ac.cn/flagos-app}"
    BASE_IMAGE_NAME="${BASE_IMAGE_NAME:-harbor.baai.ac.cn/flagos-app/vllm0.24.0-generic-13.3}"
elif [[ "${PLATFORM}" == "thead" ]]; then
    : # BASE_IMAGE_TAG/REGISTRY/NAME already set by thead/start.sh
else
    BASE_IMAGE_TAG="${BASE_IMAGE_TAG:-2.3.0}"
    BASE_IMAGE_REGISTRY="${BASE_IMAGE_REGISTRY:-harbor.baai.ac.cn/flagos-runtime}"
fi

# ── Base image resolution ─────────────────────────────────────────
# Single source of truth for "which base image does this platform use".
# The build path, the container summary and --help all call this, so the
# three can no longer drift apart the way they had (--help was still
# advertising the 2.1.2 default on platforms pinned to another tag).
#
# nvidia and thead arrive here with BASE_IMAGE_NAME already set (lib.sh's
# defaults or their own start.sh), which is why one expression covers every
# platform: the flagos-runtime-<platform>-<toolkit> form is only the fallback.
base_image_ref() {
    echo "${BASE_IMAGE_NAME:-${BASE_IMAGE_REGISTRY}/flagos-runtime-${PLATFORM}-${TOOLKIT_VERSION}}:${BASE_IMAGE_TAG}"
}

# ── Runtime state ─────────────────────────────────────────────────
FORCE_RECREATE=false
FORCE_REBUILD_DEV=false
EXEC_COMMAND=(zsh)
SSH_MODE="mount"   # "mount" | "agent"
REPO_MOUNTS=()

# ── Proxy passthrough ───────────────────────────────────────────────
# Hosts without direct access to GitHub/GitCode (and sometimes Aliyun/npmmirror
# too) typically export http_proxy/https_proxy/no_proxy from ~/.bashrc instead.
# That env lives in the host shell only — docker run/exec never inherit it
# automatically — so collect whichever of these are set and build a reusable
# `-e` array other functions can splice into their docker invocations.
_collect_proxy_args() {
    PROXY_ARGS=()
    local _var
    for _var in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
        if [[ -n "${!_var:-}" ]]; then
            PROXY_ARGS+=(-e "${_var}=${!_var}")
        fi
    done
}
_collect_proxy_args

# ── Colors ────────────────────────────────────────────────────────
readonly RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m' CYAN='\033[0;36m' NC='\033[0m'

print_info()    { echo -e "${GREEN}[INFO]${NC} $1"; }
print_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
print_step()    { echo -e "${BLUE}[STEP]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }

# ── Docker helpers ────────────────────────────────────────────────
image_exists()     { docker image inspect "$1" > /dev/null 2>&1; }
container_exists() { docker ps -a --format "{{.Names}}" | grep -q "^${CONTAINER_NAME}$"; }
container_running(){ docker ps    --format "{{.Names}}" | grep -q "^${CONTAINER_NAME}$"; }

# ── Help ──────────────────────────────────────────────────────────
show_help() {
    cat << EOF
用法: start.sh [选项] [container_name]

选项:
    -h, --help              显示帮助信息
    -n, --name NAME         指定容器名称 (默认: ${_CONTAINER_NAME_DEFAULT})
    -f, --force             强制重建容器
        --rebuild-dev       强制重新构建 dev 镜像
        --rebuild           强制重新构建 dev 镜像（与 --rebuild-dev 等价）
        --ssh-agent         使用 SSH agent 转发（默认: 挂载 ~/.ssh）
    -c, --cmd COMMAND       exec 进容器时执行的命令（默认: zsh）
        --repo PATH         挂载仓库到 /workspace/<name>，可重复使用
                            （默认: FlagGems → /workspace/FlagGems）
        --base-tag VERSION  指定 base 镜像版本
                            （当前平台默认: ${BASE_IMAGE_TAG}）

当前平台: ${PLATFORM}
base 镜像: $(base_image_ref)

网络说明:
    nvim/zsh 插件默认通过 HTTPS 克隆（GitCode 镜像优先，GitHub 兜底）。
    如宿主机无法直连 GitHub/GitCode，请在运行本脚本前 export
    http_proxy/https_proxy（例如写入 ~/.bashrc），本脚本会自动将其转发进容器。
    SSH 仅作为可选的额外兜底：若宿主机已配置 SSH 密钥且公钥已添加到
    GitCode 账号，可先验证 ssh -T git@gitcode.com；
    --ssh-agent 模式下私钥不进入容器，仅转发 SSH_AUTH_SOCK socket，
    需要宿主机已运行 ssh-agent 并通过 ssh-add 加载密钥；
    默认（不加 --ssh-agent）则将宿主机 ~/.ssh 以只读方式挂载到容器内。

示例:
    start.sh                                # 默认容器名，挂载 FlagGems
    start.sh --repo ../FlagTree             # 挂载 FlagTree 替代 FlagGems
    start.sh --repo ../FlagTree \\
             --repo ../FlagGems             # 同时挂载多个仓库
    start.sh my_dev                         # 自定义容器名
    start.sh -f                             # 强制删除并重建容器
    start.sh --rebuild                      # 重新构建 dev 镜像
    start.sh --ssh-agent                    # 使用 SSH agent 转发
    start.sh -c "python train.py"           # exec 执行特定命令
    start.sh --base-tag 2.3.0               # 使用 2.3.0 版本的基础镜像
EOF
    exit 0
}

# ── Argument parsing ──────────────────────────────────────────────
_parse_args() {
    local _default_name="${_CONTAINER_NAME_DEFAULT}"
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help)         show_help ;;
            -f|--force)        FORCE_RECREATE=true;        shift ;;
            --rebuild-dev)     FORCE_REBUILD_DEV=true;     shift ;;
            --rebuild)         FORCE_REBUILD_DEV=true;     shift ;;
            --ssh-agent)       SSH_MODE="agent";           shift ;;
            --base-tag)        BASE_IMAGE_TAG="$2";        shift 2 ;;
            --repo)
                local _rhost
                _rhost="$(cd "$2" && pwd)"
                REPO_MOUNTS+=("${_rhost}:/workspace/$(basename "${_rhost}")")
                shift 2 ;;
            -c|--cmd)          EXEC_COMMAND=($2);          shift 2 ;;
            -n|--name)         CONTAINER_NAME="$2";        shift 2 ;;
            -*)                print_error "未知选项: $1"; show_help ;;
            *)
                if [[ "$CONTAINER_NAME" == "$_default_name" ]]; then
                    CONTAINER_NAME="$1"
                else
                    print_error "多余的参数: $1"; show_help
                fi
                shift ;;
        esac
    done

    if [[ ${#REPO_MOUNTS[@]} -eq 0 ]]; then
        REPO_MOUNTS+=("${FLAGGEMS_ROOT}:/workspace/FlagGems")
    fi

    REPO_MOUNT_ARGS=()
    for _pair in "${REPO_MOUNTS[@]}"; do
        REPO_MOUNT_ARGS+=(-v "$_pair")
    done
    WORKSPACE_DIR="${REPO_MOUNTS[0]#*:}"
}

# ── SSH agent ─────────────────────────────────────────────────────
_ensure_ssh_agent() {
    if [[ -z "${SSH_AUTH_SOCK:-}" ]] || ! ssh-add -l &>/dev/null; then
        print_step "启动 ssh-agent 并加载密钥..."
        eval "$(ssh-agent -s)" > /dev/null

        local added=0
        for key in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$HOME/.ssh/id_ecdsa"; do
            if [[ -f "$key" ]]; then
                ssh-add "$key" 2>/dev/null && {
                    print_success "已加载密钥: $key"
                    added=$((added + 1))
                }
            fi
        done

        if [[ $added -eq 0 ]]; then
            print_warn "未找到标准私钥（id_ed25519 / id_rsa / id_ecdsa）"
            print_warn "如密钥路径不同，请手动运行: ssh-add <私钥路径>"
            print_warn "宿主机需配置 SSH 密钥并添加到 GitCode，密钥缺失时 nvim/zsh 插件安装将跳过"
        fi
    else
        print_info "ssh-agent 已运行，已加载密钥: $(ssh-add -l | wc -l) 个"
    fi
}

# ── SSH mount/agent args ──────────────────────────────────────────
_build_ssh_args() {
    SSH_ARGS=()
    if [[ "$SSH_MODE" == "agent" ]]; then
        if [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
            print_warn "SSH_AUTH_SOCK 未设置，agent 转发不可用，回退到 ~/.ssh 挂载"
            SSH_MODE="mount"
        else
            print_info "SSH 模式: agent 转发 (${SSH_AUTH_SOCK})"
            SSH_ARGS+=(
                -v "${SSH_AUTH_SOCK}":/tmp/ssh_auth.sock:ro
                -e SSH_AUTH_SOCK=/tmp/ssh_auth.sock
            )
        fi
    fi
    if [[ "$SSH_MODE" == "mount" ]]; then
        if [[ -d "$HOME/.ssh" ]]; then
            print_info "SSH 模式: 挂载 ~/.ssh（只读）"
            SSH_ARGS+=(-v "$HOME/.ssh":/home/"$(id -un)"/.ssh)
        else
            print_warn "~/.ssh 不存在，跳过 SSH 挂载"
        fi
    fi
}

# ── Build: dev image ──────────────────────────────────────────────
# This host's seccomp profile blocks container creation inside docker build,
# so we use the run→exec→commit pattern instead of docker build.
_build_dev() {
    local script_dir="$1"
    local repo_root="$2"
    if $FORCE_REBUILD_DEV || ! image_exists "$DEV_IMAGE"; then
        $FORCE_REBUILD_DEV \
            && print_step "强制重新构建 dev 镜像: $DEV_IMAGE" \
            || print_step "dev 镜像不存在，开始构建: $DEV_IMAGE"

        # BASE_IMAGE_NAME can be set by the caller to override the default image name
        # (without tag); the tag is always appended from BASE_IMAGE_TAG.
        local base_image
        base_image="$(base_image_ref)"
        # Not declared local: the EXIT trap (_build_dev_cleanup) runs outside
        # _build_dev's call frame when set -e fires, so a local variable would
        # be unbound there under set -u.
        build_ctr="flaggems-build-$$"
        local _username _uid _gid _extra_groups
        _username="$(id -un)"
        _uid="$(id -u)"
        _gid="$(id -g)"

        # Platform-specific user groups (e.g., HwHiAiUser for Ascend)
        _extra_groups=""
        if declare -f platform_user_groups > /dev/null 2>&1; then
            _extra_groups="$(platform_user_groups)"
        fi

        # Collect any extra docker run args the platform wants for the build
        # container (e.g. Ascend mounts the host driver read-only so it can be
        # baked into the image with corrected permissions).
        local _platform_build_args=()
        if declare -f platform_build_args > /dev/null 2>&1; then
            while IFS= read -r _line; do
                [[ -n "$_line" ]] || continue
                # Split each line into words so "-v /path:/path:ro" becomes
                # two separate array elements ("-v" and "/path:/path:ro"),
                # which is what docker run expects.
                read -ra _words <<< "$_line"
                _platform_build_args+=("${_words[@]}")
            done < <(platform_build_args)
        fi

        # Clean up the build container on EXIT — but only on success. On
        # failure (e.g. a network blip during the Aliyun/NJU/npmmirror steps)
        # leave it running so it can be inspected directly: the host's
        # http_proxy/https_proxy env, /etc/resolv.conf, and a retry of the
        # failing curl/npm command from inside are usually enough to tell a
        # genuine config bug from a transient outage. Clean it up by hand
        # once done: docker rm -f <name>.
        _build_dev_cleanup() {
            local _exit_code=$?
            if [[ $_exit_code -eq 0 ]]; then
                docker rm -f "$build_ctr" 2>/dev/null || true
            else
                print_warn "构建失败（退出码 ${_exit_code}），保留容器以便排查: ${build_ctr}"
                print_warn "  进入排查: docker exec -it -u root ${build_ctr} bash"
                print_warn "  排查完成后手动清理: docker rm -f ${build_ctr}"
            fi
        }
        trap _build_dev_cleanup EXIT

        # Start a throw-away container with seccomp=unconfined so RUN commands work.
        # PROXY_ARGS forwards the host's http_proxy/https_proxy/no_proxy (if any)
        # so steps that reach GitHub/GitCode (not covered by the Aliyun/npmmirror
        # mirrors already baked into the layers below) still work on hosts with
        # no direct outbound access.
        docker run -d \
            --name "$build_ctr" \
            --security-opt seccomp=unconfined \
            "${PROXY_ARGS[@]}" \
            "${_platform_build_args[@]}" \
            "$base_image" \
            sleep infinity

        # Execute every layer from the Dockerfile in order.
        # docker exec starts a *new* process and does not inherit the env
        # `docker run -d` set above — PROXY_ARGS must be passed again here,
        # or every curl/npm/git step below runs with no proxy at all (DNS
        # resolution itself fails on hosts with no direct outbound access).
        docker exec "${PROXY_ARGS[@]}" "$build_ctr" bash -c "
set -e
# Layer 1: uv cache dir, /flagos permissions, uv symlink
mkdir -p /usr/local/share/uv /root/.local/bin /flagos
chown -R '${_uid}:${_gid}' /usr/local/share/uv
# Transfer /flagos ownership to the non-root user so they can install packages.
# /flagos/bin/python is a symlink into /root/.local/share/uv/python/…;
# We must also open up every ancestor directory along the target path.
chown -R '${_uid}:${_gid}' /flagos
if [ -d /root/.local/share ]; then
    chmod a+x /root /root/.local /root/.local/share
fi
if [ -d /root/.local/share/uv/python ]; then
    chmod -R a+rX /root/.local/share/uv/python
fi
if [ -x /flagos/bin/pip3 ]; then
    /flagos/bin/pip3 install --no-cache-dir \
        --timeout 120 --retries 5 \
        --index-url https://mirrors.aliyun.com/pypi/simple/ \
        pytest==8.3.5
fi
if [ -f /root/.local/bin/uv ]; then
    ln -sf /root/.local/bin/uv /usr/local/bin/uv
fi

# Layer 2: apt sources → Aliyun mirror
sed -i \
    -e 's|http://archive.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' \
    -e 's|http://security.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' \
    /etc/apt/sources.list.d/ubuntu.sources 2>/dev/null \
|| sed -i \
    -e 's|http://archive.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' \
    -e 's|http://security.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' \
    /etc/apt/sources.list

# Layer 3: system packages + user creation
PLATFORM='${PLATFORM}'
# apt-key writes temp files to /tmp; the base image ships with /tmp as
# drwxr-xr-t (not world-writable), which makes every repo appear unsigned.
chmod 1777 /tmp
apt-get update
apt-get install -y --no-install-recommends \
    sudo zsh git curl wget unzip ca-certificates ripgrep fd-find gh openssh-client squashfs-tools gnupg pass \
    \$([ \"\$PLATFORM\" = 'nvidia' -o \"\$PLATFORM\" = 'thead' ] && echo 'python3-pip clang-format')
if [ \"\$PLATFORM\" = 'nvidia' -o \"\$PLATFORM\" = 'thead' ]; then
    /usr/bin/pip3 install --no-cache-dir --break-system-packages \
        --timeout 120 --retries 5 \
        --index-url https://mirrors.aliyun.com/pypi/simple/ \
        pre-commit==3.7.1 flake8==7.1.0 black==23.7.0 isort==5.12.0
fi

# Create platform-specific groups before user creation.
# Entries may be 'name' or 'name:gid'; the gid form pins the GID so it
# matches a host group that owns bind-mounted device files (e.g. render).
EXTRA_GROUPS='${_extra_groups}'
EXTRA_GROUP_NAMES=''
if [ -n \"\$EXTRA_GROUPS\" ]; then
    for grp in \$EXTRA_GROUPS; do
        grp_name=\"\${grp%%:*}\"
        grp_gid=\"\${grp#*:}\"
        if ! getent group \"\$grp_name\" >/dev/null 2>&1; then
            if [ \"\$grp_gid\" != \"\$grp\" ]; then
                groupadd --gid \"\$grp_gid\" \"\$grp_name\" 2>/dev/null || groupadd \"\$grp_name\" 2>/dev/null || true
            else
                groupadd \"\$grp_name\" 2>/dev/null || true
            fi
        fi
        EXTRA_GROUP_NAMES=\"\${EXTRA_GROUP_NAMES:+\$EXTRA_GROUP_NAMES,}\$grp_name\"
    done
fi

groupadd --gid '${_gid}' '${_username}'
if [ -n \"\$EXTRA_GROUP_NAMES\" ]; then
    # Create user with additional groups
    useradd --uid '${_uid}' --gid '${_gid}' -G \"\$EXTRA_GROUP_NAMES\" -m -s /usr/bin/zsh '${_username}'
else
    useradd --uid '${_uid}' --gid '${_gid}' -m -s /usr/bin/zsh '${_username}'
fi
echo '${_username} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/'${_username}'
chmod 0440 /etc/sudoers.d/'${_username}'
rm -rf /var/lib/apt/lists/*

# Layer 4: Neovim >= 0.11
# Skip if the base image already ships a satisfying version; otherwise download
# the tarball from NJU mirror (LatestRelease) with apt as fallback.
if nvim --version 2>/dev/null | head -1 | grep -qE 'NVIM v(0\.(1[1-9]|[2-9][0-9])|[1-9][0-9])'; then
    echo 'neovim already satisfies >= 0.11, skipping install'
    nvim --version | head -1
else
    _nvim_installed=false

    # NJU mirror tarball (LatestRelease, no FUSE required, architecture-aware)
    # --max-time bounds each attempt: on a flaky proxy the TCP connection can
    # stay ESTABLISHED with zero bytes moving (seen in practice), which
    # --connect-timeout alone does not catch since the connect did succeed.
    # Retry a few times with a short cooldown instead of hanging forever.
    _nvim_darch=\$(uname -m | sed 's/aarch64/arm64/;s/x86_64/x86_64/')
    _nvim_filename=\"nvim-linux-\${_nvim_darch}.tar.gz\"
    _nvim_url=\"https://mirror.nju.edu.cn/github-release/neovim/neovim/LatestRelease/\${_nvim_filename}\"
    echo \"Trying: \${_nvim_url}\"
    _nvim_fetched=false
    for _nvim_try in 1 2 3; do
        rm -f /tmp/nvim.tar.gz
        if timeout 60 curl -fsSL --connect-timeout 15 --max-time 60 \
            \"\${_nvim_url}\" -o /tmp/nvim.tar.gz \
            && [ -s /tmp/nvim.tar.gz ]; then
            _nvim_fetched=true
            break
        fi
        echo \"nvim download attempt \${_nvim_try}/3 failed or stalled, retrying...\"
        sleep 5
    done
    if \$_nvim_fetched; then
        tar -xzf /tmp/nvim.tar.gz -C /usr/local --strip-components=1
        rm -f /tmp/nvim.tar.gz
        if nvim --version 2>/dev/null | head -1 | grep -qE 'NVIM v(0\.(1[1-9]|[2-9][0-9])|[1-9][0-9])'; then
            nvim --version | head -1
            _nvim_installed=true
        else
            echo 'WARNING: tarball extracted but nvim binary check failed'
        fi
    else
        rm -f /tmp/nvim.tar.gz
        echo 'NJU tarball download failed after 3 attempts'
    fi

    if [ \"\$_nvim_installed\" = false ]; then
        echo 'WARNING: neovim install failed from all sources'
    fi
fi

# Layer 5: Node.js + Claude Code CLI + Codex CLI + DeepSeek Harness (dsh) + dsh-tui
# node release naming: arm64 stays arm64, x86_64 becomes x64.
# Same stalled-proxy risk as the nvim download above: bound each attempt
# with --max-time/timeout and retry rather than hang indefinitely.
#
# Resolve the latest LTS release directly from each domestic mirror's index.
# The tarball then comes from the same mirror, which avoids a race where
# nodejs.org publishes a release before mirrors synchronize it, and keeps the
# large archive download off the official site.
_node_arch=\$(uname -m | sed 's/aarch64/arm64/;s/x86_64/x64/')
# Aliyun and Tsinghua can both lag behind a new LTS release. Restrict archive
# downloads to these domestic mirrors; each mirror supplies its own version.
_node_mirrors=(
    \"https://mirrors.aliyun.com/nodejs-release\"
    \"https://mirrors.tuna.tsinghua.edu.cn/nodejs-release\"
)
_node_fetched=false
for _node_mirror in \"\${_node_mirrors[@]}\"; do
    # index.json is newest-first. A non-false string lts field denotes an LTS
    # release, so its first match is the newest LTS available from this mirror.
    _node_version=\$(curl -fsSL --connect-timeout 10 --max-time 20 \
        \"\${_node_mirror}/index.json\" 2>/dev/null \
        | grep '\"lts\":\"' \
        | head -1 \
        | grep -o '\"version\":\"[^\"]*\"' \
        | cut -d'\"' -f4)
    if [ -z \"\$_node_version\" ]; then
        echo \"WARNING: could not resolve the latest Node.js LTS version from \${_node_mirror}, trying next mirror...\"
        continue
    fi
    echo \"Resolved latest mirror-available Node.js LTS version: \${_node_version} (\${_node_mirror})\"
    for _node_try in 1 2 3; do
        rm -f /tmp/node.tar.xz
        if timeout 90 curl -fsSL --connect-timeout 15 --max-time 90 \
            \"\${_node_mirror}/\${_node_version}/node-\${_node_version}-linux-\${_node_arch}.tar.xz\" \
            -o /tmp/node.tar.xz \
            && [ -s /tmp/node.tar.xz ]; then
            _node_fetched=true
            break
        fi
        echo \"node download attempt \${_node_try}/3 for \${_node_version} from \${_node_mirror} failed or stalled, retrying...\"
        sleep 5
    done
    \$_node_fetched && break
    echo \"node download of \${_node_version} from \${_node_mirror} failed after 3 attempts, trying next mirror...\"
done
if ! \$_node_fetched; then
    echo 'ERROR: node download failed from all domestic mirrors' >&2
    exit 1
fi
tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1
rm /tmp/node.tar.xz

# npm does not react to SIGTERM while blocked on a stalled fetch (confirmed:
# a stalled proxy connection left it running 28+ minutes past a plain
# \`timeout 180\`, which only sends SIGTERM — npm just doesn't act on it mid-
# fetch). Two layers of defense:
#   1. --fetch-timeout/--fetch-retries tell npm's own HTTP client to give up
#      on a single stalled request and retry internally, rather than hanging
#      on it forever.
#   2. --kill-after makes the outer \`timeout\` follow up an unheeded SIGTERM
#      with SIGKILL after 10s, so even if (1) doesn't catch it, the attempt
#      still terminates for the next retry instead of hanging indefinitely.
_npm_installed=false
for _npm_try in 1 2 3; do
    if timeout --kill-after=10 600 npm install -g @anthropic-ai/claude-code @openai/codex \
        --registry https://registry.npmmirror.com \
        --fetch-timeout=60000 --fetch-retries=2 \
        --fetch-retry-mintimeout=5000 --fetch-retry-maxtimeout=15000; then
        _npm_installed=true
        break
    fi
    echo \"npm install attempt \${_npm_try}/3 failed or stalled, retrying...\"
    sleep 5
done
if ! \$_npm_installed; then
    echo 'ERROR: npm install failed after 3 attempts' >&2
    exit 1
fi
# tree-sitter-cli post-install downloads a binary from GitHub; that fetch is not
# covered by --registry and fails on hosts without direct GitHub access.
# Install best-effort so a network blip here does not abort the whole build.
npm install -g tree-sitter-cli \
    --registry https://registry.npmmirror.com \
    --fetch-timeout=60000 --fetch-retries=2 \
    --fetch-retry-mintimeout=5000 --fetch-retry-maxtimeout=15000 \
    || echo 'WARNING: tree-sitter-cli install failed, skipping'
# dsh has no stable release yet — install best-effort, don't fail the build
npm install -g pnpm @deepseek-ai/dsh@latest \
    --registry https://registry.npmmirror.com \
    || echo 'WARNING: dsh install failed, skipping'
# Set up dsh-tui profile as the target user so ~/.dsh lands in the correct home.
# Configure npm/pnpm to use the npmmirror registry first so the plugin fetch
# succeeds on hosts without direct access to the default npm registry.
sudo -u '${_username}' sh -c '
    npm config set registry https://registry.npmmirror.com
    pnpm config set registry https://registry.npmmirror.com
    dsh plugin --profile dsh-tui add @deepseek-harness-tui/dsh-tui \
    && cd ~/.dsh/profiles/dsh-tui && pnpm approve-builds --all
' || echo 'WARNING: dsh-tui profile setup failed, skipping'

# Layer 6: Antigravity CLI (agy)
#
# amd64: pulled from the Snap Store API directly (api.snapcraft.io), bypassing
# snapd/snap-confine entirely — this container has no systemd/init, and
# \`snap install\` fails here with \"cannot mount squashfs image\" because
# mounting a squashfs filesystem needs privileges this container doesn't
# have. Instead we download the raw .snap (itself just a squashfs image) and
# unsquashfs it — a plain filesystem extraction, no mount(2) call involved —
# then lift out bin/agy. Confirmed by \`ldd\` that it only depends on standard
# glibc libs (libc/libm/libpthread/libdl/librt/libresolv), so the extracted
# binary runs standalone with no need to carry along the snap's bundled
# \$SNAP/usr/lib tree.
#
# arm64 (e.g. Ascend hosts): the antigravity-cli snap only publishes an amd64
# build (confirmed via the same API — its channel-map has no arm64 entry), so
# arm64 falls back to the upstream release tarball instead, tried against two
# sources in order (SourceForge mirror, then the GitHub release — the two
# publish an identically named agy_cli_linux_arm64.tar.gz asset).
#
# Both paths verify the download before trusting it — a stalled connection
# can deliver a truncated squashfs/gzip stream that curl still reports as a
# 200 with partial bytes (seen in practice on both the Snap Store and GitHub
# downloads). \`unsquashfs -l\` / \`tar -tzf\` list the archive without
# extracting, which is enough to detect truncation; on failure the attempt is
# retried rather than installing a half-written binary.
_agy_install_from_snap() {
    # https://api.snapcraft.io/v2/snaps/info/antigravity-cli — queried ahead of
    # time; the download URL embeds a revision number that changes on every
    # new release, so this is pinned to a known-good revision rather than
    # re-resolved at build time (one more moving part that could 404/stall).
    local _url='https://api.snapcraft.io/api/v1/snaps/download/a69HKQpMLI0QanHLIkvLKIJOXFLxCTze_23.snap'
    local _try
    for _try in 1 2 3; do
        rm -f /tmp/agy_cli.snap
        if timeout 240 curl -fsSL --connect-timeout 15 --max-time 240 \
            \"\${_url}\" -o /tmp/agy_cli.snap \
            && [ -s /tmp/agy_cli.snap ] \
            && unsquashfs -l /tmp/agy_cli.snap > /dev/null 2>&1; then
            rm -rf /tmp/agy_snap_extract
            if unsquashfs -d /tmp/agy_snap_extract /tmp/agy_cli.snap > /dev/null 2>&1 \
                && [ -f /tmp/agy_snap_extract/bin/agy ]; then
                install -m 0755 /tmp/agy_snap_extract/bin/agy /usr/local/bin/agy
                rm -rf /tmp/agy_cli.snap /tmp/agy_snap_extract
                return 0
            fi
            echo 'WARNING: antigravity-cli .snap extracted but bin/agy not found' >&2
            rm -rf /tmp/agy_cli.snap /tmp/agy_snap_extract
            return 1
        fi
        echo \"antigravity-cli .snap download attempt \${_try}/3 failed, stalled, or produced a truncated image — retrying...\"
        sleep 5
    done
    rm -f /tmp/agy_cli.snap
    return 1
}
_agy_install_from_tarball() {
    local _arch='arm64'
    local _version='1.4.4'
    local _filename=\"agy_cli_linux_\${_arch}.tar.gz\"
    local _sources=(
        \"https://sourceforge.net/projects/antigravity-cli.mirror/files/\${_version}/\${_filename}/download\"
        \"https://github.com/google-antigravity/antigravity-cli/releases/download/\${_version}/\${_filename}\"
    )
    local _url _try
    for _url in \"\${_sources[@]}\"; do
        for _try in 1 2 3; do
            rm -f /tmp/agy_cli.tar.gz
            if timeout 90 curl -fsSL --connect-timeout 15 --max-time 90 \
                \"\${_url}\" -o /tmp/agy_cli.tar.gz \
                && [ -s /tmp/agy_cli.tar.gz ] \
                && tar -tzf /tmp/agy_cli.tar.gz > /dev/null 2>&1; then
                rm -rf /tmp/agy_cli_extract
                mkdir -p /tmp/agy_cli_extract
                if tar -xzf /tmp/agy_cli.tar.gz -C /tmp/agy_cli_extract; then
                    local _bin
                    _bin=\$(find /tmp/agy_cli_extract -maxdepth 3 -type f -name 'agy' | head -1)
                    if [ -n \"\$_bin\" ]; then
                        install -m 0755 \"\$_bin\" /usr/local/bin/agy
                        rm -rf /tmp/agy_cli.tar.gz /tmp/agy_cli_extract
                        return 0
                    fi
                    echo 'WARNING: antigravity-cli tarball extracted but agy binary not found' >&2
                fi
                rm -rf /tmp/agy_cli.tar.gz /tmp/agy_cli_extract
                return 1
            fi
            echo \"antigravity-cli download attempt \${_try}/3 from \${_url} failed, stalled, or produced a truncated archive — retrying...\"
            sleep 5
        done
    done
    rm -f /tmp/agy_cli.tar.gz
    return 1
}

_agy_arch_raw=\$(uname -m)
if [ \"\$_agy_arch_raw\" = 'x86_64' ]; then
    _agy_ok=false
    _agy_install_from_snap && _agy_ok=true
else
    _agy_ok=false
    _agy_install_from_tarball && _agy_ok=true
fi
if \$_agy_ok; then
    echo \"antigravity-cli installed: \$(/usr/local/bin/agy --version 2>&1 | head -1)\"
else
    echo 'WARNING: antigravity-cli install failed — skipping' >&2
fi

# Layer 7: make zsh load /etc/profile.d/*.sh (e.g. Hygon's vendor.sh, which
# sets LD_LIBRARY_PATH/PATH for DTK). bash picks these up via BASH_ENV, but
# zsh has no equivalent, and zsh is the default EXEC_COMMAND — without this,
# runtime libs like libgalaxyhip.so.5 aren't found under zsh.
# vendor.sh overwrites PATH with a fixed value, so re-prepend /flagos/bin
# afterwards, matching the order /etc/bash_env.sh already uses for bash.
if [ -d /etc/profile.d ] && ! grep -q '/etc/profile.d' /etc/zsh/zshenv 2>/dev/null; then
    printf '\nfor f in /etc/profile.d/*.sh; do [ -r \"\$f\" ] && . \"\$f\"; done\n[ -d /flagos/bin ] && export PATH=\"/flagos/bin:\$PATH\"\n' >> /etc/zsh/zshenv
fi
"
        # Platform post-build hook: runs inside the build container as root.
        # Used e.g. by Ascend to copy the host driver into the image and fix
        # permissions so non-root users can read the .so files.
        if declare -f platform_post_build_exec > /dev/null 2>&1; then
            print_step "运行平台 post-build 钩子..."
            platform_post_build_exec "$build_ctr"
            print_success "平台 post-build 钩子完成"
        fi

        # Commit the container as the dev image with metadata
        # For nvidia, prepend /flagos/bin to whatever PATH the base image already
        # has, so vllm and the /flagos venv python are reachable for all users.
        # Gated on /flagos actually existing in the build container (not just
        # PLATFORM == nvidia) — nvidia-vllm reuses PLATFORM=nvidia against
        # nvcr.io/nvidia/vllm, an upstream image with no /flagos venv, same as
        # thead's base image, so both are naturally excluded here.
        local _path_change=""
        if [[ "$PLATFORM" == "nvidia" ]] \
            && docker exec "$build_ctr" test -d /flagos; then
            local _base_path
            _base_path="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' \
                "$build_ctr" | grep '^PATH=' | cut -d= -f2-)"
            _base_path="${_base_path:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
            _path_change="ENV PATH=/flagos/bin:${_base_path}"
        fi
        local _commit_args=(
            --change "ENV UV_CACHE_DIR=/usr/local/share/uv"
            --change "USER ${_username}"
            --change "WORKDIR /workspace"
        )
        [[ -n "$_path_change" ]] && _commit_args+=(--change "$_path_change")
        docker commit "${_commit_args[@]}" "$build_ctr" "$DEV_IMAGE"

        docker rm -f "$build_ctr"
        trap - EXIT  # already cleaned up above — skip _build_dev_cleanup
        print_success "dev 镜像构建完成: $DEV_IMAGE"
        FORCE_RECREATE=true
    else
        print_info "dev 镜像已存在，跳过: $DEV_IMAGE"
    fi
}

# ── Print container summary ───────────────────────────────────────
_print_summary() {
    local base_image
    base_image="$(base_image_ref)"

    echo ""
    echo -e "${CYAN}========================================${NC}"
    echo -e "${CYAN}容器信息:${NC}"
    echo -e "${CYAN}  名称:         ${CONTAINER_NAME}${NC}"
    echo -e "${CYAN}  镜像:         ${DEV_IMAGE}${NC}"
    echo -e "${CYAN}  基础镜像:     ${base_image}${NC}"
    for _pair in "${REPO_MOUNTS[@]}"; do
        echo -e "${CYAN}  挂载:         ${_pair}${NC}"
    done
    echo -e "${CYAN}  工作目录:     ${WORKSPACE_DIR}${NC}"
    echo -e "${CYAN}  SSH 模式:     ${SSH_MODE}${NC}"
    echo -e "${CYAN}========================================${NC}"
    echo ""
}

# ── Create or start container ─────────────────────────────────────
# Callers must define: platform_hardware_args
#   — a function that outputs platform-specific docker run flags, one per line.
_run_container() {
    local script_dir="$1"
    local repo_root="$2"

    local container_home_host="$HOME/${CONTAINER_NAME}"
    if [[ ! -d "$container_home_host" ]]; then
        print_step "创建容器 home 目录: ${container_home_host}"
        mkdir -p "$container_home_host"
    fi
    # Ensure the directory is owned by the current user, not root
    # (in case it was created by a previous run with different permissions)
    if [[ -O "$container_home_host" ]]; then
        : # Already owned by current user
    else
        print_warn "容器 home 目录由 root 拥有，需要手动修复权限："
        print_warn "  sudo chown -R $(id -u):$(id -g) \"$container_home_host\""
        return 1
    fi

    local hw_args=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && hw_args+=($line)
    done < <(platform_hardware_args)

    if ! container_exists; then
        print_step "创建并后台启动容器: ${CONTAINER_NAME}"
        # --net=host shares the host's network namespace, but *not* its env —
        # PROXY_ARGS re-injects http_proxy/https_proxy/no_proxy so git clones
        # of GitHub/GitCode (setup.sh, lazy.nvim plugin sync) can reach out on
        # hosts where SSH egress is blocked and only an HTTP(S) proxy works.
        docker run -d \
            --name "${CONTAINER_NAME}" \
            "${hw_args[@]}" \
            --user=root \
            --net=host \
            --ipc=host \
            --cap-add=SYS_PTRACE \
            --security-opt seccomp=unconfined \
            --ulimit memlock=-1 \
            --ulimit stack=67108864 \
            "${REPO_MOUNT_ARGS[@]}" \
            -v "${container_home_host}":/home/"$(id -un)" \
            "${SSH_ARGS[@]}" \
            "${PROXY_ARGS[@]}" \
            -e PIP_USER=0 \
            -e LANG=C.UTF-8 \
            -e LC_ALL=C.UTF-8 \
            -w "${WORKSPACE_DIR}" \
            --entrypoint sleep \
            "${DEV_IMAGE}" infinity
        print_success "容器已创建并在后台运行"

        # Persist the proxy vars into /etc/environment so docker exec sessions
        # started later (plain `docker exec -it ... zsh`, not through this
        # script) still pick them up — docker exec does not inherit vars set
        # only at `docker run` time unless the process environment carries them.
        if [[ ${#PROXY_ARGS[@]} -gt 0 ]]; then
            local _proxy_env=""
            local _var
            for _var in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
                if [[ -n "${!_var:-}" ]]; then
                    _proxy_env+="${_var}=${!_var}"$'\n'
                fi
            done
            printf '%s' "$_proxy_env" | docker exec -i "${CONTAINER_NAME}" tee -a /etc/environment > /dev/null
        fi

        print_step "运行 setup.sh 初始化容器环境..."
        docker cp "${repo_root}/common/setup.sh" "${CONTAINER_NAME}:/tmp/setup.sh"
        docker exec --user "$(id -un)" "${PROXY_ARGS[@]}" "${CONTAINER_NAME}" zsh /tmp/setup.sh
        docker exec "${CONTAINER_NAME}" rm /tmp/setup.sh
        print_success "setup.sh 执行完毕"

    elif ! container_running; then
        print_info "容器已存在但已停止，重新启动..."
        docker start "${CONTAINER_NAME}" > /dev/null
        print_success "容器已启动"
    else
        print_info "发现已在运行的容器: ${CONTAINER_NAME}"
    fi
}

# ── Main entry point ──────────────────────────────────────────────
lib_main() {
    local script_dir="$1"; shift
    local repo_root="$1"; shift

    _parse_args "$@"

    if [[ "$SSH_MODE" == "agent" ]]; then
        _ensure_ssh_agent
    fi

    _build_dev      "$script_dir" "$repo_root"
    _print_summary

    if $FORCE_RECREATE && container_exists; then
        print_warn "强制重建：删除已有容器 ${CONTAINER_NAME}"
        container_running && docker stop "${CONTAINER_NAME}" > /dev/null
        docker rm "${CONTAINER_NAME}" > /dev/null
        print_info "已删除旧容器"
    fi

    _build_ssh_args
    _run_container "$script_dir" "$repo_root"

    print_step "进入容器: ${CONTAINER_NAME} — exec: ${EXEC_COMMAND[*]}"
    # Use username (not uid:gid) so Docker resolves supplementary groups from
    # /etc/group inside the container.  This is required for Ascend NPU access:
    # the driver checks membership of group 'HwHiAiUser' which is a supplementary
    # group — uid:gid mode only sets the primary group and skips supplementary ones.
    # Propagate TERM/COLORTERM from the host — docker exec doesn't inherit
    # them automatically, and without a real TERM nvim/tmux fall back to an
    # 8-color palette, which renders things like CursorLine as black.
    docker exec -it -u "$(id -un)" \
        -e LANG=C.UTF-8 \
        -e LC_ALL=C.UTF-8 \
        -e TERM="${TERM:-xterm-256color}" \
        -e COLORTERM="${COLORTERM:-truecolor}" \
        "${PROXY_ARGS[@]}" \
        -w "${WORKSPACE_DIR}" "${CONTAINER_NAME}" "${EXEC_COMMAND[@]}"

    echo ""
    print_step "已退出容器（容器仍在后台运行）"
    echo ""
    echo -e "${CYAN}常用管理命令:${NC}"
    echo "  查看状态: docker ps -a | grep ${CONTAINER_NAME}"
    echo "  再次进入: docker exec -it ${CONTAINER_NAME} zsh"
    echo "  停止容器: docker stop ${CONTAINER_NAME}"
    echo "  删除容器: docker rm ${CONTAINER_NAME}"
    echo ""
}

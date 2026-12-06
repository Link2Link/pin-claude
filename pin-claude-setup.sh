#!/usr/bin/env bash
# Install as the user who will run pin-claude. Only OS dependencies and AppArmor need sudo.
set -euo pipefail
set +x
umask 077
src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/runtime
root=${PIN_CLAUDE_ROOT:-"$HOME/.local/share/pin-claude"}
bin_dir=${PIN_CLAUDE_BIN:-"$HOME/.local/bin"}
registry=https://registry.npmjs.org
node_version=24.16.0
claude_version=2.1.321
fix_apparmor=false
fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
  printf '%s\n' '用法：./pin-claude-setup.sh [--fix-apparmor]' \
    '默认安装 pin-claude，模型 API 和认证使用 Claude 用户配置。' \
    '--fix-apparmor  在 Ubuntu 的 userns 限制阻止 bwrap 时安装专用 AppArmor 配置。' \
    'PIN_CLAUDE_ROOT 和 PIN_CLAUDE_BIN 可自定义安装目录与命令目录。'
}
for arg in "$@"; do
  case $arg in
    --fix-apparmor) fix_apparmor=true;;
    -h|--help) usage; exit 0;;
    *) fail "未知参数：$arg";;
  esac
done
[[ $(uname -s) == Linux && -r /etc/debian_version ]] || fail '此安装脚本面向 Ubuntu/Debian Linux。'
(( EUID != 0 )) || fail '请用实际运行 Claude 的普通用户执行；系统安装步骤会调用 sudo。'
case $(uname -m) in x86_64) arch=x64;; aarch64|arm64) arch=arm64;; *) fail '需要 x86_64 或 arm64 Linux。';; esac
[[ $root == /* && $bin_dir == /* && $root != / ]] || fail '请为安装和命令目录使用绝对路径。'
install -d -m 700 "$root" "$root/config" "$root/releases" "$root/state/audit"
mkdir -p "$bin_dir"
root=$(cd "$root" && pwd -P)
exec 9>"$root/.install.lock"
flock -n 9 || fail '另一个 pin-claude 安装进程正在运行。'
entry="$bin_dir/pin-claude"
if [[ -e $entry && ! -f $entry && ! -L $entry ]]; then
  fail "命令入口 $entry 是目录或特殊文件，无法安装启动器。"
fi
# Keep in-progress installs out of the current release. mktemp uses our private installation directory.
stage=$(mktemp -d "$root/.setup.XXXXXXXX")
cleanup() {
  local target
  target=$(realpath -e -- "$stage") || return 0
  if [[ $target == "$stage" && $(dirname -- "$target") == "$root" && ${target##*/} == .setup.* ]]; then
    rm -rf -- "$target"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

packages=()
for pair in bwrap:bubblewrap socat:socat rg:ripgrep strace:strace python3:python3 curl:curl git:git node:nodejs npm:npm; do
  if ! command -v "${pair%%:*}" >/dev/null; then packages+=("${pair#*:}"); fi
done
[[ -s /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
if ((${#packages[@]})); then
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends "${packages[@]}"
fi
probe_namespace() { bwrap --ro-bind / / --unshare-net -- /bin/true; }
if ! probe_namespace; then
  [[ $(readlink -f "$(command -v bwrap)") == /usr/bin/bwrap && $(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || :) == 1 ]] || fail 'bwrap 网络命名空间探测失败，请检查内核、容器权限及安全策略。'
  $fix_apparmor || fail 'Ubuntu AppArmor 限制了 bwrap。使用 --fix-apparmor 重跑，让安装器加载 /usr/bin/bwrap 的专用配置。'
  profile=/etc/apparmor.d/bwrap
  if [[ ! -e $profile && ! -L $profile ]]; then
    sudo install -o root -g root -m 0644 "$src/bwrap.apparmor" "$profile"
  fi
  sudo apparmor_parser -r "$profile"
  probe_namespace || fail "加载 $profile 后 bwrap 仍无法创建网络命名空间。"
fi

# An apt-provided npm can bootstrap a current Node binary without replacing system Node.
if [[ -x $root/tools/node/node_modules/.bin/node ]]; then export PATH="$root/tools/node/node_modules/.bin:$PATH"; fi
if ! node -e 'const [m,n]=process.versions.node.split(".").map(Number); process.exit(m>22 || (m===22 && n>=12) ? 0 : 1)'; then
  npm install --prefix "$root/tools/node" --registry "$registry" --ignore-scripts --no-audit --no-fund --save-exact "node-linux-$arch@$node_version"
  export PATH="$root/tools/node/node_modules/.bin:$PATH"
  [[ $(node --version) == "v$node_version" ]] || fail '用户目录的 Node.js 安装失败。'
fi
if [[ -x $root/tools/cli/node_modules/.bin/claude ]]; then export PATH="$root/tools/cli/node_modules/.bin:$PATH"; fi
if ! command -v claude >/dev/null; then
  npm install --prefix "$root/tools/cli" --registry "$registry" --ignore-scripts --no-audit --no-fund --include=optional --save-exact "@anthropic-ai/claude-code@$claude_version"
  export PATH="$root/tools/cli/node_modules/.bin:$PATH"
fi
# npm can block dependency postinstall. Link the official platform binary explicitly,
# including when a previous setup stopped before this step.
if [[ $(command -v claude) == "$root/tools/cli/node_modules/.bin/claude" ]] && ! claude --version >/dev/null 2>&1; then
  (cd "$root/tools/cli/node_modules/@anthropic-ai/claude-code" && node install.cjs)
fi
claude --version

release_id=$(cd "$src" && sha256sum pin-claude model-api.py egress.mjs package.json package-lock.json | sha256sum | cut -d' ' -f1)
release="$root/releases/$release_id"
if [[ ! -d $release ]]; then
  install -d -m 700 "$stage/release"
  install -m 600 "$src"/{model-api.py,egress.mjs,package.json,package-lock.json} "$stage/release/"
  install -m 700 "$src/pin-claude" "$stage/release/pin-claude"
  npm ci --prefix "$stage/release" --registry "$registry" --ignore-scripts --omit=dev --no-audit --no-fund
  mv -T -- "$stage/release" "$release"
fi
policy="$root/config/policy.json"
if [[ ! -e $policy ]]; then
  install -m 600 -- "$src/policy.json" "$policy"
fi
# Validate host egress, deny decisions and trace support before publishing the launcher.
"$release/pin-claude" --self-test
ln -s "$release" "$stage/current"
mv -Tf -- "$stage/current" "$root/current"
if [[ ! -L $entry || $(readlink -- "$entry") != "$root/current/pin-claude" ]]; then
  ln -sfnT -- "$root/current/pin-claude" "$entry"
fi
printf '已安装 %s\n查看最近会话：pin-claude --last\n' "$entry"
case ":$PATH:" in *":$bin_dir:"*) :;; *) printf '当前 shell 可执行：export PATH=%q:"$PATH"\n' "$bin_dir";; esac

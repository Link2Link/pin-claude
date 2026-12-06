# pin-claude

`pin-claude` 是 Ubuntu / Debian 上的 Claude Code 启动器。它把原生 `claude` 及其子进程放进 Linux 网络命名空间，通过沙箱代理控制出站连接。你可以继续使用已有的 Claude 设置和命令行参数，并在每次退出时看到本次会话访问了哪些主机、哪些连接尝试被拦截。

## 快速开始

**1. 配置模型 API。** 如果 Claude 已经通过用户设置连接到你的服务，可以直接进入安装步骤。要使用自定义网关，请把以下字段合并到 `~/.claude/settings.json` 的 `env` 中，替换示例地址和令牌。如果设置了 `CLAUDE_CONFIG_DIR`，请编辑该目录中的 `settings.json`。

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://gateway.example.com:9443/llm",
    "ANTHROPIC_AUTH_TOKEN": "YOUR_GATEWAY_TOKEN"
  }
}
```

模型地址可以使用公网域名或公网 IP。**端口取自 URL**，示例中的 `9443` 应换成服务实际监听的端口。省略端口时，HTTPS 使用 `443`，HTTP 使用 `80`。基础路径（例如 `/llm`）会传给 Claude。使用 HTTP 时，模型请求和凭据会以明文传输。

**2. 安装启动器。** 在仓库根目录，以实际运行 Claude 的普通用户执行以下命令。支持 `x86_64` 和 `arm64`。安装器复用可用的 Node.js ≥ 22.12 和原生 `claude`，缺少系统依赖时会通过 `sudo apt-get` 安装。

```bash
./pin-claude-setup.sh --fix-apparmor
export PATH="$HOME/.local/bin:$PATH"
```

系统 Node.js 版本过低时，安装器会在用户目录部署 Node.js 24.16.0。找不到 `claude` 时，会安装 Claude Code 2.1.321。沙箱依赖使用固定版本的 Anthropic Sandbox Runtime 0.0.83。[依赖锁文件](runtime/package-lock.json)

安装器会先验证网络命名空间和出站策略，自检通过后才发布命令。`--fix-apparmor` 仅在 Ubuntu 的非特权用户命名空间限制阻止 `bwrap` 时加载专用配置。在容器中安装时，容器运行环境也需要允许创建网络命名空间。[安装脚本](pin-claude-setup.sh) · [AppArmor 配置](runtime/bwrap.apparmor)

**3. 在项目目录中启动。** 启动提示会显示本次模型 API 的协议、主机和端口。改过设置后，可以先用 `--version` 核对选中的地址。

```bash
cd /path/to/your/project
pin-claude --version
pin-claude
```

## 日常使用

| 命令 | 用途 |
| --- | --- |
| `pin-claude` | 打开交互会话，默认记录连接 |
| `pin-claude -p "概括这个项目" --output-format json` | 将参数交给 Claude，模型输出可直接用于管道 |
| `pin-claude --last` | 查看最近一次 Claude 会话的审计汇总 |
| `pin-claude --clear-logs` | 删除当前安装中所有会话和自检的 `ALLOW` / `BLOCK` 裁决日志，并显示删除的文件数 |
| `pin-claude --self-test` | 检测公网访问、模型端点连通性和预期的拦截结果 |

启动器与 `claude` 共用原生用户设置和会话目录。它为本次启动附加 `--settings '{"skipWebFetchPreflight":true}'`，跳过 WebFetch 对 Anthropic 的域名预检。WebFetch 访问目标网站时仍经过沙箱代理。启动器还设置 `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`，并关闭可选遥测、错误报告、反馈和调查。[启动参数](runtime/pin-claude)

## 模型地址如何选择

每次启动会话或自检时，启动器按以下顺序选取第一个有值的地址。

1. Claude **用户设置**中的 `env.ANTHROPIC_BASE_URL`。
2. 启动 `pin-claude` 的进程环境中的 `ANTHROPIC_BASE_URL`。
3. Claude 官方 API `https://api.anthropic.com`。

沙箱按本次选中的**主机和端口**放行模型连接。要切换模型端点，请修改上述地址来源，然后重新启动会话。项目级设置和额外传给 Claude 的 `--settings` 由 Claude 自行加载，启动器在选择模型地址时只读取上列来源。认证信息由 Claude 用户设置或启动环境提供。[模型地址与凭据选择](runtime/model-api.py)

## 网络策略和名单

普通公网域名默认放行。厂商域名使用白名单，已知遥测主机使用黑名单。通过本仓库安装器安装后，实际生效的策略默认位于 `~/.local/share/pin-claude/config/policy.json`。如果自定义了安装根目录，请编辑该目录下的 `config/policy.json`。

| 目标 | 默认裁决 | 配置位置 |
| --- | --- | --- |
| 本次模型 API | 放行配置的主机和端口，同一主机上的其他端口拦截 | Claude 用户设置或上述回退来源 |
| Anthropic / Claude 旗下其他主机 | 仅放行白名单中的完整主机名，限 `443` 端口 | `vendorZones` 定义受管域及其子域，`publicVendorSites` 列出可访问主机 |
| 已知遥测主机 | 按完整主机名拦截，包括被选作模型端点的情况 | `telemetryHosts` |
| 其他公网域名 | 允许经代理连接，DNS 解析结果仍须通过地址检查 | `deniedResolvedAddresses` 可增加受限地址段 |
| IP 字面地址及内网目标 | 公网 IP 仅可作为选中的模型端点访问。回环、内网名称和受限地址段拦截 | 模型地址检查和沙箱规则 |

例如，要允许访问某个新的 Anthropic 文档主机，将完整主机名加入 `publicVendorSites`。要拦截一个公网采集端点，将完整主机名加入 `telemetryHosts`。这两个列表使用小写主机名，不使用 URL、端口或通配符。[默认策略模板](runtime/policy.json) · [策略实现](runtime/egress.mjs)

| 改动 | 如何生效 |
| --- | --- |
| 修改模型地址、端口或已安装的白名单 / 黑名单 | 保存后重新启动 `pin-claude`，无需重新 setup |
| 修改仓库里的默认策略模板 | 新安装自动采用。已有安装需将所需条目合并到实际生效的策略文件 |
| 更新了仓库里的启动脚本或运行时代码 | 从仓库根目录重新运行安装器，自检通过后切换版本 |

## 审计和自检

会话正常退出或按 Ctrl+C 结束后，启动器会在标准错误中打印汇总。下例表示沙箱允许了两次对模型主机的连接尝试，并拦截了一次遥测连接。

```text
ALLOW 2, BLOCK 1
ALLOW   gateway.example.com:9443   2
BLOCK   cdn.growthbook.io:443      1
```

`ALLOW` 统计的是策略放行次数。判断连接是否成功或为何失败，可对照启动时打印的两份日志。默认日志目录为 `~/.local/share/pin-claude/state/audit/`。

| 日志 | 内容 |
| --- | --- |
| `session-*.tsv` | 每次裁决的 UTC 时间、`ALLOW` / `BLOCK`、主机和端口 |
| `session-*.connect.log` | `strace` 记录的 `connect()` 系统调用、进程和返回结果 |
| `probe-*` | 自检产生的记录。`--last` 只选择 Claude 会话日志 |

运行 `pin-claude --clear-logs` 会永久删除上述会话和自检的 TSV 裁决日志。若命令提示审计目录正在使用，请等当前会话或自检结束后再清理。

`--self-test` 会访问 GitHub、Claude 文档和 npm 注册表，对所选模型端点执行 `HEAD` 请求，再检查预期拦截的遥测端点和云元数据地址。当官方 API 未被选作模型端点时，也会检查其拦截结果。自检测试的是网络路径和策略，模型认证需通过实际会话验证。最后的公网 IP 直连测试预期出现 `curl` 连接失败，可用命令退出码判断整次自检是否通过。

## 安装位置和排查

默认命令为 `~/.local/bin/pin-claude`，运行时位于 `~/.local/share/pin-claude/releases/`，`current` 指向通过自检的版本。安装时可用 `PIN_CLAUDE_ROOT` 和 `PIN_CLAUDE_BIN` 指定绝对目录。以后更新项目时，在仓库根目录再次运行 `./pin-claude-setup.sh`。自检通过后，安装器会在同一命令路径发布运行时。重复安装会复用相同版本的运行时，并保留已配置的网络策略。

| 现象 | 处理方式 |
| --- | --- |
| 安装成功，终端找不到命令 | 将命令目录加入 `PATH`。用 `command -v pin-claude` 查看当前实际运行的命令 |
| 启动时报 `Unset HTTP_PROXY/HTTPS_PROXY` | 在本次启动环境取消上游代理，例如 `env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy pin-claude`，让沙箱在宿主机解析和检查地址 |
| 启动提示的模型端口与预期不同 | 核对 `CLAUDE_CONFIG_DIR` 和用户设置中的完整 URL。用户设置的地址优先于 shell 环境变量 |
| 名单修改后仍看到原来的裁决 | 用 `command -v pin-claude` 确认命令来源，核对安装目录下的 `config/policy.json`，再开新会话。 |

默认配置只限制网络。Claude 和工具继续拥有当前 Linux 用户的文件权限，包括读取本地凭据的权限。普通公网域名可接收读写请求，所选模型服务也会收到发给模型的提示词、代码和工具输出。请在可信项目中使用，并按实际需要维护出站名单。

# Codex Local Spark (`codex-local-spark`)

**把自托管与本地大模型（RTX Spark Qwen3.8 Flash-Next FP4、vLLM、SGLang、Ollama）无缝接入 OpenAI Codex 桌面版与 CLI（0.171+）的工程套件、深度实战指南与配套 Agent Skill。**

[简体中文](README.md) | [English](README_EN.md)

---

## 生态矩阵（RTX Spark 开源三件套）

本仓库是 **RTX Spark 本地大模型工程套件** 的第 2 号仓库，与另外两个姊妹仓库协同使用：

| 仓库 | 定位 | 适用场景 |
|---|---|---|
| [`rtx-spark-skills`](https://github.com/yirancheng12-design/rtx-spark-skills) | RTX Spark（ARM64 GB10）底层推理基建、FP4 部署与运维技能集 | 在 Spark / Linux GPU 主机上拉起 vLLM、门户与隧道 |
| **[`codex-local-spark`](https://github.com/yirancheng12-design/codex-local-spark)** *(本仓库)* | **OpenAI Codex 桌面版 & CLI 本地/远程接入全案（三种路线 + 统一网关 + 服务端桥接 + Agent Skill）** | 让任意 Windows / Linux / macOS 上的 Codex 直接使用本地模型，或实现云端 GPT 与本地 Qwen **同窗无缝切换** |
| [`antigravity-local-collab`](https://github.com/yirancheng12-design/antigravity-local-collab) | Google Antigravity 接入本地 Qwen 网关（`127.0.0.1:17445`）与「云端架构师 + 本地构建者」双模协同插件 | 在 Antigravity 中混合调度 Gemini 云端规划与本地 RTX Spark 零 Token 成本执行 |

---

## 为什么需要这套工程方案？

在将本地或内网大模型（如运行在 NVIDIA DGX/RTX Spark GB10 上的 **Qwen3.8 Flash-Next FP4** 256K 上下文模型，或工作站上的 **Ollama Gemma 4 26B / Qwen3.8 27B 128K**、**vLLM**）接入 **OpenAI Codex（`codex-cli 0.171+` 与 Codex Desktop）** 时，直接改一行 `base_url` 往往会接连踩中以下深坑：

1. **协议鸿沟**：Codex 0.171+ 默认要求 **OpenAI Responses 协议（`wire_api = "responses"`）**，强依赖严格单调递增的 SSE `sequence_number`、`additional_tools` 开发者输入项，以及专用的 `/codex/catalog` 模型元数据格式（误填 `/v1/models` 会直接报 `failed to decode models response`）。
2. **同窗切换困局**：Codex 桌面版的模型选择器绑定在当前 `model_provider` 上——切到本地 Provider 就看不见 OpenAI 云端模型，切回 `openai` 本地模型又消失。
3. **配置与沙箱陷阱**：Codex 0.171+ 废弃了 `config.toml` 内的 `[profiles.*]` 写法；往已有 `config.toml` 顶部追加 `model = "..."` 会造成根区重复键导致 Codex 启动崩溃；Windows 缺少 `[windows] sandbox = "elevated"` 时所有工具调用都会被 `blocked by policy` 拦截。
4. **多人争抢显存**：单台 vLLM 引擎（如 `--max-num-seqs=4`）一旦被同事或后台长任务的请求占满，本机主人的交互式编码就会陷入漫长排队。

本仓库把生产环境中实测打磨出的 **三条完整接入路线**、**9 项协议级自动体检**、**127.0.0.1:17443 统一模型网关**、**服务端 Switchyard + 三通道公平闸门（`qwen-gate.py`）** 以及 **跨智能体配套 Skill** 一次性打包开源。

---

## 全景架构图：三条路线按需选型

```mermaid
flowchart TB
    subgraph Workstation["开发者终端（Windows / Linux / macOS · Codex Desktop & CLI 0.171+）"]
        CDX["Codex 桌面版 / codex CLI<br/>wire_api = 'responses'"]
        GW["路线 C：Codex 统一模型网关<br/>https://127.0.0.1:17443 (gateway.mjs)<br/>DPAPI 密钥保护 + 自动续跑校验 + LAN/隧道故障转移"]
    end

    subgraph LocalEngine["路线 A：本机直连推理（单机 GPU / Apple Silicon）"]
        OLLAMA["Ollama 0.7+ / 本地 vLLM<br/>http://127.0.0.1:11434/v1<br/>Gemma 4 26B / Qwen3.8 27B 128K"]
    end

    subgraph RemoteSpark["路线 B & C 上游：远程 / 局域网 GPU 服务器（RTX Spark GB10 / Linux GPU）"]
        NGX["Nginx :443（TLS + Bearer 鉴权）<br/>/codex/v1/* + /codex/catalog"]
        SWY["Switchyard :4100（Rust 协议桥）<br/>Responses ⇄ Chat Completions"]
        GATE["qwen-gate.py（三通道准入控制）<br/>:8201 主人道(8路) | :8202 访客道(2路+限流)"]
        VLLM["vLLM :8100<br/>Qwen3.8 Flash-Next FP4 (262,144 ctx)"]
        NGX --> SWY --> GATE --> VLLM
    end

    subgraph CloudAPI["OpenAI 云端"]
        OPENAI["https://chatgpt.com/backend-api/codex<br/>（自动识别 Windows 本机代理）"]
    end

    CDX -- "路线 A：极简本机直连" --> OLLAMA
    CDX -- "路线 B：主/访双通道叠加 Profile" --> NGX
    CDX -- "路线 C：单下拉菜单云+端同窗切换" --> GW
    GW -- "model == 'qwen'（20s 健康探测 LAN -> 隧道）" --> NGX
    GW -- "model == 'gpt-*'" --> OPENAI
```

---

## 三条接入路线深度对比

详细选型矩阵见 [`docs/01-three-routes-comparison.md`](docs/01-three-routes-comparison.md)：

| 维度 | 路线 A：轻量本机直连 Provider | 路线 B：远程 Spark + 主/访双通道 Profile | 路线 C：Codex 统一模型网关（`127.0.0.1:17443`） |
|---|---|---|---|
| **典型场景** | 本机跑 Ollama（Gemma 4 26B / Qwen3.8 27B 128K）或单机 vLLM | 多台无显卡办公机 / x86 服务器远程共享一台 RTX Spark | Windows 主力开发机，追求 **同一窗口内随时切换云端 GPT 与本地 Qwen** |
| **配置模板 / 入口** | [`examples/config.ollama-vllm-direct.toml`](examples/config.ollama-vllm-direct.toml) | `start-here.cmd` / `install-linux.sh` / [`examples/config.remote-spark-profiles.toml`](examples/config.remote-spark-profiles.toml) | `gateway/install-gateway.ps1` / [`examples/config.unified-gateway.toml`](examples/config.unified-gateway.toml) |
| **需要登录 ChatGPT？** | 不需要（`requires_openai_auth = false`） | 不需要（`requires_openai_auth = false`） | 可选（`codex_combined` 合并云端模型；`rtx_qwen_local` 纯离线免登录） |
| **同窗口云+端切换** | 需改 `config.toml` 并重启 | CLI 用 `--profile`；桌面版用 `switch-*.cmd` 切换根区 | **原生支持：同一个下拉菜单同时展示云端模型与 `qwen`，按轮次即时分流** |
| **主人 / 访客算力隔离** | 无 | **支持**（`qwen` 主人道 8 路并发；`qwen-guest` 访客道 2 路并发，绝不抢占主人算力） | **支持**（无缝对接上游 `qwen-gate`） |
| **跨网自动故障转移** | 仅本机 | 安装时探测局域网 -> 自动回退公网隧道 | **后台每 20 秒 `/health` 探测，LAN 断连秒切 Cloudflare 隧道 + 25s 冷却恢复** |
| **Agent 轮次防断流** | 依赖模型原生输出 | 依赖模型 + Switchyard 翻译 | **5s `response.in_progress` 保活 + 进度空话拦截 + 最多 3 次自动续跑** |
| **密钥存储安全** | 环境变量（可选） | 用户级环境变量 `QWEN_SPARK_API_KEY` | **Windows DPAPI 当前用户加密（`local-token.dpapi` + `token.dpapi`）** |

---

## 快速上手指南

### 路线 A：2 分钟直连本机 Ollama / vLLM

1. 确保 Ollama（`0.7+`）已拉取模型（例如 `ollama pull gemma4:26b` 或 `ollama pull qwen3.8:27b-128k`），或本地 vLLM 已开启工具解析器。
2. 参考 [`examples/config.ollama-vllm-direct.toml`](examples/config.ollama-vllm-direct.toml)，将以下片段合入 `~/.codex/config.toml`（注意根键必须在所有 `[表]` 之前，且不要重复）：

```toml
model = "gemma4:26b"
model_provider = "ollama-local"
model_reasoning_effort = "medium"

[model_providers.ollama-local]
name = "Ollama Local (Direct Responses)"
base_url = "http://127.0.0.1:11434/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
stream_idle_timeout_ms = 120000

[windows]
sandbox = "elevated"
```

---

### 路线 B：30 秒一键接入远程 RTX Spark（Windows / Linux / macOS）

1. **准备配置与密钥**：
   - 复制 `kit.env.example` 为 `kit.env`，按需修改 `SPARK_BASE=https://192.168.1.100`（跨网可填 `https://example-tunnel.trycloudflare.com`，或在 `secrets/SPARK_TUNNEL_URL.txt` 放入备用隧道地址）。
   - 将你的 `sk-rtx-...` 密钥放入 `secrets/codex-api-key.txt`（详见 [`secrets/README.md`](secrets/README.md)）。

2. **Windows 一键安装与 9 项体检**：
   双击仓库根目录的 **`start-here.cmd`**（或分步执行）：
   ```powershell
   # 先预览不写盘
   pwsh -NoProfile -File .\scripts\install.ps1 -DryRun

   # 正式写入 ~/.codex/config.toml + 独立叠加文件 + 自动跑 9 项协议体检
   pwsh -NoProfile -File .\scripts\install.ps1 -WithSkills
   ```

3. **Linux / macOS 一键安装与 9 项体检**（纯 `bash` + `curl`，零 Python 依赖）：
   ```bash
   cp kit.env.example kit.env
   bash install-linux.sh --with-skills
   bash selftest-linux.sh     # 最后一行打印 CODEX_ENDPOINT_OK 即全部通过
   ```

4. **日常切换与使用**：
   ```bash
   codex --profile qwen-spark          # 主人道：8 路并发，满血上下文
   codex --profile qwen-spark-guest    # 访客道：最多 2 路并发、限制单次输出，绝不占主人 GPU 名额
   ```
   Windows 下也可直接双击根目录快捷脚本：`switch-local.cmd`（切主人道）、`switch-guest.cmd`（切访客道）、`switch-cloud.cmd`（一键恢复首次切换前的默认模型）、`model-status.cmd`（查看当前模型并做根区重复键自检）、`list-models.cmd`（实时查询可用模型与思考档位）。

#### 9 项 Responses 协议体检清单（`selftest.ps1` / `selftest.sh`）

| 序号 | 检查项 | 验证目标 |
|---|---|---|
| 1 | `Model catalog` | `GET /codex/v1/models` 返回 HTTP 200 且非空 |
| 2 | `Local model isolation` | 模型列表仅暴露本地模型，绝不混入外部未授权模型 |
| 3 | `Non-stream response` | `POST /codex/v1/responses`（`stream=false`）完整往返问答 |
| 4 | `Stream output text` | SSE 流式正常产出 `response.output_text.delta` |
| 5 | `Stream reasoning` | SSE 流式正常产出 `response.reasoning_summary_text.delta` 思考增量 |
| 6 | `Stream completion` | SSE 正常以 `response.completed` 收尾 |
| 7 | `Monotonic sequence_number` | 所有 SSE 事件的 `sequence_number` 严格单调递增（防止 Codex 客户端断流报错） |
| 8 | `Function tool call` | 工具调用闭环（强制触发 `function_call` 并校验参数 JSON） |
| 9 | `Guest route (qwen-guest)` | 专项拦截 Switchyard `routes.toml` 下划线 `qwen_guest` 与连字符 `qwen-guest` 不匹配导致的 404 回归 |

---

### 路线 C：部署 Codex 统一模型网关（`127.0.0.1:17443`，云端 + 本地同窗切换）

在 Windows 主力机上运行 [`gateway/install-gateway.ps1`](gateway/install-gateway.ps1)（需要 PowerShell 7 `pwsh` 与 Node.js 20+）：

```powershell
# 1. 预览将要执行的动作（不改动系统）
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -DryRun

# 2. 一条命令完成：
#    - 部署文件到 %LOCALAPPDATA%\CodexRtx
#    - 调用系统内置 csc.exe 即时将 GatewaySupervisor.cs 编译为 GatewaySupervisor.exe（仓库绝不夹带二进制 .exe）
#    - 生成两把当前用户绑定的 DPAPI 密钥（local-token.dpapi 与 token.dpapi）
#    - 生成本机自签 Loopback TLS 证书链（GATEWAY_TLS_READY）
#    - 注册开机登录自启计划任务 + 每分钟端口看门狗任务
#    - 幂等写入 codex_combined / rtx_qwen / rtx_qwen_local 三个 Provider 到 ~/.codex/config.toml
pwsh -NoProfile -File .\gateway\install-gateway.ps1 -RegisterTask -MergeConfig
```

安装后打开 Codex 桌面版或 CLI，选择 `OpenAI + RTX_HOST`（`codex_combined`），即可在**同一个模型下拉菜单**中自由切换云端 GPT 模型与本地 `qwen` 模型，保留完整对话上下文。原理剖析详见 [`docs/02-unified-gateway-deep-dive.md`](docs/02-unified-gateway-deep-dive.md)。

---

## 服务端桥接套件（`server-bridge/`）

如果你的 GPU 服务器目前只跑了裸 vLLM / SGLang（仅提供 `/v1/chat/completions`），可以直接使用 [`server-bridge/`](server-bridge/README.md) 中的组件搭起完整的 Codex Responses 协议门户：

- [`server-bridge/routes.toml`](server-bridge/routes.toml)：Switchyard 路由配置（内含 `qwen` 主人道与 `qwen-guest` 连字符访客道双路由）。
- [`server-bridge/qwen-gate.py`](server-bridge/qwen-gate.py)：零第三方依赖的 Python 三通道公平准入闸门（`:8200` WebUI JWT 公平道 / `:8201` 主人优先道 / `:8202` Codex 访客限流道）。
- [`server-bridge/compose.gate.example.yaml`](server-bridge/compose.gate.example.yaml)：开箱即用的 Docker Compose 编排示例。
- [`gateway/src-patches/`](gateway/src-patches/)：针对 Switchyard 0.4.0 的 Rust 源码补丁（补齐 Codex 0.171+ 的 `additional_tools` 开发者项、MCP 命名空间工具拉平还原与原生输出校验）。

详细架构见 [`docs/03-server-responses-bridge.md`](docs/03-server-responses-bridge.md)。

---

## 配套跨平台 Agent Skill（`skills/codex-local-model`）

本仓库内置遵循开放标准的 [`skills/codex-local-model/SKILL.md`](skills/codex-local-model/SKILL.md)（含 [`agents/openai.yaml`](skills/codex-local-model/agents/openai.yaml) 与根目录 [`plugin.json`](plugin.json)），可直接安装进 **OpenAI Codex**、**Google Antigravity** 或 **Claude Code**，让 AI 智能体自动替你完成路线选型、无损修改 `config.toml`、安装网关与排查故障：

```bash
# 安装到 Codex 技能目录（或运行 install.ps1 -WithSkills / install.sh --with-skills）
cp -R skills/codex-local-model ~/.codex/skills/codex-local-model
```

在 Codex 中直接输入：
> `Use $codex-local-model to connect my local vLLM / RTX Spark server and run the 9-item self-test.`

---

## 仓库目录结构

```text
codex-local-spark/
├── README.md / README_EN.md               # 中英双语完整工程指南
├── kit.env.example                        # 跨平台接入配置模板（复制为 kit.env 使用）
├── plugin.json                            # 插件清单
├── start-here.cmd / install-windows.cmd   # Windows 双击快捷入口（全部采用 %~dp0 相对寻址）
├── selftest-windows.cmd / trust-ca.cmd    # Windows 9 项体检 / 私有根证书导入入口
├── switch-local.cmd / switch-guest.cmd    # 一键切主人道 / 切访客道
├── switch-cloud.cmd / model-status.cmd    # 一键切回原云端模型 / 根区重复键自检与状态查看
├── list-models.cmd / baseline-check.cmd   # 实时列出远端模型与思考档位 / 机器基线一致性比对
├── install-linux.sh / selftest-linux.sh   # Linux / macOS 快捷入口（纯 LF 换行）
├── secrets/
│   └── README.md                          # 本地密钥与可选 CA 证书放置说明（密钥本身已被 .gitignore 忽略）
├── examples/
│   ├── config.ollama-vllm-direct.toml     # 路线 A 配置示例（Ollama / 本地 vLLM 直连）
│   ├── config.remote-spark-profiles.toml  # 路线 B 配置示例（远程 Spark + 双通道 Profile）
│   └── config.unified-gateway.toml        # 路线 C 配置示例（127.0.0.1:17443 统一模型网关）
├── scripts/
│   ├── install.ps1 / install.sh           # Windows & Linux/macOS 幂等安装器
│   ├── selftest.ps1 / selftest.sh         # 9 项 Responses 协议自动化体检
│   ├── qwen-lib.ps1 / QwenHttpHelper.cs   # 跨版本 HTTP/SSE 客户端、Clash fake-ip 诊断、Set-QwenCodexDefault
│   ├── probe-codex-endpoint.mjs           # Node.js 版 Responses 端点深度探针
│   ├── baseline.ps1                       # 多机部署基线采集与逐项对照工具
│   └── trust-ca.ps1                       # Windows 当前用户受信任根证书安装脚本
├── tools/
│   ├── switch-model.ps1                   # config.toml 根区原子切换器（local/guest/cloud/status/list/effort）
│   └── start-here.ps1                     # 首次自动安装 + 9 项体检 + 状态引导主逻辑
├── gateway/
│   ├── gateway.mjs                        # 127.0.0.1:17443 统一模型网关核心实现
│   ├── GatewaySupervisor.cs               # 纯 C# 守护进程源码（安装时由内置 csc.exe 即时编译）
│   ├── install-gateway.ps1                # 网关一键安装、DPAPI 加密、证书生成与计划任务注册
│   ├── initialize.ps1 / local-key.ps1     # Loopback TLS 证书签发 / DPAPI 令牌读取
│   ├── qwen-catalog.json                  # Codex 专用模型元数据定义（262,144 上下文）
│   ├── cloud-catalog-snapshot.json        # 干净的空目录回退桩（运行时按当前登录账号本地刷新）
│   ├── qwen-prefix-warmup.json            # 空闲期 vLLM KV 前缀缓存预热模板
│   ├── check-combined.mjs / probe-tools.mjs / test-crossnet.mjs
│   ├── rtx-codex-provider/                # 上游 DPAPI 令牌读取与 Codex app-server RPC 校验器
│   ├── src-patches/                       # Switchyard 0.4.0 OpenAI Responses Rust 编解码器补丁
│   └── tasks/*.xml                        # Windows 计划任务与看门狗 UTF-8 参考模板
├── server-bridge/
│   ├── README.md                          # 服务端 Nginx + Switchyard + qwen-gate 部署指南
│   ├── routes.toml                        # Switchyard 主人道 / 访客道（含连字符别名）路由表
│   ├── qwen-gate.py                       # 三通道并发准入与 Token 限流闸门
│   └── compose.gate.example.yaml          # Docker Compose 编排模板
├── docs/
│   ├── 01-three-routes-comparison.md      # 三条接入路线架构对比与演进建议
│   ├── 02-unified-gateway-deep-dive.md    # 17443 统一网关内部机制深度解析
│   ├── 03-server-responses-bridge.md      # 服务端 Responses 协议桥接与主/访隔离详解
│   └── 04-troubleshooting-pitfalls.md     # 十大真实生产踩坑与排障手册
└── skills/
    └── codex-local-model/                 # 可直接复用的 Agent Skill（SKILL.md + agents/openai.yaml）
```

---

## 高频踩坑速查（详见 [`docs/04-troubleshooting-pitfalls.md`](docs/04-troubleshooting-pitfalls.md)）

1. **`curl: (35) schannel: failed to receive handshake`**：本机代理（Clash / Mihomo / Surge）开启了 TUN + `fake-ip`，将隧道域名劫持到了 `198.18.x.x`。把隧道域名加入代理 `DIRECT` 直连白名单，或在内网优先走局域网 IP。
2. **`Refusing to start the interactive TUI`（连 `codex --version` 都报错）**：当前终端环境变量 `TERM=dumb` 导致 Codex 拒绝启动，先执行 `$env:TERM = $null`（PowerShell）或 `env -u TERM`（Bash）。
3. **`failed to parse config`**：`config.toml` 根区出现了重复的 `model` 或 `model_provider` 键。运行 `model-status.cmd` 自检，并始终通过 `Set-QwenCodexDefault`（`switch-*.cmd`）就地原子更新根键。
4. **工具调用报 `blocked by policy`**：Windows 下 `~/.codex/config.toml` 缺少 `[windows] sandbox = "elevated"`。
5. **访客道报 `404 No route registered for model qwen-guest`**：Switchyard 按模型名精确匹配路由 ID，务必确认服务端 `routes.toml` 同时配置了连字符版 `id = "qwen-guest"`。

---

## 安全与隐私设计

- **零内置凭据与零二进制黑盒**：本仓库不包含任何私钥、证书（`.crt`/`.key`/`.pem`）、DPAPI 密文（`.dpapi`）、预编译可执行文件（`.exe`）或账号目录快照。
- **当前用户级加密**：统一网关使用 Windows DPAPI（`DataProtectionScope.CurrentUser`）加密本机闸门令牌与上游 `sk-rtx-` 密钥，落盘密文与当前机器及当前登录账号强绑定。
- **最小改动与可逆备份**：所有修改 `~/.codex/config.toml` 的脚本均只维护带显式标记的独立片段，并在每次写盘前自动生成 `.bak-<时间戳>` 与 `qwen-spark-switch-backup.json`，随时可一键无损卸载还原。

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源（`gateway/src-patches/` 下的 Switchyard 补丁文件遵循上游 Apache-2.0 协议）。

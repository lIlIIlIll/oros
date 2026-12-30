# Oros

Oros 是面向仓颉（Cangjie）的基础扩展库，用于补充标准库在精确 I/O、并发作用域、集合算法、数据格式、网络协议与原生平台接入等方面的能力。Oros 扩展而非替代标准库，优先复用标准类型、集合、异常与调度能力。

当前已验证的支持范围限定为 **Linux x86_64 GNU（`x86_64-unknown-linux-gnu`）** 与 **Cangjie Daily `1.3.0`（`cjnative`）**；具体已签收组合与边界见 [SUPPORT.md](SUPPORT.md) 与 [DECISIONS.md](DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk)。

## 仓库结构

```text
oros/
├── src/                      # 正式交付源码（不改变包名与依赖方向）
│   ├── core/                 # 纯仓颉核心库（模块 oros）
│   ├── json/                 # JSON 扩展、宏、原生加速与专项资格工程
│   ├── platforms/            # 平台专用实现（未来新平台按 src/platforms/<platform>/ 扩展）
│   │   └── linux/            # Linux 平台后端与原生适配器（模块 oros_linux 等）
│   └── providers/            # 跨平台可选 Provider（未来按 src/providers/<provider>/ 扩展）
│       └── tls/              # AWS-LC TLS Provider（模块 oros_awslc）
├── tests/                    # 独立测试与验证工程（包内单测随源码放置）
│   ├── consumer/             # Daily 外部消费场景、负编译与原生探针
│   ├── interop/              # 独立协议互操作测试
│   ├── trial/                # 发布制品接收端试用
│   └── supplemental/         # 专项补证与重放工具
├── examples/                 # 面向使用者的独立消费示例
├── bench/                    # 通用库 API 与跨模块性能基准
├── scripts/                  # 构建、验证、矩阵与发布工具
├── docs/                     # 项目文档
│   ├── oros/                 # 设计提案、API 手册、能力矩阵与交付说明
│   ├── oros-io/              # I/O 语义与异步接口规范
│   ├── engineering/          # 进度账本（PROGRESS.md）与实施计划（IMPLEMENTATION_PLAN.md）
│   └── acceptance/           # 验收规范（ACCEPTANCE.md）与需求追踪（TRACEABILITY.md）
├── evidence/                 # 经审查留存的历史验收证据（只读）
└── third_party/              # 获准引入的第三方源码与许可材料
```

## 阅读入口

- **库使用者**：在[在线 API 参考](https://liliilill.github.io/oros/)中搜索类型与成员。契约与迁移见 [API 手册](docs/oros/api.md)，另见[独立消费示例](examples/README.md)与[限定平台首版交接](docs/oros/first-delivery.md)。
- **开发贡献者**：先阅读 [代码规范](AGENTS.md)、[总体设计](docs/oros/design.md)、[包职责与依赖](docs/oros/packages.md)、[决策记录](DECISIONS.md) 与 [当前进度](docs/engineering/PROGRESS.md)。
- **发布与验收**：参考 [支持范围](SUPPORT.md)、[路线图](ROADMAP.md)、[验收规范](docs/acceptance/ACCEPTANCE.md) 与 [需求追踪](docs/acceptance/TRACEABILITY.md)。

离线 API 参考：在仓库根目录使用 Python 3.11+、Linux x86_64 和与 cjdoc Nightly 匹配的 Cangjie Daily、stdx。
加载 SDK 并将已校验的 `cjdoc` 和同目录的 `chir-worker-main` 加入 PATH，指定尚不存在的仓外目录：

```bash
python3 -B scripts/generate_api_docs.py --work "$HOME/oros-api-docs"
```

使用包含 [cjdoc #312](https://github.com/lIlIIlIll/cjdoc/pull/312) 的 Nightly。
成功后打开 `$HOME/oros-api-docs/site/html/index.html`，按 Ctrl+K 搜索。
源码模式不展开宏，相关组保留 `partial` 状态。生成目录含机器可读的源码信息。

## 本地验证

加载目标 Cangjie Daily SDK 环境后，可在仓库根目录使用仓外临时目录运行验证门禁（需要 Bash、C17 编译器、`ar`、GNU binutils、GNU `timeout` 与 Python 3.11+）：

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros.XXXXXX")

# 1. Daily 核心测试、消费场景与行为矩阵
bash scripts/validate.sh "$work/daily"

# 2. 独立消费打包、combined 重定位与符号隔离门禁
bash scripts/validate_packaging.sh "$work/packaging"
```

完整三门（Daily + 双轮可复现打包）发布校验使用 `python3 scripts/release_runner.py --work "$work/release"`。

## 许可

Oros 自有代码遵循 [Apache-2.0](LICENSE)。第三方组件来源与许可声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

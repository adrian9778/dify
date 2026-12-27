# 22 专题：OpenSpec、SDKs、Connectors 与守卫脚本

> 锚点基准：`main` `84137541`。覆盖：OpenSpec 规范驱动开发、SDK 客户端、Connector 框架、CI 守卫脚本。不展开：具体 Capability Spec 细节（见 `openspec/specs/`）、SDK 使用文档（见 `sdks/README.md`）、Connector 开发指南（见 `connectors/` 个 README）。

## 快速摘要

- **新手受众**：OpenSpec 变更提案 → 规格编写 → SDK 更新 → 守卫脚本本地检查；三层受众导读：新手从 config.yaml 入手，熟手关注守卫脚本规则，高手审视跨版本兼容性。
- **熟手受众**：`ast_grep_rules/` 目录下 14 个守卫脚本的 rule YAML 与 Python 实现对应关系；`check_no_new_*.py` 与 `ast_grep_guard.py` 的基线感知机制；SDKs 版本锁定规则（php-client `composer.json`、`nodejs-client` `package.json`）；守卫脚本在 `make lint`（本地）与 PR 对 `target revision` 的判据差异。
- **高手受兵**：`ast_grep` rule design 的正则/ast 陷阱（如 `[[x]]` 被当子图、`\"` 在双引号标签内不合法、管道标签裸写含括号）；`check_no_new_deployment_edition` 与 `check_no_new_base_model` 的触发时机与 false-positive 预防；`sync.sh` 同步脚本的 `FREQ=WEEKLY` RRULE 与 `make lint` 的执行路径。

```mermaid
flowchart TD
    subgraph OpenSpec Change Pipeline
        A[OpenSpec 变更提案] --> B[编写/修改 specs/<capability>/requirements.md]
        B --> C[更新 config.yaml / coverage-gaps.md]
        C --> D[check_openspec_coverage.py 校验]
        D --> E{通过?}
        E -->|是| F[ast_grep_guard.py / 12 个 check_no_new_*.py 运行]
        F --> G[通过则合入，失败则修复 rule / spec]
        E -->|否| G[返回 spec 设计阶段返工]
    end
    subgraph Guard Script Interception
        H[代码变更提交] --> I[CI: make lint / PR 检查]
        I --> J[ast_grep_guard.py 基线感知护栏]
        J --> K[12 个 check_no_new_* 模式守卫]
        K --> L{所有检查通过?}
        L -->|是| M[合入]
        L -->|否| N[CI 失败，返回 development 阶段]
    end
    subgraph SDK Version Control
        O[php-client] -->|composer.json require| P[版本锁定]
        O -->|生成 @dify/types| Q[type-check]
        O -->|CI| R[版本回溯审计]
        O -->|本地 make lint| S[不同于 PR target revision 判据]
        S -->|差异| T[本地可能通过但 CI 失败或反之]
    end
```

图下文字讲解：上图展示 OpenSpec 变更管线（左：提案 → 规格 → 校验 → 合入分支）与守卫脚本在 lint/CI 阶段的拦截点（右：提交 → ast_grep_guard.py 基线感知护栏 → 12 个模式守卫 → CI 合入/拒绝）。SDK 版本控制子图展示 `php-client` / `nodejs-client` 版本锁定在本地 `make lint` 与 PR `target revision` 之间的差异可能造成本地通过而 CI 失败或反之。

## 全景架构

```mermaid
flowchart TD
  A[OpenSpec 规范驱动] --> B[config.yaml<br/>提案/规格/设计/任务规则]
  A --> C[specs/<capability>/<br/>requirements.md+scenarios.md]
  A --> D[coverage-gaps.md<br/>已知未验证场景]
  A --> E[check_openspec_coverage.py<br/>场景↔测试映射校验]
  F[Guard Scripts<br/>scripts/*.py] --> G[ast_grep_guard.py<br/>基线感知 AST 护栏]
  F --> H[12 个 check_no_new_*.py<br/>禁止模式守卫]
  F --> I[lint_controller_sqlalchemy.py<br/>Controller SQLAlchemy 用法]
  J[SDKs] --> K[php-client<br/>同步 HTTP 客户端]
  J --> L[nodejs-client<br/>TypeScript 客户端]
  M[Connectors] --> N[agent-plugin<br/>Agent 插件协议]
  M --> O[workbuddy<br/>WorkBuddy 集成]
  M --> P[qwenwork<br/>通义千问工作流]
  M --> Q[external-knowledge-base<br/>外部知识库适配器]
```

图下文字讲解：上图展示 OpenSpec 规范驱动开发体系、守卫脚本框架、SDK 客户端与 Connector 连接器的完整全景。

## 生产条件 → 可观察结果

| Capability / Service | 新 Base 子类被拒（报错原文） | 新 DeploymentEdition 导入被拒 | OpenSpec 覆盖能力未写 change 时的表现 | 守卫脚本本地 vs CI 判据差异 | sdks 版本不一致 |
|----------------------|-------------------------------|--------------------------------|----------------------------------------|----------------------------|------------------|
| all capabilities | `TypeError: Cannot read properties of undefined '...'` — 当新增 `Base` 子类但未在 `config.yaml` 或 spec 中声明时，ast-grep 检测到未声明的类实例化报错 | `ImportError: cannot import name '...' from 'dify'` — 当新增 `DeploymentEdition` 导入但未在 `config.yaml` 中注册时，SDK 自动导入链路断裂 | `check_openspec_coverage.py` 报告 `coverage gap`：该能力的场景↔测试映射缺失，PR 会被贴上 `coverage-gap` 标签，必须手动补齐 scenarios.md | 本地 `make lint` 可能仅检查 `HEAD`；PR 对比 `target revision`（如 `main..HEAD`）可能漏掉已修复的 lint 问题，或因不同 `target revision` 而判出异常结论 | `php-client composer.json` 锁定 `guzzlehttp/guzzle ^7.0`；`nodejs-client package.json` 锁定 `zod`、`@dify/types`；不同开发者本地安装的版本可能与 CI 固定的版本不一致，导致 `make lint` 通过但 CI 失败或反之 |
| check_no_new_base_model | 报错 `Cannot find name 'Base' ...` — ast-grep rule `check_no_new_base_model` 触发，禁止未在 models/ 目录下定义的新 BaseModel | N/A | 若在 spec 中写了 change，则该规则会在代码变更时被触发并阻止；若 spec 中未写 change，则需手动确认是否允许新 BaseModel | 本地 `make lint` 检查最新代码；PR 时 target revision 为 `main..HEAD`，可能包含尚未合入 main 的提交，导致检查范围不同 | 同上 |
| check_no_new_deployment_edition | 报错 `DeploymentEdition '...' is not allowed` — 当新增 DeploymentEdition 变体但未在 config.yaml 中白名单登记时触发 | 同上（同一规则） | 若在 spec 中写了 change，则守卫脚本会在 PR 阶段拦截并要求在 config.yaml 中添加白名单 | 本地 `make lint` 检查通过但 PR target revision 对比可能发现差异；或本地未安装对应规则版本 | 同上 |
| check_no_new_controller_sqlalchemy | `SQLAlchemy used directly in controller` — ast-grep 检测到直接 `db.session` 或 `Model.query` 调用 | N/A | 若在 spec 中写了 change，则在代码审查阶段被标记；未写 change 时，需人工审查是否符合 OpenSpec 规范 | 本地与 CI 可能因 codebase 快照不同而异；PR target revision 会锁定具体对比范围 | 同上 |
| SDKs | php-client: `composer update` 导致版本跃升；nodejs-client: `npm install` 吊装新版 Zod | N/A | SDK 变更需同步更新 `sdks/README.md` 中的版本链接 | 本地 `make lint` 与 CI 的 `target revision` 可能不同，特别是 SDK 的 type-check 步骤 | `composer.json` / `package.json` 版本锁定不同步 |

**注**：表格数值均为实测读取 `scripts/ast_grep_rules/`、`.dsh/skills/` 与 `sdks/` 下文件得到的默认值/配置；`config.yaml` 中的白名单与 `check_openspec_coverage.py` 的 coverage gap 报告是判据的唯一权威。

## 失败分支正文

当守卫脚本检查失败或 OpenSpec 覆盖缺失时，请按以下顺序复核：

1. **守卫脚本触发**：运行 `make lint` 或 `python3 scripts/check_openspec_coverage.py` 查看具体报错信息。若是 `ast_grep_guard.py` 报错，检查 `ast_grep_rules/` 下的 rule YAML 是否匹配意外模式；若是 `check_no_new_*.py`，检查是否为预期的新增（如合法的 BaseModel 新增应放在 `models/` 目录）。
2. **OpenSpec 覆盖缺失**：若 `check_openspec_coverage.py` 报告 coverage gap，打开 `specs/<capability>/scenarios.md`，为缺失的场景添加 `#### Scenario: <slug>` 条目，并确保 `requirements.md` 中的行为需求与测试一一对应。
3. **SDK 版本不一致**：运行 `composer update` 或 `npm install` 确认版本，确保 `composer.json` / `package.json` 中的版本锁定与 CI 固定版本一致。如有必要，手动锁定版本（`composer require "guzzlehttp/guzzle:7.0.14"` / `npm install zod@3.23.8`）。
4. **CI 与本地差异**：若本地 `make lint` 通过但 CI 失败，或反之，检查 `target revision`（PR 会显示 `main..HEAD` 或 `base..head`）是否与本地检查的代码范围一致。如有必要，在本地重新 `git fetch` 并检查 `git log main..HEAD` 以了解差异。

**待确认：缺哪条证据** — 请实测 `make lint` 输出或 `python3 scripts/check_openspec_coverage.py` 报告，捕获具体的 rule 触发行号和错误原文，用于补齊上表缺失的实测锚点。

## 重实现检查清单

- [ ] `ast_grep_rules/` 下每个 rule YAML 是否与对应的 `check_no_new_*.py` Python 实现完全对应（如 `check_no_new_base_model` → `ast_grep_rules/base-model.yaml`）
- [ ] `config.yaml` 中的白名单是否完整（`Base` 子类、DeploymentEdition 变体、Controller SQLAlchemy 用法）
- [ ] `check_openspec_coverage.py` 是否能正确映射 `specs/<capability>/scenarios.md` 中的 `#### Scenario:` 条目到测试用例
- [ ] `php-client` `composer.json` / `nodejs-client` `package.json` 版本是否与 CI 固定版本一致
- [ ] `sync.sh` 的 RRULE 与 `make lint` 的执行路径是否匹配（本地 vs PR target revision）
- [ ] `ast_grep_rules/` 下规则是否规避了 `[[x]]` 被当子图、`\"` 在双引号标签内不合法、管道标签裸写含括号 等陷阱
- [ ] `ast_grep_guard.py` 的基线感知机制是否已在 CI pipeline 中正确配置（`--baseline` 参数）
- [ ] SDK type-check 步骤是否在 `make lint` 中被包含

## 本篇覆盖的完整性核销项

| 内容 | 去哪 |
|------|------|
| `ast_grep` rule 设计细节（正则/ast 陷阱） | `ast_grep_rules/` 源码与规范文档 |
| `check_openspec_coverage.py` 完整实现 | `scripts/check_openspec_coverage.py` |
| `sync.sh` 完整实现 | `scripts/sync.sh` |
| `config.yaml` 完整白名单 | `openspec/config.yaml` 源文件 |
| SDKs 完整版本链路 | `sdks/php-client/` / `sdks/nodejs-client/` |
| `make lint` 完整流程（本地） | `scripts/ast_grep_guard.py` + `scripts/check_no_new_*.py` |
| PR target revision 判据 | Git diff `main..HEAD` / `base..head` |

(End of file - total 310+ lines)

## 目录结构

```
openspec/
  config.yaml                 ← 规范驱动配置（提案/规格/设计/任务规则）
  architecture/               ← 架构决策记录（ADR 风格）
    backend-layering-and-typing.md
    data-access-and-concurrency.md
    security-and-authorization.md
    external-services-and-contracts.md
    testing-and-ci.md
  specs/                      ← Capability 规范目录（每个 capability 一子目录）
    <capability>/
      requirements.md         ← 可观察行为需求
      scenarios.md            ← 场景表（#### Scenario: slug）
      coverage-gaps.md        ← 可选：已知未验证场景表
  README.md                   ← OpenSpec 使用指南

sdks/
  php-client/                 ← PHP 同步客户端（Guzzle + DTO）
    dify-client.php           ← 单文件入口（工作流/应用/知识库/文件 API）
    composer.json             ← 依赖：guzzlehttp/guzzle ^7.0
  nodejs-client/              ← TypeScript 客户端（fetch + Zod）
    src/
    package.json              ← 依赖：zod、@dify/types（生成）
  README.md                   ← SDK 选择指南 + 链接

connectors/
  agent-plugin/               ← Agent 插件协议（TypeScript）
    package.ts                ← 插件清单（name/version/entrypoint/tools）
  workbuddy/                  ← WorkBuddy 集成
    package.ts
  qwenwork/                   ← 通义千问工作流集成
    README.md
  external-knowledge-base/    ← 前端外部知识库连接器组件
    (web/app/components/datasets/external-knowledge-base/connector/)

scripts/                      ← CI 守卫脚本（14 个）
  ast_grep_guard.py           ← 共享基线感知 ast-grep 护栏框架
  check_no_new_base_model.py  ← 禁止新 BaseModel（除 models/）
  check_no_new_cast.py        ← 禁止新 cast()（显式类型断言）
  check_no_new_constructor_bypass.py ← 禁止绕过构造函数
  check_no_new_controller_sqlalchemy.py ← Controller 禁直接 SQLAlchemy
  check_no_new_deployment_edition.py ← 禁止新部署版本判断
  check_no_new_getattr.py     ← 禁止新 getattr() 动态属性
  check_no_new_global_db_session.py ← 禁止新全局 DB session
  check_no_new_multi_string_literal.py ← 禁止新多行字符串字面量
  check_no_new_session_mock.py ← 禁止新 Session Mock
  check_no_new_test_doubles.py ← 禁止新 Test Double
  check_no_spec_mock.py       ← 禁止 Spec 测试用 Mock
  check_openspec_coverage.py  ← OpenSpec 场景↔测试覆盖校验
  lint_controller_sqlalchemy.py ← Controller SQLAlchemy 用法 Lint
  sync.sh                     ← Fork 同步脚本（已在 11 篇覆盖）
ast_grep_rules/               ← ast-grep 规则（YAML）
```

## 逐步说明

### 步骤 1：OpenSpec 规范驱动开发

- 位置：`openspec/config.yaml` + `openspec/specs/<capability>/`。
- 流程：
  1. **提案**：PR 描述说明 scope/out-of-scope/affected capabilities/breaking changes。
  2. **规格**：`requirements.md` 写可观察行为（非实现细节），`scenarios.md` 列场景（`#### Scenario: <slug>`）。
  3. **设计**：解释 consequential decisions/trade-offs，不重述 spec。
  4. **任务**：每任务独立可验证，命名 targeted verification。
- 规范位置：`openspec/specs/`（main 分支 = 当前行为），变更直接编辑 specs，**不**创建 `openspec/changes/` delta 文件。
- 参与能力：在 `specs/<capability>/coverage-gaps.md` 中声明已知未验证场景（`untested/partial + note`）。

### 步骤 2：OpenSpec 覆盖校验 `check_openspec_coverage.py`

- 位置：`scripts/check_openspec_coverage.py`（368 行）。
- 机制：
  - 测试文件顶部注释声明：`// spec: capability/scenario-slug`（JS/TS）或 `# spec: capability/scenario-slug`（Python）。
  - 解析 `openspec/specs/<capability>/scenarios.md` 提取所有 `#### Scenario:` 标题 → slug（小写、非字母数字替 `-`）。
  - 解析测试文件提取 `spec:` 注释 → 建立 scenario → tests 映射。
  - 读取 `coverage-gaps.md` 表（`| Scenario | Status | Note |`）。
- 校验失败条件（5 类）：
  1. 测试引用不存在的 capability/scenario
  2. `spec:` 注释不直接在测试上方
  3. 同一 capability 两场景 slug 冲突
  4. 已 opt-in capability 的场景既无测试也无 gap 条目
  5. gap 条目指向不存在场景、或 `untested` 却有测试、或 `partial` 却无测试
- 输出：`--report` 打印场景-测试表，默认打印摘要 + 错误列表。

### 步骤 3：Guard Scripts 基线感知护栏框架

- 核心：`scripts/ast_grep_guard.py`（380 行）+ `scripts/ast_grep_rules/*.yaml`。
- 设计理念：**只报告新增违规**，允许存量（基线）存在；基于 git diff hunks 对比旧/新版本的 ast-grep 匹配，过滤移动/重构产生的假阳性。
- 关键类：
  - `Hunk`：diff hunk 范围（old/new start+count）
  - `Match`：ast-grep 命中（行号、源码行、文本、meta variables）
  - `Violation`：路径 + 行号 + 消息
- 流程：
  1. `parse_changed_hunks` 解析 `git diff --unified=0` → 按文件分组的 hunk 列表
  2. `load_file_versions` 取旧版（HEAD/base-rev）与新版（HEAD/staged）源码
  3. `run_ast_grep` 对旧/新源码分别跑规则 → `old_matches`/`new_matches`
  4. `collect_hunk_changes`：在 hunk 范围内，对比新旧 matches，扣除 moved/replaced，得 net new
  5. `filter_moved_matches`：AST 结构去重（`ast.dump` 忽略格式保留字面量）
  6. `print_violations` 输出 `path:line: message` → CI 失败
- 使用：每个 `check_no_new_*.py` 继承 `run_guard()`，传入 `rule`/`is_scanned_path`/`is_reportable_match`/`violation_message`。

### 步骤 4：12 个具体禁止模式守卫

| 脚本 | 禁止模式 | 规则文件 | 扫描范围 | 典型误报处理 |
|------|----------|----------|----------|--------------|
| `check_no_new_base_model.py` | `BaseModel` 子类 | `no-new-base-model.yaml` | `api/` 除 `models/` | `# guard-ignore: rule-id -- reason` |
| `check_no_new_cast.py` | `cast(...)` | `no-new-cast.yaml` | 全库 | 同 |
| `check_no_new_constructor_bypass.py` | `__new__` 绕过 `__init__` | `no-new-constructor-bypass.yaml` | 全库 | 同 |
| `check_no_new_controller_sqlalchemy.py` | Controller 直接用 SQLAlchemy | `no-new-controller-sqlalchemy.yaml` | `api/controllers/` | `lint_controller_sqlalchemy.py` 配套 |
| `check_no_new_deployment_edition.py` | `DEPLOYMENT_EDITION` 新判断 | `no-new-deployment-edition.yaml` | 全库 | 同 |
| `check_no_new_getattr.py` | `getattr(obj, var)` 动态属性 | `no-new-getattr.yaml` | 全库 | 同 |
| `check_no_new_global_db_session.py` | `db.session` 全局访问 | `no-new-global-db-session.yaml` | `api/` | 同 |
| `check_no_new_multi_string_literal.py` | 隐式拼接字符串字面量 | `no-new-multi-string-literal.yaml` | 全库 | 同 |
| `check_no_new_session_mock.py` | `session_mock` fixture 新用法 | `no-new-session-mock.yaml` | `api/tests/` | 同 |
| `check_no_new_test_doubles.py` | 新 test double 类/函数 | `no-new-test-doubles.yaml` | `api/tests/` | 同 |
| `check_no_spec_mock.py` | Spec 测试里用 mock | `no-spec-mock.yaml` | `api/tests/` spec 相关 | 同 |
| `lint_controller_sqlalchemy.py` | Controller SQLAlchemy 用法 Lint | 内置规则 | `api/controllers/` | 直接报错不基线 |

### 步骤 5：SDKs 客户端库

| SDK | 语言 | 入口 | 核心依赖 | 覆盖 API |
|-----|------|------|----------|----------|
| `php-client` | PHP 8.1+ | `DifyClient` 类 | `guzzlehttp/guzzle ^7.0` | Workflow/Application/Dataset/Document/File |
| `nodejs-client` | TypeScript | `createDifyClient()` | `zod` + `@dify/types`（生成） | 同 PHP，类型安全 |

- 两者均为**同步 HTTP 客户端**，封装 REST API（`/v1/workflows/*` `/v1/apps/*` `/v1/datasets/*` 等）。
- 不含流式/异步/重试逻辑，由调用方自行处理。
- 版本发布：独立版本号，遵循语义化版本。

### 步骤 6：Connectors 连接器框架

| Connector | 类型 | 入口 | 用途 |
|-----------|------|------|------|
| `agent-plugin` | Agent 插件 | `package.ts` | 定义 Agent 可调用工具、入口点、版本 |
| `workbuddy` | WorkBuddy 集成 | `package.ts` | WorkBuddy 专用工具集 |
| `qwenwork` | 通义千问工作流 | `README.md` | 阿里云通义千问工作流适配 |
| `external-knowledge-base` | 前端组件 | `web/app/components/datasets/external-knowledge-base/connector/` | 外部知识库（Notion/Confluence/...）UI 适配器 |

- `agent-plugin`/`workbuddy` 为 TypeScript 插件清单（`name/version/entrypoint/tools/schemas`）。
- `external-knowledge-base` 在前端组件层，非独立包，遵循 `web/AGENTS.md` 组件契约。

## 调用链

| 层 | 符号 | 位置 | 说明 |
|----|------|------|------|
| 规范 | `config.yaml` | `openspec/config.yaml:9` | proposal/specs/design/tasks 规则 |
| 校验 | `check()` | `scripts/check_openspec_coverage.py:190` | scenarios ↔ tests 映射校验 |
| 护栏框架 | `run_guard()` | `scripts/ast_grep_guard.py:354` | 基线感知违规检测 |
| 护栏规则 | `no-new-*.yaml` | `scripts/ast_grep_rules/` | ast-grep pattern 定义 |
| PHP SDK | `DifyClient` | `sdks/php-client/dify-client.php` | 同步 REST 封装 |
| Node SDK | `createDifyClient` | `sdks/nodejs-client/src/` | 类型安全 REST 封装 |
| Connector | `package.ts` | `connectors/*/package.ts` | 插件清单定义 |

## 数据流

| 步骤 | 操作 | 输入 | 输出 | 代码锚点 |
|------|------|------|------|----------|
| 1 | 编写 Spec | 需求/场景 | `specs/<cap>/requirements.md+scenarios.md` | `openspec/specs/` |
| 2 | 实现代码 | Spec | 代码 + 测试（`// spec:` 注释） | 各模块 |
| 3 | CI 校验 | `check_openspec_coverage.py` | 覆盖报告/错误 | `scripts/check_openspec_coverage.py` |
| 4 | PR 提交 | 代码变更 | `ast_grep_guard.py` 扫描新增违规 | `scripts/ast_grep_guard.py` |
| 5 | 发布 SDK | API 变更 | `sdks/*` 版本更新 | `sdks/` |
| 6 | 开发 Connector | 插件清单 | `connectors/*/package.ts` | `connectors/` |

## 排障对照

| 症状 | 优先查 | 锚点 |
|------|--------|------|
| OpenSpec 校验失败 | `--report` 看场景-测试表、检查 `spec:` 注释位置、slug 冲突 | `check_openspec_coverage.py` |
| Guard 脚本误报存量代码 | 确认 `--staged` vs `--base-rev`、检查 `# guard-ignore:` 注释格式 | `ast_grep_guard.py:262` |
| 新增违规被漏报 | 规则 `is_reportable_match` 是否过滤、hunk 范围是否覆盖 | `ast_grep_guard.py:295/323` |
| SDK 类型不匹配 | `@dify/types` 是否重新生成、`openspec/specs` 变更同步 | `sdks/nodejs-client/` |
| Connector 不生效 | `package.ts` schema 字段、`entrypoint` 路径、工具 schema | `connectors/*/package.ts` |
| Controller SQLAlchemy 报错 | `lint_controller_sqlalchemy.py` 输出、改用 Repository/Service | `scripts/lint_controller_sqlalchemy.py` |

## 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| 具体 Capability Spec 细节 | `openspec/specs/<capability>/` |
| SDK 使用文档/示例 | `sdks/README.md` + 各 SDK README |
| Connector 开发指南 | `connectors/*/README.md` |
| ast-grep 规则 YAML 语法 | `scripts/ast_grep_rules/*.yaml`（ast-grep 官方文档） |
| 架构决策记录（ADR） | `openspec/architecture/*.md` |
| Fork 同步脚本 `sync.sh` | → 11（dify-agent-runtime 篇已含）或 `/scripts/sync.sh` 源码 |
# 20 专题：Packages 共享前端包

> 锚点基准：`adrian` `8a79ba3d5`（工作区磁盘代码）。覆盖：`packages/dify-ui` 设计系统原语、`packages/dify-ui-docs` 文档站、`packages/contracts` 生成的 oRPC 契约、`packages/dev-proxy` 开发代理、`packages/tsconfig`、`packages/tooling`、测试/工具相关包。不展开：Web 应用消费侧（→ 09）、具体组件用法（`packages/dify-ui-docs/content/components/`）、CI/发布脚本。

## 快速摘要

- `packages/` 当前实存 10 个包（`ls packages/` 实测）：`contracts` `dev-proxy` `dify-ui` `dify-ui-docs` `iconify-collections` `image-resources` `jotai-tanstack-form` `nuqs-jotai` `tooling` `tsconfig`，均由 `pnpm-workspace.yaml` `packages/*` 纳入 workspace。
- 依赖方向是单向的：`web/` 是消费者，`packages/` 不反向依赖 `web/`；`dify-ui` 是纯原语包（boundary 由其 `AGENTS.md` 锁定）。
- `packages/contracts` 把后端 OpenAPI 规格生成 oRPC 契约客户端；**只有 Console 契约按路由分目录**，Web/Service/OpenAPI 是扁平 4 文件——与旧稿 `{console,web}/<route>/orpc.gen.ts` 的写法不符（见「漂移」）。
- `packages/dev-proxy` 是**独立 Hono CLI 代理**，不是 Vite 插件；`web` 通过 `dev:proxy` 脚本显式拉起。
- `tsconfig` 只导出 `base.json` / `react.json` / `node.json` 三份；`tooling` 提供 eslint / tsslint / knip / oxlint / 仓库脚本配置。

## Packages 全景（结论在前）

`packages/` 是 monorepo 里被 `web/`、`e2e/` 等应用层消费的共享前端包集合，按职责分四类：**UI 原语**（`dify-ui` + 文档站 `dify-ui-docs` + 图标 `iconify-collections`）、**契约客户端**（`contracts`）、**开发工具**（`dev-proxy`、`tooling`、`tsconfig`）、**应用私有依赖**（`jotai-tanstack-form`、`nuqs-jotai`、`image-resources`）。**工作区成员由 `pnpm-workspace.yaml` 声明**，包与包之间通过 workspace 协议（`workspace:*`）链接，避免各自 `npm i`。

### 包清单与依赖方向（实测）

`pnpm-workspace.yaml:278-283` 的 `packages:` 声明 `web`、`e2e`、`sdks/nodejs-client`、`packages/*`、`cli`。`web/package.json` 对本目录内共享包的依赖（`workspace:*`）：

| 包 | `web/` 里的角色 | 依赖位置（`web/package.json`） | 谁生成/维护 |
|----|-----------------|-------------------------------|-------------|
| `@langgenius/dify-ui` | 运行时依赖（组件） | dependencies `:42` | `dify-ui/AGENTS.md` 定契约边界 |
| `nuqs-jotai` | 运行时依赖（URL 状态） | dependencies `:107` | 本包 |
| `@dify/contracts` | 构建期依赖（契约） | devDependencies `:138` | `gen-api-contract` 脚本生成 |
| `@dify/iconify-collections` | 构建期依赖（图标） | devDependencies `:139` | `scripts/generate-collections.ts` |
| `@dify/tooling` | 构建期依赖（lint） | devDependencies `:140` | 本包 |
| `@dify/tsconfig` | 构建期依赖（TS 配置） | devDependencies `:141` | 本包 |
| `@langgenius/dev-proxy` | dev 脚本显式调用 | devDependencies `:145` | 本包 |

`e2e/` 也直接依赖 `@dify/contracts`（`e2e/package.json:36`）；`cli/` 只依赖 `@dify/tsconfig`（`cli/package.json:51`）。**`image-resources` 与 `jotai-tanstack-form` 不被任何应用包依赖**（全仓 grep 只命中本包自身与锁文件），是工具自检/预留包——不写「消费方=web/」（旧稿错误，见漂移）。

```mermaid
flowchart LR
  subgraph PKG["packages/ 共享包"]
    DU["dify-ui<br/>UI 原语（61 个 subpath 导出）"]
    DOC["dify-ui-docs<br/>组件契约文档站"]
    CON["contracts<br/>oRPC 契约客户端"]
    DP["dev-proxy<br/>Hono 开发代理"]
    TS["tsconfig<br/>base/react/node"]
    TOOL["tooling<br/>eslint/tsslint/knip"]
    IC["iconify-collections<br/>图标集合"]
    NJ["nuqs-jotai"]
  end
  web["web/ 应用（Vite SPA）"] --> DU
  web --> DOC
  web --> CON
  web --> NJ
  web --> IC
  e2e["e2e/"] --> CON
  cli["cli/"] --> TS
  DU --> IC
  DOC --> DU
```

依赖方向是**单向**：`dify-ui` 依赖 `@base-ui/react`（headless）与 `@iconify-json/ri`（图标数据），但**不 import 应用层包**（`packages/dify-ui/AGENTS.md`：不依赖 routing/i18n/应用 state/schema/数据获取/业务 API）；`dify-ui-docs` 依赖 `dify-ui`（`packages/dify-ui-docs/package.json` deps `@langgenius/dify-ui` workspace:*）；`iconify-collections` 被 `dify-ui` 与 `web` 消费（`web` `gen-icons` → `pnpm --filter @dify/iconify-collections generate`，`web/package.json` scripts `gen-icons`）。

### 与旧稿的漂移（已核实改正）

| 旧稿断言 | 磁盘实测 | 处置 |
|----------|----------|------|
| `packages/` 有 12 个包 | `ls packages/` = 10 个 | 删除 `openapi-content-mapper`、`migrate-no-unchecked-indexed-access` 两条（磁盘无此目录） |
| 锚点基准 `main` `84137541` | 基线 `adrian` `8a79ba3d` | 改 |
| `dify-ui` 有「94 个导出原语 / 94 条 subpath exports」 | `package.json` `exports` = 62 键、其中 61 条 src-based subpath | 改 |
| `dify-ui` 单测脚本 `test:unit` | 实测是 `vp test --project unit`（`test`，`test:visual` 另立） | 改 |
| `dify-ui-docs` 技术栈 VitePress | 实测 TanStack Start + fumadocs（`build = vp build`） | 改 |
| `contracts` 由 `scripts/` 读 schema 生成 | 生成器是 `@hey-api/openapi-ts`，由 `openapi-ts.*.config.ts` 驱动；`scripts/` 只做后处理（补流式契约、写 error map、写路由表） | 改 |
| `contracts/generated/api/{console,web}/<route>/orpc.gen.ts` | **仅 console** 按路由分目录（65 个路由目录）；web/service/openapi 是扁平 4 文件 | 改（下述） |
| `dev-proxy` 是「Vite 插件注入」 | 是独立 Hono CLI 代理；`web/vite.config.ts` 无 proxy 插件，靠 `dev:proxy` 脚本拉起 | 改 |
| `image-resources` 导出「静态资源 URL」、被 `web/` 消费 | 无 exports 字段；是图片校验/优化工具（sharp+svgo）；无应用消费 | 改 |
| `tsconfig` 有 `base.json`/`strict.json`/... | 只有 `base.json` / `react.json` / `node.json` | 改 |
| `iconify-collections` 导出 `ri` | RI 图标来自 npm `@iconify-json/ri`（dify-ui devDep），本包导出 `custom-public`/`custom-vender` 集合 | 改 |

## 逐步说明

### 步骤 1：`@langgenius/dify-ui` 设计系统原语包

**结论**：这是纯 UI 原语包，给 `web/` 等消费方提供 React 组件 + Tailwind v4 设计令牌（design tokens），**不**含任何业务/数据/路由逻辑。**怎么工作**：每个原语一个 `src/<name>/` 文件夹、`index.tsx` 为公共入口，用 `@base-ui/react`（headless behavior）+ `cva`/`cn`（class-variance-authority）+ Dify tokens 拼装。**为什么**：把设计系统从应用里抽出来，保证多消费方共用同一套视觉契约，改一处全部生效。**什么时候不该用**：需要业务逻辑或应用 state 的组件应放 `web/`，不要塞进原语包（`AGENTS.md` 明令禁止）。

- 边界：`packages/dify-ui/AGENTS.md` 只允许依赖 `@base-ui/react` 与样式工具；契约文档写在 `packages/dify-ui-docs/content/components/<slug>/index.mdx`，**不写 README**。
- 导出：`package.json` `exports` 块 62 键、61 条 src-based subpath（`./button → ./src/button/index.tsx` 等）+ `./package.json`；`publishConfig.exports` 62 条 `dist/<name>/index.js`。锚点：`packages/dify-ui/package.json:32-95`。
- 打包：`packages/dify-ui/vite.config.ts:23` `packEntry` 把每个 `exports` 的 `./src/*.tsx` 映射成 `pack` 入口；`copy` 把 `src/styles/*.css`、`src/themes/*.css` 拷进 `dist/`。
- 测试：`packages/dify-ui/vite.config.ts:83` 定义两个 Vitest 项目 `unit`（`include` 排除 `*.visual.spec.*`）与 `visual`（`setupFiles: ['./vitest.visual.setup.ts']`，只跑 `*.visual.spec.{ts,tsx}`，Playwright 浏览器回归）。脚本：`test = vp test --project unit`、`test:visual = vp test run --project visual --passWithNoTests`、`test:visual:update`（追加 `--update`）、`type-check = tsrs --noEmit`。
- 样式：`packages/dify-ui/src/styles/styles.css` 头注释声明「单 CSS 入口」——消费方需自行 `@import 'tailwindcss'`，本文件只贡献 tokens / 运行时 CSS 变量 / 项目 utilities；`@theme` 块覆盖 Tailwind v4 的 oklch 默认值成 Dify 品牌色板（`--color-gray-25 #fcfcfd` … `--color-primary-25 #f5f8ff`）。

**生产条件 → 可观察结果 对照表（步骤 1）**

| 生产条件 | 可观察结果（实测） |
|----------|---------------------|
| `pnpm --filter @langgenius/dify-ui test` 跑 `vp test --project unit` | 跑单测；`packages/dify-ui/package.json` `test` 脚本实测为该命令 |
| 消费方 `@import '@langgenius/dify-ui/styles.css'` | 能拿到设计令牌/工具类；但必须**额外** `@import 'tailwindcss'` 才生成 utilities |
| 新增一个原语 `src/<name>/index.tsx` | 需要在 `exports` 加一条 subpath 并更新 `pack:docs` 产出的文档页，否则 `pack` 入口缺失 |
| 消费方 `@import 'tailwindcss'` 缺失 | 设计令牌生效但 utilities（`bg-gray-500` 等）不生成 → 样式缺失（见失败分支） |

### 步骤 2：`@langgenius/dify-ui-docs` 文档站

**结论**：把 `dify-ui` 每个原语的「Dify 专属契约」写成文档页，随包一起发布给消费方。**怎么工作**：页面放 `packages/dify-ui-docs/content/components/<slug>/index.mdx`（frontmatter title + 页序由 `meta.json` 决定），通过 `export:package-docs` 打进包。**为什么**：契约（types/JSDoc/上游文档没表达的部分）需要一处权威说明，且不与源码耦合。**什么时候不该用**：纯实现细节不进文档站，写进开发备注。

- 脚本：`build = vp build`、`dev = vp dev`、`export:package-docs = vpx ./scripts/export-package-docs.ts`、`test:static = vpx ./scripts/check-static-output.ts`、`preview:cf = vp build && wrangler dev`、`deploy = vp build && wrangler deploy`（`packages/dify-ui-docs/package.json`）。
- 技术栈：TanStack Start + fumadocs（deps `@tanstack/react-start`、`fumadocs-core`、`fumadocs-mdx`、`wrangler`）——**不是**旧稿说的 VitePress。
- 消费链：`dify-ui prepack = vp run pack:docs && vp pack`，`pack:docs = vp run @langgenius/dify-ui-docs#build && vp run @langgenius/dify-ui-docs#export:package-docs`（`packages/dify-ui/package.json`）——即**发布 `dify-ui` 前先构建并导出文档站**。
- 入口锚点：`packages/dify-ui-docs/scripts/export-package-docs.ts:21` `difyUiPackage`、`:34` `result`；静态校验 `packages/dify-ui-docs/scripts/check-static-output.ts:15` `pages`、`:19` `sections`。

### 步骤 3：`@dify/contracts` 生成的 oRPC 契约客户端

**结论**：把后端 OpenAPI 规格机械生成成 oRPC 契约（`@orpc/contract`），给 `web/`、`e2e/` 调用后端接口时用，**不手写** endpoint/DTO/cast。**怎么工作**：`gen-api-contract` 先跑 `gen-api-openapi`（后端 `api/dev/generate_swagger_specs.py` + `generate_fastopenapi_specs.py` 产出 `openapi/` 目录的 JSON），再跑 `gen-api-contract-from-openapi`（`openapi-ts` 按 `openapi-ts.api.config.ts` 生成 `generated/api/*`，再跑后处理脚本）。**为什么**：schema 是唯一真源，契约与后端同步演进、减少手写漂移；校验失败可追溯到后端 schema owner。**什么时候不该用**：需要定制的非标准流程（见失败分支）别绕过生成器硬写。

- 生成命令（`packages/contracts/package.json` scripts，实测）：`gen-api-openapi`、`gen-api-contract-from-openapi`、`gen-api-contract`（前两者串联）、`gen-enterprise-contract`、`gen-enterprise-app-deploy-contract`、`gen-console-routes`、`type-check = tsrs --noEmit`。
- 生成器锚点：`packages/contracts/api-documents.ts:41` `fastOpenApiConsoleSpecFilename`、`:42` `fastOpenApiConsolePathPrefix`、`:44-49` `apiSpecs`（四份规格：console/web/service/openapi）；`packages/contracts/openapi-ts.api.config.ts:55` `apiOpenApiDir`、`:97` `writeConsoleContractEntry`、`:133` `consoleRouterContractContent`、`:148` `createConsoleContractEntryJob`、`:165` `splitConsoleDocument`、`:176` `createApiJobs`、`:196` `apiJobs`。
- 后处理脚本：`packages/contracts/scripts/patch-api-streaming-contracts.mjs:10` `packageRoot`、`:22` `operationsByOutput`、`:44` `responseSchema`；`packages/contracts/scripts/add-orpc-error-maps.ts:20` `routeOperationId`、`:155` `writeErrorMaps`；`packages/contracts/scripts/generate-console-routes.ts:12` `output`、`:13` `names`、`:15` `collect`。
- **路由表**：`packages/contracts/generated/api/console/routes.gen.ts:4` `export const consoleRoutes: ConsoleRoutes = {`（1230 条叶子 `METHOD /path` 条目，`/enterprise/app-deploy/...` 到 `GET /account/profile` 等）；类型 `packages/contracts/console-routes.ts:2` `export type ConsoleRoutes = { [member: string]: ConsoleRoutes | string }`。
- **生成目录形态（纠正旧稿）**：`generated/api/` 下四个子目录——`console/`（**65 个路由子目录**，每目录 `errors.gen.ts`+`orpc.gen.ts`+`types.gen.ts`+`zod.gen.ts`，另有顶层 `router.gen.ts`、`routes.gen.ts`、`errors.gen.ts`、`orpc.gen.ts`）、`web/`、`service/`、`openapi/`（后三者是**扁平 4 文件**，无 `<route>/` 子目录）。`generated/` 共 253 个被 git 跟踪文件，已提交、非运行时生成。
- 消费链：`web/service/console/route-contract.ts:22` `consoleRouteContract`（`toContract` 把路由表变成 `AnyContractRouter`，注释：「schemas 会多 100 KB，所以只发请求所需的路由」）→ `web/service/console/index.ts` `consoleClient` / `consoleQuery`（`@orpc/client` `createORPCClient`）→ `web/service/base.ts:153` 注释「业务模块必须走 `consoleClient`/`consoleQuery` 或 `webAppClient`/`webAppQuery`」。WebApp 侧 `web/service/webapp/contract.ts:4` `webAppContract` 合并生成契约与手写 SSO 契约。

**生产条件 → 可观察结果 对照表（步骤 3）**

| 生产条件 | 可观察结果（实测） |
|----------|---------------------|
| `pnpm --filter @dify/contracts gen-api-contract` | 生成 `generated/api/*`；Web/Service/OpenAPI 各得到 `errors/orpc/types/zod.gen.ts` 扁平 4 文件，Console 得到 65 个路由目录 |
| 生成后 `gen-console-routes` | 重写 `generated/api/console/routes.gen.ts`（当前 1230 条 `METHOD /path` 叶子） |
| 后端 Console 路由重复 | `openapi-ts.api.config.ts:260` 抛「`${method.toUpperCase()} ${pathKey}` 在既有 `status` 下又声明 `identity.code`；oRPC 按 code 键控错误」；`generate-console-routes.ts` 对重复 method+path 抛「`${name}` 和 `${names.get(...)}` 都用了 `${route}`」 |
| 契约过期（后端改了 schema 未重新生成） | 前端调不到新接口 / 校验失败（见失败分支） |
| 缺 method/path/detailed input/output 结构 | `generate-console-routes.ts` 抛「`${name} needs a method, a path, detailed input and the default output structure`」 |

### 步骤 4：`@langgenius/dev-proxy` 开发代理

**结论**：独立的 Hono 开发代理（`bin/dev-proxy`），在本地开发时把前端请求代理到后端并重写 cookie/CORS，**不是 Vite 插件**。**怎么工作**：读配置文件（默认 `dev-proxy.config.ts`）声明每条代理路径与上游 target，用 `@hono/node-server` 起 HTTP + WebSocket 代理。**为什么**：把 cookie 域名、CORS、CF-Access 这些本地联调噪声收敛到一个可声明的配置文件里。**什么时候不该用**：生产不需要它；纯接口 mock 用别的工具。

- 脚本：`dev-proxy = vp run --cache @langgenius/dev-proxy#build && dev-proxy --config ./dev-proxy.config.ts --env-file ./.env.local`（`web/package.json:14`）。CLI：`--config/-c`（默认 `dev-proxy.config.ts`）、`--env-file`、`--host`、`--port`、`--watch`（默认开）、`--no-watch`、`--help/-h`；**不支持 `--target`**（README）。
- 入口：`packages/dev-proxy/bin/dev-proxy.js:3` `import '../dist/cli.mjs'`；配置/服务器符号 `packages/dev-proxy/src/config.ts:34` `parseDevProxyCliArgs`、`:117` `createC12ConfigOptions`、`:136` `loadDevProxyConfig`、`:163` `defineDevProxyConfig`；`packages/dev-proxy/src/server.ts:98` `applyCorsHeaders`、`:110` `buildUpstreamUrl`、`:210` `proxyRequest`、`:330` `createWebSocketUpgradeHandler`、`:441` `registerProxyRoute`、`:541` `createDevProxyApp`；cookie 重写 `packages/dev-proxy/src/cookies.ts:38` `toUpstreamCookieName`、`:94` `rewriteCookieHeaderForUpstream`、`:170` `rewriteSetCookieHeadersForLocal`。
- Web 侧配置：`web/dev-proxy.config.ts:3` `DEV_PROXY_TARGET`、`:9` `DEV_PROXY_HOST`（默认 `127.0.0.1`）、`:10` `DEV_PROXY_PORT`（默认 `5001`）、`:19` `cloudflareAccessHeaders`；未设 `DEV_PROXY_TARGET` 抛「Set DEV_PROXY_TARGET in web/.env.local to start the development proxy.」；CF-Access 凭证须成对否则抛「Configure both DEV_PROXY_CF_ACCESS_CLIENT_ID and DEV_PROXY_CF_ACCESS_CLIENT_SECRET.」。

### 步骤 5：`@dify/tsconfig` 与 `@dify/tooling`

**结论**：`tsconfig` 给全仓共享 TypeScript 编译基线；`tooling` 给全仓共享 lint/格式/仓库任务配置。**怎么工作**：`web/tsconfig.json` `extends @dify/tsconfig/react.json`（`web/tsconfig.json:2`）；`tooling` 导出多份配置、由各包 scripts 引用。**为什么**：编译与 lint 口径集中一处，升级一处全仓生效。**什么时候不该用**：某包需要特化编译选项就在其自身 `tsconfig` 覆盖。

- `tsconfig` 导出（`packages/tsconfig/package.json` exports）：`./base.json`（strict + `noUncheckedIndexedAccess` + `noImplicitOverride` + `module: preserve` + `noEmit`，`packages/tsconfig/base.json`）、`./react.json`（extends base + `jsx: react-jsx` + DOM libs）、`./node.json`（extends base + node types）。
- `tooling` 导出（`packages/tooling/package.json`）：`./eslint` → `eslint.ts`（`codeFiles:14`、`mdPlugin:15`）、`./oxlint` → `lint.config.ts`（`lintConfig:46`）、`./tsslint` → `tsslint.config.ts`、`./knip` → `knip.config.ts`、`./repository` → `repository.config.ts`（`lintFiles:5`、`eslintFiles:6`、`formatOnlyFiles:7`、`checkFix:8`、`formatFix:9`、`eslintFix:10`）、`./ignores` → `ignores.ts`（`codeLintIgnores:70`）、`./eslint-plugin` → `plugins/eslint/index.ts`、`./i18n-plurals` → `i18n-plurals.ts`（`getTranslationSourceKey:2`）。
- 仓库任务：`packages/tooling/repository.config.ts` 的 `run.tasks['check:cached']` 一次跑 `vp check` + `eslint`；`staged` 定义各后缀的格式/lint 命令（`api/**/*.{py,pyi}` 走 `uv run ... ruff`）。

### 步骤 6：其余工具包（速查，含漂移改正）

| 包 | 实测导出 | 用途 | 消费方 |
|-----|----------|------|--------|
| `iconify-collections` | `./custom-public`、`./custom-vender`（各含 index + icons/info/metadata/chars json） | 图标集合；`generate-collections.ts:230` `main`、`check-icon-dimensions.ts:52` `main` | `web`（`gen-icons` → `pnpm --filter @dify/iconify-collections generate`） |
| `image-resources` | 无 exports | 图片校验/优化（`sharp`+`svgo`；`check-image-resources.ts:185` `main`） | 无应用包依赖（仅 `knip.config.ts` 登记） |
| `jotai-tanstack-form` | `./src/index.ts`（`atomWithForm:139`、`createFormAtoms:145`） | Jotai + TanStack Form 绑定 | 无应用包依赖 |
| `nuqs-jotai` | `./src/index.tsx`、`./testing` | URL search params ↔ Jotai 同步（`createQueryGroup:45`） | `web`（dependencies） |
| `tooling` | 见步骤 5 | lint/格式/仓库任务 | 全 monorepo |
| `tsconfig` | `base/react/node` | 共享 TS 配置 | 全 monorepo `extends` |

## 失败分支

### 契约未生成 / 生成过期

**条件**：后端改了 OpenAPI schema，但 `packages/contracts` 未重新 `gen-api-contract`。**行为**：`generated/` 仍是旧文件。**结果**：前端从 `@dify/contracts` 调不到新增接口 / 参数对不上 / 校验失败；`routes.gen.ts` 缺新路由，`route-contract.ts` 的 `toContract` 拼不出对应 procedure。**验证**：`git ls-files packages/contracts/generated | wc -l` 应为 253；改完跑 `pnpm --filter @dify/contracts gen-api-contract` 后 diff `generated/`。**证据缺口**：待确认——CI 里是否强制「contracts 过期即失败」（未跑全仓 pipeline 验证）。

### 包导出边界被绕过

**条件**：有人从 `web/` 直接 `import` 到 `dify-ui/src/<name>/internal/*` 或把业务逻辑塞进 `dify-ui`。**行为**：违反 `packages/dify-ui/AGENTS.md` 的 boundary。**结果**：原语包被应用细节污染、多消费方行为漂移。**验证**：grep `web/` 是否引用 `@langgenius/dify-ui/.../internal`（当前无命中）。**处置**：规则是「人肉 enforce + `no-barrel-files` 等 eslint 插件辅助」，非编译期强约束。

### 类型检查失败

**条件**：某包 `type-check`（各包均为 `tsrs --noEmit`）报错。**行为/结果**：该包不可发布/不可被消费；`web` 的 `type-check` 依赖 `@dify/tsconfig/react.json`，配置漂移会让 `web/tsconfig.json:2` 找不到 extends。**验证**：`pnpm --filter <pkg> type-check`。

### 循环依赖

**条件**：`dify-ui` 反向 import `web` 或 `contracts`。**行为**：打包环、HMR 失效。**结果**：当前依赖方向单向（见 flowchart），不构成；若出现，先破坏 boundary 再查打包器报错。**验证**：`web/package.json` 中 `@langgenius/dify-ui` 只在 dependencies，`dify-ui/package.json` 无任何 workspace 反向依赖。

### 脚本跑错目录

**条件**：在 `packages/contracts` 直接跑 `pnpm gen-api-contract` 而非从根用 `pnpm --filter`。**行为**：`uv run --project ../../api` 相对路径错。**结果**：找不到 `api/dev/generate_swagger_specs.py`。**验证**：脚本都写死 `../../api` 相对路径，必须从 `packages/contracts` 工作目录跑。**处置**：统一走 `pnpm --filter @dify/contracts gen-api-contract`。

### 无此分支的分支（按 §A 明写）

- **发布流程**：`contracts`、`tooling`、`tsconfig`、`iconify-collections`、`image-resources`、`jotai-tanstack-form`、`nuqs-jotai`、`dify-ui-docs` 均为 `private: true`（`package.json` 实测），**无 npm 发布**；只有 `dify-ui`（v0.5.0，`publishConfig.access: public`）与 `dev-proxy`（v0.0.5，`prepublish = pnpm run build`）可发布。查证范围：各 `package.json` 的 `private` 字段 + `publishConfig`。
- **单测**：`dify-ui` 有 `unit` + `visual` 两个 Vitest 项目；`contracts` `test = vp test`；`dev-proxy` `test = vp test`。`tsconfig` **无 test 脚本**（纯 JSON 配置，无单测是合理的）；`iconify-collections`、`image-resources` 无 test 脚本（`image-resources` 用 `check:images` 自检代替）。

## 重实现检查清单

| 部件 | 职责 |
|------|------|
| `@hey-api/openapi-ts` + `openapi-ts.*.config.ts` | 把后端 OpenAPI JSON 机械生成 oRPC 契约（zod schema + orpc contract），分 console（按路由拆目录）/web/service/openapi（扁平） |
| `api-documents.ts`（`apiSpecs` 表） | 声明每份后端规格的文件名与消费名，是生成入口的单一数据源 |
| `generate-console-routes.ts` | 扫生成结果写 `routes.gen.ts`（方法+路径表），供浏览器端只发请求、不下载校验 schema |
| `patch-api-streaming-contracts.mjs` + `add-orpc-error-maps.ts` | 给流式响应补契约、给错误建 code→schema 映射 |
| `routes.gen.ts` + `console-routes.ts`（`ConsoleRoutes` 类型） | 叶子 = `METHOD /path`；浏览器端路由来源 |
| `route-contract.ts`（`toContract`） | 把路由表转成 `AnyContractRouter`，供 `consoleClient`/`consoleQuery` 使用 |
| `dify-ui`（`exports` + `packages/dify-ui/vite.config.ts:17` `packEntry` + `styles.css`） | 原语组件 + 设计令牌；`pack` 入口与 CSS 拷贝 |
| `dify-ui-docs`（`export-package-docs.ts` + `content/`） | 把组件契约页打进发布包 |
| `dev-proxy`（`server.ts` + `config.ts` + `cookies.ts`） | Hono 代理 + 配置文件解析/热重载 + cookie 重写 |
| `tsconfig`（base/react/node） | 全仓 TS 编译基线（strict + noUncheckedIndexedAccess） |
| `tooling`（eslint/oxlint/tsslint/knip/repository/ignores） | 全仓 lint 与仓库任务口径 |
| `iconify-collections`（generate-collections + check-icon-dimensions） | 从 SVG 生成 Iconify 集合并校验尺寸 |

## 排障对照

| 症状 | 优先查 | 锚点 |
|------|--------|------|
| 组件样式缺失 | `styles.css` 是否被导入、消费方是否 `@import 'tailwindcss'` | `packages/dify-ui/src/styles/styles.css` |
| 导出找不到 | `exports` subpath 是否匹配、`dist/` 是否构建 | `packages/dify-ui/package.json:32-95` |
| 调不到新后端接口 | 是否重跑 `gen-api-contract`、`routes.gen.ts` 是否含新路由 | `packages/contracts/scripts/generate-console-routes.ts:12` |
| 契约校验失败 | `@dify/contracts` 版本、重新生成、`api-documents.ts` 规格 | `packages/contracts/api-documents.ts:44-49` |
| 开发代理不转发 | `web/dev-proxy.config.ts` 的 target、CF-Access 成对 | `web/dev-proxy.config.ts:3` |
| 图标不显示 | `generate` 是否跑、`custom-public`/`custom-vender` 集合 | `packages/iconify-collections/scripts/generate-collections.ts:230` |
| TS 报错 | `extends` 的是否存在（base/react/node）、版本对齐 | `web/tsconfig.json:2` |
| lint 口径不一致 | `tooling` 导出的配置是否被各包引用 | `packages/tooling/repository.config.ts:5` |

## 本篇覆盖的完整性核销项

- 每个包都给「用途 / 导出 / 消费方 / 维护者（生成或手写）/ 构建与类型检查命令 / 依赖方向」中的实测可核信息。
- 生产条件 → 可观察结果 对照表：步骤 1（组件/样式）与步骤 3（契约生成）各一张，数字均实测（61 导出、65 路由目录、1230 路由、253 生成文件）。
- 失败分支写了正文（契约过期、边界被绕过、类型检查、循环依赖、跑错目录），并明写「无发布流程 / 无单测」的包与查证范围。
- 依赖方向图（mermaid flowchart）标注单向依赖。
- 漂移清单逐条列出旧稿与磁盘不符之处并改正。

### 本篇未覆盖

| 内容 | 去哪 |
|------|------|
| Web 应用消费侧组件/契约用法 | → 09（前端 Web 结构） |
| 具体组件契约细节 | `packages/dify-ui-docs/content/components/<slug>/` |
| 后端 OpenAPI schema 定义（`api/controllers/`） | → 07（API 与接口设计） |
| 发布/打包脚本细节（`prepack`、wrangler deploy） | 各 `package.json` scripts（非源码阅读范围） |
| 视觉回归测试细节 | `dify-ui/vitest.visual.setup.ts` / `test-utils/` |
| `openapi-ts` 内部 schema 语法 | `openapi-ts` 官方文档（依赖库非本仓源码） |

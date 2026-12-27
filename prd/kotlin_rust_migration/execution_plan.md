# PiggyCount 迁移至 Kotlin + Rust：执行计划

> 本文回答「迁什么、按什么顺序迁、每阶段交什么、怎么算过、风险怎么控、怎么跟踪」。
> 需求与验收依据见 [requirements.md](requirements.md)，终态架构见 [design.md](design.md)。
> 状态：**规划中（未开工）**。所有周期为规划估算，M0 结束时用实测校准并回填本表。

## 1. 总体节奏与假设

- 策略：**渐进绞杀者**（ADR-02 / ADR-06）。Rust 内核先在 Flutter 内以 FFI 落地并影子双跑 → 逐域切流 → KMP/Compose 页面替换 → Flutter 下线。
- 团队假设（**Q-07**）：4 人 —— 1 × Rust 内核、2 × KMP/Compose、1 × 平台 + 测试。
- 估算口径：单人周 = 1 人 1 周；周期为「串行口径」，M1 之后 Rust 轨与 UI 轨可并行（见 §4）；人周为总投入估算（含测试、文档、评审）。
- 关键路径：M0 → M1 → M2 → M3 → M5 → M6 → M7；M4 与 M1 之后的 Rust 轨并行，是压缩总周期的关键。
- 缓冲：每阶段另留 20% 风险缓冲（未计入下表）；M0 结束时按实测重估并回填。

| 阶段 | 主题 | 串行估算 | 人周估算 | 关键产出 |
|---|---|---|---|---|
| M0 | 立项、基线采集、契约冻结 | 2 周 | 6 | 决策回填、golden 夹具、性能/包体基线、CI 骨架 |
| M1 | Rust 内核骨架 + FFI 桥接 + 影子双跑框架 | 5 周 | 14 | `piggy-core` 骨架、UniFFI、双端交叉编译、首个只读用例影子对账 |
| M2 | 数据层与加密内核 | 7 周 | 20 | schema/迁移/仓储/E2EE/SQLCipher 在 Rust 侧等价可用 |
| M3 | 同步引擎与云后端 | 9 周 | 26 | 快照 v15 / 指纹 / diff / gzip + Supabase / WebDAV / S3 影子零差异 |
| M4 | KMP 骨架 + 设计系统 + i18n | 7 周 | 20 | 双端跑通空壳应用、token 与通用组件、4 语种资源 |
| M5 | 业务域绞杀（8 批） | 14 周 | 44 | 84 个页面逐域迁完、对应 Flutter 页面下线 |
| M6 | 平台能力与桌面小组件 | 7 周 | 20 | 小组件、通知、生物识别、媒体、分享、更新安装、AppIntents |
| M7 | Flutter 下线与收尾 | 5 周 | 14 | 运行时清零、CI/发布切换、文档与规范重写 |
| 合计 | | **约 56 周（串行）** | **约 164 人周** | 4 人并行后约 **9–11 个月** |

## 2. 迁移范围清单（全量内容）

### 2.1 代码

| 编号 | 内容 | 现状位置 | 终态归属 | 阶段 |
|---|---|---|---|---|
| S-01 | 领域模型与工具（金额、日期、币种、格式化、LRU、搜索过滤） | `lib/models/`、`lib/domain/`、`lib/utils/` | Rust `piggy-domain` / KMP | M1–M2 |
| S-02 | 数据库 schema、24 张表、58 次迁移、索引、健康检查 | `lib/data/db.dart`、`lib/data/database_health_service.dart` | Rust `piggy-db` | M2 |
| S-03 | 仓储与聚合查询（`lib/data/repositories/` 17 个文件 = 15 个仓储接口 + 基类 / 异常，另含 `local/` 16 个本地实现） | `lib/data/repositories/` | Rust `piggy-repo` / `piggy-stats` | M2–M3 |
| S-04 | 整库加密与 DB 密钥（SQLCipher、明文↔密文迁移、开关） | `lib/data/encryption/*`、`android/app/src/main/jniLibs/` | Rust `piggy-db` + 平台密钥层 | M2 |
| S-05 | E2EE（AES-256-GCM、Argon2id、密文格式、备份加密门） | `lib/data/encryption/*` | Rust `piggy-crypto` | M2 |
| S-06 | 同步编排（快照 v15、指纹、diff、local_changes、格式升级重传、启动检查、恢复守卫、指标） | `lib/cloud/` | Rust `piggy-sync` | M3 |
| S-07 | 云后端（Supabase / WebDAV / S3 / iCloud、凭据、后端身份、gzip、附件对象去重） | `packages/flutter_cloud_sync*` | Rust `piggy-cloud`；iCloud 保留 Swift（ADR-04） | M3 |
| S-08 | 导入（CSV / Excel / GBK / 账单解析器） | `lib/services/import/`、`lib/utils/xlsx_reader.dart` | Rust `piggy-io` | M3–M5 |
| S-09 | 导出（CSV / Excel / PDF 报表 / 分享海报 / ZIP 归档） | `lib/services/export/` | Rust `piggy-io`（**Q-04**） | M3–M5 |
| S-10 | AI 记账（6 种执行策略、智谱 / OpenAI、提示词、结果解析、隐私二次确认） | `packages/flutter_ai_kit*`、`lib/services/ai/`、`lib/services/billing/` | Rust `piggy-ai` + KMP | M5 |
| S-11 | 行情（东方财富、净值刷新调度、持仓指标） | `packages/flutter_market_data*`、`lib/services/investment/` | Rust `piggy-market` | M5 |
| S-12 | 农历 / 节气 / 黄历、节假日缓存与更新 | `lib/utils/lunar/`、`lib/services/calendar/` | Rust `piggy-lunar` / `piggy-repo` | M5 |
| S-13 | 汇率与利率数学 | `lib/services/currency/` | Rust `piggy-domain` | M5 |
| S-14 | 业务服务（周期账单、种子数据、分类 / 标签、备注历史、孤儿清理、账户去重） | `lib/services/data/`、`lib/services/maintenance/` | Rust + KMP 用例 | M5 |
| S-15 | 状态与 DI（`lib/providers/` 38 个 provider 文件） | `lib/providers/` | KMP `shared-state` | M4–M5 |
| S-16 | 设计系统（token、主题、通用组件、抽屉外壳、图表、日历、图标、海报） | `lib/styles/`、`lib/widgets/`（105 文件） | KMP `shared-ui` | M4–M5 |
| S-17 | 页面（84 文件 / 19 个域目录） | `lib/pages/` | KMP `shared-ui` | M5 |
| S-18 | 平台能力（9 个 MethodChannel 对应能力） | `lib/services/platform/`、`lib/services/security/`、`lib/services/system/`、`lib/utils/notification_*.dart` | KMP `shared-platform` + 原生 | M6 |
| S-19 | 桌面小组件（6 类视图 / 7 个 Android Provider / 6 个 iOS kind） | `lib/widget/`、`android/.../PiggyCount*WidgetProvider.kt`、`ios/PiggyCountWidget/` | 原生渲染 + Rust 快照契约（**Q-03**） | M6 |
| S-20 | 自动记账入口（截图监听、语音、AppIntents、快捷方式） | `lib/services/automation/`、`lib/services/platform/`、原生 `ScreenshotObserver` / `AutoBillingAppIntent` | 原生入口 + KMP 用例 | M6 |
| S-21 | 应用锁、截图保护、敏感备注掩码 | `lib/services/security/` | KMP + 原生 | M6 |
| S-22 | 日志与性能采集 | `lib/services/system/logger_service.dart`、`lib/services/platform/perf_metrics_collector.dart` | Rust `tracing` + 原生 logger | M1–M6 |
| S-23 | 更新安装（Android APK 安装链路） | `lib/services/update/` | 原生 | M6 |

### 2.2 数据与状态

| 编号 | 内容 | 处理方式 | 阶段 |
|---|---|---|---|
| D-01 | 本地库 `app_flutter/piggycount.sqlite`（24 表 / v58） | 零迁移，Rust 侧同构实现迁移链；对账验证 | M2 |
| D-02 | 附件目录 `app_flutter/attachments/`（sha256 命名） | 路径与命名不变 | M2–M3 |
| D-03 | 云端快照（v15）与四后端已有数据 | 字节级兼容，双向可读 | M3 |
| D-04 | E2EE 密文与密钥 | 格式兼容；密钥仍在 Keystore / Keychain | M2 |
| D-05 | 偏好设置（Android `flutter.*` 前缀 / iOS `NSUserDefaults`） | 一次性迁移器 + 保留一个版本 | M6 |
| D-06 | 云凭据存储（`cloud_service_store.dart` 结构） | Rust 兼容解析 | M3 |
| D-07 | App Group 共享数据（小组件位图 / 路径） | 过渡期兼容旧键，终态清理（ACC-10） | M6–M7 |
| D-08 | SQLCipher 库与字体等入库资产 | 复用现有拉取与校验脚本（`scripts/fetch_sqlcipher_android_libs.py`、`scripts/fetch_pdf_report_font.py`） | M2 / M5 |

### 2.3 测试

| 编号 | 内容 | 处理方式 | 阶段 |
|---|---|---|---|
| T-01 | 同步 / 指纹 / 快照 / diff 契约测试（`test/cloud/` 52 个测试文件，含 `sync_contract_coverage_test.dart`） | 100% 移植为 Rust 契约测试 + golden 夹具 | M3 |
| T-02 | 迁移与 schema 测试 | 移植 + 新增「迁移后表结构 / 索引集合」对账 | M2 |
| T-03 | 加密测试（含引擎不支持时的显式 skip 口径） | 移植 | M2 |
| T-04 | 仓储 / 统计 / 报表 / 预算等数据层测试 | 移植为 Rust 测试 | M2–M3 |
| T-05 | 80 个 widget 测试 + 页面测试 | 移植为 Compose UI 测试 + 截图基线 | M4–M5 |
| T-06 | 守门测试（主题圆角、字号 ratchet、对比度、抽屉外壳、平台判断纯净度、SQLCipher 打包契约） | 逐条移植为新门禁 | M4–M6 |
| T-07 | 端到端 / 真机测试（`integration_test/` 3 项、`tool/sync_e2e`、`tool/db_encryption_device_probe.dart`） | 重写为双端真机回归脚本 | M5–M7 |
| T-08 | 交叉版本同步回归（`scripts/sync_regression`） | 扩展为「Flutter 版 ↔ 新版」双向 | M3–M7 |

### 2.4 工程、发布与文档

| 编号 | 内容 | 处理方式 | 阶段 |
|---|---|---|---|
| E-01 | CI（`analyze.yml` / `release.yml` / `issue-lint.yml` / `pullfrog.yml`） | 等价改造为 Rust + KMP 门禁与发布流水线 | M1 / M7 |
| E-02 | 工具链 `scripts/`（数据注入、双库对比、性能采集、i18n、SQLCipher / 字体拉取） | 保留可用部分，迁移期扩展，终态重写 | M0–M7 |
| E-03 | flavor（dev / prod）、签名（`key.properties`、iOS 导出模板）、图标与启动页 | 保留语义，改造到 Gradle / Xcode | M7 |
| E-04 | 权限声明、receiver、App Group、URL scheme、Entitlements | 双端等价保留 | M6–M7 |
| E-05 | 依赖与许可证（`THIRD-PARTY-NOTICES.md`） | 每次依赖变更同步更新 | 全程 |
| E-06 | 文档（`AGENTS.md`、`docoments/01-17`、README / README_EN、PRIVACY、CONTRIBUTING） | 终态重写；迁移期在 `AGENTS.md` 增补双轨规则 | M0 / M7 |
| E-07 | 版本真源（现为 `pubspec.yaml#environment.flutter`） | 迁移到单一新真源，禁止多处书写 | M7 |

## 3. 阶段计划

### M0 立项、基线采集与契约冻结（2 周）

- 目标：把待决问题变成决策，把「等价」变成可度量的夹具与基线。
- 前置：无。
- 步骤：
  1. 决策回填 Q-01 ~ Q-11，写入 `design.md` §12 的 ADR 表；按 `design.md` §14 确认各选型的最晚决策时点与负责人。
  2. 采集基线：冷启动、首页首屏、列表滚动帧率、统计聚合、同步耗时（1 万 / 16384 笔）、内存峰值、APK / IPA 体积、崩溃率。归档到 `docs/evidence/m0/`。
  3. 导出 golden 夹具：用 Dart 版生成快照 v15、指纹、diff、密文、迁移结果的固定输入输出（覆盖四后端语义与边界：三态缺键、零金额、软删除、退款关联、自定义字段、持仓、储蓄目标、附件）。
  4. 采集真实形态老库（或用 `scripts/inject_*.py` 合成等价数据）：≥1 万笔交易 + 附件 + 加密快照。
  5. 冻结规则：Flutter 侧只修缺陷（ADR-06）；同步契约与 schema 变更需双轨评审。
  6. 搭建 CI 骨架：Rust（fmt / clippy / test）+ KMP（detekt / ktlint / test）+ 双端构建冒烟。
- 交付物：决策记录、基线报告、golden 夹具仓库目录、CI 骨架、迁移期 `AGENTS.md` 增补（双轨规则、门禁、提交自检）。
- 验收：Q-01 ~ Q-11 全部有结论；`design.md` §14 中 M1 / M2 / M4 的选型已有结论或明确的决策时点与负责人；基线数据可复现（脚本 + 原始输出）；golden 夹具能被 Dart 版测试复跑通过；CI 骨架在空实现上全绿。
- 回滚：无（未改动生产代码）。

### M1 Rust 内核骨架 + FFI 桥接 + 影子双跑框架（5 周）

- 目标：证明「Rust 内核能在双端跑起来，且能与 Dart 对账」。
- 前置：M0 完成。
- 步骤：
  1. 建 `core/` workspace 与 `piggy-domain` / `piggy-ffi` 骨架，定义错误枚举与 DTO 约定。
  2. UniFFI 接入：生成 Kotlin / Swift 绑定；实现 async 桥接（tokio ↔ `suspend`）。
  3. 交叉编译流水线：Android 三 ABI `.so`（复用现有 NDK 28.2.13676358）、iOS `.xcframework`；CI 产出可下载产物。
  4. Flutter 侧接入 `dart:ffi`（或 flutter_rust_bridge 评估结论写入 ADR），实现「影子双跑」工具：同一输入同时跑 Dart 与 Rust，输出差异报告。
  5. 选一个只读、低风险用例做端到端验证（建议：指纹计算或统计聚合），跑通双端真机影子对账。
  6. 日志桥接（`tracing` → 现有 logger 通道）。
- 交付物：workspace 骨架、绑定与构建脚本、影子对账工具、首个用例的差异报告（应为 0）、双端冒烟包。
- 验收：Android / iOS 真机均可加载 Rust 库并完成该用例；影子差异 = 0；构建产物在 CI 可复现；静态门禁 0 告警。
- 回滚：关闭 FFI 开关，应用行为与当前版本一致。

### M2 数据层与加密内核（7 周）

- 目标：Rust 侧拥有等价的 schema、迁移、仓储与加密能力。
- 前置：M1。
- 步骤：
  1. `piggy-db`：实现 24 张表 DDL 与 v1→v58 迁移链，严格保证 `onCreate` / `onUpgrade` 同构（v10/v11/v12 索引遗漏教训）；实现健康检查与「迁移后结构 / 索引集合」对账。
  2. SQLCipher 接入：Android 保持现有入库 `.so` 方案或改为静态链接（结论写入 ADR）；iOS 按 **Q-02** 执行。
  3. `piggy-repo` / `piggy-stats`：按域实现仓储与聚合（先交易 / 账本 / 账户 / 分类 / 标签，再预算 / 统计 / 报表 / 持仓 / 储蓄目标 / 自定义字段 / 附件 / 周期账单 / 回收站）。
  4. `piggy-crypto`：AES-256-GCM + Argon2id + 密文格式，密钥由平台安全区提供。
  5. 影子双跑：读路径全量对账（同一库、同一查询，Rust vs Drift），覆盖空库 / 老库 / 加密库 / 损坏库。
  6. 切换策略：读切流（feature flag，按域），写仍由 Dart 负责，直到 M3 完成。
- 交付物：`piggy-db` / `piggy-repo` / `piggy-stats` / `piggy-crypto`、迁移对账报告、加密往返测试（Dart↔Rust 互读）、读切流开关。
- 验收：迁移对账 0 差异（含老库升级与新装库两条路径）；读切流后全量数据层测试通过；E2EE 双向互读通过；INV-01 / INV-03 / INV-04 成立；真机探针通过。
- 回滚：关闭读切流开关，回到 Drift 读路径。

### M3 同步引擎与云后端（9 周，最高风险）

- 目标：Rust 同步引擎与四后端等价，影子零差异后切流。
- 前置：M2。
- 步骤：
  1. `piggy-sync`：快照 v15 序列化 / 反序列化（三态缺键语义）、指纹 canon、diff、local_changes、格式升级重传判定、启动检查、恢复守卫、同步指标。逐条对照 `lib/cloud/transactions_json.dart` 与 `transactions_sync_manager.dart`。
  2. 契约测试移植：把 `test/cloud/` 的同步 / 指纹 / 快照 / diff 用例 100% 迁到 Rust，使用 M0 的 golden 夹具。
  3. `piggy-cloud`：Supabase / WebDAV / S3（**Q-05**），含凭据、后端身份、gzip、附件对象上传 sha256 in-flight 去重；iCloud 保留 Swift 并通过桥接接入统一接口（ADR-04）。
  4. 影子双跑（写路径）：Rust 引擎与 Dart 引擎在同一后端上做「只算不发」对账（快照 / 指纹 / diff），再在测试后端上做真实往返。
  5. 规模回归：复用 `scripts/inject_16384_sync_test*.py` 口径跑大库同步与耗时对比。
  6. 交叉版本回归：Flutter 版 ↔ 新版双向同步（含旧格式快照一次性重传路径）。
  7. 切流：按后端灰度（WebDAV → S3 → Supabase → iCloud），保留一键回退。
- 交付物：`piggy-sync` / `piggy-cloud`、契约测试套件、影子对账报告、四后端往返报告、交叉版本回归报告、切流开关。
- 验收：契约测试 100% 移植且全绿；影子对账 0 差异（含 16384 笔规模）；四后端真实往返成功且附件哈希一致；交叉版本双向兼容；INV-02 / INV-07 成立；同步耗时 ≤ 基线。
- 回滚：关闭同步切流开关，回到 Dart 引擎（本地数据不受影响，因写路径在切流前已由双跑验证）。

### M4 KMP 骨架 + 设计系统 + i18n（7 周）

- 目标：双端跑通新壳，token 与通用组件与 Flutter 版对齐。
- 前置：M1（可与 M2 / M3 并行推进）。
- 步骤：
  1. 建 `shared/`（ffi / state / ui / platform）与 `androidApp` / `iosApp` 壳；iOS 用 `ComposeUIViewController` 承载。
  2. 设计 token 1:1 迁移（颜色 / 圆角 / 字号 / 间距 / 阴影），主题层声明组件圆角（沿用现行规则），附对比度与字号 ratchet 门禁。
  3. 通用组件：按钮行（37 高、按压缩放 95%）、表单抽屉外壳（抓取条 / 标题 / 字段区 / 底部双按钮、两路输入源下拉物理）、选择器抽屉、标题栏毛玻璃、列表与分组、图表、日历（含农历 / 节气 / 节假日副标签）、图标与 SVG、弹层与 Toast。
  4. i18n：从 arb 生成 4 语种资源（2786 key），保留 key 对齐校验。
  5. 状态骨架：ViewModel 基类、导航、错误映射、加载 / 空态 / 错误态。
  6. 视觉回归：建立 Compose 截图基线，与 Flutter 同页截图对比。
- 交付物：KMP 工程与双端壳、设计系统组件库、i18n 资源、截图基线、UI 门禁（圆角 / 字号 / 对比度 / 抽屉外壳）。
- 验收：双端可启动并展示组件走查页；截图对比差异在阈值内（阈值 M4 内确定并记录）；i18n key 集合与 arb 完全一致；静态门禁 0 告警。
- 回滚：KMP 壳为独立入口，不影响 Flutter 发布。

### M5 业务域绞杀（14 周，8 批）

- 目标：84 个页面逐域迁到 KMP，对应 Flutter 页面下线。
- 前置：M3（数据与同步就绪）、M4。
- 批次（按依赖与风险排序）：

| 批次 | 域 | 主要内容 |
|---|---|---|
| D1 | 交易主链路 | 首页、交易列表 / 编辑器、快捷记账、回收站、搜索筛选 |
| D2 | 主数据 | 账本、账户、分类、标签、自定义字段 |
| D3 | 预算与统计 | 预算、统计、报表（区间 / 环比 / 同比）、净值趋势 |
| D4 | 日历与扩展 | 日历（农历 / 节假日）、汇率、储蓄目标、周期账单 |
| D5 | 数据进出 | 导入（CSV / Excel / GBK）、导出（CSV / Excel / PDF / 海报）、附件、数据维护 |
| D6 | 云与加密 | 云同步配置与状态、备份恢复、E2EE 设置、加密迁移入口 |
| D7 | 智能能力 | AI 记账与聊天、自动记账、投资持仓与行情 |
| D8 | 设置与系统 | 设置、应用锁、语言 / 主题 / 字号、更新、关于、日志 |

- 每批统一步骤：
  1. Rust 用例与仓储补齐（若 M2 / M3 未覆盖），影子验证。
  2. KMP 页面 + ViewModel + 组件落地。
  3. 行为与视觉守门测试移植（含该域现有 widget 测试）。
  4. 双端真机回归 + 与 Flutter 版同页截图对比。
  5. feature flag 切流，Flutter 对应页面下线（保留一个版本的双入口）。
  6. 更新进度表与证据归档。
- 交付物（每批）：Rust 增量、KMP 页面、测试、回归报告、切流开关。
- 验收（每批）：该域功能对等清单 100% 通过；守门测试通过；截图差异在阈值内；切流后无回退需求；INV-05 / INV-06 成立。
- 回滚：按域关闭 feature flag，回到 Flutter 页面。

### M6 平台能力与桌面小组件（7 周）

- 目标：OS 强制能力与小组件在新架构下等价可用。
- 前置：M5 至少完成 D1 / D2 / D6（数据、同步、设置就绪）。
- 步骤：
  1. 桌面小组件（**Q-03**）：Rust 产出小组件快照契约 → Android Glance（基于现有 7 个 Provider 改造）+ iOS WidgetKit（基于现有 8 个 Swift 文件改造）；过渡期兼容旧位图数据，刷新时机与交互回调对齐现状。
  2. 通知与提醒：调度时间在 Rust 计算；Android 接收器 / WorkManager、iOS `UNUserNotificationCenter`；周期账单到期、预算超支、启动同步提示口径不变。
  3. 安全：应用锁（生物识别）、截图保护、敏感备注掩码、密钥存储。
  4. 媒体与文件：图片选择 / 压缩 / 裁剪、录音、文件选择、保存到相册、分享、打开文件。
  5. 入口：App Links（`piggycount://`）、快捷方式、AppIntents、截图监听自动记账。
  6. 更新安装：Android APK 安装链路；iOS 跳转商店。
  7. 偏好与共享存储 legacy 迁移器（D-05 / D-07）。
- 交付物：`shared-platform` 全量实现、双端原生实现、小组件、legacy 迁移器、真机回归报告。
- 验收：小组件 6 类 / 7 个 Provider / 6 个 iOS kind 全部可用且数据与 App 内一致；9 个旧 MethodChannel 能力全部有等价实现；legacy 偏好与共享数据迁移后无丢失；权限与 entitlements 正确。
- 回滚：按能力关闭开关（小组件退回旧位图路径）。

### M7 Flutter 下线与收尾（5 周）

- 目标：终态达成，ACC-01 ~ ACC-12 全部满足。
- 前置：M6。
- 步骤：
  1. 移除 Flutter 运行时、Dart 源码与依赖；清理双轨代码与 feature flag 死分支。
  2. CI / 发布切换：Gradle + Xcode + cargo 流水线；保留 tag 触发、dev / prod flavor、签名与产物；版本真源统一。
  3. 性能与包体复测，与 M0 基线对比（ACC-06 / ACC-07）。
  4. 文档重写：`AGENTS.md`（技术栈 / 架构边界 / 门禁 / 提交自检）、`docoments/`、README / README_EN、PRIVACY、THIRD-PARTY-NOTICES。
  5. 终态回归：全量测试 + 双端真机对账 + 交叉版本同步 + 老库升级零丢失。
  6. 归档迁移证据，关闭 LTS 分支维护（**Q-08**）。
- 交付物：终态仓库、发布流水线、基线对比报告、文档更新、迁移总结。
- 验收：ACC-01 ~ ACC-12 全部通过；无 Flutter 残留；发布产物可正常安装与同步。
- 回滚：保留 LTS 分支与最后一个 Flutter 发布版本作为兜底（不作为常规路径）。

## 4. 并行与依赖

```
M0 ──► M1 ──┬─► M2 ──► M3 ─────────────┐
            │                          ├──► M5（D1..D8）──► M6 ──► M7
            └─► M4（设计系统 / KMP 壳）──┘
```

- Rust 轨（M1 → M2 → M3）与 UI 轨（M4）在 M1 后并行；M5 需要 M3 的数据 / 同步与 M4 的设计系统同时就绪。
- 测试 / CI 轨贯穿全程：夹具、影子对账、门禁、证据归档。
- 平台轨（小组件、通知、媒体）可在 M4 后提前启动原型，但正式验收在 M6。

## 5. 风险登记册

| 编号 | 风险 | 概率 | 影响 | 等级 | 触发信号 | 应对 |
|---|---|---|---|---|---|---|
| R01 | 数据 / 同步不兼容：schema、迁移、快照 v15、指纹口径出现偏差，导致用户数据损坏或云端互相覆盖 | 中 | 极高 | **高** | 影子对账出现非零差异；交叉版本同步出现复活 / 误删 | 预防：契约测试 100% 移植 + golden 夹具 + 只算不发影子模式 + 按后端灰度；应急：一键回退到 Dart 引擎，冻结切流直到差异归零 |
| R02 | iOS 三栈互操作复杂（Kotlin/Native ↔ Swift ↔ Rust），CloudKit / WidgetKit / AppIntents 桥接踩坑 | 高 | 高 | **高** | 桥接层反复返工；iOS 构建不稳定 | 预防：M1 就打通 ObjC 桥与 SKIE 评估；把这些能力明确划归 Swift（ADR-04）；应急：能力降级为「先只读后交互」分步上线 |
| R03 | Compose Multiplatform 在 iOS 的成熟度与 UI 规格保真度不足（滚动 / 手势 / 文本渲染 / 无障碍 / 渐进模糊） | 中高 | 高 | **高** | 截图差异持续超阈值；抽屉物理、列表定位等交互无法对齐 | 预防：M4 先做组件走查与截图基线；差异登记表逐条评估；应急：个别页面在 iOS 侧用 SwiftUI 兜底（记入 ADR），或推迟该页迁移 |
| R04 | 桌面小组件从「Flutter 位图」改为「原生渲染 + 数据契约」，视觉与刷新行为出现落差 | 中 | 中高 | 中高 | 小组件数据与 App 内不一致；刷新时机变化；老版本 widget 数据读取失败 | 预防：先定契约与过渡兼容（读到旧位图路径显示占位并触发刷新）；应急：保留位图路径作为过渡方案直到新渲染稳定 |
| R05 | iOS 整库加密决策与打包（**Q-02**）：引入 SQLCipher 涉及密钥、迁移、CI 与包体 | 中 | 中 | 中 | 决策拖延；iOS 迁移明文→密文失败 | 预防：M0 决策；沿用 Android 已验证的迁移与探针口径；应急：保持 iOS 明文现状并登记差异 |
| R06 | 团队技能缺口（Rust + KMP + Compose + Swift 四栈）导致返工与周期膨胀 | 高 | 高 | **高** | 阶段估算持续超出；代码评审反复推翻 | 预防：M0 明确分工与培训；先做小切片验证（影子对账、组件走查）；必要时引入外部顾问；应急：缩减并行度、延长 M4 / M5 |
| R07 | 依赖替代缺口：图表、日历、列表定位、SVG、渐进模糊、PDF / Excel 等无等价物或行为差异大 | 中 | 中 | 中 | 组件走查发现无法对齐；需要自研工作量超出预期 | 预防：M4 组件走查逐项评估并登记；自研优先于引入新依赖；应急：分阶段替换（先功能等价，后视觉精修） |
| R08 | 绞杀期双轨并存：同一功能两套实现、缺陷需双修、feature flag 复杂度上升 | 高 | 中高 | **高** | 双轨缺陷积压；flag 组合爆炸；回归成本上升 | 预防：flag 只按域粒度、设置清理期限；每批下线对应 Flutter 页面；冻结 Flutter 侧新功能（ADR-06）；应急：暂停切流，集中清理双轨 |
| R09 | 测试资产重写量巨大（326 文件 / 7.1 万行，含 80 个 widget 测试） | 高 | 中 | 中高 | 移植进度落后于实现；覆盖率下降 | 预防：契约测试优先（同步 / 迁移 / 加密），UI 测试以截图基线 + 关键路径为主；允许「等价覆盖」而非逐文件照搬；应急：降低非关键路径 UI 测试密度并登记 |
| R10 | 性能与包体回归（Rust 静态库 + Compose iOS 运行时体积；冷启动与滚动） | 中 | 中 | 中 | 基线对比超阈值 | 预防：M1 起持续测量；Rust 侧避免重复依赖、控制静态库体积与符号裁剪；应急：延迟初始化、分包、针对性优化 |
| R11 | CI / 发布链路改造风险（签名、flavor、双端产物、macOS 构建时长） | 中 | 中 | 中 | 发布流水线失败或产物不可用 | 预防：M0 搭骨架、M7 前做一次完整演练；保留旧流水线直到新链路稳定 |
| R12 | legacy 状态迁移遗漏（`flutter.*` 偏好键、App Group 数据、云凭据、secure storage 键） | 中 | 中高 | 中高 | 老用户升级后设置丢失 / 小组件空白 / 需重新登录 | 预防：M6 迁移器 + 迁移前后快照对比测试；保留旧键一个版本；应急：提供「从旧版本恢复设置」入口 |
| R13 | 现有规范与守门测试失效（`AGENTS.md` 的 Flutter 专属规则、0 issue 门禁、提交自检） | 中 | 中 | 中 | 新代码无门禁约束；规范与实现脱节 | 预防：M0 增补双轨规则；每阶段同步更新门禁清单；M7 重写文档 |
| R14 | 第三方服务能力差异（Supabase 鉴权 / 实时能力、iCloud 语义）在 Rust 直连下不等价 | 中 | 中 | 中 | 登录体验或同步行为变化 | 预防：**Q-05** 决策前做能力对照；应急：个别能力回退到 KMP 侧 SDK |
| R15 | 周期膨胀与范围蔓延（需求变更、隐藏工作量） | 高 | 高 | **高** | 阶段连续超出估算；新增需求插入 | 预防：范围变更走 ADR + 更新本文；每阶段 Go/No-Go 评审；应急：砍批次顺序（先高价值域），延长总周期而非压缩验证 |
| R16 | 应用商店审核与合规（iOS 对 Compose Multiplatform / 静态库体积 / 权限用途的审查，Play 政策变化） | 中 | 中高 | 中高 | 送审被拒或要求整改 | 预防：M4 起就用 TestFlight / 内测轨送审新壳；预审权限用途与隐私标签；应急：按意见整改（权限文案、移除争议能力），必要时 iOS 页面走 SwiftUI 兜底 |
| R17 | 无障碍与本地化劣化（iOS 读屏、动态字号、四语种排版溢出） | 中 | 中 | 中 | 无障碍回归未通过；大字号破版；文案溢出 | 预防：M4 建立无障碍检查清单与含大字号截图基线；M5 每批回归；应急：登记为已知差异并限期修复 |
| R18 | 供应链与许可证风险（Rust crates / KMP 依赖的许可证、传递依赖、版本漂移或被撤回） | 中 | 中 | 中 | 许可证审计出现不兼容条款；依赖被撤回 / 弃用 | 预防：引入前审查许可证与维护度，固定版本与校验和，变更同步 `THIRD-PARTY-NOTICES.md`；应急：替换依赖或自研最小实现 |

## 6. 可跟踪机制

### 6.1 里程碑跟踪表（每阶段结束时更新）

| 阶段 | 计划起止 | 实际起止 | 负责人（角色） | 状态 | 关键交付物链接 | 遗留项 |
|---|---|---|---|---|---|---|
| M0 | TBD | | 迁移负责人 | 未开始 | | |
| M1 | TBD | | Rust + 平台 | 未开始 | | |
| M2 | TBD | | Rust | 未开始 | | |
| M3 | TBD | | Rust + 测试 | 未开始 | | |
| M4 | TBD | | KMP ×2 | 未开始 | | |
| M5 | TBD | | KMP ×2 + Rust | 未开始 | | |
| M6 | TBD | | 平台 + KMP | 未开始 | | |
| M7 | TBD | | 迁移负责人 | 未开始 | | |

### 6.2 阶段 DoD

统一引用 [requirements.md](requirements.md) §6.1；每阶段另加本文该阶段的专项验收。阶段评审逐条核对，缺一条即 No-Go。

### 6.3 指标看板（每双周更新）

| 指标 | 目标 | 当前 |
|---|---|---|
| 契约测试移植率（同步 / 迁移 / 加密） | 100% | 0 |
| 影子对账差异数（读 / 写 / 同步） | 0 | — |
| 数据层读切流覆盖率 | 按域推进 | 0 |
| 页面迁移覆盖率（84 页） | 100% | 0 |
| 已下线 Flutter 页面数 | 与迁移同步 | 0 |
| 活跃 feature flag 数 | 只减不增（M7 清零） | 0 |
| 性能基线对比（冷启动 / 首屏 / 滚动 / 同步 / 内存） | ≤ 基线 | — |
| 包体对比（APK / IPA） | ≤ 阈值 | — |
| 崩溃率 | ≤ 迁移前同期 | — |
| 构建时长（Android / iOS） | ≤ 基线 × 1.2 | — |
| 全量测试时长 | ≤ 基线 | — |
| 无障碍回归通过率 | 100% | — |
| 依赖许可证审计 | 通过 | — |
| 阻塞缺陷 / 双轨缺陷积压 | 0 阻塞 | 0 |

### 6.4 节奏与流程

- 周会：进度、阻塞、风险变化（更新 §5 状态列）。
- 双周评审：DoD 核对、指标看板、flag 清理。
- 阶段评审：Go / No-Go 决策，产出阶段报告（交付物、验收证据、遗留项、风险变化）。
- 变更流程：范围或架构变更 → 更新 ADR → 同步修改三份文档 → 评审通过后执行。
- 冻结规则：切流窗口内不合并无关改动；同步契约与 schema 变更需双轨评审。
- 灰度与回滚：每个切流点都有开关；每阶段至少一次回滚演练并记录结果。
- 证据归档：`docs/evidence/<阶段>/` 存放测试输出、对账报告、截图、性能数据，作为验收依据。

## 7. 双轨写入与切换规则

绞杀期的核心纪律：同一份数据任一时刻只有一个写入者（INV-10）。

| 数据 | 阶段 | 写入者 | 读取者 |
|---|---|---|---|
| 本地 SQLite | M2 | Drift（Dart） | 影子期 Drift + Rust 双读对账；切流后 Rust |
| 本地 SQLite | M3 起 | Rust | Rust |
| 云端快照 / 附件对象 | M3 影子期 | Dart 引擎（只算不发对账除外） | — |
| 云端快照 / 附件对象 | M3 切流后 | Rust 引擎 | — |
| App Group 小组件数据 | M6 过渡期 | Flutter 位图路径 / Rust 快照契约二选一（同一版本只启用一种） | 原生壳 |
| 偏好设置 / 云凭据 | M6 | 迁移器一次性写入 → KMP 抽象 / Rust 兼容解析 | KMP / Rust |

写入方切换流程（每次变更必须走完）：

1. 只读双跑：新实现只读不写，与旧实现对账，差异归零。
2. 停写窗口：暂停写入与同步任务，确认无在途任务。
3. 切写：打开新实现写入开关，关闭旧实现写入。
4. 回归：相关全量测试 + 真机冒烟 + 数据抽样校验。
5. 观察期：至少一个发布周期后清理旧实现代码。

feature flag 规则：只按域 / 能力粒度；每个 flag 记录「引入阶段、默认值、清理期限、负责人」；双周评审清理；M7 前全部清零（ACC-10）。

## 8. 分支、发布与灰度策略

- **分支**：`main` 为双轨主干（Flutter 与 Rust / KMP 并存）；`lts/flutter` 为最后一个 Flutter 发布分支，只接受缺陷修复（ADR-07，**Q-08**）。
- **版本号**：迁移期沿用现有语义化版本与 tag 触发发布；版本真源在 M7 前仍是 `pubspec.yaml`，M7 切换到新真源（E-07）。
- **发布节奏**：切流窗口内不发版；每个阶段至少产出一个可发布版本，且带可回滚开关。
- **灰度手段**（**Q-10**，无服务端）：本地 feature flag 默认值 + 发布渠道灰度（Android 内测轨 / 分渠道包、iOS TestFlight）；不做远程下发。
- **商店审核**：M4 起就用 TestFlight / 内测轨送审新壳，避免终态才发现审核问题（R16）。
- **老用户路径**：升级即用、无迁移动作（ACC-04）；回退时旧版本仍能读懂数据（INV-09）。

## 9. 止损与降级条款

触发条件（任一成立即启动降级评审）：

- R01 数据 / 同步不兼容出现非零差异，且 2 周内无法归零；
- R03 iOS UI 保真关键页面差异持续超阈值，且 4 周内无法收敛；
- R06 / R15 技能或周期失控，导致连续两个阶段超出估算 50% 以上；
- R16 商店审核被拒，且 2 周内无法整改通过。

决策流程：迁移负责人召集阶段评审 → 对照 `design.md` §15 选择降级动作 → 记 ADR → 同步更新三份文档 → 执行。

底线：用户数据与体验不受影响；已验证的 Rust 内核、契约测试与对账工具保留；不推倒重来。方案 A（Flutter + Rust 内核）本身是可接受的终态之一。

## 10. 阶段证据清单

| 阶段 | 必备证据（归档到 `docs/evidence/<阶段>/`） |
|---|---|
| M0 | 决策记录（Q / ADR）；基线采集脚本与原始输出；golden 夹具清单与 Dart 复跑结果；CI 骨架运行日志 |
| M1 | 双端交叉编译产物与构建日志；绑定生成产物校验；首个用例影子对账报告（差异 = 0）；真机冒烟记录 |
| M2 | 迁移对账报告（老库升级 / 新装库两条路径）；表结构与索引集合对账；加密往返（Dart ↔ Rust）测试输出；读切流前后回归报告；真机探针输出 |
| M3 | 契约测试移植清单与结果；影子对账报告（含 16384 笔规模）；四后端往返报告（附件哈希）；交叉版本同步报告；耗时对比 |
| M4 | 组件走查记录；截图基线与对比报告（含大字号 / 暗色）；i18n key 对齐校验；token 门禁（圆角 / 字号 / 对比度）结果；TestFlight / 内测送审记录 |
| M5 | 每批：功能对等清单、行为守门测试结果、截图对比、真机回归、切流与回滚演练记录、Flutter 页面下线提交 |
| M6 | 小组件双端对照截图与数据一致性校验；9 项平台能力回归记录；legacy 迁移前后快照对比；权限 / entitlements 核对 |
| M7 | ACC-01 ~ ACC-12 逐项证据；性能与包体对比；发布产物与安装验证；文档更新提交；残留清理清单 |

## 11. 附录：基线与口径

- 迁移基线数据见 [requirements.md](requirements.md) §1（2026-12-27 实测）。
- 性能 / 包体基线在 M0 采集后回填到 `docs/evidence/m0/`，并在 §6.3 看板中跟踪。
- 周期估算为规划值，M0 结束时校准；并行压缩后的总周期预期 9–11 个月（4 人团队假设）。
- 本计划不改动任何生产代码；开工前需完成 Q-01 ~ Q-11 决策。编号含义见本目录 [README.md](README.md)。

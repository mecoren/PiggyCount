# PiggyCount 迁移至 Kotlin + Rust：需求与验收标准

> 状态：**规划中（未开工）**。本文是「做什么 / 做到什么算完成」的验收依据；
> 实现方案见 [design.md](design.md)，分阶段步骤、交付物、风险与跟踪机制见 [execution_plan.md](execution_plan.md)。
>
> 已确认的口径（2026-12-27）：目标形态 = **Kotlin Multiplatform（Compose Multiplatform）共享 UI + Rust 内核，Android / iOS 多端一致**；
> 过渡策略 = **渐进绞杀者（strangler）**，不是一次性全量重写。

## 1. 背景

当前工程是纯 Flutter/Dart 应用，平台只有 Android 与 iOS：

| 维度 | 现状（迁移基线，2026-12-27 实测） |
|---|---|
| 框架 | Flutter 3.47.6 / Dart 3.13.5（`pubspec.yaml` 是版本唯一来源） |
| 业务代码 | `lib/` 467 文件 247,752 行，其中生成代码约 72,038 行（l10n 53,557 + `lib/data/db.g.dart` 18,481），**手写约 17.6 万行** |
| 自研子包 | `packages/` 10 个（云同步 ×5、AI ×3、行情 ×2），128 文件 23,793 行 |
| 测试 | `test/` 326 文件 71,003 行（其中 80 个含 widget 测试）+ `integration_test/` 3 文件 676 行 |
| 依赖 | 62 个直接依赖 / 259 个锁定包 / iOS 83 个 Pod |
| 原生代码 | Android 13 个 Kotlin 文件（7 个桌面小组件 Provider、通知接收器、截图监听、Logger）；iOS 13 个 Swift 文件（WidgetKit ×8、AppIntents、AppDelegate、Logger） |
| 数据 | Drift 24 张表、`schemaVersion = 58`（`lib/data/db.dart:917`，58 次迁移）；云快照格式 `kSnapshotFormatVersion = 15`（`lib/cloud/transactions_json.dart:69`） |
| 本地化 | 4 个 arb（zh / zh_TW / en / ko），各 2786 key，四语种 key 集合完全对齐 |
| 平台耦合 | Android 整库加密（入库的 SQLCipher，3 ABI 16.45MB）；E2EE = AES-256-GCM + Argon2id（纯 Dart）；密钥存 Keystore / Keychain；云后端 Supabase / WebDAV / S3 / iCloud(CloudKit)；桌面小组件当前由 Flutter 渲染成位图（`lib/widget/widget_manager.dart:855`）再由原生壳展示 |

## 2. 迁移动机与方案取舍

### 2.1 为什么要迁

- **双端一致性成本高**：UI 依赖 Flutter 渲染层，平台能力靠 9 个 MethodChannel 与「Flutter 渲染小组件位图」这类绕行方案，双端差异只能靠人工守门。
- **原生能力已成主体**：整库加密（SQLCipher）、桌面小组件、AppIntents、截图监听、通知、生物识别都已落到原生，Flutter 只是调用方；重计算（同步、统计、导入导出）受 Dart 运行时与 isolate 约束。
- **长期可维护性**：业务逻辑与数据层用 Rust 可获得更强的类型约束、可测试性与跨端复用；UI 与设计 token 用 KMP/Compose 只写一遍。
- **不承诺的收益**：迁移本身不带来用户可见的新功能。所有收益必须可度量（性能 / 包体 / 崩溃率 / 构建与测试时长 / 双端差异数），见 §6.2 与 `execution_plan.md` §6.3。

### 2.2 方案对比

| 方案 | 形态 | 优点 | 代价 | 结论 |
|---|---|---|---|---|
| A | 保持 Flutter，只把同步 / 加密 / 导出换成 Rust 内核（FFI） | 风险最低、周期最短、UI 完全不动 | 双端 UI 仍是 Flutter 渲染 + 平台通道；小组件位图方案保留 | 作为**降级兜底**（`execution_plan.md` §9） |
| B | Rust 内核 + KMP/Compose 共享 UI（本文目标） | 双端一套逻辑 + 一套 UI，平台能力显式化 | iOS 侧 Swift 能力仍需桥接；UI 规格保真与技能缺口是主要风险 | **目标方案** |
| C | Rust 内核 + Android Compose + iOS SwiftUI 两套 UI | 各端原生体验最好，规避 CMP 成熟度风险 | UI 与状态双写，双端一致性靠契约与测试维持，周期与维护成本最高 | 仅在 **Q-01** 否决 Compose Multiplatform 时启用 |

### 2.3 止损原则

执行中若触发 `execution_plan.md` §5 的高等级风险且在约定窗口内无法收敛，按其 §9 的降级条款退回方案 A：保住已落地的 Rust 内核与验证资产，不推倒重来。

## 3. 目标

1. **终态**：业务逻辑与数据层以 **Rust** 为唯一真源；UI 与状态管理以 **Kotlin Multiplatform + Compose Multiplatform** 为唯一真源；仅 OS 强制能力保留平台原生实现（Android Kotlin / iOS Swift）。双端行为、视觉、数据完全一致。
2. **零数据迁移**：老用户升级后本地库、云端快照、加密密文、偏好设置、附件**原样可用**，不需要任何用户侧迁移动作。
3. **可回滚**：迁移期任意阶段都能退回上一个 Flutter 发布版本，且不产生不可逆的数据写入。
4. **不冻结演进**：绞杀期间新功能在 Rust/KMP 侧落地，Flutter 侧只接受缺陷修复。

## 4. 范围

### 4.1 迁移范围内（全量）

- 业务与数据：24 张表的 schema 与 58 次迁移链、全部仓储（`lib/data/repositories/`）、统计/预算/报表聚合、周期账单、回收站、自定义字段、储蓄目标、投资持仓、附件二进制。
- 同步与加密：快照 / 指纹 / diff / gzip（`lib/cloud/`）、四类云后端、E2EE、整库加密（SQLCipher）、密钥存储。
- 功能域：记账 / 账本 / 账户 / 分类 / 标签 / 预算 / 统计 / 报表 / 日历（含农历与节假日）/ 汇率 / 导入导出（CSV / Excel / GBK / PDF 报表 / 分享海报）/ AI 记账（6 种执行策略 + 智谱 / OpenAI）/ 行情（东方财富）/ 自动记账（截图 + 语音 + AppIntents）/ 应用锁 / 更新安装 / 日志。
- 平台能力：桌面小组件（Android 7 个 Provider / iOS 6 个 kind）、通知与提醒、生物识别、权限、分享、文件选择、图片选择 / 压缩 / 裁剪、App Links、快捷方式、截图监听与防截屏、截图保护。
- 工程资产：326 个测试用例的等价移植、4 个 GitHub Actions 工作流、`scripts/` 工具链（数据注入、性能采集、双库对比、SQLCipher 库与字体拉取、i18n 校验）、`tool/` 端到端工具、文档（`AGENTS.md`、`docoments/01-17`、README、PRIVACY、THIRD-PARTY-NOTICES）。
- 发布：dev / prod 双 flavor、签名（`key.properties`、iOS `ExportOptions.plist.template`）、图标与启动页、App Group（`group.com.wait.piggycount`）、URL scheme（`piggycount://`）、权限声明。

### 4.2 明确不做（Out of scope）

- 不新增业务功能、不改产品形态、不改交互规格（除非为修缺陷）。
- 不做 web / desktop 端。
- 不引入服务端或开发者侧数据通道（隐私口径不变：无广告、无追踪、无埋点）。
- 不升级数据格式：`schemaVersion` 保持 58、快照格式保持 v15、指纹口径不变（**迁移期内**）。
- 不改变许可证与商业模式（BSL）。

## 5. 迁移期硬约束（不变量）

任何阶段违反即视为阻塞，必须回滚或修复后才能继续：

| 编号 | 不变量 | 验证方式 |
|---|---|---|
| INV-01 | 本地库 schema（24 表 / v58）与迁移链语义不变；库路径 `app_flutter/piggycount.sqlite`、附件目录 `app_flutter/attachments/` 不变 | Rust 迁移链与 Drift 迁移链在同一批夹具库上结果一致（表结构 + 行数 + 关键列抽样哈希） |
| INV-02 | 云快照 v15 的键集、指纹 canon、diff 白名单字节级兼容；本地专有列（如 `transactions.created_at`、行情缓存列）保持「不进快照 / 指纹 / local_changes」 | 契约测试移植 + 影子双跑零差异 |
| INV-03 | E2EE 密文格式与 KDF 参数兼容，跨版本互读；密钥仍由 Keystore / Keychain 托管，不落 Rust 侧明文持久化 | 旧版 Dart 加密 → 新版 Rust 解密往返；反向亦然 |
| INV-04 | 整库加密行为不回退：Android 保持 SQLCipher 落盘即密文；iOS 现状为明文库，是否引入加密由 Q-02 决策，决策前不得改变现状 | 真机探针（`tool/db_encryption_device_probe.dart` 等价物） |
| INV-05 | 4 语种 2786 key 文案不丢、不改义；新增文案仍走统一流程 | key 集合对齐校验脚本 |
| INV-06 | 用户可感知行为不变：UI 规格（主题 token、圆角、按钮尺寸、抽屉物理）、通知时机、同步语义、导出文件格式 | 视觉回归 + 行为守门测试移植 |
| INV-07 | 迁移期每个发布版本都能与上一 Flutter 版本互相同步（双向兼容） | 双端交叉版本同步回归（现有 `scripts/sync_regression` 口径） |
| INV-08 | 隐私口径不变：无埋点、无第三方追踪；第三方依赖变更需同步 `THIRD-PARTY-NOTICES.md` | 依赖清单审计 |
| INV-09 | **降级安全**：迁移期内禁止升级数据格式（`schemaVersion` 保持 58、快照保持 v15、指纹口径不变），保证退回上一 Flutter 版本仍能读懂同一份数据 | 降级演练：新版写入后用上一 Flutter 版本打开同一本地库与云快照，无报错、数据完整 |
| INV-10 | **单一写入者**：任一时刻同一份数据（本地库 / 云端对象 / App Group 共享存储）只有一个实现拥有写权限；写入方切换必须走「只读双跑对账 → 停写 → 切写 → 回归」，且切换点可回退 | 切流记录 + 回归报告；出现双写即视为阻塞 |

## 6. 验收标准

### 6.1 阶段通用 DoD（每个阶段都必须满足）

1. 阶段内所有交付物合入主干，CI 全绿。
2. 静态门禁零告警：`cargo fmt --check`、`cargo clippy -D warnings`、`detekt` / `ktlint` 0 issue（对齐现行 `flutter analyze --fatal-infos` 0 issue 门禁）。
3. 单元 / 契约 / 集成测试全绿，且**不得以「跳过」换取通过**（沿用现行「引擎不支持就明说原因」的显式 skip 口径，需登记）。
4. INV-01 ~ INV-10 全部仍然成立，并有对应证据（测试或脚本输出）。
5. 回滚方案已验证：关闭本阶段 feature flag 后，行为与上一发布版本一致。
6. 阶段报告更新到 `execution_plan.md` 的跟踪表（完成项、遗留项、风险变化）。

### 6.2 终态验收（全部满足才算迁移完成）

| 编号 | 验收项 | 量化标准 |
|---|---|---|
| ACC-01 | Flutter 运行时清零 | 仓库内无 Flutter / Dart 源码与依赖；`pubspec.yaml`、`lib/`、`packages/`（Flutter 版）下线 |
| ACC-02 | 功能对等 | 现行功能清单（含桌面小组件 6 类 / 7 个 Android Provider）双端 100% 可用，逐项回归记录 |
| ACC-03 | 契约对等 | Dart 版同步 / 指纹 / 快照 / 迁移 / 加密测试用例 100% 移植为 Rust 用例并通过；夹具一致 |
| ACC-04 | 数据零迁移 | 用真实形态的老库（≥1 万笔交易 + 附件 + 加密快照）升级，零数据丢失、零手工步骤 |
| ACC-05 | 多端一致 | 同一份业务夹具在 Android / iOS 产出相同结果（聚合、导出、同步 diff）；UI 走同一套 Compose 代码与同一套设计 token |
| ACC-06 | 性能不劣于基线 | 冷启动、首页首屏、列表滚动帧率、统计聚合、同步耗时、内存峰值均 ≤ M0 采集的 Flutter 基线（允许 ±5% 测量噪声） |
| ACC-07 | 包体与稳定性 | APK / IPA 体积增幅不超过 M0 约定阈值；崩溃率不高于迁移前同期 |
| ACC-08 | 发布链路可用 | tag 触发双端构建产物（APK / AAB / IPA）成功；dev / prod flavor、签名、App Group、URL scheme、权限、图标全部正确 |
| ACC-09 | 文档与规范更新 | `AGENTS.md`（技术栈 / 架构边界 / 门禁 / 提交自检）、`docoments/`、README、PRIVACY、THIRD-PARTY-NOTICES 与新架构一致；守门测试清单更新 |
| ACC-10 | 绞杀残留清零 | 无双轨代码、无 feature flag 死分支、无 Flutter 时代遗留的共享存储键（`flutter.*` 偏好项、widget 位图缓存）未清理 |
| ACC-11 | 无障碍与本地化不劣化 | 读屏语义标签、触控热区 ≥ 48×48、大字号不破版、四语种文案完整；对比度门禁通过 |
| ACC-12 | 合规与供应链 | 应用商店审核通过（不下发动态可执行代码）；Rust / Kotlin 依赖许可证审计通过并同步 `THIRD-PARTY-NOTICES.md` |

## 7. 待决问题（需决策后回填）

| 编号 | 问题 | 建议 | 影响 |
|---|---|---|---|
| Q-01 | iOS UI 是否接受 Compose Multiplatform（而非 iOS 保持 SwiftUI + 仅共享 Rust 内核） | 接受 CMP，但 iOS 侧保留 SwiftUI 的 WidgetKit / AppIntents / CloudKit | 决定 UI 层是「一套代码」还是「两套 UI」 |
| Q-02 | iOS 是否引入 SQLCipher 整库加密（当前仅 Android 加密） | 建议引入，一次性对齐双端；否则保持现状并在文档写明差异 | 影响数据层与打包、密钥管理 |
| Q-03 | 桌面小组件渲染方式：改为原生渲染（Android Glance + iOS SwiftUI，共享 Rust 产出的数据契约），还是保留位图渲染 | 建议原生渲染 + 共享数据契约，放弃 Flutter 位图方案 | 影响小组件工作量与视觉一致性口径 |
| Q-04 | 导出（PDF 报表 / Excel / CSV / GBK / 分享海报）放 Rust 还是平台原生 | 建议 Rust（可复用现有子集字体资产与格式口径） | 影响格式兼容与回归成本 |
| Q-05 | Supabase 接入用 Rust 直连 REST，还是 KMP 侧用官方 Kotlin SDK | 建议 Rust 直连（与 WebDAV / S3 统一在 Rust，行为可控）；若依赖 Realtime / Auth 高级能力再评估 | 影响同步实现与登录体验 |
| Q-06 | 迁移期是否暂停新功能 | 建议不暂停：新功能只在 Rust / KMP 侧落地，Flutter 侧仅修缺陷 | 影响排期与双轨维护成本 |
| Q-07 | 团队与预算 | 假设 4 人（1 Rust 内核、2 KMP/Compose、1 平台 + 测试），M0 校准 | 直接决定周期 |
| Q-08 | 绞杀期是否允许老版本继续上架 | 建议允许并行维护一个 LTS 分支，直到终态发布 | 影响回滚与用户路径 |
| Q-09 | Flutter 侧接入 Rust 的桥接方式：手写 `dart:ffi` 还是 `flutter_rust_bridge` | 建议先用 `dart:ffi` + 少量手写绑定（可控、依赖少）；绑定维护成本过高再评估 `flutter_rust_bridge` | 影响 M1 周期与后续绑定维护成本 |
| Q-10 | 无服务端条件下如何灰度 | 建议本地 feature flag + 发布渠道灰度（Android 内测轨 / 分渠道、iOS TestFlight），flag 默认值按批次调整 | 影响切流与回滚手段 |
| Q-11 | 是否接受止损降级条款（高风险在窗口内无法收敛时退回方案 A） | 建议接受，并写入执行计划 §9 | 决定最坏情况下的退出路径 |

## 8. 假设

- 迁移期内业务需求不发生结构性变化；若发生，按变更流程更新本文与 `execution_plan.md`。
- 老用户数据形态可获取（用于夹具与回归），或可用 `scripts/` 现有注入脚本合成等价数据。
- CI 具备 Android NDK、macOS（iOS 构建）与 Rust 工具链的搭建条件。
- 周期与工作量数字均为**规划估算**，在 M0 结束时用实测校准并回填。

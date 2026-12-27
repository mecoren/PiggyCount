# PiggyCount 迁移至 Kotlin + Rust：目标形态与架构规划

> 本文回答「终态长什么样、每层归谁、边界怎么切、为什么这么切」。
> 需求与验收见 [requirements.md](requirements.md)，阶段步骤与风险见 [execution_plan.md](execution_plan.md)。
> 文中标注 **Q-xx** 的为待决问题（见 requirements.md §7），标注 **ADR-xx** 的为关键决策（见本文 §12）。

## 1. 设计原则

1. **单一真源**：业务逻辑与数据只存在于 Rust；UI 与状态只存在于 Kotlin Multiplatform（KMP）；平台原生只做 OS 强制的事。任何「两边各写一遍」的逻辑都视为架构缺陷。
2. **数据不动，代码换壳**：schema v58、快照 v15、密文格式、文件路径全部保持不变，迁移对用户零动作。
3. **绞杀而非重写**：每个阶段都能独立交付、独立回滚；Rust 内核先在 Flutter 内以 FFI 形式落地并影子双跑，验证等价后再切流。
4. **契约先行**：同步 / 指纹 / 迁移 / 加密的 Dart 测试是规格，Rust 实现以「同一夹具、同一输出」为完成标准。
5. **平台差异显式登记**：不可避免的平台差异进入「差异登记表」，每条写明原因、表现、验证方式，不允许隐式分叉。

## 2. 终态架构总览

```
┌──────────────────────────────────────────────────────────────────────────┐
│                        平台壳（OS 强制能力，原生）                        │
│  Android (Kotlin)                          iOS (Swift)                  │
│  Glance 小组件 / 通知接收器 / WorkManager   WidgetKit / AppIntents        │
│  ScreenshotObserver / BiometricPrompt      CloudKit / Keychain           │
│  PhotoPicker / MediaRecorder / APK 安装    LocalAuthentication / 分享    │
└───────────────▲────────────────────────────────────────▲─────────────────┘
                │ expect/actual（Kotlin）                 │ ObjC 桥（SKIE 可选）
┌───────────────┴────────────────────────────────────────┴─────────────────┐
│                    KMP 共享层（Kotlin + Compose Multiplatform）            │
│  shared-ui      设计 token / 通用组件 / 页面 / 导航 / i18n 资源           │
│  shared-state   ViewModel（StateFlow + Coroutines）/ 用例编排              │
│  shared-platform 平台能力抽象（安全存储 / 生物识别 / 通知 / 图片 / 分享…）  │
│  shared-ffi     UniFFI 绑定封装、DTO ↔ 领域模型、错误映射                  │
└───────────────────────────────▲──────────────────────────────────────────┘
                                │ UniFFI（Kotlin / Swift 绑定，async）
┌───────────────────────────────┴──────────────────────────────────────────┐
│                          Rust 内核（piggy-core workspace）                │
│  domain / db(rusqlite + SQLCipher + 58 迁移) / repositories              │
│  sync(快照 v15 / 指纹 / diff / gzip) / crypto(AES-GCM + Argon2id)         │
│  cloud(Supabase / WebDAV / S3) / io(CSV / XLSX / GBK / PDF / ZIP)         │
│  ai(6 策略 + 智谱 / OpenAI) / market(东方财富) / lunar / stats / logging   │
└──────────────────────────────────────────────────────────────────────────┘
```

数据流：UI 事件 → ViewModel → 用例 → UniFFI → Rust 仓储 / 服务 → SQLite(SQLCipher) 或网络。
小组件与 AppIntent 不直接读库：Rust 侧把「小组件快照 JSON」写入 App Group / SharedPreferences，原生壳只读这份契约数据渲染。

## 3. Rust 内核（`piggy-core`）

### 3.1 crate 划分

| crate | 职责 | 迁移来源 |
|---|---|---|
| `piggy-domain` | 实体、值对象、金额（`rust_decimal`）、时间（`chrono` + `chrono-tz`）、错误类型 | `lib/models/`、`lib/domain/`、`lib/utils/currencies.dart` 等 |
| `piggy-db` | rusqlite + SQLCipher 连接、**58 次迁移链**、24 张表 DDL、索引、健康检查、加密迁移 | `lib/data/db.dart`、`lib/data/database_health_service.dart`、`lib/data/encryption/*`（DB 相关） |
| `piggy-repo` | 仓储实现与查询（交易 / 账户 / 分类 / 标签 / 预算 / 报表 / 持仓 / 储蓄目标 / 自定义字段 / 附件 / 周期账单 / 回收站） | `lib/data/repositories/` |
| `piggy-stats` | 统计 / 预算 / 报表聚合、净值趋势、订阅估算 | `lib/data/repositories/statistics_repository.dart`、`lib/utils/analytics_*.dart`、`lib/utils/net_worth_trend_utils.dart` |
| `piggy-sync` | 快照 v15 序列化、指纹 canon、diff、local_changes、gzip、格式升级重传判定 | `lib/cloud/`、`packages/flutter_cloud_sync/` |
| `piggy-crypto` | AES-256-GCM、Argon2id、密文格式、备份加密门 | `lib/data/encryption/aes_gcm_cipher.dart`、`argon2_key_derivation.dart`、`ciphertext_format.dart` |
| `piggy-cloud` | `CloudProvider` trait + Supabase / WebDAV / S3 实现、凭据、后端身份、附件对象上传去重 | `packages/flutter_cloud_sync*`（除 icloud） |
| `piggy-io` | CSV / XLSX / GBK 解析与导出、ZIP 归档、PDF 报表（内嵌子集字体）、分享海报数据 | `lib/services/import/`、`lib/services/export/`、`lib/utils/xlsx_reader.dart` |
| `piggy-ai` | Provider 抽象 + 6 种执行策略 + 智谱 / OpenAI 客户端 + 提示词与结果解析 | `packages/flutter_ai_kit*`、`lib/services/ai/`、`lib/services/billing/` |
| `piggy-market` | 行情源抽象 + 东方财富实现 + 净值刷新调度 | `packages/flutter_market_data*`、`lib/services/investment/` |
| `piggy-lunar` | 农历 / 节气 / 黄历 | `lib/utils/lunar/` |
| `piggy-ffi` | UniFFI 门面：DTO、async 接口、错误枚举、绑定生成配置 | 新增 |

### 3.2 关键库选型（建议）

- SQLite：`rusqlite` + `libsqlite3-sys`（`bundled` + SQLCipher 特性），**由 Rust 独占 schema 与迁移**（ADR-01）。
- 加密：`aes-gcm`、`argon2`、`sha2`、`rand`（密文格式与参数必须与 Dart 版逐字节兼容）。
- 网络：`reqwest` + `tokio`；S3 用 `aws-sdk-s3` 或 `object_store`；WebDAV 用 `reqwest` 自建或 `webdav-client`。
- 序列化：`serde` + `serde_json`（快照字段顺序与键名必须与 v15 一致，必要时手写序列化器）。
- 压缩：`flate2`（gzip 口径与现有 `gzip_cloud_storage.dart` 一致）。
- 金额：`rust_decimal`（对齐现有 `decimal` 包语义，禁止浮点）。
- 导出：`csv`、`calamine`（xlsx 读）、`zip`、`encoding_rs`（GBK）、`printpdf` 或 `genpdf`（PDF，需支持现有 NotoSansSC 子集字体资产）。
- 观测：`tracing` + 平台 logger 桥接（复用现有 `com.piggycount.logger` / `LoggerPlugin`）。

## 4. KMP 共享层

| 模块 | 内容 |
|---|---|
| `shared-ffi` | UniFFI 生成的 Kotlin 绑定 + 手写封装：DTO ↔ 领域模型、`PiggyError` → Kotlin sealed class、`suspend` 桥接 |
| `shared-state` | ViewModel（`StateFlow` + `CoroutineScope`）、用例编排、页面状态；对应现有 Riverpod provider 体系（`lib/providers/` 38 个文件） |
| `shared-ui` | 设计 token（1:1 迁移 `lib/styles/`）、通用组件（表单抽屉 / 选择器 / 按钮行 / 图表 / 日历 / 图标）、84 个页面、导航、4 语种资源 |
| `shared-platform` | `expect/actual` 平台能力：安全存储、生物识别、通知、权限、分享、文件选择、图片选择 / 压缩 / 裁剪、录音、App Links、快捷方式、更新安装、小组件桥、日志落盘、CloudKit 桥 |

### 4.1 状态管理

- 现有 Riverpod 3.4.3 的 provider / notifier 语义映射为 ViewModel + `StateFlow`；`autoDispose` 语义映射为 `viewModelScope` 取消 + 页面级作用域。
- 单向数据流：UI 只发意图，状态只从 ViewModel 流出；不在 Composable 内直接调用 Rust。
- 长任务（同步、导入导出、统计）由 Rust 线程池执行，KMP 侧只持有 `suspend` + 进度流。

### 4.2 设计系统与 i18n

- token（颜色 / 圆角 / 字号 / 间距 / 阴影）从 `lib/styles/tokens.dart`、`PiggyDimens`、`PiggyTextTokens` 1:1 迁移为 Kotlin 对象，并保留现有守门思路：对比度门禁（现 `scripts/contrast_check.py` + `test/styles/contrast_token_test.dart`）、字号 ratchet、主题组件圆角必须在主题层声明。
- 交互规格按现有守门测试移植：表单抽屉外壳（`PiggyFormSheet`：抓取条 / 标题 / 字段区 / 底部双等宽按钮，37 高、按压缩放 95%、下拉物理与两路输入源）、选择器抽屉、标题栏毛玻璃统一。
- i18n：`lib/l10n/*.arb` 保留为文案真源，用脚本生成 KMP 资源（4 语种 × 2786 key），保留「先写 zh、再补 en、key 命名规则」的流程与 key 对齐校验。

## 5. 平台壳：必须保留原生的部分

| 能力 | Android (Kotlin) | iOS (Swift) | 说明 |
|---|---|---|---|
| 桌面小组件 | Glance / Compose（现有 7 个 Provider 可作基础） | WidgetKit（现有 8 个 Swift 文件可作基础） | 数据来自 Rust 产出的快照契约（**Q-03**） |
| 快捷指令 / 自动记账入口 | AppShortcut + 截图监听（现有 `ScreenshotObserver`） | AppIntents（现有 `AppIntentsBridge` / `AutoBillingAppIntent`） | 事件回传 KMP 层统一处理 |
| iCloud 后端 | — | CloudKit | Rust 无等价物，必须 Swift（经 ObjC 桥暴露给 KMP） |
| 密钥与生物识别 | Keystore + BiometricPrompt | Keychain + LocalAuthentication | 密钥取出后经 FFI 传入 Rust，不落盘 |
| 通知与提醒 | AlarmManager / WorkManager + 现有接收器 | UNUserNotificationCenter | 触发时间计算在 Rust（时区口径统一） |
| 媒体与文件 | PhotoPicker / MediaRecorder / FileProvider / MediaStore | PhotosUI / AVAudioRecorder / DocumentPicker / 分享面板 | 图片压缩与裁剪用平台原生 |
| 安装更新 | `REQUEST_INSTALL_PACKAGES` 流程（现有 `update_installer` 通道） | App Store 跳转 | 保持现有行为 |
| 渐进模糊等视觉特例 | `RenderEffect`（API 31+，低版本降级） | `UIVisualEffectView` | 登记为平台差异 |

现有 9 个 MethodChannel（`app_intents`、`hardware_keys`、`share`、`screenshot`、`security`、`logger`、`install`、`notification_channel`、`icloud`）在终态消失：能力直接由 KMP `expect/actual` 调用原生，或由 Rust 直接实现。

## 6. 桥接设计（Rust ↔ Kotlin/Swift）

- **绑定**：UniFFI 生成 Kotlin 与 Swift 绑定；Rust 侧只暴露 `piggy-ffi` 门面，禁止把内部 crate 类型直接导出。
- **DTO 边界**：跨边界只传 DTO / 基本类型 / 字节数组；大列表分页传，避免一次性跨越边界。
- **异步**：Rust async（tokio）↔ Kotlin `suspend` / Swift `async`；重计算不占 UI 线程。
- **错误**：Rust 定义 `PiggyError` 枚举（分类对齐现有「同步异常 → 用户提示映射表」），KMP 映射为 sealed class，UI 层只处理映射后的用户可见错误。
- **生命周期**：Rust 侧句柄由 KMP 侧显式持有与释放；数据库连接单例归 Rust 管理，禁止跨边界共享裸指针。
- **影子模式**：绞杀期内同一操作可同时跑 Dart 与 Rust 实现，比对结果后再切流（见 execution_plan M2 / M3）。

## 7. 数据与同步兼容设计

| 主题 | 设计 |
|---|---|
| schema 与迁移 | Rust 独占 24 张表 DDL 与 v1→v58 迁移链；Kotlin/Swift 不直接读写 SQLite（小组件、AppIntent 走快照契约）。迁移实现逐条对照 `lib/data/db.dart` 的 `onUpgrade` 与 `onCreate`（历史教训：v10/v11/v12 索引只写进 `onUpgrade` 导致新装库缺索引，v48 才修复——Rust 侧必须 `onCreate` / `onUpgrade` 同构，并有「迁移后表结构 + 索引集合」对账测试） |
| 快照与指纹 | 快照格式 v15、键集、缺省与三态语义、指纹 canon 白名单、diff 严格比较逐条对齐；用 Dart 版导出的 golden 夹具做 Rust 侧回归 |
| 本地专有列 | `transactions.created_at`、行情缓存列等保持「不进快照 / 指纹 / local_changes」，并在 Rust 侧用类型层面隔离（不进同步 DTO） |
| 整库加密 | Android 保持 SQLCipher（现有 3 ABI 入库方案可复用为 Rust 静态链接 SQLCipher）；iOS 是否加密见 **Q-02** |
| E2EE | 密文格式、Argon2id 参数、AES-GCM nonce 口径不变；密钥由平台安全区持有，Rust 只在内存使用 |
| 偏好设置 | KMP 统一偏好抽象；提供一次性迁移器读取 Flutter 时代键（Android `SharedPreferences` 的 `flutter.*` 前缀、iOS `NSUserDefaults`），迁移后保留旧键一个版本再清理 |
| 云凭据 | 现有 `cloud_service_store.dart` 的存储结构与键保持可读，Rust 侧兼容解析 |
| 附件 | 目录结构 `app_flutter/attachments/`、按 sha256 命名与上传去重口径不变 |
| 小组件共享数据 | 现有「Flutter 渲染位图 → 原生读图」方案替换为「Rust 写快照 JSON → 原生渲染」；过渡期需兼容老版本 widget 数据（读到旧位图路径时显示占位并触发刷新） |

## 8. 多端一致性策略

1. **一致性矩阵**（终态要求）：

| 层 | 一致性口径 |
|---|---|
| 业务逻辑 / 数据 / 同步 / 加密 | 100% Rust，双端同一份代码、同一套契约测试 |
| 状态与导航 | 100% KMP |
| UI 与设计 token | 100% KMP Compose；平台差异仅限登记项 |
| 平台能力 | `expect/actual`，行为契约由共享测试定义（fake 实现跑在公共测试里） |
| 小组件 / AppIntents / CloudKit | 平台原生渲染，**数据契约共享**（Rust 产出同一份 JSON），并有跨端快照对账测试 |

2. **验证手段**：Rust 契约测试（移植 Dart 用例）+ KMP 公共测试（fake 平台层）+ 双端真机对账（复用 `scripts/compare_two_dbs.py`、`scripts/sync_regression`）+ 视觉回归（Compose 截图基线，逐页对比 Flutter 基线）。
3. **差异登记表**：每条差异记录「能力 / Android 表现 / iOS 表现 / 原因 / 验证方式 / 是否可消除」，评审时只允许新增有理由的条目。

## 9. 依赖替代映射（重点项）

| 现状（Flutter） | 终态 | 备注 |
|---|---|---|
| `flutter_riverpod` | ViewModel + `StateFlow` + Coroutines | 语义映射见 §4.1 |
| `drift` + `sqlite3` | `rusqlite` + SQLCipher（Rust） | schema 归 Rust（ADR-01） |
| `cryptography` / `crypto` | `aes-gcm` / `argon2` / `sha2` | 密文格式必须兼容 |
| `supabase_flutter` | Rust REST（**Q-05**） | 需保留登录与鉴权体验 |
| `http` / `dio` | `reqwest` | |
| `flutter_secure_storage` | Keystore / Keychain（`expect/actual`） | |
| `shared_preferences` | KMP 偏好抽象 + legacy 迁移器 | |
| `fl_chart` | Compose 图表（自研或 KoalaPlot / Vico） | 交互与配色需对齐 |
| `table_calendar` | Compose 自研日历 | 需保留农历 / 节气 / 节假日副标签与休班徽标 |
| `flutter_list_view`（`jumpToIndex`） | `LazyColumn` + 索引定位 | 首页窗口化与跳转语义需回归 |
| `reorderable_grid_view` | Compose 可拖拽网格 | |
| `progressive_background_blur` | Android `RenderEffect` / iOS `UIVisualEffectView` | 平台差异项 |
| `flutter_svg` / `jovial_svg` | Compose SVG 方案 | 资产兼容 |
| `image_picker` / `flutter_image_compress` / `image_cropper` | 平台原生 | |
| `record` | 平台原生录音 | |
| `flutter_local_notifications` + `timezone` | 平台原生通知 + Rust 时间计算 | 现有接收器可复用 |
| `home_widget` | Glance + WidgetKit + Rust 快照契约 | **Q-03** |
| `local_auth` | BiometricPrompt / LocalAuthentication | |
| `app_links` / `quick_actions` | 原生 deep link + AppShortcut / AppIntents | 现有 `piggycount://` 不变 |
| `share_plus` / `open_filex` / `file_picker` / `gal` / `url_launcher` / `package_info_plus` / `in_app_review` / `permission_handler` | 各自原生等价物（`expect/actual`） | |
| `pdf` / `excel` / `csv` / `archive` / `gbk_codec` / `yaml` | Rust（`printpdf` / `calamine` / `csv` / `zip` / `encoding_rs` / `serde_yaml`） | **Q-04**；PDF 中文字体沿用现有子集资产 |
| `decimal` / `intl` / `uuid` / `collection` | `rust_decimal` / 平台本地化格式化 / `uuid` / std | 金额与日期格式口径需回归 |
| `qr_flutter` / `country_flags` | Compose 自绘 / 资源 | |
| `visibility_detector` | Compose 布局信息 | |
| `build_runner` / `drift_dev` / `flutter_lints` / `mocktail` | UniFFI 生成 / `clippy` / `detekt` + `ktlint` / `MockK` | |

## 10. 构建、CI 与发布

- **构建**：Gradle（KMP + Android App）驱动；Rust 通过 cargo 交叉编译产出 Android `.so`（现有 NDK 28.2.13676358 可复用）与 iOS `.xcframework`；UniFFI 绑定在构建期生成，不入库。
- **门禁**（对齐现行「0 issue」文化）：
  - Rust：`cargo fmt --check`、`cargo clippy -D warnings`、`cargo test`、契约测试、迁移对账。
  - Kotlin：`detekt` / `ktlint` 0 issue、KMP 公共测试、Compose UI 测试、截图回归阈值。
  - 通用：双端一致性测试、依赖与许可证审计（`THIRD-PARTY-NOTICES.md`）、隐私口径检查（无埋点）。
- **发布**：`release.yml` 等价改造为 Gradle + Xcode + cargo 流水线，保留 tag 触发、dev / prod flavor、签名与产物（APK / AAB / IPA）；`analyze.yml` 等价改造为新门禁。
- **版本真源**：保持「单一版本源」原则（当前是 `pubspec.yaml#environment.flutter`），终态改为 `gradle.properties` / `Cargo.toml` 之一，禁止多处书写。

## 11. 目标仓库布局

```
piggycount/
├─ core/                     # Rust workspace
│  ├─ crates/{piggy-domain,piggy-db,piggy-repo,piggy-stats,piggy-sync,
│  │           piggy-crypto,piggy-cloud,piggy-io,piggy-ai,piggy-market,
│  │           piggy-lunar,piggy-ffi}
│  └─ fixtures/              # golden 夹具（由 Dart 版导出）
├─ shared/                   # KMP 模块
│  ├─ ffi/ state/ ui/ platform/
├─ androidApp/               # Android 壳（Compose 宿主、Glance、接收器）
├─ iosApp/                   # iOS 壳（SwiftUI、WidgetKit、AppIntents、CloudKit）
├─ scripts/                  # 工具链（迁移后重写：数据注入、对账、性能、字体/库拉取）
├─ docs/                     # 架构与工程文档
└─ .github/workflows/        # 新门禁与发布流水线
```

迁移期保留现有 Flutter 工程结构，新增 `core/` 与 `shared/` 并逐步接管；老结构在 M7 整体下线。

## 12. 关键决策（ADR）

| 编号 | 决策 | 理由 | 状态 |
|---|---|---|---|
| ADR-01 | SQLite schema 与迁移链由 Rust 独占，Kotlin/Swift 不直连数据库 | 避免 schema 双写与迁移链分叉；小组件 / AppIntent 走快照契约即可满足需求 | 建议采纳 |
| ADR-02 | 绞杀期 Rust 内核先以 `dart:ffi` 形式接入 Flutter，影子双跑后再切流 | 等价性验证成本最低，可随时回滚 | 建议采纳 |
| ADR-03 | 桌面小组件改为原生渲染 + 共享数据契约，放弃「Flutter 渲染位图」 | 位图方案依赖 Flutter 运行时，无法在终态保留；原生渲染可获得更好的刷新与交互 | 待 **Q-03** 确认 |
| ADR-04 | iOS 的 WidgetKit / AppIntents / CloudKit / Keychain 保留 Swift，通过 ObjC 桥接入 KMP | 这些能力无 Kotlin/Rust 等价物 | 建议采纳 |
| ADR-05 | 同步、加密、导入导出、统计全部放 Rust | 双端一致性与可测试性最好；重计算不占 UI 线程 | 建议采纳（导出见 **Q-04**） |
| ADR-06 | 迁移期不冻结新功能，但新功能只落地在 Rust / KMP 侧 | 避免双轨实现新功能 | 待 **Q-06** 确认 |
| ADR-07 | 保留一个 Flutter LTS 分支直到终态发布 | 保证回滚与老版本同步兼容 | 待 **Q-08** 确认 |

## 13. 质量门禁（终态）

- 静态：Rust `clippy -D warnings` + `fmt`；Kotlin `detekt` / `ktlint` 0 issue。
- 测试：Rust 单元 + 契约（同步 / 指纹 / 快照 / 迁移 / 加密）+ KMP 公共测试 + Compose UI 测试 + 双端真机对账 + 视觉回归。
- 数据：老库升级零丢失（≥1 万笔交易 + 附件 + 加密快照）、交叉版本同步双向兼容。
- 性能与包体：不劣于 M0 基线（ACC-06 / ACC-07）。
- 文档：`AGENTS.md` 与 `docoments/` 随架构更新，守门测试清单同步。

## 14. 选型清单与决策时点

选型不在 M0 一次定完。下表给出候选、建议与「最晚决策时点」，逾期未决即视为该阶段阻塞。

| 主题 | 候选 | 建议 | 最晚决策 |
|---|---|---|---|
| Flutter ↔ Rust 桥接 | 手写 `dart:ffi` / `flutter_rust_bridge` | 先手写 `dart:ffi`（**Q-09**） | M1 |
| KMP ↔ Rust 桥接 | UniFFI / 手写 cinterop | UniFFI（async + 错误枚举导出） | M1 |
| KMP ↔ Swift 桥接 | ObjC 桥 / SKIE | ObjC 桥为主，SKIE 视体验评估 | M1 |
| Rust 异步运行时 | tokio | tokio 多线程，UI 线程不阻塞 | M1 |
| Rust 错误模型 | thiserror / anyhow | `thiserror` → `PiggyError` 枚举经 UniFFI 导出 | M1 |
| 日志 | tracing | tracing + 平台 logger 桥接 | M1 |
| 数据库驱动 | rusqlite / sqlx | rusqlite（同步 API + 显式事务，迁移链可控） | M2 |
| SQLCipher 打包 | 静态链接 / 现有入库 `.so` | Android 沿用已验证的入库 `.so`；iOS 按 **Q-02** | M2 |
| 序列化 | serde / 手写 | serde 为主；快照 v15 键序敏感处手写 | M3 |
| PDF / Excel / CSV | Rust（printpdf / calamine / csv）/ 平台原生 | Rust（**Q-04**） | M3 |
| 状态管理 | ViewModel + StateFlow / MVI 框架 | ViewModel + StateFlow（依赖最少） | M4 |
| 依赖注入 | 手动 / Koin / KMP-DI | 手动构造 + 少量工厂（对齐现有显式装配风格） | M4 |
| 导航 | 自研薄层 / Voyager / Decompose | 自研类型安全路由 | M4 |
| i18n 资源 | CMP resources / moko-resources | 以 arb 为源脚本生成，选链路最简单者 | M4 |
| 图表 | 自研 / KoalaPlot / Vico | 先评估现成库，不满足再自研 | M4 |
| 日历 | 自研 | 自研（需农历 / 节气 / 节假日副标签与休班徽标） | M4 |
| SVG | 社区库 / 自研解析 | 视资产形态选库，缺失则自研最小子集 | M4 |
| 图片处理 | 平台原生 | 原生（选择 / 压缩 / 裁剪） | M6 |

## 15. 备选架构与降级路径

| 触发条件 | 降级动作 | 保留资产 |
|---|---|---|
| Compose Multiplatform 在 iOS 无法满足关键页面规格（R03） | 这些页面改用 SwiftUI（方案 C 局部化），仍共享 Rust 内核与数据契约 | Rust 内核、KMP 状态与通用组件 |
| 数据 / 同步等价在窗口内无法收敛（R01） | 停止切流，维持 Flutter + Dart 引擎，仅保留已验证的只读 Rust 能力 | golden 夹具、契约测试、影子对账工具 |
| 团队技能或周期失控（R06 / R15） | 退回方案 A：Flutter + Rust 内核，放弃 KMP 迁移 | Rust 内核、桥接与构建流水线 |
| 小组件原生渲染风险过高（R04） | 保留位图渲染路径（继续由 Flutter 渲染），终态再议 | 现有小组件实现与数据通路 |

降级决定走 ADR 流程并同步更新三份文档。降级不等于失败，前提是用户数据与体验不受影响。

## 16. 合规、无障碍与供应链

- **商店合规**：Rust 与 Kotlin/Native 均编译为原生代码，不下发可执行代码；不得引入运行时下载脚本或动态加载库；iOS 需控制静态库体积与符号裁剪。
- **无障碍**：Compose Multiplatform 在 iOS 的读屏支持需实测；语义标签、触控热区 ≥ 48×48、大字号不破版纳入 M4 / M5 验收（ACC-11）；沿用现有对比度门禁。
- **供应链**：Rust crates 与 KMP 依赖需做许可证审计（BSL 项目对商用条款敏感），变更同步 `THIRD-PARTY-NOTICES.md`；固定版本与校验和，避免未审计的传递依赖。
- **隐私**：Rust 内核不得新增网络出口；云后端仅限用户自备的 Supabase / WebDAV / S3 / iCloud；日志不得记录敏感备注与凭据（沿用现有掩码口径）。

// 启动时云端数据拉取检查编排器
//
// 仅适用于路径 A（S3 / WebDAV / Supabase / iCloud）。PiggyCount Cloud
// （路径 B）已随云端协同下线移除，不在本编排器范围内。
//
// 设计原则：
// - 通过 StartupSyncCheckerDeps 接口注入所有外部依赖，
//   使核心编排逻辑可在无 UI / 无网络环境下单元测试。
// - 通过 StartupSyncController 推送状态变化给 overlay widget，
//   不直接调用 showDialog，解耦 UI 渲染。
// - 错误隔离：单个账本失败不影响其他账本。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_cloud_sync/flutter_cloud_sync.dart' hide SyncStatus;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../cloud/backend_identity.dart';
import '../cloud/sync_diff_service.dart';
import '../cloud/sync_service.dart';
import '../cloud/transactions_sync_manager.dart';
import '../data/db.dart';
import '../domain/encryption/encryption_service.dart';
import '../l10n/app_localizations.dart';
import '../pages/cloud/encryption_dialogs.dart';
import '../pages/cloud/sync_preview_dialog.dart' as spd;
import '../providers/database_providers.dart';
import '../providers/encryption_providers.dart';
import '../providers/sync_providers.dart';
import '../services/billing/post_processor.dart';
import '../services/data_import_service.dart';
import '../services/system/logger_service.dart';
import '../utils/format_utils.dart';
import '../widgets/ui/dialog.dart';
import 'startup_sync_overlay.dart';
import 'sync_metrics_service.dart';

/// 汇总弹窗三选项
enum SummaryChoice {
  /// 一键应用全部账本
  applyAll,

  /// 逐个账本确认
  confirmEach,

  /// 暂不合并
  skip,
}

/// 逐账本弹窗用户选择
enum LedgerDialogChoice {
  /// 查看详情并应用（含全量替换确认流程）
  viewDetail,

  /// 暂不合并此账本
  skip,

  /// 跳过剩余所有账本
  skipRest,
}

/// 单个候选账本（有云端更新）
///
/// [diffType] US-7: 来自 [SyncStatus.diff]，用于 SummaryView 冲突高亮 + applyAll 二次确认。
/// - [SyncDiff.cloudNewer] / [SyncDiff.localNewer]：单向覆盖，无冲突
/// - [SyncDiff.different]：双向都有改动，applyAll 全选会覆盖本地独有改动 → 需二次确认
class LedgerCandidate {
  final Ledger ledger;
  final SyncStatus status;
  final SyncDiff diffType;

  const LedgerCandidate({
    required this.ledger,
    required this.status,
    required this.diffType,
  });
}

/// 云端账本元信息与本地不同的账本（用于启动检查的「不会自动合并」提示）。
///
/// 只承载**可安全只提示不动手**的三项：账本名 / 月起始日（本位币差异暂不提示，
/// 见 fetchCloudLedgerMeta 注释）。刻意不含任何交易数据 —— 这条链路绝不做自动
/// 合并，否则可能覆盖本地改动。
class MetaDiffLedger {
  final String localName;
  final String cloudName;
  final int localMonthStartDay;
  final int cloudMonthStartDay;

  const MetaDiffLedger({
    required this.localName,
    required this.cloudName,
    required this.localMonthStartDay,
    required this.cloudMonthStartDay,
  });
}

/// 判断错误文本是否为云端认证失败（WebDAV 401/403）特征。
///
/// 覆盖：异常类型名（CloudAuthException）、中文文案（认证失败）、
/// HTTP 状态码（401/403）与常见服务器英文文案。认证失败与网络故障
/// 的用户处置动作不同（改凭据 vs 重试），汇总提示需区分。
bool _isAuthErrorText(String? text) {
  if (text == null || text.isEmpty) return false;
  final lower = text.toLowerCase();
  return text.contains('CloudAuthException') ||
      text.contains('认证失败') ||
      lower.contains('401') ||
      lower.contains('403') ||
      lower.contains('unauthorized') ||
      lower.contains('forbidden');
}

/// downloadAndPreview 返回类型别名
typedef DownloadAndPreviewResult = ({
  SyncPreview? preview,
  ImportData importData,
  int version,
  String? cloudFingerprint
});

/// 启动检查编排器的外部依赖接口
///
/// 抽象出来便于单元测试用假实现注入，生产环境用 WidgetRefDeps 包装。
abstract class StartupSyncCheckerDeps {
  Future<CloudServiceConfig> getActiveConfig();

  /// syncService 是否为 TransactionsSyncManager（路径 A）
  bool get isSyncServicePathA;

  Future<List<Ledger>> getAllLedgers();

  Future<SyncStatus> getStatus(int ledgerId);

  Future<DownloadAndPreviewResult?> downloadAndPreview(int ledgerId);

  Future<SyncApplyResult> applyPreviewChanges({
    required int ledgerId,
    required List<SyncChange> selectedChanges,
    required ImportData importData,
  });

  /// P3：记录某账本「本轮未应用的云端删除」条数（0 表示已无待处理）。
  ///
  /// SYNC-05 默认不勾选 deleted，合并后本地会故意保留这些行且指纹不收敛。
  /// 实现方应把它写进**会话内**状态（供云同步页给账本打标记），
  /// 不得落 SharedPreferences —— 云配置完整性回归要求 prefs 键集合零增删。
  void recordPendingCloudDeletes(int ledgerId, int count);

  Future<({int inserted, int deletedDup})> downloadAndRestoreToCurrentLedger({
    required int ledgerId,
  });

  /// 合并后回传（merge-then-publish）：上传指定账本收敛本地/云端指纹
  ///
  /// 启动检查若只下载合并不回传，指纹永不收敛，下次启动仍会判
  /// cloudNewer 重复弹「云端有更新」，因此合并成功后必须回传该账本。
  ///
  /// [force] 透传给 uploadCurrentLedger：回传发生在用户确认合并**之后**，
  /// M7 冲突拦截若在此触发会打断收敛循环（本地刚合并完，时间戳仲裁可能
  /// 仍判 cloudNewer），实现方应传 true。
  ///
  /// P0-1 修复：本方法必然在启动检查的恢复临界区内被调用（app.dart 用
  /// SyncRestoreGuard 包住整个 runIfNeeded），而阶段 2 回传时合并事务
  /// 已提交、DB 是一致态 —— 实现方必须以 bypassRestoreGuard: true 走
  /// 「收尾回传」豁免通道，否则回传被 TSM-P8 守卫全部拒绝（死循环弹窗）。
  Future<void> uploadLedger({required int ledgerId, bool force = false});

  /// 读取云端当前指纹（审计 H6 回传前新鲜度校验用）。
  ///
  /// 优先读元数据指纹，缺失时下载内嵌指纹；实现可适度更新缓存。
  /// 失败时抛异常（调用方按「无法确认云端状态」处理）或返回 null 由
  /// 调用方自行降级 —— 实现方二选一，契约以返回 null 表示「拿不到」。
  Future<({String? fingerprint, int? count, DateTime? exportedAt})?>
      refreshCloudFingerprint(int ledgerId);

  /// v10 快照格式升级判据：云端快照仍是**旧格式**（version < 当前格式，
  /// 指纹算法口径不同）且按当前算法重算的云端内容指纹 == 本地指纹时返回
  /// true —— 此时调用方应做一次性全量重传（`uploadLedger(force: true)`）
  /// 把云端改写成当前格式，从而彻底消除「指纹口径不同 → 永久有差异」。
  ///
  /// 内容确实不同 / 云端已是新格式 / 云端不可读 → 返回 false，调用方必须
  /// 保持既有冲突与合并流程（**绝不自动覆盖**对端可能更新的数据）。
  ///
  /// 实现见 `TransactionsSyncManager.shouldRepublishSnapshotForFormatUpgrade`。
  Future<bool> shouldRepublishSnapshotForFormatUpgrade(int ledgerId);

  /// 云端账本发现：列出云端 ledger_*.json 中本机没有对应账本行的文件
  ///
  /// 设计见 /prd/remote_ledger_discovery/design.md。返回 meta 列表
  /// （名称/币种/起始日/条数），空列表表示云端无新账本。
  Future<List<RemoteLedgerMeta>> discoverRemoteLedgers();

  /// 导入一个发现的云端账本（保留远端 id 创建本地账本行 + 导入数据）
  ///
  /// 返回导入条数；null 表示远端 id 已被本地占用（竞态守卫），跳过。
  Future<int?> importRemoteLedger(RemoteLedgerMeta meta);

  /// 发现云端新账本后的确认弹窗：列出名称与条数，让用户决定是否下载
  ///
  /// 返回 true 下载全部；false 跳过（不导入，继续原启动检查流程）。
  Future<bool> showNewLedgersConfirmDialog(List<RemoteLedgerMeta> metas);

  /// 逐账本弹窗：显示该账本变更汇总，让用户选择 viewDetail / skip / skipRest
  ///
  /// 仅在 confirmEach 模式下使用，overlay 已暂时关闭。
  Future<LedgerDialogChoice> showPerLedgerDialog({
    required Ledger ledger,
    required SyncPreview preview,
  });

  /// 同步预览弹窗（showSyncPreviewDialog 的可 mock 接口）
  /// 返回用户选中的变更列表，null 表示取消
  ///
  /// 仅在 confirmEach 模式下使用，overlay 已暂时关闭。
  Future<List<SyncChange>?> showSyncPreviewDialog(SyncPreview preview);

  /// US-7: applyAll 二次确认弹窗
  ///
  /// 当候选账本中存在 [SyncDiff.different]（本地与云端都有改动）时，
  /// applyAll 全选会用云端版本覆盖本地独有改动。
  /// 此方法在执行前提示用户确认，避免静默覆盖。
  ///
  /// [ledgerNames] 冲突账本名列表（仅 different 类型），用于在文案中展示。
  /// 返回 true 表示用户确认覆盖，false 表示取消（applyAll 中止，回退到 SummaryView）。
  Future<bool> showConflictConfirmDialog(List<String> ledgerNames);

  /// 审计 S14：旧格式（v5 及以下）全量替换前的确认弹窗
  ///
  /// 全量替换 = 清空账本 + 导入 + 镜像删除，是破坏性操作；
  /// 旧实现一键应用/逐个确认路径都直接执行无任何提示。
  /// [ledgerNames] 待全量替换的账本名列表。
  /// 返回 false 时调用方跳过该账本（不替换）。
  Future<bool> showLegacyReplaceConfirmDialog(List<String> ledgerNames);

  /// SaltMismatch 恢复：弹密码对话框 + 从云端重提取 salt 激活密钥
  ///
  /// 当 getStatus 返回 'salt_mismatch_need_password' 哨兵，
  /// 或 downloadAndPreview/downloadAndRestoreToCurrentLedger 抛出
  /// SaltMismatchException 时调用。
  ///
  /// 返回 [SaltMismatchRecoveryResult.activated] 表示激活成功，调用方应重试原操作；
  /// 返回 [SaltMismatchRecoveryResult.cancelled] 表示用户主动取消，调用方应跳过当前账本；
  /// 返回 [SaltMismatchRecoveryResult.failed] 表示密码错误/激活失败，
  /// 调用方应跳过当前账本，并明确告知用户同步未恢复。
  Future<SaltMismatchRecoveryResult> handleSaltMismatch();

  /// 密钥激活失败（密码错误等）时的兜底提示。
  ///
  /// 用于启动主流程：当 [handleSaltMismatch] 返回 failed 时，
  /// 确保用户在前端直接看到明确反馈（而非只在设置页可见错误）。
  void showRecoveryFailed();

  /// 应用变更后刷新 UI providers
  void runAfterDownload();

  /// confirmEach 模式下弹出错误提示（overlay 已关闭，直接用 showDialog）
  void showLegacyError(String message);

  /// confirmEach 模式下弹出信息提示
  void showLegacyInfo(String message);

  /// 全部账本均是最新时显示的成功提示文案
  String getUpToDateMessage();

  /// 检查失败的通用标题（认证失败 / 网络故障 / 合并失败 / 顶层异常共用）。
  ///
  /// 与 [getUpToDateMessage] 同款：生产实现走 l10n，测试桩返回字面量。
  /// 具体差异（哪种失败、几个账本、异常原文）写进说明文案，不塞进标题。
  String getCheckFailedTitle();

  /// 「云端账本信息与本地不同」提示文案（标题 / 逐条明细 / 操作说明）。
  ///
  /// 与 [getUpToDateMessage] 同款：生产实现走 l10n，测试桩返回字面量。
  /// [diffs] 由调用方收集（云端元信息与本地不同的账本），本方法只负责文案。
  ({String title, List<String> lines, String action}) getMetaDiffTexts(
      List<MetaDiffLedger> diffs);

  /// 「另有 N 个账本本次不会同步」的告知文案。
  ///
  /// 与 [getMetaDiffTexts] 同款：生产实现走 l10n，测试桩返回字面量。
  ///
  /// 存在的理由：`SyncDiff.different`（源于 `direction=unknown`，即内容有差异
  /// 但无法判断谁更新）的账本会被**排除在候选之外**，不参与本次合并。这是
  /// 防误覆盖的正确取舍，但若不告知，"检测到 N 个账本有云端更新" 会被读成
  /// "其余账本已经最新、无需处理"。实测 8 账本场景里 7 个被跳过、弹窗只写
  /// "1 个账本"，用户极可能误以为全部已同步（2026-10-03 S3 + WebDAV 真机复现）。
  String getUnknownDiffHint(int count);

  /// 读云端账本元信息（名称 / 本位币 / 月起始日），只走 metadata 快路径。
  ///
  /// 实现方拿不到时返回 null（老快照 / 网关剥头 / 网络失败）—— 调用方会把它
  /// 当作「不提示」，因此**宁可返回 null，也不要猜**。
  Future<CloudLedgerMeta?> fetchCloudLedgerMeta(int ledgerId);

  /// P1-3 埋点补缺（2026-09-11）：同步成功率监控（审计 P0-1）。
  ///
  /// startupCheck 是最高频同步链路（每次冷启动必经），此前六场景中
  /// 唯一零埋点 —— 健康卡的成功率分母实际不含启动链路，与「99.9%
  /// 覆盖核心场景」的口径声明不符。返回 null 的实现（测试桩/旧装配）
  /// 全程 no-op，与 metrics 旁路设计一致。
  ///
  /// 口径：整轮记录一条 startupCheck；
  /// - success：走完主流程（含用户 skip —— 用户主动决策不算失败）；
  /// - failed：顶层异常 / failedLedgers 非空（探测失败）/ 激活后仍有
  ///   哨兵（同步未完全恢复）；
  /// - softFail：方向未知差异（unknownDiffLedgers，数据未收敛但不阻断）；
  /// - conflict：本链路无并发写语义，不产生。
  SyncMetricsService? get metrics;

  /// 日志
  void log(String message);
}

/// 启动时云端数据拉取检查编排器
///
/// 用法：
/// ```dart
/// final controller = StartupSyncController();
/// controller.attach(Overlay.of(context));
/// await StartupSyncChecker(
///   deps: WidgetRefDeps(ref, context),
///   controller: controller,
/// ).runIfNeeded();
/// controller.detach();
/// ```
class StartupSyncChecker {
  StartupSyncChecker({required this.deps, required this.controller});

  final StartupSyncCheckerDeps deps;
  final StartupSyncController controller;

  /// 启动级幂等标志：本次进程内只执行一次
  bool _done = false;

  /// P1-3 埋点补缺：本轮检查的细化结论（由 [_runInternal] 各退出路径
  /// 写入，[runIfNeeded] 的 finally 据此记录 startupCheck 指标）。
  /// null = 默认 success。递归重试（isRetry）覆盖前值，以最终轮为准。
  SyncOpOutcome? _lastRunOutcome;
  Object? _lastRunError;

  /// 执行启动检查。若已执行过则直接返回。
  ///
  /// P1-3 埋点补缺：整轮 startupCheck 计时在此包装（_runInternal 的
  /// 递归重试（密钥激活 isRetry）与全部早退路径都收敛到本层的
  /// finally 记录，单点无遗漏）。
  Future<void> runIfNeeded() async {
    if (_done) return;
    _done = true;

    final watch = Stopwatch()..start();
    _lastRunOutcome = null;
    _lastRunError = null;
    try {
      await _runInternal();
    } catch (e, st) {
      _lastRunError = e;
      _lastRunOutcome = SyncOpOutcome.failed;
      deps.log('StartupSyncChecker 顶层异常: $e\n$st');
      controller.error(
        title: deps.getCheckFailedTitle(),
        message: '启动检查失败: $e',
      );
    } finally {
      // 埋点旁路：metrics 为 null（测试桩）或落库失败均不影响主流程。
      // _lastRunOutcome 为 failed/softFail 的细分结论，覆盖 _runInternal
      // 内部已给出明确结论的退出路径；null = 主流程正常走完 = success。
      final m = deps.metrics;
      if (m != null) {
        final outcome = _lastRunOutcome ?? SyncOpOutcome.success;
        try {
          m.record(SyncOpRecord(
            backend: 'startup',
            scenario: SyncOpScenario.startupCheck,
            outcome: outcome,
            errorClass: outcome == SyncOpOutcome.failed
                ? SyncMetricsService.classifyError(_lastRunError)
                : null,
            attempts: 1,
            duration: watch.elapsed,
          ));
        } catch (_) {/* 埋点绝不阻断 */}
      }
    }
  }

  /// 单个账本 getStatus 的网络超时上限。
  ///
  /// P1-4：无超时守卫时，后端（尤其 S3/WebDAV）连接挂起会让启动检查
  /// 无限阻塞，overlay 卡死、用户无法进入 App。这里对网络调用加硬时限，
  /// 超时按"检查失败"处理（计入失败账本，绝不当成"已是最新"）。
  static const Duration _statusTimeout = Duration(seconds: 20);

  /// apply 阶段（下载快照 / 应用变更）的单次网络超时上限。
  ///
  /// 30s 对慢速 S3/WebDAV 上的大账本全量 JSON 下载不够用，超时会被
  /// 记为合并失败、下次启动继续弹「云端有更新」；apply 全程有阻塞
  /// overlay + 进度提示，放宽到 90s 不会造成无反馈的假死。
  static const Duration _applyTimeout = Duration(seconds: 90);

  /// 合并后回传（上传）的单次网络超时上限。
  ///
  /// uploadCurrentLedger 会先逐个上传附件对象再 PUT 账本 JSON，
  /// 慢速 S3 + 多附件场景 30s（旧值沿用 _applyTimeout）几乎必超时，
  /// 回传静默失败 → 云端指纹永不更新 → 每次启动都弹「云端有更新」
  /// 死循环。回传同样有阻塞 overlay，放宽到 5 分钟。
  static const Duration _publishTimeout = Duration(minutes: 5);

  /// 读云端账本元信息（名称/本位币/月起始日）：任何异常/未实现都降级为 null。
  ///
  /// 单账本失败只跳过该账本的提示，绝不影响检查主流程 —— 这条链路是「锦上添花
  /// 的提示」，不能成为启动检查的新失败点。
  Future<CloudLedgerMeta?> _fetchCloudMetaSafely(int ledgerId) async {
    try {
      return await deps.fetchCloudLedgerMeta(ledgerId);
    } catch (e) {
      deps.log('StartupSyncChecker: 读取账本 $ledgerId 云端元信息失败'
          '（忽略，不提示）: $e');
      return null;
    }
  }

  /// v10 快照格式升级兜底。返回 true 表示该账本已收敛，调用方应视同
  /// inSync（不进候选/差异列表）。
  ///
  /// 触发条件收紧为「已判定不一致」（cloudNewer / localNewer / different）：
  /// 正常 inSync 的账本零额外开销（判定方法不下载云端，见下）。判据为
  /// 「云端快照是旧格式 且 按当前算法重算的云端内容指纹 == 本地指纹」——
  /// 二者同时成立时，指纹差异纯属算法口径（v10 移除共享账本残留键改变了
  /// 指纹值），此时一次性全量重传把云端改写为当前格式即彻底收敛，用户不必
  /// 做任何二选一，也不会再看到反复的「有差异」。
  ///
  /// 内容确实不同 → 判定返回 false，保持既有冲突/合并流程，**绝不自动覆盖**
  /// 对端可能更新的数据。判定失败/上传失败同样返回 false（本地数据未变，
  /// 下次启动重试），不阻塞启动检查的其余流程。
  Future<bool> _republishIfSnapshotFormatUpgrade(
      Ledger ledger, SyncStatus status) async {
    if (status.diff != SyncDiff.cloudNewer &&
        status.diff != SyncDiff.localNewer &&
        status.diff != SyncDiff.different) {
      return false;
    }

    final bool needed;
    try {
      needed = await deps
          .shouldRepublishSnapshotForFormatUpgrade(ledger.id)
          .timeout(_statusTimeout);
    } catch (e) {
      deps.log('StartupSyncChecker: 账本 ${ledger.name} 快照格式升级判定失败'
          '（忽略，走既有流程）: $e');
      return false;
    }
    if (!needed) return false;

    deps.log('StartupSyncChecker: 账本 ${ledger.name} 云端为旧格式快照'
        '（指纹算法口径不同）且内容与本地一致 → 一次性全量重传');
    try {
      await deps
          .uploadLedger(ledgerId: ledger.id, force: true)
          .timeout(_publishTimeout);
      return true;
    } catch (e) {
      deps.log('StartupSyncChecker: 账本 ${ledger.name} 格式升级重传失败'
          '（本地数据未变，下次启动重试）: $e');
      return false;
    }
  }

  Future<void> _runInternal({bool isRetry = false}) async {
    // 1. 检查云端配置：仅路径 A（s3/webdav/supabase/icloud）+ valid 才执行
    final config = await deps.getActiveConfig();
    if (!_isPathA(config)) {
      deps.log('StartupSyncChecker: 非路径 A 配置（${config.type}），跳过');
      controller.dismiss();
      return;
    }
    if (!config.valid) {
      deps.log('StartupSyncChecker: 配置 invalid，跳过');
      controller.dismiss();
      return;
    }

    // 2. 确认 syncService 是 TransactionsSyncManager
    if (!deps.isSyncServicePathA) {
      deps.log('StartupSyncChecker: syncService 非 TransactionsSyncManager，跳过');
      controller.dismiss();
      return;
    }

    // 2.5 立即推送阻塞态：后续全程（云端账本发现/下载导入 → 逐账本
    // getStatus）都是网络取数过程，期间用户操作会与导入/检查互相踩写。
    // 放在两个本地配置守卫之后，非路径 A 用户不会看到遮罩闪现。
    // total=0 时 _CheckingView 显示不定进度条 +「请稍候...」，
    // 到第 4 步 startChecking(n) 再切换为精确进度。
    controller.startChecking(0);

    // 3. 获取所有账本
    var ledgers = await deps.getAllLedgers();

    // 3.5 云端账本发现：其他设备新建并上传的账本（ledger_N.json 中 N
    // 不在本地账本 id 集合内）本机永远看不到，这里主动发现并导入。
    // 注意：须在 ledgers.isEmpty 判断之前执行——全新设备本地零账本时
    // 恰恰最需要从云端发现。list 失败时静默降级，不阻塞原检查流程。
    ledgers = await _discoverAndImportRemoteLedgers(ledgers);

    if (ledgers.isEmpty) {
      deps.log('StartupSyncChecker: 无账本，跳过');
      controller.dismiss();
      return;
    }

    // 4. 收集候选账本（仅 cloudNewer；different 方向未知不纳入，见收集逻辑），推送进度
    controller.startChecking(ledgers.length);
    final candidates = <LedgerCandidate>[];
    // isRetry 后仍检测到哨兵的账本名（密钥激活后仍未完全恢复）
    final retrySentinelLedgers = <String>[];
    // 指纹与云端不一致但方向未知（SyncDiff.different，源于 direction=unknown）
    // 的账本名：仅记录日志，不弹"云端有更新"，差异状态由"我的"/云同步页展示
    final unknownDiffLedgers = <String>[];
    // v10 快照格式升级：云端仍是旧格式快照、且内容与本地一致 → 本轮已做
    // 一次性全量重传（改写云端为当前格式）的账本名。仅记日志；这些账本
    // 不再进入候选/差异列表（重传后已收敛）。
    final upgradedLedgers = <String>[];
    // 上述方向未知账本里，**云端账本元信息（名称/月起始日）与本地不同**的那些。
    // 这类差异交易级 diff 为空、只因账本名/月起始日进指纹而"有差异"：用户看到
    // 状态卡写着有差异、点进下载同步却一条变更都列不出来，只能自己猜。启动检查
    // 全程**不自动合并**（可能覆盖本地改动），但要明确告知差在哪、去哪处理。
    final metaDiffLedgers = <MetaDiffLedger>[];
    // P1-3：getStatus 失败（网络/超时/鉴权等）的账本名。
    // 失败账本绝不能静默计入"已是最新"——否则用户看到"已全部同步"
    // 但实际云端更新根本没拉取。
    final failedLedgers = <String>[];
    // 失败中是否含认证失败（WebDAV 401/403）：处置动作与网络故障不同
    // （改凭据 vs 重试），汇总文案需区分
    var sawAuthError = false;
    // 并行化（W1 优化）：逐账本串行 getStatus 在云端不可达时按
    // _statusTimeout × N 线性累积（6 账本 ≈ 2 分钟模态遮罩，期间 App
    // 完全不可操作）。改为全部并发 + 每账本各自超时，最坏阻塞时长
    // 收敛到单个 _statusTimeout；进度随各 future 完成实时递增。
    var completed = 0;
    final results = await Future.wait(
      ledgers.map((ledger) async {
        try {
          final status = await deps
              .getStatus(ledger.id)
              // P1-4：网络超时守卫，避免连接挂起导致启动检查无限阻塞
              .timeout(_statusTimeout);
          return (ledger: ledger, status: status, error: null);
        } catch (e) {
          // 单账本 getStatus 失败不影响其他账本，但必须记录失败账本，
          // 防止全部失败时被误报为"已是最新"（P1-3）
          return (ledger: ledger, status: null, error: e);
        } finally {
          completed++;
          controller.updateCheckingProgress(completed, ledgers.length);
        }
      }),
    );
    // 用户在检查阶段点了「取消」（overlay _CheckingView 的取消按钮）：
    // 已完成的探测作废，静默退出。可稍后在云同步页手动检查。
    if (controller.cancelRequested) {
      deps.log('StartupSyncChecker: 用户取消启动检查，静默退出');
      // 用户主动取消：同步未完成但也非系统故障，记 softFail
      //（数据未收敛，下次启动/手动检查再走）。不算 failed —— 取消是
      // 用户决策；但也不是 success —— 探测结果作废，本轮无产出。
      _lastRunOutcome = SyncOpOutcome.softFail;
      return;
    }
    for (final r in results) {
      final ledger = r.ledger;
      if (r.error != null) {
        // 单账本 getStatus 失败不影响其他账本，但必须记录失败账本，
        // 防止全部失败时被误报为"已是最新"（P1-3）
        failedLedgers.add(ledger.name);
        if (_isAuthErrorText(r.error.toString())) sawAuthError = true;
        deps.log('StartupSyncChecker: 账本 ${ledger.name}（id=${ledger.id}）'
            'getStatus 失败: ${r.error}');
      } else {
        final status = r.status!;
        // 加密哨兵是全局问题（影响所有账本），首次检测到时弹密码对话框引导用户
        // 重输密码/开启加密，激活后重新检查。isRetry 防止无限递归（用户再次输入
        // 错误密码时不再弹窗）。两类哨兵均走 handleSaltMismatch（即 promptPasswordAndActivate）：
        // - salt_mismatch_need_password：已开启加密但密钥 salt 与云端密文不匹配
        // - cloud_encrypted_locally_disabled：从未开启加密/reset 后无密钥，云端为密文（BUG-2 残留）
        if ((status.message == 'salt_mismatch_need_password' ||
                status.message == 'cloud_encrypted_locally_disabled') &&
            !isRetry) {
          deps.log('StartupSyncChecker: 账本 ${ledger.name} 加密状态异常'
              '（${status.message}），引导用户恢复密钥');
          controller.dismiss();
          await Future.delayed(Duration.zero); // 让 overlay 消失
          final result = await deps.handleSaltMismatch();
          switch (result) {
            case SaltMismatchRecoveryResult.activated:
              // 激活成功，重新挂载 overlay 并重新执行整个检查流程
              controller.reattach();
              return _runInternal(isRetry: true);
            case SaltMismatchRecoveryResult.failed:
              // 密码错误/激活失败：明确告知用户同步未恢复，
              // 避免静默退出后只能到设置页看到错误
              deps.log('StartupSyncChecker: 密钥激活失败，同步未恢复');
              _lastRunOutcome = SyncOpOutcome.failed;
              _lastRunError = 'salt_mismatch_recovery_failed';
              controller.dismiss();
              deps.showRecoveryFailed();
              return;
            case SaltMismatchRecoveryResult.cancelled:
              // 用户主动取消：不打扰，静默退出
              controller.dismiss();
              return;
          }
        } else if ((status.message == 'salt_mismatch_need_password' ||
                status.message == 'cloud_encrypted_locally_disabled') &&
            isRetry) {
          // isRetry 分支：激活成功后重试仍检测到哨兵。
          // 说明本地密钥仍与云端部分/全部密文不匹配（可能：A 设备改密时云端
          // 部分文件重加密失败形成混合 salt；或本次激活的 salt 只匹配部分账本）。
          // 不能静默跳过——用户输入密码后应有明确反馈，否则错误只在设置页可见。
          // 这里收集账本名，循环结束后统一提示（避免多账本连续弹窗）。
          deps.log('StartupSyncChecker: 账本 ${ledger.name} 密钥激活后仍'
              '加密状态异常（${status.message}），同步未完全恢复');
          retrySentinelLedgers.add(ledger.name);
        } else if (status.diff == SyncDiff.error) {
          // P1-3 补强：非哨兵 error 状态（fcs manager 内部捕获网络/认证/
          // 存储异常后返回 error 而非抛出）同样计入失败账本。旧实现静默
          // 跳过，全部失败时会被误报"已是最新"，新设备密码错误场景下
          // 用户完全得不到反馈。
          failedLedgers.add(ledger.name);
          if (_isAuthErrorText(status.message)) sawAuthError = true;
          deps.log('StartupSyncChecker: 账本 ${ledger.name}（id=${ledger.id}）'
              'getStatus 返回 error: ${status.message}');
        } else if (await _republishIfSnapshotFormatUpgrade(ledger, status)) {
          // v10 快照格式升级：云端旧格式 + 内容与本地一致 → 已一次性全量
          // 重传（云端改写为当前格式），该账本本轮已收敛，视同 inSync ——
          // 不进候选、不进差异提示，也不再反复提示"有差异"。
          upgradedLedgers.add(ledger.name);
        } else if (status.diff == SyncDiff.cloudNewer) {
          // US-7: 携带 diffType 用于 SummaryView 冲突高亮 + applyAll 二次确认
          candidates.add(LedgerCandidate(
            ledger: ledger,
            status: status,
            diffType: status.diff,
          ));
        } else if (status.diff == SyncDiff.different) {
          // different 源于 direction=unknown（指纹不同但时间戳/数量相等），
          // 无法断定云端一定更新：不纳入"云端有更新"候选，避免脏数据
          // 指纹永不收敛导致每次启动误弹下载提示；用户仍可在云同步页
          // 看到该账本的差异状态并手动选择上传/下载。
          //
          // 审计 M1 不变量：当前候选策略**永不产生** diffType == different
          // 的候选，因此 _applyAll 的 US-7「different 二次确认」扫描实际
          // 不可达 —— 该扫描保留为候选策略未来变更时的防御性安全网，
          // 语义见 _applyAll 处注释。若要让它可达，须先解决本注释所述的
          // 「unknown 指纹永不收敛 → 每次启动误弹」问题。
          unknownDiffLedgers.add(ledger.name);
          deps.log('StartupSyncChecker: 账本 ${ledger.name} 与云端指纹不一致'
              '但无法判断新旧（direction=unknown），不纳入启动下载候选');
          // 顺手比对**云端账本元信息**（一次 metadata HEAD，零下载）；
          // 拿不到（老快照/网关剥头/网络）即跳过，不猜也不提示。
          final cloudMeta = await _fetchCloudMetaSafely(ledger.id);
          if (cloudMeta != null &&
              (cloudMeta.name != ledger.name ||
                  cloudMeta.monthStartDay != ledger.monthStartDay)) {
            metaDiffLedgers.add(MetaDiffLedger(
              localName: ledger.name,
              cloudName: cloudMeta.name,
              localMonthStartDay: ledger.monthStartDay,
              cloudMonthStartDay: cloudMeta.monthStartDay,
            ));
            deps.log('StartupSyncChecker: 账本 ${ledger.name}（id=${ledger.id}）'
                '云端元信息不同：名称「${cloudMeta.name}」'
                '月起始日 ${cloudMeta.monthStartDay}');
          }
        }
      }
    }

    if (upgradedLedgers.isNotEmpty) {
      deps.log('StartupSyncChecker: ${upgradedLedgers.length} 个账本云端快照为旧格式'
          '（指纹口径不同）且内容与本地一致，已一次性全量重传为当前格式'
          '（${upgradedLedgers.join('、')}）');
    }

    if (retrySentinelLedgers.isNotEmpty) {
      // 激活后仍有账本密钥不匹配：明确告知用户，避免错误只在设置页可见。
      deps.log('StartupSyncChecker: 激活后仍有 ${retrySentinelLedgers.length} '
          '个账本密钥不匹配（${retrySentinelLedgers.join('、')}），同步未完全恢复');
      _lastRunOutcome = SyncOpOutcome.failed;
      _lastRunError = 'salt_mismatch_retry_sentinel';
      controller.dismiss();
      deps.showRecoveryFailed();
      return;
    }

    if (candidates.isEmpty) {
      // P1-3：有账本检查失败时绝不能显示"已是最新"——网络/鉴权/超时
      // 失败与"确实无更新"是两回事，必须让用户看到明确错误提示。
      if (failedLedgers.isNotEmpty) {
        deps.log('StartupSyncChecker: ${failedLedgers.length} 个账本检查失败'
            '（${failedLedgers.join('、')}），未计入候选');
        _lastRunOutcome = SyncOpOutcome.failed;
        _lastRunError = sawAuthError ? 'auth' : 'network_timeout';
        // 认证失败与网络故障分别提示：前者重试无效，需修正云存储凭据；
        // 旧实现统一报「请检查网络」会误导用户排查方向（新设备 WebDAV
        // 密码输错被当成网络问题）
        if (sawAuthError) {
          controller.error(
            title: deps.getCheckFailedTitle(),
            message: '云端认证失败（账号或密码错误），'
                '请到「我的-云同步-云服务」检查配置后重试',
          );
        } else {
          controller.error(
            title: deps.getCheckFailedTitle(),
            message: '${failedLedgers.length} 个账本同步状态检查失败'
                '（网络或超时），请检查网络后重试',
          );
        }
        return;
      }
      // 存在方向未知的差异账本：不能宣称"已是最新"，也不阻塞用户，
      // 静默关闭；差异状态在"我的"页按账本展示，由用户手动处理。
      if (unknownDiffLedgers.isNotEmpty) {
        deps.log('StartupSyncChecker: ${unknownDiffLedgers.length} 个账本与'
            '云端数据不一致但方向未知（${unknownDiffLedgers.join('、')}），'
            '不弹更新提示，请到云同步页面手动处理');
        // 数据未收敛（指纹不一致但方向不可判）→ softFail：不算失败
        //（检查链路本身工作正常），也非 success（数据未同步）—— 与
        // TSM 侧 verified=false 的口径一致，这正是 99.9% 与 99% 之间
        // 差距的可观测来源。
        _lastRunOutcome = SyncOpOutcome.softFail;
        // 差异里含「云端账本信息与本地不同」→ 明确告知差在哪、去哪处理
        //（只提示，绝不自动合并：方向未知，合并可能覆盖本地改动）
        if (metaDiffLedgers.isNotEmpty) {
          final texts = deps.getMetaDiffTexts(metaDiffLedgers);
          deps.log('StartupSyncChecker: ${metaDiffLedgers.length} 个账本的'
              '云端元信息与本地不同，提示用户到云同步页手动处理');
          controller.info(
            title: texts.title,
            lines: texts.lines,
            action: texts.action,
          );
          return;
        }
        controller.dismiss();
        return;
      }
      deps.log('StartupSyncChecker: 无候选账本，全部都是最新');
      // 全部最新：显示完成态提示，1.5s 后自动 dismiss
      controller.done(deps.getUpToDateMessage());
      return;
    }

    deps.log('StartupSyncChecker: 发现 ${candidates.length} 个候选账本');

    // 5. 弹汇总对话框，让用户选择模式
    // US-7: 使用循环支持 applyAll 取消后回退到 SummaryView 重新选择
    while (true) {
      final completer = Completer<SummaryChoice>();
      controller.showHasUpdates(
        candidates,
        completer,
        // 候选弹窗要显式说出「本次不会同步哪些账本」。这里有两类互不重叠的
        // 排除项，缺任何一类都会让 "检测到 N 个账本" 被误读成"其余无需处理"：
        //   ① metaDiffLedgers —— 云端账本元信息（名称 / 月起始日）与本地不同；
        //   ② unknownDiffLedgers —— 内容有差异但 direction=unknown，无法判断
        //      谁更新，故不纳入候选（见上方 SyncDiff.different 分支注释）。
        // 此前只报 ①，② 完全静默，是 2026-10-03 真机复现的误读来源。
        infoMessage: _buildCandidateInfoMessage(
          metaDiffTitle: metaDiffLedgers.isEmpty
              ? null
              : deps.getMetaDiffTexts(metaDiffLedgers).title,
          unknownCount: unknownDiffLedgers.length,
        ),
      );
      final choice = await completer.future;

      switch (choice) {
        case SummaryChoice.skip:
          deps.log('StartupSyncChecker: 用户选择 skip，跳过所有');
          controller.dismiss();
          return;
        case SummaryChoice.applyAll:
          // US-7: _applyAll 返回 false 表示用户取消二次确认，循环回退到 SummaryView
          final completed = await _applyAll(candidates);
          if (completed) return;
          break;
        case SummaryChoice.confirmEach:
          // confirmEach 模式：先关闭 overlay，让 showDialog 接管
          controller.dismiss();
          // 等一帧让 overlay 消失，避免 dialog 被遮罩阻挡
          await Future.delayed(Duration.zero);
          await _confirmEach(candidates);
          return;
      }
    }
  }

  /// 拼候选弹窗的附加告知（`infoMessage`），两类排除项各占一行。
  ///
  /// 返回 null 表示**没有任何需要额外告知的排除项** —— 此时弹窗只显示
  /// "检测到 N 个账本有云端更新"，语义即"其余账本都是最新的"，无歧义。
  String? _buildCandidateInfoMessage({
    String? metaDiffTitle,
    required int unknownCount,
  }) {
    final lines = <String>[
      if (metaDiffTitle != null) metaDiffTitle,
      if (unknownCount > 0) deps.getUnknownDiffHint(unknownCount),
    ];
    return lines.isEmpty ? null : lines.join('\n');
  }

  /// 云端账本发现环节：list 云端 → 找本机没有的账本 → 确认弹窗 → 导入
  ///
  /// 返回导入后重新拉取的本地账本列表（未发现/跳过/失败时原样返回），
  /// 供后续逐账本检查使用（新导入的账本与云端指纹一致，应为 inSync）。
  ///
  /// 降级语义（requirements.md US-3）：list 失败（网络/权限/后端不支持）
  /// 只记日志并跳过发现，绝不阻塞原启动检查流程。
  Future<List<Ledger>> _discoverAndImportRemoteLedgers(
    List<Ledger> ledgers,
  ) async {
    // 发现阶段只做 list + 逐文件下载提取元信息，复用状态检查的网络时限
    final List<RemoteLedgerMeta> metas;
    try {
      metas = await deps.discoverRemoteLedgers().timeout(_statusTimeout);
    } catch (e) {
      deps.log('StartupSyncChecker: 云端账本发现失败（降级跳过）: $e');
      return ledgers;
    }
    if (metas.isEmpty) return ledgers;

    deps.log('StartupSyncChecker: 云端发现 ${metas.length} 个新账本'
        '（${metas.map((m) => m.name).join('、')}）');

    // 弹确认窗前先关 overlay，避免遮罩挡住 dialog（沿用 confirmEach 做法）
    controller.dismiss();
    await Future.delayed(Duration.zero);
    final confirmed = await deps.showNewLedgersConfirmDialog(metas);
    controller.reattach();

    if (!confirmed) {
      deps.log('StartupSyncChecker: 用户跳过 ${metas.length} 个云端新账本');
      return ledgers;
    }

    // 导入进度复用 ApplyingState；不进 DoneState——1.5s 自动 dismiss 与
    // 后续 startChecking 的时序竞争会误关 overlay，检查流程收尾统一提示
    controller.startApplying(metas.length);
    var applied = 0;
    var imported = 0;
    for (final meta in metas) {
      try {
        final count =
            await deps.importRemoteLedger(meta).timeout(_applyTimeout);
        if (count != null) {
          imported++;
        } else {
          deps.log('StartupSyncChecker: 云端账本 ${meta.name} id 已被占用，跳过');
        }
      } catch (e) {
        deps.log('StartupSyncChecker: 导入云端账本 ${meta.name} 失败: $e');
      }
      applied++;
      controller.updateApplyingProgress(applied, metas.length, meta.name, 0);
    }
    deps.runAfterDownload();
    deps.log('StartupSyncChecker: 云端新账本导入完成 '
        '$imported/${metas.length} 个');

    // 重新拉取：新导入的账本要参与后续逐账本检查
    return await deps.getAllLedgers();
  }

  /// 阶段 2 回传守卫：预览存在「用户未勾选的云端删除」时，
  /// 本地仍保留这些已删实体；照常 merge-then-publish 会把它们随快照推回
  /// 云端并传播到所有设备。代价必须是「本轮指纹不收敛」，而非复活数据。
  ///
  /// 「删除」含交易行与实体（账户/分类/标签/预算/周期规则/汇率覆盖）两
  /// 类 —— 二者都可能被用户拒绝勾选，复活后果一样。
  ///
  /// 同类风险还有「用户未勾选的云端新增」：added 是云端独有、本地没有的
  /// 行；不勾选表示本轮不导入，但照常回传会让本地快照里缺这一行，force
  /// 上传后云端把它删掉。两者都属于「用户的勾选决定被回传静默反转」，
  /// 因此共用本守卫。未勾选的 modified 不拦：那是用户选择保留本地值，
  /// 回传本地正是该选择的落地。
  ///
  /// 还有「勾选了实体删除、但 apply 阶段没删掉」（合并后仍被本地引用 /
  /// 汇率业务键非法 / 仓储删除失败）：实体仍在本地，照常回传同样会把对端
  /// 已删的实体重新推回云端。这类未应用条数由 [SyncApplyResult] 的
  /// `unappliedEntityDeleteCount` 带回，一并计入本守卫。
  ///
  /// **三个调用方必须共用这一个判据**：启动检查的「一键应用」/「逐个确认」，
  /// 以及两个手动合并入口（云同步页「下载同步」、账本页对比合并）。手动入口
  /// 此前直接 `uploadCurrentLedger(force: true)`、绕过了本守卫，等于给了
  /// 用户一条"在启动检查拒绝删除、在手动入口把删除复活回去"的路径。
  static bool shouldSkipMergePublish({
    required bool previewExists,
    required int unselectedDeletedCount,
    int unselectedAddedCount = 0,
    int unappliedEntityDeleteCount = 0,
  }) =>
      previewExists &&
      (unselectedDeletedCount +
              unselectedAddedCount +
              unappliedEntityDeleteCount) >
          0;

  /// 预览里「用户未勾选的云端删除」条数（SYNC-05：deleted 默认不勾选）。
  ///
  /// 与 [shouldSkipMergePublish] 成对提供给手动合并入口：那里拿到的是
  /// `SyncPreview` 实例而不是启动检查内部的中间值。
  static int unselectedDeletedCount(SyncPreview preview) => preview.changes
      .where((ch) => ch.type == SyncChangeType.deleted && !ch.selected)
      .length;

  /// 预览里「用户未勾选的云端新增」条数。
  ///
  /// added = 云端独有、本地没有。不勾选表示本轮不导入，本地仍缺这一行；
  /// 若照常 force 回传，云端这一行会被本地快照"覆盖没了"——用户只是没
  /// 导入，并不是要删除云端数据。
  static int unselectedAddedCount(SyncPreview preview) => preview.changes
      .where((ch) => ch.type == SyncChangeType.added && !ch.selected)
      .length;

  /// 云端发现同名多槽位甄别（两次实测报告 §4.2 共同提出的改进点）。
  ///
  /// 云端可同时存在多个**同名**账本槽位（上次测试遗留、或不同设备用
  /// 相同名字各建了账本——真实场景：换机后旧槽位未删）。一键「下载」
  /// 会把它们全部引入，本地出现重复账本且陈旧副本与最新副本难分。
  ///
  /// 返回按名称分组的同名槽位列表（仅含 ≥2 个槽位的名称，按发现顺序）；
  /// 组内按 [RemoteLedgerMeta.uploadedAt] 新者在前。弹窗据此外追加警示
  /// 文案；用户如需甄别可到账本管理页「远程账本」卡片按同一 slotKey
  /// 短 ID 逐个下载。
  @visibleForTesting
  static Map<String, List<RemoteLedgerMeta>> duplicateNameGroups(
      List<RemoteLedgerMeta> metas) {
    final byName = <String, List<RemoteLedgerMeta>>{};
    for (final m in metas) {
      byName.putIfAbsent(m.name, () => []).add(m);
    }
    final dup = <String, List<RemoteLedgerMeta>>{};
    for (final m in metas) {
      final group = byName[m.name];
      if (group == null || group.length < 2) continue;
      dup.putIfAbsent(m.name, () {
        return [...group]..sort((a, b) => (b.uploadedAt ?? DateTime(0))
            .compareTo(a.uploadedAt ?? DateTime(0)));
      });
    }
    return dup;
  }

  /// 云端发现新账本弹窗的完整文案拼装（消息体，不含标题/按钮）。
  ///
  /// 启动检查弹窗与云同步页「同步云端」的发现弹窗共用：同一批 metas、
  /// 同一份「同名多槽位」警示行，避免两个入口行为漂移（一个警示另一个
  /// 静默放行）。槽位信息片格式 = `短ID·上传时间(条数)`，新者在前。
  ///
  /// [backend] 为当前激活后端的身份摘要（见 backendIdentitySummary）。
  /// 非空时前置一行「当前后端：…」——多后端轮换（S3 ↔ WebDAV）时用户
  /// 据此判断这次发现的是哪个后端的数据，避免误连旧后端下载串台
  /// （2026-09-15 实测两次踩坑）；取不到激活配置时传 null，文案退回原样。
  static String newLedgersDialogMessage(
      AppLocalizations l10n, List<RemoteLedgerMeta> metas,
      {String? backend}) {
    final displayNames = metas.map((m) => '${m.name}(${m.txCount})').join('、');
    var message = l10n.startupSyncNewLedgersMessage(metas.length, displayNames);
    final backendLabel = backend?.trim();
    if (backendLabel != null && backendLabel.isNotEmpty) {
      message = '${l10n.startupSyncNewLedgersBackend(backendLabel)}\n$message';
    }
    final dupGroups = duplicateNameGroups(metas);
    if (dupGroups.isNotEmpty) {
      message = '$message\n${l10n.startupSyncDuplicateSlots(
          _duplicateSlotsDetail(dupGroups))}';
    }
    return message;
  }

  /// 同名多槽位警示的明细串：`名称: 短ID·时间(条数)、…；名称: …`。
  /// 短 ID 与账本管理页「云端账本」卡片同口径（formatSlotShortId）。
  static String _duplicateSlotsDetail(
      Map<String, List<RemoteLedgerMeta>> dupGroups) {
    return dupGroups.entries
        .map((e) {
          final slots = e.value
              .map((m) =>
                  '${formatSlotShortId(m.slotKey)}'
                  '·${formatCloudUploadDate(m.uploadedAt)}(${m.txCount})')
              .join('、');
          return '${e.key}: $slots';
        })
        .join('；');
  }

  /// 合并后回传（merge-then-publish）：上传合并结果收敛本地/云端指纹。
  ///
  /// 只下载合并不回传时，指纹永不收敛，下次启动仍判 cloudNewer
  /// 重复弹「云端有更新」。回传失败不回滚合并、不中断剩余账本，
  /// 仅返回 false 由调用方计入汇总提示（下次启动会再次提醒，可重试）。
  ///
  /// 审计 H6（回传前新鲜度校验）：[expectedCloudFp] 是阶段 1 下载时的
  /// 云端内嵌指纹 —— 合并决策的基线。回传前重读当前云端指纹，若已变化
  /// 说明其他设备在「下载 → 回传」窗口推了新数据，此时 force 覆盖会把
  /// 它们静默盖掉；改为**跳过本轮回传**（返回 false），合并成果保留在
  /// 本地、下次启动重新检查收敛。基线不可得（旧快照无内嵌指纹/读取
  /// 失败）时保持原行为放行，可用性优先。
  Future<bool> _publishAfterMerge(int ledgerId, String ledgerName,
      {String? expectedCloudFp}) async {
    try {
      if (expectedCloudFp != null) {
        final current = await deps
            .refreshCloudFingerprint(ledgerId)
            .timeout(_publishTimeout);
        final currentFp = current?.fingerprint;
        if (currentFp != null && currentFp != expectedCloudFp) {
          deps.log('StartupSyncChecker: 账本 $ledgerName 云端在合并期间已被'
              '其他设备更新，跳过本轮回传以防覆盖（本地已保留合并结果，'
              '下次启动将重新检查）');
          return false;
        }
      }
      await deps
          .uploadLedger(ledgerId: ledgerId, force: true)
          .timeout(_publishTimeout);
      deps.log('StartupSyncChecker: 账本 $ledgerName 合并后回传完成');
      return true;
    } catch (e) {
      deps.log('StartupSyncChecker: 账本 $ledgerName 合并后回传失败: $e');
      return false;
    }
  }

  /// 一键应用全部：跳过逐账本预览，串行 apply 所有候选账本
  ///
  /// US-7: 执行前扫描候选列表，若存在 [SyncDiff.different] 的账本，
  /// 弹出二次确认对话框提示"将用云端覆盖本地独有改动"。
  ///
  /// 审计 M1 不变量：候选收集（见状态检查循环的 different 分支注释）
  /// **永不产生** different 候选 —— 本扫描当前不可达，作为防御性安全网
  /// 保留：一旦未来候选策略放开 different（须先解决 unknown 指纹不收敛
  /// 的误弹问题），本闸门自动生效，无需重新补建。
  ///
  /// 返回值：
  /// - true：applyAll 已执行（无论成功/部分失败）
  /// - false：用户取消二次确认，调用方应回退到 SummaryView 让用户重新选择
  Future<bool> _applyAll(List<LedgerCandidate> candidates) async {
    // US-7: 扫描冲突账本（diffType == different）
    // cloudNewer / localNewer 为单向覆盖语义，无冲突，不触发确认
    final conflictLedgers = candidates
        .where((c) => c.diffType == SyncDiff.different)
        .map((c) => c.ledger.name)
        .toList();

    if (conflictLedgers.isNotEmpty) {
      deps.log('StartupSyncChecker: applyAll 检测到 ${conflictLedgers.length} '
          '个冲突账本（different），弹二次确认');
      final confirmed = await deps.showConflictConfirmDialog(conflictLedgers);
      if (!confirmed) {
        // 用户取消：返回 false，调用方循环回退到 SummaryView
        deps.log('StartupSyncChecker: 用户取消 applyAll 二次确认，回退到 SummaryView');
        return false;
      }
    }

    // 两阶段执行（sync_convergence_fix）：
    //
    // 阶段 1 逐账本「下载 + 合并」，只改本地；阶段 2 对所有合并成功的
    // 账本统一回传。旧实现逐账本交错「合并→回传」，但账户/分类/标签是
    // 用户全局数据：合并账本 N 会引入账本 N 快照里的新全局数据，让
    // 已回传的账本 1..N-1 云端快照过期（指纹缺新增的全局数据），
    // 下次启动又判 cloudNewer —— 12 个账本要弹 12 轮才能收敛。
    // 先全合并后统一回传，所有账本的云端快照都基于同一份最终全局数据，
    // 一轮即收敛。
    controller.startApplying(candidates.length * 2);

    var successCount = 0;
    var failCount = 0;
    var totalChanges = 0;
    var applied = 0;
    // merge-then-publish：合并成功但回传失败的账本数，汇总时追加提示
    var uploadFailCount = 0;
    // 密钥恢复失败只弹一次提示，避免多个账本失败时连续弹窗
    var recoveryFailedNotified = false;
    // 阶段 1 产出：合并成功的账本（id + name），供阶段 2 统一回传。
    // 致命 S1：skipPublish 标记该账本存在用户未勾选的云端删除/新增，
    // 阶段 2 必须跳过回传以防已删交易随快照复活传播。
    // 审计 H6：mergedFromFp 记录合并决策所依据的云端内嵌指纹，
    // 回传前做新鲜度校验（云端被并发更新则跳过回传）。
    final merged =
        <({LedgerCandidate cand, bool skipPublish, String? mergedFromFp})>[];

    // ---------- 阶段 1：逐账本下载 + 合并（只写本地） ----------
    for (final c in candidates) {
      controller.updateApplyingProgress(
        applied,
        candidates.length * 2,
        c.ledger.name,
        totalChanges,
      );

      try {
        final previewResult =
            await deps.downloadAndPreview(c.ledger.id).timeout(_applyTimeout);
        if (previewResult == null) {
          // 云端无数据，跳过
          deps.log('StartupSyncChecker: 账本 ${c.ledger.name} 云端无数据，跳过');
          applied++;
          continue;
        }

        if (previewResult.preview == null) {
          // 旧格式（v5 及以下）：走全量替换
          // 审计 S14：全量替换 = 清空账本 + 导入 + 镜像删除，破坏性
          // 操作必须先经用户确认；拒绝则跳过该账本。
          final confirmed = await deps.showLegacyReplaceConfirmDialog(
            [c.ledger.name],
          );
          if (!confirmed) {
            deps.log('StartupSyncChecker: 账本 ${c.ledger.name} '
                '用户取消旧格式全量替换，跳过');
            applied++;
            continue;
          }
          await deps
              .downloadAndRestoreToCurrentLedger(ledgerId: c.ledger.id)
              .timeout(_applyTimeout);
          deps.runAfterDownload();
          merged.add((
            cand: c,
            skipPublish: false,
            mergedFromFp: previewResult.cloudFingerprint,
          ));
          successCount++;
          deps.log('StartupSyncChecker: 账本 ${c.ledger.name} 全量替换完成');
          applied++;
          continue;
        }

        final preview = previewResult.preview!;
        if (preview.isEmpty) {
          // 交易无 diff 但指纹判定 cloudNewer → 通常是纯元数据（账户/分类/
          // 标签/预算/周期规则等）变更。用户已选「全部应用」，此处静默走
          // 一次空变更 apply 合并元数据；直接跳过会导致云端新数据永远
          // 不落库（G5）
          await deps
              .applyPreviewChanges(
                ledgerId: c.ledger.id,
                selectedChanges: const [],
                importData: previewResult.importData,
              )
              .timeout(_applyTimeout);
          deps.runAfterDownload();
          merged.add((
            cand: c,
            skipPublish: false,
            mergedFromFp: previewResult.cloudFingerprint,
          ));
          successCount++;
          applied++;
          deps.log('StartupSyncChecker: 账本 ${c.ledger.name} preview 为空，'
              '已合并元数据');
          continue;
        }

        // 一键应用：按各变更的默认选中态（SYNC-05：added/modified 默认
        // 选中，deleted 本地独有交易默认不选，避免破坏性变更静默执行）
        final selected = preview.changes.where((ch) => ch.selected).toList();
        if (selected.isEmpty) {
          // 全部变更都未勾选 → 100% 待处理；删除类记入待处理标记
          deps.recordPendingCloudDeletes(
              c.ledger.id, unselectedDeletedCount(preview));
          applied++;
          continue;
        }

        final result = await deps
            .applyPreviewChanges(
              ledgerId: c.ledger.id,
              selectedChanges: selected,
              importData: previewResult.importData,
            )
            .timeout(_applyTimeout);
        totalChanges += result.totalCount;
        deps.runAfterDownload();
        final unselectedDeleted = unselectedDeletedCount(preview);
        deps.recordPendingCloudDeletes(c.ledger.id, unselectedDeleted);
        merged.add((
          cand: c,
          skipPublish: StartupSyncChecker.shouldSkipMergePublish(
            previewExists: true,
            unselectedDeletedCount: unselectedDeleted,
            unselectedAddedCount: unselectedAddedCount(preview),
            unappliedEntityDeleteCount: result.unappliedEntityDeleteCount,
          ),
          mergedFromFp: previewResult.cloudFingerprint,
        ));
        successCount++;
        applied++;
      } on SaltMismatchException {
        // 缺口 1: salt 不匹配，弹密码对话框引导用户重输密码
        controller.dismiss();
        await Future.delayed(Duration.zero); // 让 overlay 消失
        final result = await deps.handleSaltMismatch();
        failCount++;
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} salt 不匹配'
            '${_describeRecoveryResult(result)}');
        if (result == SaltMismatchRecoveryResult.activated) {
          // 恢复 overlay 继续剩余账本（进度总刻度不变）
          controller.startApplying(candidates.length * 2);
        } else if (result == SaltMismatchRecoveryResult.failed &&
            !recoveryFailedNotified) {
          // 密码错误/激活失败：明确提示用户同步未恢复（只弹一次）
          recoveryFailedNotified = true;
          deps.showRecoveryFailed();
        }
      } on CloudEncryptedLocallyDisabledException {
        // BUG-2 残留：云端为密文但本地未开启加密，同样走密钥恢复流程
        controller.dismiss();
        await Future.delayed(Duration.zero); // 让 overlay 消失
        final result = await deps.handleSaltMismatch();
        failCount++;
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} 云端密文但本地未开启加密'
            '${_describeRecoveryResult(result)}');
        if (result == SaltMismatchRecoveryResult.activated) {
          // 恢复 overlay 继续剩余账本（进度总刻度不变）
          controller.startApplying(candidates.length * 2);
        } else if (result == SaltMismatchRecoveryResult.failed &&
            !recoveryFailedNotified) {
          // 密码错误/激活失败：明确提示用户同步未恢复（只弹一次）
          recoveryFailedNotified = true;
          deps.showRecoveryFailed();
        }
      } catch (e) {
        failCount++;
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} applyAll 失败: $e');
        // applyAll 模式下错误不弹独立 dialog，最终汇总提示
      }
    }

    // ---------- 阶段 2：统一回传所有合并成功的账本 ----------
    // 此时用户全局数据已是最终态，每个回传快照都包含同一份全局数据，
    // 指纹一轮收敛
    var publishSkippedCount = 0;
    for (final entry in merged) {
      controller.updateApplyingProgress(
          applied, candidates.length * 2, entry.cand.ledger.name, totalChanges);
      if (entry.skipPublish) {
        publishSkippedCount++;
        deps.log('StartupSyncChecker: 账本 ${entry.cand.ledger.name} 存在未生效的'
            '云端变更，本轮跳过回传（下次启动将再次提示）');
        applied++;
        continue;
      }
      if (!await _publishAfterMerge(
          entry.cand.ledger.id, entry.cand.ledger.name,
          expectedCloudFp: entry.mergedFromFp)) {
        uploadFailCount++;
      }
      applied++;
    }

    // 回传失败追加提示：合并已成功但指纹未收敛，下次启动会再次弹出更新提示
    final uploadFailHint =
        uploadFailCount > 0 ? '；$uploadFailCount 个账本回传云端失败，下次启动可能再次提示' : '';
    final publishSkippedHint = publishSkippedCount > 0
        ? '；$publishSkippedCount 个账本存在本轮未生效的云端变更，已跳过回传'
            '（未勾选或本地仍被引用；如需处理请到云同步页手动操作）'
        : '';
    if (failCount == 0) {
      controller.done('已合并 $successCount 个账本'
          '${totalChanges > 0 ? '，共 $totalChanges 条变更' : ''}'
          '$uploadFailHint$publishSkippedHint');
    } else if (successCount == 0) {
      controller.error(
        title: deps.getCheckFailedTitle(),
        message: '全部 $failCount 个账本合并失败',
      );
    } else {
      controller.done('已合并 $successCount 个账本，$failCount 个失败'
          '${totalChanges > 0 ? '，共 $totalChanges 条变更' : ''}'
          '$uploadFailHint$publishSkippedHint');
    }
    return true;
  }

  /// 逐个确认：每个账本独立弹窗，用户可分项勾选
  ///
  /// 调用前 overlay 已被 dismiss，showDialog 接管交互。
  ///
  /// 两阶段（sync_convergence_fix）：与 _applyAll 相同，先逐账本合并，
  /// 全部处理完后统一回传 —— 账户/分类/标签是用户全局数据，交错回传
  /// 会让先回传的账本快照被后续合并引入的全局数据失效。
  Future<void> _confirmEach(List<LedgerCandidate> candidates) async {
    // 阶段 1 产出：合并成功的账本（用户点查看详情并应用 / 空变更元数据
    // 合并 / 旧格式全量替换）。
    // 致命 S1：与 _applyAll 同款守卫 —— 用户在预览弹窗未勾选的云端删除
    // 会把已删交易留在本地、未勾选的新增则会让本地快照缺行；若照常回传，
    // 前者随快照复活，后者被本地快照从云端删掉。skipPublish 标记该账本
    // 轮次必须跳过回传。
    // 审计 H6：mergedFromFp 与 _applyAll 同款回传前新鲜度基线。
    final merged =
        <({LedgerCandidate cand, bool skipPublish, String? mergedFromFp})>[];
    for (final c in candidates) {
      try {
        final previewResult =
            await deps.downloadAndPreview(c.ledger.id).timeout(_applyTimeout);
        if (previewResult == null) {
          deps.log('StartupSyncChecker: 账本 ${c.ledger.name} 云端无数据，跳过');
          continue;
        }

        if (previewResult.preview == null) {
          // 旧格式：弹全量替换确认
          final ok = await _handleLegacyFormat(c.ledger);
          if (ok) {
            merged.add((
              cand: c,
              skipPublish: false,
              mergedFromFp: previewResult.cloudFingerprint,
            ));
          }
          continue;
        }

        final preview = previewResult.preview!;
        if (preview.isEmpty) {
          // 同 _applyAll：纯元数据变更静默合并，不弹空列表对话框（G5'）。
          // 元数据 upsert 无破坏性，与 cloud_sync_page 手动下载策略一致
          await deps
              .applyPreviewChanges(
                ledgerId: c.ledger.id,
                selectedChanges: const [],
                importData: previewResult.importData,
              )
              .timeout(_applyTimeout);
          deps.runAfterDownload();
          merged.add((
            cand: c,
            skipPublish: false,
            mergedFromFp: previewResult.cloudFingerprint,
          ));
          deps.log('StartupSyncChecker: 账本 ${c.ledger.name} preview 为空，'
              '已合并元数据');
          continue;
        }

        // 弹逐账本汇总对话框
        final choice = await deps.showPerLedgerDialog(
          ledger: c.ledger,
          preview: preview,
        );
        switch (choice) {
          case LedgerDialogChoice.skip:
            continue;
          case LedgerDialogChoice.skipRest:
            // 用户跳过剩余：已合并的账本仍需回传收敛指纹后再退出
            await _publishMerged(merged);
            return;
          case LedgerDialogChoice.viewDetail:
            // 走同步预览弹窗（showSyncPreviewDialog 原地修改 change.selected，
            // 返回值为同一批实例的过滤列表 —— 弹窗关闭后 preview.changes 的
            // selected 标志即用户最终选择）
            final selected = await deps.showSyncPreviewDialog(preview);
            if (selected == null || selected.isEmpty) {
              continue;
            }
            final result = await deps
                .applyPreviewChanges(
                  ledgerId: c.ledger.id,
                  selectedChanges: selected,
                  importData: previewResult.importData,
                )
                .timeout(_applyTimeout);
            deps.runAfterDownload();
            // S1 守卫：统计用户未勾选的云端删除/新增（对齐 _applyAll）
            final unselectedDeleted = unselectedDeletedCount(preview);
            deps.recordPendingCloudDeletes(c.ledger.id, unselectedDeleted);
            merged.add((
              cand: c,
              skipPublish: StartupSyncChecker.shouldSkipMergePublish(
                previewExists: true,
                unselectedDeletedCount: unselectedDeleted,
                unselectedAddedCount: unselectedAddedCount(preview),
                unappliedEntityDeleteCount: result.unappliedEntityDeleteCount,
              ),
              mergedFromFp: previewResult.cloudFingerprint,
            ));
            deps.showLegacyInfo(
                '账本「${c.ledger.name}」已应用 ${result.totalCount} 条变更');
            break;
        }
      } on SaltMismatchException {
        // 缺口 1: salt 不匹配，弹密码对话框引导用户重输密码
        // confirmEach 模式下 overlay 已关闭，直接弹 dialog
        final result = await deps.handleSaltMismatch();
        switch (result) {
          case SaltMismatchRecoveryResult.activated:
            deps.showLegacyInfo('账本「${c.ledger.name}」密钥已激活，请重新检查同步');
            break;
          case SaltMismatchRecoveryResult.failed:
            // 密码错误/激活失败：明确提示用户同步未恢复
            deps.showRecoveryFailed();
            break;
          case SaltMismatchRecoveryResult.cancelled:
            deps.showLegacyError(
                _formatErrorMessage(c.ledger.name, 'salt 不匹配（用户取消）'));
            break;
        }
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} salt 不匹配'
            '${_describeRecoveryResult(result)}');
      } on CloudEncryptedLocallyDisabledException {
        // BUG-2 残留：云端为密文但本地未开启加密，同样走密钥恢复流程
        final result = await deps.handleSaltMismatch();
        switch (result) {
          case SaltMismatchRecoveryResult.activated:
            deps.showLegacyInfo('账本「${c.ledger.name}」密钥已激活，请重新检查同步');
            break;
          case SaltMismatchRecoveryResult.failed:
            // 密码错误/激活失败：明确提示用户同步未恢复
            deps.showRecoveryFailed();
            break;
          case SaltMismatchRecoveryResult.cancelled:
            deps.showLegacyError(
                _formatErrorMessage(c.ledger.name, '云端已加密但本设备未开启加密（用户取消）'));
            break;
        }
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} 云端密文但本地未开启加密'
            '${_describeRecoveryResult(result)}');
      } catch (e) {
        deps.showLegacyError(_formatErrorMessage(c.ledger.name, e));
        deps.log('StartupSyncChecker: 账本 ${c.ledger.name} confirmEach 失败: $e');
      }
    }
    // ---------- 阶段 2：统一回传 ----------
    await _publishMerged(merged);
  }

  /// 批量回传合并成功的账本（confirmEach 阶段 2）
  ///
  /// 回传失败不中断剩余账本，仅记日志（下次启动会再次提示，可重试）。
  /// S1 守卫：存在用户未勾选的云端删除/新增时跳过回传，防止已删数据随
  /// 快照复活、或未导入的云端新增被本地快照"覆盖删除"（与 _applyAll 阶段 2
  /// 同语义）。
  /// 审计 H6：回传前新鲜度校验与 _applyAll 同款。
  Future<void> _publishMerged(
      List<({LedgerCandidate cand, bool skipPublish, String? mergedFromFp})>
          merged) async {
    for (final entry in merged) {
      if (entry.skipPublish) {
        deps.log('StartupSyncChecker: 账本 ${entry.cand.ledger.name} 存在未生效'
            '的云端变更，本轮跳过回传（下次启动将再次提示）');
        continue;
      }
      await _publishAfterMerge(entry.cand.ledger.id, entry.cand.ledger.name,
          expectedCloudFp: entry.mergedFromFp);
    }
  }

  /// 旧格式（v5 及以下）的全量替换流程（只合并，回传由调用方统一执行）
  Future<bool> _handleLegacyFormat(Ledger ledger) async {
    // 审计 S14：全量替换前确认（旧注释声称有弹窗但实现里从来没有）
    final confirmed = await deps.showLegacyReplaceConfirmDialog([ledger.name]);
    if (!confirmed) {
      deps.log('StartupSyncChecker: 账本 ${ledger.name} '
          '用户取消旧格式全量替换，跳过');
      return false;
    }
    try {
      await deps
          .downloadAndRestoreToCurrentLedger(ledgerId: ledger.id)
          .timeout(_applyTimeout);
      deps.runAfterDownload();
      deps.log('StartupSyncChecker: 账本 ${ledger.name} 旧格式全量替换完成');
      return true;
    } catch (e) {
      deps.log('StartupSyncChecker: 账本 ${ledger.name} 旧格式全量替换失败: $e');
      return false;
    }
  }

  /// 判断配置是否为路径 A
  bool _isPathA(CloudServiceConfig config) {
    switch (config.type) {
      case CloudBackendType.s3:
      case CloudBackendType.webdav:
      case CloudBackendType.supabase:
      case CloudBackendType.icloud:
        return true;
      case CloudBackendType.local:
        return false;
    }
  }

  /// 格式化错误消息
  String _formatErrorMessage(String ledgerName, Object error) {
    return '账本「$ledgerName」处理失败：$error';
  }

  /// 密钥恢复结果的可读描述（用于日志）
  String _describeRecoveryResult(SaltMismatchRecoveryResult r) {
    switch (r) {
      case SaltMismatchRecoveryResult.activated:
        return '（已激活，请重新检查）';
      case SaltMismatchRecoveryResult.failed:
        return '（激活失败）';
      case SaltMismatchRecoveryResult.cancelled:
        return '（用户取消）';
    }
  }
}

/// StartupSyncCheckerDeps 上用于 confirmEach 流程的扩展方法
///
/// confirmEach 模式下 overlay 已关闭，需要直接用 showDialog 弹窗，
/// 这两个方法封装了 showDialog 调用，避免污染核心接口。
/// 已废弃：直接放到 StartupSyncCheckerDeps 接口里。

/// 生产环境依赖：包装 WidgetRef + 现有 UI 组件
class WidgetRefDeps implements StartupSyncCheckerDeps {
  WidgetRefDeps(this._ref, this._syncManager, this._context);

  final WidgetRef _ref;
  final TransactionsSyncManager _syncManager;
  final BuildContext _context;

  /// P1-3 埋点补缺：启动链路指标经 provider 家族读取（与 TSM 注入
  /// 同一实例 —— syncMetricsServiceProvider 是共享单例）。只读不 watch
  ///（启动检查是一次性动作，无重建语义）。
  @override
  SyncMetricsService? get metrics {
    try {
      return _ref.read(syncMetricsServiceProvider);
    } catch (_) {
      // provider 未就绪（极早期启动）：埋点旁路语义 —— 放弃而非阻断
      return null;
    }
  }

  @override
  Future<CloudServiceConfig> getActiveConfig() async {
    return await _ref.read(activeCloudConfigProvider.future);
  }

  @override
  bool get isSyncServicePathA => true; // 调用方已确认是 TransactionsSyncManager

  @override
  Future<List<Ledger>> getAllLedgers() async {
    return _ref.read(repositoryProvider).getAllLedgers();
  }

  @override
  Future<SyncStatus> getStatus(int ledgerId) =>
      _syncManager.getStatus(ledgerId: ledgerId);

  @override
  Future<DownloadAndPreviewResult?> downloadAndPreview(int ledgerId) =>
      _syncManager.downloadAndPreview(ledgerId: ledgerId);

  @override
  Future<SyncApplyResult> applyPreviewChanges({
    required int ledgerId,
    required List<SyncChange> selectedChanges,
    required ImportData importData,
  }) =>
      _syncManager.applyPreviewChanges(
        ledgerId: ledgerId,
        selectedChanges: selectedChanges,
        importData: importData,
      );

  @override
  void recordPendingCloudDeletes(int ledgerId, int count) {
    final next = Map<int, int>.from(_ref.read(pendingCloudDeletedProvider));
    if (count > 0) {
      next[ledgerId] = count;
    } else {
      next.remove(ledgerId);
    }
    _ref.read(pendingCloudDeletedProvider.notifier).state = next;
  }

  @override
  Future<({int inserted, int deletedDup})> downloadAndRestoreToCurrentLedger({
    required int ledgerId,
  }) =>
      _syncManager.downloadAndRestoreToCurrentLedger(ledgerId: ledgerId);

  @override
  Future<void> uploadLedger({required int ledgerId, bool force = false}) =>
      // P0-1：merge-then-publish 回传发生在启动检查的恢复临界区内，
      // 但合并事务已提交、DB 为一致态 —— 走收尾回传豁免通道（见接口
      // 注释）。否则 TSM-P8 守卫会拒绝全部回传，指纹永不收敛。
      _syncManager.uploadCurrentLedger(
          ledgerId: ledgerId, force: force, bypassRestoreGuard: true);

  @override
  Future<({String? fingerprint, int? count, DateTime? exportedAt})?>
      refreshCloudFingerprint(int ledgerId) async {
    try {
      return await _syncManager.refreshCloudFingerprint(ledgerId: ledgerId);
    } catch (_) {
      // 新鲜度校验拿不到云端状态时返回 null（调用方降级为放行），
      // 不让探测失败阻塞整个回传流程；失败细节由
      // TransactionsSyncManager.refreshCloudFingerprint 内部日志覆盖
      return null;
    }
  }

  @override
  Future<bool> shouldRepublishSnapshotForFormatUpgrade(int ledgerId) async {
    try {
      return await _syncManager
          .shouldRepublishSnapshotForFormatUpgrade(ledgerId: ledgerId);
    } catch (e) {
      // 判定失败（网络/鉴权/解析）：不处理该账本，走既有流程 ——
      // 判定是「锦上添花的收敛兜底」，不能成为启动检查的新失败点。
      logger.warning('CloudSync', '快照格式升级判定失败（忽略）: $ledgerId - $e');
      return false;
    }
  }

  @override
  Future<List<RemoteLedgerMeta>> discoverRemoteLedgers() =>
      _syncManager.discoverRemoteLedgers();

  @override
  Future<int?> importRemoteLedger(RemoteLedgerMeta meta) =>
      _syncManager.importRemoteLedger(meta);

  @override
  Future<bool> showNewLedgersConfirmDialog(List<RemoteLedgerMeta> metas) async {
    final l10n = AppLocalizations.of(_context);
    final message = StartupSyncChecker.newLedgersDialogMessage(
        l10n, metas,
        backend: _currentBackendSummary(l10n));
    final result = await AppDialog.confirm<bool>(
      _context,
      title: l10n.startupSyncNewLedgersTitle,
      message: message,
      okLabel: l10n.startupSyncNewLedgersOk,
      cancelLabel: l10n.startupSyncNewLedgersCancel,
    );
    return result ?? false;
  }

  /// 当前激活后端的身份摘要；配置尚未加载完成（或读取失败）时返回 null，
  /// 弹窗沿用无后端行的原文案——身份提示是辅助信息，不可因它阻塞发现流程。
  ///
  /// 用 read（不 watch）：启动检查是一次性动作，无重建语义。
  String? _currentBackendSummary(AppLocalizations l10n) {
    try {
      final cfg = _ref.read(activeCloudConfigProvider).value;
      if (cfg == null) return null;
      return backendIdentitySummary(l10n, cfg);
    } catch (e) {
      logger.warning('CloudSync', '读取后端身份用于发现弹窗失败: $e');
      return null;
    }
  }

  @override
  Future<LedgerDialogChoice> showPerLedgerDialog({
    required Ledger ledger,
    required SyncPreview preview,
  }) async {
    final l10n = AppLocalizations.of(_context);
    final message = l10n.startupSyncCheckLedgerMessage(
      ledger.name,
      preview.addedCount,
      preview.modifiedCount,
      preview.deletedCount,
    );

    // 三按钮：跳过剩余 / 暂不合并 / 查看详情并应用
    return await showDialog<LedgerDialogChoice>(
          context: _context,
          barrierDismissible: false,
          builder: (ctx) => AppDialogShell(
            title: Text(l10n.startupSyncCheckTitle),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () =>
                    Navigator.pop(ctx, LedgerDialogChoice.skipRest),
                child: Text(l10n.startupSyncCheckSkipRest),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, LedgerDialogChoice.skip),
                child: Text(l10n.startupSyncCheckSkip),
              ),
              TextButton(
                onPressed: () =>
                    Navigator.pop(ctx, LedgerDialogChoice.viewDetail),
                child: Text(l10n.startupSyncCheckViewDetail),
              ),
            ],
          ),
        ) ??
        LedgerDialogChoice.skip;
  }

  @override
  Future<List<SyncChange>?> showSyncPreviewDialog(SyncPreview preview) {
    return spd.showSyncPreviewDialog(
      _context,
      preview: preview,
      primaryColor: Theme.of(_context).colorScheme.primary,
    );
  }

  @override
  Future<bool> showConflictConfirmDialog(List<String> ledgerNames) async {
    final l10n = AppLocalizations.of(_context);
    // 文案：仅显示前 3 个账本名 + "等 N 个"，避免大量账本时文案过长
    final displayNames = ledgerNames.length > 3
        ? '${ledgerNames.sublist(0, 3).join('、')} '
            '${l10n.startupSyncConflictAndMore(ledgerNames.length - 3)}'
        : ledgerNames.join('、');
    final message = l10n.startupSyncConflictConfirmMessage(
      ledgerNames.length,
      displayNames,
    );
    final result = await AppDialog.confirm<bool>(
      _context,
      title: l10n.startupSyncConflictConfirmTitle,
      message: message,
      okLabel: l10n.startupSyncConflictConfirmOk,
      cancelLabel: l10n.startupSyncConflictConfirmCancel,
    );
    return result ?? false;
  }

  @override
  Future<bool> showLegacyReplaceConfirmDialog(List<String> ledgerNames) async {
    final l10n = AppLocalizations.of(_context);
    // 审计 S14：复用手动下载页的旧格式全量替换文案（口径一致）
    final result = await AppDialog.confirm<bool>(
      _context,
      title: l10n.syncPreviewOldFormat,
      message: l10n.syncPreviewOldFormatMessage,
    );
    return result ?? false;
  }

  @override
  Future<SaltMismatchRecoveryResult> handleSaltMismatch() async {
    final encryptionService = _ref.read(encryptionServiceProvider);
    // 注意：不传本类捕获的 _syncManager —— promptPasswordAndActivate 内部
    // 会从 provider 重新解析最新实例，避免用户中途改 WebDAV 凭据后
    // 仍用旧密码探测（陈旧管理器历史 bug）
    return await promptPasswordAndActivate(
      _context,
      _ref,
      service: encryptionService,
    );
  }

  @override
  void showRecoveryFailed() {
    final l10n = AppLocalizations.of(_context);
    AppDialog.error<void>(
      _context,
      title: l10n.saltMismatchDialogTitle,
      message: l10n.startupSyncRecoveryFailedHint,
    );
  }

  @override
  void runAfterDownload() {
    PostProcessor.runAfterDownload(_ref);
  }

  @override
  void showLegacyError(String message) {
    final l10n = AppLocalizations.of(_context);
    AppDialog.error<void>(
      _context,
      title: l10n.startupSyncCheckTitle,
      message: message,
    );
  }

  @override
  void showLegacyInfo(String message) {
    final l10n = AppLocalizations.of(_context);
    AppDialog.info<void>(
      _context,
      title: l10n.startupSyncCheckTitle,
      message: message,
    );
  }

  @override
  String getUpToDateMessage() =>
      AppLocalizations.of(_context).startupSyncCheckUpToDate;

  @override
  String getCheckFailedTitle() =>
      AppLocalizations.of(_context).startupSyncCheckFailedTitle;

  @override
  ({String title, List<String> lines, String action}) getMetaDiffTexts(
      List<MetaDiffLedger> diffs) {
    final l10n = AppLocalizations.of(_context);
    final lines = <String>[];
    for (final d in diffs) {
      if (d.localName != d.cloudName) {
        lines.add(l10n.startupSyncMetaDiffNameLine(d.localName, d.cloudName));
      }
      if (d.localMonthStartDay != d.cloudMonthStartDay) {
        lines.add(l10n.startupSyncMetaDiffMonthStartLine(
            d.localName, d.localMonthStartDay, d.cloudMonthStartDay));
      }
    }
    return (
      title: l10n.startupSyncMetaDiffTitle,
      lines: lines,
      action: l10n.startupSyncMetaDiffAction,
    );
  }

  @override
  String getUnknownDiffHint(int count) =>
      AppLocalizations.of(_context).startupSyncCheckUnknownDiffHint(count);

  @override
  Future<CloudLedgerMeta?> fetchCloudLedgerMeta(int ledgerId) async {
    try {
      return await _syncManager.fetchCloudLedgerMeta(ledgerId: ledgerId);
    } catch (_) {
      // 拿不到元信息就退化为不提示：宁可少提示，不可给错提示
      return null;
    }
  }

  @override
  void log(String message) {
    logger.info('StartupSyncCheck', message);
  }
}

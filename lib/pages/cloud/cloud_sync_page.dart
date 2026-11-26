import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_cloud_sync/flutter_cloud_sync.dart' hide SyncStatus;

import '../../providers.dart';
import '../../providers/encryption_providers.dart';
import '../../widgets/ui/ui.dart';
import '../../widgets/biz/biz.dart';
import '../../styles/tokens.dart';
import '../../l10n/app_localizations.dart';
import '../../services/billing/post_processor.dart';
import '../../services/system/logger_service.dart';
import '../../cloud/sync_service.dart';
import '../../cloud/startup_sync_checker.dart';
import '../../cloud/transactions_sync_manager.dart';
import '../../cloud/backup/backup_scheduler.dart';
import '../../cloud/sync_metrics_service.dart';
import '../../cloud/backup/cloud_backup_providers.dart';
import '../../cloud/backup/cloud_backup_service.dart';
import '../../cloud/backend_identity.dart';
import '../../domain/encryption/encryption_service.dart';
import '../auth/login_page.dart';
import 'cloud_service_page.dart';
import 'encryption_dialogs.dart';
import 'encryption_settings_page.dart';
import 'sync_health_card.dart';
import 'sync_preview_dialog.dart';

/// 云同步与备份二级页面 - 包含所有同步操作
class CloudSyncPage extends ConsumerStatefulWidget {
  const CloudSyncPage({super.key});

  @override
  ConsumerState<CloudSyncPage> createState() => _CloudSyncPageState();
}

/// 当前激活后端的身份摘要，供「发现云端账本」弹窗展示（见 backend_identity）。
///
/// 配置尚未加载完成或读取失败时返回 null —— 身份提示只是辅助判断信息，
/// 宁可不显示也不能阻塞发现流程本身。
String? _backendIdentitySummary(WidgetRef ref, AppLocalizations l10n) {
  try {
    final cfg = ref.read(activeCloudConfigProvider).value;
    if (cfg == null) return null;
    return backendIdentitySummary(l10n, cfg);
  } catch (_) {
    return null;
  }
}

class _CloudSyncPageState extends ConsumerState<CloudSyncPage> {
  bool uploadBusy = false;
  bool downloadBusy = false;
  bool fullUploadBusy = false;
  bool fullDownloadBusy = false;
  bool backupBusy = false;
  bool restoreBusy = false;

  /// 记忆化「当前登录用户」的 Future（按 auth 实例归属）。
  ///
  /// [CloudAuthService.currentUser] 是 async getter，每次访问都返回**新的**
  /// Future。若在 build 中直接把它交给 FutureBuilder，页面任何一次 setState
  ///（点击「立即备份」/「从备份恢复」前后切换 busy 标记即会触发）都会让
  /// FutureBuilder 判定「future 换了」→ 先回 waiting 把内容区渲染成空白占位，
  /// 下一帧才恢复内容——表现为点击后整块内容闪一下。
  /// 这里按 auth 实例缓存，保证同一实例下 future 恒定。
  CloudAuthService? _userFutureOwner;
  Future<CloudUser?>? _userFuture;

  Future<CloudUser?> _currentUserFuture(CloudAuthService auth) {
    if (!identical(_userFutureOwner, auth)) {
      _userFutureOwner = auth;
      _userFuture = auth.currentUser;
    }
    return _userFuture!;
  }

  /// 作废记忆化：登录等需要立刻反映新会话的场景调用，下一次 build 重新拉取。
  void _invalidateCurrentUserFuture() {
    _userFutureOwner = null;
    _userFuture = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;

      // 仅在多设备同步开关开启时，清除状态缓存并强制刷新
      final prefs = await SharedPreferences.getInstance();
      final multiDevice = prefs.getBool('multi_device_sync') ?? false;
      if (!multiDevice || !mounted) return;
      final sync = ref.read(syncServiceProvider);
      final ledgerId = ref.read(currentLedgerIdProvider);
      sync.clearStatusCache(ledgerId: ledgerId);
      ref.read(syncStatusRefreshProvider.notifier).state++;
    });
  }

  Future<void> _onRefresh() async {
    final sync = ref.read(syncServiceProvider);
    final ledgerId = ref.read(currentLedgerIdProvider);
    sync.clearStatusCache(ledgerId: ledgerId);
    ref.read(syncStatusRefreshProvider.notifier).state++;
    // 等待状态刷新完成
    await ref.read(syncStatusProvider(ledgerId).future);
  }

  /// 加密恢复：弹密码对话框 + 从云端重提取 salt 激活密钥
  ///
  /// 处理两类加密哨兵，均走 [promptPasswordAndActivate]（弹密码 → enableFromCloud
  /// → 重建装饰器）恢复：
  /// - 'salt_mismatch_need_password'：已开启加密但密钥 salt 与云端密文不匹配
  /// - 'cloud_encrypted_locally_disabled'：从未开启加密/reset 后无密钥，云端为密文
  ///   （BUG-2 残留修复）
  ///
  /// 激活成功后清除状态缓存并刷新，让 UI 反映新的同步状态。
  /// 激活失败（取消/密码错误）则不做任何操作。
  Future<void> _handleEncryptionRecovery({
    required int ledgerId,
  }) async {
    final encryptionService = ref.read(encryptionServiceProvider);
    // promptPasswordAndActivate 内部从 provider 解析最新同步管理器，
    // 避免使用本页 build 时捕获的旧实例（用户可能刚改过 WebDAV 凭据）
    final result = await promptPasswordAndActivate(
      context,
      ref,
      service: encryptionService,
    );
    if (result != SaltMismatchRecoveryResult.activated || !mounted) return;
    // 激活成功：对当前管理器清除缓存并刷新状态（相当于重试一次 getStatus）
    final syncNow = ref.read(syncServiceProvider);
    if (syncNow is TransactionsSyncManager) {
      syncNow.clearStatusCache(ledgerId: ledgerId);
    }
    ref.read(syncStatusRefreshProvider.notifier).state++;
  }

  /// 全量上传：以本地所有账本覆盖云端同名账本（云端独有账本保留）。
  ///
  /// 流程与现有上传按钮一致（串行 uploadCurrentLedger、单个失败不中断），
  /// 区别是入口为危险操作：双重强制确认（各 5 秒倒计时）后才执行。
  Future<void> _handleFullUpload(BuildContext context, SyncService sync) async {
    final l10n = AppLocalizations.of(context);
    final ledgers = await ref.read(repositoryProvider).getAllLedgers();
    if (!mounted || !context.mounted) return;
    if (ledgers.isEmpty) {
      await AppDialog.info(context,
          title: l10n.fullUploadTitle, message: l10n.fullUploadNoLedgers);
      return;
    }

    // 两次强制确认：第一次说明覆盖范围，第二次强调不可恢复
    final first = await showDangerConfirmDialog(
      context,
      title: l10n.fullUploadTitle,
      message: l10n.fullUploadConfirm1Message(ledgers.length),
    );
    if (!first || !mounted || !context.mounted) return;
    final second = await showDangerConfirmDialog(
      context,
      title: l10n.fullUploadTitle,
      message: l10n.fullUploadConfirm2Message,
    );
    if (!second || !mounted || !context.mounted) return;

    setState(() => fullUploadBusy = true);
    // 标记全部账本为上传中，供账本卡片显示上传状态（模式同现有上传）
    final uploadingIds = ref.read(uploadingLedgerIdsProvider);
    ref.read(uploadingLedgerIdsProvider.notifier).state = {
      ...uploadingIds,
      ...ledgers.map((l) => l.id),
    };

    final block = showBlockingProgressDialog(
      context,
      title: l10n.fullUploadTitle,
      initialStatus: l10n.fullUploadBlockingStatus,
    );
    var success = 0;
    var failed = 0;
    Object? error;
    try {
      // 串行逐账本上传：单个失败不中断整批（语义对齐现有上传按钮）
      for (final ledger in ledgers) {
        try {
          // M7：全量上传已经过双重危险确认（显式覆盖全部云端），force 跳过
          // 逐账本冲突拦截
          await sync.uploadCurrentLedger(ledgerId: ledger.id, force: true);
          success++;
        } catch (e) {
          failed++;
        }
        block.status.value =
            l10n.ledgersUploadingProgress(success + failed, ledgers.length);
      }
    } catch (e) {
      error = e;
    } finally {
      // 先关阻塞弹窗再展示结果，避免 close 的 pop 误关顶层弹窗
      await block.close();
    }

    // 成败都要清理：解除上传中标记与忙碌状态
    final ids = ref.read(uploadingLedgerIdsProvider);
    ref.read(uploadingLedgerIdsProvider.notifier).state =
        ids.where((id) => !ledgers.any((l) => l.id == id)).toSet();
    if (mounted) setState(() => fullUploadBusy = false);
    if (!mounted) return;

    // 刷新账本列表与全部账本同步状态
    ref.read(ledgerListRefreshProvider.notifier).state++;
    ref.read(syncStatusRefreshProvider.notifier).state++;

    if (!context.mounted) return;
    if (error != null) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: '$error');
    } else {
      await AppDialog.info(
        context,
        title: l10n.fullUploadTitle,
        message: failed == 0
            ? l10n.fullUploadSuccessMessage
            : l10n.ledgersUploadAllResult(success, failed),
      );
    }
  }

  /// 全量下载：以云端所有账本覆盖本地（本地独有账本保留）。
  ///
  /// 双重危险确认后走 fullRestoreAllRemoteLedgers：
  /// 已存在账本整体覆盖（downloadAndRestoreToCurrentLedger）、
  /// 云端独有账本导入新建（downloadRemoteLedger）。
  Future<void> _handleFullDownload(
      BuildContext context, SyncService sync) async {
    final l10n = AppLocalizations.of(context);
    if (sync is! TransactionsSyncManager) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: l10n.fullSyncUnsupported);
      return;
    }

    // 两次强制确认：第一次说明覆盖范围，第二次强调不可恢复
    final first = await showDangerConfirmDialog(
      context,
      title: l10n.fullDownloadTitle,
      message: l10n.fullDownloadConfirm1Message,
    );
    if (!first || !mounted || !context.mounted) return;
    final second = await showDangerConfirmDialog(
      context,
      title: l10n.fullDownloadTitle,
      message: l10n.fullDownloadConfirm2Message,
    );
    if (!second || !mounted || !context.mounted) return;

    setState(() => fullDownloadBusy = true);
    final block = showBlockingProgressDialog(
      context,
      title: l10n.fullDownloadTitle,
      initialStatus: l10n.fullDownloadBlockingStatus,
    );
    var success = 0;
    var failed = 0;
    Object? error;
    try {
      final result = await sync.fullRestoreAllRemoteLedgers(
        onProgress: (done, total) =>
            block.status.value = l10n.syncBlockingDownloadLedger(done, total),
      );
      success = result.success;
      failed = result.failed;
    } catch (e) {
      error = e;
    } finally {
      await block.close();
    }

    if (mounted) setState(() => fullDownloadBusy = false);
    if (!mounted) return;

    // 全量下载直接改写各账本数据：列表/统计/同步状态全部刷新
    PostProcessor.runAfterDownload(ref);
    ref.read(ledgerListRefreshProvider.notifier).state++;
    ref.read(statsRefreshProvider.notifier).state++;
    ref.read(syncStatusRefreshProvider.notifier).state++;

    if (!context.mounted) return;
    if (error != null) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: '$error');
    } else {
      await AppDialog.info(
        context,
        title: l10n.fullDownloadTitle,
        message: l10n.fullDownloadResult(success, failed),
      );
    }
  }

  // ============ 云端备份（/prd/cloud_backup） ============

  /// 备份强制加密引导：解释拦截原因并跳转加密设置页开启 E2EE。
  Future<void> _promptEnableEncryption(
      BuildContext context, AppLocalizations l10n) async {
    final go = await AppDialog.confirm(
      context,
      title: l10n.backupRequiresEncryptionTitle,
      message: l10n.backupRequiresEncryptionMessage,
      okLabel: l10n.backupGoEnableEncryption,
    );
    if (go == true && context.mounted) {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => const EncryptionSettingsPage(),
      ));
    }
  }

  /// 手动立即备份：阻塞进度弹窗；成败均记录当日状态（当日不再自动触发）
  Future<void> _handleBackupNow(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    final ledgers = await ref.read(repositoryProvider).getAllLedgers();
    if (!mounted || !context.mounted) return;
    if (ledgers.isEmpty) {
      await AppDialog.info(context,
          title: l10n.backupNowTitle, message: l10n.backupNoLedgers);
      return;
    }
    final backup = ref.read(cloudBackupServiceProvider);
    if (backup == null) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: l10n.fullSyncUnsupported);
      return;
    }

    // 安全加固：未开启端到端加密时禁止创建明文云备份，前置拦截并引导。
    // 服务层同门禁兜底（见 CloudBackupService.createBackup），此处提前
    // 拦截避免走到阻塞进度弹窗才报错。
    if (!await ref.read(encryptionServiceProvider).isEnabled) {
      if (!mounted || !context.mounted) return;
      await _promptEnableEncryption(context, l10n);
      return;
    }
    // 新增 async gap（上面 await 了 isEnabled）后重新校验 context
    if (!mounted || !context.mounted) return;

    setState(() => backupBusy = true);
    final block = showBlockingProgressDialog(
      context,
      title: l10n.backupNowTitle,
      initialStatus: l10n.backupRunningStatus,
    );
    Object? error;
    String? fileName;
    try {
      final result = await backup.createBackup(
        onLedgersProgress: (done, total) =>
            block.status.value = l10n.backupPackingProgress(done, total),
      );
      fileName = result.fileName;
    } catch (e) {
      error = e;
    } finally {
      // 先关阻塞弹窗再展示结果，避免 close 的 pop 误关顶层弹窗
      await block.close();
    }

    // 成败均写当日状态：当日不再自动触发（与定时备份同一规则）。
    // 失败也顺带刷新 attempt 锚点——用户刚手动试过，30 分钟内自动
    // 补试不再叠加（P2-4 同一退避口径）。
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now();
    await prefs.setString('backup_last_date', BackupScheduler.formatDate(now));
    await prefs.setString('backup_last_result', error == null ? 'ok' : 'fail');
    await prefs.setInt(
        'backup_auto_last_attempt_ms', now.millisecondsSinceEpoch);

    if (mounted) {
      setState(() => backupBusy = false);
      ref.read(backupRefreshProvider.notifier).state++;
    }
    if (!mounted || !context.mounted) return;

    if (error != null) {
      // 门禁竞态兜底：前置检查通过后、服务调用前若加密被关闭，服务层会抛
      // BackupRequiresEncryptionException，走同一引导而不是「同步失败」。
      if (error is BackupRequiresEncryptionException) {
        await _promptEnableEncryption(context, l10n);
        return;
      }
      // 错误分类提示（审计 P1-4）：复用指标侧同一 [SyncMetricsService.classifyError]
      // 口径。此前只区分认证/非认证，导致「未配置」「数据损坏」也被兜成
      // 「网络问题」——而这三类的用户动作完全不同（去配置 / 先导出备份再恢复 /
      // 重试）。分类逻辑单一实现，避免两处各写一套枚举判断而漂移。
      await AppDialog.error(context,
          title: l10n.commonFailed, message: _syncErrorMessage(l10n, error));
    } else {
      await AppDialog.info(context,
          title: l10n.backupNowTitle,
          message: l10n.backupSuccessMessage(fileName ?? ''));
    }
  }

  /// 同步类失败的用户可读文案映射（纯展示，不做异常转换或重试）。
  /// precondition/unknown 归入通用文案：前者是并发保护，用户动作仍是重试；
  /// 后者无归因信息，妄加「请检查网络」会误导。
  String _syncErrorMessage(AppLocalizations l10n, Object error) {
    switch (SyncMetricsService.classifyError(error)) {
      case SyncErrorClass.notConfigured:
        return l10n.syncErrNotConfiguredMessage;
      case SyncErrorClass.auth:
        return l10n.backupFailedAuthMessage;
      case SyncErrorClass.dataCorruption:
        return l10n.syncErrCorruptionMessage;
      case SyncErrorClass.networkTimeout:
      case SyncErrorClass.gateway:
        return l10n.backupFailedNetworkMessage;
      case SyncErrorClass.precondition:
      case SyncErrorClass.unknown:
        return l10n.syncErrGenericMessage;
    }
  }

  /// 从备份恢复（全量覆盖）：列表选择 → 双重 5 秒危险确认 → 阻塞恢复
  Future<void> _handleRestoreFromBackup(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    final backup = ref.read(cloudBackupServiceProvider);
    if (backup == null) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: l10n.fullSyncUnsupported);
      return;
    }

    // P1-2：上次恢复被进程中断的残留检查点 → 提示用户重跑恢复。
    // 恢复是覆盖语义、幂等可重入，重跑成功即清除检查点（调度器恢复）。
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(CloudBackupService.restorePendingKey) ?? false) {
        if (context.mounted) {
          await AppDialog.info(
            context,
            title: l10n.backupRestoreInterrupted,
            message: l10n.backupRestoreInterruptedMessage,
          );
        }
      }
    } catch (_) {/* 检查点读取失败不阻断恢复入口 */}
    // await 后同时校验页面与参数 context,避免 async gap 后误用
    if (!mounted || !context.mounted) return;

    setState(() => restoreBusy = true);
    List<BackupFileInfo> backups;
    try {
      final block = showBlockingProgressDialog(
        context,
        title: l10n.restoreFromBackupTitle,
        initialStatus: l10n.backupListDialogTitle,
      );
      try {
        backups = await backup.listBackups();
      } finally {
        await block.close();
      }
    } catch (e) {
      if (mounted) setState(() => restoreBusy = false);
      if (context.mounted) {
        await AppDialog.error(context, title: l10n.commonFailed, message: '$e');
      }
      return;
    }
    if (!mounted || !context.mounted) return;

    if (backups.isEmpty) {
      setState(() => restoreBusy = false);
      await AppDialog.info(context,
          title: l10n.restoreFromBackupTitle,
          message: l10n.backupListEmptyMessage);
      return;
    }

    final picked = await _showBackupPicker(context, backups);
    if (picked == null || !mounted || !context.mounted) {
      if (mounted) setState(() => restoreBusy = false);
      return;
    }

    // 双重危险确认（各 5 秒倒计时）：明确告知覆盖本地数据、不可撤销
    final dateText = BackupScheduler.formatDate(picked.date);
    final first = await showDangerConfirmDialog(
      context,
      title: l10n.restoreFromBackupTitle,
      message: l10n.restoreConfirm1Message(dateText),
    );
    if (!first || !mounted || !context.mounted) {
      if (mounted) setState(() => restoreBusy = false);
      return;
    }
    final second = await showDangerConfirmDialog(
      context,
      title: l10n.restoreFromBackupTitle,
      message: l10n.restoreConfirm2Message,
    );
    if (!second || !mounted || !context.mounted) {
      if (mounted) setState(() => restoreBusy = false);
      return;
    }

    final block = showBlockingProgressDialog(
      context,
      title: l10n.restoreFromBackupTitle,
      initialStatus: l10n.restoreRunningStatus,
    );
    var success = 0;
    var failed = 0;
    var skippedRecurring = 0;
    Object? error;
    try {
      final result = await backup.restoreBackup(
        fileName: picked.fileName,
        onProgress: (done, total) =>
            block.status.value = l10n.restoreLedgerProgress(done, total),
      );
      success = result.success;
      failed = result.failed;
      skippedRecurring = result.skippedRecurring;
    } catch (e) {
      error = e;
    } finally {
      await block.close();
    }

    if (mounted) setState(() => restoreBusy = false);
    if (!mounted) return;

    // 恢复直接改写各账本数据：列表/统计/同步状态全部刷新（对齐全量下载）
    PostProcessor.runAfterDownload(ref);
    ref.read(ledgerListRefreshProvider.notifier).state++;
    ref.read(statsRefreshProvider.notifier).state++;
    ref.read(syncStatusRefreshProvider.notifier).state++;

    if (!context.mounted) return;
    if (error != null) {
      await AppDialog.error(context,
          title: l10n.commonFailed, message: '$error');
    } else {
      // REC-05：同日周期实例被判重跳过时必须显式提示，不允许静默丢数
      var message = l10n.restoreResultMessage(success, failed);
      if (skippedRecurring > 0) {
        message += '\n${l10n.restoreSkippedRecurringHint(skippedRecurring)}';
      }
      await AppDialog.info(context,
          title: l10n.restoreFromBackupTitle, message: message);
    }
  }

  /// 备份选择列表（按日期倒序）。
  ///
  /// 复用通用单选抽屉组件：透明弹层底 + 四周留距 + 四角圆角卡片 +
  /// 小号居中灰标题 +「裸图标 + 日期/大小」行，与全站选择型抽屉口径一致
  /// （AGENTS.md「少选项单选弹窗」）。条目多时卡片内部滚动。
  Future<BackupFileInfo?> _showBackupPicker(
      BuildContext context, List<BackupFileInfo> backups) async {
    final l10n = AppLocalizations.of(context);
    BackupFileInfo? picked;
    await showPiggyOptionSheet<BackupFileInfo>(
      context: context,
      title: l10n.restoreFromBackupTitle,
      options: [
        for (final b in backups)
          PiggyOptionSheetItem(
            value: b,
            title: BackupScheduler.formatDate(b.date),
            desc: b.size == null ? null : _formatSize(b.size!),
            icon: Icons.archive_outlined,
          ),
      ],
      onSelected: (b) => picked = b,
    );
    return picked;
  }

  static String _formatSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  /// 定时备份时间选择
  Future<void> _pickBackupTime(BuildContext context, WidgetRef r) async {
    final cur = r.read(backupTimeProvider).asData?.value ??
        BackupScheduler.defaultBackupTime;
    final minutes = BackupScheduler.parseHhMm(cur);
    final picked = await showWheelTimePicker(
      context,
      initial: TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60),
    );
    if (picked == null) return;
    await r
        .read(backupTimeSetterProvider)
        .set(BackupScheduler.formatHhMm(picked.hour * 60 + picked.minute));
  }

  /// M11：云配置损坏 banner。loadActive 解析失败会静默回退 LocalOnly
  /// （自动同步无声停摆），此处把包侧记录的错误以显式提示呈现，
  /// 引导用户重新配置云服务。
  ///
  /// 整条 banner 可点：文案写着「请重新配置云服务」，而本页并没有第二个
  /// 进入云服务配置的入口——不点就只能退出本页再去「我的 → 云服务」。
  Widget _buildConfigCorruptionBanner(BuildContext context) {
    final corruption = ref.watch(cloudConfigCorruptionProvider);
    if (corruption == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final onColor = Theme.of(context).colorScheme.onErrorContainer;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Card(
        color: Theme.of(context).colorScheme.errorContainer,
        elevation: 0,
        child: ListTile(
          leading: Icon(Icons.cloud_off, color: onColor),
          title: Text(
            l10n.cloudConfigCorruptWarning,
            style: Theme.of(context)
                .textTheme
                .bodyMedium
                ?.copyWith(color: onColor),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.cloudConfigCorruptAction,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: onColor,
                      fontWeight: FontWeight.w600,
                    ),
              ),
              Icon(Icons.chevron_right, size: 20, color: onColor),
            ],
          ),
          onTap: _openCloudServiceConfig,
          dense: true,
        ),
      ),
    );
  }

  /// 打开云服务配置页（配置损坏 / 需要重新保存凭据时的一致出口）。
  void _openCloudServiceConfig() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const CloudServicePage()),
    );
  }

  /// SEC-03：凭据明文迁移失败 banner。旧明文凭据迁移到安全存储失败时
  /// 无限期残留明文 SharedPreferences（此前仅 debugPrint），此处显式
  /// 提示用户重新保存配置以完成安全迁移。
  Widget _buildMigrationWarningBanner(BuildContext context) {
    final warning = ref.watch(cloudMigrationWarningProvider);
    if (warning == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Card(
        // 非致命（数据可用即工作），用 tertiary 容器区别于损坏的 error 红
        color: Theme.of(context).colorScheme.tertiaryContainer,
        elevation: 0,
        child: ListTile(
          leading: Icon(Icons.shield_outlined,
              color: Theme.of(context).colorScheme.onTertiaryContainer),
          title: Text(
            AppLocalizations.of(context).cloudMigrationWarning,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onTertiaryContainer,
                ),
          ),
          dense: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final authAsync = ref.watch(authServiceProvider);
    final sync = ref.watch(syncServiceProvider);
    final ledgerId = ref.watch(currentLedgerIdProvider);

    if (ledgerId == 0) {
      return Scaffold(
        backgroundColor: PiggyTokens.scaffoldBackground(context),
        extendBodyBehindAppBar: true,
        appBar: PiggyTitleBar(
          title: AppLocalizations.of(context).cloudSyncPageTitle,
          subtitle: AppLocalizations.of(context).cloudSyncPageSubtitle,
          showBack: true,
          topPadding: 8,
        ),
        body: Padding(
          padding: EdgeInsets.only(
            top: MediaQuery.of(context).padding.top + 88,
          ),
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: Text(
                    AppLocalizations.of(context).aiOcrNoLedger,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: PiggyTokens.textSecondary(context),
                        ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 头部让位量（状态栏 + 标题栏 88dp）。标题栏是叠在 body 之上的磨砂层，
    // 让位量必须写进**滚动内容的内边距**、不能整体 Padding 下移 body —— 否则
    // 列表视口从标题栏下沿开始，卡片永远滚不到磨砂层下面，模糊层下只剩一片
    // 纯背景色，逐级渐变模糊（顶部最糊 → 底部清晰）根本看不出来。
    // 口径同分析页「头部改覆盖层，列表铺满 body 支撑磨砂」。
    final headerInset = MediaQuery.of(context).padding.top + 88;
    final hasTopBanner = ref.watch(cloudConfigCorruptionProvider) != null ||
        ref.watch(cloudMigrationWarningProvider) != null;

    return Scaffold(
      backgroundColor: PiggyTokens.scaffoldBackground(context),
      extendBodyBehindAppBar: true,
      appBar: PiggyTitleBar(
        title: AppLocalizations.of(context).cloudSyncPageTitle,
        subtitle: AppLocalizations.of(context).cloudSyncPageSubtitle,
        showBack: true,
        topPadding: 8,
      ),
      body: Column(
        children: [
          // 顶部横幅本身不可滚动：无横幅时让位交给下方列表的内边距（列表
          // 视口从屏幕顶开始，卡片才能钻到磨砂层下面）；有横幅时由横幅
          // 自己让出 headerInset，否则会被标题栏盖住。
          if (hasTopBanner)
            Padding(
              padding: EdgeInsets.only(top: headerInset),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildConfigCorruptionBanner(context),
                  _buildMigrationWarningBanner(context),
                ],
              ),
            ),
          Expanded(
              child: authAsync.when(
                loading: () => DelayedSkeleton(
                  placeholder: const SizedBox.expand(),
                  child: PulseSkeleton(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        children: const [
                          SkeletonListTile(),
                          SkeletonListTile(),
                          SkeletonListTile(),
                        ],
                      ),
                    ),
                  ),
                ),
                error: (e, _) => Center(
                  child:
                      Text('${AppLocalizations.of(context).commonError}: $e'),
                ),
                data: (auth) => FutureBuilder<CloudUser?>(
                  // 走记忆化（见 _currentUserFuture）：直接写 auth.currentUser
                  // 会让每次 setState 都重建 future → 内容区闪白一帧
                  future: _currentUserFuture(auth),
                  builder: (ctx, snap) {
                    if (snap.connectionState != ConnectionState.done) {
                      return DelayedSkeleton(
                        placeholder: const SizedBox.expand(),
                        child: PulseSkeleton(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              children: const [
                                SkeletonListTile(),
                                SkeletonListTile(),
                                SkeletonListTile(),
                              ],
                            ),
                          ),
                        ),
                      );
                    }

                    final user = snap.data;
                    final cloudConfig = ref.watch(activeCloudConfigProvider);
                    // 用可空取值而非 `cloudConfig.value!`：配置读失败时 provider
                    // 处于 AsyncError 且没有历史值，`value` 为 null —— 页面
                    // build 期直接空断言会让整个内容区塌成红屏（Null check
                    // operator used on a null value），连「重新配置」提示都
                    // 被 ErrorWidget 顶掉。
                    final cloudType = cloudConfig.value?.type;
                    // 硬失败（读取异常且无历史值）：同步链路已降级 LocalOnly，
                    // 云相关入口按「不可用」呈现，避免点了才报错。
                    final configUnavailable =
                        cloudConfig.hasError && cloudType == null;
                    final isLocalMode = cloudType == CloudBackendType.local;
                    final needsLogin = cloudType == CloudBackendType.supabase;
                    // Supabase 需要登录，其他云服务（iCloud/S3/WebDAV）使用配置文件认证
                    final canUseCloud = !configUnavailable &&
                        !isLocalMode &&
                        (!needsLogin || user != null);

                    final asyncSt = ref.watch(syncStatusProvider(ledgerId));
                    final cached = ref.watch(lastSyncStatusProvider(ledgerId));
                    final st = asyncSt.asData?.value ?? cached;

                    final isFirstLoad = st == null;
                    final refreshing = asyncSt.isLoading;
                    bool inSync = false;
                    bool notLoggedIn = false;

                    // 计算同步状态显示
                    String subtitle = '';
                    IconData icon = Icons.sync_outlined;

                    // 刷新期间不回退显示缓存的旧状态（可能是过时的
                    // "已同步"），改显"同步中"，避免与启动检查的
                    // "云端有更新"提示互相矛盾
                    if (refreshing) {
                      subtitle = AppLocalizations.of(context).mineSyncChecking;
                    } else if (!isFirstLoad) {
                      switch (st.diff) {
                        case SyncDiff.notLoggedIn:
                          subtitle =
                              AppLocalizations.of(context).mineSyncNotLoggedIn;
                          icon = Icons.lock_outline;
                          notLoggedIn = true;
                          break;
                        case SyncDiff.notConfigured:
                          subtitle = AppLocalizations.of(context)
                              .mineSyncNotConfigured;
                          icon = Icons.cloud_off_outlined;
                          break;
                        case SyncDiff.noRemote:
                          subtitle =
                              AppLocalizations.of(context).mineSyncNoRemote;
                          icon = Icons.cloud_queue_outlined;
                          break;
                        case SyncDiff.inSync:
                          subtitle = AppLocalizations.of(context)
                              .mineSyncInSync(st.localCount);
                          icon = Icons.verified_outlined;
                          inSync = true;
                          break;
                        case SyncDiff.localNewer:
                          subtitle = AppLocalizations.of(context)
                              .mineSyncLocalNewer(st.localCount);
                          icon = Icons.upload_outlined;
                          break;
                        case SyncDiff.cloudNewer:
                          subtitle =
                              AppLocalizations.of(context).mineSyncCloudNewer;
                          icon = Icons.download_outlined;
                          break;
                        case SyncDiff.different:
                          // direction=unknown（两端都有本地独有改动）时启动
                          // 检查不会给候选、也不弹合并提示，只在这里显示状态。
                          // 测试观察到用户会卡在这一步（不知道下一步做什么），
                          // 故补一行**明确动作指引**，零结构改动。
                          subtitle =
                              '${AppLocalizations.of(context).mineSyncDifferent}\n'
                              '${AppLocalizations.of(context).syncDirectionUnknownHint}';
                          icon = Icons.change_circle_outlined;
                          break;
                        case SyncDiff.error:
                          String? localizedMessage;
                          if (st.message != null) {
                            switch (st.message!) {
                              case '__SYNC_NOT_CONFIGURED__':
                                localizedMessage = AppLocalizations.of(context)
                                    .syncNotConfiguredMessage;
                                break;
                              case '__SYNC_NOT_LOGGED_IN__':
                                localizedMessage = AppLocalizations.of(context)
                                    .syncNotLoggedInMessage;
                                break;
                              case '__SYNC_CLOUD_BACKUP_CORRUPTED__':
                                localizedMessage = AppLocalizations.of(context)
                                    .syncCloudBackupCorruptedMessage;
                                break;
                              case '__SYNC_NO_CLOUD_BACKUP__':
                                localizedMessage = AppLocalizations.of(context)
                                    .syncNoCloudBackupMessage;
                                break;
                              case '__SYNC_ACCESS_DENIED__':
                                localizedMessage = AppLocalizations.of(context)
                                    .syncAccessDeniedMessage;
                                break;
                              case 'salt_mismatch_need_password':
                                localizedMessage = AppLocalizations.of(context)
                                    .saltMismatchNeedPasswordHint;
                                break;
                              case 'cloud_encrypted_locally_disabled':
                                localizedMessage = AppLocalizations.of(context)
                                    .cloudEncryptedLocallyDisabledHint;
                                break;
                              default:
                                localizedMessage = st.message;
                            }
                          }
                          subtitle = localizedMessage ??
                              AppLocalizations.of(context).mineSyncError;
                          icon = Icons.error_outline;
                          break;
                      }
                      // P3：本轮合并存在「未勾选的云端删除」→ 在状态行下追加
                      // 明确标记。SYNC-05 默认不勾选是防误删设计，但此前只有
                      // 合并结束的一行汇总文案提到，用户极易忽略。
                      final pendingDeletes =
                          ref.watch(pendingCloudDeletedProvider)[ledgerId];
                      if (pendingDeletes != null && pendingDeletes > 0) {
                        final mark = AppLocalizations.of(context)
                            .syncPendingCloudDeletesMark(pendingDeletes);
                        subtitle = subtitle.isEmpty ? mark : '$subtitle\n$mark';
                        icon = Icons.delete_sweep_outlined;
                      }
                    }

                    return RefreshIndicator(
                        onRefresh: _onRefresh,
                        child: ListView(
                          // 无横幅时由列表自己让出标题栏高度：视口从屏幕顶
                          // 开始，卡片能滚到磨砂层下方（有横幅时横幅已让位）。
                          padding: EdgeInsets.fromLTRB(
                            16,
                            (hasTopBanner ? 0 : headerInset) + 16,
                            16,
                            16,
                          ),
                          children: [
                            // 提示文案
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: Text(
                                AppLocalizations.of(context).cloudSyncHint,
                                style: PiggyTextTokens.label(context).copyWith(
                                    color: PiggyTokens.textTertiary(context)),
                              ),
                            ),
                            // 同步操作 Section
                            SectionCard(
                              margin: EdgeInsets.zero,
                              borderColor: ref.watch(primaryColorProvider),
                              child: Column(
                                children: [
                                  // 同步状态
                                  AppListTile(
                                    leading: icon,
                                    title: AppLocalizations.of(context)
                                        .mineSyncTitle,
                                    subtitle: isFirstLoad ? null : subtitle,
                                    enabled: canUseCloud &&
                                        !isFirstLoad &&
                                        !refreshing &&
                                        !uploadBusy &&
                                        !downloadBusy &&
                                        !fullUploadBusy &&
                                        !fullDownloadBusy,
                                    trailing: (canUseCloud &&
                                            (isFirstLoad ||
                                                refreshing ||
                                                uploadBusy ||
                                                downloadBusy))
                                        ? PiggySpinner(
                                            size: 20,
                                            color: PiggyTokens.primary(context))
                                        : null,
                                    onTap: (isFirstLoad ||
                                            !canUseCloud ||
                                            refreshing ||
                                            uploadBusy ||
                                            downloadBusy)
                                        ? null
                                        : () async {
                                            if (!context.mounted) return;
                                            // 加密哨兵：触发密码重输/开启加密流程而非显示详情
                                            // - salt_mismatch_need_password：已开启加密但 salt 不匹配
                                            // - cloud_encrypted_locally_disabled：从未开启加密/reset 后无密钥（BUG-2）
                                            if (st.message ==
                                                    'salt_mismatch_need_password' ||
                                                st.message ==
                                                    'cloud_encrypted_locally_disabled') {
                                              await _handleEncryptionRecovery(
                                                ledgerId: ledgerId,
                                              );
                                              return;
                                            }
                                            final lines = <String>[
                                              AppLocalizations.of(context)
                                                  .mineSyncLocalRecords(
                                                      st.localCount),
                                              if (st.cloudCount != null)
                                                AppLocalizations.of(context)
                                                    .mineSyncCloudRecords(
                                                        st.cloudCount!),
                                              if (st.cloudExportedAt != null)
                                                AppLocalizations.of(context)
                                                    .mineSyncCloudLatest(DateFormat(
                                                            'yyyy-MM-dd HH:mm:ss')
                                                        .format(st
                                                            .cloudExportedAt!
                                                            .toLocal())),
                                              AppLocalizations.of(context)
                                                  .mineSyncLocalFingerprint(
                                                      st.localFingerprint),
                                              if (st.cloudFingerprint != null)
                                                AppLocalizations.of(context)
                                                    .mineSyncCloudFingerprint(
                                                        st.cloudFingerprint!),
                                              if (st.message != null)
                                                () {
                                                  String localizedMessage =
                                                      st.message!;
                                                  switch (st.message!) {
                                                    case '__SYNC_NOT_CONFIGURED__':
                                                      localizedMessage =
                                                          AppLocalizations.of(
                                                                  context)
                                                              .syncNotConfiguredMessage;
                                                      break;
                                                    case '__SYNC_NOT_LOGGED_IN__':
                                                      localizedMessage =
                                                          AppLocalizations.of(
                                                                  context)
                                                              .syncNotLoggedInMessage;
                                                      break;
                                                    case '__SYNC_CLOUD_BACKUP_CORRUPTED__':
                                                      localizedMessage =
                                                          AppLocalizations.of(
                                                                  context)
                                                              .syncCloudBackupCorruptedMessage;
                                                      break;
                                                    case '__SYNC_NO_CLOUD_BACKUP__':
                                                      localizedMessage =
                                                          AppLocalizations.of(
                                                                  context)
                                                              .syncNoCloudBackupMessage;
                                                      break;
                                                    case '__SYNC_ACCESS_DENIED__':
                                                      localizedMessage =
                                                          AppLocalizations.of(
                                                                  context)
                                                              .syncAccessDeniedMessage;
                                                      break;
                                                  }
                                                  return AppLocalizations.of(
                                                          context)
                                                      .mineSyncMessage(
                                                          localizedMessage);
                                                }(),
                                            ];
                                            await AppDialog.info(context,
                                                title:
                                                    AppLocalizations.of(context)
                                                        .mineSyncDetailTitle,
                                                message: lines.join('\n'));
                                          },
                                  ),
                                  // ===== 上传/下载按钮 =====
                                  PiggyTokens.cardDivider(context),
                                  // 上传
                                  AppListTile(
                                    leading: Icons.cloud_upload_outlined,
                                    title: AppLocalizations.of(context)
                                        .mineUploadTitle,
                                    subtitle: isFirstLoad
                                        ? null
                                        : !canUseCloud
                                            ? AppLocalizations.of(context)
                                                .mineUploadNeedCloudService
                                            : notLoggedIn
                                                ? AppLocalizations.of(context)
                                                    .mineUploadNeedLogin
                                                : uploadBusy
                                                    ? AppLocalizations.of(
                                                            context)
                                                        .mineUploadInProgress
                                                    : (refreshing
                                                        ? AppLocalizations.of(
                                                                context)
                                                            .mineUploadRefreshing
                                                        : (inSync
                                                            ? AppLocalizations
                                                                    .of(context)
                                                                .mineUploadSynced
                                                            : null)),
                                    enabled: canUseCloud &&
                                        !inSync &&
                                        !notLoggedIn &&
                                        !uploadBusy &&
                                        !downloadBusy &&
                                        !fullUploadBusy &&
                                        !fullDownloadBusy &&
                                        !isFirstLoad &&
                                        !refreshing,
                                    trailing: (uploadBusy ||
                                            refreshing ||
                                            (isFirstLoad && canUseCloud))
                                        ? PiggySpinner(
                                            size: 20,
                                            color: PiggyTokens.primary(context))
                                        : null,
                                    onTap: () async {
                                      setState(() => uploadBusy = true);
                                      final l10n = AppLocalizations.of(context);

                                      // 全量上传语义：上传所有本地账本，
                                      // 而非仅当前账本（首次同步需把全部
                                      // 数据推上云，与帮助文案承诺一致）
                                      final ledgers = await ref
                                          .read(repositoryProvider)
                                          .getAllLedgers();
                                      if (!context.mounted) return;
                                      final uploadingIds =
                                          ref.read(uploadingLedgerIdsProvider);
                                      // 标记全部账本为上传中，
                                      // 供账本卡片显示上传状态
                                      ref
                                          .read(uploadingLedgerIdsProvider
                                              .notifier)
                                          .state = {
                                        ...uploadingIds,
                                        ...ledgers.map((l) => l.id),
                                      };

                                      // 进度用 ValueNotifier 驱动（模式同
                                      // 账本管理页 _handleBatchUpload），
                                      // 避免捕获 StatefulBuilder 的 setState
                                      final progress = ValueNotifier<int>(0);
                                      // 弹窗是否已弹出：异常路径下只有弹窗
                                      // 在台前才需要 pop，否则会误关别的路由
                                      var dialogOpen = false;

                                      try {
                                        // 强制阻塞弹窗：上传期间禁止一切
                                        // 页面操作，防止中途切账本/触发
                                        // 并发同步与上传互相踩写
                                        final dialogFuture = showDialog<void>(
                                          context: context,
                                          barrierDismissible: false,
                                          builder: (dctx) => PopScope(
                                            canPop: false,
                                            child: AppDialogShell(
                                              title:
                                                  Text(l10n.ledgersUploadAll),
                                              content: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  PiggySpinner(
                                                      size: 36,
                                                      color:
                                                          PiggyTokens.primary(
                                                              context)),
                                                  const SizedBox(height: 16),
                                                  ValueListenableBuilder<int>(
                                                    valueListenable: progress,
                                                    builder: (_, done, __) =>
                                                        Text(
                                                      l10n.ledgersUploadingProgress(
                                                          done, ledgers.length),
                                                      textAlign:
                                                          TextAlign.center,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        );
                                        dialogOpen = true;

                                        // 串行逐账本上传：单个失败不中断
                                        // 整批（语义对齐 uploadAllLedgers）
                                        var success = 0;
                                        var failed = 0;
                                        // M7：因云端更新被拦截跳过的账本数
                                        var conflicts = 0;
                                        // P1-4 softFail 可见化：
                                        // 已上云但未确认收敛的账本数
                                        var unverified = 0;
                                        for (final ledger in ledgers) {
                                          try {
                                            final r =
                                                await sync.uploadCurrentLedger(
                                                    ledgerId: ledger.id);
                                            success++;
                                            if (!r.verified) unverified++;
                                          } on CloudConflictException {
                                            conflicts++;
                                          } catch (e) {
                                            failed++;
                                          }
                                          progress.value++;
                                        }

                                        // 关闭进度弹窗（成败皆关）
                                        if (context.mounted && dialogOpen) {
                                          Navigator.of(context,
                                                  rootNavigator: true)
                                              .pop();
                                          dialogOpen = false;
                                        }
                                        await dialogFuture;
                                        if (!context.mounted) return;

                                        // 刷新账本列表与全部账本同步状态
                                        ref
                                            .read(ledgerListRefreshProvider
                                                .notifier)
                                            .state++;
                                        ref
                                            .read(syncStatusRefreshProvider
                                                .notifier)
                                            .state++;

                                        await AppDialog.info(context,
                                            title: AppLocalizations.of(context)
                                                .mineUploadSuccess,
                                            message: conflicts > 0
                                                ? AppLocalizations.of(context)
                                                    .ledgersUploadAllConflictSkipped(
                                                        success, conflicts)
                                                : failed == 0 && unverified > 0
                                                    ? AppLocalizations.of(
                                                            context)
                                                        .mineUploadUnverifiedMessage
                                                    : failed == 0
                                                        ? AppLocalizations.of(
                                                                context)
                                                            .mineUploadSuccessMessage
                                                        : AppLocalizations.of(
                                                                context)
                                                            .ledgersUploadAllResult(
                                                                success,
                                                                failed));
                                      } catch (e) {
                                        // 异常路径也必须关掉进度弹窗，
                                        // 否则它会永久挡住页面
                                        if (context.mounted && dialogOpen) {
                                          Navigator.of(context,
                                                  rootNavigator: true)
                                              .pop();
                                          dialogOpen = false;
                                        }
                                        if (!context.mounted) return;
                                        await AppDialog.info(context,
                                            title: AppLocalizations.of(context)
                                                .commonFailed,
                                            message: '$e');
                                      } finally {
                                        if (mounted) {
                                          setState(() => uploadBusy = false);
                                        }
                                        // 移除本批账本的上传中标记
                                        final ids = ref
                                            .read(uploadingLedgerIdsProvider);
                                        ref
                                                .read(uploadingLedgerIdsProvider
                                                    .notifier)
                                                .state =
                                            ids
                                                .where((id) => !ledgers
                                                    .any((l) => l.id == id))
                                                .toSet();
                                        progress.dispose();
                                      }
                                    },
                                  ),
                                  PiggyTokens.cardDivider(context),
                                  // 下载
                                  AppListTile(
                                    leading: Icons.cloud_download_outlined,
                                    title: AppLocalizations.of(context)
                                        .mineDownloadTitle,
                                    subtitle: isFirstLoad
                                        ? null
                                        : !canUseCloud
                                            ? AppLocalizations.of(context)
                                                .mineDownloadNeedCloudService
                                            : notLoggedIn
                                                ? AppLocalizations.of(context)
                                                    .mineUploadNeedLogin
                                                : (refreshing
                                                    ? AppLocalizations.of(
                                                            context)
                                                        .mineUploadRefreshing
                                                    : (inSync
                                                        ? AppLocalizations.of(
                                                                context)
                                                            .mineUploadSynced
                                                        : null)),
                                    enabled: canUseCloud &&
                                        !inSync &&
                                        !notLoggedIn &&
                                        !downloadBusy &&
                                        !isFirstLoad &&
                                        !refreshing &&
                                        !uploadBusy &&
                                        !fullUploadBusy &&
                                        !fullDownloadBusy,
                                    trailing: (downloadBusy ||
                                            refreshing ||
                                            (isFirstLoad && canUseCloud))
                                        ? PiggySpinner(
                                            size: 20,
                                            color: PiggyTokens.primary(context))
                                        : null,
                                    onTap: () async {
                                      setState(() => downloadBusy = true);
                                      final l10n = AppLocalizations.of(context);
                                      // 强制阻塞弹窗：整个下载同步期间
                                      //（含逐账本网络调用）禁止底层页面操作，
                                      // 防止中途切账本/触发并发上传互相踩写；
                                      // 确认/diff 预览等交互弹窗叠在其上
                                      // 仍可正常操作
                                      final block = showBlockingProgressDialog(
                                        context,
                                        title: l10n.syncBlockingDownloadTitle,
                                        initialStatus:
                                            l10n.syncBlockingCheckCloud,
                                      );
                                      var totalInserted = 0;
                                      var aborted = false;
                                      // S1 守卫命中（S1 静默跳过回传的账本数）
                                      // —— 必须记下来在结果弹窗里告知，否则
                                      // 用户只看到"已应用 N 项"，不知道那些
                                      // 没勾的删除本轮没生效。
                                      var skippedPublishCount = 0;
                                      Object? error;
                                      try {
                                        // 尝试使用 diff 预览模式
                                        final syncManager =
                                            sync is TransactionsSyncManager
                                                ? sync
                                                : null;

                                        if (syncManager != null) {
                                          // 1) 云端账本发现：新设备上云端有、
                                          // 本地没有对应账本行的文件，不先导入
                                          // 的话逐账本合并永远覆盖不到它们
                                          //（语义对齐启动检查的发现流程；
                                          //  弹窗文案也走同一拼装方法，
                                          //  含同名多槽位警示——两个入口
                                          //  行为一致，此处不再静默放行）
                                          try {
                                            final metas = await syncManager
                                                .discoverRemoteLedgers();
                                            if (metas.isNotEmpty &&
                                                context.mounted) {
                                              final confirmed =
                                                  await AppDialog.confirm<bool>(
                                                        context,
                                                        title: l10n
                                                            .startupSyncNewLedgersTitle,
                                                        message: StartupSyncChecker
                                                            .newLedgersDialogMessage(
                                                                l10n, metas,
                                                                backend:
                                                                    _backendIdentitySummary(
                                                                        ref,
                                                                        l10n)),
                                                        okLabel: l10n
                                                            .startupSyncNewLedgersOk,
                                                        cancelLabel: l10n
                                                            .startupSyncNewLedgersCancel,
                                                      ) ??
                                                      false;
                                              if (confirmed) {
                                                for (final meta in metas) {
                                                  try {
                                                    await syncManager
                                                        .importRemoteLedger(
                                                            meta);
                                                  } catch (_) {
                                                    // 单个账本导入失败不中断其余账本
                                                  }
                                                }
                                              }
                                            }
                                          } catch (_) {
                                            // 发现失败降级：
                                            // 不影响本地账本的逐账本合并
                                          }

                                          // 2) 遍历所有本地账本逐个预览合并
                                          //（新导入账本与云端一致，preview
                                          // 为空会自动跳过）
                                          final ledgers = await ref
                                              .read(repositoryProvider)
                                              .getAllLedgers();
                                          // 加密恢复只尝试一次：salt 问题是
                                          // 全局的，激活失败后继续逐账本走
                                          // 只会重复弹同样的错误
                                          var recoveryAttempted = false;

                                          var ledgerIndex = 0;
                                          // 两阶段（sync_convergence_fix）：
                                          // 先逐账本合并，全部完成后统一回传。
                                          // 账户/分类/标签是用户全局数据，
                                          // 交错「合并→回传」会让先回传账本
                                          // 的云端快照被后续合并引入的全局
                                          // 数据失效，指纹一轮无法收敛
                                          final mergedLedgerIds = <int>[];
                                          // S1 守卫（手动入口版）：用户未勾选
                                          // 的云端删除（交易行 / 账户·分类·
                                          // 标签·预算·周期规则·汇率覆盖等实体）
                                          // 本轮不生效，若照常 force 回传会把
                                          // 残留推回云端 → 删除被"复活"并传播
                                          // 到所有设备。与启动检查同判据。
                                          final skipPublishLedgerIds = <int>{};
                                          for (final ledger in ledgers) {
                                            ledgerIndex++;
                                            block.status.value =
                                                l10n.syncBlockingDownloadLedger(
                                                    ledgerIndex,
                                                    ledgers.length);
                                            try {
                                              // 指纹已一致的账本直接跳过:
                                              // 数据无变化时免去逐账本全量
                                              // JSON 下载(下载慢的主因),
                                              // 状态检查(HEAD 级)代价远低
                                              // 于全量下载+diff
                                              final st =
                                                  await syncManager.getStatus(
                                                      ledgerId: ledger.id);
                                              if (st.diff == SyncDiff.inSync) {
                                                continue;
                                              }
                                              final previewResult =
                                                  await syncManager
                                                      .downloadAndPreview(
                                                ledgerId: ledger.id,
                                              );

                                              if (!context.mounted) return;
                                              // 云端无数据，跳过
                                              if (previewResult == null) {
                                                continue;
                                              }

                                              if (previewResult.preview !=
                                                  null) {
                                                // v6+ 格式，diff 预览
                                                final preview =
                                                    previewResult.preview!;
                                                if (preview.isEmpty) {
                                                  // 交易无 diff 时仍要合并
                                                  // 云端账户/分类/标签元数据:
                                                  // 纯账户变更场景下这是账户
                                                  // 落地的唯一入口(静默合并,
                                                  // 不弹框——元数据 upsert
                                                  // 无破坏性,无需用户确认)
                                                  block.status.value =
                                                      l10n.syncBlockingApplying;
                                                  await syncManager
                                                      .applyPreviewChanges(
                                                    ledgerId: ledger.id,
                                                    selectedChanges: const [],
                                                    importData: previewResult
                                                        .importData,
                                                  );
                                                  // merge-then-publish:
                                                  // 只记录待回传,循环结束
                                                  // 后统一上传收敛云端指纹
                                                  mergedLedgerIds
                                                      .add(ledger.id);
                                                  continue;
                                                }
                                                final selected =
                                                    await showSyncPreviewDialog(
                                                  context,
                                                  preview: preview,
                                                  primaryColor: ref.read(
                                                      primaryColorProvider),
                                                );

                                                if (selected == null ||
                                                    selected.isEmpty) {
                                                  continue;
                                                }
                                                block.status.value =
                                                    l10n.syncBlockingApplying;
                                                final result = await syncManager
                                                    .applyPreviewChanges(
                                                  ledgerId: ledger.id,
                                                  selectedChanges: selected,
                                                  importData:
                                                      previewResult.importData,
                                                );
                                                totalInserted +=
                                                    result.totalCount;
                                                // 回传守卫：未勾选的删除/新增，
                                                // 以及勾了但未应用的实体删除，
                                                // 都不能被 force 回传反转。
                                                if (StartupSyncChecker
                                                    .shouldSkipMergePublish(
                                                  previewExists: true,
                                                  unselectedDeletedCount:
                                                      StartupSyncChecker
                                                          .unselectedDeletedCount(
                                                    preview,
                                                  ),
                                                  unselectedAddedCount:
                                                      StartupSyncChecker
                                                          .unselectedAddedCount(
                                                    preview,
                                                  ),
                                                  unappliedEntityDeleteCount:
                                                      result
                                                          .unappliedEntityDeleteCount,
                                                )) {
                                                  skipPublishLedgerIds
                                                      .add(ledger.id);
                                                }
                                                // merge-then-publish:
                                                // 交易合并同样只记录待回传
                                                mergedLedgerIds.add(ledger.id);
                                              } else {
                                                // 旧格式（v5 及以下），
                                                // 全量替换（逐账本确认）
                                                final confirmed =
                                                    await AppDialog.confirm<
                                                            bool>(
                                                          context,
                                                          title: l10n
                                                              .syncPreviewOldFormat,
                                                          message: l10n
                                                              .syncPreviewOldFormatMessage,
                                                        ) ??
                                                        false;

                                                if (confirmed &&
                                                    context.mounted) {
                                                  final res = await sync
                                                      .downloadAndRestoreToCurrentLedger(
                                                          ledgerId: ledger.id);
                                                  totalInserted += res.inserted;
                                                  // 全量替换同样是合并,
                                                  // 需要回传收敛指纹
                                                  mergedLedgerIds
                                                      .add(ledger.id);
                                                }
                                              }
                                            } on SaltMismatchException {
                                              // salt 不匹配：弹密码对话框引导
                                              // 用户重新输入密码，激活成功后
                                              // 可再次点击下载重试当前账本
                                              if (recoveryAttempted) {
                                                aborted = true;
                                                break;
                                              }
                                              recoveryAttempted = true;
                                              if (context.mounted) {
                                                await _handleEncryptionRecovery(
                                                  ledgerId: ledger.id,
                                                );
                                              }
                                            } on CloudEncryptedLocallyDisabledException {
                                              // BUG-2 残留：云端为密文但本地
                                              // 未开启加密，同样走密钥恢复流程
                                              if (recoveryAttempted) {
                                                aborted = true;
                                                break;
                                              }
                                              recoveryAttempted = true;
                                              if (context.mounted) {
                                                await _handleEncryptionRecovery(
                                                  ledgerId: ledger.id,
                                                );
                                              }
                                            } catch (_) {
                                              // 单个账本失败不中断其余账本
                                            }
                                          }

                                          // ---------- 阶段 2：统一回传 ----------
                                          // 此时用户全局数据已是最终态，
                                          // 每个回传快照包含同一份全局数据，
                                          // 云端指纹一轮收敛；只合并不回传
                                          // 时下次启动仍会判 cloudNewer
                                          // 反复弹「云端有更新」
                                          for (final ledgerId
                                              in mergedLedgerIds) {
                                            if (skipPublishLedgerIds
                                                .contains(ledgerId)) {
                                              // S1 守卫：本轮存在用户未勾选
                                              // 的云端删除，跳过回传以防删除
                                              // 复活（下次同步会再次提示）
                                              skippedPublishCount++;
                                              continue;
                                            }
                                            block.status.value =
                                                l10n.syncBlockingApplying;
                                            try {
                                              // M7：一键应用是「以云端为准
                                              // 合并后回传」，用户已确认合并，
                                              // force 跳过冲突拦截以免打断
                                              // 指纹收敛循环
                                              await syncManager
                                                  .uploadCurrentLedger(
                                                ledgerId: ledgerId,
                                                force: true,
                                              );
                                            } catch (_) {
                                              // 回传失败不中断其余账本:
                                              // 下次启动会再次提醒,可重试
                                            }
                                          }
                                        } else {
                                          // 非 TransactionsSyncManager：
                                          // 遍历所有账本走全量恢复
                                          final ledgers = await ref
                                              .read(repositoryProvider)
                                              .getAllLedgers();
                                          var inserted = 0;
                                          var ledgerIndex = 0;
                                          for (final ledger in ledgers) {
                                            ledgerIndex++;
                                            block.status.value =
                                                l10n.syncBlockingDownloadLedger(
                                                    ledgerIndex,
                                                    ledgers.length);
                                            try {
                                              final res = await sync
                                                  .downloadAndRestoreToCurrentLedger(
                                                      ledgerId: ledger.id);
                                              inserted += res.inserted;
                                            } catch (_) {
                                              // 单个账本失败不中断其余账本
                                            }
                                          }
                                          totalInserted = inserted;
                                        }
                                      } catch (e) {
                                        error = e;
                                        logger.warning(
                                            'CloudSyncPage', '云端下载失败: $e');
                                      } finally {
                                        // 先关阻塞弹窗再展示结果：
                                        // 错误/结果弹窗若在阻塞弹窗存活时
                                        // 弹出且未被 await 完，close() 的
                                        // pop 会误关顶层弹窗
                                        await block.close();
                                        if (mounted) {
                                          setState(() => downloadBusy = false);
                                        }
                                      }

                                      if (!mounted) return;
                                      // 刷新列表与全部账本同步状态
                                      PostProcessor.runAfterDownload(ref);
                                      ref
                                          .read(ledgerListRefreshProvider
                                              .notifier)
                                          .state++;
                                      ref
                                          .read(syncStatusRefreshProvider
                                              .notifier)
                                          .state++;
                                      if (!context.mounted) return;

                                      if (error != null) {
                                        // 走统一分类文案；原始异常已写日志，
                                        // 不再把英文异常串直接怼到用户脸上
                                        final l10n =
                                            AppLocalizations.of(context);
                                        await AppDialog.error(context,
                                            title: l10n.commonFailed,
                                            message:
                                                _syncErrorMessage(l10n, error));
                                      } else if (aborted) {
                                        // 密钥激活未成功：明确告知同步
                                        // 未恢复，避免用户误以为已完成
                                        await AppDialog.error(context,
                                            title: l10n.commonFailed,
                                            message: l10n
                                                .startupSyncRecoveryFailedHint);
                                      } else {
                                        await AppDialog.info(
                                          context,
                                          title: l10n.mineDownloadComplete,
                                          message: skippedPublishCount > 0
                                              ? '${l10n.mineDownloadResult(totalInserted)}\n\n${l10n.syncSkippedPublishUnappliedChange(skippedPublishCount)}'
                                              : l10n.mineDownloadResult(
                                                  totalInserted),
                                        );
                                      }
                                    },
                                  ),
                                  // 登录/登出 (仅 Supabase 需要，其他云服务使用配置文件认证)
                                  if (needsLogin)
                                    Consumer(builder: (ctx, r, _) {
                                      final userNow = user;
                                      final currentType = r
                                          .watch(activeCloudConfigProvider)
                                          .value
                                          ?.type;

                                      // 根据云服务类型显示不同的用户信息
                                      String getUserDisplayName() {
                                        if (userNow == null) {
                                          return AppLocalizations.of(context)
                                              .mineLoginTitle;
                                        }

                                        if (currentType ==
                                            CloudBackendType.webdav) {
                                          // WebDAV: 显示用户名（去掉 @webdav 后缀）
                                          return userNow.id;
                                        } else {
                                          // Supabase: 显示邮箱
                                          return userNow.email ??
                                              AppLocalizations.of(context)
                                                  .mineLoggedInEmail;
                                        }
                                      }

                                      return Column(
                                        children: [
                                          PiggyTokens.cardDivider(context),
                                          AppListTile(
                                            leading: userNow == null
                                                ? Icons.login
                                                : Icons.verified_user_outlined,
                                            title: getUserDisplayName(),
                                            subtitle: userNow == null
                                                ? AppLocalizations.of(context)
                                                    .mineLoginSubtitle
                                                : AppLocalizations.of(context)
                                                    .mineLogoutSubtitle,
                                            onTap: () async {
                                              // 提前缓存 l10n，避免 async gap 后 context 失效
                                              final l10n =
                                                  AppLocalizations.of(context);
                                              if (userNow == null) {
                                                await Navigator.of(context)
                                                    .push(MaterialPageRoute(
                                                        builder: (_) =>
                                                            const LoginPage()));
                                                if (!mounted) return;
                                                // 作废用户 Future 记忆化，
                                                // 让登录行立即反映新会话
                                                setState(
                                                    _invalidateCurrentUserFuture);
                                                ref
                                                    .read(
                                                        syncStatusRefreshProvider
                                                            .notifier)
                                                    .state++;
                                                ref
                                                    .read(statsRefreshProvider
                                                        .notifier)
                                                    .state++;
                                              } else {
                                                final confirmed =
                                                    await AppDialog.confirm<
                                                            bool>(
                                                          context,
                                                          title: l10n
                                                              .mineLogoutConfirmTitle,
                                                          message: l10n
                                                              .mineLogoutConfirmMessage,
                                                          okLabel: l10n
                                                              .mineLogoutButton,
                                                          cancelLabel:
                                                              l10n.commonCancel,
                                                        ) ??
                                                        false;

                                                if (confirmed) {
                                                  try {
                                                    final authService =
                                                        await ref.read(
                                                            authServiceProvider
                                                                .future);
                                                    await authService.signOut();

                                                    // 刷新认证服务和同步服务以触发状态更新
                                                    if (!mounted) return;
                                                    ref.invalidate(
                                                        authServiceProvider);
                                                    ref.invalidate(
                                                        syncServiceProvider);

                                                    ref
                                                        .read(
                                                            syncStatusRefreshProvider
                                                                .notifier)
                                                        .state++;
                                                    ref
                                                        .read(
                                                            statsRefreshProvider
                                                                .notifier)
                                                        .state++;
                                                  } catch (e) {
                                                    // context 为 build 参数,需与 State.mounted 一并校验
                                                    if (!mounted ||
                                                        !context.mounted) {
                                                      return;
                                                    }
                                                    await AppDialog.error(
                                                      context,
                                                      title: l10n.commonFailed,
                                                      message: '$e',
                                                    );
                                                  }
                                                }
                                              }
                                            },
                                          ),
                                        ],
                                      );
                                    }),
                                  // 自动同步
                                  if (!isLocalMode)
                                    Consumer(builder: (ctx, r, _) {
                                      final autoSync =
                                          r.watch(autoSyncValueProvider);
                                      final setter =
                                          r.read(autoSyncSetterProvider);
                                      final value =
                                          autoSync.asData?.value ?? false;
                                      final can = canUseCloud;

                                      return Column(
                                        children: [
                                          PiggyTokens.cardDivider(context),
                                          PiggySwitchListTile(
                                            title: Text(
                                                AppLocalizations.of(context)
                                                    .mineAutoSyncTitle),
                                            subtitle: can
                                                ? Text(
                                                    AppLocalizations.of(context)
                                                        .mineAutoSyncSubtitle)
                                                // 配置读取失败时不能说「需登录」——
                                                // 用户真正要做的是去重新配置云服务
                                                : Text(configUnavailable
                                                    ? AppLocalizations.of(
                                                            context)
                                                        .mineSyncNotConfigured
                                                    : AppLocalizations.of(
                                                            context)
                                                        .mineAutoSyncNeedLogin),
                                            value: can ? value : false,
                                            onChanged: can
                                                ? (v) async {
                                                    await setter.set(v);
                                                  }
                                                : null,
                                          ),
                                        ],
                                      );
                                    }),
                                ],
                              ),
                            ),
                            // 全量覆盖同步
                            if (canUseCloud)
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: SectionCard(
                                  margin: EdgeInsets.zero,
                                  borderColor: ref.watch(primaryColorProvider),
                                  child: Column(
                                    children: [
                                      // 全量上传
                                      AppListTile(
                                        leading: Icons.cloud_upload,
                                        title: AppLocalizations.of(context)
                                            .fullUploadTitle,
                                        subtitle: AppLocalizations.of(context)
                                            .fullUploadSubtitle,
                                        enabled: !uploadBusy &&
                                            !downloadBusy &&
                                            !fullUploadBusy &&
                                            !fullDownloadBusy &&
                                            !backupBusy &&
                                            !restoreBusy &&
                                            !isFirstLoad &&
                                            !refreshing,
                                        trailing: fullUploadBusy
                                            ? PiggySpinner(
                                                size: 20,
                                                color: PiggyTokens.primary(
                                                    context))
                                            : null,
                                        onTap: () =>
                                            _handleFullUpload(context, sync),
                                      ),
                                      PiggyTokens.cardDivider(context),
                                      // 全量下载
                                      AppListTile(
                                        leading: Icons.cloud_download,
                                        title: AppLocalizations.of(context)
                                            .fullDownloadTitle,
                                        subtitle: AppLocalizations.of(context)
                                            .fullDownloadSubtitle,
                                        enabled: !uploadBusy &&
                                            !downloadBusy &&
                                            !fullUploadBusy &&
                                            !fullDownloadBusy &&
                                            !backupBusy &&
                                            !restoreBusy &&
                                            !isFirstLoad &&
                                            !refreshing,
                                        trailing: fullDownloadBusy
                                            ? PiggySpinner(
                                                size: 20,
                                                color: PiggyTokens.primary(
                                                    context))
                                            : null,
                                        onTap: () =>
                                            _handleFullDownload(context, sync),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            // 云端备份卡片
                            if (canUseCloud)
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: SectionCard(
                                  margin: EdgeInsets.zero,
                                  borderColor: ref.watch(primaryColorProvider),
                                  child: Column(
                                    children: [
                                      // 未开启端到端加密时置为禁用外观（半透明），
                                      // 但仍可点按 → 弹拦截并引导去开启加密
                                      // （安全加固：禁止创建明文云备份）。
                                      Consumer(builder: (ctx, r, _) {
                                        final encAsync = r.watch(
                                            encryptionEnabledProvider);
                                        final dimmed =
                                            encAsync.value == false;
                                        return Opacity(
                                          opacity: dimmed ? 0.5 : 1,
                                          child: AppListTile(
                                            leading: Icons.backup_outlined,
                                            title: AppLocalizations.of(context)
                                                .backupNowTitle,
                                            subtitle:
                                                AppLocalizations.of(context)
                                                    .backupNowSubtitle,
                                            enabled: !uploadBusy &&
                                                !downloadBusy &&
                                                !fullUploadBusy &&
                                                !fullDownloadBusy &&
                                                !backupBusy &&
                                                !restoreBusy &&
                                                !isFirstLoad &&
                                                !refreshing,
                                            trailing: backupBusy
                                                ? PiggySpinner(
                                                    size: 20,
                                                    color: PiggyTokens.primary(
                                                        context))
                                                : null,
                                            onTap: () =>
                                                _handleBackupNow(context),
                                          ),
                                        );
                                      }),
                                      PiggyTokens.cardDivider(context),
                                      AppListTile(
                                        leading: Icons.restore,
                                        title: AppLocalizations.of(context)
                                            .restoreFromBackupTitle,
                                        subtitle: AppLocalizations.of(context)
                                            .restoreFromBackupSubtitle,
                                        enabled: !uploadBusy &&
                                            !downloadBusy &&
                                            !fullUploadBusy &&
                                            !fullDownloadBusy &&
                                            !backupBusy &&
                                            !restoreBusy &&
                                            !isFirstLoad &&
                                            !refreshing,
                                        trailing: restoreBusy
                                            ? PiggySpinner(
                                                size: 20,
                                                color: PiggyTokens.primary(
                                                    context))
                                            : null,
                                        onTap: () =>
                                            _handleRestoreFromBackup(context),
                                      ),
                                      PiggyTokens.cardDivider(context),
                                      // 定时备份开关 + 时间 + 最近状态
                                      Consumer(builder: (ctx, r, _) {
                                        final auto = r
                                                .watch(
                                                    backupAutoEnabledProvider)
                                                .asData
                                                ?.value ??
                                            false;
                                        final time = r
                                                .watch(backupTimeProvider)
                                                .asData
                                                ?.value ??
                                            BackupScheduler.defaultBackupTime;
                                        final last = r
                                            .watch(lastBackupInfoProvider)
                                            .asData
                                            ?.value;
                                        return Column(
                                          children: [
                                            PiggySwitchListTile(
                                              title: Text(
                                                  AppLocalizations.of(context)
                                                      .backupAutoTitle),
                                              subtitle: Text(
                                                  AppLocalizations.of(context)
                                                      .backupAutoSubtitle),
                                              value: auto,
                                              onChanged: (v) => r
                                                  .read(
                                                      backupAutoSetterProvider)
                                                  .set(v),
                                            ),
                                            if (auto) ...[
                                              PiggyTokens.cardDivider(context),
                                              AppListTile(
                                                leading: Icons.schedule,
                                                title:
                                                    AppLocalizations.of(context)
                                                        .backupTimeTitle,
                                                subtitle: time,
                                                enabled:
                                                    !backupBusy && !restoreBusy,
                                                onTap: () =>
                                                    _pickBackupTime(context, r),
                                              ),
                                            ],
                                            Padding(
                                              padding:
                                                  const EdgeInsets.fromLTRB(
                                                      16, 8, 16, 12),
                                              child: Align(
                                                alignment: Alignment.centerLeft,
                                                child: Text(
                                                  // last == null 表示**从未备份**
                                                  // （backup_last_date 从未写入）。此前
                                                  // 会渲染成「最近备份：- · 失败」，把
                                                  // 「还没有记录」误报为「备份失败」——
                                                  // 2026-09-26 排查时确认两台设备分别是
                                                  // 这两种状态，属纯展示口径问题。
                                                  last == null
                                                      ? AppLocalizations.of(
                                                              context)
                                                          .lastBackupNone
                                                      : AppLocalizations.of(
                                                              context)
                                                          .lastBackupCaption(
                                                          last.date,
                                                          last.ok
                                                              ? AppLocalizations
                                                                      .of(
                                                                          context)
                                                                  .commonSuccess
                                                              : AppLocalizations
                                                                      .of(context)
                                                                  .commonFailed,
                                                        ),
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                          color: Theme.of(
                                                                  context)
                                                              .colorScheme
                                                              .onSurfaceVariant),
                                                ),
                                              ),
                                            ),
                                          ],
                                        );
                                      }),
                                      // 明文备份提示：未开启端到端加密时，备份（含同步快照）
                                      // 以明文存放于云端，点按进加密设置页
                                      Consumer(builder: (ctx, r, _) {
                                        final encEnabled = r
                                                .watch(
                                                    encryptionEnabledProvider)
                                                .value ??
                                            false;
                                        if (encEnabled) {
                                          return const SizedBox.shrink();
                                        }
                                        return Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                              16, 8, 16, 12),
                                          child: GestureDetector(
                                            onTap: () {
                                              Navigator.of(context).push(
                                                MaterialPageRoute(
                                                  builder: (_) =>
                                                      const EncryptionSettingsPage(),
                                                ),
                                              );
                                            },
                                            child: Row(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Icon(
                                                  Icons.warning_amber_outlined,
                                                  size: 16,
                                                  color: PiggyTokens.warning(
                                                      context),
                                                ),
                                                const SizedBox(width: 6),
                                                Expanded(
                                                  child: Text(
                                                    AppLocalizations.of(context)
                                                        .backupPlaintextWarning,
                                                    style: TextStyle(
                                                      fontSize: PiggyTextTokens.fs12,
                                                      color:
                                                          PiggyTokens.warning(
                                                              context),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        );
                                      }),
                                    ],
                                  ),
                                ),
                              ),
                            // 同步健康卡（审计 P0-1）：本地成功率指标聚合展示
                            if (canUseCloud)
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: const SyncHealthCard(),
                              ),
                            // 同步加密入口（S3/WebDAV/Supabase/iCloud）
                            if (canUseCloud)
                              Consumer(builder: (ctx, r, _) {
                                final encEnabledAsync =
                                    r.watch(encryptionEnabledProvider);
                                final encEnabled =
                                    encEnabledAsync.value ?? false;
                                return Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: SectionCard(
                                    margin: EdgeInsets.zero,
                                    borderColor: r.watch(primaryColorProvider),
                                    child: AppListTile(
                                      leading: encEnabled
                                          ? Icons.lock
                                          : Icons.lock_open,
                                      title: AppLocalizations.of(context)
                                          .cloudSyncEncryptTitle,
                                      subtitle: encEnabled
                                          ? AppLocalizations.of(context)
                                              .cloudSyncEncryptMultiDeviceHint
                                          : AppLocalizations.of(context)
                                              .cloudSyncEncryptSubtitle,
                                      trailing: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: encEnabled
                                              ? PiggyTokens.success(context)
                                                  .withValues(alpha: 0.12)
                                              : PiggyTokens.textTertiary(
                                                      context)
                                                  .withValues(alpha: 0.12),
                                          borderRadius: BorderRadius.circular(
                                              PiggyDimens.radiusXs),
                                        ),
                                        child: Text(
                                          encEnabled
                                              ? AppLocalizations.of(context)
                                                  .cloudSyncEncryptEnabled
                                              : AppLocalizations.of(context)
                                                  .cloudSyncEncryptDisabled,
                                          style: TextStyle(
                                            color: encEnabled
                                                ? PiggyTokens.success(context)
                                                : PiggyTokens.textTertiary(
                                                    context),
                                            fontSize: PiggyTextTokens.fs12,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      onTap: () {
                                        Navigator.of(context).push(
                                          MaterialPageRoute(
                                            builder: (_) =>
                                                const EncryptionSettingsPage(),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                );
                              }),
                          ],
                        ));
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }
}

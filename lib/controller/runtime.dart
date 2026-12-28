part of '../controller.dart';

extension AppControllerRuntime on AppController {
  Future<void> updateRunTime() async {
    if (globalState.backgroundMode.value) return;
    final startTime = globalState.startTime;
    if (startTime == null) {
      if (_ref.read(runTimeProvider) != null) {
        _ref.read(runTimeProvider.notifier).value = null;
      }
      return;
    }

    final startTimeStamp = startTime.millisecondsSinceEpoch;
    final nowTimeStamp = DateTime.now().millisecondsSinceEpoch;
    final elapsed = nowTimeStamp - startTimeStamp;

    _ref.read(runTimeProvider.notifier).value = elapsed;
  }

  Future<bool> _shouldUpdateDashboardTick() async {
    return dashboardRefreshManager.isActive();
  }

  String? _speedNotificationProfileToSync() {
    if (!system.isAndroid ||
        !globalState.isScreenOn ||
        !_ref.read(vpnSettingProvider).networkSpeedNotification) {
      return null;
    }
    final currentProfileId = _ref.read(currentProfileIdProvider);
    final profiles = _ref.read(profilesProvider);
    final profile = profiles.where((e) => e.id == currentProfileId).firstOrNull;
    final profileName = profile?.label ?? 'Bettbox';
    final needsSync =
        vpn_service.service?.needsSpeedNotificationSync(profileName) ?? false;
    return needsSync ? profileName : null;
  }

  Future<void> updateTraffic() async {
    final shouldUpdateDashboard = await _shouldUpdateDashboardTick();
    final speedNotificationProfile = _speedNotificationProfileToSync();
    final enableTraySpeed =
        system.isMacOS && _ref.read(vpnSettingProvider).enableTraySpeed;

    if (!shouldUpdateDashboard &&
        speedNotificationProfile == null &&
        !enableTraySpeed) {
      return;
    }

    final snapshot = await clashCore.getTrafficSnapshot();
    _ref.read(totalTrafficProvider.notifier).value = snapshot.total;

    final traffic = snapshot.now;

    if (shouldUpdateDashboard) {
      _ref.read(trafficsProvider.notifier).addTraffic(traffic);
    }

    if (enableTraySpeed) {
      await tray.updateSpeed(traffic);
    }

    if (speedNotificationProfile != null) {
      await vpn_service.service?.updateNotificationSpeed(
        speedNotificationProfile,
        traffic.toString(),
      );
    }
  }

  void addLog(Log log) {
    _pendingLogs.add(log);
    throttler.call(
      FunctionTag.logs,
      _flushLogs,
      duration: const Duration(milliseconds: 300),
    );
  }

  void _flushLogs() {
    if (_pendingLogs.isEmpty) return;
    final logs = List.of(_pendingLogs);
    _pendingLogs.clear();
    _ref.read(logsProvider.notifier).addLogs(logs);
  }

  void startWakelockAutoRecovery() {
    _wakelockSyncTimer?.cancel();
    _wakelockSyncTimer = Timer.periodic(const Duration(seconds: 168), (
      _,
    ) async {
      try {
        final userEnabled = _ref.read(wakelockStateProvider);

        if (!userEnabled) {
          stopWakelockAutoRecovery();
          return;
        }

        await syncWakelockIfNeeded();
      } catch (_) {}
    });
  }

  void stopWakelockAutoRecovery() {
    _wakelockSyncTimer?.cancel();
    _wakelockSyncTimer = null;
  }

  Future<void> holdWakelock(bool hold) async {
    try {
      if (hold) {
        await WakelockPlus.enable();
      } else if (!_ref.read(wakelockStateProvider)) {
        await WakelockPlus.disable();
      }
    } catch (e) {
      commonPrint.warn('Update wake lock failed: $e');
    }
  }

  Future<void> syncWakelockIfNeeded() async {
    final userEnabled = _ref.read(wakelockStateProvider);
    if (!userEnabled) {
      stopWakelockAutoRecovery();
      return;
    }
    final actualState = await WakelockPlus.enabled;
    if (actualState) {
      return;
    }
    await WakelockPlus.enable();
  }

  Future<bool> exportLogs() async {
    final logsRaw = _ref
        .read(filteredLogsProvider)
        .logs
        .map((item) => item.line)
        .toList();
    final data = await Isolate.run<List<int>>(() async {
      final logsRawString = logsRaw.join('\n');
      return utf8.encode(logsRawString);
    });
    return await picker.saveFile(utils.logFile, Uint8List.fromList(data)) !=
        null;
  }

  /// 仅清空代理页运行态缓存（不涉及内核操作）。
  void clearProxyRuntime() {
    _invalidateCoreReads();
    try {
      _ref.read(providersProvider.notifier).value = const [];
      _ref.read(groupsProvider.notifier).value = const [];
    } catch (_) {}
  }

  /// 强制停止内核并清空代理节点运行态。
  Future<void> shutdownAndClearProxies() async {
    try {
      await _coreLifecycleLock
          .synchronized(() => globalState.handleStop())
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      commonPrint.warn('shutdownAndClearProxies stop failed: $e');
    }
    clearProxyRuntime();
    clashCore.resetTraffic();
    _ref.read(trafficsProvider.notifier).clear();
    _ref.read(totalTrafficProvider.notifier).value = Traffic();
    _ref.read(runTimeProvider.notifier).value = null;
  }

  /// 清空本机全部配置（退出登录时兜底使用）。
  Future<int> purgeAllProfiles() async {
    final ids = globalState.config.profiles.map((item) => item.id).toList();
    if (ids.isEmpty) {
      return 0;
    }
    _ref.read(profilesProvider.notifier).value = const [];
    _ref.read(currentProfileIdProvider.notifier).value = null;
    for (final id in ids) {
      try {
        await clearEffect(id);
      } catch (_) {}
      _detachBundleMember(id);
    }
    await savePreferences();
    return ids.length;
  }
}

import 'dart:async';

import 'package:bett_box/common/app_visibility.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../common/app_api.dart';
import '../../common/app_launch_gate.dart';
import '../../common/app_subscription_importer.dart';
import 'forgot_password.dart';
import 'register.dart';

import 'package:bett_box/state.dart';

/// 机场账号登录页，作为应用首屏。
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _accountController = TextEditingController();
  final _passwordController = TextEditingController();
  final _passwordFocus = FocusNode();
  bool _obscure = true;
  bool _loading = false;

  /// 从点击「登录」那一刻起的全流程（登录请求 + 配置下发）。
  /// 一旦置 true，登录表单立即切换为过程页，不再等登录接口返回。
  bool _signingIn = false;

  /// 正在检测/切换入口，避免重复弹窗。
  bool _switchingEntry = false;
  String? _error;
  bool _diagnosing = false;
  String _siteName = '';

  /// 服务端锁定剩余秒数；写入本地，退出重进后继续倒计时。
  static const _kLockUntilKey = 'app_login_lock_until';
  int _lockLeft = 0;
  Timer? _lockTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_showDisclaimer());
    });
    final account = AppAuth.instance.account?.account.email ?? '';
    if (account.isNotEmpty) {
      _accountController.text = account;
    }
    // 被其他设备顶下线时，登录页给出明确原因。
    final notice = AppAuth.instance.consumeLoginNotice();
    if (notice.isNotEmpty) {
      _error = notice;
    }
    unawaited(_restoreLock());
  }

  /// 冷启动时恢复上一次的锁定倒计时，避免重启绕过等待。
  Future<void> _restoreLock() async {
    final prefs = await SharedPreferences.getInstance();
    final until = prefs.getInt(_kLockUntilKey) ?? 0;
    if (until <= 0) {
      return;
    }
    final left = until - DateTime.now().millisecondsSinceEpoch;
    if (left <= 0) {
      await prefs.remove(_kLockUntilKey);
      return;
    }
    _startLockCountdown((left / 1000).ceil(), persist: false);
  }

  /// 启动/恢复锁定倒计时；[persist] 为 true 时把截止时间写入本地。
  void _startLockCountdown(int seconds, {bool persist = true}) {
    _lockTimer?.cancel();
    setState(() => _lockLeft = seconds < 0 ? 0 : seconds);
    if (persist) {
      unawaited(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(
          _kLockUntilKey,
          DateTime.now().millisecondsSinceEpoch + seconds * 1000,
        );
      }());
    }
    _lockTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final next = _lockLeft - 1;
      setState(() => _lockLeft = next <= 0 ? 0 : next);
      if (next <= 0) {
        timer.cancel();
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_kLockUntilKey);
      }
    });
  }

  String get _lockText {
    final m = _lockLeft ~/ 60;
    final s = (_lockLeft % 60).toString().padLeft(2, '0');
    return m > 0 ? '$m 分 $s 秒' : '$s 秒';
  }

  /// 统一处理登录异常：锁定类错误启动倒计时，其余直接展示服务端文案。
  void _handleLoginError(AppApiException e) {
    AppSubscriptionImporter.stage.value = '';
    if (e.locked) {
      _startLockCountdown(e.retryAfter);
      setState(() {
        _loading = false;
        _signingIn = false;
        _error = '密码错误次数过多，请 $_lockText后重试';
      });
      return;
    }
    setState(() {
      _loading = false;
      _signingIn = false;
      _error = e.message;
    });
  }

  @override
  void dispose() {
    _lockTimer?.cancel();
    _accountController.dispose();
    _passwordController.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  /// 安装后首次打开、以及退出登录后回到本页时，都先显示免责声明。
  /// 必须输入「我同意」才能继续；只有用户明确点「退出」才关闭应用。
  /// 弹窗被返回键等方式意外关闭时重新弹出，绝不静默退出（安卓上很常见）。
  bool _disclaimerShowing = false;

  Future<void> _showDisclaimer() async {
    if (!mounted || _disclaimerShowing) {
      return;
    }
    _disclaimerShowing = true;
    try {
      var attempts = 0;
      while (mounted) {
        attempts++;
        final accepted = await globalState.appController.showDisclaimer();
        if (!mounted) {
          return;
        }
        if (accepted == true) {
          // 同意后清掉「需同意免责声明」红字，并开始探测入口。
          setState(() => _error = null);
          unawaited(_bootstrapServer());
          return;
        }
        if (accepted == false) {
          // 不同意不再退出应用：停在登录页并提示。
          setState(() {
            _error = '需同意免责声明后才能使用本软件。';
          });
          return;
        }
        // accepted == null：未做选择就被关闭，重新弹出。
        if (attempts >= 5) {
          // 弹窗无法正常展示（导航栈异常等）：停在登录页，绝不退出应用。
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    } finally {
      _disclaimerShowing = false;
    }
  }

  /// 先并行择优入口，再用最优入口取站点名，避免首个请求撞上被阻断的域名。
  Future<void> _bootstrapServer() async {
    await AppAuth.instance.warmup();
    await _probeServer();
  }

  Future<void> _probeServer() async {
    final site = await AppAuth.instance.health();
    if (!mounted || site == null || site.isEmpty) {
      return;
    }
    setState(() => _siteName = site);
  }

  Future<void> _submit() async {
    if (_loading) {
      return;
    }
    // 未同意免责声明时先弹声明；同意后继续，不同意则停在当前页。
    if (!globalState.config.appSetting.disclaimerAccepted) {
      await _showDisclaimer();
      if (!mounted || !globalState.config.appSetting.disclaimerAccepted) {
        if (mounted) {
          setState(() => _error = '需同意免责声明后才能使用本软件。');
        }
        return;
      }
    }
    final account = _accountController.text.trim();
    final password = _passwordController.text;
    if (account.isEmpty) {
      setState(() => _error = '请输入账号');
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = '请输入密码');
      return;
    }
    setState(() {
      _loading = true;
      _signingIn = true;
      _error = null;
    });
    // 点击登录立刻给出过程提示，而不是等登录接口返回。
    AppSubscriptionImporter.stage.value = '正在登录账号…';
    try {
      await AppAuth.instance.login(account: account, password: password);
      if (!mounted) {
        return;
      }
      // 登录成功后首页会立刻开始下发配置，先给出阶段文案，
      // 避免切换页面后只看到一个转圈。
      if (AppSubscriptionImporter.stage.value.isEmpty) {
        AppSubscriptionImporter.stage.value = '登录成功，正在获取订阅信息…';
      }
      FocusScope.of(context).unfocus();
      setState(() => _loading = false);
    } on AppDeviceLimitException catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _signingIn = false;
        _error = null;
      });
      AppSubscriptionImporter.stage.value = '';
      final proceed = await _confirmKickOthers(e);
      if (!mounted || !proceed) {
        return;
      }
      setState(() {
        _loading = true;
        _signingIn = true;
        _error = null;
      });
      AppSubscriptionImporter.stage.value = '正在退出其他设备并重新登录…';
      await _loginForce(account: account, password: password);
    } on AppApiException catch (e) {
      if (!mounted) {
        return;
      }
      _handleLoginError(e);
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppSubscriptionImporter.stage.value = '';
      setState(() {
        _loading = false;
        _signingIn = false;
        _error = e.toString();
      });
    }
  }

  /// 强制退出其他设备后重新登录。
  Future<void> _loginForce({
    required String account,
    required String password,
  }) async {
    try {
      await AppAuth.instance.login(
        account: account,
        password: password,
        forceDevice: true,
      );
      if (!mounted) {
        return;
      }
      if (AppSubscriptionImporter.stage.value.isEmpty) {
        AppSubscriptionImporter.stage.value = '登录成功，正在获取订阅信息…';
      }
      FocusScope.of(context).unfocus();
      setState(() => _loading = false);
    } on AppApiException catch (e) {
      if (!mounted) {
        return;
      }
      _handleLoginError(e);
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppSubscriptionImporter.stage.value = '';
      setState(() {
        _loading = false;
        _signingIn = false;
        _error = e.toString();
      });
    }
  }

  /// 设备数超限确认框：说明套餐名称、限制台数与在线设备，提供强制退出选项。
  Future<bool> _confirmKickOthers(AppDeviceLimitException error) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final limitText = error.limit > 0 ? '${error.limit}' : '当前套餐';
        final planText = error.planName.trim().isEmpty
            ? ''
            : '「${error.planName.trim()}」';
        return AlertDialog(
          title: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.devices_other_outlined),
              SizedBox(width: 8),
              Text('设备数量已达上限'),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                error.message.trim().isEmpty
                    ? '你的$planText套餐最多允许 $limitText 台设备同时在线。'
                    : error.message,
                style: const TextStyle(height: 1.5),
              ),
              if (error.devices.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text(
                  '当前在线设备',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                ...error.devices.map(
                  (item) => Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        const Icon(Icons.smartphone, size: 14),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            item.label,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                '继续登录将强制退出以上其他设备，该操作会断开对方客户端的登录状态。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: Theme.of(dialogContext).colorScheme.error,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: error.canForce
                  ? () => Navigator.of(dialogContext).pop(true)
                  : null,
              child: const Text('强制退出并登录'),
            ),
          ],
        );
      },
    );
    return result == true;
  }

  Future<void> _runDiagnose() async {
    if (_diagnosing) {
      return;
    }
    setState(() => _diagnosing = true);
    final lines = await AppAuth.instance.diagnose();
    if (!mounted) {
      return;
    }
    setState(() => _diagnosing = false);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('网络诊断'),
        content: SelectableText(lines.join('\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 服务器地址弹窗：内置入口可点选、打开即检测四条线路的连通情况。
  ///
  /// 选定后即锁定该入口：登录、下发配置、拉取订阅都用它，不会自动跳到
  /// 其他域名；关闭「锁定该域名」则只本次会话生效。
  /// 标题连点 3 次仍进入网络诊断（原有隐藏入口）。
  Future<void> _editServer() async {
    final auth = AppAuth.instance;
    final results = <String, AppProbeResult>{};
    var selected = auth.baseUrl;
    var makeDefault = true;
    var probing = false;
    var probeScheduled = false;
    // 隐藏入口：弹窗标题连点 3 次进入网络诊断。
    var titleTaps = 0;
    var lastTapAt = DateTime.fromMillisecondsSinceEpoch(0);
    final custom = TextEditingController(
      text: AppAuth.defaultBaseUrls.contains(auth.baseUrl) ? '' : auth.baseUrl,
    );

    /// 保存后统一刷新首屏站点名与错误提示。
    Future<void> applyBase(String target) async {
      await AppAuth.instance.selectBase(target, makeDefault: makeDefault);
      if (!mounted) {
        return;
      }
      setState(() {
        _siteName = '';
        _error = null;
      });
      unawaited(_probeServer());
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final theme = Theme.of(context);
            final scheme = theme.colorScheme;

            Future<void> runProbe() async {
              if (probing) {
                return;
              }
              setDialogState(() => probing = true);
              final list = await AppAuth.instance.probeAll();
              if (!dialogContext.mounted) {
                return;
              }
              setDialogState(() {
                probing = false;
                for (final item in list) {
                  results[item.base] = item;
                }
              });
            }

            if (!probeScheduled) {
              probeScheduled = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (dialogContext.mounted) {
                  unawaited(runProbe());
                }
              });
            }

            Widget hostTile(String base, String tag) {
              final active = selected == base;
              final result = results[base];
              final String status;
              final Color statusColor;
              if (result == null) {
                status = probing ? '检测中…' : '未检测';
                statusColor = scheme.onSurfaceVariant;
              } else if (result.ok) {
                status = result.statusText;
                statusColor = const Color(0xFF2E7D32);
              } else {
                status = result.statusText;
                statusColor = scheme.error;
              }
              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  custom.clear();
                  setDialogState(() => selected = base);
                },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: active
                        ? scheme.primary.withValues(alpha: 0.08)
                        : null,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: active ? scheme.primary : scheme.outlineVariant,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        active
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 18,
                        color: active ? scheme.primary : scheme.outline,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              Uri.tryParse(base)?.host ?? base,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: active ? FontWeight.w600 : null,
                              ),
                            ),
                            Text(
                              tag,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        status,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: statusColor,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            const tags = ['主站', '备用 1', '备用 2', '备用 3（异根）'];
            final bases = AppAuth.defaultBaseUrls;

            return AlertDialog(
              title: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  final now = DateTime.now();
                  if (now.difference(lastTapAt) >
                      const Duration(milliseconds: 700)) {
                    titleTaps = 0;
                  }
                  lastTapAt = now;
                  titleTaps += 1;
                  if (titleTaps >= 3) {
                    titleTaps = 0;
                    Navigator.of(dialogContext).pop();
                    Future<void>.delayed(const Duration(milliseconds: 200), () {
                      if (mounted) {
                        unawaited(_runDiagnose());
                      }
                    });
                  }
                },
                child: const Text('服务器地址'),
              ),
              contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '选择登录入口',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: probing
                              ? null
                              : () => unawaited(runProbe()),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          icon: probing
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.refresh, size: 16),
                          label: Text(probing ? '检测中' : '检测'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '选定后固定使用该入口，登录与下发配置都不会自动跳域名',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    for (var i = 0; i < bases.length; i++)
                      hostTile(
                        bases[i],
                        tags[i < tags.length ? i : tags.length - 1],
                      ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: custom,
                      keyboardType: TextInputType.url,
                      style: theme.textTheme.bodyMedium,
                      decoration: const InputDecoration(
                        isDense: true,
                        labelText: '自定义地址',
                        hintText: 'https://域名',
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (value) {
                        final text = value.trim();
                        if (text.isNotEmpty) {
                          setDialogState(() => selected = text);
                        }
                      },
                    ),
                    SwitchListTile(
                      value: makeDefault,
                      onChanged: (value) =>
                          setDialogState(() => makeDefault = value),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Text('锁定该域名', style: theme.textTheme.bodyMedium),
                      subtitle: Text(
                        makeDefault
                            ? '登录与下发配置固定走此入口，不再自动跳转'
                            : '仅本次生效，下次启动回到自动选择',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    Navigator.of(dialogContext).pop();
                    await AppAuth.instance.clearPreferredBase();
                    if (!mounted) {
                      return;
                    }
                    setState(() {
                      _siteName = '';
                      _error = null;
                    });
                    unawaited(_probeServer());
                  },
                  child: const Text('恢复自动'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () {
                    final customText = custom.text.trim();
                    final target = customText.isNotEmpty
                        ? customText
                        : selected;
                    Navigator.of(dialogContext).pop();
                    unawaited(applyBase(target));
                  },
                  child: const Text('保存'),
                ),
              ],
            );
          },
        );
      },
    );
    custom.dispose();
  }

  Future<void> _openForgotPassword() async {
    setState(() => _error = null);
    final email = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) =>
            ForgotPasswordPage(initialEmail: _accountController.text.trim()),
      ),
    );
    if (!mounted) {
      return;
    }
    _passwordController.clear();
    if (email != null && email.isNotEmpty) {
      _accountController.text = email;
      setState(() => _error = null);
      globalState.showNotifier('密码已重置，请用新密码登录');
    }
  }

  Future<void> _openRegister() async {
    setState(() => _error = null);
    await Navigator.of(context)
        .push<bool>(MaterialPageRoute(builder: (_) => const RegisterPage()));
    if (!mounted) {
      return;
    }
    final account = AppAuth.instance.account?.account.email ?? '';
    if (account.isNotEmpty) {
      _accountController.text = account;
    }
  }

  /// 网络类失败时的额外建议：移动网络下出口/DNS 异常常见，
  /// 开关飞行模式或重启光猫后重新拨号往往即可恢复。
  static const String _kNetworkRetryHint =
      '如果是移动流量且反复失败，可先开启飞行模式 10 秒再关闭，或重启光猫/路由器后重试；'
      '也可以点「切换入口」换一个服务器。';

  static const List<String> _kNetworkErrorKeys = <String>[
    '网络',
    '连接',
    '超时',
    '证书',
    '下载',
    '解析',
    '不可达',
    'DNS',
    '中断',
    '服务器',
  ];

  bool _needNetworkHint(String? message) {
    final text = message ?? '';
    if (text.isEmpty) {
      return false;
    }
    return _kNetworkErrorKeys.any(text.contains);
  }

  Widget _buildNetworkHint(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.wifi_off_outlined,
            size: 16,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _kNetworkRetryHint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 下发等待页：显示当前阶段；失败时只显示原因 + 重试。
  Widget _buildInstallPage(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final error = AppLaunchGate.error.value;
    final hasError = error != null && error.isNotEmpty;
    final stageText = AppSubscriptionImporter.stage.value;
    final failedStage = AppLaunchGate.failedStage.value;
    final loggedIn = AppAuth.instance.loggedIn;

    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      hasError
                          ? Icons.error_outline
                          : Icons.cloud_download_outlined,
                      size: 44,
                      color: hasError ? colorScheme.error : colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      hasError ? '配置下发失败' : (loggedIn ? '正在下发账号配置' : '正在登录'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 14),
                    if (!hasError) ...[
                      const LinearProgressIndicator(minHeight: 4),
                      const SizedBox(height: 14),
                      Text(
                        stageText.isEmpty
                            ? (loggedIn ? '正在获取订阅信息…' : '正在登录账号…')
                            : stageText,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        loggedIn ? '下发完成后自动进入软件首页' : '登录成功后会自动下发账号配置',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ] else ...[
                      if (failedStage.isNotEmpty) ...[
                        Text(
                          '卡在：$failedStage',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          error,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onErrorContainer,
                          ),
                        ),
                      ),
                      if (_needNetworkHint(error)) _buildNetworkHint(context),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: AppLaunchGate.retry == null
                            ? null
                            : _retryInstall,
                        child: const Text('重试'),
                      ),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: _switchEntry,
                        icon: const Icon(Icons.swap_horiz, size: 18),
                        label: const Text('切换入口'),
                      ),
                    ],
                    if (hasError && loggedIn) ...[
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: _backToLoginForm,
                        child: const Text('返回登录'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 切换入口：列出现有四个服务器入口与延迟，由用户手动选择。
  ///
  /// 只对本次会话生效，不写死为下次启动的默认入口；切换后用同一账号
  /// 密码重新登录，或直接重试当前下发步骤，不用重新输入账号。
  Future<void> _switchEntry() async {
    if (_switchingEntry) {
      return;
    }
    setState(() => _switchingEntry = true);
    AppSubscriptionImporter.stage.value = '正在检测入口…';
    List<AppProbeResult> probes = const [];
    try {
      probes = await AppAuth.instance.probeAll().timeout(
        const Duration(seconds: 6),
        onTimeout: () => const [],
      );
    } catch (_) {
      probes = const [];
    }
    if (!mounted) {
      return;
    }
    setState(() => _switchingEntry = false);
    AppSubscriptionImporter.stage.value = '';
    final current = AppAuth.instance.baseUrl;
    if (probes.isEmpty) {
      probes = AppAuth.defaultBaseUrls
          .map((item) => AppProbeResult(base: item, ok: false, millis: 0))
          .toList();
    }
    final selected = await showDialog<AppProbeResult>(
      context: context,
      builder: (dialogContext) {
        String? picked = probes
            .firstWhere(
              (item) => item.base == current,
              orElse: () => probes.first,
            )
            .base;
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: const Text('切换入口'),
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final item in probes)
                    InkWell(
                      onTap: () => setDialogState(() => picked = item.base),
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          item.host,
                          style: const TextStyle(fontSize: 14),
                        ),
                        subtitle: Text(
                          '${item.statusText}'
                          '${item.base == current ? ' · 当前' : ''}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: Icon(
                          picked == item.base
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          size: 20,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: picked == null
                    ? null
                    : () => Navigator.of(
                        dialogContext,
                      ).pop(probes.firstWhere((item) => item.base == picked)),
                child: const Text('切换并重试'),
              ),
            ],
          ),
        );
      },
    );
    if (selected == null || !mounted) {
      return;
    }
    AppSubscriptionImporter.stage.value = '正在切换入口…';
    await AppAuth.instance.switchEntry(selected.base);
    if (!mounted) {
      return;
    }
    final retry = AppLaunchGate.retry;
    if (AppAuth.instance.loggedIn && retry != null) {
      await _retryInstall();
      return;
    }
    // 登录阶段失败：用刚才填写的账号密码在新入口重新登录，无需重新输入。
    final account = _accountController.text.trim();
    final password = _passwordController.text;
    if (account.isNotEmpty && password.isNotEmpty) {
      setState(() {
        _loading = false;
        _signingIn = false;
        _error = null;
      });
      await _submit();
      return;
    }
    AppSubscriptionImporter.stage.value = '';
    setState(() {
      _loading = false;
      _signingIn = false;
      _error = '已切换到 ${selected.host}，请再次点击登录';
    });
  }

  /// 失败后重试：清掉错误，重新走一遍下发流程。
  Future<void> _retryInstall() async {
    final action = AppLaunchGate.retry;
    if (action == null) {
      return;
    }
    AppLaunchGate.begin();
    if (mounted) {
      setState(() {});
    }
    await action();
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  /// 放弃等待，退出登录回到登录表单。
  Future<void> _backToLoginForm() async {
    AppLaunchGate.reset();
    AppSubscriptionImporter.stage.value = '';
    await AppAuth.instance.logout();
    if (!mounted) {
      return;
    }
    setState(() {
      _loading = false;
      _signingIn = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        AppVisibility.instance,
        AppAuth.instance,
        AppLaunchGate.homeReady,
        AppLaunchGate.error,
        AppLaunchGate.failedStage,
        AppSubscriptionImporter.stage,
      ]),
      builder: (context, _) => _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // 点击登录后立刻进入过程页；登录成功但配置尚未下发完成时也停留在本页等待，
    // 失败只给「重试」+ 具体原因。
    if (_signingIn ||
        (AppAuth.instance.loggedIn && !AppLaunchGate.homeReady.value)) {
      return _buildInstallPage(context);
    }
    final title = _siteName.isNotEmpty
        ? _siteName
        : (AppAuth.instance.account?.siteName ?? '账户登录');

    return Scaffold(
      body: Stack(
        children: [
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 32,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: AppVisibility.instance.tapLoginTitle,
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '让每一次连接都简单、稳定',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 28),
                      TextField(
                        controller: _accountController,
                        enabled: !_loading,
                        keyboardType: TextInputType.emailAddress,
                        textInputAction: TextInputAction.next,
                        autofillHints: const [AutofillHints.email],
                        decoration: const InputDecoration(
                          labelText: '账号',
                          hintText: '邮箱或用户名',
                          prefixIcon: Icon(Icons.person_outline),
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => _passwordFocus.requestFocus(),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: _passwordController,
                        focusNode: _passwordFocus,
                        enabled: !_loading,
                        obscureText: _obscure,
                        textInputAction: TextInputAction.done,
                        autofillHints: const [AutofillHints.password],
                        decoration: InputDecoration(
                          labelText: '密码',
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                            icon: Icon(
                              _obscure
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                            ),
                          ),
                        ),
                        onSubmitted: (_) => unawaited(_submit()),
                      ),
                      if (_error != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: colorScheme.errorContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.error_outline,
                                size: 18,
                                color: colorScheme.onErrorContainer,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  // 免责声明相关提示可点击，重新弹出声明。
                                  onTap: (_error?.contains('免责声明') ?? false)
                                      ? () => unawaited(_showDisclaimer())
                                      : null,
                                  child: Text(
                                    _error!,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: colorScheme.onErrorContainer,
                                      decoration:
                                          (_error?.contains('免责声明') ?? false)
                                          ? TextDecoration.underline
                                          : null,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_needNetworkHint(_error))
                          _buildNetworkHint(context),
                        if (_needNetworkHint(_error) && _lockLeft <= 0)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: _switchingEntry ? null : _switchEntry,
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                                minimumSize: const Size(0, 34),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              icon: const Icon(Icons.swap_horiz, size: 16),
                              label: const Text('切换入口'),
                            ),
                          ),
                      ],
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: (_loading || _lockLeft > 0)
                              ? null
                              : () => unawaited(_openForgotPassword()),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            minimumSize: const Size(0, 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('忘记密码？'),
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 48,
                        child: FilledButton(
                          onPressed: (_loading || _lockLeft > 0)
                              ? null
                              : () => unawaited(_submit()),
                          child: _loading
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(_lockLeft > 0 ? '$_lockText后重试' : '登录'),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            '还没有账号？',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          TextButton(
                            onPressed: _loading
                                ? null
                                : () => unawaited(_openRegister()),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              minimumSize: const Size(0, 34),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text('注册新账号'),
                          ),
                        ],
                      ),
                      if (AppVisibility.instance.serverAddressVisible) ...[
                        const SizedBox(height: 6),
                        TextButton(
                          onPressed: _loading
                              ? null
                              : () => unawaited(_editServer()),
                          child: Text(
                            '服务器：${AppAuth.instance.baseUrl}',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 12,
            bottom: 8,
            child: IgnorePointer(
              child: Text(
                'v${globalState.packageInfo.version}',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  height: 1.2,
                  color: colorScheme.onSurfaceVariant.withValues(alpha: 0.55),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

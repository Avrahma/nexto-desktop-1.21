import 'dart:async';
import 'dart:math' as math;

import 'package:bett_box/common/app_visibility.dart';
import 'package:bett_box/common/common.dart';
import 'package:bett_box/enum/enum.dart';
import 'package:bett_box/models/models.dart';
import 'package:bett_box/pages/toolbox/common.dart';
import 'package:bett_box/providers/providers.dart';
import 'package:bett_box/common/app_api.dart';
import 'package:bett_box/state.dart';
import 'package:bett_box/common/preferences.dart';
import 'package:bett_box/views/dashboard/widgets/app_account_card.dart';
import 'package:bett_box/widgets/widgets.dart';
import 'package:defer_pointer/defer_pointer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'widgets/widgets.dart';

part 'dashboard/add_widget_sheet.dart';
part 'dashboard/start_switch.dart';

typedef _IsEditWidgetBuilder = Widget Function(bool isEdit);

class DashboardView extends ConsumerStatefulWidget {
  const DashboardView({super.key});

  @override
  ConsumerState<DashboardView> createState() => _DashboardViewState();
}

class _DashboardViewState extends ConsumerState<DashboardView> {
  final GlobalKey<_DashboardStartSwitchState> _startSwitchKey = GlobalKey();
  final _isEditNotifier = ValueNotifier<bool>(false);
  final _menuOpenNotifier = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    if (globalState.isAndroidTV) {
      globalState.focusDashboardStartSwitch = _requestStartSwitchFocus;
    }
    // 续费/购买后账号信息变化时重建首页，让「配置」模块按新套餐状态显示。
    AppAuth.instance.addListener(_onAuthChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeMigrateAndroidLayout();
    });
  }

  void _onAuthChanged() {
    if (mounted) setState(() {});
  }

  static const String _kAndroidLayoutV1 = 'nexto_dashboard_layout_v2';

  /// 一次性迁移：把首页模块与尺寸恢复为 1.19.74 的分布。
  Future<void> _maybeMigrateAndroidLayout() async {
    if (!system.isAndroid) return;
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      if (prefs == null || (prefs.getBool(_kAndroidLayoutV1) ?? false)) return;
      if (!mounted) return;
      _saveWidgets(
        defaultAndroidDashboardWidgets,
        sizes: defaultAndroidDashboardSizes,
      );
      await prefs.setBool(_kAndroidLayoutV1, true);
    } catch (_) {
      // 迁移失败不影响使用。
    }
  }

  void _requestStartSwitchFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _startSwitchKey.currentState?.requestFocus();
    });
  }

  @override
  void dispose() {
    AppAuth.instance.removeListener(_onAuthChanged);
    if (globalState.focusDashboardStartSwitch == _requestStartSwitchFocus) {
      globalState.focusDashboardStartSwitch = null;
    }
    _isEditNotifier.dispose();
    _menuOpenNotifier.dispose();
    super.dispose();
  }

  Widget _buildIsEdit(_IsEditWidgetBuilder builder) {
    return ValueListenableBuilder<bool>(
      valueListenable: _isEditNotifier,
      builder: (_, isEdit, _) => builder(isEdit),
    );
  }

  List<DashboardWidget> _addableWidgets(List<DashboardWidget> current) {
    final families = {for (final item in current) item.family};
    return [
      for (final item in DashboardWidget.values)
        if (item == item.family &&
            !families.contains(item) &&
            item.platforms.contains(SupportPlatform.currentPlatform))
          item,
    ];
  }

  List<DashboardWidget> _currentWidgets() {
    final items = ref.read(dashboardStateProvider).dashboardWidgets;
    return [for (final item in items) if (_isWidgetVisible(item)) item];
  }

  /// 按账户套餐状态与用户偏好过滤大盘组件。
  bool _isWidgetVisible(DashboardWidget item) {
    final visibility = AppVisibility.instance;
    switch (item) {
      case DashboardWidget.connectionsCount:
      case DashboardWidget.memoryInfo:
        return visibility.showAdvancedStats;
      case DashboardWidget.profileInfo:
        return visibility.showProfileEntries;
      default:
        return true;
    }
  }

  Map<String, String> _currentSizes() => ref.read(
    appSettingProvider.select(
      (state) => system.isAndroid
          ? state.mobileDashboardSizes
          : state.desktopDashboardSizes,
    ),
  );

  void _saveWidgets(
    List<DashboardWidget> dashboardWidgets, {
    Map<String, String>? sizes,
  }) {
    ref
        .read(appSettingProvider.notifier)
        .updateState(
          (state) => system.isAndroid
              ? state.copyWith(
                  mobileDashboardWidgets: dashboardWidgets,
                  dashboardWidgets: dashboardWidgets,
                  mobileDashboardSizes: sizes ?? state.mobileDashboardSizes,
                )
              : state.copyWith(
                  desktopDashboardWidgets: dashboardWidgets,
                  dashboardWidgets: dashboardWidgets,
                  desktopDashboardSizes: sizes ?? state.desktopDashboardSizes,
                ),
        );
  }

  Map<String, String> _sizesWithout(DashboardWidget widget) =>
      {..._currentSizes()}..remove(widget.family.name);

  void _resizeWidget(DashboardTile tile) {
    final sizes = tile.widget.sizes;
    final next = sizes[(sizes.indexOf(tile.size) + 1) % sizes.length];
    final widget = tile.widget.variantFor(next);
    final nextSizes = _sizesWithout(widget);
    if (widget.nativeSize != next) nextSizes[widget.family.name] = next.name;
    _saveWidgets([
      for (final item in _currentWidgets()) item == tile.widget ? widget : item,
    ], sizes: nextSizes);
  }

  void _deleteWidget(DashboardTile tile) {
    _saveWidgets([
      for (final item in _currentWidgets())
        if (item != tile.widget) item,
    ], sizes: _sizesWithout(tile.widget));
  }

  void _moveWidget(DashboardTile from, DashboardTile to) {
    final widgets = [..._currentWidgets()];
    final source = widgets.indexOf(from.widget);
    final target = widgets.indexOf(to.widget);
    if (source < 0 || target < 0 || source == target) return;
    widgets.insert(target, widgets.removeAt(source));
    _saveWidgets(widgets);
  }

  List<Widget> _buildActions(
    bool showStartSwitch,
    bool isDark,
    bool watermark,
    bool isPlain,
  ) {
    return [
      _buildIsEdit((isEdit) {
        if (!isEdit) return const SizedBox.shrink();
        return Consumer(
          builder: (_, ref, child) {
            final addable = _addableWidgets(
              ref.watch(dashboardStateProvider).dashboardWidgets,
            );
            if (addable.isEmpty || child == null) {
              return const SizedBox.shrink();
            }
            return child;
          },
          child: IconButton(
            onPressed: _showAddWidgetsModal,
            icon: const AppIcon(Icons.add_circle),
          ),
        );
      }),
      _buildIsEdit((isEdit) {
        if (isEdit) {
          return IconButton(
            onPressed: _handleUpdateIsEdit,
            tooltip: appLocalizations.save,
            icon: const AppIcon(Icons.save),
          );
        }
        return CommonPopupBox(
          targetBuilder: (open) {
            final button = IconButton(
              onPressed: () async {
                _menuOpenNotifier.value = true;
                await open(offset: const Offset(0, 20));
                if (!mounted) return;
                _menuOpenNotifier.value = false;
              },
              tooltip: appLocalizations.more,
              icon: showStartSwitch
                  ? ValueListenableBuilder<bool>(
                      valueListenable: _menuOpenNotifier,
                      builder: (_, isOpen, _) => _MenuDots(isOpen: isOpen),
                    )
                  : const AppIcon(Icons.more_vert),
            );
            if (!showStartSwitch || !isPlain) return button;
            return Transform.translate(
              offset: const Offset(4, 0),
              child: button,
            );
          },
          popup: CommonPopupMenu(
            items: [
              PopupMenuItemData(
                icon: Icons.edit,
                label: appLocalizations.edit,
                onPressed: _handleUpdateIsEdit,
              ),
              PopupMenuItemData(
                icon: isDark ? Icons.dark_mode : Icons.light_mode,
                label: isDark ? appLocalizations.dark : appLocalizations.light,
                onPressed: () {
                  final nextThemeMode = isDark
                      ? ThemeMode.light
                      : ThemeMode.dark;
                  ref
                      .read(themeSettingProvider.notifier)
                      .updateState(
                        (state) => state.copyWith(themeMode: nextThemeMode),
                      );
                  final label = isDark
                      ? appLocalizations.light
                      : appLocalizations.dark;
                  globalState.showNotifier(
                    '${appLocalizations.themeMode}: $label',
                  );
                },
              ),
              PopupMenuItemData(
                icon: Icons.title,
                label: appLocalizations.customDashboardTitle,
                onPressed: _showEditTitleDialog,
              ),
              PopupMenuItemData(
                icon: watermark
                    ? Icons.check_circle_rounded
                    : Icons.circle_outlined,
                checked: watermark,
                label: appLocalizations.backgroundWatermark,
                onPressed: () {
                  ref
                      .read(appSettingProvider.notifier)
                      .updateState(
                        (state) =>
                            state.copyWith(dashboardWatermark: !watermark),
                      );
                },
              ),
              PopupMenuItemData(
                icon: Icons.restart_alt,
                label: appLocalizations.restartCoreTitle,
                onPressed: _handleRestartCore,
              ),
            ],
          ),
        );
      }),
      if (showStartSwitch) _DashboardStartSwitch(key: _startSwitchKey),
    ];
  }

  void _showAddWidgetsModal() {
    showSheet(
      builder: (_, type) {
        return Consumer(
          builder: (_, ref, _) {
            final current = ref.watch(dashboardStateProvider).dashboardWidgets;
            return AdaptiveSheetScaffold(
              type: type,
              body: _AddDashboardWidgetModal(
                items: [
                  for (final item in _addableWidgets(current)) item.widget,
                ],
                onAdd: (gridItem) {
                  final widget = DashboardWidget.values.firstWhere(
                    (item) => item.widget == gridItem,
                  );
                  _saveWidgets([
                    ..._currentWidgets(),
                    widget,
                  ], sizes: _sizesWithout(widget));
                },
              ),
              title: appLocalizations.add,
            );
          },
        );
      },
      context: context,
    );
  }

  Future<void> _handleRestartCore() async {
    if (system.isAndroid) {
      await system.restartApp();
      return;
    }
    final result = await globalState.showMessage(
      title: appLocalizations.restartCoreTitle,
      message: TextSpan(text: appLocalizations.restartCoreDesc),
    );
    if (result != true) return;
    await globalState.appController.restartCore();
    globalState.showNotifier(appLocalizations.success);
  }

  Future<void> _showEditTitleDialog() async {
    final currentTitle =
        ref.read(appSettingProvider.select((s) => s.dashboardTitle)) ?? '';
    final title = await globalState.showCommonDialog<String>(
      child: _DashboardTitleDialog(initialValue: currentTitle),
    );
    if (title != null) {
      ref
          .read(appSettingProvider.notifier)
          .updateState(
            (state) =>
                state.copyWith(dashboardTitle: title.isEmpty ? null : title),
          );
    }
  }

  void _handleUpdateIsEdit() {
    _isEditNotifier.value = !_isEditNotifier.value;
  }

  @override
  Widget build(BuildContext context) {
    final dashboardWidgets = ref.watch(
      dashboardStateProvider.select((state) => state.dashboardWidgets),
    );
    final isMobileView = ref.watch(isMobileViewProvider);
    final (customTitle, showStartSwitch) = ref.watch(
      appSettingProvider.select(
        (state) => (state.dashboardTitle, state.showStartSwitch),
      ),
    );
    final isDark = ref.watch(
      currentBrightnessProvider.select((state) => state == Brightness.dark),
    );
    final watermark = ref.watch(
      appSettingProvider.select((state) => state.dashboardWatermark),
    );
    final (_, isPlain) = ref.watch(
      themeSettingProvider.select(
        (state) => (state.textScale, state.actionStyle == ActionStyle.plain),
      ),
    );

    final spacing = 12.mAp;
    final sizes = ref.watch(
      appSettingProvider.select(
        (state) => system.isAndroid
            ? state.mobileDashboardSizes
            : state.desktopDashboardSizes,
      ),
    );
    final children = <DashboardTile>[
      for (final item in dashboardWidgets)
        if (item.platforms.contains(SupportPlatform.currentPlatform) &&
            _isWidgetVisible(item))
          (widget: item, size: resolveDashboardSize(item, sizes)),
    ];

    final title = customTitle ?? appLocalizations.dashboard;
    return LayoutBuilder(
      builder: (context, page) => _buildScaffold(
        title: title,
        inset: math.max(0, (page.maxWidth - dashboardMaxGridWidth) / 2),
        isMobileView: isMobileView,
        showStartSwitch: showStartSwitch,
        isDark: isDark,
        watermark: watermark,
        isPlain: isPlain,
        spacing: spacing,
        children: children,
      ),
    );
  }

  Widget _buildScaffold({
    required String title,
    required double inset,
    required bool isMobileView,
    required bool showStartSwitch,
    required bool isDark,
    required bool watermark,
    required bool isPlain,
    required double spacing,
    required List<DashboardTile> children,
  }) {
    return CommonScaffold(
      title: title,
      titleWidget: Padding(
        padding: EdgeInsets.only(left: inset),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: AppVisibility.instance.tapDashboardTitle,
                child: EmojiText(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (globalState.isPre) const _PreviewMark(),
            const _UpdateMark(),
          ],
        ),
      ),
      actions: [
        ..._buildActions(showStartSwitch, isDark, watermark, isPlain),
        if (inset > 4) SizedBox(width: isPlain ? inset - 4 : inset),
      ],
      body: ScrollEdgeRise(
        builder: (_, rise) => Align(
          alignment: Alignment.topCenter,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final contentWidth = math.min(
                constraints.maxWidth,
                dashboardMaxGridWidth,
              );
              final int columns = isMobileView
                  ? 8
                  : DashboardGridBand.of(contentWidth).columns;
              final bottomReserve = isMobileView
                  ? getFloatingBottomBarReserveHeight(context)
                  : 0.0;
              final verticalPadding = 32.0 + bottomReserve;
              final unitHeight = dashboardUnitHeight(
                contentWidth,
                availableHeight: constraints.hasBoundedHeight
                    ? constraints.maxHeight - rise
                    : null,
                spacing: spacing,
                verticalPadding: verticalPadding,
              );

              final dashboardContent = ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: dashboardMaxGridWidth,
                ),
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    16 + rise,
                    16,
                    16 + bottomReserve,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      LayoutBuilder(
                        builder: (context, cardConstraints) {
                          final available = cardConstraints.maxWidth;
                          // 宽屏下账户卡收窄到约网格一半宽度，右侧放网络速度卡；
                          // 窄屏保持铺满，网络速度仍留在下方网格中。
                          if (available <= 720) {
                            return Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: SizedBox(
                                width: available,
                                child: const AppAccountCard(),
                              ),
                            );
                          }
                          final showSideSpeed = children.any(
                            (tile) =>
                                tile.widget == DashboardWidget.networkSpeed ||
                                tile.widget ==
                                    DashboardWidget.networkSpeedSmall,
                          );
                          if (!showSideSpeed) {
                            final cardWidth = math.min(
                              640.0,
                              (available - spacing * 7) / 8 * 4 + spacing * 3,
                            );
                            return Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: SizedBox(
                                width: cardWidth,
                                child: const AppAccountCard(),
                              ),
                            );
                          }
                          final cardWidth = math.min(
                            640.0,
                            (available - spacing) / 2,
                          );
                          return IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SizedBox(
                                  width: cardWidth,
                                  child: const AppAccountCard(),
                                ),
                                SizedBox(width: spacing),
                                SizedBox(
                                  width: cardWidth,
                                  child: const NetworkSpeed(),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      _buildIsEdit(
                        (isEdit) => isEdit
                            ? SystemBackBlock(
                                child: CommonPopScope(
                                  onPop: () {
                                    _handleUpdateIsEdit();
                                    return false;
                                  },
                                  child: const SizedBox.shrink(),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                      _buildIsEdit(
                        (isEdit) => AnimatedSize(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topCenter,
                          child: isEdit
                              ? const Padding(
                                  padding: EdgeInsets.only(bottom: 12),
                                  child: EditableGridTip(),
                                )
                              : const SizedBox(width: double.infinity),
                        ),
                      ),
                      _buildIsEdit(
                        (isEdit) => EditableGrid<DashboardTile>(
                          key: const ValueKey('dashboard-grid'),
                          items: children,
                          editing: isEdit,
                          crossAxisCount: columns,
                          crossAxisSpacing: spacing,
                          mainAxisSpacing: spacing,
                          keyOf: (tile) => tile.widget.family,
                          crossAxisCellCountOf: (tile) =>
                              tile.widget.family ==
                                      DashboardWidget.mediaUnlock.family ||
                                  tile.widget.family ==
                                      DashboardWidget.mediaUnlockSmall.family
                              ? 8
                              : tile.size.cross * 4,
                          itemBuilder: (_, tile) => buildDashboardTile(tile),
                          canResize: (tile) => tile.widget.resizable,
                          onResize: _resizeWidget,
                          canDelete: (tile) =>
                              tile.widget.widget.isDeletable ||
                              (showStartSwitch &&
                                  tile.widget.family ==
                                      DashboardWidget.startButton),
                          onDelete: _deleteWidget,
                          onMove: _moveWidget,
                          overlayWrapper: (child) => DashboardWidgetMetrics(
                            unitHeight: unitHeight,
                            spacing: spacing,
                            columns: columns,
                            child: child,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );

              return DashboardWidgetMetrics(
                unitHeight: unitHeight,
                spacing: spacing,
                columns: columns,
                child: dashboardContent,
              );
            },
          ),
        ),
      ),
    );
  }
}

class _DashboardTitleDialog extends StatefulWidget {
  final String initialValue;

  const _DashboardTitleDialog({required this.initialValue});

  @override
  State<_DashboardTitleDialog> createState() => _DashboardTitleDialogState();
}

class _DashboardTitleDialogState extends State<_DashboardTitleDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _validate(String value) {
    int len = 0;
    for (int i = 0; i < value.length; i++) {
      len += value.codeUnitAt(i) > 127 ? 2 : 1;
    }
    final nextErrorText = len > 20 ? appLocalizations.titleTooLong : null;
    if (nextErrorText != _errorText) {
      setState(() {
        _errorText = nextErrorText;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return CommonDialog(
      title: appLocalizations.customDashboardTitle,
      actions: [
        TextButton(
          onPressed: () {
            Navigator.of(context).pop();
          },
          child: Text(appLocalizations.cancel),
        ),
        TextButton(
          onPressed: _errorText == null
              ? () {
                  Navigator.of(context).pop(_controller.text);
                }
              : null,
          child: Text(appLocalizations.confirm),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.only(top: 8.0),
        child: TvTextField(
          builder: (tv) => TextField(
            focusNode: tv.focusNode,
            readOnly: tv.readOnly,
            showCursor: tv.showCursor,
            controller: _controller,
            decoration: InputDecoration(
              hintText: 'Have fun with Bettbox',
              errorText: _errorText,
              border: const OutlineInputBorder(),
            ),
            onChanged: _validate,
          ),
        ),
      ),
    );
  }
}

class _PreviewMark extends StatelessWidget {
  const _PreviewMark();

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return Container(
      margin: const EdgeInsets.only(left: 8, top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: colorScheme.primary.withValues(alpha: 0.6)),
      ),
      child: Text(
        kDebugMode ? 'DEBUG' : 'PRE',
        style: context.textTheme.labelSmall?.copyWith(
          fontSize: 9.5,
          height: 1.3,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: colorScheme.primary,
        ),
      ),
    );
  }
}

class _UpdateMark extends ConsumerWidget {
  const _UpdateMark();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (status, progress) = ref.watch(
      appUpdateStateProvider.select(
        (state) => (state?.status, state?.progress ?? 0),
      ),
    );
    if (status == null) return const SizedBox.shrink();
    final colorScheme = context.colorScheme;
    final isReady = status == AppUpdateStatus.ready;
    final isTv = globalState.isAndroidTV;
    final mark = Container(
      margin: isTv ? null : const EdgeInsets.only(left: 8, top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(5),
        color: isReady ? colorScheme.primary : colorScheme.tertiary,
        border: Border.all(
          color: isReady ? colorScheme.primary : colorScheme.tertiary,
        ),
      ),
      child: Text(
        switch (status) {
          AppUpdateStatus.downloading => '${(progress * 100).floor()}%',
          AppUpdateStatus.ready => 'UPDATE',
          AppUpdateStatus.available => 'NEW',
        },
        style: context.textTheme.labelSmall?.copyWith(
          fontSize: 9.5,
          height: 1.3,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: isReady ? colorScheme.onPrimary : colorScheme.onTertiary,
        ),
      ),
    );
    final onTap = globalState.appController.handleAppUpdate;
    if (!isTv) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: mark,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: FocusStateBuilder(
        builder: (context, focused) => InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          focusColor: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: focused ? colorScheme.primary : Colors.transparent,
                width: 2,
              ),
            ),
            child: mark,
          ),
        ),
      ),
    );
  }
}

class _MenuDots extends ConsumerWidget {
  final bool isOpen;

  const _MenuDots({required this.isOpen});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isStart = ref.watch(runTimeProvider.select((value) => value != null));
    return MenuDotsIcon(
      isOpen: isOpen,
      accent: isStart ? context.colorScheme.primary : null,
    );
  }
}

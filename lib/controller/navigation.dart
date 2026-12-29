part of '../controller.dart';

extension AppControllerNavigation on AppController {
  void toPage(PageLabel pageLabel) {
    final context = globalState.navigatorKey.currentState?.context;
    if (context != null && context.mounted) {
      final navigator = Navigator.of(context, rootNavigator: true);
      if (navigator.canPop()) {
        navigator.popUntil((route) => route.isFirst);
      }
    }
    final current = _ref.read(currentPageLabelProvider);
    if (current != pageLabel) {
      final profilesSlide = _ref.read(profilesSlideProvider.notifier);
      if (current == PageLabel.profiles) profilesSlide.leave();
      if (pageLabel == PageLabel.profiles) profilesSlide.enter();
    }
    _ref.read(currentPageLabelProvider.notifier).value = pageLabel;
  }

  void reselectPage(PageLabel pageLabel) {
    if (pageLabel != PageLabel.profiles) return;
    if (system.isAndroid &&
        _ref.read(appSettingProvider).enableNavBarHapticFeedback) {
      HapticFeedback.selectionClick();
    }
    _ref.read(profilesSlideProvider.notifier).toggle();
  }

  void toProfiles() {
    toPage(PageLabel.profiles);
  }

  bool _isRemoteFileUri(Uri uri) {
    if (!uri.isScheme('file')) return false;
    final host = uri.host.toLowerCase();
    final remoteHost =
        host.isNotEmpty &&
        host != 'localhost' &&
        !RegExp(r'^[a-z]$').hasMatch(host);
    return remoteHost ||
        uri.pathSegments.any((segment) => segment.contains('\\'));
  }

  void initLink() {
    linkManager.initAppLinksListen((url) async {
      final uri = Uri.tryParse(url);
      if (uri == null || _isRemoteFileUri(uri)) {
        globalState.showNotifier(
          appLocalizations.profileUrlInvalidValidationDesc,
        );
        return;
      }
      final res = await globalState.showMessage(
        title: appLocalizations.add,
        message: TextSpan(
          children: [
            TextSpan(text: appLocalizations.doYouWantToPass),
            TextSpan(
              text: ' $url ',
              style: TextStyle(
                color: Theme.of(this.context).colorScheme.primary,
                decoration: TextDecoration.underline,
                decorationColor: Theme.of(this.context).colorScheme.primary,
              ),
            ),
            TextSpan(text: appLocalizations.create),
          ],
        ),
      );

      if (res != true) {
        return;
      }
      unawaited(addProfileFormURL(url));
    });
  }

  static const String _agreementKeyword = '我同意';

  /// 显示免责声明（必须手动输入「我同意」）。
  ///
  /// 返回 true=同意，false=点了退出，null=弹窗未能展示。
  /// 任何情况都不会让应用退出，调用方只在 true 时继续登录。
  Future<bool?> showDisclaimer({bool requireAccept = false}) async {
    final navigator = globalState.navigatorKey.currentState;
    final context = globalState.navigatorKey.currentContext;
    if (navigator == null || context == null) {
      return null;
    }
    final inputController = TextEditingController();
    var canAgree = false;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: StatefulBuilder(
          builder: (innerContext, setLocal) => AlertDialog(
            title: Text(appLocalizations.disclaimer),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText(appLocalizations.disclaimerDesc),
                  const SizedBox(height: 16),
                  Center(
                    child: SizedBox(
                      width: 220,
                      child: TextField(
                        controller: inputController,
                        textAlign: TextAlign.center,
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                          isDense: true,
                          hintText: '请在此输入：我同意',
                        ),
                        onChanged: (value) {
                          final ok =
                              value.replaceAll(' ', '').trim() ==
                              _agreementKeyword;
                          if (ok != canAgree) {
                            setLocal(() => canAgree = ok);
                          }
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(appLocalizations.exit),
              ),
              TextButton(
                onPressed: canAgree
                    ? () {
                        _ref
                            .read(appSettingProvider.notifier)
                            .updateState(
                              (state) => state.copyWith(
                                disclaimerAccepted: true,
                              ),
                            );
                        Navigator.of(dialogContext).pop(true);
                      }
                    : null,
                child: Text(appLocalizations.agree),
              ),
            ],
          ),
        ),
      ),
    );
    inputController.dispose();
    return result;
  }

  Future<void> openDisclaimer() async {
    // 仅用于查看说明：关闭弹窗不会退出应用。
    await showDisclaimer();
  }

  Future<bool> _handleDisclaimer() async {
    // 免责声明只在登录页弹出；这里永远放行，绝不因未同意而退出应用。
    return true;
  }
  void updateViewSize(Size size) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_ref.read(viewSizeProvider) == size) return;
      _ref.read(viewSizeProvider.notifier).value = size;
    });
  }
}

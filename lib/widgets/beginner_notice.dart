import 'package:bett_box/state.dart';
import 'package:bett_box/widgets/dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 代理页提醒文案（含套餐与网络环境说明）
const String proxyBeginnerNoticeContent =
    '新手用户请不要更改预设配置会导致连接异常，'
    '除高阶玩家知道自己在做什么，'
    '网络速度快慢取决于购买的套餐类型与你当地网络环境而定。';

/// 更多 / 设置提醒文案
const String settingsBeginnerNoticeContent =
    '新手用户请不要更改预设配置会导致连接异常，除高阶玩家知道自己在做什么。';

/// 每次启动 App 后只提醒一次（进程内标记，冷启动自动重置）。
bool _proxyNoticeShown = false;
bool _settingsNoticeShown = false;

/// 冷启动后首次进入代理页时提醒
void maybeShowProxyBeginnerNotice() {
  if (_proxyNoticeShown) return;
  if (globalState.navigatorKey.currentState == null) return;
  _proxyNoticeShown = true;
  _showBeginnerNotice(proxyBeginnerNoticeContent);
}

/// 冷启动后首次进入更多（安卓）/ 设置（桌面）时提醒
void maybeShowSettingsBeginnerNotice() {
  if (_settingsNoticeShown) return;
  if (globalState.navigatorKey.currentState == null) return;
  _settingsNoticeShown = true;
  _showBeginnerNotice(settingsBeginnerNoticeContent);
}

void _showBeginnerNotice(String content) {
  // 等当前页面切换的这一帧渲染完再弹，避免和 Tab 动画抢帧。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (globalState.navigatorKey.currentState == null) return;
    globalState.showCommonDialog(
      child: Builder(
        builder: (context) => CommonDialog(
          title: '注意',
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('我知道了'),
            ),
          ],
          child: Text(content, style: const TextStyle(height: 1.6)),
        ),
      ),
    );
  });
}

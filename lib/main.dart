import 'dart:async';
import 'dart:io';

import 'package:bett_box/plugins/clipboard_ext.dart';
import 'package:bett_box/plugins/service.dart';
import 'package:bett_box/state.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'application.dart';
import 'clash/core.dart';
import 'common/common.dart';
import 'common/external_control.dart';
import 'models/models.dart';

const _bootLogChannel = MethodChannel('nexto/bootlog');

void _bootLog(String msg) {
  try {
    _bootLogChannel.invokeMethod('log', {'msg': msg});
  } catch (_) {}
}

Future<void> main(List<String> args) async {
  _bootLog('dart main() start');
  // 上次崩溃记录（原生未捕获异常 / Dart 启动异常）：本次先展示，便于反馈。
  for (final name in const ['nexto_native_crash.txt', 'nexto_crash.txt']) {
    final file = File('${Directory.systemTemp.path}/$name');
    try {
      if (file.existsSync()) {
        final content = file.readAsStringSync();
        file.deleteSync();
        if (content.trim().isNotEmpty) {
          runApp(
            _StartupErrorApp(
              message: '上次崩溃记录：$name',
              detail: content,
              onContinue: () => _bootstrap(args),
            ),
          );
          return;
        }
      }
    } catch (_) {}
  }

  try {
    await _bootstrap(args);
  } catch (e, st) {
    try {
      File('${Directory.systemTemp.path}/nexto_crash.txt')
          .writeAsStringSync('${DateTime.now()}\n$e\n$st', flush: true);
    } catch (_) {}
    // 启动阶段异常直接显示在屏幕上，便于定位闪退原因（release 下也会显示）。
    runApp(_StartupErrorApp(message: '$e', detail: '$st'));
  }
}

Future<void> _bootstrap(List<String> args) async {
  _bootLog('_bootstrap start');
  globalState.isService = false;
  WidgetsFlutterBinding.ensureInitialized();
  _bootLog('binding initialized');

  if (system.isDesktop &&
      (args.contains('--exit') || args.contains('--restart'))) {
    final command = args.contains('--exit') ? 'exit' : 'restart';
    await _sendControlCommand(command);
    exit(0);
  }

  if (system.isMacOS || appPath.isPortable) {
    final acquire = await singleInstanceLock.acquire();
    if (!acquire) {
      commonPrint.warn('Another instance is running, exiting');
      if (!appPath.isPortable) {
        await _sendControlCommand('show');
        await Future.delayed(const Duration(milliseconds: 100));
      }
      exit(0);
    }
  }

  PaintingBinding.instance.imageCache.maximumSizeBytes = 50 * 1024 * 1024;

  final version = await system.version;
  _bootLog('version=$version, initApp/preload begin');
  await Future.wait([
    globalState.initApp(version),
    clashCore.preload(),
    loadBundledRouteIcons(),
  ]);
  _bootLog('initApp/preload done');

  await _runApp();
  _bootLog('_runApp done');
}

Future<void> _sendControlCommand(String command) async {
  for (int i = 0; i < 5; i++) {
    try {
      await ExternalControl.sendCommand(command);
      commonPrint.log('Sent $command to running instance');
      return;
    } catch (e) {
      if (i == 4) {
        commonPrint.warn('Send $command to running instance failed: $e');
        return;
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }
  }
}

Future<void> _runApp() async {
  if (system.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  await android?.init();

  await window?.init();
  if (system.isWindows) {
    clipboardExt.init();
  }
  HttpOverrides.global = BettboxHttpOverrides();
  runApp(ProviderScope(retry: (_, _) => null, child: const Application()));
}

@pragma('vm:entry-point')
Future<void> _coldStart() async {
  globalState.isService = true;
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await globalState.init();
    await ClashCore.initGeo();
    await clashCore.clashInterface.init(
      InitParams(
        homeDir: await appPath.homeDirPath,
        version: await system.version,
      ),
    );
    await globalState.syncColdStart(runScript: true);
  } catch (e) {
    commonPrint.error('Cold start build failed: $e', module: 'Service');
  } finally {
    await service?.coldStartReady();
  }
}

class _StartupErrorApp extends StatelessWidget {
  const _StartupErrorApp({
    required this.message,
    required this.detail,
    this.onContinue,
  });

  final String message;
  final String detail;

  /// 有崩溃记录时允许跳过提示直接进入应用，避免用户被卡在错误页。
  final Future<void> Function()? onContinue;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: const Color(0xFF111318),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '启动失败',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText(
                  message,
                  style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 14),
                ),
                const SizedBox(height: 16),
                SelectableText(
                  detail,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
                if (onContinue != null) ...[
                  const SizedBox(height: 20),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () async {
                        try {
                          await onContinue!();
                        } catch (e, st) {
                          runApp(
                            _StartupErrorApp(message: '$e', detail: '$st'),
                          );
                        }
                      },
                      child: const Text('继续使用'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

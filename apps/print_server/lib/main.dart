import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:print_share/print_share.dart';
import 'package:window_manager/window_manager.dart';

import 'central_signal.dart';
import 'home_screen.dart';
import 'share_state.dart';
import 'tray.dart';
import 'updater.dart';
import 'windows_system.dart';

const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.1.0');

/// API da central, para a atualização automática (vazio: sem atualização, como no desenvolvimento).
const apiUrl = String.fromEnvironment('API_URL');

/// Suri Impressão: compartilha as impressoras deste computador com os PDVs da loja.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final folder = await getApplicationSupportDirectory();
  final system = WindowsSystem(Directory('${folder.path}${Platform.pathSeparator}spool'));
  final state = ShareState(
    system: system,
    file: File('${folder.path}${Platform.pathSeparator}config.json'),
    name: Platform.localHostname,
    version: appVersion,
  );
  await state.load();
  final server = PrintShareServer(state);
  state.onNewCode = server.resetLock;
  String? startError;
  try {
    await server.start();
  } on SocketException {
    startError = 'A porta $printSharePort já está em uso: o Suri Impressão já deve estar aberto neste computador.';
  }
  if (apiUrl.isNotEmpty) CentralSignal(apiUrl: apiUrl, state: state).start();
  final startup = ValueNotifier(Platform.isWindows && system.startsWithWindows);
  startup.addListener(() => system.startsWithWindows = startup.value);
  final updater = apiUrl.isEmpty
      ? null
      : AppUpdater(
          apiUrl: apiUrl,
          currentVersion: appVersion,
          directory: Directory('${folder.path}${Platform.pathSeparator}updates'),
          lastJobAt: () => state.jobs.firstOrNull?.at,
          windowVisible: Platform.isWindows ? windowManager.isVisible : null,
        );
  final windowWasOpen = await updater?.resume() ?? false;
  runApp(PrintServerApp(
    home: HomeScreen(
      state: state,
      addresses: await localAddresses(),
      startError: startError,
      startsWithWindows: Platform.isWindows ? startup : null,
      updater: updater,
    ),
  ));
  // Perto do relógio: fechar a janela não para o compartilhamento. Na entrada do Windows, só o ícone.
  // Depois de atualizar, a janela que estava aberta volta aberta.
  if (Platform.isWindows) {
    await TrayKeeper(onExit: server.stop, onOpen: updater?.opened).start(hidden: args.contains('--minimizado') && !windowWasOpen);
  }
  updater?.start();
}

class PrintServerApp extends StatelessWidget {
  const PrintServerApp({super.key, required this.home});

  final Widget home;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Suri Impressão',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Tones.ink), useMaterial3: true),
    home: home,
  );
}

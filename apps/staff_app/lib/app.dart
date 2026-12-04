import 'package:flutter/material.dart';

import 'api.dart';
import 'errors.dart';
import 'format.dart';
import 'screens.dart';
import 'session.dart';

/// Em que ponto o app está.
enum Stage { loading, offline, updateRequired, login, changePassword, home }

/// Estado do app: a sessão, quem entrou e para onde a tela vai. As telas chamam a central por
/// [call], que cuida da sessão vencida.
class AppController extends ChangeNotifier {
  AppController({required this.api, required this.store, required this.version});

  final StaffApi api;
  final SessionStore store;

  /// Versão deste app (a do build).
  final String version;

  Stage stage = Stage.loading;
  StaffUser? user;
  AppFailure? failure;
  bool busy = false;
  String? _token;

  void _go(Stage next, {AppFailure? error}) {
    stage = next;
    failure = error;
    busy = false;
    notifyListeners();
  }

  /// Abertura: confere a versão mínima e retoma a sessão guardada.
  Future<void> start() async {
    _go(Stage.loading);
    try {
      if (isNewerVersion(await api.minVersion(), version)) return _go(Stage.updateRequired, error: AppFailure.updateRequired);
    } on AppFailure {
      // Sem resposta sobre a versão: segue; a central recusa o que não puder atender.
    }
    final token = await store.read();
    if (token == null || token.isEmpty) return _go(Stage.login);
    _token = token;
    await _loadUser();
  }

  Future<void> _loadUser() async {
    try {
      final loaded = await api.me(_token!);
      user = loaded;
      _go(loaded.mustChangePassword ? Stage.changePassword : Stage.home);
    } on AppFailure catch (error) {
      if (error.sessionExpired) {
        await _forget();
        return _go(Stage.login, error: error);
      }
      if (error.mustChangePassword) return _go(Stage.changePassword);
      // Sem internet na abertura: a sessão continua guardada e a pessoa tenta de novo.
      _go(Stage.offline, error: error);
    }
  }

  Future<void> _forget() async {
    _token = null;
    user = null;
    await store.clear();
  }

  Future<void> login(String email, String password) async {
    if (busy) return;
    busy = true;
    failure = null;
    notifyListeners();
    try {
      final session = await api.login(email.trim(), password);
      _token = session.token;
      await store.write(session.token);
      await _loadUser();
    } on AppFailure catch (error) {
      _go(Stage.login, error: error);
    }
  }

  /// Troca a senha (obrigatória no primeiro acesso ou depois de uma redefinição).
  Future<void> changePassword(String current, String next) async {
    final token = _token;
    if (busy || token == null) return;
    busy = true;
    failure = null;
    notifyListeners();
    try {
      await api.changePassword(token, current, next);
      await _loadUser();
    } on AppFailure catch (error) {
      if (error.sessionExpired) {
        await _forget();
        return _go(Stage.login, error: error);
      }
      _go(Stage.changePassword, error: error);
    }
  }

  Future<void> logout() async {
    final token = _token;
    await _forget();
    _go(Stage.login);
    if (token != null) {
      try {
        await api.logout(token);
      } on AppFailure {
        // A sessão já saiu do celular; na central ela vence sozinha.
      }
    }
  }

  /// Chamada de uma tela à central com a sessão atual. Sessão vencida ou senha a trocar levam para
  /// a tela certa; o erro segue para a tela mostrar.
  Future<T> call<T>(Future<T> Function(String token) request) async {
    final token = _token;
    if (token == null) throw AppFailure.unexpected;
    try {
      return await request(token);
    } on AppFailure catch (error) {
      if (error.sessionExpired) {
        await _forget();
        _go(Stage.login, error: error);
      } else if (error.mustChangePassword) {
        _go(Stage.changePassword);
      }
      rethrow;
    }
  }
}

const suriOrange = Color(0xFFC8401F);

class StaffApp extends StatefulWidget {
  const StaffApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<StaffApp> createState() => _StaffAppState();
}

class _StaffAppState extends State<StaffApp> {
  final _navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
    widget.controller.start();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChange);
    super.dispose();
  }

  /// Saiu do início (sessão vencida, sair): as telas abertas por cima fecham.
  void _onChange() {
    if (widget.controller.stage != Stage.home) _navigator.currentState?.popUntil((route) => route.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Suri Equipe',
      navigatorKey: _navigator,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: suriOrange, primary: suriOrange),
        scaffoldBackgroundColor: const Color(0xFFF6F1EA),
        cardTheme: const CardThemeData(color: Colors.white, elevation: 1, margin: EdgeInsets.zero),
        inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder(), filled: true, fillColor: Colors.white),
      ),
      home: ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final controller = widget.controller;
          return switch (controller.stage) {
            Stage.loading => const LoadingScreen(),
            Stage.offline => MessageScreen(failure: controller.failure!, retry: controller.start),
            Stage.updateRequired => MessageScreen(failure: controller.failure!, retry: controller.start),
            Stage.login => LoginScreen(controller: controller),
            Stage.changePassword => ChangePasswordScreen(controller: controller),
            Stage.home => HomeScreen(controller: controller),
          };
        },
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';

import 'api.dart';
import 'calls.dart';
import 'device.dart';
import 'errors.dart';
import 'format.dart';
import 'location.dart';
import 'media.dart';
import 'push.dart';
import 'releases.dart';
import 'sales_alerts.dart';
import 'scanner.dart';
import 'schedule.dart';
import 'screens.dart';
import 'session.dart';
import 'support.dart';
import 'tasks.dart';
import 'updater.dart';
import 'usage.dart';

/// Em que ponto o app está.
enum Stage { loading, offline, updateRequired, login, changePassword, home }

/// De quanto em quanto tempo o app consulta os pedidos de liberação enquanto está aberto.
Duration releasePollInterval = const Duration(seconds: 5);

/// Estado do app: a sessão, quem entrou e para onde a tela vai. As telas chamam a central por
/// [call], que cuida da sessão vencida.
class AppController extends ChangeNotifier {
  AppController({
    required this.api,
    required this.store,
    required this.version,
    required this.devices,
    required this.biometrics,
    required this.locator,
    this.alerter = const SilentAlerter(),
    this.scanner = cameraScanner,
    this.qrScanner = cameraQrScanner,
    this.updater = const NoUpdater(),
    this.media = const NoMedia(),
    this.attachmentBuilder = deviceAttachment,
    this.push = const NoPush(),
    this.callEngine = _noCallEngine,
    this.deviceName = 'Celular Android',
  });

  final StaffApi api;
  final SessionStore store;
  final DeviceStore devices;
  final Biometrics biometrics;
  final Locator locator;
  final Alerter alerter;

  /// Leitor de código de barras das telas de leitura (a câmera do celular).
  final ScannerBuilder scanner;

  /// Leitor do QR Code de vínculo de "Minha conta", na tela de entrada.
  final ScannerBuilder qrScanner;

  /// Atualização do app (download e instalação do APK liberado).
  final AppUpdater updater;

  /// Câmera, galeria e microfone para os anexos do suporte.
  final SupportMedia media;

  /// Como o anexo de uma mensagem do suporte aparece (imagem, áudio, vídeo).
  final AttachmentBuilder attachmentBuilder;

  /// Aviso com o app fechado (mensagem do suporte, pedido de liberação).
  final PushService push;

  /// A parte do celular nas chamadas de áudio e vídeo do suporte (microfone, câmera e conexão).
  final CallEngineFactory callEngine;

  /// A chamada com o suporte em andamento nesta tela (nulo: nenhuma).
  CallSession? activeCall;

  /// Chamada do suporte tocando, ainda não mostrada; quem abre a tela é o app, por [takeIncomingCall].
  Map<String, dynamic>? _incomingCall;
  final _shownCalls = <String>{};

  /// Nome com que este aparelho aparece na central.
  final String deviceName;

  /// Versão deste app (a do build).
  final String version;

  Stage stage = Stage.loading;
  StaffUser? user;
  AppFailure? failure;
  bool busy = false;
  String? _token;

  /// Versão nova já baixada e conferida, pronta para instalar (nulo: não há).
  String? updateVersion;
  String? _updateFile;

  /// Baixando ou abrindo a instalação a pedido da pessoa.
  bool updating = false;
  AppFailure? updateFailure;
  bool _checkingUpdate = false;
  DateTime? _updateCheckedAt;

  /// Pedidos de liberação aguardando a resposta desta pessoa e os respondidos recentes.
  List<Map<String, dynamic>> pendingReleases = const [];
  List<Map<String, dynamic>> recentReleases = const [];

  /// Erro da última consulta de pedidos (null: deu certo).
  AppFailure? releasesFailure;
  bool releasesLoaded = false;

  /// Mensagens do suporte que a pessoa ainda não leu (selo do atalho).
  int supportUnread = 0;

  /// A pessoa tocou num aviso: a tela a abrir ([pushSupport] ou [pushRelease]). Quem abre é o app,
  /// por [takeOpenRequest].
  String? _openRequest;
  bool _pushListening = false;

  /// As notificações do app estão desligadas neste celular (o início mostra como ligar).
  bool pushBlocked = false;
  bool _pushStarting = false;

  /// A central já tem o endereço de aviso deste aparelho nesta sessão.
  bool _pushRegistered = false;
  final _pushSubscriptions = <StreamSubscription<String>>[];

  /// O app está na frente (com ele no fundo, as telas param de consultar).
  bool get foreground => _foreground;

  /// Chave deste aparelho, quando a pessoa ativou a liberação por digital ou rosto.
  DeviceKey? device;
  final _seenReleases = <String>{};
  Timer? _poll;
  bool _polling = false;
  bool _foreground = true;

  void _go(Stage next, {AppFailure? error}) {
    final entering = next == Stage.home && stage != Stage.home;
    stage = next;
    failure = error;
    busy = false;
    notifyListeners();
    if (entering) unawaited(_enterHome());
    _schedule();
  }

  /// No início (e com o app na frente), consulta os pedidos de liberação de tempos em tempos.
  void _schedule() {
    final wanted = stage == Stage.home && _foreground;
    if (!wanted) {
      _poll?.cancel();
      _poll = null;
    } else {
      _poll ??= Timer.periodic(releasePollInterval, (_) {
        unawaited(refreshReleases());
        unawaited(refreshSupport());
      });
    }
  }

  /// O app foi para o fundo ou voltou para a frente.
  void setForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    _schedule();
    if (value && stage == Stage.home) {
      unawaited(_recheckPush());
      unawaited(refreshReleases());
      unawaited(refreshSupport());
    }
    // De volta à frente: confere de novo se saiu versão (no máximo uma vez por hora).
    if (value && (_updateCheckedAt == null || DateTime.now().difference(_updateCheckedAt!) > const Duration(hours: 1))) {
      unawaited(checkUpdate());
    }
  }

  Future<void> _enterHome() async {
    final stored = await devices.read();
    // A chave guardada só vale para quem a criou.
    device = stored != null && stored.userId == user?.id ? stored : null;
    notifyListeners();
    unawaited(refreshSupport());
    _pushRegistered = false;
    unawaited(_startPush());
    await refreshReleases();
  }

  /// Liga os avisos com o app fechado e informa à central o endereço deste aparelho, preso à sessão.
  /// Sem aviso neste aparelho (ou sem internet agora), o app segue igual.
  Future<void> _startPush() async {
    if (_pushStarting) return;
    _pushStarting = true;
    try {
      await _connectPush();
    } finally {
      _pushStarting = false;
    }
    await _checkPushBlocked();
  }

  /// De volta ao app: as notificações podem ter sido ligadas (ou desligadas) nas configurações, e o
  /// endereço que não chegou à central vai agora.
  Future<void> _recheckPush() async {
    // A pergunta de permissão do Android também tira o app da frente: quem está ligando termina sozinho.
    if (_pushStarting) return;
    await _checkPushBlocked();
    if (!pushBlocked && !_pushRegistered) await _startPush();
  }

  Future<void> _checkPushBlocked() async {
    final blocked = await push.blocked();
    if (blocked == pushBlocked) return;
    pushBlocked = blocked;
    if (stage == Stage.home) notifyListeners();
  }

  Future<void> _connectPush() async {
    if (!_pushListening) {
      _pushListening = true;
      _pushSubscriptions
        ..add(push.addressChanges.listen((address) => unawaited(_registerPush(address))))
        ..add(push.opened.listen(_requestOpen))
        ..add(push.received.listen((_) {
          unawaited(refreshReleases());
          unawaited(refreshSupport());
        }));
      final initial = await push.initialKind();
      if (initial != null) _requestOpen(initial);
    }
    final address = await push.start();
    if (address != null) await _registerPush(address);
  }

  Future<void> _registerPush(String address) async {
    if (stage != Stage.home) return;
    try {
      await call((token) => api.registerPushDevice(token, address));
      _pushRegistered = true;
    } on AppFailure {
      // Na próxima abertura o app informa de novo.
    }
  }

  void _requestOpen(String kind) {
    // Aviso de chamada: a tela de atender abre assim que a consulta achar a chamada tocando.
    if (kind == pushCall) {
      unawaited(refreshSupport());
      return;
    }
    _openRequest = kind;
    notifyListeners();
  }

  /// A chamada do suporte que está tocando e ainda não foi mostrada (uma vez só).
  Map<String, dynamic>? takeIncomingCall() {
    if (stage != Stage.home || activeCall != null) return null;
    final call = _incomingCall;
    _incomingCall = null;
    return call;
  }

  /// A tela pedida pelo toque num aviso, uma vez só e só com a pessoa dentro do app.
  String? takeOpenRequest() {
    if (stage != Stage.home) return null;
    final kind = _openRequest;
    _openRequest = null;
    return kind;
  }

  @override
  void dispose() {
    for (final subscription in _pushSubscriptions) {
      unawaited(subscription.cancel());
    }
    _poll?.cancel();
    super.dispose();
  }

  /// Atualiza o selo de mensagens do suporte (só para quem conversa com o suporte). Falha não aparece:
  /// a tela do suporte mostra o erro quando a pessoa abre.
  Future<void> refreshSupport() async {
    if (stage != Stage.home || !(user?.can('support.chat') ?? false)) return;
    try {
      final unread = await call(api.supportUnread);
      if (unread != supportUnread) {
        supportUnread = unread;
        notifyListeners();
      }
    } on AppFailure {
      // Fica o que estava.
    }
    await _checkIncomingCall();
  }

  /// O suporte está chamando? Cada chamada abre a tela de atender uma vez só.
  Future<void> _checkIncomingCall() async {
    if (activeCall != null) return;
    try {
      final ringing = await call(api.supportCall);
      if (ringing == null || activeCall != null || stage != Stage.home) return;
      final id = ringing['id'];
      if (id is! String || ringing['status'] != 'ringing' || ringing['fromSupport'] != true || !_shownCalls.add(id)) return;
      _incomingCall = ringing;
      notifyListeners();
    } on AppFailure {
      // A próxima consulta confere de novo.
    }
  }

  void _clearReleases() {
    pendingReleases = const [];
    recentReleases = const [];
    releasesFailure = null;
    releasesLoaded = false;
    device = null;
    supportUnread = 0;
    _seenReleases.clear();
  }

  /// Busca os pedidos de liberação; pedido novo na lista toca o aviso.
  Future<void> refreshReleases() async {
    if (_polling || stage != Stage.home) return;
    _polling = true;
    try {
      final data = await call(api.releaseRequests);
      List<Map<String, dynamic>> list(String key) => [for (final item in data[key] as List? ?? const []) item as Map<String, dynamic>];
      pendingReleases = list('pending');
      recentReleases = list('recent');
      releasesFailure = null;
      releasesLoaded = true;
      final ids = {for (final item in pendingReleases) item['id'] as String};
      if (ids.difference(_seenReleases).isNotEmpty) alerter.alert();
      _seenReleases
        ..clear()
        ..addAll(ids);
    } on AppFailure catch (error) {
      releasesFailure = error;
    } finally {
      _polling = false;
    }
    if (stage == Stage.home) notifyListeners();
  }

  /// Registra a presença: lê a posição do celular agora e manda para a central, que confere o raio
  /// da filial. Devolve a resposta da central (status "registered" ou "outside").
  Future<Map<String, dynamic>> registerPresence() async {
    final fix = await locator.current();
    final id = newDeviceId();
    return call((token) => api.registerAttendance(token, id: id, fix: fix));
  }

  /// Autoriza este aparelho a liberar com a digital ou o rosto. A senha confirma na central.
  Future<void> enableBiometrics(String password) async {
    final current = user;
    if (current == null) throw AppFailure.unexpected;
    if (!await biometrics.available()) throw AppFailure.biometricsUnavailable;
    final created = (userId: current.id, id: newDeviceId(), key: newDeviceKey());
    await call((token) => api.registerDevice(token, id: created.id, name: deviceName, key: created.key, password: password));
    await devices.write(created);
    device = created;
    notifyListeners();
  }

  /// Remove a autorização deste aparelho, na central e no celular.
  Future<void> disableBiometrics() async {
    final current = device;
    if (current == null) return;
    try {
      await call((token) => api.revokeDevice(token, current.id));
    } on AppFailure catch (error) {
      // A central já não conhece o aparelho: basta apagar do celular.
      if (error.code != 'FA006') rethrow;
    }
    await devices.clear();
    device = null;
    notifyListeners();
  }

  /// Motivos padrão da tela [place] e o que já vem marcado nela. A central não respondeu: nenhum, e o
  /// campo é só de digitar.
  Future<({List<String> texts, String? preset})> standardReasons(String place, {int maxLength = 500}) async {
    final texts = <String>[];
    String? preset;
    try {
      for (final item in await call(api.standardReasons)) {
        final reason = item['reason'];
        final places = item['places'];
        if (reason is! String || reason.length > maxLength) continue;
        if (places is! List || !(places.contains('*') || places.contains(place))) continue;
        texts.add(reason);
        final defaults = item['default_places'];
        if (defaults is List && defaults.contains(place)) preset = reason;
      }
    } on AppFailure {
      return (texts: const <String>[], preset: null);
    }
    return (texts: texts, preset: preset);
  }

  /// Responde um pedido de liberação. Com [password], confirma pela senha; sem ela, pela digital
  /// ou rosto deste aparelho.
  Future<void> answerRelease(String id, {required bool approve, String? reason, String? password}) async {
    if (password != null) {
      await call((token) => api.answerRelease(token, id, approve: approve, reason: reason, password: password));
    } else {
      final current = device;
      if (current == null || !await biometrics.available()) throw AppFailure.biometricsUnavailable;
      if (!await biometrics.confirm(approve ? 'Confirme para aprovar a liberação' : 'Confirme para recusar o pedido')) {
        throw AppFailure.biometricsRejected;
      }
      try {
        await call((token) => api.answerRelease(token, id, approve: approve, reason: reason, deviceId: current.id, deviceKey: current.key));
      } on AppFailure catch (error) {
        if (error.deviceRevoked) {
          // A senha mudou ou o aparelho foi removido: a chave guardada não serve mais.
          await devices.clear();
          device = null;
          notifyListeners();
        }
        rethrow;
      }
    }
    await refreshReleases();
  }

  /// Procura versão nova e a baixa em segundo plano; a instalação fica para quando a pessoa tocar
  /// (nunca no meio de uma tarefa). Falha aqui não incomoda: tenta de novo na próxima abertura.
  /// Devolve o erro do download, para quem pediu a atualização na hora.
  Future<AppFailure?> checkUpdate() async {
    if (_checkingUpdate) return null;
    _checkingUpdate = true;
    _updateCheckedAt = DateTime.now();
    try {
      final release = await api.latestRelease();
      if (release == null || !isNewerVersion(release.version, version)) return null;
      if (updateVersion == release.version && _updateFile != null) return null;
      _updateFile = await updater.download(release);
      updateVersion = release.version;
      notifyListeners();
      return null;
    } on AppFailure catch (error) {
      return error;
    } finally {
      _checkingUpdate = false;
    }
  }

  /// A pessoa tocou em atualizar: baixa (se ainda não baixou) e abre a instalação do Android.
  Future<void> installUpdate() async {
    if (updating) return;
    updating = true;
    updateFailure = null;
    notifyListeners();
    try {
      if (_updateFile == null) {
        final error = await checkUpdate();
        if (error != null) throw error;
      }
      final file = _updateFile;
      // Nada para instalar: a central não tem versão mais nova liberada.
      if (file == null) throw AppFailure.updateDownloadFailed;
      await updater.install(file);
    } on AppFailure catch (error) {
      updateFailure = error;
    } finally {
      updating = false;
      notifyListeners();
    }
  }

  /// Abertura: confere a versão mínima e retoma a sessão guardada.
  Future<void> start() async {
    _go(Stage.loading);
    unawaited(checkUpdate());
    try {
      if (isNewerVersion(await api.minVersion(), version)) return _go(Stage.updateRequired, error: AppFailure.updateRequired);
    } on AppFailure {
      // Sem resposta sobre a versão: segue; a central recusa o que não puder atender.
    }
    final token = await store.read();
    if (token == null || token.isEmpty) {
      final link = _pendingLink;
      _pendingLink = null;
      _go(Stage.login);
      if (link != null) await loginWithCode(link);
      return;
    }
    _pendingLink = null;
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
    _clearReleases();
    _openRequest = null;
    _incomingCall = null;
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

  /// Código de vínculo que chegou pelo QR Code antes de o app saber se há sessão.
  String? _pendingLink;

  /// Entra com o código de vínculo gerado em "Minha conta", na retaguarda.
  Future<void> loginWithCode(String code) async {
    final typed = code.trim();
    if (busy || typed.isEmpty) return;
    busy = true;
    failure = null;
    notifyListeners();
    try {
      final session = await api.linkLogin(typed);
      _token = session.token;
      await store.write(session.token);
      await _loadUser();
    } on AppFailure catch (error) {
      _go(Stage.login, error: error);
    }
  }

  /// O celular abriu o app pelo QR Code de vínculo ([link] é o endereço recebido). Na tela de
  /// entrada, entra na hora; durante a abertura, espera saber se há sessão. Com alguém já dentro,
  /// não troca de conta: para vincular outra pessoa, é preciso sair antes.
  /// Devolve true quando o endereço era um vínculo.
  bool receiveLink(String link) {
    final uri = Uri.tryParse(link);
    final code = uri?.queryParameters['codigo']?.trim() ?? '';
    if (uri == null || !uri.path.endsWith('/vincular') || code.isEmpty) return false;
    if (stage == Stage.login) {
      unawaited(loginWithCode(code));
    } else if (stage == Stage.loading) {
      _pendingLink = code;
    }
    return true;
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
    final authorized = device;
    await _forget();
    // Sair desfaz a autorização do aparelho: quem entrar depois ativa de novo com a própria senha.
    await devices.clear();
    _go(Stage.login);
    if (token != null) {
      try {
        if (authorized != null) await api.revokeDevice(token, authorized.id);
      } on AppFailure {
        // A chave já saiu do celular; sem ela, o registro na central não libera nada.
      }
      try {
        // O aparelho para de receber avisos desta pessoa.
        await api.unregisterPushDevice(token);
      } on AppFailure {
        // Encerrada a sessão, a central já não avisa este aparelho.
      }
      try {
        await api.logout(token);
      } on AppFailure {
        // A sessão já saiu do celular; na central ela vence sozinha.
      }
    }
  }

  /// Onde baixar o anexo de uma mensagem do suporte, com a sessão atual.
  SupportAttachment? supportAttachment({required String messageId, required String kind, int? durationSeconds}) {
    final token = _token;
    return token == null ? null : api.supportAttachment(token, messageId: messageId, kind: kind, durationSeconds: durationSeconds);
  }

  /// Onde baixar o anexo de uma tarefa (nulo: sem sessão).
  SupportAttachment? taskAttachment({required String fileId, required String kind}) {
    final token = _token;
    return token == null ? null : api.taskAttachment(token, fileId: fileId, kind: kind);
  }

  /// Conta uma tela aberta (uso do sistema). Sem internet ou com a sessão vencida, não conta: nada
  /// aqui chega à pessoa nem muda a tela.
  void countScreen(String screen) {
    final token = _token;
    if (token != null) api.recordScreen(token, screen).ignore();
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

CallEngine _noCallEngine() => const NoCallEngine();

const suriOrange = Color(0xFFC8401F);

class StaffApp extends StatefulWidget {
  const StaffApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<StaffApp> createState() => _StaffAppState();
}

class _StaffAppState extends State<StaffApp> with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();
  late final _usage = UsageObserver(widget.controller.countScreen);
  bool _atHome = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_onChange);
    widget.controller.setForeground(true);
    widget.controller.start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onChange);
    // App fechado: para de consultar os pedidos.
    widget.controller.setForeground(false);
    super.dispose();
  }

  /// O Android entregou um endereço com o app aberto (o QR Code de vínculo lido pela câmera).
  /// Sempre "tratado": o app não tem outras telas com endereço, e nada é empilhado por fora.
  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async {
    widget.controller.receiveLink(routeInformation.uri.toString());
    return true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => widget.controller.setForeground(state == AppLifecycleState.resumed);

  /// Saiu do início (sessão vencida, sair): as telas abertas por cima fecham.
  void _onChange() {
    final controller = widget.controller;
    // O início não é uma rota: conta quando a pessoa chega nele, ao abrir o app ou entrar.
    final home = controller.stage == Stage.home;
    if (home && !_atHome) controller.countScreen('inicio');
    _atHome = home;
    if (controller.stage != Stage.home) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
      return;
    }
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    // Toque num aviso: abre a tela dele por cima do início.
    final kind = controller.takeOpenRequest();
    final Widget? screen = switch (kind) {
      pushSupport when controller.user?.can('support.chat') ?? false => SupportScreen(controller: controller),
      pushRelease => ReleasesScreen(controller: controller),
      pushTask => TasksScreen(controller: controller),
      pushSchedule => ScheduleScreen(controller: controller),
      pushSalesAlert when controller.user?.can('sales.view') ?? false => SalesAlertsScreen(controller: controller),
      _ => null,
    };
    if (screen != null && controller.activeCall == null) {
      navigator.popUntil((route) => route.isFirst);
      navigator.push(screenRoute<void>(screen));
    }
    // O suporte está chamando: a tela de atender abre por cima do que estiver aberto.
    final incoming = controller.takeIncomingCall();
    if (incoming != null) {
      navigator.push(screenRoute<void>(CallScreen(session: CallSession.incoming(controller, incoming))));
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Suri Equipe',
      navigatorKey: _navigator,
      navigatorObservers: [_usage],
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: suriOrange, primary: suriOrange),
        scaffoldBackgroundColor: const Color(0xFFF6F1EA),
        cardTheme: const CardThemeData(color: Colors.white, elevation: 1, margin: EdgeInsets.zero),
        inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder(), filled: true, fillColor: Colors.white),
      ),
      // O app tem uma tela só na base. Um endereço na abertura é o QR Code de vínculo: o código
      // segue para o controlador e a base continua a mesma.
      onGenerateInitialRoutes: (initialRoute) {
        widget.controller.receiveLink(initialRoute);
        return [_base()];
      },
      onGenerateRoute: (_) => _base(),
    );
  }

  Route<void> _base() => MaterialPageRoute<void>(settings: const RouteSettings(name: '/'), builder: (context) => _home());

  Widget _home() {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        return switch (controller.stage) {
          Stage.loading => const LoadingScreen(),
          Stage.offline => MessageScreen(failure: controller.failure!, retry: controller.start),
          Stage.updateRequired => UpdateScreen(controller: controller),
          Stage.login => LoginScreen(controller: controller),
          Stage.changePassword => ChangePasswordScreen(controller: controller),
          Stage.home => HomeScreen(controller: controller),
        };
      },
    );
  }
}

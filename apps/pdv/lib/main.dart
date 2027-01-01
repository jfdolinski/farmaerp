import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart' show ValueListenable, kReleaseMode;
import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart' show SystemSound, SystemSoundType;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'core/app_environment.dart';
import 'core/device_label.dart';
import 'core/full_screen.dart';
import 'core/quiet_keyboard.dart';
import 'core/server_clock.dart';
import 'core/server_clock_watch.dart';
import 'ui/keyboard_button.dart';
import 'ui/pdv_scroll_behavior.dart';
import 'core/error_display.dart';
import 'core/local_logger.dart';
import 'core/screen_usage.dart';
import 'core/secret_store.dart';
import 'core/trace_id.dart';
import 'customers/customer_service.dart';
import 'face/face_camera.dart';
import 'scan/code_camera.dart';
import 'scan/mobile_code_camera.dart';
import 'scan/webcam_code_camera.dart';
import 'face/face_engine.dart';
import 'face/face_service.dart';
import 'fiscal/nfce_credentials.dart';
import 'fiscal/nfce_emitter.dart';
import 'fiscal/nfce_resend.dart';
import 'fiscal/nfce_retransmitter.dart';
import 'fiscal/sefaz.dart';
import 'local/local_database.dart';
import 'pos/table_layouts.dart';
import 'pos/danfe_printer.dart';
import 'pos/shared_printer.dart';
import 'pos/update_dialog.dart';
import 'update/pdv_updater.dart';
import 'customers/postal_service.dart';
import 'pos/display_settings.dart';
import 'pos/pdv_home.dart';
import 'pos/pos_auth.dart';
import 'pos/print_server_introduction.dart';
import 'pos/print_share_locator.dart';
import 'pos/pos_controller.dart';
import 'pos/product_images.dart';
import 'sync/sync_service.dart';
import 'terminal/terminal_api.dart';
import 'terminal/terminal_controller.dart';
import 'terminal/terminal_screen.dart';
import 'ui/edge_to_edge.dart';
import 'ui/fit_screen.dart';
import 'ui/table_layout.dart';
import 'ui/caps.dart';
import 'ui/exit_confirmation.dart';
import 'ui/login_image.dart';
import 'update/android_installer.dart';
import 'update/update_api.dart';
import 'update/update_service.dart';
import 'core/raise_window.dart';
import 'core/single_instance.dart';
import 'display/display_server.dart';
import 'update/update_signature.dart';

const _apiUrl = String.fromEnvironment(
  'API_URL',
  defaultValue: 'http://localhost:3001',
);
const _appVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.1.0',
);

Future<void> main() async {
  // Android: o teclado da tela só abre pelo botão.
  final keyboard = Platform.isAndroid ? QuietKeyboard() : null;
  if (keyboard == null) {
    WidgetsFlutterBinding.ensureInitialized();
  } else {
    QuietKeyboardBinding(keyboard);
    FullScreen().start();
  }

  // A hora das vendas é a do servidor; o cronômetro do Android e do Linux para com o aparelho dormindo.
  final clock = pdvClock = ServerClock(pausesAsleep: !Platform.isWindows);

  final dataDirectory = await getApplicationSupportDirectory();
  final logger = _createLogger(dataDirectory);
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    logger.error(
      'Erro na interface',
      traceId: newTraceId(),
      errorCode: 'FA000',
      error: details.exception,
      stackTrace: details.stack,
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    logger.error(
      'Erro inesperado',
      traceId: newTraceId(),
      errorCode: 'FA000',
      error: error,
      stackTrace: stack,
    );
    return true;
  };

  // Caixa e autoatendimento: uma janela só. Antes do banco local, da atualização e do tablet.
  final instance = SingleInstance(dataDirectory);
  final opening = await instance.open();
  if (opening == OpenDecision.blocked) {
    logger.info('PDV já estava aberto');
    if (raiseOtherWindow()) exit(0);
    runApp(const InvalidConfigurationApp(code: 'FA516'));
    return;
  }
  final firstWindow = opening == OpenDecision.first;

  logger.info(
    'PDV iniciado',
    fields: {'app_version': _appVersion, 'env': appEnvironment},
  );

  if (!isApiUrlAllowed(appEnvironment, _apiUrl)) {
    logger.error('Endereço da API não permitido', errorCode: 'FA010');
    runApp(const InvalidConfigurationApp());
    return;
  }

  final api = HttpTerminalApi(
    baseUrl: _apiUrl,
    logger: logger,
    onServerTime: (server, roundTrip) => clock.check(server, roundTrip: roundTrip),
  );
  final store = await createSecretStore(
    dataDirectory: dataDirectory,
    logger: logger,
  );
  final databaseFile = File('${dataDirectory.path}${Platform.pathSeparator}farmaerp.db');
  // Atualização automática: só no PDV instalado (build de release). O token vem do terminal,
  // criado mais abaixo.
  TerminalController? terminal;
  final updates = UpdateService(
    api: HttpUpdateApi(baseUrl: _apiUrl),
    accessToken: () => terminal == null ? Future.error(StateError('Terminal ainda não iniciado')) : terminal.accessToken(),
    directory: Directory('${dataDirectory.path}${Platform.pathSeparator}updates'),
    databaseFile: databaseFile,
    currentVersion: _appVersion,
    platform: kReleaseMode ? Platform.operatingSystem : 'desenvolvimento',
    publicKeys: configuredUpdateKeys(),
    installerCache: File(
      '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}installer${Platform.pathSeparator}Suri-PDV-Setup.exe',
    ),
    launch: (installer, arguments) async {
      if (Platform.isAndroid) return openAndroidInstaller(installer);
      await Process.start(installer, arguments, mode: ProcessStartMode.detached);
    },
    logger: logger,
  );
  await updates.load();

  final LocalDatabase database;
  try {
    database = await LocalDatabase.open(file: databaseFile, store: store, logger: logger);
  } catch (error, stack) {
    // Versão nova recém-instalada que não abriu o banco: volta para a anterior.
    if (updates.verifyingNewVersion) {
      if (await updates.rollback(error)) exit(0);
      runApp(const InvalidConfigurationApp(code: 'FA879'));
      return;
    }
    logger.error(
      'Banco local indisponível',
      traceId: newTraceId(),
      errorCode: 'FA957',
      error: error,
      stackTrace: stack,
    );
    runApp(const InvalidConfigurationApp(code: 'FA957'));
    return;
  }

  instance.saveProfile(database.terminalProfile);
  await updates.confirmApplied();
  // Próxima abertura: a versão já baixada é aplicada antes de começar a vender.
  // Só na primeira janela: o instalador fecharia a outra no meio do atendimento.
  if (firstWindow && updates.hasReady && !updates.confirmedByDevice) {
    database.close();
    await updates.apply();
    exit(0);
  }

  // Android: abre a instalação da versão baixada (o aparelho pede a confirmação), com o PDV aberto.
  Future<void> askInstall() async {
    try {
      await updates.apply();
    } catch (error) {
      logger.error('A instalação do Android não abriu', errorCode: 'FA399', error: error);
    }
  }

  // Avisos e erros sobem para a central pela outbox.
  logger.onEntry = (entry) => database.enqueueLog(entry, now: pdvNow());

  watchServerClock(clock, database, logger);

  // Imagem da tela de entrada: guardada no caixa para aparecer mesmo sem internet.
  final loginImage = LoginImageStore(
    directory: Directory('${dataDirectory.path}${Platform.pathSeparator}tela-entrada'),
    api: HttpLoginImageApi(baseUrl: _apiUrl),
    logger: logger,
  );
  await loginImage.load();
  // Imagens dos produtos vendidos por peso, para a tela de escolha.
  final productImages = ProductImageStore(
    directory: Directory('${dataDirectory.path}${Platform.pathSeparator}produtos-imagens'),
    download: httpProductImages(_apiUrl),
    logger: logger,
  );

  // NFC-e: o certificado e o CSC chegam cifrados para a chave deste caixa.
  final nfceCredentials = NfceCredentialService(api: api, database: database, store: store, logger: logger);
  final sefaz = SefazClient();
  late final TerminalController controller;
  // CEPs da cidade da loja: descem com internet, no máximo a cada 30 minutos.
  late final PostalService postal;
  DateTime? postalSyncedAt;
  // A NF-e de venda que ficou pendente e foi autorizada depois tem o DANFE impresso pelo caixa.
  PosController? posRef;
  final nfceRetransmitter = NfceRetransmitter(
    database: database,
    credentials: nfceCredentials,
    sefaz: sefaz,
    terminalId: () => controller.terminalId,
    logger: logger,
    onNfeAuthorized: (nfe) async => posRef?.printDanfe(nfe),
  );
  // Um emissor só: o do caixa e o dos pedidos de reenvio da retaguarda.
  final nfceEmitter = NfceEmitter(
    database: database,
    credentials: nfceCredentials,
    sefaz: sefaz,
    terminalId: () => controller.terminalId,
    appVersion: _appVersion,
    logger: logger,
    // Homologação: com a NFC-e desligada na filial, a venda sai com a nota simulada (sem Sefaz).
    simulate: appEnvironment == 'homologation',
  );
  final nfceResend = NfceResendProcessor(
    database: database,
    emitter: nfceEmitter,
    retransmitter: nfceRetransmitter,
    logger: logger,
  );

  // Suri Impressão pareado: se o endereço mudar, o PDV o reencontra na rede. A conferência não depende
  // de internet.
  final printLocator = PrintShareLocator(database: database, secrets: store);
  unawaited(printLocator.check());
  Timer.periodic(const Duration(minutes: 5), (_) => unawaited(printLocator.check()));
  final printServer = PrintServerIntroduction(
    database: database,
    locator: printLocator,
    send: (identity) async => api.introducePrintServer(accessToken: await controller.accessToken(), identity: identity),
  );

  controller = terminal = TerminalController(
    api: api,
    store: store,
    sync: SyncService(api: api, database: database, logger: logger),
    afterSync: (accessToken, terminalId, sign) async {
      instance.saveProfile(database.terminalProfile);
      await nfceCredentials.refresh(accessToken: accessToken, terminalId: terminalId, sign: sign);
      // Com internet: transmite as notas em contingência ou pendentes e, depois, atende os pedidos de
      // reenvio da retaguarda.
      unawaited(() async {
        await nfceRetransmitter.tick();
        await nfceResend.tick();
      }());
      // O Suri Impressão pareado aparece em Terminais na retaguarda.
      unawaited(printServer.tick().catchError((Object error) {
        logger.warn('Suri Impressão não foi apresentado à central', fields: {'err': error.toString()});
      }));
      // Com internet: confere se a imagem da tela de entrada mudou.
      unawaited(loginImage.refresh());
      unawaited(productImages.refresh(accessToken, database.weightImageIds));
      // Ao abrir, a primeira verificação de versão roda aqui, com o terminal já pronto.
      unawaited(updates.tickIfDue());
      // Só um intervalo: pelo relógio do aparelho, que não muda no acerto da hora.
      final now = DateTime.now();
      if (postalSyncedAt == null || now.difference(postalSyncedAt!) > const Duration(minutes: 30)) {
        postalSyncedAt = now;
        unawaited(postal.syncCity().then((_) {}, onError: (Object error) => logger.warn('CEPs da cidade não desceram', fields: {'err': error.toString()})));
      }
    },
    platform: Platform.operatingSystem,
    deviceName: deviceLabel(),
    appVersion: _appVersion,
    logger: logger,
  );
  postal = PostalService(api: api, database: database, accessToken: controller.accessToken);
  // Comprovante em PDF (sem impressora configurada) vai para os documentos do usuário.
  final documents = await getApplicationDocumentsDirectory();
  final pdfDirectory = Directory(
    '${documents.path}${Platform.pathSeparator}Suri${Platform.pathSeparator}comprovantes',
  );
  applyReceiptWidth(database);
  // Botão "Atualizar o PDV": instala na hora a versão já baixada (só na primeira janela).
  final updater = ServicePdvUpdater(service: updates, firstWindow: firstWindow, beforeApply: database.close, exit: () => exit(0));
  final pos = PosController(
    updater: updater,
    nfce: nfceEmitter,
    database: database,
    auth: PosAuth(database: database, logger: logger),
    printer: () => configuredPrinter(database, pdfDirectory, locator: printLocator),
    // DANFE A4 da NF-e de venda: cópia em Documentos\Suri\danfe e impressão pelo Windows.
    // Com uma A4 do servidor de impressão da loja escolhida, o DANFE vai para ela.
    danfePrinter: RoutedDanfePrinter(
      database: database,
      locator: printLocator,
      local: WindowsDanfePrinter(
        Directory('${documents.path}${Platform.pathSeparator}Suri${Platform.pathSeparator}danfe'),
      ),
    ),
    terminalNumber: () => controller.terminalNumber,
    // A venda sobe logo, sem esperar o próximo sinal de vida.
    onSaleSaved: () => unawaited(controller.tick()),
    // Fechamento de caixa: momento seguro para aplicar a atualização já baixada.
    onShiftClosed: () async {
      if (!firstWindow || !updates.hasReady) return;
      if (updates.confirmedByDevice) return askInstall();
      database.close();
      await updates.apply();
      exit(0);
    },
    customers: CustomerService(api: api, database: database, accessToken: controller.accessToken, logger: logger),
    postal: postal,
    deliveryFeeQuote: (data) async => api.deliveryFee(accessToken: await controller.accessToken(), data: data),
    fetchDeliveries: () async => api.deliveries(accessToken: await controller.accessToken()),
    webUrl: () async => api.webUrl(accessToken: await controller.accessToken()),
    fetchPurchaseRequests: (userId) async => api.purchaseRequests(accessToken: await controller.accessToken(), userId: userId),
    deliverPurchaseRequest: (requestId, userId) async =>
        api.deliverPurchaseRequest(accessToken: await controller.accessToken(), requestId: requestId, userId: userId),
    // Sempre no navegador do computador, fora do PDV: a venda em andamento continua na tela.
    openBrowser: (url) => launchUrl(url, mode: LaunchMode.externalApplication),
    correctDeliveryAddress: (deliveryId, userId, address, reference) async => api.correctDeliveryAddress(
      accessToken: await controller.accessToken(), deliveryId: deliveryId, userId: userId, address: address, reference: reference,
    ),
    claimDelivery: (deliveryId, sessionId) async =>
        api.claimDelivery(accessToken: await controller.accessToken(), deliveryId: deliveryId, cashSessionId: sessionId),
    networkStock: (productId) async => api.networkStock(accessToken: await controller.accessToken(), productId: productId),
    productSales: (productId, operatorId) async =>
        api.productSales(accessToken: await controller.accessToken(), operatorId: operatorId, productId: productId),
    competitorPrices: (productId, operatorId) async =>
        api.competitorPrices(accessToken: await controller.accessToken(), operatorId: operatorId, productId: productId),
    openQuotes: () async => api.openQuotes(accessToken: await controller.accessToken()),
    saleForReturn: (code) async => api.saleForReturn(accessToken: await controller.accessToken(), code: code),
    returnDocument: (code) async => api.returnDocument(accessToken: await controller.accessToken(), code: code),
    cancelNfce: (documentId, reason, supervisorId) async => api.cancelNfce(
      accessToken: await controller.accessToken(), documentId: documentId, reason: reason, supervisorId: supervisorId,
    ),
    searchSales: (userId, filter) async =>
        api.saleSearch(accessToken: await controller.accessToken(), userId: userId, filter: filter),
    fetchSaleDetail: (userId, kind, id) async =>
        api.saleSearchDetail(accessToken: await controller.accessToken(), userId: userId, kind: kind, id: id),
    fetchSalePrint: (userId, saleId, print) async =>
        api.saleSearchPrint(accessToken: await controller.accessToken(), userId: userId, saleId: saleId, print: print),
    separationCall: (path, body) async => api.separation(accessToken: await controller.accessToken(), path: path, body: body),
    releaseCall: (path, body) async => api.releaseRequest(accessToken: await controller.accessToken(), path: path, body: body),
    syncNow: controller.syncNow,
    returnCredit: (code) async => api.returnCredit(accessToken: await controller.accessToken(), code: code),
    cashbackBalance: (customerId) async => api.cashback(accessToken: await controller.accessToken(), customerId: customerId),
    cashbackReserve: (customerId, amount, saleTotal) async => api.cashbackReserve(
      accessToken: await controller.accessToken(),
      customerId: customerId,
      amount: amount,
      saleTotal: saleTotal,
    ),
    cashbackRelease: (reservationId) async => api.cashbackRelease(accessToken: await controller.accessToken(), reservationId: reservationId),
    couponReserve: (code, customerId) async =>
        api.couponReserve(accessToken: await controller.accessToken(), code: code, customerId: customerId),
    couponRelease: (reservationId) async => api.couponRelease(accessToken: await controller.accessToken(), reservationId: reservationId),
    dvaOptions: (userId, saleRef) async => api.dvaOptions(accessToken: await controller.accessToken(), userId: userId, saleRef: saleRef),
    dvaReserve: (data) async => api.dvaReserve(accessToken: await controller.accessToken(), data: data),
    dvaRelease: (ids) async => api.dvaRelease(accessToken: await controller.accessToken(), reservationIds: ids),
    couponAward: (saleId, customerId, items) async =>
        api.couponAward(accessToken: await controller.accessToken(), saleId: saleId, customerId: customerId, items: items),
    findQuote: (key) async => api.quote(accessToken: await controller.accessToken(), key: key),
    pbmPrograms: () async => api.pbmPrograms(accessToken: await controller.accessToken()),
    pbmAuthorize: (programId, beneficiary, items) async => api.pbmAuthorize(
      accessToken: await controller.accessToken(),
      programId: programId,
      beneficiary: beneficiary,
      items: items,
    ),
    pbmConfirm: (authorizationId, saleId) async =>
        api.pbmConfirm(accessToken: await controller.accessToken(), authorizationId: authorizationId, saleId: saleId),
    pbmUndo: (authorizationId, reason) async =>
        api.pbmUndo(accessToken: await controller.accessToken(), authorizationId: authorizationId, reason: reason),
    changePin: (userId, currentPin, newPin) async => api.changeUserPin(
      accessToken: await controller.accessToken(),
      userId: userId,
      currentPin: currentPin,
      newPin: newPin,
    ),
    logger: logger,
  );
  // Pedido novo na separação: três bipes do Windows, para ouvir de longe no balcão.
  pos.separationAlert = () {
    for (var i = 0; i < 3; i++) {
      unawaited(Future.delayed(Duration(milliseconds: 700 * i), () => SystemSound.play(SystemSoundType.alert)));
    }
  };
  posRef = pos;
  // Cópia local refeita (o caixa foi pareado de novo): ninguém fica na tela com dados de antes.
  controller.sync?.onLocalReset = pos.logout;
  // Rosto: por enquanto só no Windows (no Linux, PIN e liberação do gerente).
  final face = Platform.isWindows ? FaceService(camera: LiteFaceCamera.new, engine: OnnxFaceEngine.open) : null;
  pos.face = face;
  pos.productImages = productImages;
  pos.auth.cameraUnavailable = () => face == null || face.unavailable;
  // Tela do cliente (tablet na rede da loja): desligada até alguém ligar neste caixa.
  final customerDisplay = DisplayServer(controller: pos, database: database, store: store, logger: logger, pinApi: _PinApi(api, controller.accessToken), downloadUrl: '${_apiUrl.replaceFirst(RegExp(r'/+$'), '')}/app-cliente');
  final screenUsage = ScreenUsage(database: database, pos: pos, logger: logger)..start();
  customerDisplay.onPhase = screenUsage.displayed;
  // O tablet fica com a primeira janela.
  if (firstWindow) {
    unawaited(customerDisplay.start());
  } else {
    logger.info('Outra janela do orçamento: o tablet fica com a primeira');
  }
  runApp(FarmaErpPdvApp(
    customerDisplay: customerDisplay,
    controller: controller,
    pos: pos,
    database: database,
    display: DisplaySettings(database),
    appVersion: _appVersion,
    face: face,
    loginImage: loginImage,
    tableLayouts: PosTableLayouts(pos, database),
    updateReady: updates.ready,
    secrets: store,
    keyboard: keyboard,
    observers: [screenUsage],
    codeCamera: Platform.isAndroid
        ? const MobileCodeCamera()
        : Platform.isWindows
        ? WebcamCodeCamera(device: LiteWebcamDevice(), lend: face?.lendCamera, giveBack: face?.returnCamera)
        : null,
  ));
  // A janela aparece no primeiro quadro; logo depois ela pede para vir para a frente, para o teclado
  // ir direto para o código da entrada (sem precisar clicar).
  unawaited(Future<void>.delayed(const Duration(milliseconds: 800), () {
    if (Platform.isWindows && !raiseOwnWindow()) logger.info('Janela do PDV não veio para a frente ao abrir');
  }));
  unawaited(controller.start());
  updates.start();
  if (updates.confirmedByDevice && updates.hasReady) unawaited(askInstall());
}

LocalLogger _createLogger(Directory dataDirectory) => LocalLogger(
  directory: Directory(
    '${dataDirectory.path}${Platform.pathSeparator}logs',
  ),
  version: _appVersion,
);

class _PinApi implements CustomerPinApi {
  _PinApi(this._api, this._token);

  final TerminalApi _api;
  final Future<String> Function() _token;

  @override
  Future<void> savePin({required String operatorId, required String customerId, required String pin}) async =>
      _api.saveCustomerPin(accessToken: await _token(), customerId: customerId, operatorId: operatorId, pin: pin);

  @override
  Future<Map<String, dynamic>> balances({required String customerId, required String pin}) async =>
      _api.customerBalances(accessToken: await _token(), customerId: customerId, pin: pin);
}

class FarmaErpPdvApp extends StatelessWidget {
  const FarmaErpPdvApp({
    super.key,
    this.customerDisplay,
    required this.controller,
    this.pos,
    this.database,
    this.display,
    this.appVersion,
    this.face,
    this.tableLayouts,
    this.updateReady,
    this.loginImage,
    this.secrets,
    this.keyboard,
    this.codeCamera,
    this.observers = const [],
  });

  /// Quem acompanha as janelas abertas (uso do sistema).
  final List<NavigatorObserver> observers;

  final TerminalController controller;

  /// Fonte do terminal (tamanho e tipo): vale em todas as telas, na hora.
  final DisplaySettings? display;
  final String? appVersion;

  /// Sem o caixa (testes da tela do terminal), fica só a tela do terminal.
  final PosController? pos;
  final LocalDatabase? database;

  /// Rosto no PDV (câmera e modelos), quando o sistema tem.
  final FaceService? face;

  /// Imagem da tela de entrada guardada no caixa.
  final LoginImageStore? loginImage;

  /// Tela do cliente (tablet na rede da loja).
  final DisplayServer? customerDisplay;

  /// Colunas que cada usuário escolheu nas tabelas de consulta (vale em todas as telas e janelas).
  final TableLayoutStore? tableLayouts;

  /// Versão baixada esperando a instalação: faixa de aviso no topo de todas as telas.
  final ValueListenable<String?>? updateReady;

  /// Guarda do segredo do servidor de impressão da loja.
  final SecretStore? secrets;

  /// Teclado da tela aberto só pelo botão (Android).
  final QuietKeyboard? keyboard;

  /// Câmera que lê códigos no lugar do leitor, quando o aparelho tem uma.
  final CodeCamera? codeCamera;

  @override
  Widget build(BuildContext context) {
    final settings = display;
    Widget app(BuildContext context) => MaterialApp(
      title: 'Suri PDV',
      debugShowCheckedModeBanner: false,
      navigatorObservers: observers,
      theme: settings?.theme(),
      scrollBehavior: const PdvScrollBehavior(),
      // Calendário, dicas e textos prontos do Material em português.
      locale: const Locale('pt', 'BR'),
      supportedLocales: const [Locale('pt', 'BR')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, child) {
        final screen = child ?? const SizedBox.shrink();
        final reader = codeCamera;
        final base = reader == null
            ? screen
            : CodeCameraScope(
                camera: reader,
                savedChoice: () => database?.setting(CodeCameraScope.setting),
                onChoice: (id) => database?.setSetting(CodeCameraScope.setting, id),
                onFailure: (code) => pos?.logger?.warn('A câmera do leitor não abriu', fields: {'error_code': code}),
                child: screen,
              );
        final layouts = tableLayouts;
        final tables = layouts == null ? base : PdvTableLayouts(store: layouts, child: base);
        final ready = updateReady;
        final banner = ready == null ? tables : UpdateBanner(readyVersion: ready, child: tables);
        // Tela pequena: o PDV inteiro é reduzido por igual até caber (ver FitScreen).
        final fitted = FitScreen(child: banner);
        // Android: tela inteira (ver FullScreen), até a borda, inclusive na área da câmera.
        final quiet = keyboard;
        final typed = quiet == null
            ? fitted
            : KeyboardButton(
                keyboard: quiet,
                savedPlace: database?.setting('keyboard_button'),
                onPlace: (place) => database?.setSetting('keyboard_button', place),
                child: fitted,
              );
        final content = Platform.isAndroid ? EdgeToEdge(child: typed) : typed;
        return settings == null ? content : settings.apply(context, content);
      },
      // O X da janela pergunta antes de fechar o PDV.
      home: ExitConfirmation(
        child: pos == null || database == null
            ? TerminalScreen(controller: controller)
            : PdvHome(
                terminal: controller,
                pos: pos!,
                database: database!,
                display: settings,
                appVersion: appVersion,
                face: face,
                loginImage: loginImage,
                customerDisplay: customerDisplay,
                secrets: secrets,
              ),
      ),
    );
    return settings == null ? app(context) : ListenableBuilder(listenable: settings, builder: (context, _) => app(context));
  }
}

/// Aparece quando o PDV não pode funcionar: endereço inseguro da API (FA010) ou banco local
/// que não abre (FA957).
class InvalidConfigurationApp extends StatelessWidget {
  const InvalidConfigurationApp({super.key, this.code = 'FA010'});

  final String code;

  @override
  Widget build(BuildContext context) {
    final error = ErrorDisplay.fromCode(code);
    return MaterialApp(
      title: 'Suri PDV',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(error.message, textAlign: TextAlign.center),
                Text(error.action, textAlign: TextAlign.center),
                Text(error.reference, textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

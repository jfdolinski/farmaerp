import 'dart:async';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'customer.dart';
import 'device.dart';
import 'errors.dart';
import 'screens.dart';
import 'update.dart';

class CustomerDisplayApp extends StatelessWidget {
  const CustomerDisplayApp({super.key, required this.store, required this.scan, this.session, this.device = const DeviceApp(), this.updater});

  final LinkStore store;
  final Future<String?> Function() scan;

  /// Só nos testes.
  final DisplaySession Function(void Function() onChange)? session;
  final DeviceApp device;

  /// Só nos testes.
  final AppUpdater Function(void Function() onChange)? updater;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Suri Cliente',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Tones.ink), scaffoldBackgroundColor: Tones.paper, splashFactory: NoSplash.splashFactory),
    home: DisplayHome(store: store, scan: scan, session: session, device: device, updater: updater),
  );
}

class DisplayHome extends StatefulWidget {
  const DisplayHome({super.key, required this.store, required this.scan, this.session, this.device = const DeviceApp(), this.updater});

  final LinkStore store;
  final Future<String?> Function() scan;
  final DisplaySession Function(void Function() onChange)? session;
  final DeviceApp device;

  /// Só nos testes.
  final AppUpdater Function(void Function() onChange)? updater;

  @override
  State<DisplayHome> createState() => _DisplayHomeState();
}

class _DisplayHomeState extends State<DisplayHome> with WidgetsBindingObserver {
  /// Uma queda rápida da rede não mostra ao cliente os controles de quem configura.
  static const _setupAfter = Duration(seconds: 15);

  late final DisplaySession _session;
  /// Sem o caixa por este tempo, depois de já ter conectado, o app fecha.
  static const _closeAfter = Duration(seconds: 15);

  late final AppUpdater _updater;
  Timer? _setupTimer;
  Timer? _closeTimer;
  Timer? _updateTimer;
  bool _wasConnected = false;
  bool _offerSetup = false;
  bool _pairing = false;
  DisplayError? _error;
  String _version = '';

  /// O que o tablet viu por último, para o som tocar só na mudança (e não ao conectar de novo).
  DisplayPhase? _lastPhase;
  CashierStatus? _lastCashier;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    void changed() {
      if (!mounted) return;
      setState(() {});
      _watchClose();
    }

    _updater = widget.updater?.call(changed) ?? AppUpdater(device: widget.device, onChange: changed);
    _updateTimer = Timer.periodic(const Duration(minutes: 5), (_) => _checkUpdate());
    _session = widget.session?.call(_changed) ?? DisplaySession(store: widget.store, onChange: _changed);
    _session.start();
    unawaited(_readVersion());
  }

  Future<void> _readVersion() async {
    try {
      final version = await widget.device.version();
      if (mounted) setState(() => _version = version);
    } catch (_) {
      // Sem a versão, o rodapé só não a mostra.
    }
  }

  /// Som e vibração são enfeite: se o tablet recusar, nada muda.
  void _feedback(Future<void> Function() play) => unawaited(play().catchError((_) {}));

  void _sounds() {
    final state = _session.state;
    if (state == null) return;
    final last = _lastPhase;
    _lastPhase = state.phase;
    if (state.phase == DisplayPhase.done && last != null && last != DisplayPhase.done) _feedback(widget.device.saleDoneSound);
    final cashier = _lastCashier;
    _lastCashier = state.cashier;
    // Vindo de fechado ou de "Aguarde um momento".
    if (state.cashier == CashierStatus.open && cashier != null && cashier != CashierStatus.open) {
      _feedback(widget.device.cashierOpenSound);
    }
  }

  void _checkUpdate() {
    final url = _session.state?.appUrl;
    if (url != null) unawaited(_updater.check(url));
  }

  bool get _foreground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  /// Conta os 15 segundos só à vista: em segundo plano (câmera, instalador) o app solta a conexão de propósito.
  void _watchClose() {
    if (_session.status == LinkStatus.connected || !_wasConnected || _pairing || _updater.installing || !_foreground) {
      _closeTimer?.cancel();
      _closeTimer = null;
    } else {
      _closeTimer ??= Timer(_closeAfter, () => unawaited(widget.device.close()));
    }
  }

  @override
  void dispose() {
    _closeTimer?.cancel();
    _updateTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _setupTimer?.cancel();
    unawaited(_session.stop());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState next) {
    // Em segundo plano o Android congela a rede: solta a conexão e volta na hora ao abrir.
    if (next == AppLifecycleState.resumed) {
      if (!_pairing) _session.start();
      _watchClose();
    } else if (next == AppLifecycleState.paused) {
      unawaited(_session.stop());
      _watchClose();
    }
  }

  void _changed() {
    if (!mounted) return;
    setState(() {
      if (_session.status == LinkStatus.connected) {
        _setupTimer?.cancel();
        _setupTimer = null;
        _offerSetup = false;
        _error = null;
        if (!_wasConnected) scheduleMicrotask(_checkUpdate);
        _wasConnected = true;
      } else if (_session.status == LinkStatus.searching) {
        _setupTimer ??= Timer(_setupAfter, () {
          if (mounted) setState(() => _offerSetup = true);
        });
      }
    });
    _sounds();
    _watchClose();
  }

  Future<void> _pair() async {
    if (_pairing) return;
    setState(() {
      _pairing = true;
      _error = null;
    });
    _watchClose();
    DisplayError? error;
    try {
      final text = await widget.scan();
      if (text != null) await _session.pair(PairingOffer.parse(text.trim()));
    } on PlatformException {
      error = DisplayError.camera;
    } on FormatException {
      error = DisplayError.invalidCode;
    } catch (_) {
      error = DisplayError.pairingFailed;
    }
    if (!mounted) return;
    setState(() {
      _pairing = false;
      _error = error;
    });
    _watchClose();
    // A câmera pode ter pausado o app no meio. Em segundo plano, quem religa é a volta ao app.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == null || lifecycle == AppLifecycleState.resumed) _session.start();
  }

  @override
  Widget build(BuildContext context) {
    final state = _session.state;
    final Widget screen;
    if (state == null) {
      final unpaired = _session.status == LinkStatus.unpaired;
      screen = WaitingScreen(
        unpaired: unpaired,
        pairing: _pairing,
        error: _error,
        version: _version,
        onPair: unpaired || _offerSetup ? _pair : null,
      );
    } else {
      screen = CustomerLayer(
        session: _session,
        state: state,
        builder: (bar) => switch (state.phase) {
          DisplayPhase.idle => IdleScreen(
            store: state.store,
            cashier: state.cashier,
            updater: _updater.ready == null ? null : _updater,
            version: _version,
            bar: bar,
          ),
          DisplayPhase.done => DoneScreen(state: state, version: _version),
          // Pix por QR Code no caixa: o QR em tela cheia para o cliente pagar.
          DisplayPhase.paying when state.pixCode.isNotEmpty => PixScreen(state: state, bar: bar),
          DisplayPhase.sale || DisplayPhase.paying => SaleScreen(state: state, bar: bar),
        },
      );
    }
    return PopScope(
      // O botão voltar do tablet não fecha a tela do cliente.
      canPop: false,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _feedback(widget.device.tap),
        child: Scaffold(backgroundColor: Tones.ink, body: SafeArea(child: screen)),
      ),
    );
  }
}

import 'dart:async';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'customer.dart';
import 'errors.dart';
import 'screens.dart';

class CustomerDisplayApp extends StatelessWidget {
  const CustomerDisplayApp({super.key, required this.store, required this.scan, this.session});

  final LinkStore store;
  final Future<String?> Function() scan;

  /// Só nos testes.
  final DisplaySession Function(void Function() onChange)? session;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Suri Cliente',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Tones.ink), scaffoldBackgroundColor: Tones.paper),
    home: DisplayHome(store: store, scan: scan, session: session),
  );
}

class DisplayHome extends StatefulWidget {
  const DisplayHome({super.key, required this.store, required this.scan, this.session});

  final LinkStore store;
  final Future<String?> Function() scan;
  final DisplaySession Function(void Function() onChange)? session;

  @override
  State<DisplayHome> createState() => _DisplayHomeState();
}

class _DisplayHomeState extends State<DisplayHome> with WidgetsBindingObserver {
  /// Uma queda rápida da rede não mostra ao cliente os controles de quem configura.
  static const _setupAfter = Duration(seconds: 15);

  late final DisplaySession _session;
  Timer? _setupTimer;
  bool _offerSetup = false;
  bool _pairing = false;
  DisplayError? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = widget.session?.call(_changed) ?? DisplaySession(store: widget.store, onChange: _changed);
    _session.start();
  }

  @override
  void dispose() {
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
    } else if (next == AppLifecycleState.paused) {
      unawaited(_session.stop());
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
      } else if (_session.status == LinkStatus.searching) {
        _setupTimer ??= Timer(_setupAfter, () {
          if (mounted) setState(() => _offerSetup = true);
        });
      }
    });
  }

  Future<void> _pair() async {
    if (_pairing) return;
    setState(() {
      _pairing = true;
      _error = null;
    });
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
        onPair: unpaired || _offerSetup ? _pair : null,
      );
    } else {
      final sale = switch (state.phase) {
        DisplayPhase.idle => IdleScreen(store: state.store, cashier: state.cashier),
        DisplayPhase.done => DoneScreen(state: state),
        DisplayPhase.sale || DisplayPhase.paying => SaleScreen(state: state),
      };
      screen = CustomerLayer(session: _session, state: state, child: sale);
    }
    return PopScope(
      // O botão voltar do tablet não fecha a tela do cliente.
      canPop: false,
      child: Scaffold(body: SafeArea(child: screen)),
    );
  }
}

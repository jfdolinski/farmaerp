import 'dart:async';

import 'package:flutter/material.dart' hide Text;

import '../core/error_display.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'code_camera.dart';

/// Ícone do código no campo. Com câmera no aparelho, vira botão: abre a câmera e entrega o código lido
/// em [onCode], como se tivesse vindo do leitor. Sem câmera, é só o ícone de sempre.
class ScanIcon extends StatelessWidget {
  const ScanIcon({super.key, required this.onCode, this.enabled = true, this.icon = Icons.qr_code_scanner});

  final ValueChanged<String> onCode;
  final bool enabled;

  /// O que aparece no lugar do botão quando não há câmera.
  final IconData icon;

  /// Botão de leitura para um campo que não tem ícone: nulo onde não há câmera.
  static Widget? orNull(BuildContext context, {required ValueChanged<String> onCode}) =>
      CodeCameraScope.maybeOf(context) == null ? null : ScanIcon(onCode: onCode);

  @override
  Widget build(BuildContext context) {
    if (CodeCameraScope.maybeOf(context) == null) return Icon(icon);
    // Fora da ordem do Tab: quem usa o teclado segue de campo em campo como antes.
    return ExcludeFocusTraversal(
      child: IconButton(
        key: const Key('scan-camera'),
        tooltip: 'Ler com a câmera',
        icon: const Icon(Icons.qr_code_scanner),
        onPressed: enabled
            ? () async {
                final code = await showCodeCamera(context);
                if (code != null && context.mounted) onCode(code);
              }
            : null,
      ),
    );
  }
}

/// Abre a câmera e devolve o primeiro código lido. Nulo: a pessoa fechou, ou o aparelho não lê pela câmera.
Future<String?> showCodeCamera(BuildContext context) {
  final scope = CodeCameraScope.maybeOf(context);
  if (scope == null) return Future.value();
  return showDialog<String>(
    context: context,
    routeSettings: const RouteSettings(name: 'ler-camera'),
    builder: (_) => _CodeCameraDialog(scope: scope),
  );
}

class _CodeCameraDialog extends StatefulWidget {
  const _CodeCameraDialog({required this.scope});

  final CodeCameraScope scope;

  @override
  State<_CodeCameraDialog> createState() => _CodeCameraDialogState();
}

class _CodeCameraDialogState extends State<_CodeCameraDialog> {
  /// A câmera existe, mas não abriu ou parou.
  static const _broken = 'FA439';

  /// O aparelho não tem câmera.
  static const _missing = 'FA440';

  /// Nulo: ainda procurando as câmeras.
  List<CameraOption>? _cameras;
  String? _chosen;

  /// Código do erro na tela.
  String? _failure;
  bool get _failed => _failure != null;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    unawaited(_find());
  }

  @override
  void dispose() {
    super.dispose();
    widget.scope.camera.closed();
  }

  Future<void> _find() async {
    List<CameraOption> cameras;
    try {
      cameras = await widget.scope.camera.cameras();
    } on Object {
      return _fail(_broken);
    }
    if (!mounted) return;
    final saved = _chosen ?? widget.scope.savedChoice();
    setState(() {
      _cameras = cameras;
      // Uma câmera só: não há o que escolher. Mais de uma: vale a guardada, se ainda existe.
      _chosen = cameras.length == 1
          ? cameras.single.id
          : cameras.any((camera) => camera.id == saved)
          ? saved
          : null;
      _failure = null;
    });
    if (cameras.isEmpty) _fail(_missing);
  }

  void _fail(String code) {
    if (!mounted || _failed || _done) return;
    widget.scope.onFailure?.call(code);
    setState(() => _failure = code);
  }

  void _choose(String id) {
    widget.scope.onChoice(id);
    setState(() {
      _chosen = id;
      _failure = null;
    });
  }

  /// Com duas câmeras, vai para a outra; com mais, volta para a escolha.
  void _swap() {
    final cameras = _cameras!;
    if (cameras.length == 2) {
      _choose(cameras.firstWhere((camera) => camera.id != _chosen).id);
    } else {
      setState(() {
        _chosen = null;
        _failure = null;
      });
    }
  }

  /// A câmera continua lendo enquanto a janela fecha: só a primeira leitura vale.
  void _read(String code) {
    if (_done || !mounted || code.trim().isEmpty) return;
    _done = true;
    widget.scope.camera.signalRead();
    Navigator.of(context).pop(code.trim());
  }

  @override
  Widget build(BuildContext context) {
    final cameras = _cameras;
    final chosen = _chosen;
    return PdvWindow(
      key: const Key('scan-camera-dialog'),
      title: 'Ler com a câmera',
      subtitle: chosen == null || _failed ? null : 'Aponte a câmera para o código de barras ou o QR Code.',
      scroll: false,
      content: _failed
          ? _message()
          : cameras == null
          ? const Center(child: CircularProgressIndicator())
          : chosen == null
          ? _options(cameras)
          : ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ColoredBox(
                color: Colors.black,
                child: widget.scope.camera.view(id: chosen, onCode: _read, onFailure: () => _fail(_broken)),
              ),
            ),
      actions: [
        if (_failed) TextButton(key: const Key('scan-camera-retry'), onPressed: _find, child: const Text('Tentar de novo')),
        if (chosen != null && cameras != null && cameras.length > 1)
          OutlinedButton.icon(
            key: const Key('scan-camera-swap'),
            onPressed: _swap,
            icon: const Icon(Icons.cameraswitch),
            label: const Text('Trocar câmera'),
          ),
        TextButton(key: const Key('scan-camera-close'), onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar')),
      ],
    );
  }

  Widget _message() {
    final display = ErrorDisplay.fromCode(_failure!);
    return Center(
      child: Text('${display.message} ${display.action}', key: const Key('scan-camera-error'), textAlign: TextAlign.center),
    );
  }

  Widget _options(List<CameraOption> cameras) => Center(
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 16,
        children: [
          const Text('Qual câmera usar? A escolha fica guardada neste aparelho.', textAlign: TextAlign.center),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 16,
            runSpacing: 16,
            children: [
              for (final (index, camera) in cameras.indexed)
                FilledButton.icon(
                  key: Key('scan-camera-option-$index'),
                  onPressed: () => _choose(camera.id),
                  icon: const Icon(Icons.photo_camera),
                  label: Text(camera.label),
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

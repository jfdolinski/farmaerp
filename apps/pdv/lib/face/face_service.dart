import 'dart:async';

import 'package:flutter/foundation.dart';

import 'face_camera.dart';
import 'face_engine.dart';

/// Versão do termo de consentimento da biometria. Mudou o texto, muda a versão.
const faceTermVersion = 'biometria-v1';

/// Termo de consentimento para o uso do rosto (LGPD, dado pessoal sensível). Rascunho: precisa da
/// revisão do jurídico ou do encarregado de dados da rede antes de produção.
const faceTermText = '''
Para entrar no PDV e liberar operações pelo rosto, o sistema guarda um código numérico calculado a partir do seu rosto. A foto não é guardada em lugar nenhum: a imagem da câmera fica só na memória do terminal, durante a leitura.

O código serve só para identificar você no PDV das lojas em que você trabalha e fica guardado de forma protegida. Ele não é usado para outra finalidade nem compartilhado com terceiros.

O uso do rosto é opcional. Você pode continuar entrando com o PIN e pode pedir ao gerente, a qualquer momento, que o rosto seja apagado, sem prejuízo.

Ao confirmar, você declara que leu este termo e concorda com o uso do seu rosto para essa finalidade.''';

/// Rosto no PDV: carrega o motor e abre a câmera na primeira leitura. Com [keepCameraOn] (o padrão,
/// pedido da operação), a câmera fica ligada depois disso: a próxima leitura não espera a câmera
/// ligar nem acertar a luz. Ela só desliga quando falha ou quando o PDV fecha. Sem câmera, sem
/// modelo ou com falha, o PDV segue com o PIN e a liberação do gerente.
class FaceService extends ChangeNotifier {
  FaceService({
    required FaceCamera Function() camera,
    required Future<FaceEngine> Function() engine,
    this.keepCameraOn = true,
  }) : _cameraFactory = camera,
       _engineFactory = engine;

  final FaceCamera Function() _cameraFactory;
  final Future<FaceEngine> Function() _engineFactory;

  /// A câmera continua ligada quando a tela que a usava fecha.
  final bool keepCameraOn;

  FaceCamera? camera;
  FaceEngine? engine;
  bool _starting = false;
  Future<bool>? _start;

  /// Emprestada para ler códigos: o rosto espera ela voltar para abrir.
  Completer<void>? _loan;
  bool _wasOn = false;

  /// A última tentativa de abrir a câmera ou o motor falhou.
  bool unavailable = false;

  /// Câmera aberta e modelos carregados.
  bool get ready => camera != null && engine != null;

  Future<bool> start() async {
    if (ready) return true;
    // A janela do código acabou de fechar: a câmera volta em instantes.
    await _loan?.future;
    if (ready) return true;
    if (_starting) return _start!;
    return _start = _open();
  }

  /// Solta a câmera para outra tela usar (só um pode abrir a câmera de cada vez).
  Future<void> lendCamera() async {
    if (_loan != null) return;
    _loan = Completer();
    if (_starting) await _start;
    _wasOn = camera != null;
    if (_wasOn) await _releaseCamera();
  }

  /// A câmera voltou: se estava ligada, liga de novo para a próxima leitura não esperar.
  Future<void> returnCamera() async {
    final loan = _loan;
    if (loan == null) return;
    _loan = null;
    loan.complete();
    if (_wasOn) await start();
  }

  Future<bool> _open() async {
    _starting = true;
    try {
      engine ??= await _engineFactory();
      final opened = _cameraFactory();
      if (await opened.open()) camera = opened;
    } on Object {
      engine = null;
    } finally {
      unavailable = !ready;
      _starting = false;
      notifyListeners();
    }
    return ready;
  }

  /// A câmera falhou durante o uso: o PDV volta para o PIN e a liberação do gerente.
  Future<void> cameraLost() async {
    unavailable = true;
    await _releaseCamera();
  }

  /// A tela que usava a câmera fechou. Com [keepCameraOn], a câmera continua ligada para a próxima
  /// leitura; sem, apaga a câmera e mantém o motor carregado.
  Future<void> closeCamera() async {
    if (keepCameraOn) return;
    await _releaseCamera();
  }

  Future<void> _releaseCamera() async {
    final current = camera;
    camera = null;
    notifyListeners();
    await current?.close();
  }

  Future<void> stop() async {
    await camera?.close();
    camera = null;
    await engine?.close();
    engine = null;
    notifyListeners();
  }
}

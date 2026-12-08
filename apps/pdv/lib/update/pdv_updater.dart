import 'package:flutter/foundation.dart';

import 'update_service.dart';

/// O que o caixa e o orçamento usam da atualização: o aviso, a busca na hora e a instalação.
abstract class PdvUpdater {
  /// Versão baixada esperando a instalação (null: nada esperando).
  ValueListenable<String?> get readyVersion;

  /// Versão instalada agora.
  String get currentVersion;

  /// Esta janela pode instalar (a segunda janela do orçamento não: o instalador fecha as duas).
  bool get canApplyHere;

  /// Busca e baixa na hora a versão liberada para o terminal.
  Future<UpdateCheck> checkNow();

  /// Fecha o banco, instala a versão baixada e encerra o PDV (o instalador abre de novo).
  Future<void> applyNow();
}

/// Ligação com o [UpdateService] de verdade.
class ServicePdvUpdater implements PdvUpdater {
  ServicePdvUpdater({required this.service, required this.firstWindow, required this.beforeApply, required this.exit});

  final UpdateService service;
  final bool firstWindow;

  /// Fecha o banco local antes do instalador.
  final void Function() beforeApply;
  final void Function() exit;

  @override
  ValueListenable<String?> get readyVersion => service.ready;

  @override
  String get currentVersion => service.currentVersion;

  @override
  bool get canApplyHere => firstWindow && service.supported;

  @override
  Future<UpdateCheck> checkNow() => service.checkNow();

  @override
  Future<void> applyNow() async {
    if (!canApplyHere || !service.hasReady) return;
    beforeApply();
    await service.apply();
    exit();
  }
}

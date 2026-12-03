import 'dart:async';
import 'dart:io';

/// O que fazer ao abrir o PDV.
enum OpenDecision {
  /// Primeira janela: vale para qualquer perfil.
  first,

  /// Mais uma janela, permitida só no terminal de orçamento.
  another,

  /// Já há uma aberta (caixa, autoatendimento ou terminal sem perfil): não abre outra.
  blocked,
}

/// Caixa e autoatendimento abrem uma vez só; orçamento pode abrir várias janelas.
/// A trava é do sistema operacional, sobre um arquivo da pasta de dados: se o PDV travar ou a luz
/// cair, ela se solta sozinha. Só dart:io, para o teste rodar em dois processos.
class SingleInstance {
  SingleInstance(this.directory);

  final Directory directory;

  /// Guardado enquanto o PDV roda: fechar o arquivo soltaria a trava.
  RandomAccessFile? _held;
  String? _written;

  File _file(String name) => File('${directory.path}${Platform.pathSeparator}$name');

  /// [wait]: tempo para a janela anterior terminar de fechar (atualização).
  Future<OpenDecision> open({Duration wait = const Duration(seconds: 3)}) async {
    final clock = Stopwatch()..start();
    while (true) {
      if (_tryLock()) return OpenDecision.first;
      if (_profile() == 'quote') return OpenDecision.another;
      if (clock.elapsed >= wait) return OpenDecision.blocked;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// A primeira janela grava o perfil do terminal, que a segunda consulta antes de abrir o banco.
  void saveProfile(String profile) {
    if (_held == null || profile == _written) return;
    try {
      _file('pdv-profile').writeAsStringSync(profile, flush: true);
      _written = profile;
    } on FileSystemException {
      // Sem conseguir gravar, vale o perfil anterior; tenta de novo na próxima sincronização.
    }
  }

  String _profile() {
    try {
      return _file('pdv-profile').readAsStringSync().trim();
    } on FileSystemException {
      return '';
    }
  }

  bool _tryLock() {
    RandomAccessFile? file;
    try {
      directory.createSync(recursive: true);
      file = _file('pdv.lock').openSync(mode: FileMode.append);
      file.lockSync();
      _held = file;
      return true;
    } on FileSystemException catch (error) {
      try {
        file?.closeSync();
      } on FileSystemException {
        // Nada a fazer.
      }
      // Windows: 33 (trecho travado). Linux: 11 ou 13. Outra falha nunca impede o caixa de abrir.
      final code = error.osError?.errorCode;
      return !(Platform.isWindows ? code == 33 : code == 11 || code == 13);
    }
  }
}

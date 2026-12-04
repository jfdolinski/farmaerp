/// Erro mostrado ao funcionário: a mensagem e a ação do catálogo (packages/error-catalog), com o
/// código e, quando veio da central, a referência para o suporte.
class AppFailure implements Exception {
  const AppFailure(this.code, this.message, this.action, {this.traceId});

  /// Sem conexão ou sem resposta da central.
  static const unavailable = AppFailure('FA001', 'Sistema indisponível no momento.', 'Aguarde alguns instantes e tente novamente.');

  /// Resposta que o app não entendeu.
  static const unexpected = AppFailure(
    'FA000',
    'Não foi possível concluir a operação.',
    'Tente novamente. Se continuar, informe o código e a referência ao suporte.',
  );

  /// Versão abaixo da mínima.
  static const updateRequired = AppFailure(
    'FA543',
    'Este app precisa ser atualizado.',
    'Atualize o Suri Equipe pela loja de aplicativos e abra de novo.',
  );

  /// As que o app monta sozinho; um teste confere que são iguais às do catálogo.
  static const local = [unavailable, unexpected, updateRequired];

  final String code;
  final String message;
  final String action;
  final String? traceId;

  bool get sessionExpired => code == 'FA402';
  bool get mustChangePassword => code == 'FA403';

  /// "Código FA001" ou "Código FA001 · Ref. 01a2b3c4".
  String get reference {
    final trace = traceId;
    return trace == null || trace.length < 8 ? 'Código $code' : 'Código $code · Ref. ${trace.substring(0, 8)}';
  }
}

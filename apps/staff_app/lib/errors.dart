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
    'Toque em "Atualizar agora" para baixar e instalar a versão nova.',
  );

  /// O celular não tem digital nem rosto para usar.
  static const biometricsUnavailable = AppFailure(
    'FA546',
    'A digital ou o rosto não estão disponíveis neste celular.',
    'Cadastre a digital ou o rosto nas configurações do celular, ou confirme com a senha.',
  );

  /// A pessoa não foi reconhecida (ou desistiu).
  static const biometricsRejected = AppFailure('FA547', 'A digital ou o rosto não foram reconhecidos.', 'Tente de novo ou confirme com a senha.');

  /// Fora do raio da filial (a central devolve a distância; o app monta o aviso).
  static const outsideBranch = AppFailure('FA549', 'Você está fora da área da filial.', 'Chegue mais perto da filial e registre a presença de novo.');

  /// Localização desligada ou sem permissão para o app.
  static const locationDenied = AppFailure(
    'FA554',
    'O app não tem acesso à localização do celular.',
    'Ligue a localização e permita o acesso do Suri Equipe nas configurações do celular.',
  );

  /// O celular não conseguiu dizer onde está.
  static const locationFailed = AppFailure('FA555', 'Não foi possível obter a localização do celular.', 'Vá para um local aberto e tente de novo.');

  /// Câmera sem permissão ou indisponível.
  static const cameraDenied = AppFailure(
    'FA572',
    'O app não tem acesso à câmera do celular.',
    'Permita o acesso do Suri Equipe à câmera nas configurações do celular, ou digite o código.',
  );

  /// O download da versão nova falhou ou o arquivo não confere.
  static const updateDownloadFailed = AppFailure(
    'FA591',
    'Não foi possível baixar a atualização do app.',
    'Confira a internet do celular e tente de novo.',
  );

  /// O Android não abriu a instalação.
  static const updateInstallFailed = AppFailure(
    'FA592',
    'O celular não abriu a instalação da atualização.',
    'Permita que o Suri Equipe instale apps nas configurações do celular e tente de novo.',
  );

  /// Microfone sem permissão para gravar o áudio do suporte.
  static const microphoneDenied = AppFailure(
    'FA236',
    'O app não tem acesso ao microfone do celular.',
    'Permita o acesso do Suri Equipe ao microfone nas configurações do celular.',
  );

  /// A gravação não começou ou não ficou guardada.
  static const recordingFailed = AppFailure('FA237', 'Não foi possível gravar o áudio.', 'Tente gravar de novo. Se continuar, envie a mensagem por texto.');

  /// Chamada sem microfone ou câmera (permissão negada ou aparelho sem).
  static const callMediaDenied = AppFailure(
    'FA250',
    'O app não tem acesso ao microfone ou à câmera do celular.',
    'Permita o acesso do Suri Equipe ao microfone e à câmera nas configurações do celular e ligue de novo.',
  );

  /// A ligação direta entre os aparelhos não fechou ou caiu.
  static const callFailed = AppFailure('FA252', 'Não foi possível conectar a chamada.', 'Confira a internet e ligue de novo.');

  /// Arquivo que o suporte não aceita.
  static const supportFileType = AppFailure(
    'FA594',
    'Este tipo de arquivo não é aceito no suporte.',
    'Envie imagem (JPG, PNG ou WebP), áudio ou vídeo (MP4 ou WebM).',
  );

  /// Arquivo acima do limite do suporte.
  static const supportFileTooLarge = AppFailure(
    'FA595',
    'O arquivo é grande demais para o suporte.',
    'Imagem e áudio até 10 MB (áudio de até 5 minutos) e vídeo até 50 MB.',
  );

  /// Anexo que a tarefa não aceita (tipo ou tamanho).
  static const taskFileInvalid = AppFailure(
    'FA280',
    'O anexo da tarefa é inválido.',
    'Envie foto (até 10 MB), áudio (até 20 MB) ou vídeo (até 100 MB), no máximo 10 anexos por tarefa.',
  );

  /// As que o app monta sozinho; um teste confere que são iguais às do catálogo.
  static const local = [
    unavailable,
    unexpected,
    updateRequired,
    biometricsUnavailable,
    biometricsRejected,
    outsideBranch,
    locationDenied,
    locationFailed,
    cameraDenied,
    updateDownloadFailed,
    updateInstallFailed,
    microphoneDenied,
    recordingFailed,
    callMediaDenied,
    callFailed,
    supportFileType,
    supportFileTooLarge,
    taskFileInvalid,
  ];

  final String code;
  final String message;
  final String action;
  final String? traceId;

  bool get sessionExpired => code == 'FA402';
  bool get mustChangePassword => code == 'FA403';

  /// A central não reconhece mais a chave deste aparelho.
  bool get deviceRevoked => code == 'FA544';

  /// "Código FA001" ou "Código FA001 · Ref. 01a2b3c4".
  String get reference {
    final trace = traceId;
    return trace == null || trace.length < 8 ? 'Código $code' : 'Código $code · Ref. ${trace.substring(0, 8)}';
  }
}

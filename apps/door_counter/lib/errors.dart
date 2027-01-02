/// Mensagens do catálogo (packages/error-catalog) que o celular mostra. Um teste confere que são iguais.
enum CounterError {
  camera(
    'FA469',
    'A câmera do celular não abriu.',
    'Permita o uso da câmera pelo Suri Contador nas configurações do Android, feche outros apps que usam a câmera e tente de novo.',
  ),
  model('FA470', 'O contador não conseguiu analisar a imagem.', 'Feche o Suri Contador e abra de novo. Se continuar, use outro celular.'),
  updateInstall(
    'FA472',
    'O celular não abriu a instalação da atualização.',
    'Permita que o Suri Contador instale apps nas configurações do celular e tente de novo.',
  );

  const CounterError(this.code, this.message, this.action);

  final String code;
  final String message;
  final String action;
}

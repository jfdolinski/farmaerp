/// Mensagens do catálogo (packages/error-catalog) que o tablet mostra. Um teste confere que são iguais.
enum DisplayError {
  invalidCode(
    'FA510',
    'Este código não é o da tela do cliente.',
    'No caixa, abra "Tela do cliente", toque em "Vincular tablet" e leia o código que aparecer.',
  ),
  pairingFailed(
    'FA511',
    'O tablet não conseguiu se conectar ao caixa.',
    'Confira se os dois estão na mesma rede e leia um código novo no caixa.',
  ),
  camera('FA512', 'A câmera do tablet não abriu.', 'Permita o uso da câmera nas configurações do Android e tente de novo.'),
  cpf('FA902', 'O CPF ou CNPJ é inválido.', 'Confira os números digitados.'),
  pinsDiffer('FA645', 'Os dois PINs digitados são diferentes.', 'Digite o mesmo PIN novo nos dois campos.'),
  offline('FA984', 'A consulta precisa de internet.', 'Tente de novo quando a conexão voltar.'),
  updateFailed('FA520', 'A atualização não foi instalada.', 'Toque em Atualizar de novo.'),
  updatePermission(
    'FA521',
    'O tablet ainda não permite instalar a atualização.',
    'Na tela que abriu, permita instalar pelo Suri Cliente, volte e toque em Atualizar.',
  );

  const DisplayError(this.code, this.message, this.action);

  final String code;
  final String message;
  final String action;
}

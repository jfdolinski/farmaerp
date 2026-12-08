-- Botão "Atualizar o PDV" no caixa e no orçamento: instala na hora a versão já liberada para o
-- terminal (sem pular a liberação gradual da retaguarda) quando não há venda em andamento.
-- A permissão nova não é dada a nenhum perfil: quem recebe é configurado em Perfis.

INSERT INTO permission (code, module, name) VALUES
  ('pdv.update', 'Vendas', 'Atualizar o PDV na hora (botão no caixa e no orçamento)');

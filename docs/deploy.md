# Publicação no EasyPanel

Guia para publicar a homologação e, depois do login, a produção. Os nomes dos botões do EasyPanel podem mudar entre versões. Este guia foi conferido na publicação real da homologação, no EasyPanel 2.37.

**Homologação atual:** API em `https://farmaerp-hom-api.b6nhiy.easypanel.host` e retaguarda em `https://farmaerp-hom-web.b6nhiy.easypanel.host`.

## Os ambientes

| | Desenvolvimento | Homologação | Produção |
|---|---|---|---|
| `APP_ENV` | `development` | `homologation` | `production` |
| Onde | Docker Compose local | Projeto próprio no EasyPanel | Projeto próprio no EasyPanel |
| Dados | Seed | Seed, nunca dados reais | Reais |
| Primeiro acesso | Seed, com senha de exemplo | Variáveis `BOOTSTRAP_` | Variáveis `BOOTSTRAP_` |
| Publicação | Manual | Automática após o CI na `main` | Manual |

### Download de notas reais na homologação

Fora da produção, o download das notas de compra busca na Sefaz de **homologação**, onde as notas reais dos fornecedores não existem. Para testar com as notas de verdade, defina `DFE_REAL_INVOICES=on` na API da homologação e implante de novo.

- Vale só para o download: a busca das notas, a ciência da operação e a consulta pela chave vão à Sefaz de produção. A emissão (NFC-e e NF-e) e a NFS-e continuam no ambiente de teste.
- A **ciência é de verdade**: fica registrada na Sefaz em nome da empresa, dada na tela ou pela ciência automática.
- As notas chegam em conferência. Nada entra no estoque nem no financeiro sem alguém lançar a nota.
- É uma exceção à regra "nunca dados reais": as notas dos fornecedores ficam gravadas no banco da homologação.
- Na primeira busca depois de ligar (ou desligar), a filial recomeça do início: a Sefaz devolve as notas dos últimos 90 dias.
- A tela **Fiscal > Download de notas** mostra em qual Sefaz a filial buscou. Em produção a variável é ignorada.

**A produção ainda não deve ser publicada.** Veja [Antes de publicar a produção](#antes-de-publicar-a-produção).

## Publicar a homologação

### 1. Antes de começar

- **Limite de projetos:** a licença gratuita permite 3 projetos por servidor.
- **Painel em HTTPS:** acesse o painel pelo endereço com HTTPS mostrado em **Configurações > Geral**, nunca pelo IP. Veja [Segurança do painel](#segurança-do-painel).
- **Token do GitHub:** o repositório é privado. Crie um [token granular](https://github.com/settings/personal-access-tokens/new) só para o repositório `farmaerp`, com **Contents** em **Read-only** e expiração de 90 dias. Cole em **Configurações > Github**.
- **Endereços:** cada serviço recebe um endereço gratuito com HTTPS no formato `<projeto>-<serviço>.<servidor>.easypanel.host`. Para usar um domínio próprio, crie um registro **A** apontando para o IP da VPS e adicione o domínio ao serviço.

### 2. Projeto e banco

1. Crie um projeto chamado `farmaerp-hom`.
2. Crie um serviço **Postgres** chamado `postgres`, com banco `farmaerp`, usuário `postgres` e imagem `postgres:18.6`.
3. Deixe a senha em branco, para o painel gerar uma aleatória. Ela fica em **Credenciais**.
4. **Não** exponha a porta do banco. O endereço interno é `farmaerp-hom_postgres`.

### 3. Segredos

Gere um valor diferente para cada segredo abaixo, rodando este comando uma vez para cada um:

```bash
node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"
```

Guarde os valores só no EasyPanel. Nunca os coloque no repositório nem os reutilize em outro ambiente.

### 4. Serviço da API

Crie um serviço **App** chamado `api`:

- **Origem:** GitHub, repositório `jfdolinski/farmaerp`, branch `main`, **Caminho de Build** `/`.
- **Build:** **Dockerfile**, com o arquivo `apps/api/Dockerfile`.
- **Domínio:** o endereço gratuito já vem criado, mas aponta para a porta `80`. Edite e troque a porta para `3001`.

Variáveis:

| Nome | Valor |
|---|---|
| `APP_ENV` | `homologation` |
| `DB_HOST` | `farmaerp-hom_postgres` |
| `DB_PORT` | `5432` |
| `DB_NAME` | `farmaerp` |
| `TRUST_PROXY` | `true` |
| `FARMAERP_MIGRATOR_PASSWORD` | Segredo gerado |
| `FARMAERP_APP_PASSWORD` | Segredo gerado |
| `TERMINAL_TOKEN_SECRET` | Segredo gerado |
| `FISCAL_ENCRYPTION_KEY` | Chave gerada, 32 bytes em base64 (veja "Atualizar para a configuração fiscal") |
| `RELEASES_DIR` | `/data/releases` (volume das versões do PDV; veja "Atualizar para as versões do PDV") |
| `STAFF_APP_MIN_VERSION` | Opcional. Versão mínima do app Suri Equipe (ex.: `0.2.0`); abaixo dela o app pede para atualizar |
| `SUPPORT_FILES_DIR` | Opcional. Sem ela, a API usa `/data/support` quando o volume está montado (veja "Atualizar para o chat de suporte") |
| `TASK_FILES_DIR` | Opcional. Sem ela, os anexos das tarefas ficam na subpasta `tasks` do volume do suporte (veja "Atualizar para o controle de tarefas") |
| `FCM_SERVICE_ACCOUNT` | Opcional. Chave do Firebase que envia os avisos ao Suri Equipe com o app fechado (veja "Atualizar para os avisos com o app fechado"). Sem ela, os avisos ficam desligados |
| `TURN_URLS`, `TURN_SECRET` | Opcionais. Servidor de apoio das chamadas de áudio e vídeo do suporte (veja "Atualizar para as chamadas do suporte"). Sem elas, a chamada só fecha quando as duas redes permitem a ligação direta |
| `STUN_URLS` | Opcional. Sem ela, usa o endereço público do Google para cada aparelho descobrir o próprio endereço; `off` desliga |
| `IMPORTS_DIR` | Opcional. Sem ela, a API usa `/data/imports` quando o volume está montado (veja "Atualizar para a importação de notas") |
| `RELEASE_UPLOAD_TOKEN` | Segredo gerado, com ao menos 32 caracteres (o mesmo do segredo do GitHub) |
| `DFE_REAL_INVOICES` | Opcional. `on` faz o download das notas de compra buscar na Sefaz de produção (veja "Download de notas reais na homologação") |
| `POSTGRES_ADMIN_PASSWORD` | Senha do banco (passo 2). **Só no primeiro deploy** |
| `BOOTSTRAP_ADMIN_EMAIL` | E-mail do primeiro administrador. **Só no primeiro deploy** |
| `BOOTSTRAP_ADMIN_PASSWORD` | Senha inicial, com ao menos 10 caracteres. **Só no primeiro deploy** |
| `BOOTSTRAP_GROUP_NAME` | Nome do grupo econômico, se ainda não existir nenhum. **Só no primeiro deploy** |

Clique em **Implantar** e confira `/health` no endereço da API.

Entre na retaguarda com o e-mail e a senha inicial, e defina a senha definitiva.

Depois disso, **apague `POSTGRES_ADMIN_PASSWORD` e as variáveis `BOOTSTRAP_`**, salve e clique em **Implantar** de novo. A API deve subir normalmente sem elas.

### 5. Serviço da retaguarda

Crie um serviço **App** chamado `web`, com a mesma origem:

- **Caminho de Build:** `/`
- **Build:** **Dockerfile**, com o arquivo `apps/web/Dockerfile`.
- **Domínio:** edite o endereço gratuito e troque a porta `80` por `3000`.
- **Aba Segurança (só na homologação):** crie um usuário e uma senha de acesso **antes de publicar**. Essa camada a mais mantém a homologação fora do alcance de visitantes. A produção usa só o login do sistema.

Variáveis:

| Nome | Valor |
|---|---|
| `APP_ENV` | `homologation` |
| `API_URL` | `http://farmaerp-hom_api:3001` (endereço interno) |

Clique em **Implantar**. O build roda na própria VPS, então publique um serviço de cada vez.

### 6. Publicação

A **API** é publicada pelo CI depois do `ci-ok` no `main` (`scripts/deploy/deploy-homologation.mjs`, segredo `EASYPANEL_DEPLOY_HOM_API`):
- se o servidor não atende, insiste por 5 minutos e, se preciso, tenta de novo de outra máquina do GitHub;
- só termina quando o `/health` mostra a versão nova (campo `version`, a impressão digital do código da imagem);
- se nada mudou na API, não publica de novo.

A **retaguarda** é montada no GitHub (job "Imagem da retaguarda") e guardada em `ghcr.io/jfdolinski/farmaerp-web:homologation`; o servidor só baixa a imagem pronta. Montar no servidor usa muita memória e já derrubou a homologação (22/12/2026). Com o segredo `EASYPANEL_DEPLOY_HOM_WEB`, ela sai sozinha depois da API, com a mesma conferência de versão, em `/api/health`.

Para ligar (uma vez só):

1. **Imagem pública:** no GitHub, perfil › **Packages** › `farmaerp-web` › **Package settings** › **Change visibility** › **Public**. O código já é público e a imagem não leva segredo nenhum. Um pacote público não volta a ser privado.
2. **Origem no EasyPanel:** serviço `web` › **Source** (Origem) › **Docker Image** (Imagem Docker), imagem `ghcr.io/jfdolinski/farmaerp-web:homologation`, sem usuário nem senha. Salve e clique em **Deploy** (Implantar). Variáveis, domínio e segurança não mudam.
3. **Publicação automática:** no serviço `web` › **Deployments**, copie a **Deployment Trigger URL**. No GitHub, repositório › **Settings** › **Secrets and variables** › **Actions** › **New repository secret**, com o nome `EASYPANEL_DEPLOY_HOM_WEB`. A URL contém um token: não a mande por chat.

Para voltar uma versão, troque `homologation` pela etiqueta da versão desejada (as etiquetas ficam na página do pacote) e clique em **Deploy**. Para desfazer tudo, volte a origem para o GitHub.

A URL contém um token, então trate-a como senha.

### 7. Conferência

- [ ] `https://farmaerp-hom-api.b6nhiy.easypanel.host/health` responde `{"status":"ok","database":"up","version":"…"}`.
- [ ] `https://farmaerp-hom-api.b6nhiy.easypanel.host/admin/terminals` responde com erro `FA402`.
- [ ] `https://farmaerp-hom-web.b6nhiy.easypanel.host` pede usuário e senha.
- [ ] Depois da senha de acesso, a retaguarda pede o login e mostra a etiqueta "Homologação" logo abaixo do logotipo.
- [ ] Depois do login, aparece o terminal `1 · Caixa 1`.
- [ ] O banco não responde de fora: a porta `5432` da VPS está fechada.
- [ ] `POSTGRES_ADMIN_PASSWORD` e as variáveis `BOOTSTRAP_` não estão mais na API.

### 8. PDV apontando para a homologação

Em `apps/pdv`:

```bash
flutter run -d windows --dart-define=APP_ENV=homologation --dart-define=API_URL=https://farmaerp-hom-api.b6nhiy.easypanel.host
```

Fora de desenvolvimento, o PDV recusa um endereço que não seja HTTPS.

**Atenção:** a chave do terminal fica em `%APPDATA%\br.com.farmaerp\farmaerp_pdv`, a mesma pasta em qualquer ambiente. Ao alternar entre desenvolvimento e homologação na mesma máquina, o PDV tenta usar o terminal do outro ambiente. Para recomeçar, feche o PDV e apague essa pasta.

## Segurança do painel

- **Use só o endereço com HTTPS.** Ele fica em **Configurações > Geral**, na seção **Domínio do Painel**.
- **Feche a porta `3000`.** Desmarcar **Servir no endereço IP** não basta: o painel continua abrindo em `http://<ip>:3000`. Bloqueie essa porta no firewall da Hostinger e mantenha abertas a `22`, a `80` e a `443`.
- **Troque as credenciais usadas pelo IP.** Senha do painel, token do GitHub e senhas coladas passaram sem criptografia enquanto o acesso era por `http://`.

## Trocar os segredos da API

A tela **Plataforma** mostra um aviso vermelho quando `TERMINAL_TOKEN_SECRET` ou `FISCAL_ENCRYPTION_KEY` estão com o valor do `.env.example` (que é público). Para trocar, em **api > Ambiente**:

- **`TERMINAL_TOKEN_SECRET`**: ponha um valor novo de 32 caracteres ou mais e publique. Os terminais se autenticam de novo sozinhos com a chave do aparelho (o token deles vale 15 minutos); nada precisa ser refeito.
- **`FISCAL_ENCRYPTION_KEY`**: copie o valor atual para `FISCAL_ENCRYPTION_KEY_PREVIOUS`, gere a chave nova (`node -e "console.log(require('crypto').randomBytes(32).toString('base64'))"`), ponha em `FISCAL_ENCRYPTION_KEY` e publique. Certificado, CSC e senhas já guardados continuam abrindo pela chave anterior; o que for gravado depois usa a nova. Mantenha a variável anterior enquanto houver algo guardado com ela: para aposentá-la, envie de novo o certificado, o CSC e as senhas (e-mail, SNGPC, PBM, Flow, Catálogo e CSRT).

## Atualizar uma homologação publicada antes do login

1. Em **api > Ambiente**, apague `ADMIN_INTERNAL_SECRET` e acrescente `BOOTSTRAP_ADMIN_EMAIL` e `BOOTSTRAP_ADMIN_PASSWORD`.
2. Em **web > Ambiente**, apague `ADMIN_INTERNAL_SECRET`.
3. Clique em **Implantar** na API e, depois, na retaguarda.
4. Entre na retaguarda com o novo e-mail e defina a senha definitiva.
5. Apague as variáveis `BOOTSTRAP_` da API e clique em **Implantar** de novo.

Os terminais já aprovados continuam funcionando.

## Zerar a homologação e recriar o acesso

Só na homologação, e só com o pedido do responsável. Os dados de teste são apagados de vez.

1. No console do Postgres (ícone `>_`, **Postgres Client**), conecte com `\c farmaerp` e confira o nome do banco e do projeto.
2. Rode, numa linha só:
   `BEGIN; DROP SCHEMA app, db_migrations, ext, public CASCADE; CREATE SCHEMA public; GRANT CREATE, USAGE ON SCHEMA public TO farmaerp_migrator; GRANT USAGE ON SCHEMA public TO farmaerp_app; COMMIT;`
3. Em **api > Ambiente**, acrescente `BOOTSTRAP_ADMIN_EMAIL` e `BOOTSTRAP_ADMIN_PASSWORD` (a senha que você vai usar, com ao menos 10 caracteres). O seed da homologação não cria senha: a de exemplo é pública e só existe em desenvolvimento.
4. Clique em **Implantar** na API: as migrations e o seed recriam tudo, e o administrador do deploy entra no grupo de demonstração e administra a plataforma.
5. Entre na retaguarda com esse e-mail, defina a senha definitiva, apague as variáveis `BOOTSTRAP_` e implante a API de novo.
6. Cadastre as empresas em **Plataforma** e pareie os terminais de novo (no PDV, se preciso, apague a pasta `%APPDATA%\br.com.farmaerp\farmaerp_pdv`).

## Atualizar para perfis e permissões

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. A migration dá o perfil Administrador a quem era administrador, e os demais usuários ficam sem perfil, até um administrador atribuir.

## Atualizar para o cadastro de produtos

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. A migration ativa as extensões `pg_trgm` e `unaccent`, que já vêm na imagem oficial do PostgreSQL, e o Gerente passa a ver produtos. Em homologação, o seed cria um Catálogo fictício.

## Atualizar para preço, PMC e status por filial

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. Toda filial e produto recebem uma linha de status ativa. Depois, informe o estado de cada filial em **Produtos > Estrutura**: sem ele, produto com a flag PMC não aceita preço.

## Atualizar para o motor de regras

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. Em homologação, o seed cria regras fictícias. Em produção não nasce nenhuma regra, porque os percentuais são decisão de cada rede.

## Atualizar para o estoque

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. O Gerente passa a ver o estoque e a registrar perdas. Em homologação, o seed cria um saldo fictício.

## Atualizar para transferência e inventário

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda.

## Atualizar para o cadastro de clientes

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. O Gerente passa a ver e cadastrar clientes. Em homologação, o seed cria um cliente fictício.

## Atualizar para convênios e consulta de CNPJ

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. A API passa a consultar `brasilapi.com.br`, `receitaws.com.br` e `open.cnpja.com` quando alguém pede a consulta de um CNPJ: se a VPS bloquear saída para a internet, a consulta avisa e o cadastro segue manual.

## Atualizar para as séries por terminal

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. Os terminais de caixa e de autoatendimento já aprovados recebem as séries automaticamente, e elas aparecem em **Fiscal**.

## Atualizar para o cadastro de empresas e filiais

Nenhuma variável muda. Clique em **Implantar** na API e, depois, na retaguarda. Numa produção nova, a primeira empresa é cadastrada em **Empresas**, logo depois do primeiro acesso.

## Atualizar para a configuração fiscal

Esta atualização tem **uma variável nova**, então crie a variável antes de implantar:

1. Gere a chave no seu computador. O valor aparece só no seu terminal:

   ```bash
   node -e "console.log(require('crypto').randomBytes(32).toString('base64'))"
   ```

2. No serviço `api`, em **Ambiente**, inclua `FISCAL_ENCRYPTION_KEY` com esse valor e salve.
3. Implante a API, confira e implante a retaguarda.

Cuidados com a chave:

- Use uma chave diferente em cada ambiente, e nunca a versione.
- Guarde uma cópia fora da VPS, como as outras senhas. O backup do banco não traz a chave: sem ela, o que está guardado não abre, e cada filial precisa enviar de novo o certificado e o CSC.
- Trocar a chave tem o mesmo efeito. Só troque se ela tiver vazado, e peça o reenvio em todas as filiais.

Sem a variável, a API sobe normalmente: só o envio de certificado e de CSC fica indisponível, com o código FA915.

## Atualizar para as versões do PDV

A central passa a guardar as versões do PDV e a entregar a atualização aos terminais. São **um volume e duas variáveis novas** no serviço `api`. Sem elas, a API sobe normalmente: só o envio de versões (FA876) e o download pelos PDVs (FA875) ficam indisponíveis.

1. No serviço `api`, em **Montagens** (Mounts), crie um **volume** com o nome `releases` e o caminho de montagem `/data/releases`. O volume guarda os instaladores entre um deploy e outro.
2. Gere o token de envio no seu computador. O valor aparece só no seu terminal:

   ```bash
   node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"
   ```

3. Em **Ambiente**, inclua `RELEASES_DIR` com `/data/releases` e `RELEASE_UPLOAD_TOKEN` com o token. Salve.
4. Implante a API, confira e implante a retaguarda.
5. No GitHub (Settings → Secrets and variables → Actions), cadastre o mesmo token no segredo `RELEASE_UPLOAD_TOKEN`.
6. Gere a chave de assinatura das versões, **uma vez**, no seu computador, com um arquivo **fora** do repositório:

   ```bash
   node scripts/release/generate-update-key.mjs C:caminhoseguroarmaerp-update-key.txt
   ```

   - O conteúdo do arquivo (chave privada) vai no segredo `UPDATE_SIGNING_KEY` do GitHub: `gh secret set UPDATE_SIGNING_KEY < C:caminhoseguroarmaerp-update-key.txt`. Guarde uma cópia em local seguro e não mande por chat.
   - A chave pública, mostrada na tela, entra em `scripts/release/update-keys.json`, `apps/api/src/releases/update-keys.ts` e `apps/pdv/lib/update/update_signature.dart` (os testes conferem que são iguais). Só depois disso o CI consegue publicar.
   - Essa é a chave de **teste e homologação** (`keys`). A produção usa **outro par**, gerado do mesmo jeito quando a produção existir: a pública entra em `production` (no `update-keys.json` e em `UPDATE_PRODUCTION_PUBLIC_KEYS` da API), a privada vai num segredo próprio do GitHub, e o instalador de produção é gerado com `-AppEnv production -UpdateKeys <pública de produção>`. A API e o PDV de produção recusam versão assinada com a chave da homologação.

### Publicar uma versão do PDV

1. A versão sai sozinha, uma vez por dia (4h17, horário de Brasília): se algo do PDV mudou no `main` desde a última versão, o workflow "Versão do PDV" junta tudo numa versão só, com o número seguinte ao da última tag `pdv-v*`, e cria a tag nova. Não é preciso criar tag à mão. Correção urgente não espera: em Actions › Versão do PDV › Run workflow, marque "publicar". Para escolher o número (mudar de 0.2 para 0.3, por exemplo) ou republicar um commit, a tag manual continua valendo: `git tag pdv-v1.2.3` e `git push origin pdv-v1.2.3`.
2. O workflow tem duas etapas: a primeira (Windows) roda os testes do PDV e gera o instalador, sem acesso a nenhum segredo; a segunda (Linux) cria a tag, assina e envia para a homologação, só para os terminais de teste. O instalador também fica nos artefatos do workflow, para a primeira instalação em uma máquina nova.
3. Confira nos terminais de teste (Terminais → versão e última atualização) e libere para a rede em `/plataforma/versoes`.

Cuidados:

- Use um token diferente em cada ambiente e nunca o versione.
- Quem tem o token consegue enviar arquivos, mas não consegue publicar versão que o PDV aceite: o PDV só instala o que estiver assinado com a chave que só o CI tem.
- As versões ficam em `/plataforma/versoes`, só para o administrador da plataforma: liberar para a rede ou retirar. Em Terminais, cada cliente marca os terminais de teste, que recebem a versão primeiro.

## Atualizar para o envio do SNGPC

Não há variável obrigatória nova. A credencial do SNGPC de cada filial é criptografada com a `FISCAL_ENCRYPTION_KEY` que já existe; sem ela, o cadastro da credencial responde FA915.

O envio real fica **desligado** até a documentação da API nova da Anvisa ser conferida. Para ligar, mais tarde, no serviço `api`:

| Nome | Valor |
|---|---|
| `SNGPC_LIVE` | `true` |
| `SNGPC_URL` | Endereço HTTPS do SNGPC (da documentação oficial) |

Desligado, a rotina monta as remessas e espera; nada sai da VPS.

## Ligar o Catálogo externo

O Catálogo do Suri é uma cópia do serviço catalogo-produtos. Cada filial é uma empresa no Catálogo, com a própria chave: uma vez ao dia, de madrugada, a API verifica o Catálogo (os dados do produto ficam gravados uma vez só), e o código de barras que a cópia ainda não tem é consultado na hora com a chave da filial de quem cadastra.

1. No serviço `api`, em **Ambiente**, inclua `CATALOG_URL` com o endereço do Catálogo, sem barra no fim (por exemplo `https://catalogo.b6nhiy.easypanel.host`), e implante a API.
2. No Catálogo, em **Empresas**, cadastre cada filial (pelo CNPJ dela) e gere a chave de acesso. Ela aparece uma vez só: copie na hora.
3. Na retaguarda, em **Fiscal**, aba **Catálogo**, cole a chave de cada filial (quem cuida do certificado da filial). A chave é conferida no Catálogo antes de ser salva e fica cifrada com a `FISCAL_ENCRYPTION_KEY`; a tela mostra só o começo dela.
4. Ao salvar a chave, a cópia começa na hora (depois vêm as imagens e a tributação); daí em diante, uma vez ao dia, de madrugada (acompanhe em `/plataforma/rotinas`). O botão **Atualizar agora** em `/plataforma`, aba **Catálogo**, faz o mesmo a qualquer momento, e a aba mostra as filiais sem chave.

Sem `CATALOG_URL`, a ligação fica desligada e as telas avisam. Cada chamada com a chave conta na cobrança da filial no Catálogo: a verificação horária só baixa de novo quando o catálogo mudou (ETag), e as imagens (que não pedem chave) vêm só dos itens vinculados a algum produto. Trocar a `FISCAL_ENCRYPTION_KEY` obriga a cadastrar as chaves de novo. `CATALOG_WORKER=off` desliga só a rotina horária.

## Ligar o clima das filiais (INMET)

O painel mostra a chuva e a temperatura de cada dia sob as vendas por dia e o quadro "Clima e vendas". Os dados vêm das estações automáticas do INMET, pela rotina **Clima das filiais**, uma vez ao dia, de madrugada (acompanhe em `/plataforma/rotinas`). Ela usa duas fontes:

- **Pacotes anuais abertos** (`portal.inmet.gov.br/dadoshistoricos`, sem token): um ZIP por ano com todas as estações (cerca de 90 MB), que o INMET republica de tempos em tempos, em geral uma vez por mês. A rotina só baixa quando o pacote mudou ou quando uma filial passou a usar uma estação nova, e grava os últimos 400 dias. É o histórico; os dias mais recentes ficam faltando até a próxima publicação do INMET.
- **API com token** (`apitempo.inmet.gov.br`): os dias recentes, até ontem (o INMET entrega os últimos 90). Só roda com `INMET_TOKEN`.

1. Cada filial precisa da **localização** (latitude e longitude) no cadastro, a mesma do ponto pelo celular. Filial sem localização aparece no painel como "sem clima".
2. Em `/plataforma/rotinas`, use **Executar agora** na rotina Clima das filiais para a primeira carga (leva cerca de um minuto por ano baixado).
3. Para ter o clima até ontem, peça o token da API ao INMET, por e-mail, em `cadastro.act@inmet.gov.br` (informe nome, instituição e a finalidade). No serviço `api`, em **Ambiente**, inclua `INMET_TOKEN` com o token e implante a API. O token é segredo: fica só no EasyPanel.

Sem `INMET_TOKEN`, a rotina roda só com os pacotes anuais. O clima vale por estação: a filial usa a estação operante mais próxima (até 3, a no máximo 150 km) e, em cada dia, a mais próxima que tem dado. O servidor da API precisa alcançar `portal.inmet.gov.br` e de espaço temporário em disco para o pacote, apagado ao fim da leitura. `WEATHER_WORKER=off` desliga a rotina.

## Exportação de XML (Fiscal › Exportar XML)

Não precisa de configuração. Os arquivos gerados ficam por 7 dias em `xml-export`, dentro do volume da importação de notas (`/data/imports`, o mesmo de [Atualizar para a importação de notas](#atualizar-para-a-importação-de-notas)); a rotina **Exportação de XML** apaga os vencidos sozinha. Sem esse volume, os arquivos vão para a pasta temporária do servidor e somem a cada publicação da API: a tela avisa para pedir a exportação de novo. `XML_EXPORT_DIR` troca a pasta e `XML_EXPORT_WORKER=off` desliga a rotina. Quem exporta precisa da permissão **Exportar os XML das notas** no perfil (o Administrador já tem).

### Envio automático ao contador (Fiscal › Contador)

Também não precisa de configuração no servidor. Para funcionar:

1. Em **Administração › E-mail das filiais**, salve a conta e a senha de app do e-mail de pelo menos uma filial de cada empresa (é por ela que o e-mail sai).
2. Em **Fiscal › Contador**, cadastre o contador, marque o envio automático e escolha o dia.
3. Dê a permissão **Cadastrar o contador e enviar os XML a ele** a quem cuida disso (o Administrador já tem).

O envio usa os arquivos da exportação de XML: sem o volume `/data/imports`, uma publicação da API no meio de um envio faz o arquivo sumir e o envio falha com o aviso para enviar de novo. As rotinas **Envio de XML ao contador** (04:40) e **E-mail ao contador** aparecem em Plataforma › Rotinas; `MAIL_WORKER=off` desliga as duas junto com os outros e-mails.

## Ligar o cadastro da tela de entrada ("Cadastre-se")

A tela de entrada tem o link "Cadastre-se". Quando o CNPJ informado é de uma filial cliente, o e-mail de finalizar sai pela conta de e-mail dessa filial.

1. No serviço `api`, em **Ambiente**, inclua `WEB_URL` com o endereço público da retaguarda, com `https://` e sem barra no fim (na homologação, `https://farmaerp-hom-web.b6nhiy.easypanel.host`), e implante a API.
2. Na retaguarda, em **Administração > E-mail das filiais**, a filial precisa ter a conta de e-mail salva com a senha.
3. Faça um cadastro de teste com o CNPJ dessa filial e confira em **Plataforma > Cadastros**: "Na fila de envio" e, em até um minuto, "E-mail enviado".

Sem `WEB_URL`, os cadastros ficam na fila e o e-mail de finalizar não sai (a API registra um aviso no log); o aviso de cadastro novo ao administrador da plataforma sai mesmo assim, sem o endereço da lista. Para receber esse aviso por e-mail, o usuário administrador da plataforma precisa ter e-mail no cadastro. O nome, o e-mail e o WhatsApp de cada cadastro são apagados 90 dias depois, sozinhos. `MAIL_WORKER=off` desliga as rotinas de e-mail, inclusive esta.

## Ligar o Flow (entregas e pedidos)

As vendas do balcão marcadas como entrega vão para o Flow, pelo contrato em [flow-api.md](flow-api.md). Cada filial é uma loja no Flow, com a própria chave.

1. No serviço `api`, em **Ambiente**, inclua `FLOW_URL` com o endereço base da API do Flow, sem barra no fim (por exemplo `https://flw.b6nhiy.easypanel.host/api`), e implante a API.
2. No Flow, gere a chave de cada loja (começa com `flw_`).
3. Na retaguarda, em **Administração > Flow**, cole a chave de cada filial (quem tem a permissão "Configurar a integração com o Flow"; de início, só o Administrador). A chave é conferida no Flow (`GET /erp/v1/ping`) antes de ser salva e fica cifrada com a `FISCAL_ENCRYPTION_KEY`.
4. A rotina envia a fila a cada 30 segundos. Entregas de mais de 24 horas antes da primeira chave da filial não vão (ficam recusadas como "fila antiga"). A situação de cada entrega aparece na venda.
5. Pedidos: a mesma rotina busca os pedidos pendentes de cada filial com chave a cada 2 minutos e os confirma ao Flow. O pedido novo vira orçamento F no caixa da loja; o recusado (produto que a loja não vende, sem preço) aparece na tela do Flow com o motivo.
6. Avisos: no Flow, configure o aviso (webhook) de cada loja para `{endereço da API do Suri}/integrations/flow/branches/{id da filial}/webhook`. A tela do Flow mostra o caminho de cada filial. Na homologação, o endereço da API é `https://farmaerp-hom-api.b6nhiy.easypanel.host`. O aviso é assinado com a chave da loja; `delivery.status` mostra na venda a situação da entrega e `order.created` antecipa a busca.

Sem `FLOW_URL`, a ligação fica desligada e a tela avisa. Chave recusada pelo Flow (401/403) para a filial por 6 horas, até trocarem a chave. Trocar a `FISCAL_ENCRYPTION_KEY` obriga a cadastrar as chaves de novo. `FLOW_WORKER=off` desliga só a rotina.

## Ligar o WhatsApp (Evolution API)

As filiais enviam mensagens pelo WhatsApp por meio da Evolution API, um serviço gratuito que roda ao lado da API do Suri, só na rede interna. Ele usa o WhatsApp Web (não é a API oficial da Meta): o número pode ser bloqueado pelo WhatsApp se enviar demais ou para quem não espera a mensagem. Por isso o Suri envia devagar, com limites por número.

1. **Banco do serviço.** No projeto do EasyPanel, crie um serviço **Postgres** só para ele (por exemplo `evolution-db`), com senha própria e **sem** porta exposta. Não use o banco do Suri: o serviço cria as próprias tabelas.
2. **Serviço.** Crie um serviço **App** chamado `evolution`, com origem **Imagem Docker** `evoapicloud/evolution-api:v2.3.8`. Use sempre uma versão fixa, nunca `latest`: a atualização é trocar o número aqui, depois de testar na homologação.
3. Em **Ambiente** do `evolution`:

   | Variável | Valor |
   |---|---|
   | `SERVER_URL` | `http://farmaerp-hom_evolution:8080` |
   | `SERVER_PORT` | `8080` |
   | `AUTHENTICATION_API_KEY` | Chave longa e aleatória, gerada no gerador de senhas do EasyPanel (32 caracteres ou mais). É um segredo: não vai para o repositório nem para conversas |
   | `DATABASE_PROVIDER` | `postgresql` |
   | `DATABASE_CONNECTION_URI` | `postgresql://USUARIO:SENHA@farmaerp-hom_evolution-db:5432/BANCO?schema=public` (os dados do passo 1) |
   | `DATABASE_CONNECTION_CLIENT_NAME` | `suri` |
   | `DATABASE_SAVE_DATA_INSTANCE` | `true` |
   | `DATABASE_SAVE_DATA_NEW_MESSAGE` | `true` (sem ela, o serviço não avisa "entregue" e "lida") |
   | `DATABASE_SAVE_MESSAGE_UPDATE` | `true` |
   | `DATABASE_SAVE_DATA_CONTACTS` | `false` |
   | `DATABASE_SAVE_DATA_CHATS` | `false` |
   | `DATABASE_SAVE_DATA_LABELS` | `false` |
   | `DATABASE_SAVE_DATA_HISTORIC` | `false` |
   | `CACHE_REDIS_ENABLED` | `false` |
   | `CACHE_LOCAL_ENABLED` | `true` |
   | `TELEMETRY_ENABLED` | `false` |
   | `CONFIG_SESSION_PHONE_CLIENT` | `Suri` (nome que aparece em "Dispositivos conectados" no celular) |
   | `LOG_LEVEL` | `ERROR,WARN` |

4. Em **Montagens**, inclua um volume em `/evolution/instances`. Em **Domínios**, **não** crie domínio: o serviço fica só na rede interna (quem tem a chave e alcança o endereço envia mensagens pelos números das filiais).
5. Implante o `evolution` e confira no log que ele subiu sem erro de banco.
6. No serviço `api`, em **Ambiente**, inclua e implante:

   | Variável | Valor |
   |---|---|
   | `EVOLUTION_URL` | `http://farmaerp-hom_evolution:8080` |
   | `EVOLUTION_API_KEY` | A mesma chave do passo 3 |
   | `EVOLUTION_WEBHOOK_URL` | `http://farmaerp-hom_api:3001` (endereço interno da API do Suri, por onde o serviço avisa a conexão e a entrega) |

7. Publique também a retaguarda. Em **Administração > WhatsApp** (quem tem a permissão "Ligar o WhatsApp da filial, definir os limites e acompanhar os envios"; de início, só o Administrador), escolha a filial, clique em **Conectar o número** e leia o QR Code com o celular da filial (WhatsApp > Dispositivos conectados > Conectar dispositivo). Faça um **envio de teste** para o seu próprio número.

Como funciona: cada mensagem é uma linha na fila do banco; a rotina `whatsapp` (aparece em `/plataforma/rotinas`) envia uma por número de cada vez, respeitando o intervalo, os limites por hora e por dia e o horário de envio de cada filial (padrão: 30 por hora, 200 por dia, 30 segundos entre uma e outra, das 08:00 às 20:00). Cinco falhas seguidas pausam o número por uma hora. O celular da filial precisa continuar com o WhatsApp instalado e abrir o aplicativo de tempos em tempos (o WhatsApp desconecta aparelhos vinculados depois de cerca de 14 dias com o celular parado). O banco do serviço guarda as mensagens enviadas (é o que permite o aviso de entrega): entra no backup e no cuidado com dados pessoais como o banco do Suri.

Mensagens automáticas: na aba **Mensagens automáticas** da mesma tela, cada filial liga o que quer enviar (nota da venda, crediário a vencer, crediário vencido) e ajusta o texto e os dias; tudo nasce desligado. Só recebe o cliente com o consentimento "Receber mensagens pelo WhatsApp" marcado no cadastro (aba de consentimentos do cliente) e telefone preenchido. Os avisos do crediário entram na fila pela rotina `whatsapp_notices`, de madrugada, e saem a partir do horário de envio da filial.

Mensagens enviadas por uma pessoa (permissão "Enviar mensagem de WhatsApp pelo cadastro do cliente e do fornecedor"; de início, só o Administrador; dê a quem precisa em **Perfis**): o botão **Enviar WhatsApp** no cadastro do cliente (só para quem autorizou) e do fornecedor manda um texto livre para aquela pessoa; no **pedido de compra** e na **carta de correção** da nota de compra, **Enviar por WhatsApp** manda um resumo com o PDF anexado para o telefone do cadastro do fornecedor. Tudo passa pela mesma fila e aparece na aba **Mensagens**.

Sem as três variáveis, o WhatsApp fica desligado: a tela avisa e as mensagens esperam na fila. Trocar a `AUTHENTICATION_API_KEY` exige trocar a `EVOLUTION_API_KEY` junto; os números continuam conectados, e basta abrir a tela e clicar em conectar para os avisos voltarem a valer com a chave nova. `WHATSAPP_WORKER=off` desliga só a rotina de envio.

## Antes de publicar a produção

A produção usa os mesmos passos, em um projeto próprio e com segredos próprios, mas depende destes itens:

- [ ] VPS própria, sem dividir recursos com outros sistemas.
- [ ] Decisão sobre como publicar: manualmente pelo painel, sem o job automático.
- [ ] [Backup diário do banco](https://easypanel.io/docs/backups/database), com destino fora da VPS.
- [ ] Restauração testada: recupere um backup em um banco separado e confira os dados. Backup sem restauração testada não é garantia.
- [ ] Prazo de retenção do IP nos logins (90 dias hoje) confirmado com o jurídico ou a contabilidade.
- [ ] `FISCAL_ENCRYPTION_KEY` própria da produção, com cópia guardada fora da VPS.
- [ ] Volume `/data/releases` e `RELEASE_UPLOAD_TOKEN` próprios da produção.
- [ ] Certificado de assinatura de código (Authenticode) para o instalador do PDV, para o Windows não mostrar "Editor desconhecido" na primeira instalação.

O seed se recusa a rodar em produção, e a senha de exemplo existe só em desenvolvimento.

## Variáveis e segurança

- **Senhas no contêiner:** o `docker-entrypoint.sh` remove a senha de dono antes de iniciar a API, então o processo não a recebe. Quem tem acesso ao painel ou ao console do contêiner ainda consegue vê-la.
- **Variáveis no build:** o EasyPanel repassa as variáveis como argumentos de build. Os Dockerfiles não as declaram, para que não fiquem gravadas na imagem. Não acrescente `ARG` com segredos.
- **Capacidade:** a VPS atual tem 1 núcleo e 3,8 GB de memória e é compartilhada com o `etiquetas-saas`. Serve para homologação, mas a produção da rede deve ter uma VPS própria.
- **Credenciais iniciais:** `BOOTSTRAP_ADMIN_PASSWORD` só serve para o primeiro acesso, porque a troca é obrigatória. Se o e-mail já tiver acesso, a variável é ignorada e nunca sobrescreve a senha.
- **JIT do PostgreSQL:** a API abre as conexões com `jit=off`, porque o banco gastava até 1,3 s compilando as consultas grandes das telas (entrada de mercadoria, preços) antes de rodá-las em milissegundos; numa VPS de 1 núcleo pesa ainda mais. Não precisa mexer no serviço do PostgreSQL. `DB_JIT=on` na API volta ao padrão do servidor, se um dia um relatório pesado precisar.
- **Consultas lentas:** a API conta as requisições de 1 segundo ou mais em Plataforma › Consultas lentas. `SLOW_REQUEST_MS` na API muda o limite (em milissegundos); `0` desliga.
- **Uma instância:** o limite de tentativas fica em memória, então a API deve rodar com uma única réplica por enquanto.

## Problemas comuns

| O que aparece | O que fazer |
|---|---|
| `A variável APP_ENV precisa ser...` | Confira o valor de `APP_ENV` |
| `Configuração inválida: ...` | A mensagem lista as variáveis faltando ou curtas |
| `O banco recusou o acesso` | No primeiro deploy, defina `POSTGRES_ADMIN_PASSWORD`. Depois, confira `FARMAERP_MIGRATOR_PASSWORD` |
| `Falha ao preparar o banco` | Confira `DB_HOST` e os logs do banco. A versão anterior deve ser mantida |
| Retaguarda volta sempre ao login | Em ambiente publicado, o cookie exige HTTPS: confira se o endereço usa `https://` |
| Retaguarda mostra `FA001` | Confira `API_URL` e se a API está no ar |
| `Cannot find public repository and your Github token is missing` | Configure o token em **Configurações > Github** |
| Endereço responde `Bad Gateway` | Confira se o domínio aponta para a porta do serviço (`3001` na API, `3000` na retaguarda) |

Para testar as imagens localmente, sem o EasyPanel:

```bash
npm run test:images
```

## Atualizar para a importação de notas

A importação das notas do sistema anterior (.zip de até 1 GB) guarda o arquivo numa pasta da API enquanto ele é processado; depois de processado, o arquivo é apagado.

1. No serviço `api`, em **Montagens** (Mounts), crie um **volume** com o nome `imports` e o caminho de montagem `/data/imports`.
2. Implante a API, confira e implante a retaguarda.

Não precisa de variável: a API encontra o volume em `/data/imports` (`IMPORTS_DIR` só para outro caminho). Sem o volume, os arquivos ficam dentro do contêiner e somem a cada deploy. Se a importação responder FA740, a API não conseguiu usar a pasta: confira o caminho de montagem do volume. `IMPORTS_WORKER=off` desliga o processamento (só para testes).

A rotina que lê os dados completos do XML das notas de compra já recebidas (e das baixadas da Sefaz) roda de minuto em minuto, sem variável. `PURCHASE_CONTENT_WORKER=off` desliga (só para testes).

## Atualizar para o chat de suporte

O chat de suporte (Suri Equipe ↔ Plataforma) guarda as imagens, os áudios e os vídeos numa pasta da API, fora do banco. Cada arquivo fica 10 dias; depois disso a rotina da API o apaga e a mensagem passa a mostrar "anexo expirado". O texto das conversas fica no banco.

1. No serviço `api`, em **Montagens** (Mounts), crie um **volume** com o nome `support` e o caminho de montagem `/data/support`.
2. Inclua o volume no backup da VPS (os arquivos não estão no backup do banco).
3. Implante a API, confira e implante a retaguarda.
4. Em **Perfis**, ligue a permissão "Conversar com o suporte pelo Suri Equipe" para quem deve falar com o suporte. Nenhum perfil recebe sozinho (só o Administrador, que tem todas).

Não precisa de variável: a API encontra o volume em `/data/support` (`SUPPORT_FILES_DIR` só para outro caminho). Sem o volume, os arquivos ficam dentro do contêiner e somem a cada deploy. Se o envio de anexo responder FA599, a API não conseguiu gravar na pasta: confira o caminho de montagem do volume. `SUPPORT_WORKER=off` desliga a rotina que apaga os anexos vencidos (só para testes).

Espaço: imagem e áudio têm até 10 MB e vídeo até 50 MB, guardados por 10 dias. Acompanhe o uso do disco da VPS nas primeiras semanas.

## Atualizar para o controle de tarefas

As tarefas (Tarefas › Minhas tarefas, Acompanhamento e Rotinas) guardam as fotos, os vídeos e os áudios numa pasta da API, fora do banco: a subpasta `tasks` do mesmo volume do chat de suporte (`/data/support`). Diferente dos anexos do suporte, os das tarefas não são apagados sozinhos: são o comprovante do que foi feito.

1. Confira que o serviço `api` tem o volume `support` montado em `/data/support` (passo 1 de "Atualizar para o chat de suporte"). Se já tem, não há o que criar.
2. Confira que o volume está no backup da VPS (os arquivos não estão no backup do banco).
3. Implante a API, confira e implante a retaguarda.
4. Em **Perfis**, o Gerente já recebe "Cadastrar as rotinas de tarefas" e "Acompanhar, avaliar e cancelar tarefas"; ligue para os outros perfis que devem ter. Executar a tarefa não pede permissão: basta ter um dos perfis da rotina na filial.

Não precisa de variável (`TASK_FILES_DIR` só para outro caminho). Sem o volume, os arquivos ficam dentro do contêiner e somem a cada deploy. Se o envio de anexo responder FA282, a API não conseguiu gravar na pasta: confira o caminho de montagem do volume. A rotina que gera as tarefas roda a cada 20 segundos, sem variável; `TASK_WORKER=off` desliga (só para testes).

Espaço: foto até 10 MB, áudio até 20 MB e vídeo até 100 MB, até 10 anexos por tarefa, sem prazo para apagar. Marque vídeo como obrigatório só onde faz falta e acompanhe o uso do disco da VPS.

## Atualizar para os avisos com o app fechado

O Suri Equipe avisa na barra do celular, mesmo fechado, quando chega mensagem do suporte, pedido de liberação do PDV ou tarefa nova do perfil da pessoa. O aviso leva só "Nova mensagem do suporte.", "Novo pedido de liberação aguardando a sua resposta." ou "Nova tarefa para você.": nunca o conteúdo. Quem entrega o aviso ao celular é o Firebase Cloud Messaging, do Google (gratuito). Sem a configuração abaixo, tudo o mais funciona igual, só sem os avisos.

São dois arquivos do Firebase, e **nenhum deles vai para o repositório**: um entra no GitHub (para gerar o app) e o outro no EasyPanel (para a API enviar).

**1. Criar o projeto (uma vez)**

1. Abra <https://console.firebase.google.com> com uma conta Google da empresa e clique em **Criar um projeto** (nome sugerido: `Suri`). O Google Analytics pode ficar desligado.
2. Na página do projeto, clique no ícone do **Android** para adicionar um app. Em **Nome do pacote Android** informe exatamente `br.com.farmaerp.staff_app` e clique em **Registrar app**.
3. Clique em **Fazer o download do google-services.json** e guarde o arquivo. Os passos seguintes da tela ("Adicionar o SDK") podem ser pulados: clique em **Próxima** até o fim.

**2. Segredo do GitHub (para o app)**

1. No repositório, abra **Settings → Secrets and variables → Actions → New repository secret**.
2. Nome: `STAFF_APP_GOOGLE_SERVICES`. Valor: o conteúdo inteiro do `google-services.json` (abra o arquivo no Bloco de Notas, selecione tudo e cole).
3. Gere o app de novo: **Actions → Suri Equipe → Run workflow** (ou espere a próxima alteração do app). Sem o segredo, o app é gerado sem os avisos e a execução mostra um alerta.

**3. Variável do EasyPanel (para a API)**

1. No console do Firebase, abra a engrenagem → **Configurações do projeto → Contas de serviço** e clique em **Gerar nova chave privada**. Baixa um arquivo `.json`: é uma chave secreta, guarde-a fora do repositório.
2. No PowerShell, na pasta onde o arquivo foi salvo, copie o conteúdo em uma linha só (troque o nome do arquivo):

   ```powershell
   [Convert]::ToBase64String([IO.File]::ReadAllBytes("suri-firebase-adminsdk.json")) | Set-Clipboard
   ```

3. No EasyPanel, serviço `api`, em **Environment**, crie `FCM_SERVICE_ACCOUNT` e cole o valor copiado. Implante a API.

**4. Liberar a versão do app**

Em **Plataforma → Versões**, libere a versão nova do Suri Equipe. Na primeira abertura depois de atualizar, o Android (13 ou mais novo) pergunta se o app pode enviar notificações: a pessoa precisa permitir.

**Como conferir**: com o app fechado num celular, responda uma conversa pela tela Suporte da Plataforma (ou peça uma liberação no PDV). O aviso deve chegar em alguns segundos; ao tocar, o app abre na conversa (ou nos pedidos).

Como funciona: o aparelho informa o endereço de aviso dele ao entrar e deixa de receber ao sair, quando a sessão vence ou quando o Google recusa o endereço. Os avisos entram numa fila no banco e a API os envia de 10 em 10 segundos; falhou, tenta de novo (até 5 vezes). Quem já leu a mensagem ou já teve o pedido respondido não é avisado. Com o app aberto, o aviso não aparece na barra: a tela se atualiza. `PUSH_WORKER=off` desliga a rotina (só para testes). Se a variável estiver preenchida com algo que não é a chave, o log da API mostra "avisos ao celular desligados".

O aviso usa o canal "Alertas do Suri" do Android, com som próprio e vibração longa (1 segundo, pausa, 1 segundo). O celular no silencioso não toca; no modo vibrar, só vibra. A pessoa pode mudar isso nas configurações do celular, e o app respeita. Com as notificações desligadas, o início do app mostra "Notificações desligadas neste celular" e o botão que abre as configurações.

Quando o aviso não sai, **Plataforma → Rotinas**, linha **Notificações do celular**, mostra o motivo: "Desligada: confira a chave do Firebase na API" (falta `FCM_SERVICE_ACCOUNT`, ou o valor não é a chave) ou "Última rodada falhou", com o detalhe na lista de execuções. Aparelho que não existe mais só conta como recusado.

Limites: alguns fabricantes (Xiaomi, Samsung, Motorola) atrasam ou seguram avisos de apps com a economia de bateria ligada; se acontecer, tire o Suri Equipe da economia de bateria nas configurações do celular.

## Atualizar para as chamadas do suporte

Na conversa do suporte, a pessoa (Suri Equipe) e o atendente (tela Suporte da Plataforma) podem ligar um para o outro, por áudio ou vídeo, enquanto a conversa está em atendimento. O som e a imagem vão direto de um aparelho para o outro e não são gravados; na conversa fica só a linha da chamada (atendida com a duração, não atendida ou recusada). A chamada toca por 45 segundos.

Não precisa de nada para funcionar entre aparelhos cujas redes permitem a ligação direta (o mesmo Wi-Fi, por exemplo). Em rede de loja e em 4G isso muitas vezes não acontece: aí a chamada precisa passar por um **servidor de apoio** (TURN). Sem ele, a chamada é atendida mas não conecta, e a tela mostra FA252.

**1. Gerar o segredo**

No PowerShell, gere um segredo e copie (ele vai em dois lugares):

```powershell
-join ((48..57) + (97..122) | Get-Random -Count 40 | ForEach-Object { [char]$_ }) | Set-Clipboard
```

**2. Criar o serviço `turn` no EasyPanel**

1. No projeto, **+ Serviço → App**, nome `turn`. Em **Source**, escolha **Docker Image** e informe `coturn/coturn:latest`.
2. Em **Advanced → Deploy → Command**, informe (uma linha só; troque `SEGREDO` pelo segredo gerado):

   ```
   turnserver -n --log-file=stdout --listening-port=3478 --fingerprint --use-auth-secret --static-auth-secret=SEGREDO --realm=suri --relay-ip=127.0.0.1 --allow-loopback-peers --allowed-peer-ip=127.0.0.1 --denied-peer-ip=0.0.0.0-255.255.255.255 --no-multicast-peers --no-tcp-relay
   ```

3. Em **Advanced → Ports**, publique só a porta `3478`, em TCP e em UDP (mesma porta dentro e fora).
4. No painel da Hostinger, se o **firewall** da VPS estiver ligado, libere a porta 3478, TCP e UDP.
5. Implante o serviço. Ele não precisa de domínio nem de volume.
6. Confira o **log** do serviço: ele deve terminar a partida com `Total relay threads` e ficar parado. Avisos sobre certificado (`cannot find certificate file`), arquivo de configuração e a linha `CONFIG: Unknown argument:` são esperados e não atrapalham.

**3. Variáveis da API**

No serviço `api`, em **Environment**:

```
TURN_URLS=turn:IP_DA_VPS:3478,turn:IP_DA_VPS:3478?transport=tcp
TURN_SECRET=SEGREDO
STUN_URLS=stun:IP_DA_VPS:3478
```

Implante a API. O segredo nunca sai da API: a cada chamada ela entrega aos dois aparelhos uma senha temporária derivada dele.

**4. Liberar a versão do app** em **Plataforma → Versões**. Na primeira chamada, o Android pede a permissão do microfone (e da câmera, na de vídeo), e o navegador do atendente também.

**Como conferir**: com o celular no 4G (Wi-Fi desligado) e o atendente no computador, abra uma conversa, clique em **Atender** e ligue de um lado para o outro. Deve conectar em poucos segundos. Se a chamada for atendida e ficar em "Conectando…" até mostrar FA252, o servidor de apoio não está alcançável: confira as portas, o IP e se o segredo é o mesmo nos dois lugares.

Como funciona: a API guarda só a situação da chamada e passa os recados de conexão de um lado para o outro (apagados quando a chamada termina; nunca vão para o log). Cada lado consulta a API de segundo em segundo durante a chamada; um lado que some por 30 segundos encerra a chamada. A chamada do suporte avisa o celular mesmo com o app fechado (pelo aviso da seção anterior): o aviso é uma notificação comum, e a pessoa toca nela para abrir o app e atender.

Consumo: chamada que passa pelo servidor de apoio usa a banda da VPS (vídeo: cerca de 1 a 2 Mbps em cada sentido).

Por que só uma porta: os dois aparelhos falam com o servidor de apoio pela 3478, e ele repassa a chamada de um para o outro dentro dele mesmo. Assim não é preciso publicar faixa de portas nem informar o IP da VPS ao serviço, e o servidor não repassa nada para outros endereços (nem da internet, nem da rede interna dos serviços).

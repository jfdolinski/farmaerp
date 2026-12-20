# Auditoria de segurança inicial — 19/12/2026

## Resumo

- **Escopo:** leitura de código e configuração (`db/`, `apps/api`, `apps/web`, `apps/pdv`, `.github/workflows`, Dockerfiles, `docker-compose*.yml`), `npm audit`, busca de segredos nos arquivos versionados e no histórico (últimos 600 commits, termos de chave privada).
- **Ambiente testado:** só o Postgres local do Docker Compose (`farmaerp-postgres-1`, 127.0.0.1:5432, banco de desenvolvimento), apenas consultas de leitura ao catálogo do banco e a tabelas, dentro de transação somente leitura/`ROLLBACK`. API e retaguarda locais **não** estavam rodando.
- **Não testado:** homologação e produção (nenhuma requisição, por instrução); nenhum teste ativo HTTP (login, PIN, IDOR, sincronização, upload); Flutter/Dart (`flutter pub outdated` não rodou); TLS e cabeçalhos reais; configuração do EasyPanel (porta do Postgres, backup, segredos do painel); segredos do GitHub Actions; histórico completo (1033 commits; só os 600 mais recentes pelo termo `PRIVATE KEY`, e os arquivos atuais por padrões de chaves conhecidas).
- **Nenhum dado ou código foi alterado.** Nenhum segredo real aparece neste relatório.

**Visão geral:** a base é sólida. Os achados são de defesa em profundidade, não de falha explorável encontrada. Nenhum achado crítico ou alto.

| Gravidade | Qtde |
|---|---|
| Crítica | 0 |
| Alta | 0 |
| Média | 3 |
| Baixa | 4 |
| Informativa | 3 |

---

## Achados

### M1 — Funções `SECURITY DEFINER` sem checagem de tenant, executáveis pelo papel da API (média) — *confirmado no catálogo; exploração é suspeita*

- **Onde:** `db/migrations/0067_nfce_cancel_void.sql:208` (`app.fiscal_document_context(uuid)`), e `app.fiscal_resend_result(uuid, jsonb)` (corpo visto via `pg_get_functiondef`; definida em migration posterior).
- **O que foi confirmado (banco local):**
  - `app.fiscal_document_context` é `SECURITY DEFINER`, dona `farmaerp_migrator`, **com `EXECUTE` para `PUBLIC`** (é a única das 459 funções definer nessa condição). Recebe só o UUID da nota e devolve XML, dados da filial e **`encrypted_pfx` + `encrypted_password`** (certificado A1 cifrado) sem verificar grupo/filial do chamador. Como as tabelas têm RLS ligado mas **não forçado** (`relforcerowsecurity = false`) e o dono é o `farmaerp_migrator`, a função ignora a RLS.
  - Nenhum código em `apps/api/src` chama `fiscal_document_context` (busca por texto): é função sem uso.
  - `app.fiscal_resend_result` altera status/protocolo/XML de qualquer nota por UUID, sem checar tenant; só a camada acima (`fiscal_resend_result_checked`, `fiscal_consult_result`) checa. O papel da API pode chamá-la direto.
- **Como reproduzir (local):** `SET ROLE farmaerp_app; SELECT * FROM app.fiscal_document_context('<uuid de nota de outro grupo>');` — retorna a linha. (No banco local não há notas fiscais, então o vazamento em si **não foi demonstrado**; só a falta de barreira.)
- **Impacto:** hoje só seria explorável com execução de SQL arbitrário no papel da API (as consultas da API são parametrizadas; não achei injeção). Se alguém conseguir isso, atravessa os grupos e lê o PFX cifrado (a chave `FISCAL_ENCRYPTION_KEY` está no processo da API). Também burla "regra de conformidade no banco".
- **Correção sugerida:** (1) remover `fiscal_document_context` (sem uso) ou `REVOKE EXECUTE ... FROM PUBLIC` e checar `app.current_*`/permissão dentro dela; (2) revogar `EXECUTE` de `fiscal_resend_result` para `farmaerp_app` (deixar só os `_checked`) ou mover para schema interno; (3) teste em `db/tests` que falha se houver função definer com `EXECUTE` para `PUBLIC`.

### M2 — Funções `SECURITY DEFINER` que recebem UUID e dependem de helper para checar tenant (média) — *suspeita pela leitura*

- **Onde:** catálogo do banco; 459 funções definer rodando como dono das tabelas (RLS não forçada). Heurística (texto da função sem `current_setting`/`require_`/`has_permission` etc.) listou 39 funções executáveis pela API; amostrei 7 — as de terminal (`approve_terminal`, `set_terminal_status`) checam via `app.lock_terminal(..., permissão)`, `cancel_stock_count` via `stock_count_for_change`, `dismiss_fiscal_alert` via `fiscal_action_context`: **corretas**. Não li as demais (ex.: `stock_count_set_item`, `set_cashback_policy`, `set_role_limits`, `update_role`, `delete_role`, `agreement_invoice_preview`, `list_agreement_invoices`, `set_agreement_closing_day`, `remove_barcode`, `update_barcode`, `set_primary_barcode`, `replace_product_rule`, `end_product_rule`, `set_purchase_item_batches`, `reactivate_product`, `set_product_status`, `set_terminal_profile`, `set_terminal_update_ring`, `release_version`).
- **Impacto:** se alguma não validar que o objeto pertence ao grupo/filial do chamador, é IDOR no banco (a API passa o UUID vindo do cliente).
- **Como reproduzir:** com duas filiais/grupos no seed, logar como usuário de um e chamar a rota que usa a função com o UUID do outro (teste ativo, ainda não feito).
- **Correção sugerida:** revisar cada uma da lista; criar teste de duas filiais por função de escrita. Considerar `FORCE ROW LEVEL SECURITY` nas tabelas **ou** funções definer com `security_invoker` quando possível, para a RLS valer mesmo dentro das funções.

### M3 — Dependências com vulnerabilidades conhecidas (média) — *confirmado por `npm audit`*

`npm audit`: 1 crítica, 12 moderadas, 0 altas.
- **crítica — `vite` 8.3.0–8.3.6** (RCE do servidor de desenvolvimento exposto na rede). É `devDependency` da API (`apps/api/package.json:66`, usada pelo vitest): não vai para a imagem de produção (`npm ci --omit=dev`); risco só em máquina de desenvolvimento/CI se o servidor Vite for aberto na rede.
- **moderada — `fast-xml-parser` 5.12.0 (direta, produção, `apps/api/package.json:35`)**: DoS por regex quadrática no validador. A importação de XML de NF-e (`imports/nfe-parse.ts`) usa só `XMLParser`; não achei `XMLValidator` no código, então o caminho vulnerável provavelmente não é usado — **suspeita**, confirmar.
- **moderada — `node-forge` 1.4.2 (direta, produção)**: verificação Ed25519 com chave de ordem pequena e queda de cliente TLS. A API usa forge para ler o certificado A1 (`fiscal/certificate.ts`), não para Ed25519/TLS: baixa chance de alcance.
- **moderada — `yauzl` 3.2.0 (direta, produção)**: erro de limite (off-by-one) no leitor de zip da importação (`imports/imports.service.ts:65`), upload feito por usuário autenticado.
- Demais (`glob`, `minimatch`, `@typescript-eslint/*`, `@nestjs/cli`): só ferramentas de desenvolvimento.
- **Correção:** `npm audit fix` / subir versões; rodar o CI com `npm audit --omit=dev --audit-level=high` para ficar de olho nas de produção. Confirmar limites de tamanho e de nº de entradas do zip (zip bomb) na importação.

### B1 — Sem cabeçalhos de segurança HTTP na API e na retaguarda (baixa) — *suspeita pela leitura*

- **Onde:** `apps/web/next.config.ts` (sem `headers()`), `apps/api/src/main.ts` (sem `helmet`). Só as rotas de anexo definem `nosniff` e CSP `sandbox` (`apps/web/src/app/despesas/anexo/[id]/route.ts:20`, `tarefas/arquivo`, `finance/expenses.controller.ts:150`) — bom.
- **Impacto:** sem CSP, HSTS, `X-Frame-Options`/`frame-ancestors`, `Referrer-Policy`: clickjacking e menor defesa em profundidade contra XSS. Não achei XSS (único `dangerouslySetInnerHTML` é script estático, `layout.tsx:28`).
- **Como reproduzir:** `curl -sI https://<homologação>/` e conferir os cabeçalhos (não feito: sem acesso à homologação nesta rodada). O EasyPanel/Traefik pode já adicionar HSTS.
- **Correção:** `headers()` no Next (CSP com nonce, `frame-ancestors 'none'`, `Referrer-Policy`, `Permissions-Policy`) e `helmet` na API.

### B2 — PIN simples de 1 a 6 dígitos (baixa) — *decisão de projeto; suspeita pela leitura*

- **Onde:** `apps/api/src/auth/pin.ts` (`isAcceptablePin`, nível `simple`: `^\d{1,6}$`). Bloqueio por tentativas existe no PDV (`apps/pdv/lib/pos/pos_auth.dart:123-138`), mas o hash PBKDF2 do PIN fica no SQLite local do caixa.
- **Impacto:** quem tiver acesso ao arquivo do banco local do PDV quebra um PIN de 1–4 dígitos offline em segundos/minutos (210 mil rodadas ajudam pouco com 10–10 mil combinações), saltando o bloqueio de tentativas. O PIN "só serve para vender" (decisão registrada), então o dano é limitado a vendas em nome de outra pessoa.
- **Correção:** manter como opção, mas avisar na tela de perfis; garantir que PIN simples nunca dê permissão sensível (desconto acima do limite, sangria, cancelamento) e que o banco do PDV tenha permissão de arquivo restrita ao usuário.

### B3 — Bloqueio de conta por tentativas permite travar usuários de propósito (baixa) — *suspeita pela leitura*

- **Onde:** `db/migrations/0008_authentication.sql:245-267` (5 falhas → 15 min) e `Throttle` de 10/min por IP em `auth.controller.ts:46`.
- **Impacto:** quem souber o e-mail de um funcionário pode mantê-lo bloqueado (DoS de conta). A resposta é idêntica para e-mail inexistente (boa: sem enumeração).
- **Correção:** bloqueio progressivo por (conta + IP) e aviso ao administrador; não é urgente.

### B4 — Ações do GitHub fixadas por tag, não por SHA; chave de assinatura única (baixa) — *suspeita pela leitura*

- **Onde:** `.github/workflows/*.yml` (`actions/checkout@v7.0.1`, `subosito/flutter-action@v2.23.0`, `actions/upload-artifact@v4` etc.).
- **Verificado e bom:** nenhum `pull_request_target`; `permissions: contents: read` por padrão (só `pdv-release`/`print-server-release` pedem `contents: write`); o CI roda em `push` (PR de fork não recebe segredos); entradas do evento (`head_commit.message`) passam por `env:`, não por interpolação no script; deploy só na `main`.
- **Impacto:** se uma ação de terceiros for comprometida, roda com acesso aos segredos de assinatura (`UPDATE_SIGNING_KEY`, `RELEASE_UPLOAD_TOKEN`) nos jobs de release. A mesma chave Ed25519 assina todos os apps: um vazamento compromete todas as atualizações.
- **Correção:** fixar ações por SHA (Dependabot atualiza), proteger a `main` (revisão obrigatória) e usar *environments* do GitHub com aprovação para os jobs que usam segredos de assinatura. Planejar rotação da chave (o PDV já aceita lista de chaves em `update_signature.dart`).

---

## Informativos

- **I1 — Campo `detail` na resposta de erro** (`all-exceptions.filter.ts`, final): `AppError` com `detail` devolve o texto ao cliente. Hoje as chamadas vistas não passam `detail`; garantir que nunca receba mensagem de banco/SQL ou dado pessoal. Suspeita, sem exemplo concreto.
- **I2 — Chave privada em `apps/pdv/test/fixtures/fiscal/test-key.pem`:** é fixture de teste (certificado "CERTIFICADO SO PARA TESTE", autoassinado, CNPJ fictício). Sem risco; só garantir que nunca seja usada fora de teste.
- **I3 — Valores de exemplo em `.env.example`** (`FISCAL_ENCRYPTION_KEY` de desenvolvimento, `TERMINAL_TOKEN_SECRET` de exemplo com ≥32 caracteres): a API aceita o segredo de exemplo em qualquer `APP_ENV`, pois `assertEnvironment` só confere o tamanho. Se alguém copiar o exemplo para a homologação/produção, os segredos públicos passam. **Sugestão:** recusar os valores de exemplo quando `APP_ENV` ≠ `development` (e exigir `FISCAL_ENCRYPTION_KEY` fora do desenvolvimento).

---

## Verificado e sem problema

**Confirmado por teste (banco local, somente leitura):**
- Todas as 126 tabelas de `public` têm RLS ligado e nenhuma está sem política; única política `true` é `limit_type` (tabela de referência).
- As 459 funções `SECURITY DEFINER` (`app`/`public`) têm `search_path` fixo — nenhuma sem.
- As 128 views usam `security_invoker=true`; sem views materiais com acesso do papel da API.
- `farmaerp_app`: não é superusuário, não ignora RLS (`rolbypassrls=f`), sem `CREATE` no schema/banco, **sem `DELETE` em nenhuma tabela** (exclusão física impossível pela API), `INSERT/UPDATE` só em 7 tabelas de cadastro estrutural; todas as tabelas têm `deleted_at`.
- Sem contexto de sessão, o papel da API enxerga **0 linhas** de `branch`, `product` e `user_account` (o banco tem 2, 9 e 3) — a RLS barra por padrão.
- `npm audit` e padrões de chaves conhecidas (AWS, GitHub, Slack, Google, Anthropic): sem ocorrências nos arquivos versionados; histórico recente só mostra o certificado/chave de teste e código de teste.

**Verificado pela leitura do código (sem teste ativo):**
- Todos os controllers usam `SessionGuard`, `TerminalGuard` ou autenticação própria; as rotas públicas são as esperadas (login, cadastro, imagem de login, pareamento/desafio do terminal, download dos apps, `staff-app/link/redeem`), com `@Throttle`. Envio de versões exige token ≥32 caracteres, comparação em tempo constante (`releases.controller.ts:72`) e assinatura Ed25519 antes de gravar.
- Sessão: token com hash no banco, validada no banco a cada requisição (revogação imediata); login com resposta e tempo iguais para e-mail inexistente/bloqueado/senha errada (Argon2id).
- Retaguarda: cookie `HttpOnly`, `SameSite=Lax`, `Secure` fora do desenvolvimento; `next` do login só aceita caminho interno (`safeNextPath`); proxy bloqueia sem cookie; token de acesso do PDV usa código de uso único.
- SSRF: servidores de e-mail da filial recusam nomes/IPs internos e travam o IP resolvido (`mail/mail-host.ts`).
- Aviso do Flow: HMAC com carimbo de tempo e `timingSafeEqual` (`flow-order.service.ts:236`). Erros: o filtro global devolve só código/mensagem do catálogo; detalhe técnico vai ao log.
- PDV: atualização confere SHA-256 **e** assinatura Ed25519 sobre app/plataforma/versão/hash/tamanho (`update_signature.dart`); chave do terminal no cofre do sistema, com arquivo `chmod 600` só no Linux sem chaveiro.
- Docker: API e retaguarda rodam como `node` (não root), imagens fixadas por versão, segredos de dono/admin removidos do ambiente antes de subir a API (`docker-entrypoint.sh`); Postgres no compose publica só em `127.0.0.1`. Seed com senha pública só roda em `development` (`db/scripts/lib.mjs:92`).

## Próximos passos recomendados

1. Corrigir M1 (migration revogando `PUBLIC` e removendo/protegendo as funções) e adicionar teste em `db/tests`.
2. Rodada ativa em **ambiente local** (subir API + Postgres com seed, duas filiais) para fechar M2: IDOR por função, sincronização com UUID de outra filial, replay da outbox, limites de login/PIN, upload de XML/zip.
3. Rodada na **homologação** (precisa de URL e conta de teste): cabeçalhos/TLS (B1), CORS, porta do Postgres e rate limit real atrás do proxy (`TRUST_PROXY`).
4. `npm audit fix`, `flutter pub outdated` e fixar ações por SHA (M3, B4).

---

## Correção do achado 1 (2026-12-19)

Ao corrigir, conferi o achado contra a `origin/main` (migration 0291). A auditoria rodou num checkout local na migration 0267 e num banco de desenvolvimento mais antigo, então duas coisas mudam:

- **`app.fiscal_resend_result` não existe mais.** A migration `0068` a apagou e a trocou por `fiscal_apply_result` e `fiscal_resend_result_checked`, que checam grupo e permissão. Essa metade do achado era falso positivo (o banco de desenvolvimento antigo ainda guardava a função).
- **`app.fiscal_document_context` continua existindo e sem uso**, mas num banco criado do zero pela `main` nem `PUBLIC` nem `farmaerp_app` têm `EXECUTE` nela. O `EXECUTE` aberto vem de bancos criados antes de os privilégios padrão serem fechados (caso do banco de desenvolvimento). Quais ambientes (homologação, produção) estão nesse caso não foi verificado.

**Correção:** migration `0296_drop_fiscal_document_context.sql` apaga a função (vale para qualquer banco, qualquer que seja o histórico) e o teste `db/tests/definer-public-execute.test.mjs` falha se (1) existir função `SECURITY DEFINER` do schema `app` com `EXECUTE` para `PUBLIC` ou (2) a função apagada voltar. Em banco novo o teste (1) já passava antes da correção; ele protege contra regressão futura, e o (2) é o que prova a remoção.

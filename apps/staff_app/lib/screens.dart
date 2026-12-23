import 'package:flutter/material.dart';

import 'app.dart';
import 'attendance.dart';
import 'counting.dart';
import 'schedule.dart';
import 'tasks.dart';
import 'errors.dart';
import 'format.dart';
import 'receiving.dart';
import 'releases.dart';
import 'sales_alerts.dart';
import 'support.dart';

/// Marca no alto das telas de entrada.
class Brand extends StatelessWidget {
  const Brand({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(color: suriOrange, borderRadius: BorderRadius.circular(16)),
          padding: const EdgeInsets.all(10),
          child: Image.asset('assets/suri_figure.png'),
        ),
        const SizedBox(height: 8),
        const Text('suri equipe', style: TextStyle(fontFamily: 'Outfit', fontWeight: FontWeight.w300, fontSize: 30, letterSpacing: 2)),
      ],
    );
  }
}

/// Erro na tela: o que houve, o que fazer e o código para o suporte.
class FailureBox extends StatelessWidget {
  const FailureBox({super.key, required this.failure, this.retry});

  final AppFailure failure;
  final VoidCallback? retry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: const Key('failure'),
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(failure.message, style: theme.textTheme.titleMedium),
            if (failure.action.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(failure.action)),
            Padding(padding: const EdgeInsets.only(top: 8), child: Text(failure.reference, style: theme.textTheme.bodySmall)),
            if (retry != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: FilledButton.tonal(key: const Key('retry'), onPressed: retry, child: const Text('Tentar de novo')),
              ),
          ],
        ),
      ),
    );
  }
}

class LoadingScreen extends StatelessWidget {
  const LoadingScreen({super.key});

  @override
  Widget build(BuildContext context) => const Scaffold(body: Center(child: CircularProgressIndicator()));
}

/// Tela de aviso da abertura: sem internet ou versão antiga.
class MessageScreen extends StatelessWidget {
  const MessageScreen({super.key, required this.failure, required this.retry});

  final AppFailure failure;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(children: [const Brand(), const SizedBox(height: 24), FailureBox(failure: failure, retry: retry)]),
          ),
        ),
      ),
    );
  }
}

/// Versão abaixo da mínima: o app não segue sem atualizar. O botão baixa e abre a instalação.
class UpdateScreen extends StatelessWidget {
  const UpdateScreen({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final failure = controller.updateFailure;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                const Brand(),
                const SizedBox(height: 24),
                FailureBox(failure: controller.failure ?? AppFailure.updateRequired),
                const SizedBox(height: 16),
                FilledButton.icon(
                  key: const Key('update-now'),
                  onPressed: controller.updating ? null : controller.installUpdate,
                  icon: const Icon(Icons.system_update),
                  label: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(controller.updating ? 'Baixando a atualização...' : 'Atualizar agora'),
                  ),
                ),
                const SizedBox(height: 8),
                const Text('O celular vai pedir a sua confirmação para instalar. Depois, abra o app de novo.', textAlign: TextAlign.center),
                if (failure != null) Padding(padding: const EdgeInsets.only(top: 16), child: FailureBox(failure: failure)),
                TextButton(key: const Key('update-retry'), onPressed: controller.start, child: const Text('Já atualizei: abrir de novo')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Aviso de versão nova já baixada, no início: a pessoa instala quando quiser.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final failure = controller.updateFailure;
    return Card(
      key: const Key('update-banner'),
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Versão ${controller.updateVersion} pronta para instalar', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            const Text('Já foi baixada. O celular pede a sua confirmação e o app reabre atualizado, sem perder o login.'),
            const SizedBox(height: 8),
            FilledButton(
              key: const Key('update-install'),
              onPressed: controller.updating ? null : controller.installUpdate,
              child: Text(controller.updating ? 'Abrindo a instalação...' : 'Instalar agora'),
            ),
            if (failure != null) Padding(padding: const EdgeInsets.only(top: 8), child: FailureBox(failure: failure)),
          ],
        ),
      ),
    );
  }
}

/// Notificações desligadas neste celular: sem elas, os pedidos só aparecem com o app aberto.
class PushBlockedBanner extends StatelessWidget {
  const PushBlockedBanner({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return Card(
      key: const Key('push-blocked'),
      color: Theme.of(context).colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Notificações desligadas neste celular', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            const Text('Você não é avisado de liberações, tarefas e mensagens com o app fechado. Ligue as notificações do Suri Equipe e o canal "Alertas do Suri".'),
            const SizedBox(height: 8),
            FilledButton(key: const Key('push-settings'), onPressed: controller.push.openSettings, child: const Text('Ligar notificações')),
          ],
        ),
      ),
    );
  }
}

/// O código de vínculo dentro do que a câmera leu: o endereço do QR Code de "Minha conta"
/// (.../vincular?codigo=XXXXXXXX) ou o próprio código. Nulo quando não é um vínculo.
String? linkCodeOf(String scanned) {
  final text = scanned.trim();
  final uri = Uri.tryParse(text);
  final fromLink = uri != null && uri.path.endsWith('/vincular') ? uri.queryParameters['codigo'] : null;
  final code = (fromLink ?? text).toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
  return RegExp(r'^[A-HJ-NP-Z2-9]{8}$').hasMatch(code) ? code : null;
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _passwordFocus = FocusNode();
  final _code = TextEditingController();
  bool _withCode = false;

  @override
  void dispose() {
    _code.dispose();
    _email.dispose();
    _password.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  void _submit() {
    if (_email.text.trim().isEmpty || _password.text.isEmpty) return;
    widget.controller.login(_email.text, _password.text);
  }

  void _submitCode() {
    if (_code.text.trim().isEmpty) return;
    widget.controller.loginWithCode(_code.text);
  }

  bool _camera = false;
  String? _qrNote;

  /// QR Code lido pela câmera do app: o de "Minha conta" traz o endereço de vínculo com o código.
  void _scanned(String value) {
    if (!_camera) return;
    final code = linkCodeOf(value);
    setState(() {
      _camera = false;
      _qrNote = code == null ? 'Este QR Code não é o de vínculo. Leia o que aparece em Minha conta, na retaguarda.' : null;
    });
    if (code != null) widget.controller.loginWithCode(code);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: AutofillGroup(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Brand(),
                    const SizedBox(height: 24),
                    const Text('Entre com o e-mail e a senha que você usa na retaguarda.', textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    TextField(
                      key: const Key('login-email'),
                      controller: _email,
                      keyboardType: TextInputType.emailAddress,
                      autofillHints: const [AutofillHints.username],
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                      onSubmitted: (_) => _passwordFocus.requestFocus(),
                      decoration: const InputDecoration(labelText: 'E-mail'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('login-password'),
                      controller: _password,
                      focusNode: _passwordFocus,
                      obscureText: true,
                      autofillHints: const [AutofillHints.password],
                      onSubmitted: (_) => _submit(),
                      decoration: const InputDecoration(labelText: 'Senha'),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      key: const Key('login-submit'),
                      onPressed: controller.busy ? null : _submit,
                      child: Text(controller.busy ? 'Entrando...' : 'Entrar'),
                    ),
                    if (controller.failure != null) Padding(padding: const EdgeInsets.only(top: 16), child: FailureBox(failure: controller.failure!)),
                    const SizedBox(height: 24),
                    if (!_withCode)
                      TextButton(
                        key: const Key('login-code-toggle'),
                        onPressed: () => setState(() => _withCode = true),
                        child: const Text('Entrar com o código da retaguarda'),
                      )
                    else ...[
                      const Text(
                        'Na retaguarda, abra Minha conta e toque em "Vincular o meu celular". Leia o QR Code que aparecer ou digite o código.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      if (_camera)
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: SizedBox(key: const Key('login-qr-camera'), height: 260, child: controller.qrScanner(context, _scanned)),
                        ),
                      if (_camera) const SizedBox(height: 8),
                      FilledButton.icon(
                        key: const Key('login-qr'),
                        onPressed: controller.busy ? null : () => setState(() {
                          _camera = !_camera;
                          _qrNote = null;
                        }),
                        icon: Icon(_camera ? Icons.videocam_off_outlined : Icons.qr_code_scanner),
                        label: Text(_camera ? 'Fechar a câmera' : 'Ler o QR Code'),
                      ),
                      if (_qrNote != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_qrNote!, key: const Key('login-qr-note'), textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                        ),
                      const SizedBox(height: 16),
                      TextField(
                        key: const Key('login-code'),
                        controller: _code,
                        autocorrect: false,
                        enableSuggestions: false,
                        textCapitalization: TextCapitalization.characters,
                        textAlign: TextAlign.center,
                        maxLength: 12,
                        onSubmitted: (_) => _submitCode(),
                        decoration: const InputDecoration(labelText: 'Código de vínculo', hintText: 'XXXX-XXXX', counterText: ''),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        key: const Key('login-code-submit'),
                        onPressed: controller.busy ? null : _submitCode,
                        child: Text(controller.busy ? 'Entrando...' : 'Entrar com o código'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class ChangePasswordScreen extends StatefulWidget {
  const ChangePasswordScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<ChangePasswordScreen> createState() => _ChangePasswordScreenState();
}

class _ChangePasswordScreenState extends State<ChangePasswordScreen> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  final _again = TextEditingController();
  String? _hint;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    _again.dispose();
    super.dispose();
  }

  void _submit() {
    if (_current.text.isEmpty || _next.text.isEmpty) return;
    if (_next.text != _again.text) {
      setState(() => _hint = 'A nova senha e a repetição estão diferentes.');
      return;
    }
    setState(() => _hint = null);
    widget.controller.changePassword(_current.text, _next.text);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    Widget field(String key, String label, TextEditingController text) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(key: Key(key), controller: text, obscureText: true, decoration: InputDecoration(labelText: label)),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Trocar a senha'),
        actions: [TextButton(key: const Key('logout'), onPressed: controller.logout, child: const Text('Sair'))],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Você precisa definir uma senha nova antes de continuar.'),
              const SizedBox(height: 16),
              field('password-current', 'Senha atual', _current),
              field('password-new', 'Nova senha', _next),
              field('password-again', 'Repita a nova senha', _again),
              if (_hint != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_hint!, key: const Key('password-hint'))),
              FilledButton(
                key: const Key('password-submit'),
                onPressed: controller.busy ? null : _submit,
                child: Text(controller.busy ? 'Salvando...' : 'Salvar a nova senha'),
              ),
              if (controller.failure != null) Padding(padding: const EdgeInsets.only(top: 16), child: FailureBox(failure: controller.failure!)),
            ],
          ),
        ),
      ),
    );
  }
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final user = controller.user!;
    final manager = user.can('sales.view') || user.can('goals.manage');
    final commissions = user.can('commissions.view');
    void open(Widget screen) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
    Widget shortcut(String key, IconData icon, String title, String subtitle, Widget screen) => Card(
      child: ListTile(
        key: Key(key),
        leading: Icon(icon, color: suriOrange),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => open(screen),
      ),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Suri Equipe'),
        actions: [TextButton(key: const Key('logout'), onPressed: controller.logout, child: const Text('Sair'))],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('Olá, ${user.name}', key: const Key('home-greeting'), style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 16),
            if (controller.updateVersion != null) ...[UpdateBanner(controller: controller), const SizedBox(height: 12)],
            if (controller.pushBlocked) ...[PushBlockedBanner(controller: controller), const SizedBox(height: 12)],
            shortcut(
              'home-targets',
              Icons.flag_outlined,
              manager ? 'Metas' : 'Minhas metas',
              manager ? 'As metas do mês das suas filiais e dos vendedores.' : 'Suas metas do mês e quanto falta.',
              TargetsScreen(controller: controller),
            ),
            const SizedBox(height: 12),
            shortcut(
              'home-commissions',
              Icons.payments_outlined,
              commissions ? 'Comissões' : 'Minhas comissões',
              commissions ? 'As comissões dos vendedores, venda a venda.' : 'Sua comissão do mês, venda a venda.',
              CommissionsScreen(controller: controller),
            ),
            const SizedBox(height: 12),
            shortcut(
              'home-attendance',
              Icons.place_outlined,
              'Comparecimento',
              'Registre a sua presença quando estiver na filial.',
              AttendanceScreen(controller: controller),
            ),
            const SizedBox(height: 12),
            shortcut(
              'home-tasks',
              Icons.checklist_outlined,
              'Tarefas',
              'As tarefas do seu perfil: inicie, preencha e finalize.',
              TasksScreen(controller: controller),
            ),
            const SizedBox(height: 12),
            shortcut(
              'home-schedule',
              Icons.calendar_month_outlined,
              'Minha escala',
              'Seus horários, folgas e o almoço de cada dia.',
              ScheduleScreen(controller: controller),
            ),
            if (user.can('sales.view')) ...[
              const SizedBox(height: 12),
              shortcut(
                'home-sales-alerts',
                Icons.trending_down,
                'Alertas de vendas',
                'Filiais vendendo abaixo do normal para o horário.',
                SalesAlertsScreen(controller: controller),
              ),
            ],
            if (user.can('purchases.receive')) ...[
              const SizedBox(height: 12),
              shortcut(
                'home-receiving',
                Icons.local_shipping_outlined,
                'Receber notas',
                'Leia o código de barras das notas que chegaram com o entregador.',
                ReceivingScreen(controller: controller),
              ),
            ],
            if (user.can('stock.sample_count')) ...[
              const SizedBox(height: 12),
              shortcut(
                'home-counting',
                Icons.inventory_2_outlined,
                'Contagem de estoque',
                'Conte os produtos da amostra que foi agendada para você.',
                CountingScreen(controller: controller),
              ),
            ],
            if (user.can('support.chat')) ...[
              const SizedBox(height: 12),
              ListenableBuilder(
                listenable: controller,
                builder: (context, _) {
                  final unread = controller.supportUnread;
                  return Card(
                    color: unread > 0 ? Theme.of(context).colorScheme.primaryContainer : null,
                    child: ListTile(
                      key: const Key('home-support'),
                      leading: Badge(isLabelVisible: unread > 0, label: Text('$unread'), child: const Icon(Icons.support_agent_outlined, color: suriOrange)),
                      title: const Text('Suporte'),
                      subtitle: Text(
                        unread == 0
                            ? 'Fale com o suporte por texto, foto, áudio ou vídeo.'
                            : unread == 1
                                ? '1 mensagem nova do suporte.'
                                : '$unread mensagens novas do suporte.',
                        key: const Key('home-support-count'),
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => open(SupportScreen(controller: controller)),
                    ),
                  );
                },
              ),
            ],
            const SizedBox(height: 12),
            ListenableBuilder(
              listenable: controller,
              builder: (context, _) {
                final waiting = controller.pendingReleases.length;
                return Card(
                  color: waiting > 0 ? Theme.of(context).colorScheme.primaryContainer : null,
                  child: ListTile(
                    key: const Key('home-releases'),
                    leading: Badge(isLabelVisible: waiting > 0, label: Text('$waiting'), child: const Icon(Icons.verified_user_outlined, color: suriOrange)),
                    title: const Text('Liberações'),
                    subtitle: Text(
                      waiting == 0
                          ? 'Nenhum pedido aguardando a sua resposta.'
                          : waiting == 1
                              ? '1 pedido aguardando a sua resposta.'
                              : '$waiting pedidos aguardando a sua resposta.',
                      key: const Key('home-releases-count'),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => open(ReleasesScreen(controller: controller)),
                  ),
                );
              },
            ),
            const SizedBox(height: 24),
            Text('Versão ${controller.version}', key: const Key('home-version'), style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

/// Barra com o mês da tela e as setas para mudar.
class MonthBar extends StatelessWidget {
  const MonthBar({super.key, required this.month, required this.onChanged});

  final Month month;
  final void Function(Month month) onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        IconButton(key: const Key('month-previous'), tooltip: 'Mês anterior', icon: const Icon(Icons.chevron_left), onPressed: () => onChanged(month.previous)),
        Expanded(child: Text(month.label, key: const Key('month-label'), textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium)),
        IconButton(key: const Key('month-next'), tooltip: 'Mês seguinte', icon: const Icon(Icons.chevron_right), onPressed: () => onChanged(month.next)),
      ],
    );
  }
}

/// Tela que busca um dado na central: carregando, erro com "tentar de novo" e puxar para atualizar.
class Loaded<T> extends StatefulWidget {
  const Loaded({super.key, required this.load, required this.builder, this.header});

  final Future<T> Function() load;
  final List<Widget> Function(BuildContext context, T data) builder;
  final Widget? header;

  @override
  State<Loaded<T>> createState() => _LoadedState<T>();
}

class _LoadedState<T> extends State<Loaded<T>> {
  T? _data;
  AppFailure? _failure;
  bool _loading = true;
  int _run = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final run = ++_run;
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final data = await widget.load();
      if (!mounted || run != _run) return;
      setState(() {
        _data = data;
        _loading = false;
      });
    } on AppFailure catch (error) {
      if (!mounted || run != _run) return;
      setState(() {
        _failure = error;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          ?widget.header,
          if (_loading) const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
          if (_failure != null) FailureBox(failure: _failure!, retry: _load),
          if (!_loading && _failure == null && data != null) ...widget.builder(context, data),
        ],
      ),
    );
  }
}

/// Uma meta com o atingido.
class GoalCard extends StatelessWidget {
  const GoalCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.goal,
    required this.achieved,
    required this.pct,
    required this.format,
    this.perDayLeft,
    this.projection,
  });

  final String title;
  final String subtitle;
  final num goal;
  final num achieved;
  final num? pct;
  final String Function(num value) format;
  final num? perDayLeft;
  final num? projection;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ratio = ((pct ?? 0) / 100).clamp(0, 1).toDouble();
    final done = (pct ?? 0) >= 100;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: theme.textTheme.titleMedium),
            if (subtitle.isNotEmpty) Text(subtitle, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            LinearProgressIndicator(value: ratio, minHeight: 8, borderRadius: BorderRadius.circular(4), color: done ? Colors.green.shade700 : suriOrange),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: Text('${format(achieved)} de ${format(goal)}')),
                Text(pct == null ? '' : percent(pct!), style: theme.textTheme.titleMedium),
              ],
            ),
            if (done)
              const Text('Meta batida.')
            else if (perDayLeft != null && perDayLeft! > 0)
              Text('Faltam ${format(perDayLeft!)} por dia até o fim do mês.'),
            if (projection != null && !done) Text('No ritmo atual, o mês fecha em ${format(projection!)}.', style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

String _unitsText(num value) => '${units(value)} un.';
String _couponsText(num value) => '${units(value)} cupons';

class TargetsScreen extends StatefulWidget {
  const TargetsScreen({super.key, required this.controller, this.initial});

  final AppController controller;
  final Month? initial;

  @override
  State<TargetsScreen> createState() => _TargetsScreenState();
}

class _TargetsScreenState extends State<TargetsScreen> {
  late Month _month = widget.initial ?? Month.current();

  /// As metas de faturamento vêm do painel; quem não vê o painel fica só com as outras.
  Future<({Map<String, dynamic>? revenue, Map<String, dynamic> targets})> _load() async {
    final controller = widget.controller;
    final targets = await controller.call((token) => controller.api.targets(token, _month.key));
    Map<String, dynamic>? revenue;
    try {
      revenue = await controller.call((token) => controller.api.revenueGoals(token, _month.key));
    } on AppFailure catch (error) {
      if (error.sessionExpired || error.mustChangePassword) rethrow;
    }
    return (revenue: revenue, targets: targets);
  }

  List<Widget> _cards(({Map<String, dynamic>? revenue, Map<String, dynamic> targets}) data) {
    final me = widget.controller.user?.id;
    final mine = <Widget>[];
    final others = <Widget>[];
    void add(bool own, Widget card) => (own ? mine : others).add(Padding(padding: const EdgeInsets.only(bottom: 12), child: card));

    final revenue = data.revenue;
    if (revenue != null) {
      for (final row in (revenue['sellers'] as List? ?? const []).cast<Map<String, dynamic>>()) {
        if (row['goal'] == null) continue;
        add(row['seller_id'] == me, GoalCard(
          title: 'Faturamento',
          subtitle: '${row['name'] ?? 'Vendedor'} · ${row['branch_name'] ?? ''}',
          goal: row['goal'] as num,
          achieved: row['achieved'] as num? ?? 0,
          pct: row['pct'] as num?,
          projection: row['projection'] as num?,
          format: money,
        ));
      }
      for (final row in (revenue['branches'] as List? ?? const []).cast<Map<String, dynamic>>()) {
        if (row['goal'] == null) continue;
        add(false, GoalCard(
          title: 'Faturamento da filial',
          subtitle: row['name'] as String? ?? '',
          goal: row['goal'] as num,
          achieved: row['achieved'] as num? ?? 0,
          pct: row['pct'] as num?,
          projection: row['projection'] as num?,
          format: money,
        ));
      }
    }
    for (final row in (data.targets['targets'] as List? ?? const []).cast<Map<String, dynamic>>()) {
      final revenueMeasure = row['measure'] == 'revenue';
      final title = switch (row['kind']) {
        'product' => 'Produto: ${row['product_name'] ?? ''}',
        'manufacturer' => 'Fabricante: ${row['manufacturer'] ?? ''}${revenueMeasure ? ' (faturamento)' : ' (unidades)'}',
        'coupons' => 'Cupons (vendas)',
        _ => 'Unidades vendidas',
      };
      add(row['seller_id'] != null && row['seller_id'] == me, GoalCard(
        title: title,
        subtitle: '${row['seller_name'] ?? 'Meta da filial'} · ${row['branch_name'] ?? ''}',
        goal: row['amount'] as num,
        achieved: row['achieved'] as num? ?? 0,
        pct: row['pct'] as num?,
        perDayLeft: row['per_day_left'] as num?,
        projection: row['projection'] as num?,
        format: revenueMeasure ? money : row['kind'] == 'coupons' ? _couponsText : _unitsText,
      ));
    }
    if (mine.isEmpty && others.isEmpty) {
      return [const Padding(padding: EdgeInsets.all(24), child: Text('Nenhuma meta lançada para este mês.', key: Key('targets-empty'), textAlign: TextAlign.center))];
    }
    final theme = Theme.of(context);
    return [
      if (mine.isNotEmpty) ...[
        Padding(padding: const EdgeInsets.only(bottom: 8), child: Text('Minhas metas', style: theme.textTheme.titleSmall)),
        ...mine,
      ],
      if (others.isNotEmpty) ...[
        Padding(padding: const EdgeInsets.only(bottom: 8, top: 4), child: Text(mine.isEmpty ? 'Metas' : 'Filial e equipe', style: theme.textTheme.titleSmall)),
        ...others,
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Metas')),
      body: SafeArea(
        child: Loaded(
          key: ValueKey(_month.key),
          load: _load,
          header: MonthBar(month: _month, onChanged: (month) => setState(() => _month = month)),
          builder: (context, data) => _cards(data),
        ),
      ),
    );
  }
}

/// Totais de comissão: vendido, devolvido e a comissão.
class _CommissionTotals extends StatelessWidget {
  const _CommissionTotals({required this.total});

  final Map<String, dynamic> total;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Comissão do mês', style: theme.textTheme.bodySmall),
            Text(money(total['commission'] as num? ?? 0), key: const Key('commission-total'), style: theme.textTheme.headlineMedium),
            const SizedBox(height: 4),
            Text('Vendido: ${money(total['sold'] as num? ?? 0)} · Devolvido: ${money(total['returned'] as num? ?? 0)}'),
          ],
        ),
      ),
    );
  }
}

class CommissionsScreen extends StatefulWidget {
  const CommissionsScreen({super.key, required this.controller, this.initial});

  final AppController controller;
  final Month? initial;

  @override
  State<CommissionsScreen> createState() => _CommissionsScreenState();
}

class _CommissionsScreenState extends State<CommissionsScreen> {
  late Month _month = widget.initial ?? Month.current();

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      appBar: AppBar(title: const Text('Comissões')),
      body: SafeArea(
        child: Loaded<Map<String, dynamic>>(
          key: ValueKey(_month.key),
          load: () => controller.call((token) => controller.api.commissions(token, _month.firstDay, _month.lastDay)),
          header: MonthBar(month: _month, onChanged: (month) => setState(() => _month = month)),
          builder: (context, data) {
            final sellers = (data['sellers'] as List? ?? const []).cast<Map<String, dynamic>>();
            return [
              _CommissionTotals(total: (data['total'] as Map<String, dynamic>?) ?? const {}),
              const SizedBox(height: 12),
              if (sellers.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Text('Nenhuma comissão neste mês.', key: Key('commissions-empty'), textAlign: TextAlign.center)),
              for (final seller in sellers)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    child: ListTile(
                      key: Key('commission-seller-${seller['seller_id']}'),
                      title: Text(seller['name'] as String? ?? 'Vendedor'),
                      subtitle: Text('Vendido: ${money(seller['sold'] as num? ?? 0)} · Devolvido: ${money(seller['returned'] as num? ?? 0)}'),
                      trailing: Text(money(seller['commission'] as num? ?? 0), style: Theme.of(context).textTheme.titleMedium),
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => StatementScreen(controller: controller, sellerId: seller['seller_id'] as String, month: _month),
                      )),
                    ),
                  ),
                ),
            ];
          },
        ),
      ),
    );
  }
}

/// Extrato de um vendedor: cada venda, devolução ou cancelamento que mexeu na comissão.
class StatementScreen extends StatelessWidget {
  const StatementScreen({super.key, required this.controller, required this.sellerId, required this.month});

  final AppController controller;
  final String sellerId;
  final Month month;

  static const _kinds = {'sale': 'Venda', 'return': 'Devolução', 'cancel': 'Cancelamento'};

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Extrato da comissão')),
      body: SafeArea(
        child: Loaded<Map<String, dynamic>>(
          load: () => controller.call((token) => controller.api.commissionStatement(token, sellerId, month.firstDay, month.lastDay)),
          builder: (context, data) {
            final theme = Theme.of(context);
            final seller = (data['seller'] as Map<String, dynamic>?) ?? const {};
            final entries = (data['entries'] as List? ?? const []).cast<Map<String, dynamic>>();
            return [
              Text('${seller['name'] ?? ''} · ${month.label}', key: const Key('statement-title'), style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              _CommissionTotals(total: (data['total'] as Map<String, dynamic>?) ?? const {}),
              const SizedBox(height: 12),
              if (entries.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('Nenhum lançamento neste mês.', textAlign: TextAlign.center)),
              for (final entry in entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    child: ListTile(
                      title: Text('${_kinds[entry['kind']] ?? ''} ${entry['sale_code'] ?? ''} · ${entry['product_name'] ?? ''}'),
                      subtitle: Text(
                        '${dayTime(entry['occurred_at'] as String? ?? '')} · ${money(entry['base_amount'] as num? ?? 0)} a ${percent(entry['rate'] as num? ?? 0)}',
                      ),
                      trailing: Text(money(entry['amount'] as num? ?? 0), style: theme.textTheme.titleSmall),
                    ),
                  ),
                ),
              if (data['truncated'] == true)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: Text('O extrato é longo: aqui aparecem só os primeiros lançamentos. O completo está na retaguarda.'),
                ),
            ];
          },
        ),
      ),
    );
  }
}

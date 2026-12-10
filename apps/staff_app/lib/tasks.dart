import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';
import 'media.dart';
import 'screens.dart';

/// "4,5" ou "4.5" → 4.5; vazio → nulo (sem resposta). Outra coisa não é número: devolve [double.nan].
num? parseTaskNumber(String text) {
  final clean = text.trim().replaceAll(',', '.');
  if (clean.isEmpty) return null;
  if (!RegExp(r'^-?\d{1,12}(\.\d{1,6})?$').hasMatch(clean)) return double.nan;
  final value = num.parse(clean);
  return value == value.roundToDouble() ? value.toInt() : value;
}

/// Pontos do jeito que se lê aqui: 12.5 → "12,5"; 8.0 → "8".
String taskPoints(Object? value) => units(value is num ? value : num.tryParse('$value') ?? 0);

/// Prazo em minutos do jeito que se fala: 90 → "1 h 30 min".
String taskMinutes(int minutes) {
  if (minutes < 60) return '$minutes min';
  if (minutes < 1440) return minutes % 60 == 0 ? '${minutes ~/ 60} h' : '${minutes ~/ 60} h ${minutes % 60} min';
  final days = minutes ~/ 1440;
  final rest = minutes % 1440;
  return '$days ${days == 1 ? 'dia' : 'dias'}${rest > 0 ? ' e ${taskMinutes(rest)}' : ''}';
}

const _fileLabels = {'photo': 'Foto', 'video': 'Vídeo', 'audio': 'Áudio'};
const _maxFiles = 10;

List<Map<String, dynamic>> _maps(Object? list) => [for (final item in list as List? ?? const []) item as Map<String, dynamic>];

/// O que falta para poder finalizar (só para avisar: quem barra é a central).
List<String> missingTaskFields(Map<String, dynamic> task, Map<String, Object?> answers, String note) {
  final missing = <String>[];
  for (final item in _maps(task['items'])) {
    if (item['required'] != true) continue;
    final value = answers[item['id']];
    final filled = item['kind'] == 'check' ? value == true : value != null && '$value'.trim().isNotEmpty;
    if (!filled) missing.add(item['label'] as String);
  }
  if (task['note_required'] == true && note.trim().isEmpty) missing.add('Observação');
  final files = _maps(task['files']);
  for (final kind in const ['photo', 'video', 'audio']) {
    if (task['${kind}_required'] == true && !files.any((file) => file['kind'] == kind)) missing.add(_fileLabels[kind]!);
  }
  return missing;
}

/// Tarefas da pessoa: as dos perfis dela nas filiais dela. Quem toca em Iniciar fica responsável.
class TasksScreen extends StatefulWidget {
  const TasksScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<TasksScreen> createState() => _TasksScreenState();
}

class _TasksScreenState extends State<TasksScreen> {
  bool _loading = true;
  AppFailure? _failure;
  AppFailure? _startFailure;
  String? _starting;
  List<Map<String, dynamic>> _open = const [];
  List<Map<String, dynamic>> _done = const [];
  Map<String, dynamic> _month = const {};
  Timer? _timer;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _load();
    // As tarefas novas aparecem sozinhas enquanto a tela está aberta.
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => _load(quiet: true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool quiet = false}) async {
    if (!quiet) {
      setState(() {
        _loading = true;
        _failure = null;
      });
    }
    try {
      final data = await controller.call(controller.api.myTasks);
      if (!mounted) return;
      setState(() {
        _open = _maps(data['open']);
        _done = _maps(data['done']);
        _month = data['month'] as Map<String, dynamic>? ?? const {};
        _loading = false;
        _failure = null;
      });
    } on AppFailure catch (failure) {
      if (!mounted || quiet) return;
      setState(() {
        _failure = failure;
        _loading = false;
      });
    }
  }

  Future<void> _execute(Map<String, dynamic> task) async {
    final finished = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => TaskScreen(controller: controller, task: task)));
    if (!mounted) return;
    if (finished == true) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Tarefa finalizada.')));
    await _load(quiet: true);
  }

  Future<void> _start(Map<String, dynamic> task) async {
    if (_starting != null) return;
    setState(() {
      _starting = task['id'] as String;
      _startFailure = null;
    });
    try {
      final started = await controller.call((token) => controller.api.startTask(token, task['id'] as String));
      if (!mounted) return;
      setState(() => _starting = null);
      await _execute(started);
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _starting = null;
        _startFailure = failure;
      });
      // Outra pessoa pegou antes: a lista se atualiza.
      await _load(quiet: true);
    }
  }

  Widget _header(Map<String, dynamic> task) {
    final points = task['points'] as num? ?? 0;
    return Text('${task['branch_name']} · marcada para ${dayTime(task['scheduled_at'] as String)} · vale ${taskPoints(points)} ${points == 1 ? 'ponto' : 'pontos'}');
  }

  Widget _running(Map<String, dynamic> task) {
    final late = task['situation'] == 'late';
    return Card(
      child: ListTile(
        key: Key('task-open-${task['id']}'),
        leading: const Icon(Icons.play_circle_outline, color: suriOrange),
        title: Text(task['title'] as String),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(task),
            Text(
              '${late ? 'Atrasada: o prazo era' : 'Finalize até'} ${dayTime(task['due_at'] as String? ?? '')} · ${task['percent']}% preenchido',
              style: late ? TextStyle(color: Theme.of(context).colorScheme.error) : null,
            ),
          ],
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _execute(task),
      ),
    );
  }

  Widget _pending(Map<String, dynamic> task) {
    final late = task['situation'] == 'late';
    final id = task['id'] as String;
    final description = task['description'] as String?;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(task['title'] as String, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            _header(task),
            if (description != null && description.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(description)),
            const SizedBox(height: 4),
            Text(
              '${late ? 'Atrasada: era para começar até' : 'Comece até'} ${dayTime(task['start_limit_at'] as String)}. '
              'Depois de iniciar, você tem ${taskMinutes((task['duration_minutes'] as num).toInt())} para finalizar.',
              style: late ? TextStyle(color: Theme.of(context).colorScheme.error) : null,
            ),
            const SizedBox(height: 8),
            FilledButton(
              key: Key('task-start-$id'),
              onPressed: _starting == null ? () => _start(task) : null,
              child: Text(_starting == id ? 'Iniciando...' : 'Iniciar'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _finished(Map<String, dynamic> task) {
    final rating = (task['rating'] as num?)?.toInt();
    final comment = task['rating_comment'] as String?;
    final points = task['points'] as num? ?? 0;
    return Card(
      child: ListTile(
        key: Key('task-done-${task['id']}'),
        leading: const Icon(Icons.check_circle_outline),
        title: Text(task['title'] as String),
        subtitle: Text(
          '${dayTime(task['finished_at'] as String? ?? '')}${task['finished_late'] == true ? ' (com atraso)' : ''} · '
          '${taskPoints(task['score'])} de ${taskPoints(points)} ${points == 1 ? 'ponto' : 'pontos'}\n'
          '${rating == null ? 'Sem avaliação ainda' : '${'★' * rating}${'☆' * (5 - rating)}${comment == null ? '' : ' $comment'}'}',
        ),
        isThreeLine: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final failure = _failure;
    final startFailure = _startFailure;
    final running = _open.where((task) => task['status'] == 'in_progress' && task['mine'] == true).toList();
    final pending = _open.where((task) => task['status'] == 'pending').toList();
    Widget body;
    if (_loading && _open.isEmpty && _done.isEmpty) {
      body = const Center(child: CircularProgressIndicator());
    } else if (failure != null) {
      body = ListView(padding: const EdgeInsets.all(16), children: [FailureBox(failure: failure, retry: _load)]);
    } else {
      final done = (_month['done'] as num?)?.toInt() ?? 0;
      body = RefreshIndicator(
        onRefresh: () => _load(quiet: true),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Neste mês: ${taskPoints(_month['points'])} pontos em $done ${done == 1 ? 'tarefa finalizada' : 'tarefas finalizadas'}.',
              key: const Key('tasks-month'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('tasks-ranking'),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TaskRankingScreen(controller: controller))),
                icon: const Icon(Icons.emoji_events_outlined),
                label: const Text('Ver o ranking da equipe'),
              ),
            ),
            const SizedBox(height: 4),
            if (startFailure != null) ...[FailureBox(failure: startFailure), const SizedBox(height: 12)],
            if (running.isEmpty && pending.isEmpty)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text('Nenhuma tarefa para fazer agora. As novas aparecem aqui no horário marcado.', key: Key('tasks-empty')),
              ),
            for (final task in running) _running(task),
            for (final task in pending) _pending(task),
            if (_done.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text('Finalizadas nos últimos 7 dias', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 4),
              for (final task in _done) _finished(task),
            ],
          ],
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Tarefas')),
      body: SafeArea(child: body),
    );
  }
}

/// "2026-12" → "2026-11" com [step] -1.
String shiftTaskMonth(String month, int step) {
  final date = DateTime(int.parse(month.substring(0, 4)), int.parse(month.substring(5, 7)) + step);
  return '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}';
}

const _monthNames = ['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto', 'setembro', 'outubro', 'novembro', 'dezembro'];

/// "2026-12" → "dezembro de 2026".
String taskMonthName(String month) => '${_monthNames[int.parse(month.substring(5, 7)) - 1]} de ${month.substring(0, 4)}';

/// Ranking da equipe: posição, nome, tarefas finalizadas e pontos do mês nas filiais da pessoa.
class TaskRankingScreen extends StatefulWidget {
  const TaskRankingScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<TaskRankingScreen> createState() => _TaskRankingScreenState();
}

class _TaskRankingScreenState extends State<TaskRankingScreen> {
  bool _loading = true;
  AppFailure? _failure;
  String? _month;
  String? _current;
  String? _me;
  List<Map<String, dynamic>> _rows = const [];

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _load(null);
  }

  Future<void> _load(String? month) async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final data = await controller.call((token) => controller.api.taskRanking(token, month));
      if (!mounted) return;
      setState(() {
        _month = data['month'] as String?;
        // A primeira resposta é a do mês atual: não há ranking do futuro.
        _current ??= _month;
        _me = data['me'] as String?;
        _rows = _maps(data['rows']);
        _loading = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final failure = _failure;
    final month = _month;
    Widget body;
    if (failure != null) {
      body = ListView(padding: const EdgeInsets.all(16), children: [FailureBox(failure: failure, retry: () => _load(month))]);
    } else if (month == null) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              IconButton(
                key: const Key('ranking-previous'),
                tooltip: 'Mês anterior',
                onPressed: _loading ? null : () => _load(shiftTaskMonth(month, -1)),
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                child: Text(taskMonthName(month), key: const Key('ranking-month'), textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
              ),
              IconButton(
                key: const Key('ranking-next'),
                tooltip: 'Mês seguinte',
                onPressed: _loading || month == _current ? null : () => _load(shiftTaskMonth(month, 1)),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text('Pontos das tarefas finalizadas no mês. Feita no prazo vale tudo; com atraso, a metade; a nota do gerente ajusta o total.'),
          const SizedBox(height: 12),
          if (_loading) const LinearProgressIndicator(),
          if (!_loading && _rows.isEmpty) const Text('Nenhuma tarefa finalizada neste mês.', key: Key('ranking-empty')),
          for (final (index, row) in _rows.indexed)
            Card(
              key: Key('ranking-row-${index + 1}'),
              color: row['user_id'] == _me ? Theme.of(context).colorScheme.primaryContainer : null,
              child: ListTile(
                leading: CircleAvatar(child: Text('${index + 1}º')),
                title: Text('${row['name']}${row['user_id'] == _me ? ' (você)' : ''}'),
                subtitle: Text(() {
                  final done = (row['done'] as num?)?.toInt() ?? 0;
                  return '$done ${done == 1 ? 'tarefa finalizada' : 'tarefas finalizadas'}';
                }()),
                trailing: Text('${taskPoints(row['points'])} pts', style: Theme.of(context).textTheme.titleMedium),
              ),
            ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Ranking das tarefas')),
      body: SafeArea(child: body),
    );
  }
}

/// A tarefa em andamento: checklist, observação, anexos (câmera, galeria e microfone), guardar e finalizar.
class TaskScreen extends StatefulWidget {
  const TaskScreen({super.key, required this.controller, required this.task});

  final AppController controller;
  final Map<String, dynamic> task;

  @override
  State<TaskScreen> createState() => _TaskScreenState();
}

class _TaskScreenState extends State<TaskScreen> {
  late Map<String, dynamic> _task = widget.task;
  late final Map<String, bool> _checks;
  late final Map<String, TextEditingController> _texts;
  late final TextEditingController _note;
  bool _dirty = false;
  bool _closed = false;
  bool _saving = false;
  String? _sending;
  AppFailure? _failure;
  int? _recording;
  bool _stopping = false;
  Timer? _recordTimer;

  AppController get controller => widget.controller;
  String get _id => _task['id'] as String;
  List<Map<String, dynamic>> get _items => _maps(_task['items']);
  List<Map<String, dynamic>> get _files => _maps(_task['files']);

  @override
  void initState() {
    super.initState();
    final answers = _task['answers'] as Map<String, dynamic>? ?? const {};
    _checks = {for (final item in _items) if (item['kind'] == 'check') item['id'] as String: answers[item['id']] == true};
    _texts = {
      for (final item in _items)
        if (item['kind'] != 'check')
          item['id'] as String: TextEditingController(
            text: answers[item['id']] == null ? '' : (item['kind'] == 'number' ? '${answers[item['id']]}'.replaceAll('.', ',') : '${answers[item['id']]}'),
          ),
    };
    _note = TextEditingController(text: _task['note'] as String? ?? '');
  }

  @override
  void dispose() {
    _recordTimer?.cancel();
    if (_recording != null) unawaited(controller.media.cancelRecording());
    // Saiu sem guardar: o que dá para guardar é guardado (sem travar a saída).
    final answers = _answers();
    if (_dirty && !_closed && answers != null) {
      final note = _note.text.trim();
      unawaited(controller.call((token) => controller.api.saveTask(token, _id, answers: answers, note: note.isEmpty ? null : note, finish: false)).then((_) {}, onError: (Object _) {}));
    }
    for (final text in _texts.values) {
      text.dispose();
    }
    _note.dispose();
    super.dispose();
  }

  /// As respostas como a central espera; nulo quando algum número está mal digitado.
  Map<String, Object?>? _answers() {
    final answers = <String, Object?>{};
    for (final item in _items) {
      final id = item['id'] as String;
      if (item['kind'] == 'check') {
        answers[id] = _checks[id] ?? false;
      } else if (item['kind'] == 'text') {
        final text = _texts[id]!.text.trim();
        answers[id] = text.isEmpty ? null : text;
      } else {
        final value = parseTaskNumber(_texts[id]!.text);
        if (value != null && value.isNaN) return null;
        answers[id] = value;
      }
    }
    return answers;
  }

  List<String> _invalidNumbers() => [
    for (final item in _items)
      if (item['kind'] == 'number' && (parseTaskNumber(_texts[item['id']]!.text)?.isNaN ?? false)) item['label'] as String,
  ];

  void _changed() => setState(() => _dirty = true);

  Future<void> _save({required bool finish}) async {
    final answers = _answers();
    if (answers == null || _saving) return;
    final note = _note.text.trim();
    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      await controller.call((token) => controller.api.saveTask(token, _id, answers: answers, note: note.isEmpty ? null : note, finish: finish));
      _closed = true;
      if (mounted) Navigator.of(context).pop(finish);
    } on AppFailure catch (failure) {
      if (mounted) {
        setState(() {
          _saving = false;
          _failure = failure;
        });
      }
    }
  }

  /// Busca a tarefa de novo (anexos e percentual), sem mexer no que está digitado.
  Future<void> _reload() async {
    try {
      final data = await controller.call(controller.api.myTasks);
      final fresh = _maps(data['open']).where((task) => task['id'] == _id).firstOrNull;
      if (fresh != null && mounted) setState(() => _task = fresh);
    } on AppFailure {
      // A lista se atualiza na volta.
    }
  }

  Future<void> _send(MediaFile file) async {
    final kind = taskFileKind(file);
    setState(() {
      _sending = kind;
      _failure = null;
    });
    try {
      await controller.call((token) => controller.api.sendTaskFile(token, _id, file));
      await _reload();
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } finally {
      if (mounted) setState(() => _sending = null);
    }
  }

  Future<void> _pick(String kind) async {
    final media = controller.media;
    final photo = kind == 'photo';
    final camera = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: Key('task-$kind-camera'),
              leading: Icon(photo ? Icons.photo_camera_outlined : Icons.videocam_outlined),
              title: Text(photo ? 'Tirar foto' : 'Gravar vídeo (até 2 minutos)'),
              onTap: () => Navigator.of(context).pop(true),
            ),
            ListTile(
              key: Key('task-$kind-gallery'),
              leading: Icon(photo ? Icons.photo_outlined : Icons.video_library_outlined),
              title: Text(photo ? 'Foto da galeria' : 'Vídeo da galeria'),
              onTap: () => Navigator.of(context).pop(false),
            ),
          ],
        ),
      ),
    );
    if (camera == null || !mounted) return;
    setState(() => _failure = null);
    try {
      final file = await (photo ? media.pickImage(camera: camera) : media.pickVideo(camera: camera));
      if (file != null && mounted) await _send(file);
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    }
  }

  Future<void> _startRecording() async {
    if (_recording != null) return;
    setState(() => _failure = null);
    try {
      await controller.media.startRecording();
      if (!mounted) {
        unawaited(controller.media.cancelRecording());
        return;
      }
      setState(() => _recording = 0);
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final seconds = (_recording ?? 0) + 1;
        setState(() => _recording = seconds);
        // No limite, o áudio vai sozinho.
        if (seconds >= taskAudioLimitSeconds) unawaited(_finishRecording(send: true));
      });
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    }
  }

  Future<void> _finishRecording({required bool send}) async {
    final seconds = _recording;
    if (seconds == null || _stopping) return;
    _stopping = true;
    _recordTimer?.cancel();
    MediaFile? file;
    try {
      if (send) {
        file = await controller.media.stopRecording(seconds < 1 ? 1 : seconds);
      } else {
        await controller.media.cancelRecording();
      }
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } finally {
      _stopping = false;
      if (mounted) setState(() => _recording = null);
    }
    if (file != null && mounted) await _send(file);
  }

  Future<void> _remove(Map<String, dynamic> file) async {
    setState(() => _failure = null);
    try {
      await controller.call((token) => controller.api.removeTaskFile(token, file['id'] as String));
      await _reload();
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    }
  }

  void _view(Map<String, dynamic> file, String label) {
    final attachment = controller.taskAttachment(fileId: file['id'] as String, kind: file['kind'] as String);
    if (attachment == null) return;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(label),
        content: SingleChildScrollView(child: controller.attachmentBuilder(context, attachment)),
        actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar'))],
      ),
    );
  }

  Widget _attachments() {
    final files = _files;
    final count = <String, int>{};
    final recording = _recording;
    final busy = _sending != null || recording != null;
    String star(String kind) => _task['${kind}_required'] == true ? ' *' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Anexos', style: Theme.of(context).textTheme.titleSmall),
        if (files.isEmpty) const Padding(padding: EdgeInsets.only(top: 4), child: Text('Nenhum anexo ainda.')),
        for (final file in files)
          () {
            final kind = file['kind'] as String;
            count[kind] = (count[kind] ?? 0) + 1;
            final label = '${_fileLabels[kind]} ${count[kind]}';
            return ListTile(
              key: Key('task-file-${file['id']}'),
              contentPadding: EdgeInsets.zero,
              leading: Icon(switch (kind) { 'photo' => Icons.photo_outlined, 'video' => Icons.videocam_outlined, _ => Icons.mic_none }),
              title: Text(label),
              subtitle: const Text('Toque para abrir'),
              onTap: () => _view(file, label),
              trailing: IconButton(key: Key('task-file-remove-${file['id']}'), tooltip: 'Tirar $label', onPressed: busy ? null : () => _remove(file), icon: const Icon(Icons.delete_outline)),
            );
          }(),
        const SizedBox(height: 8),
        if (recording != null)
          Row(
            children: [
              IconButton(key: const Key('task-record-cancel'), tooltip: 'Descartar o áudio', onPressed: () => _finishRecording(send: false), icon: const Icon(Icons.delete_outline)),
              Expanded(child: Text('Gravando ${minutesSeconds(recording)} (até ${minutesSeconds(taskAudioLimitSeconds)})', key: const Key('task-recording'))),
              FilledButton.icon(key: const Key('task-record-send'), onPressed: () => _finishRecording(send: true), icon: const Icon(Icons.stop), label: const Text('Parar e anexar')),
            ],
          )
        else if (_sending != null)
          Row(
            children: [
              const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 3)),
              const SizedBox(width: 12),
              Expanded(child: Text('Enviando ${_fileLabels[_sending]!.toLowerCase()}... não feche esta tela.', key: const Key('task-sending'))),
            ],
          )
        else if (files.length >= _maxFiles)
          const Text('A tarefa já tem 10 anexos, que é o limite. Tire um para enviar outro.')
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(key: const Key('task-photo'), onPressed: () => _pick('photo'), icon: const Icon(Icons.photo_camera_outlined), label: Text('Foto${star('photo')}')),
              OutlinedButton.icon(key: const Key('task-video'), onPressed: () => _pick('video'), icon: const Icon(Icons.videocam_outlined), label: Text('Vídeo${star('video')}')),
              OutlinedButton.icon(key: const Key('task-audio'), onPressed: _startRecording, icon: const Icon(Icons.mic_none), label: Text('Gravar áudio${star('audio')}')),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failure = _failure;
    final description = _task['description'] as String?;
    final late = _task['situation'] == 'late';
    final invalid = _invalidNumbers();
    final missing = missingTaskFields(_task, _answers() ?? const {}, _note.text);
    final busy = _saving || _sending != null || _recording != null;
    return Scaffold(
      appBar: AppBar(title: Text(_task['title'] as String)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (description != null && description.isNotEmpty) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(description)),
            Text(
              '${_task['branch_name']} · ${late ? 'atrasada: o prazo era' : 'finalize até'} ${dayTime(_task['due_at'] as String? ?? '')}',
              key: const Key('task-deadline'),
              style: late ? TextStyle(color: theme.colorScheme.error) : null,
            ),
            const SizedBox(height: 12),
            for (final item in _items)
              if (item['kind'] == 'check')
                CheckboxListTile(
                  key: Key('task-item-${item['id']}'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('${item['label']}${item['required'] == true ? ' *' : ''}'),
                  value: _checks[item['id']] ?? false,
                  onChanged: (value) {
                    _checks[item['id'] as String] = value ?? false;
                    _changed();
                  },
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: TextField(
                    key: Key('task-item-${item['id']}'),
                    controller: _texts[item['id']],
                    keyboardType: item['kind'] == 'number' ? const TextInputType.numberWithOptions(decimal: true, signed: true) : TextInputType.text,
                    maxLength: item['kind'] == 'number' ? 20 : 1000,
                    decoration: InputDecoration(labelText: '${item['label']}${item['required'] == true ? ' *' : ''}', border: const OutlineInputBorder(), counterText: ''),
                    onChanged: (_) => _changed(),
                  ),
                ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: TextField(
                key: const Key('task-note'),
                controller: _note,
                maxLength: 4000,
                minLines: 2,
                maxLines: 5,
                decoration: InputDecoration(labelText: 'Observação${_task['note_required'] == true ? ' *' : ''}', border: const OutlineInputBorder(), counterText: ''),
                onChanged: (_) => _changed(),
              ),
            ),
            const SizedBox(height: 8),
            _attachments(),
            const SizedBox(height: 16),
            if (invalid.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text('Digite só números em: ${invalid.join(', ')}.', key: const Key('task-invalid'), style: TextStyle(color: theme.colorScheme.error)),
              ),
            if (missing.isNotEmpty)
              Padding(padding: const EdgeInsets.only(bottom: 8), child: Text('Falta para finalizar (campos com *): ${missing.join(', ')}.', key: const Key('task-missing'))),
            if (failure != null) ...[FailureBox(failure: failure), const SizedBox(height: 8)],
            FilledButton(
              key: const Key('task-finish'),
              onPressed: busy || invalid.isNotEmpty || missing.isNotEmpty ? null : () => _save(finish: true),
              child: Text(_saving ? 'Gravando...' : 'Finalizar tarefa'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const Key('task-save'),
              onPressed: busy || invalid.isNotEmpty ? null : () => _save(finish: false),
              child: const Text('Guardar e continuar depois'),
            ),
          ],
        ),
      ),
    );
  }
}

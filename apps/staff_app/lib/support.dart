import 'dart:async';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import 'app.dart';
import 'calls.dart';
import 'errors.dart';
import 'format.dart';
import 'media.dart';
import 'screens.dart';

/// De quanto em quanto tempo a conversa aberta busca mensagens novas.
Duration supportPollInterval = const Duration(seconds: 4);

/// Mensagem que a pessoa mandou e ainda não foi confirmada pela central.
class _Outgoing {
  _Outgoing.text(this.body) : id = const Uuid().v7(), file = null;
  _Outgoing.file(MediaFile this.file) : id = const Uuid().v7(), body = '';

  /// O mesmo identificador em todas as tentativas: a central não grava duas vezes.
  final String id;
  final String body;
  final MediaFile? file;
  AppFailure? failure;

  String get kind => file?.kind ?? 'text';
}

const _kindNames = {'image': 'Imagem', 'audio': 'Áudio', 'video': 'Vídeo'};

/// Chat com o suporte: texto, emoji (pelo teclado), foto, vídeo e áudio. A conversa fica na fila
/// até um atendente pegar; mensagem nova numa conversa encerrada a reabre.
class SupportScreen extends StatefulWidget {
  const SupportScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<SupportScreen> createState() => _SupportScreenState();
}

class _SupportScreenState extends State<SupportScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  final _messages = <Map<String, dynamic>>[];
  final _outgoing = <_Outgoing>[];

  bool _loading = true;
  bool _refreshing = false;
  AppFailure? _failure;

  /// Erro de câmera, microfone ou arquivo (antes de a mensagem existir).
  AppFailure? _mediaFailure;
  String _status = 'none';
  String? _attendant;
  int _supportReadSeq = 0;
  Timer? _poll;

  /// Gravando áudio: segundos já gravados (nulo: não está gravando).
  int? _recording;
  Timer? _recordTimer;
  bool _stopping = false;

  AppController get controller => widget.controller;

  int get _lastSeq => _messages.isEmpty ? 0 : (_messages.last['seq'] as num).toInt();

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
    _refresh();
    _poll = Timer.periodic(supportPollInterval, (_) {
      if (controller.foreground) _refresh();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _recordTimer?.cancel();
    if (_recording != null) unawaited(controller.media.cancelRecording());
    _text.dispose();
    _scroll.dispose();
    // O que foi lido aqui sai do selo do início.
    unawaited(controller.refreshSupport());
    super.dispose();
  }

  /// Liga para quem está atendendo a conversa. Na volta, a linha da chamada já está na conversa.
  Future<void> _call({required bool video}) async {
    final session = CallSession.outgoing(controller, video: video, peerName: _attendant);
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CallScreen(session: session)));
    if (mounted) unawaited(_refresh());
  }

  /// Junta as mensagens que chegaram, sem repetir, na ordem da conversa.
  bool _merge(Iterable<Map<String, dynamic>> incoming) {
    var added = false;
    for (final message in incoming) {
      if (_messages.any((known) => known['id'] == message['id'])) continue;
      _messages.add(message);
      added = true;
    }
    if (added) _messages.sort((a, b) => (a['seq'] as num).compareTo(b['seq'] as num));
    return added;
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      final after = _messages.isEmpty ? null : _lastSeq;
      final data = await controller.call((token) => controller.api.supportChat(token, after: after, read: true));
      if (!mounted) return;
      final atEnd = _atEnd;
      late final bool added;
      setState(() {
        added = _merge([for (final item in data['messages'] as List? ?? const []) item as Map<String, dynamic>]);
        _status = data['status'] as String? ?? 'none';
        _attendant = data['attendantName'] as String?;
        _supportReadSeq = (data['supportReadSeq'] as num?)?.toInt() ?? 0;
        _loading = false;
        _failure = null;
      });
      if (added && atEnd) _toEnd();
    } on AppFailure catch (failure) {
      if (!mounted) return;
      // Com a conversa já na tela, uma consulta que falhou não tira nada do lugar: a próxima tenta de novo.
      setState(() {
        if (_loading) _failure = failure;
        _loading = false;
      });
    } finally {
      _refreshing = false;
    }
  }

  /// A lista começa no fim (a mais nova embaixo): perto do fim é perto de zero.
  bool get _atEnd => !_scroll.hasClients || _scroll.offset < 80;

  void _toEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
    });
  }

  Future<void> _deliver(_Outgoing outgoing) async {
    setState(() => outgoing.failure = null);
    try {
      final file = outgoing.file;
      final message = await controller.call(
        (token) => file == null
            ? controller.api.sendSupportText(token, id: outgoing.id, body: outgoing.body)
            : controller.api.sendSupportFile(token, id: outgoing.id, file: file),
      );
      if (!mounted) return;
      setState(() {
        _outgoing.remove(outgoing);
        _merge([message]);
        if (_status == 'none' || _status == 'closed') _status = 'waiting';
      });
      _toEnd();
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() => outgoing.failure = failure);
    }
  }

  void _queue(_Outgoing outgoing) {
    setState(() {
      _mediaFailure = null;
      _outgoing.add(outgoing);
    });
    _toEnd();
    unawaited(_deliver(outgoing));
  }

  void _sendText() {
    final body = _text.text.trim();
    if (body.isEmpty) return;
    _text.clear();
    _queue(_Outgoing.text(body));
  }

  Future<void> _pick(Future<MediaFile?> Function() source) async {
    setState(() => _mediaFailure = null);
    try {
      final file = await source();
      if (file == null || !mounted) return;
      _queue(_Outgoing.file(file));
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _mediaFailure = failure);
    }
  }

  Future<void> _attach() async {
    final media = controller.media;
    final choice = await showModalBottomSheet<Future<MediaFile?> Function()>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (key, icon, label, source) in [
              ('support-photo-camera', Icons.photo_camera_outlined, 'Tirar foto', () => media.pickImage(camera: true)),
              ('support-photo-gallery', Icons.photo_outlined, 'Foto da galeria', () => media.pickImage(camera: false)),
              ('support-video-camera', Icons.videocam_outlined, 'Gravar vídeo (até 2 minutos)', () => media.pickVideo(camera: true)),
              ('support-video-gallery', Icons.video_library_outlined, 'Vídeo da galeria', () => media.pickVideo(camera: false)),
            ])
              ListTile(key: Key(key), leading: Icon(icon), title: Text(label), onTap: () => Navigator.of(context).pop(source)),
          ],
        ),
      ),
    );
    if (choice != null && mounted) await _pick(choice);
  }

  Future<void> _startRecording() async {
    if (_recording != null) return;
    setState(() => _mediaFailure = null);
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
        if (seconds >= supportAudioLimitSeconds) unawaited(_finishRecording(send: true));
      });
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _mediaFailure = failure);
    }
  }

  Future<void> _finishRecording({required bool send}) async {
    final seconds = _recording;
    if (seconds == null || _stopping) return;
    _stopping = true;
    _recordTimer?.cancel();
    try {
      if (!send) {
        await controller.media.cancelRecording();
      } else {
        final file = await controller.media.stopRecording(seconds < 1 ? 1 : seconds);
        if (mounted) _queue(_Outgoing.file(file));
      }
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _mediaFailure = failure);
    } finally {
      _stopping = false;
      if (mounted) setState(() => _recording = null);
    }
  }

  String get _statusText => switch (_status) {
    'waiting' => 'Aguardando um atendente. Você pode continuar escrevendo.',
    'attending' => _attendant == null ? 'Em atendimento.' : 'Em atendimento com $_attendant.',
    'closed' => 'Conversa encerrada. Envie uma mensagem para falar de novo com o suporte.',
    _ => 'Escreva a sua dúvida. O suporte responde por aqui.',
  };

  Widget _bubble(BuildContext context, {required bool mine, required Widget child, String? author, required Widget footer, VoidCallback? onTap, Key? key}) {
    final theme = Theme.of(context);
    return Align(
      key: key,
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.8),
        child: Card(
          color: mine ? theme.colorScheme.primaryContainer : theme.colorScheme.surfaceContainerHighest,
          margin: const EdgeInsets.symmetric(vertical: 4),
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (author != null) Text(author, style: theme.textTheme.labelMedium?.copyWith(color: suriOrange)),
                  child,
                  const SizedBox(height: 4),
                  DefaultTextStyle.merge(style: theme.textTheme.bodySmall, child: footer),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _message(BuildContext context, Map<String, dynamic> message) {
    final mine = message['fromSupport'] != true;
    final id = message['id'] as String;
    final kind = message['kind'] as String? ?? 'text';
    final file = message['file'] as Map<String, dynamic>?;
    final body = message['body'] as String? ?? '';
    final read = mine && (message['seq'] as num) <= _supportReadSeq;
    final Widget content;
    if (file == null) {
      content = SelectableText(body);
    } else if (file['expired'] == true) {
      content = Text('${_kindNames[kind] ?? 'Anexo'} expirado. Os anexos ficam guardados por 10 dias.', key: Key('support-expired-$id'));
    } else {
      final attachment = controller.supportAttachment(messageId: id, kind: kind, durationSeconds: (file['durationSeconds'] as num?)?.toInt());
      content = attachment == null ? const SizedBox.shrink() : controller.attachmentBuilder(context, attachment);
    }
    return _bubble(
      context,
      key: Key('support-message-$id'),
      mine: mine,
      author: mine ? null : message['authorName'] as String?,
      footer: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(dayTime(message['sentAt'] as String? ?? '')),
          if (mine) ...[
            const SizedBox(width: 6),
            Icon(read ? Icons.done_all : Icons.done, size: 16, semanticLabel: read ? 'Lida pelo suporte' : 'Enviada', color: read ? suriOrange : null),
          ],
        ],
      ),
      child: content,
    );
  }

  Widget _pending(BuildContext context, _Outgoing outgoing) {
    final failure = outgoing.failure;
    final name = _kindNames[outgoing.kind];
    return _bubble(
      context,
      key: Key('support-outgoing-${outgoing.id}'),
      mine: true,
      onTap: failure == null ? null : () => _deliver(outgoing),
      footer: failure == null
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [const Icon(Icons.schedule, size: 16), const SizedBox(width: 6), Text(name == null ? 'Enviando...' : 'Enviando ${name.toLowerCase()}...')],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.error_outline, size: 16, color: Theme.of(context).colorScheme.error),
                    const SizedBox(width: 6),
                    const Flexible(child: Text('Não enviada. Toque para tentar de novo.')),
                  ],
                ),
                Text('${failure.message} ${failure.action} (${failure.reference})'),
              ],
            ),
      child: Text(name ?? outgoing.body),
    );
  }

  Widget _composer(BuildContext context) {
    final recording = _recording;
    if (recording != null) {
      return Row(
        children: [
          IconButton(key: const Key('support-record-cancel'), tooltip: 'Descartar o áudio', onPressed: () => _finishRecording(send: false), icon: const Icon(Icons.delete_outline)),
          const Icon(Icons.mic, color: Colors.red),
          const SizedBox(width: 8),
          Expanded(
            child: Text('Gravando ${minutesSeconds(recording)} (até ${minutesSeconds(supportAudioLimitSeconds)})', key: const Key('support-recording')),
          ),
          IconButton.filled(key: const Key('support-record-send'), tooltip: 'Enviar o áudio', onPressed: () => _finishRecording(send: true), icon: const Icon(Icons.send)),
        ],
      );
    }
    final empty = _text.text.trim().isEmpty;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        IconButton(key: const Key('support-attach'), tooltip: 'Enviar foto ou vídeo', onPressed: _attach, icon: const Icon(Icons.attach_file)),
        Expanded(
          child: TextField(
            key: const Key('support-text'),
            controller: _text,
            minLines: 1,
            maxLines: 5,
            maxLength: 4000,
            textCapitalization: TextCapitalization.sentences,
            keyboardType: TextInputType.multiline,
            decoration: const InputDecoration(hintText: 'Mensagem', counterText: '', border: OutlineInputBorder(), isDense: true),
          ),
        ),
        const SizedBox(width: 4),
        empty
            ? IconButton.filledTonal(key: const Key('support-record'), tooltip: 'Gravar áudio', onPressed: _startRecording, icon: const Icon(Icons.mic_none))
            : IconButton.filled(key: const Key('support-send'), tooltip: 'Enviar', onPressed: _sendText, icon: const Icon(Icons.send)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final failure = _failure;
    final mediaFailure = _mediaFailure;
    // De baixo para cima: primeiro as que estão saindo, depois as da conversa, da mais nova para a mais antiga.
    final items = [..._outgoing.reversed.map((item) => _pending(context, item)), ..._messages.reversed.map((item) => _message(context, item))];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Suporte'),
        actions: [
          // Chamada só com um atendente na conversa, e uma por vez.
          if (_status == 'attending') ...[
            IconButton(
              key: const Key('support-call-audio'),
              tooltip: 'Ligar para o suporte',
              icon: const Icon(Icons.call),
              onPressed: controller.activeCall == null ? () => _call(video: false) : null,
            ),
            IconButton(
              key: const Key('support-call-video'),
              tooltip: 'Chamada de vídeo com o suporte',
              icon: const Icon(Icons.videocam),
              onPressed: controller.activeCall == null ? () => _call(video: true) : null,
            ),
          ],
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (!_loading && failure == null)
              Container(
                width: double.infinity,
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(_statusText, key: const Key('support-status')),
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : failure != null
                      ? ListView(
                          padding: const EdgeInsets.all(16),
                          children: [
                            FailureBox(
                              failure: failure,
                              retry: () {
                                setState(() {
                                  _loading = true;
                                  _failure = null;
                                });
                                _refresh();
                              },
                            ),
                          ],
                        )
                      : ListView.builder(
                          key: const Key('support-list'),
                          controller: _scroll,
                          reverse: true,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          itemCount: items.length,
                          itemBuilder: (context, index) => items[index],
                          // Mensagem nova empurra as outras: cada uma continua sendo a mesma (o áudio tocando não para).
                          findChildIndexCallback: (key) {
                            final index = items.indexWhere((item) => item.key == key);
                            return index < 0 ? null : index;
                          },
                        ),
            ),
            if (mediaFailure != null) Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: FailureBox(failure: mediaFailure)),
            if (!_loading && failure == null) Padding(padding: const EdgeInsets.fromLTRB(4, 4, 8, 8), child: _composer(context)),
          ],
        ),
      ),
    );
  }
}

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';
import 'package:video_player/video_player.dart';

import 'errors.dart';
import 'format.dart';

/// Arquivo escolhido ou gravado para enviar ao suporte.
class MediaFile {
  const MediaFile({required this.path, required this.kind, required this.mime, this.durationSeconds});

  final String path;

  /// image, audio ou video.
  final String kind;
  final String mime;
  final int? durationSeconds;
}

/// Maior áudio que o suporte aceita, em segundos.
const supportAudioLimitSeconds = 300;

/// Maior arquivo de cada tipo, em bytes (o mesmo que a central confere).
int supportFileLimit(String kind) => (kind == 'video' ? 50 : 10) * 1024 * 1024;

/// Maior áudio gravado numa tarefa, em segundos (10 minutos ficam em uns 5 MB).
const taskAudioLimitSeconds = 600;

/// Maior anexo de tarefa de cada tipo (photo, audio ou video), em bytes: o mesmo que a central confere.
int taskFileLimit(String kind) => switch (kind) { 'video' => 100, 'audio' => 20, _ => 10 } * 1024 * 1024;

/// Tipos de arquivo que a tarefa aceita.
const _taskMimes = {
  'photo': {'image/jpeg', 'image/png', 'image/webp'},
  'video': {'video/mp4', 'video/webm', 'video/quicktime'},
  'audio': {'audio/mpeg', 'audio/mp4', 'audio/aac', 'audio/ogg', 'audio/webm', 'audio/wav', 'audio/x-m4a'},
};

/// O tipo do anexo na tarefa: a imagem do celular é a "foto" da tarefa.
String taskFileKind(MediaFile file) => file.kind == 'image' ? 'photo' : file.kind;

/// A tarefa aceita este arquivo?
bool taskAccepts(MediaFile file) => _taskMimes[taskFileKind(file)]?.contains(file.mime) ?? false;

const _mimes = {
  'image': {'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'webp': 'image/webp'},
  'video': {'mp4': 'video/mp4', 'webm': 'video/webm', '3gp': 'video/3gpp', 'mov': 'video/quicktime'},
};

/// Tipo do arquivo pela extensão; nulo quando o suporte não aceita.
String? supportMime(String kind, String path) {
  final dot = path.lastIndexOf('.');
  return dot < 0 ? null : _mimes[kind]?[path.substring(dot + 1).toLowerCase()];
}

/// Câmera, galeria e microfone do celular para os anexos do suporte. Os testes trocam por um dublê.
abstract class SupportMedia {
  /// Foto da câmera ou da galeria (nulo: a pessoa desistiu).
  Future<MediaFile?> pickImage({required bool camera});

  /// Vídeo da câmera ou da galeria (nulo: a pessoa desistiu).
  Future<MediaFile?> pickVideo({required bool camera});

  /// Começa a gravar o áudio.
  Future<void> startRecording();

  /// Para e devolve o áudio gravado.
  Future<MediaFile> stopRecording(int seconds);

  /// Para e descarta.
  Future<void> cancelRecording();
}

/// Sem câmera nem microfone (fora do celular e nos testes que não tratam disso).
class NoMedia implements SupportMedia {
  const NoMedia();

  @override
  Future<MediaFile?> pickImage({required bool camera}) => throw AppFailure.cameraDenied;

  @override
  Future<MediaFile?> pickVideo({required bool camera}) => throw AppFailure.cameraDenied;

  @override
  Future<void> startRecording() => throw AppFailure.microphoneDenied;

  @override
  Future<MediaFile> stopRecording(int seconds) => throw AppFailure.recordingFailed;

  @override
  Future<void> cancelRecording() async {}
}

class DeviceMedia implements SupportMedia {
  final _picker = ImagePicker();
  final _recorder = AudioRecorder();

  MediaFile _picked(String kind, XFile file) {
    final mime = supportMime(kind, file.path);
    if (mime == null) throw AppFailure.supportFileType;
    return MediaFile(path: file.path, kind: kind, mime: mime);
  }

  @override
  Future<MediaFile?> pickImage({required bool camera}) async {
    final XFile? file;
    try {
      // Reduzida no celular: chega rápido e cabe no limite.
      file = await _picker.pickImage(source: camera ? ImageSource.camera : ImageSource.gallery, maxWidth: 2000, maxHeight: 2000, imageQuality: 80);
    } catch (_) {
      throw AppFailure.cameraDenied;
    }
    return file == null ? null : _picked('image', file);
  }

  @override
  Future<MediaFile?> pickVideo({required bool camera}) async {
    final XFile? file;
    try {
      file = await _picker.pickVideo(source: camera ? ImageSource.camera : ImageSource.gallery, maxDuration: const Duration(minutes: 2));
    } catch (_) {
      throw AppFailure.cameraDenied;
    }
    return file == null ? null : _picked('video', file);
  }

  @override
  Future<void> startRecording() async {
    final bool allowed;
    try {
      allowed = await _recorder.hasPermission();
    } catch (_) {
      throw AppFailure.microphoneDenied;
    }
    if (!allowed) throw AppFailure.microphoneDenied;
    try {
      final path = '${Directory.systemTemp.path}/suporte-${DateTime.now().microsecondsSinceEpoch}.m4a';
      // Voz: um canal e taxa baixa (5 minutos ficam em uns 2 MB).
      await _recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, numChannels: 1), path: path);
    } catch (_) {
      throw AppFailure.recordingFailed;
    }
  }

  @override
  Future<MediaFile> stopRecording(int seconds) async {
    final String? path;
    try {
      path = await _recorder.stop();
    } catch (_) {
      throw AppFailure.recordingFailed;
    }
    if (path == null) throw AppFailure.recordingFailed;
    return MediaFile(path: path, kind: 'audio', mime: 'audio/mp4', durationSeconds: seconds);
  }

  @override
  Future<void> cancelRecording() async {
    try {
      await _recorder.cancel();
    } catch (_) {
      // Nada gravando: não há o que descartar.
    }
  }
}

/// Anexo de uma mensagem para mostrar: onde baixar (com a sessão) e o que é.
class SupportAttachment {
  const SupportAttachment({required this.kind, required this.uri, required this.headers, this.durationSeconds});

  final String kind;
  final Uri uri;
  final Map<String, String> headers;
  final int? durationSeconds;
}

/// Mostra o anexo de uma mensagem (imagem, áudio ou vídeo). Os testes trocam por um dublê.
typedef AttachmentBuilder = Widget Function(BuildContext context, SupportAttachment attachment);

Widget deviceAttachment(BuildContext context, SupportAttachment attachment) => switch (attachment.kind) {
  'image' => _ImageAttachment(attachment: attachment),
  _ => _PlayerAttachment(attachment: attachment),
};

const _unavailable = Text('Não foi possível abrir o anexo. Toque para tentar de novo.');

class _ImageAttachment extends StatelessWidget {
  const _ImageAttachment({required this.attachment});

  final SupportAttachment attachment;

  Widget _image({BoxFit fit = BoxFit.cover}) => Image.network(
    attachment.uri.toString(),
    headers: attachment.headers,
    fit: fit,
    loadingBuilder: (context, child, progress) =>
        progress == null ? child : const SizedBox(height: 160, child: Center(child: CircularProgressIndicator())),
    errorBuilder: (context, error, stack) => const Padding(padding: EdgeInsets.all(8), child: Text('Não foi possível abrir a imagem.')),
  );

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => showDialog<void>(
        context: context,
        builder: (context) => Dialog.fullscreen(
          backgroundColor: Colors.black,
          child: Stack(
            children: [
              Positioned.fill(child: InteractiveViewer(child: _image(fit: BoxFit.contain))),
              Positioned(
                top: 8,
                right: 8,
                child: SafeArea(
                  child: IconButton.filledTonal(tooltip: 'Fechar', onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close)),
                ),
              ),
            ],
          ),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: ConstrainedBox(constraints: const BoxConstraints(maxHeight: 260), child: Semantics(label: 'Imagem. Toque para ampliar.', child: _image())),
      ),
    );
  }
}

/// Áudio e vídeo: só baixa quando a pessoa toca para ouvir ou ver.
class _PlayerAttachment extends StatefulWidget {
  const _PlayerAttachment({required this.attachment});

  final SupportAttachment attachment;

  @override
  State<_PlayerAttachment> createState() => _PlayerAttachmentState();
}

class _PlayerAttachmentState extends State<_PlayerAttachment> {
  VideoPlayerController? _player;
  bool _opening = false;
  bool _failed = false;

  bool get _video => widget.attachment.kind == 'video';

  @override
  void dispose() {
    _player?.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    final player = _player;
    if (player != null) {
      final value = player.value;
      if (value.isPlaying) {
        await player.pause();
      } else {
        // Terminou: recomeça do início.
        if (value.duration > Duration.zero && value.position >= value.duration) await player.seekTo(Duration.zero);
        await player.play();
      }
      return;
    }
    if (_opening) return;
    setState(() {
      _opening = true;
      _failed = false;
    });
    final created = VideoPlayerController.networkUrl(widget.attachment.uri, httpHeaders: widget.attachment.headers);
    try {
      await created.initialize();
      if (!mounted) {
        await created.dispose();
        return;
      }
      created.addListener(() {
        if (mounted) setState(() {});
      });
      setState(() {
        _player = created;
        _opening = false;
      });
      await created.play();
    } catch (_) {
      await created.dispose();
      if (!mounted) return;
      setState(() {
        _opening = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final value = player?.value;
    final playing = value?.isPlaying ?? false;
    final total = value != null && value.duration > Duration.zero ? value.duration.inSeconds : widget.attachment.durationSeconds;
    final position = value?.position.inSeconds ?? 0;
    final progress = value != null && value.duration > Duration.zero ? (value.position.inMilliseconds / value.duration.inMilliseconds).clamp(0.0, 1.0) : 0.0;
    final button = _opening
        ? const SizedBox(width: 40, height: 40, child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 3)))
        : IconButton.filledTonal(
            tooltip: playing ? 'Pausar' : (_video ? 'Ver o vídeo' : 'Ouvir o áudio'),
            onPressed: _toggle,
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          );
    final bar = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button,
        const SizedBox(width: 8),
        SizedBox(width: 120, child: LinearProgressIndicator(value: progress)),
        const SizedBox(width: 8),
        Text(total == null ? (_video ? 'Vídeo' : 'Áudio') : '${minutesSeconds(player == null ? total : position)}${player == null ? '' : ' / ${minutesSeconds(total)}'}'),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_video && player != null && value!.isInitialized)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 300),
                child: AspectRatio(aspectRatio: value.aspectRatio == 0 ? 16 / 9 : value.aspectRatio, child: VideoPlayer(player)),
              ),
            ),
          ),
        bar,
        if (_failed) GestureDetector(onTap: _toggle, child: const Padding(padding: EdgeInsets.only(top: 4), child: _unavailable)),
      ],
    );
  }
}

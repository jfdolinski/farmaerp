import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';

/// De quanto em quanto tempo a chamada consulta a central (situação e recados de conexão).
Duration callPollInterval = const Duration(seconds: 1);

/// Quanto a conexão pode demorar depois de a chamada ser atendida.
Duration callConnectTimeout = const Duration(seconds: 30);

/// De quanto em quanto tempo o celular toca enquanto o suporte chama.
Duration callRingInterval = const Duration(seconds: 3);

/// Situação da ligação direta entre os dois aparelhos.
enum CallLink { connecting, connected, failed }

/// A parte do celular na chamada: microfone, câmera e a ligação direta com o outro aparelho. O
/// áudio e o vídeo vão direto de um aparelho para o outro; a central só passa os recados de conexão.
abstract class CallEngine {
  /// Liga o microfone (e a câmera, na chamada de vídeo). Lança [AppFailure.callMediaDenied] sem a permissão.
  Future<void> prepare({required bool video});

  /// Abre a ligação com os servidores de apoio dados pela central.
  Future<void> connect(List<Map<String, dynamic>> iceServers);

  /// Quem ligou cria a oferta.
  Future<String> createOffer();

  /// Quem atendeu recebe a oferta e devolve a resposta.
  Future<String> acceptOffer(String sdp);

  /// Quem ligou recebe a resposta.
  Future<void> acceptAnswer(String sdp);

  /// Caminho de rede informado pelo outro lado.
  Future<void> addCandidate(String payload);

  /// Caminhos de rede deste aparelho, para mandar ao outro lado.
  Stream<String> get candidates;

  Stream<CallLink> get link;

  void setMuted(bool muted);

  void setCameraOn(bool on);

  Future<void> switchCamera();

  Future<void> setSpeaker(bool on);

  /// O vídeo do outro lado e o deste aparelho.
  Widget remoteView();

  Widget localView();

  Future<void> close();
}

typedef CallEngineFactory = CallEngine Function();

/// Sem chamada (testes e aparelhos sem suporte): não consegue ligar o microfone.
class NoCallEngine implements CallEngine {
  const NoCallEngine();

  @override
  Future<void> prepare({required bool video}) async => throw AppFailure.callMediaDenied;

  @override
  Future<void> connect(List<Map<String, dynamic>> iceServers) async {}

  @override
  Future<String> createOffer() async => '';

  @override
  Future<String> acceptOffer(String sdp) async => '';

  @override
  Future<void> acceptAnswer(String sdp) async {}

  @override
  Future<void> addCandidate(String payload) async {}

  @override
  Stream<String> get candidates => const Stream.empty();

  @override
  Stream<CallLink> get link => const Stream.empty();

  @override
  void setMuted(bool muted) {}

  @override
  void setCameraOn(bool on) {}

  @override
  Future<void> switchCamera() async {}

  @override
  Future<void> setSpeaker(bool on) async {}

  @override
  Widget remoteView() => const SizedBox.shrink();

  @override
  Widget localView() => const SizedBox.shrink();

  @override
  Future<void> close() async {}
}

/// Chamada pelo WebRTC do celular.
class WebRtcCallEngine implements CallEngine {
  final _candidates = StreamController<String>.broadcast();
  final _link = StreamController<CallLink>.broadcast();
  final _remoteRenderer = RTCVideoRenderer();
  final _localRenderer = RTCVideoRenderer();
  MediaStream? _local;
  RTCPeerConnection? _connection;
  bool _closed = false;

  @override
  Future<void> prepare({required bool video}) async {
    try {
      await _remoteRenderer.initialize();
      await _localRenderer.initialize();
      _local = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': video ? {'facingMode': 'user'} : false,
      });
      _localRenderer.srcObject = _local;
    } catch (_) {
      await close();
      throw AppFailure.callMediaDenied;
    }
  }

  @override
  Future<void> connect(List<Map<String, dynamic>> iceServers) async {
    final connection = await createPeerConnection({'iceServers': iceServers, 'sdpSemantics': 'unified-plan'});
    _connection = connection;
    connection.onIceCandidate = (candidate) {
      if (_closed || candidate.candidate == null || candidate.candidate!.isEmpty) return;
      _candidates.add(jsonEncode({'candidate': candidate.candidate, 'sdpMid': candidate.sdpMid, 'sdpMLineIndex': candidate.sdpMLineIndex}));
    };
    connection.onTrack = (event) {
      if (event.streams.isNotEmpty) _remoteRenderer.srcObject = event.streams.first;
    };
    connection.onConnectionState = (state) {
      if (_closed) return;
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          _link.add(CallLink.connected);
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          _link.add(CallLink.failed);
        case RTCPeerConnectionState.RTCPeerConnectionStateConnecting || RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          _link.add(CallLink.connecting);
        default:
          break;
      }
    };
    final local = _local;
    if (local != null) {
      for (final track in local.getTracks()) {
        await connection.addTrack(track, local);
      }
    }
    // A tela fica acesa durante a chamada; a de vídeo começa no viva-voz.
    WakelockPlus.enable().ignore();
    await setSpeaker(local?.getVideoTracks().isNotEmpty ?? false);
  }

  @override
  Future<String> createOffer() async {
    final offer = await _connection!.createOffer();
    await _connection!.setLocalDescription(offer);
    return offer.sdp ?? '';
  }

  @override
  Future<String> acceptOffer(String sdp) async {
    await _connection!.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
    final answer = await _connection!.createAnswer();
    await _connection!.setLocalDescription(answer);
    return answer.sdp ?? '';
  }

  @override
  Future<void> acceptAnswer(String sdp) => _connection!.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));

  @override
  Future<void> addCandidate(String payload) async {
    final data = jsonDecode(payload);
    if (data is! Map || data['candidate'] is! String) return;
    await _connection?.addCandidate(RTCIceCandidate(data['candidate'] as String, data['sdpMid'] as String?, (data['sdpMLineIndex'] as num?)?.toInt()));
  }

  @override
  Stream<String> get candidates => _candidates.stream;

  @override
  Stream<CallLink> get link => _link.stream;

  @override
  void setMuted(bool muted) {
    for (final track in _local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
  }

  @override
  void setCameraOn(bool on) {
    for (final track in _local?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = on;
    }
  }

  @override
  Future<void> switchCamera() async {
    final tracks = _local?.getVideoTracks() ?? const <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    try {
      await Helper.switchCamera(tracks.first);
    } catch (_) {
      // Celular com uma câmera só: fica na que está.
    }
  }

  @override
  Future<void> setSpeaker(bool on) async {
    try {
      await Helper.setSpeakerphoneOn(on);
    } catch (_) {
      // Sem troca de saída de som neste aparelho.
    }
  }

  @override
  Widget remoteView() => RTCVideoView(_remoteRenderer, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover);

  @override
  Widget localView() => RTCVideoView(_localRenderer, mirror: true, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    WakelockPlus.disable().ignore();
    try {
      for (final track in _local?.getTracks() ?? const <MediaStreamTrack>[]) {
        await track.stop();
      }
      await _connection?.close();
      await _local?.dispose();
      _remoteRenderer.srcObject = null;
      _localRenderer.srcObject = null;
      await _remoteRenderer.dispose();
      await _localRenderer.dispose();
    } catch (_) {
      // Fechando de qualquer jeito.
    }
    await _candidates.close();
    await _link.close();
  }
}

/// Em que ponto a chamada está, para a tela.
enum CallPhase { preparing, calling, ringing, connecting, connected, ended }

/// Uma chamada com o suporte: liga ou atende, troca os recados de conexão pela central e acompanha
/// a situação até o fim. A tela só mostra o que está aqui.
class CallSession extends ChangeNotifier {
  /// A pessoa liga para quem a atende.
  CallSession.outgoing(this.controller, {required this.video, this.peerName})
      : id = const Uuid().v7(),
        incoming = false,
        phase = CallPhase.preparing,
        engine = controller.callEngine();

  /// O suporte está chamando.
  CallSession.incoming(this.controller, Map<String, dynamic> call)
      : id = call['id'] as String,
        incoming = true,
        video = call['kind'] == 'video',
        peerName = call['agentName'] as String?,
        phase = CallPhase.ringing,
        engine = controller.callEngine();

  final AppController controller;
  final CallEngine engine;
  final String id;
  final bool incoming;
  final bool video;

  /// Nome do atendente.
  final String? peerName;

  CallPhase phase;

  /// Por que a chamada terminou, quando não foi a própria pessoa que desligou.
  String? notice;
  AppFailure? failure;

  /// A tela pode fechar sozinha (a pessoa desligou ou recusou).
  bool closed = false;
  bool busy = false;
  bool muted = false;
  bool cameraOn = true;
  late bool speaker = video;
  DateTime? _connectedAt;

  Timer? _poll;
  Timer? _ring;
  Timer? _connectTimer;
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _waiting = <String>[];
  List<Map<String, dynamic>> _servers = const [];
  int _after = 0;
  int _failedPolls = 0;
  bool _ticking = false;
  bool _connecting = false;
  bool _remoteSet = false;
  bool _offerSent = false;
  bool _disposed = false;

  /// Há quanto tempo a chamada está conectada, em segundos.
  int get seconds => _connectedAt == null ? 0 : DateTime.now().difference(_connectedAt!).inSeconds;

  String get statusText => switch (phase) {
        CallPhase.preparing => 'Preparando…',
        CallPhase.calling => 'Chamando o suporte…',
        CallPhase.ringing => video ? 'Chamada de vídeo do suporte' : 'Chamada de áudio do suporte',
        CallPhase.connecting => 'Conectando…',
        CallPhase.connected => minutesSeconds(seconds),
        CallPhase.ended => notice ?? 'Chamada encerrada.',
      };

  /// Atendeu, recusou ou a chamada acabou: o toque para na hora.
  void _stopRing() {
    if (_ring == null) return;
    _ring!.cancel();
    _ring = null;
    controller.alerter.stop();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Começa: quem liga pede o microfone e avisa a central; quem é chamado toca.
  Future<void> start() async {
    controller.activeCall = this;
    if (incoming) {
      controller.alerter.alert();
      _ring = Timer.periodic(callRingInterval, (_) => controller.alerter.alert());
      _startPolling();
      return;
    }
    try {
      await engine.prepare(video: video);
      final data = await controller.call((token) => controller.api.startSupportCall(token, id: id, kind: video ? 'video' : 'audio'));
      _servers = _serversOf(data);
      phase = CallPhase.calling;
      _notify();
      _startPolling();
    } on AppFailure catch (error) {
      await _finish(failure: error);
    }
  }

  /// A pessoa atende a chamada do suporte.
  Future<void> accept() async {
    if (busy || phase != CallPhase.ringing) return;
    busy = true;
    _stopRing();
    _notify();
    try {
      await engine.prepare(video: video);
      final data = await controller.call((token) => controller.api.answerSupportCall(token, id, accept: true));
      _servers = _serversOf(data);
      await _connect();
      busy = false;
      _notify();
    } on AppFailure catch (error) {
      busy = false;
      // Sem microfone, a chamada continua tocando: a pessoa pode permitir e atender, ou recusar.
      if (error.code == AppFailure.callMediaDenied.code && phase == CallPhase.ringing) {
        failure = error;
        _notify();
      } else {
        await _finish(failure: error);
      }
    } catch (_) {
      busy = false;
      await _drop();
    }
  }

  /// Recusa (tocando) ou desliga.
  Future<void> hangUp() async {
    if (phase == CallPhase.ended) return;
    final started = phase != CallPhase.preparing;
    await _finish(byMe: true);
    if (!started) return;
    try {
      await controller.call((token) => controller.api.endSupportCall(token, id));
    } on AppFailure {
      // Sem resposta: a central encerra sozinha quando este lado para de consultar.
    }
  }

  void toggleMute() {
    muted = !muted;
    engine.setMuted(muted);
    _notify();
  }

  void toggleCamera() {
    cameraOn = !cameraOn;
    engine.setCameraOn(cameraOn);
    _notify();
  }

  void toggleSpeaker() {
    speaker = !speaker;
    unawaited(engine.setSpeaker(speaker));
    _notify();
  }

  static List<Map<String, dynamic>> _serversOf(Map<String, dynamic> data) =>
      [for (final server in data['iceServers'] as List? ?? const []) if (server is Map) Map<String, dynamic>.from(server)];

  void _startPolling() {
    _poll = Timer.periodic(callPollInterval, (_) => unawaited(_tick()));
  }

  Future<void> _connect() async {
    if (_connecting) return;
    _connecting = true;
    phase = CallPhase.connecting;
    _notify();
    _subscriptions
      ..add(engine.candidates.listen((payload) => unawaited(_send('candidate', payload))))
      ..add(engine.link.listen((link) {
        if (phase == CallPhase.ended) return;
        if (link == CallLink.connected) {
          _connectTimer?.cancel();
          _connectedAt ??= DateTime.now();
          phase = CallPhase.connected;
          _notify();
        } else if (link == CallLink.failed) {
          unawaited(_drop());
        }
      }));
    _connectTimer = Timer(callConnectTimeout, () {
      if (phase == CallPhase.connecting) unawaited(_drop());
    });
    await engine.connect(_servers);
  }

  /// A ligação não fechou (ou caiu de vez): encerra dos dois lados e explica.
  Future<void> _drop() async {
    await _finish(failure: AppFailure.callFailed);
    try {
      await controller.call((token) => controller.api.endSupportCall(token, id));
    } on AppFailure {
      // A central encerra sozinha.
    }
  }

  Future<void> _send(String kind, String payload) async {
    if (phase == CallPhase.ended) return;
    try {
      await controller.call((token) => controller.api.sendSupportCallSignal(token, id, kind: kind, payload: payload));
    } on AppFailure {
      // Recado perdido: a consulta seguinte mostra se a chamada continua.
    }
  }

  Future<void> _tick() async {
    if (_ticking || phase == CallPhase.ended) return;
    _ticking = true;
    try {
      final after = _after;
      final data = await controller.call((token) => controller.api.supportCallState(token, id, after: after));
      _failedPolls = 0;
      if (phase == CallPhase.ended) return;
      final call = data['call'] as Map<String, dynamic>? ?? const {};
      final status = call['status'] as String?;
      if (status == 'ringing') return;
      if (status != 'active') {
        await _finish(notice: _noticeFor(status));
        return;
      }
      if (!incoming && !_offerSent) {
        _offerSent = true;
        await _connect();
        await _send('offer', await engine.createOffer());
      }
      // Quem atendeu por outro aparelho da mesma pessoa: aqui a chamada só some.
      if (incoming && !_connecting && !busy) {
        await _finish(notice: 'Chamada atendida em outro aparelho.');
        return;
      }
      if (!_connecting) return;
      for (final signal in data['signals'] as List? ?? const []) {
        if (signal is! Map) continue;
        final seq = (signal['seq'] as num?)?.toInt() ?? 0;
        if (seq > _after) _after = seq;
        final payload = signal['payload'] as String? ?? '';
        switch (signal['kind']) {
          case 'offer' when incoming && !_remoteSet:
            final answer = await engine.acceptOffer(payload);
            await _remoteReady();
            await _send('answer', answer);
          case 'answer' when !incoming && !_remoteSet:
            await engine.acceptAnswer(payload);
            await _remoteReady();
          case 'candidate':
            if (_remoteSet) {
              await engine.addCandidate(payload);
            } else {
              _waiting.add(payload);
            }
        }
      }
      // O tempo da chamada anda na tela.
      if (phase == CallPhase.connected) _notify();
    } on AppFailure catch (error) {
      if (phase == CallPhase.ended) return;
      // A chamada não existe mais para esta pessoa, ou a central sumiu por tempo demais.
      _failedPolls += 1;
      if (error.code == 'FA006' || error.sessionExpired) {
        await _finish(notice: 'Chamada encerrada.');
      } else if (_failedPolls >= 15) {
        await _finish(failure: AppFailure.callFailed);
      }
    } catch (_) {
      if (phase != CallPhase.ended) await _drop();
    } finally {
      _ticking = false;
    }
  }

  /// Com a descrição do outro lado no lugar, entram os caminhos de rede que chegaram antes.
  Future<void> _remoteReady() async {
    _remoteSet = true;
    for (final payload in _waiting) {
      await engine.addCandidate(payload);
    }
    _waiting.clear();
  }

  String _noticeFor(String? status) => switch (status) {
        'declined' => incoming ? 'Chamada encerrada.' : 'O suporte recusou a chamada.',
        'missed' || 'canceled' => incoming ? 'Chamada perdida.' : 'O suporte não atendeu.',
        _ => 'Chamada encerrada.',
      };

  Future<void> _finish({String? notice, AppFailure? failure, bool byMe = false}) async {
    if (phase == CallPhase.ended) return;
    phase = CallPhase.ended;
    this.notice = notice;
    this.failure = failure;
    closed = byMe;
    busy = false;
    _poll?.cancel();
    _stopRing();
    _connectTimer?.cancel();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    if (controller.activeCall == this) controller.activeCall = null;
    _notify();
    await engine.close();
    // A linha da chamada entra na conversa: o selo do início confere de novo.
    unawaited(controller.refreshSupport());
  }

  @override
  void dispose() {
    _disposed = true;
    if (phase != CallPhase.ended) unawaited(hangUp());
    super.dispose();
  }
}

/// A tela da chamada: quem liga vê "Chamando…"; quem é chamado, atender ou recusar; conectada, o
/// tempo e os botões de mudo, viva-voz, câmera e desligar.
class CallScreen extends StatefulWidget {
  const CallScreen({super.key, required this.session});

  final CallSession session;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  CallSession get session => widget.session;
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    session.addListener(_onChange);
    unawaited(session.start());
  }

  @override
  void dispose() {
    session.removeListener(_onChange);
    session.dispose();
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    // Quem desligou foi a própria pessoa: a tela fecha sem aviso.
    if (session.closed) {
      if (!_popped) {
        _popped = true;
        Navigator.of(context).pop();
      }
    } else {
      setState(() {});
    }
  }

  Widget _round({required Key key, required IconData icon, required String label, required VoidCallback? onPressed, Color? color, bool active = false}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton.filled(
          key: key,
          onPressed: onPressed,
          tooltip: label,
          iconSize: 28,
          padding: const EdgeInsets.all(16),
          style: IconButton.styleFrom(
            backgroundColor: color ?? (active ? Colors.white : Colors.white24),
            foregroundColor: color != null ? Colors.white : (active ? Colors.black87 : Colors.white),
          ),
          icon: Icon(icon),
        ),
        const SizedBox(height: 6),
        Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final failure = session.failure;
    final ended = session.phase == CallPhase.ended;
    final ringing = session.phase == CallPhase.ringing;
    final live = session.phase == CallPhase.connecting || session.phase == CallPhase.connected;
    final showVideo = session.video && live;
    return PopScope(
      // Voltar não deixa a chamada rodando escondida: desliga.
      canPop: ended,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(session.hangUp());
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF1F1B18),
        body: SafeArea(
          child: Stack(
            children: [
              if (showVideo) Positioned.fill(child: session.engine.remoteView()),
              if (showVideo && session.cameraOn)
                Positioned(
                  top: 16,
                  right: 16,
                  width: 96,
                  height: 136,
                  child: ClipRRect(borderRadius: BorderRadius.circular(12), child: session.engine.localView()),
                ),
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      const SizedBox(height: 24),
                      if (!showVideo) ...[
                        const CircleAvatar(radius: 44, backgroundColor: Colors.white12, child: Icon(Icons.support_agent, size: 48, color: Colors.white)),
                        const SizedBox(height: 16),
                      ],
                      Text(
                        session.peerName == null ? 'Suporte' : 'Suporte · ${session.peerName}',
                        key: const Key('call-peer'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      Text(session.statusText, key: const Key('call-status'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 16)),
                      if (failure != null) ...[
                        const SizedBox(height: 16),
                        Container(
                          key: const Key('call-failure'),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
                          child: Column(
                            children: [
                              Text(failure.message, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600)),
                              const SizedBox(height: 4),
                              Text(failure.action, textAlign: TextAlign.center),
                              const SizedBox(height: 4),
                              Text(failure.reference, style: Theme.of(context).textTheme.bodySmall),
                            ],
                          ),
                        ),
                      ],
                      const Spacer(),
                      if (ended)
                        FilledButton(key: const Key('call-close'), onPressed: () => Navigator.of(context).maybePop(), child: const Text('Fechar'))
                      else if (ringing)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            _round(key: const Key('call-decline'), icon: Icons.call_end, label: 'Recusar', color: Colors.red, onPressed: session.busy ? null : session.hangUp),
                            _round(
                              key: const Key('call-accept'),
                              icon: session.video ? Icons.videocam : Icons.call,
                              label: 'Atender',
                              color: Colors.green,
                              onPressed: session.busy ? null : session.accept,
                            ),
                          ],
                        )
                      else
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 16,
                          runSpacing: 16,
                          children: [
                            _round(
                              key: const Key('call-mute'),
                              icon: session.muted ? Icons.mic_off : Icons.mic,
                              label: session.muted ? 'Ligar microfone' : 'Mudo',
                              active: session.muted,
                              onPressed: session.toggleMute,
                            ),
                            _round(
                              key: const Key('call-speaker'),
                              icon: session.speaker ? Icons.volume_up : Icons.hearing,
                              label: 'Viva-voz',
                              active: session.speaker,
                              onPressed: session.toggleSpeaker,
                            ),
                            if (session.video) ...[
                              _round(
                                key: const Key('call-camera'),
                                icon: session.cameraOn ? Icons.videocam : Icons.videocam_off,
                                label: session.cameraOn ? 'Desligar câmera' : 'Ligar câmera',
                                active: !session.cameraOn,
                                onPressed: session.toggleCamera,
                              ),
                              _round(key: const Key('call-switch'), icon: Icons.cameraswitch, label: 'Trocar câmera', onPressed: session.engine.switchCamera),
                            ],
                            _round(key: const Key('call-end'), icon: Icons.call_end, label: 'Desligar', color: Colors.red, onPressed: session.hangUp),
                          ],
                        ),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

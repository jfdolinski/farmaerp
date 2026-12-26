import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/calls.dart';
import 'package:staff_app/device.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/location.dart';
import 'package:staff_app/media.dart';
import 'package:staff_app/push.dart';
import 'package:staff_app/session.dart';
import 'package:staff_app/updater.dart';

// Dublês da central, do cofre do aparelho, da biometria e do aviso, usados pelos testes de tela.

const sellerId = '019a0000-0000-7000-8000-000000000009';
const otherId = '019a0000-0000-7000-8000-00000000000d';
const expired = AppFailure('FA402', 'Sua sessão expirou.', 'Entre novamente para continuar.');
const forbidden = AppFailure('FA002', 'Você não tem permissão para esta operação.', 'Peça a liberação a um administrador.');

class MemoryStore implements SessionStore {
  MemoryStore([this.token]);

  String? token;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async => token = value;

  @override
  Future<void> clear() async => token = null;
}

class FakeApi implements StaffApi {
  String min = '0.0.0';
  Object? minError;
  Object? loginError;
  Object? linkError;
  Object? meError;
  Object? passwordError;
  Object? revenueError;
  Object? targetsError;
  bool mustChange = false;
  List<String> permissions = const [];
  final calls = <String>[];

  // Liberações: as consultas não entram em [calls] (o app consulta sozinho de tempos em tempos).
  Map<String, dynamic> releases = {'pending': [], 'recent': []};
  Object? releasesError;
  List<Map<String, dynamic>> reasons = const [];
  Object? reasonsError;
  Object? answerError;
  Object? registerError;
  Object? revokeError;
  int releaseQueries = 0;
  final answers = <Map<String, Object?>>[];
  final registered = <({String id, String name, String key, String password})>[];
  final revoked = <String>[];

  // Comparecimento.
  Map<String, dynamic> attendanceResult = {'status': 'registered', 'branchName': 'Loja Centro', 'occurredAt': '2026-12-04T11:02:00Z', 'distanceM': 12};
  Map<String, dynamic> attendance = {'entries': []};
  Object? attendanceError;
  Object? historyError;
  final presences = <({String id, Fix fix})>[];
  Map<String, dynamic> revenue = {'sellers': [], 'branches': []};
  Map<String, dynamic> targetList = {'targets': []};
  Map<String, dynamic> summary = {'total': {'sold': 0, 'returned': 0, 'commission': 0}, 'sellers': [], 'view_all': false};
  Map<String, dynamic> statement = {'seller': {'name': 'Ana'}, 'total': {'sold': 0, 'returned': 0, 'commission': 0}, 'entries': [], 'truncated': false};

  Never _fail(Object error) => throw error;

  @override
  Future<String> minVersion() async => minError == null ? min : _fail(minError!);

  /// Versão liberada na central (nulo: nenhuma).
  AppRelease? release;
  Object? releaseError;

  @override
  Future<AppRelease?> latestRelease() async => releaseError == null ? release : _fail(releaseError!);

  @override
  Future<({String token, bool mustChangePassword})> login(String email, String password) async {
    calls.add('login $email');
    if (loginError != null) _fail(loginError!);
    return (token: 'token-1', mustChangePassword: mustChange);
  }

  @override
  Future<({String token, bool mustChangePassword})> linkLogin(String code) async {
    calls.add('link $code');
    if (linkError != null) _fail(linkError!);
    return (token: 'token-link', mustChangePassword: mustChange);
  }

  @override
  Future<void> logout(String token) async => calls.add('logout $token');

  @override
  Future<StaffUser> me(String token) async {
    if (meError != null) _fail(meError!);
    return StaffUser(id: sellerId, name: 'Ana Vendedora', permissions: permissions.toSet(), mustChangePassword: mustChange);
  }

  @override
  Future<void> changePassword(String token, String currentPassword, String newPassword) async {
    calls.add('password');
    if (passwordError != null) _fail(passwordError!);
    mustChange = false;
  }

  @override
  Future<Map<String, dynamic>> revenueGoals(String token, String month) async {
    calls.add('revenue $month');
    return revenueError == null ? revenue : _fail(revenueError!);
  }

  @override
  Future<Map<String, dynamic>> targets(String token, String month) async {
    calls.add('targets $month');
    return targetsError == null ? targetList : _fail(targetsError!);
  }

  @override
  Future<Map<String, dynamic>> commissions(String token, String from, String to) async {
    calls.add('commissions $from $to');
    return summary;
  }

  @override
  Future<Map<String, dynamic>> commissionStatement(String token, String sellerId, String from, String to) async {
    calls.add('statement $sellerId $from $to');
    return statement;
  }

  @override
  Future<Map<String, dynamic>> releaseRequests(String token) async {
    releaseQueries++;
    return releasesError == null ? releases : _fail(releasesError!);
  }

  @override
  Future<List<Map<String, dynamic>>> standardReasons(String token) async => reasonsError == null ? reasons : _fail(reasonsError!);

  @override
  Future<void> answerRelease(String token, String id, {required bool approve, String? reason, String? password, String? deviceId, String? deviceKey}) async {
    answers.add({'id': id, 'approve': approve, 'reason': reason, 'password': password, 'deviceId': deviceId, 'deviceKey': deviceKey});
    if (answerError != null) _fail(answerError!);
    // Respondido, o pedido sai da fila.
    releases = {
      'pending': [for (final item in releases['pending'] as List) if ((item as Map)['id'] != id) item],
      'recent': releases['recent'],
    };
  }

  @override
  Future<void> registerDevice(String token, {required String id, required String name, required String key, required String password}) async {
    if (registerError != null) _fail(registerError!);
    registered.add((id: id, name: name, key: key, password: password));
  }

  @override
  Future<void> revokeDevice(String token, String id) async {
    if (revokeError != null) _fail(revokeError!);
    revoked.add(id);
  }

  @override
  Future<Map<String, dynamic>> registerAttendance(String token, {required String id, required Fix fix}) async {
    presences.add((id: id, fix: fix));
    if (attendanceError != null) _fail(attendanceError!);
    if (attendanceResult['status'] == 'registered') {
      attendance = {
        'entries': [
          {'id': id, 'occurredAt': attendanceResult['occurredAt'], 'branchName': attendanceResult['branchName']},
          ...attendance['entries'] as List,
        ],
      };
    }
    return attendanceResult;
  }

  @override
  Future<Map<String, dynamic>> myAttendance(String token) async => historyError == null ? attendance : _fail(historyError!);

  // Recebimento de notas.
  Map<String, dynamic> receiptHome = {
    'branches': [
      {'id': 'branch-1', 'name': 'Loja Centro'},
    ],
    'recent': [],
  };
  Object? receiptHomeError;

  /// Erro por chave na conferência (as outras passam).
  final keyErrors = <String, Object>{};
  final keyVolumes = <String, int?>{};
  Object? receiptError;
  final checkedKeys = <({String branchId, String accessKey})>[];
  final receipts = <({String id, String branchId, List<String> accessKeys, int volumes})>[];

  @override
  Future<Map<String, dynamic>> goodsReceiptHome(String token) async => receiptHomeError == null ? receiptHome : _fail(receiptHomeError!);

  @override
  Future<Map<String, dynamic>> checkReceiptKey(String token, {required String branchId, required String accessKey}) async {
    checkedKeys.add((branchId: branchId, accessKey: accessKey));
    final error = keyErrors[accessKey];
    if (error != null) _fail(error);
    final number = int.parse(accessKey.substring(25, 34));
    return {
      'accessKey': accessKey, 'known': number.isEven, 'supplierName': number.isEven ? 'Distribuidora Boa' : null,
      'emitterCnpj': accessKey.substring(6, 20), 'number': number, 'series': 1, 'total': number.isEven ? 150.5 : null, 'issuedAt': null,
      // Volumes do frete: só das notas postas em keyVolumes (com o XML); nulo é XML sem os volumes.
      'hasXml': keyVolumes.containsKey(accessKey), 'volumes': keyVolumes[accessKey],
    };
  }

  @override
  Future<Map<String, dynamic>> registerGoodsReceipt(
    String token, {
    required String id,
    required String branchId,
    required List<String> accessKeys,
    required int volumes,
  }) async {
    receipts.add((id: id, branchId: branchId, accessKeys: accessKeys, volumes: volumes));
    if (receiptError != null) _fail(receiptError!);
    return {'id': id, 'branchName': 'Loja Centro', 'receivedAt': '2026-12-05T14:00:00Z', 'volumes': volumes, 'invoices': accessKeys.length, 'searching': 0};
  }

  // Contagem por amostra.
  Map<String, dynamic> sampleCountsData = {'counts': []};
  Object? sampleCountsError;
  Object? countError;
  final counted = <({String itemId, num quantity})>[];

  @override
  Future<Map<String, dynamic>> sampleCounts(String token) async => sampleCountsError == null ? sampleCountsData : _fail(sampleCountsError!);

  @override
  Future<Map<String, dynamic>> setSampleCountItem(String token, {required String itemId, required num quantity}) async {
    counted.add((itemId: itemId, quantity: quantity));
    if (countError != null) _fail(countError!);
    var pending = 0;
    for (final count in sampleCountsData['counts'] as List) {
      final items = (count as Map<String, dynamic>)['items'] as List;
      if (!items.any((item) => (item as Map)['id'] == itemId)) continue;
      for (final item in items) {
        if ((item as Map)['id'] == itemId) item['countedQuantity'] = quantity;
        if (item['countedQuantity'] == null) pending++;
      }
    }
    // Como a central: contagem toda contada sai da lista de abertas.
    if (pending == 0) {
      (sampleCountsData['counts'] as List).removeWhere((count) => ((count as Map)['items'] as List).any((item) => (item as Map)['id'] == itemId));
    }
    return {'pending': pending, 'done': pending == 0};
  }

  // Suporte: a conversa da pessoa, como a central a guarda.
  String supportStatus = 'none';
  String? supportAttendant;
  int supportReadSeq = 0;
  int supportUnreadCount = 0;
  final supportMessages = <Map<String, dynamic>>[];
  Object? supportError;
  Object? supportSendError;
  final supportQueries = <({int? after, bool read})>[];
  final supportSent = <({String id, String? body, MediaFile? file})>[];
  int _supportSeq = 100;

  /// Mensagem que o suporte mandou (ou que já estava na conversa).
  Map<String, dynamic> supportMessage(String body, {bool fromSupport = true, String kind = 'text', Map<String, dynamic>? file, String? id}) {
    final message = {
      'id': id ?? 'm-${_supportSeq + 1}',
      'seq': ++_supportSeq,
      'fromSupport': fromSupport,
      'authorName': fromSupport ? 'Carla do Suporte' : 'Ana',
      'kind': kind,
      'body': body,
      'sentAt': '2026-12-07T14:05:00Z',
      'file': file,
    };
    supportMessages.add(message);
    return message;
  }

  /// Chamada do suporte: a que está tocando ou em andamento, os recados do outro lado e os enviados.
  Map<String, dynamic>? currentCall;
  final callSignals = <Map<String, dynamic>>[];
  final callSent = <({String kind, String payload})>[];
  Object? callStartError;
  Object? callStateError;

  @override
  Future<Map<String, dynamic>?> supportCall(String token) async => currentCall == null ? null : Map<String, dynamic>.from(currentCall!);

  @override
  Future<Map<String, dynamic>> startSupportCall(String token, {required String id, required String kind}) async {
    if (callStartError != null) _fail(callStartError!);
    calls.add('call-start $kind');
    currentCall = {'id': id, 'kind': kind, 'status': 'ringing', 'fromSupport': false, 'agentName': 'Carla'};
    return {'call': Map<String, dynamic>.from(currentCall!), 'iceServers': [{'urls': ['stun:apoio.exemplo:3478']}]};
  }

  @override
  Future<Map<String, dynamic>> supportCallState(String token, String id, {required int after}) async {
    if (callStateError != null) _fail(callStateError!);
    return {
      'call': {...?currentCall, 'id': id},
      'signals': [for (final signal in callSignals) if ((signal['seq'] as int) > after) signal],
    };
  }

  @override
  Future<Map<String, dynamic>> answerSupportCall(String token, String id, {required bool accept}) async {
    calls.add('call-answer $accept');
    currentCall?['status'] = accept ? 'active' : 'declined';
    return {'call': {...?currentCall}, 'iceServers': [{'urls': ['stun:apoio.exemplo:3478']}]};
  }

  @override
  Future<void> sendSupportCallSignal(String token, String id, {required String kind, required String payload}) async =>
      callSent.add((kind: kind, payload: payload));

  @override
  Future<void> endSupportCall(String token, String id) async {
    calls.add('call-end');
    if (currentCall?['status'] == 'ringing' || currentCall?['status'] == 'active') currentCall?['status'] = 'ended';
  }

  /// Telas contadas (uso do sistema), fora de [calls]: a contagem não é uma chamada da tela.
  final screens = <String>[];
  Object? screenError;

  @override
  Future<void> recordScreen(String token, String screen) async {
    if (screenError != null) _fail(screenError!);
    screens.add(screen);
  }

  Object? pushError;

  @override
  Future<void> registerPushDevice(String token, String address) async {
    if (pushError != null) _fail(pushError!);
    calls.add('push $token $address');
  }

  @override
  Future<void> unregisterPushDevice(String token) async {
    if (pushError != null) _fail(pushError!);
    calls.add('push-remove $token');
  }

  @override
  Future<int> supportUnread(String token) async => supportError == null ? supportUnreadCount : _fail(supportError!);

  @override
  Future<Map<String, dynamic>> supportChat(String token, {int? after, required bool read}) async {
    supportQueries.add((after: after, read: read));
    if (supportError != null) _fail(supportError!);
    if (read) supportUnreadCount = 0;
    return {
      'status': supportStatus,
      'supportReadSeq': supportReadSeq,
      'attendantName': supportAttendant,
      'messages': [for (final message in supportMessages) if ((message['seq'] as int) > (after ?? 0)) message],
    };
  }

  Map<String, dynamic> _supportStore(String id, String kind, String body, Map<String, dynamic>? file) {
    if (supportSendError != null) _fail(supportSendError!);
    for (final message in supportMessages) {
      if (message['id'] == id) return message;
    }
    if (supportStatus == 'none' || supportStatus == 'closed') supportStatus = 'waiting';
    return supportMessage(body, fromSupport: false, kind: kind, file: file, id: id);
  }

  @override
  Future<Map<String, dynamic>> sendSupportText(String token, {required String id, required String body}) async {
    supportSent.add((id: id, body: body, file: null));
    return _supportStore(id, 'text', body, null);
  }

  @override
  Future<Map<String, dynamic>> sendSupportFile(String token, {required String id, required MediaFile file}) async {
    supportSent.add((id: id, body: null, file: file));
    return _supportStore(id, file.kind, '', {'mime': file.mime, 'size': 1000, 'durationSeconds': file.durationSeconds, 'expired': false});
  }

  @override
  SupportAttachment supportAttachment(String token, {required String messageId, required String kind, int? durationSeconds}) => SupportAttachment(
    kind: kind,
    uri: Uri.parse('https://api.exemplo/staff-app/support/messages/$messageId/file'),
    headers: {'Authorization': 'Bearer $token'},
    durationSeconds: durationSeconds,
  );

  // Tarefas: as tarefas da pessoa, como a central as guarda.
  Map<String, dynamic> tasksData = {'now': '2026-12-08T12:00:00Z', 'month': {'done': 0, 'points': 0}, 'open': [], 'done': []};
  Object? tasksError;
  Object? startTaskError;
  Object? saveTaskError;
  Object? taskFileError;
  final taskSaves = <({String id, Map<String, Object?> answers, String? note, bool finish})>[];
  final taskFiles = <({String taskId, MediaFile file})>[];
  final taskFilesRemoved = <String>[];

  Map<String, dynamic> _task(String id) => (tasksData['open'] as List).cast<Map<String, dynamic>>().firstWhere((task) => task['id'] == id);

  Map<String, dynamic> scheduleData = {'from': '2026-12-14', 'to': '2027-01-10', 'today': '2026-12-14', 'published_at': null, 'days': []};
  Object? scheduleError;

  @override
  Future<Map<String, dynamic>> mySchedule(String token) async => scheduleError == null ? scheduleData : _fail(scheduleError!);

  Map<String, dynamic> salesAlertsData = {'today': '2026-12-14', 'alerts': []};
  Object? salesAlertsError;

  @override
  Future<Map<String, dynamic>> mySalesAlerts(String token) async => salesAlertsError == null ? salesAlertsData : _fail(salesAlertsError!);

  @override
  Future<Map<String, dynamic>> myTasks(String token) async => tasksError == null ? tasksData : _fail(tasksError!);

  Map<String, dynamic> rankingData = {'month': '2026-12', 'detailed': false, 'me': 'user-1', 'unrated': 0, 'branches': [], 'rows': []};
  Object? rankingError;
  final rankingMonths = <String?>[];

  @override
  Future<Map<String, dynamic>> taskRanking(String token, String? month) async {
    rankingMonths.add(month);
    if (rankingError != null) _fail(rankingError!);
    return {...rankingData, 'month': ?month};
  }

  @override
  Future<Map<String, dynamic>> startTask(String token, String id) async {
    calls.add('startTask $id');
    if (startTaskError != null) _fail(startTaskError!);
    return _task(id)..addAll({'status': 'in_progress', 'situation': 'in_progress', 'mine': true, 'due_at': '2026-12-08T13:00:00Z'});
  }

  @override
  Future<Map<String, dynamic>> saveTask(String token, String id, {required Map<String, Object?> answers, String? note, required bool finish}) async {
    taskSaves.add((id: id, answers: answers, note: note, finish: finish));
    if (saveTaskError != null) _fail(saveTaskError!);
    final task = _task(id)..addAll({'answers': answers, 'note': note});
    if (finish) {
      (tasksData['open'] as List).remove(task);
      task.addAll({'status': 'done', 'situation': 'done', 'percent': 100, 'finished_at': '2026-12-08T12:30:00Z', 'finished_late': false, 'score': task['points'], 'rating': null});
      (tasksData['done'] as List).insert(0, task);
    }
    return task;
  }

  @override
  Future<String> sendTaskFile(String token, String taskId, MediaFile file) async {
    taskFiles.add((taskId: taskId, file: file));
    if (taskFileError != null) _fail(taskFileError!);
    final id = 'file-${taskFiles.length}';
    (_task(taskId)['files'] as List).add({'id': id, 'kind': taskFileKind(file), 'content_type': file.mime, 'size': 1000, 'created_at': '2026-12-08T12:10:00Z'});
    return id;
  }

  @override
  Future<void> removeTaskFile(String token, String fileId) async {
    taskFilesRemoved.add(fileId);
    for (final task in (tasksData['open'] as List).cast<Map<String, dynamic>>()) {
      (task['files'] as List).removeWhere((file) => (file as Map)['id'] == fileId);
    }
  }

  @override
  SupportAttachment taskAttachment(String token, {required String fileId, required String kind}) => SupportAttachment(
    kind: kind == 'photo' ? 'image' : kind,
    uri: Uri.parse('https://api.exemplo/tasks/files/$fileId'),
    headers: {'Authorization': 'Bearer $token'},
  );
}

class MemoryDeviceStore implements DeviceStore {
  MemoryDeviceStore([this.device]);

  DeviceKey? device;

  @override
  Future<DeviceKey?> read() async => device;

  @override
  Future<void> write(DeviceKey value) async => device = value;

  @override
  Future<void> clear() async => device = null;
}

class FakeBiometrics implements Biometrics {
  bool has = true;
  bool recognized = true;
  final reasons = <String>[];

  @override
  Future<bool> available() async => has;

  @override
  Future<bool> confirm(String reason) async {
    reasons.add(reason);
    return recognized;
  }
}

class FakeAlerter implements Alerter {
  int alerts = 0;

  @override
  void alert() => alerts++;

  int stops = 0;

  @override
  void stop() => stops++;
}

class FakeLocator implements Locator {
  Fix fix = (latitude: -23.561414, longitude: -46.655881, accuracy: 12, mocked: false);
  Object? error;
  int reads = 0;

  @override
  Future<Fix> current() async {
    reads++;
    if (error != null) throw error!;
    return fix;
  }
}

/// Atualização de teste: guarda o que foi baixado e instalado.
class FakeUpdater implements AppUpdater {
  final downloads = <String>[];
  final installs = <String>[];
  Object? downloadError;
  Object? installError;

  @override
  Future<String> download(AppRelease release) async {
    if (downloadError != null) throw downloadError!;
    downloads.add(release.version);
    return '/cache/update/suri-equipe-${release.version}.apk';
  }

  @override
  Future<void> install(String path) async {
    if (installError != null) throw installError!;
    installs.add(path);
  }
}

/// Câmera, galeria e microfone de teste.
class FakeMedia implements SupportMedia {
  MediaFile? image = const MediaFile(path: '/tmp/foto.jpg', kind: 'image', mime: 'image/jpeg');
  MediaFile? video = const MediaFile(path: '/tmp/video.mp4', kind: 'video', mime: 'video/mp4');
  Object? pickError;
  Object? recordError;
  bool recording = false;
  int cancelled = 0;
  final picks = <String>[];

  @override
  Future<MediaFile?> pickImage({required bool camera}) async {
    picks.add('image ${camera ? 'camera' : 'gallery'}');
    if (pickError != null) throw pickError!;
    return image;
  }

  @override
  Future<MediaFile?> pickVideo({required bool camera}) async {
    picks.add('video ${camera ? 'camera' : 'gallery'}');
    if (pickError != null) throw pickError!;
    return video;
  }

  @override
  Future<void> startRecording() async {
    if (recordError != null) throw recordError!;
    recording = true;
  }

  @override
  Future<MediaFile> stopRecording(int seconds) async {
    recording = false;
    return MediaFile(path: '/tmp/audio.m4a', kind: 'audio', mime: 'audio/mp4', durationSeconds: seconds);
  }

  @override
  Future<void> cancelRecording() async {
    recording = false;
    cancelled++;
  }
}

/// Avisos simulados: o teste escolhe o endereço do aparelho e dispara toques e trocas de endereço.
class FakePush implements PushService {
  String? address = 'endereco-do-aparelho';
  String? initial;
  int starts = 0;
  final addresses = StreamController<String>.broadcast();
  final taps = StreamController<String>.broadcast();
  final arrivals = StreamController<String>.broadcast();

  @override
  Future<String?> start() async {
    starts += 1;
    return address;
  }

  bool isBlocked = false;
  int settingsOpened = 0;

  @override
  Future<bool> blocked() async => isBlocked;

  @override
  Future<void> openSettings() async => settingsOpened += 1;

  @override
  Stream<String> get addressChanges => addresses.stream;

  @override
  Stream<String> get opened => taps.stream;

  @override
  Stream<String> get received => arrivals.stream;

  @override
  Future<String?> initialKind() async => initial;
}

/// Chamada simulada: anota o que o app pede ao celular e deixa o teste dizer quando a ligação fecha.
class FakeCallEngine implements CallEngine {
  final log = <String>[];
  Object? prepareError;
  final localCandidates = StreamController<String>.broadcast();
  final links = StreamController<CallLink>.broadcast();

  @override
  Future<void> prepare({required bool video}) async {
    if (prepareError != null) throw prepareError!;
    log.add('prepare ${video ? 'video' : 'audio'}');
  }

  @override
  Future<void> connect(List<Map<String, dynamic>> iceServers) async => log.add('connect ${(iceServers.first['urls'] as List).first}');

  @override
  Future<String> createOffer() async {
    log.add('offer');
    return 'oferta-do-celular';
  }

  @override
  Future<String> acceptOffer(String sdp) async {
    log.add('remote-offer $sdp');
    return 'resposta-do-celular';
  }

  @override
  Future<void> acceptAnswer(String sdp) async => log.add('remote-answer $sdp');

  @override
  Future<void> addCandidate(String payload) async => log.add('candidate $payload');

  @override
  Stream<String> get candidates => localCandidates.stream;

  @override
  Stream<CallLink> get link => links.stream;

  @override
  void setMuted(bool muted) => log.add('muted $muted');

  @override
  void setCameraOn(bool on) => log.add('camera $on');

  @override
  Future<void> switchCamera() async => log.add('switch');

  @override
  Future<void> setSpeaker(bool on) async => log.add('speaker $on');

  @override
  Widget remoteView() => const Text('vídeo do suporte');

  @override
  Widget localView() => const Text('vídeo deste celular');

  @override
  Future<void> close() async => log.add('close');
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/media.dart';
import 'package:staff_app/push.dart';
import 'package:staff_app/tasks.dart';

import 'fakes.dart';

// Suri Equipe: tarefas do perfil — lista, iniciar, checklist, observação, anexos (câmera, galeria e
// microfone), guardar, finalizar e o aviso de nova tarefa.

const taken = AppFailure('FA283', 'Esta tarefa já foi iniciada por outra pessoa.', 'Atualize a tela e escolha outra tarefa.');

Map<String, dynamic> task({String id = 'task-1', String status = 'pending', bool photo = true}) => {
  'id': id, 'branch_name': 'Loja Centro', 'title': 'Conferir geladeira', 'description': 'Anote a temperatura.',
  'scheduled_at': '2026-12-08T11:00:00Z', 'start_limit_at': '2026-12-08T11:30:00Z', 'due_at': status == 'pending' ? null : '2026-12-08T13:00:00Z',
  'items': [
    {'id': 'porta', 'label': 'Porta fechada', 'kind': 'check', 'required': true},
    {'id': 'temperatura', 'label': 'Temperatura', 'kind': 'number', 'required': true},
    {'id': 'recado', 'label': 'Recado', 'kind': 'text', 'required': false},
  ],
  'note_required': false, 'photo_required': photo, 'video_required': false, 'audio_required': false,
  'points': 10, 'duration_minutes': 90, 'status': status, 'situation': status, 'percent': 0, 'mine': status == 'in_progress',
  'answers': <String, dynamic>{}, 'note': null, 'files': <Map<String, dynamic>>[],
};

void main() {
  late FakeApi api;
  late FakeMedia media;
  late FakePush push;

  Future<void> enter(WidgetTester tester, {bool open = true}) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      media: media,
      push: push,
      attachmentBuilder: (context, attachment) => Text('anexo ${attachment.kind} ${attachment.uri.path}'),
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    if (!open) return;
    final shortcut = find.byKey(const Key('home-tasks'));
    await tester.scrollUntilVisible(shortcut, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(WidgetTester tester, String key) async {
    final target = find.byKey(Key(key));
    await tester.scrollUntilVisible(target, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  bool enabled(WidgetTester tester, String key) => tester.widget<ButtonStyleButton>(find.byKey(Key(key))).onPressed != null;

  List<Object?> saved() => [api.taskSaves.single.id, api.taskSaves.single.answers, api.taskSaves.single.note, api.taskSaves.single.finish];

  setUp(() {
    api = FakeApi();
    media = FakeMedia();
    push = FakePush();
  });

  test('número, prazo e o que falta para finalizar', () {
    expect([parseTaskNumber('4,5'), parseTaskNumber(' 7 '), parseTaskNumber(''), parseTaskNumber('-2.25')], [4.5, 7, null, -2.25]);
    expect(parseTaskNumber('abc')!.isNaN, isTrue);
    expect([taskMinutes(20), taskMinutes(60), taskMinutes(90), taskMinutes(1440), taskMinutes(1500)], ['20 min', '1 h', '1 h 30 min', '1 dia', '1 dia e 1 h']);
    expect([taskPoints(8.0), taskPoints(12.5), taskPoints(null)], ['8', '12,5', '0']);
    final pending = task();
    expect(missingTaskFields(pending, {}, ''), ['Porta fechada', 'Temperatura', 'Foto']);
    pending['files'] = [{'id': 'f', 'kind': 'photo'}];
    pending['note_required'] = true;
    expect(missingTaskFields(pending, {'porta': true, 'temperatura': 4.5}, ' '), ['Observação']);
    expect(missingTaskFields(pending, {'porta': true, 'temperatura': 4.5}, 'ok'), isEmpty);
  });

  testWidgets('sem tarefa, a tela diz que as novas aparecem no horário e mostra os pontos do mês', (tester) async {
    api.tasksData['month'] = {'done': 3, 'points': 27.5};
    await enter(tester);
    expect(find.byKey(const Key('tasks-empty')), findsOneWidget);
    expect(find.text('Neste mês: 27,5 pontos em 3 tarefas finalizadas.'), findsOneWidget);
  });

  testWidgets('inicia, preenche, anexa a foto pela câmera e finaliza só com os obrigatórios', (tester) async {
    (api.tasksData['open'] as List).add(task());
    await enter(tester);
    expect(find.textContaining('Comece até 08/12 08:30'), findsOneWidget);
    expect(find.textContaining('você tem 1 h 30 min para finalizar'), findsOneWidget);
    await tapKey(tester, 'task-start-task-1');
    expect(api.calls, contains('startTask task-1'));
    expect(find.byType(TaskScreen), findsOneWidget);
    expect(find.byKey(const Key('task-missing')), findsOneWidget);
    expect(enabled(tester, 'task-finish'), isFalse);

    await tapKey(tester, 'task-item-porta');
    await tester.enterText(find.byKey(const Key('task-item-temperatura')), 'quatro');
    await tester.pump();
    expect(find.text('Digite só números em: Temperatura.'), findsOneWidget);
    expect(enabled(tester, 'task-save'), isFalse);
    await tester.enterText(find.byKey(const Key('task-item-temperatura')), '4,5');
    await tester.pump();
    expect(find.text('Falta para finalizar (campos com *): Foto.'), findsOneWidget);

    await tapKey(tester, 'task-photo');
    await tester.tap(find.byKey(const Key('task-photo-camera')));
    await tester.pumpAndSettle();
    expect(media.picks, ['image camera']);
    expect(api.taskFiles.single.taskId, 'task-1');
    expect(find.text('Foto 1'), findsOneWidget);
    // O que estava digitado continua depois do envio.
    expect(find.text('4,5'), findsOneWidget);
    expect(find.byKey(const Key('task-missing')), findsNothing);

    // O anexo abre com a sessão da pessoa.
    await tapKey(tester, 'task-file-file-1');
    expect(find.text('anexo image /tasks/files/file-1'), findsOneWidget);
    await tester.tap(find.text('Fechar'));
    await tester.pumpAndSettle();

    await tapKey(tester, 'task-finish');
    expect(saved(), ['task-1', {'porta': true, 'temperatura': 4.5, 'recado': null}, null, true]);
    expect(find.byType(TaskScreen), findsNothing);
    expect(find.text('Tarefa finalizada.'), findsOneWidget);
    expect(find.byKey(const Key('task-done-task-1')), findsOneWidget);
    expect(find.textContaining('Sem avaliação ainda'), findsOneWidget);
  });

  testWidgets('grava áudio, tira anexo e guarda para continuar depois', (tester) async {
    (api.tasksData['open'] as List).add(task(status: 'in_progress', photo: false));
    await enter(tester);
    await tapKey(tester, 'task-open-task-1');
    await tapKey(tester, 'task-audio');
    expect(media.recording, isTrue);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Gravando 0:03 (até 10:00)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('task-record-send')));
    await tester.pumpAndSettle();
    expect([api.taskFiles.single.file.kind, api.taskFiles.single.file.durationSeconds], ['audio', 3]);
    expect(find.text('Áudio 1'), findsOneWidget);

    await tapKey(tester, 'task-file-remove-file-1');
    expect(api.taskFilesRemoved, ['file-1']);
    expect(find.text('Nenhum anexo ainda.'), findsOneWidget);

    // Gravação descartada não envia nada.
    await tapKey(tester, 'task-audio');
    await tester.tap(find.byKey(const Key('task-record-cancel')));
    await tester.pumpAndSettle();
    expect([media.cancelled, api.taskFiles.length], [1, 1]);

    await tester.enterText(find.byKey(const Key('task-note')), 'Volto depois do almoço.');
    await tester.pump();
    await tapKey(tester, 'task-save');
    expect(saved(), ['task-1', {'porta': false, 'temperatura': null, 'recado': null}, 'Volto depois do almoço.', false]);
    expect(find.byKey(const Key('task-open-task-1')), findsOneWidget);
    expect(find.text('Tarefa finalizada.'), findsNothing);
  });

  testWidgets('sair da tarefa sem guardar guarda o que foi digitado', (tester) async {
    (api.tasksData['open'] as List).add(task(status: 'in_progress'));
    await enter(tester);
    await tapKey(tester, 'task-open-task-1');
    await tapKey(tester, 'task-item-porta');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(saved(), ['task-1', {'porta': true, 'temperatura': null, 'recado': null}, null, false]);
  });

  testWidgets('erros aparecem com a mensagem da central: tarefa já iniciada, câmera negada e anexo recusado', (tester) async {
    (api.tasksData['open'] as List).add(task());
    api.startTaskError = taken;
    await enter(tester);
    await tapKey(tester, 'task-start-task-1');
    expect(find.text('Esta tarefa já foi iniciada por outra pessoa.'), findsOneWidget);
    expect(find.byType(TaskScreen), findsNothing);

    api.startTaskError = null;
    await tapKey(tester, 'task-start-task-1');
    media.pickError = AppFailure.cameraDenied;
    await tapKey(tester, 'task-video');
    await tester.tap(find.byKey(const Key('task-video-gallery')));
    await tester.pumpAndSettle();
    expect(find.text(AppFailure.cameraDenied.message), findsOneWidget);
    media.pickError = null;
    api.taskFileError = AppFailure.taskFileInvalid;
    await tapKey(tester, 'task-photo');
    await tester.tap(find.byKey(const Key('task-photo-gallery')));
    await tester.pumpAndSettle();
    expect(find.text('O anexo da tarefa é inválido.'), findsOneWidget);
    expect(find.text('Nenhum anexo ainda.'), findsOneWidget);
  });

  testWidgets('tocar no aviso de nova tarefa abre as tarefas', (tester) async {
    (api.tasksData['open'] as List).add(task());
    await enter(tester, open: false);
    push.taps.add(pushTask);
    await tester.pumpAndSettle();
    expect(find.byType(TasksScreen), findsOneWidget);
    expect(find.byKey(const Key('task-start-task-1')), findsOneWidget);
  });

  test('a conversa com a central: consultas, preenchimento e anexo conferido antes de sair do celular', () async {
    final requests = <http.Request>[];
    Object body = <String, dynamic>{};
    final http_ = HttpStaffApi(
      baseUrl: 'https://api.exemplo',
      client: MockClient((request) async {
        requests.add(request);
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200, headers: {'content-type': 'application/json; charset=utf-8'});
      }),
    );
    body = {'open': [], 'done': [], 'month': {'done': 0, 'points': 0}};
    await http_.myTasks('abc');
    expect([requests.last.method, requests.last.url.path, requests.last.headers['Authorization']], ['GET', '/tasks/mine', 'Bearer abc']);
    body = {'id': 't1'};
    await http_.startTask('abc', 't1');
    expect([requests.last.method, requests.last.url.path], ['POST', '/tasks/t1/start']);
    await http_.saveTask('abc', 't1', answers: {'porta': true}, note: 'ok', finish: false);
    expect([requests.last.url.path, jsonDecode(requests.last.body)], ['/tasks/t1/save', {'answers': {'porta': true}, 'note': 'ok'}]);
    await http_.saveTask('abc', 't1', answers: {}, finish: true);
    expect([requests.last.url.path, jsonDecode(requests.last.body)], ['/tasks/t1/finish', {'answers': {}, 'note': null}]);
    await http_.removeTaskFile('abc', 'f1');
    expect([requests.last.method, requests.last.url.path], ['POST', '/tasks/files/f1/remove']);

    final directory = Directory.systemTemp.createTempSync('tarefa');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/foto.jpg')..writeAsBytesSync(List.generate(3000, (index) => index % 251));
    body = {'id': 'f2'};
    expect(await http_.sendTaskFile('abc', 't1', MediaFile(path: file.path, kind: 'image', mime: 'image/jpeg')), 'f2');
    expect(
      [requests.last.method, requests.last.url.toString(), requests.last.headers['Content-Type'], requests.last.bodyBytes.length],
      ['PUT', 'https://api.exemplo/tasks/t1/files?kind=photo', 'image/jpeg', 3000],
    );
    // Tipo que a tarefa não aceita nem sai do celular.
    final before = requests.length;
    await expectLater(http_.sendTaskFile('abc', 't1', MediaFile(path: file.path, kind: 'video', mime: 'video/3gpp')), throwsA(AppFailure.taskFileInvalid));
    expect(requests.length, before);
    expect([taskFileLimit('photo'), taskFileLimit('audio'), taskFileLimit('video')], [10 * 1024 * 1024, 20 * 1024 * 1024, 100 * 1024 * 1024]);

    final attachment = http_.taskAttachment('abc', fileId: 'f2', kind: 'photo');
    expect([attachment.uri.toString(), attachment.headers, attachment.kind], ['https://api.exemplo/tasks/files/f2', {'Authorization': 'Bearer abc'}, 'image']);
  });

  testWidgets('ranking da equipe: posições, a própria linha destacada e troca de mês', (tester) async {
    api.rankingData = {
      'month': '2026-12', 'detailed': false, 'me': 'user-2', 'unrated': 0, 'branches': [],
      'rows': [
        {'user_id': 'user-1', 'name': 'Ana', 'done': 3, 'points': 42.5},
        {'user_id': 'user-2', 'name': 'Bruno', 'done': 1, 'points': 8},
      ],
    };
    await enter(tester);
    await tester.tap(find.byKey(const Key('tasks-ranking')));
    await tester.pumpAndSettle();
    expect(find.text('dezembro de 2026'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('ranking-row-1')), matching: find.text('Ana')), findsOneWidget);
    expect(find.text('42,5 pts'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('ranking-row-2')), matching: find.text('Bruno (você)')), findsOneWidget);
    expect(find.text('1 tarefa finalizada'), findsOneWidget);
    // Não há mês seguinte ao atual; o anterior carrega e libera a volta.
    expect(tester.widget<IconButton>(find.byKey(const Key('ranking-next'))).onPressed, isNull);
    api.rankingData = {...api.rankingData, 'rows': []};
    await tester.tap(find.byKey(const Key('ranking-previous')));
    await tester.pumpAndSettle();
    expect(api.rankingMonths, [null, '2026-11']);
    expect(find.text('novembro de 2026'), findsOneWidget);
    expect(find.byKey(const Key('ranking-empty')), findsOneWidget);
    expect(tester.widget<IconButton>(find.byKey(const Key('ranking-next'))).onPressed, isNotNull);
    expect(shiftTaskMonth('2026-01', -1), '2025-12');
  });
}

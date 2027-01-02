import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'counting.dart';
import 'detector.dart';
import 'device.dart';
import 'errors.dart';
import 'updater.dart';

const _brand = Color(0xFFC8401F);

class CounterApp extends StatelessWidget {
  const CounterApp({super.key, required this.device, required this.openDetector, this.updater, this.version = ''});

  final Device device;
  final Future<PeopleDetector> Function() openDetector;
  final AppUpdater? updater;
  final String version;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Suri Contador',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: _brand, brightness: Brightness.dark),
    ),
    home: CounterScreen(device: device, openDetector: openDetector, updater: updater, version: version),
  );
}

/// Teste da contagem na porta: a imagem, a linha e os números. Nada sai do celular.
class CounterScreen extends StatefulWidget {
  const CounterScreen({super.key, required this.device, required this.openDetector, this.updater, this.version = ''});

  final Device device;
  final Future<PeopleDetector> Function() openDetector;
  final AppUpdater? updater;
  final String version;

  @override
  State<CounterScreen> createState() => _CounterScreenState();
}

class _CounterScreenState extends State<CounterScreen> {
  /// Descanso entre um quadro e outro: analisar sem parar esquenta o celular.
  static const _pace = Duration(milliseconds: 100);
  static const _retry = Duration(seconds: 3);

  final _clock = Stopwatch()..start();
  var _counter = PeopleCounter(DoorLine.standard);
  PeopleDetector? _detector;
  int _entered = 0;
  int _left = 0;
  DateTime _since = DateTime.now();
  bool _editing = false;
  bool _loaded = false;
  CounterError? _error;
  ui.Image? _image;
  Frame? _frame;
  List<PersonBox> _people = const [];
  double _rate = 0;

  /// O celular fica dias ligado na parede: procura a versão nova ao abrir e de tempos em tempos.
  static const _updateEvery = Duration(hours: 3);
  Timer? _updateTimer;
  bool _fetching = false;
  ReadyUpdate? _update;
  bool _updateFailed = false;

  Future<void> _checkUpdate() async {
    if (_fetching) return;
    _fetching = true;
    try {
      final ready = await widget.updater!.fetch();
      if (ready != null && mounted) setState(() => _update = ready);
    } finally {
      _fetching = false;
    }
  }

  Future<void> _install(ReadyUpdate update) async {
    setState(() => _updateFailed = false);
    try {
      await widget.updater!.install(update);
    } catch (_) {
      if (mounted) setState(() => _updateFailed = true);
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_run());
    if (widget.updater != null) {
      unawaited(_checkUpdate());
      _updateTimer = Timer.periodic(_updateEvery, (_) => unawaited(_checkUpdate()));
    }
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    _image?.dispose();
    unawaited(_detector?.close());
    super.dispose();
  }

  Future<void> _run() async {
    await _restore();
    while (mounted) {
      final started = _clock.elapsed;
      try {
        await _step();
      } on PlatformException catch (error) {
        // "replaced": outro pedido de quadro tomou o lugar deste.
        if (error.code != 'replaced') {
          await _fail(const {'camera', 'permission'}.contains(error.code) ? CounterError.camera : CounterError.model);
        }
      } catch (_) {
        await _fail(CounterError.model);
      }
      final spent = _clock.elapsed - started;
      await Future<void>.delayed(spent < _pace ? _pace - spent : Duration.zero);
    }
  }

  Future<void> _restore() async {
    try {
      final saved = await widget.device.load();
      if (saved != null) {
        final data = jsonDecode(saved) as Map<String, dynamic>;
        _counter = PeopleCounter(DoorLine.fromJson(data));
        _entered = data['entered'] as int;
        _left = data['left'] as int;
        _since = DateTime.parse(data['since'] as String);
      }
    } catch (_) {
      // Guardado de outro jeito: começa do zero, com a linha no meio.
    }
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _step() async {
    final detector = _detector ??= await widget.openDetector();
    final frame = await widget.device.nextFrame();
    final now = _clock.elapsed;
    final people = await detector.detect(frame);
    final image = await _toImage(frame);
    if (!mounted) {
      image.dispose();
      return;
    }
    // Com a linha sendo ajustada, nada é contado.
    final crossings = _editing ? const <Crossing>[] : _counter.update(people, frame, now);
    final old = _image;
    setState(() {
      _error = null;
      _image = image;
      _frame = frame;
      _people = people;
      final seconds = (_clock.elapsed - _lastFrame).inMilliseconds / 1000;
      _rate = seconds <= 0 || _rate == 0 ? 1 / max(seconds, 0.1) : _rate * 0.9 + 0.1 / seconds;
      _lastFrame = _clock.elapsed;
      for (final crossing in crossings) {
        crossing == Crossing.entered ? _entered += 1 : _left += 1;
      }
    });
    old?.dispose();
    if (crossings.isNotEmpty) await _save();
  }

  Duration _lastFrame = Duration.zero;

  Future<ui.Image> _toImage(Frame frame) {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(frame.rgba, frame.width, frame.height, ui.PixelFormat.rgba8888, done.complete);
    return done.future;
  }

  Future<void> _fail(CounterError error) async {
    if (!mounted) return;
    setState(() => _error = error);
    await Future<void>.delayed(_retry);
  }

  Future<void> _save() =>
      widget.device.save(jsonEncode({..._counter.line.toJson(), 'entered': _entered, 'left': _left, 'since': _since.toIso8601String()}));

  void _changeLine(DoorLine line) => setState(() => _counter.changeLine(line));

  Future<void> _clear() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Começar uma contagem nova?'),
        content: Text('Os números de agora ($_entered entraram, $_left saíram) são apagados. Anote antes, se precisar deles.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Começar do zero')),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    setState(() {
      _entered = 0;
      _left = 0;
      _since = DateTime.now();
      _counter.reset();
    });
    await _save();
  }

  void _toggleEditing() {
    setState(() {
      _editing = !_editing;
      _counter.reset();
    });
    if (!_editing) unawaited(_save());
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: OrientationBuilder(
        builder: (context, orientation) => Flex(
          direction: orientation == Orientation.portrait ? Axis.vertical : Axis.horizontal,
          children: [
            Expanded(child: Center(child: _picture(context))),
            SizedBox(
              width: orientation == Orientation.portrait ? double.infinity : 300,
              child: SingleChildScrollView(padding: const EdgeInsets.all(16), child: _panel(context)),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _picture(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text('${error.message}\n${error.action}\n\nCódigo ${error.code}', textAlign: TextAlign.center),
      );
    }
    final image = _image;
    final frame = _frame;
    if (image == null || frame == null) return const Text('Abrindo a câmera...');
    return AspectRatio(
      aspectRatio: frame.width / frame.height,
      child: LayoutBuilder(
        builder: (context, constraints) => GestureDetector(
          onPanStart: _editing ? (details) => _grab(details.localPosition, constraints.biggest) : null,
          onPanUpdate: _editing ? (details) => _drag(details.localPosition, constraints.biggest) : null,
          child: CustomPaint(size: constraints.biggest, painter: _PicturePainter(image, frame, _people, _counter.line, _editing)),
        ),
      ),
    );
  }

  bool _movingA = true;

  void _grab(Offset at, Size size) {
    final line = _counter.line;
    double away(Point<double> end) => (Offset(end.x * size.width, end.y * size.height) - at).distance;
    _movingA = away(line.a) <= away(line.b);
  }

  void _drag(Offset at, Size size) {
    final line = _counter.line;
    final to = Point((at.dx / size.width).clamp(0.0, 1.0), (at.dy / size.height).clamp(0.0, 1.0));
    // Pontas juntas não formam uma linha.
    if (to.distanceTo(_movingA ? line.b : line.a) < 0.15) return;
    _changeLine(_movingA ? DoorLine(to, line.b, insideLeft: line.insideLeft) : DoorLine(line.a, to, insideLeft: line.insideLeft));
  }

  Widget _panel(BuildContext context) {
    final small = Theme.of(context).textTheme.bodyMedium;
    String two(int value) => value.toString().padLeft(2, '0');
    if (_editing) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Arraste as duas pontas até a linha atravessar a passagem da porta, na altura do meio do corpo das pessoas. '
            'O lado escrito DENTRO é o da loja.',
            style: small,
          ),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: () => _changeLine(_counter.line.flipped()), child: const Text('Trocar o lado de dentro')),
          const SizedBox(height: 8),
          FilledButton(onPressed: _toggleEditing, child: const Text('Pronto, contar')),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_update case final update?) _updateNotice(update),
        Row(
          children: [
            Expanded(child: _number(context, 'Entraram', _entered, const ValueKey('entered'))),
            Expanded(child: _number(context, 'Saíram', _left, const ValueKey('left'))),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'Desde ${two(_since.day)}/${two(_since.month)} às ${two(_since.hour)}:${two(_since.minute)} · '
          '${_people.length == 1 ? '1 pessoa' : '${_people.length} pessoas'} na imagem · ${_rate.toStringAsFixed(1).replaceAll('.', ',')} quadros por segundo',
          textAlign: TextAlign.center,
          style: small,
        ),
        if (_image != null && _rate < 4 && _clock.elapsed > const Duration(seconds: 15))
          Text('⚠ Este celular está lento para contar: quem passa depressa pode não ser visto.', textAlign: TextAlign.center, style: small),
        const SizedBox(height: 12),
        OutlinedButton(onPressed: _loaded ? _toggleEditing : null, child: const Text('Ajustar a linha')),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: _loaded ? _clear : null, child: const Text('Começar contagem nova')),
        const SizedBox(height: 8),
        Text(
          'A imagem não é gravada nem sai deste celular.${widget.version.isEmpty ? '' : ' Versão ${widget.version}.'}',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  Widget _updateNotice(ReadyUpdate update) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Versão ${update.version} pronta para instalar', style: Theme.of(context).textTheme.titleMedium),
          const Text('A linha e os números continuam. A contagem para só durante a instalação.'),
          if (_updateFailed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '${CounterError.updateInstall.message} ${CounterError.updateInstall.action} (${CounterError.updateInstall.code})',
              ),
            ),
          const SizedBox(height: 8),
          FilledButton(onPressed: () => _install(update), child: const Text('Instalar agora')),
        ],
      ),
    ),
  );

  Widget _number(BuildContext context, String label, int value, Key key) => Column(
    children: [
      Text(
        '$value',
        key: key,
        style: Theme.of(context).textTheme.displayMedium?.copyWith(fontWeight: FontWeight.w600),
      ),
      Text(label),
    ],
  );
}

class _PicturePainter extends CustomPainter {
  _PicturePainter(this.image, this.frame, this.people, this.line, this.editing);

  final ui.Image image;
  final Frame frame;
  final List<PersonBox> people;
  final DoorLine line;
  final bool editing;

  @override
  void paint(Canvas canvas, Size size) {
    paintImage(canvas: canvas, rect: Offset.zero & size, image: image, fit: BoxFit.fill);
    final scale = size.width / frame.width;
    final box = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = Colors.white;
    for (final person in people) {
      canvas.drawRect(Rect.fromLTRB(person.left * scale, person.top * scale, person.right * scale, person.bottom * scale), box);
      canvas.drawCircle(Offset(person.center.x * scale, person.center.y * scale), 4, Paint()..color = Colors.white);
    }
    final a = Offset(line.a.x * size.width, line.a.y * size.height);
    final b = Offset(line.b.x * size.width, line.b.y * size.height);
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = Colors.black
        ..strokeWidth = 7,
    );
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = _brand
        ..strokeWidth = 4,
    );
    if (editing) {
      for (final end in [a, b]) {
        canvas.drawCircle(end, 16, Paint()..color = Colors.white);
        canvas.drawCircle(end, 12, Paint()..color = _brand);
      }
    }
    // Para o lado de dentro: à direita de quem vai de a para b, ou à esquerda.
    final along = (b - a) / max((b - a).distance, 1);
    final inside = line.insideLeft ? Offset(along.dy, -along.dx) : Offset(-along.dy, along.dx);
    final middle = (a + b) / 2;
    _label(canvas, size, 'DENTRO', middle + inside * 30);
    _label(canvas, size, 'FORA', middle - inside * 30);
  }

  void _label(Canvas canvas, Size size, String text, Offset center) {
    final painter = TextPainter(
      text: TextSpan(
        text: ' $text ',
        style: const TextStyle(color: Colors.white, backgroundColor: Colors.black87, fontSize: 15, fontWeight: FontWeight.w600),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final at = center - Offset(painter.width / 2, painter.height / 2);
    painter.paint(
      canvas,
      Offset(
        at.dx.clamp(0, max(0, size.width - painter.width)).toDouble(),
        at.dy.clamp(0, max(0, size.height - painter.height)).toDouble(),
      ),
    );
    painter.dispose();
  }

  @override
  bool shouldRepaint(_PicturePainter old) =>
      image != old.image || line != old.line || editing != old.editing || !listEquals(people, old.people);
}

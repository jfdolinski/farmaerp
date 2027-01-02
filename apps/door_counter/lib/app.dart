import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'counting.dart';
import 'detector.dart';
import 'device.dart';
import 'errors.dart';
import 'pose.dart';
import 'station.dart';
import 'updater.dart';

class CounterApp extends StatelessWidget {
  const CounterApp({super.key, required this.device, required this.openDetector, required this.openPose, this.updater, this.version = ''});

  final Device device;
  final Future<PeopleDetector> Function() openDetector;
  final Future<PoseReader> Function() openPose;
  final AppUpdater? updater;
  final String version;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Suri Contador',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: Brightness.dark),
    ),
    home: CounterScreen(device: device, openDetector: openDetector, openPose: openPose, updater: updater, version: version),
  );
}

/// A imagem com as marcas e os números da função deste celular. A imagem não sai do aparelho.
class CounterScreen extends StatefulWidget {
  const CounterScreen({
    super.key,
    required this.device,
    required this.openDetector,
    required this.openPose,
    this.updater,
    this.version = '',
  });

  final Device device;
  final Future<PeopleDetector> Function() openDetector;
  final Future<PoseReader> Function() openPose;
  final AppUpdater? updater;
  final String version;

  @override
  State<CounterScreen> createState() => _CounterScreenState();
}

class _CounterScreenState extends State<CounterScreen> {
  /// Sem ninguém na imagem há um tempo, analisa menos: gasta menos bateria e esquenta menos.
  static const _idlePace = Duration(milliseconds: 330);
  static const _idleAfter = Duration(seconds: 10);
  Duration _seenAt = Duration.zero;

  Duration get _pace {
    final pace = _station?.pace ?? _idlePace;
    return pace < _idlePace && _clock.elapsed - _seenAt > _idleAfter ? _idlePace : pace;
  }

  /// Tempo médio para analisar um quadro.
  Duration _work = Duration.zero;
  bool get _slow => _station != null && _work > _station!.pace * 2;

  /// Tela apagada: preta e com o brilho no mínimo, contando por trás. O Android não deixa usar a câmera
  /// com a tela desligada de verdade.
  static const _darkAfter = Duration(minutes: 1);
  bool _dark = false;
  Timer? _darkTimer;

  void _touched() {
    _darkTimer?.cancel();
    _darkTimer = Timer(_darkAfter, () => _setDark(true));
    if (_dark) _setDark(false);
  }

  void _setDark(bool value) {
    if (!mounted || value == _dark) return;
    // Só quando está contando: ajuste, calibrador, erro e escolha da função ficam na tela.
    if (value && (_editing || _error != null || !(_station?.counts ?? false))) return;
    setState(() => _dark = value);
    unawaited(widget.device.dim(value).catchError((_) {}));
  }

  static const _retry = Duration(seconds: 3);

  final _clock = Stopwatch()..start();
  late final _stations = allStations(widget.openPose);

  /// Função escolhida; null: ainda não escolheu.
  Station? _station;
  Map<String, dynamic> _saved = {};
  PeopleDetector? _detector;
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
    _touched();
    if (widget.updater != null) {
      unawaited(_checkUpdate());
      _updateTimer = Timer.periodic(_updateEvery, (_) => unawaited(_checkUpdate()));
    }
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    _darkTimer?.cancel();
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
      final text = await widget.device.load();
      if (text != null) {
        var data = jsonDecode(text) as Map<String, dynamic>;
        // Versão que só contava na porta: os números e a linha continuam.
        if (data.containsKey('line')) data = {'station': 'door', 'door': data};
        _saved = data;
        final id = data['station'];
        for (final station in _stations) {
          if (station.id == id) _use(station);
        }
      }
    } catch (_) {
      // Guardado de outro jeito: começa do zero, pela escolha da função.
      _saved = {};
      _station = null;
    }
    if (mounted) setState(() => _loaded = true);
  }

  /// Passa a fazer esta função, com o que ela tinha guardado.
  void _use(Station station) {
    final data = _saved[station.id];
    if (data is Map<String, dynamic>) {
      try {
        station.restore(data);
        _since = DateTime.parse(data['since'] as String);
        station.front = data['front'] == true;
      } catch (_) {
        station.clear();
        _since = DateTime.now();
      }
    } else {
      _since = DateTime.now();
    }
    _station = station;
  }

  Future<void> _choose(Station station) async {
    setState(() {
      _use(station);
      _editing = false;
    });
    await _save();
  }

  Future<void> _step() async {
    if (!_loaded) return;
    final detector = _detector ??= await widget.openDetector();
    final frame = await widget.device.nextFrame(front: _station?.front ?? false);
    final now = _clock.elapsed;
    final people = await detector.detect(frame);
    final station = _station;
    await station?.analyze(frame, people);
    if (people.isNotEmpty) _seenAt = now;
    // Com a tela apagada, a imagem nem é montada.
    final image = _dark ? null : await _toImage(frame);
    if (!mounted) {
      image?.dispose();
      return;
    }
    // Com as marcas sendo ajustadas, nada é contado.
    final changed = !_editing && station == _station && (station?.observe(people, frame, now, DateTime.now()) ?? false);
    final spent = _clock.elapsed - now;
    _work = _work == Duration.zero ? spent : _work * 0.9 + spent * 0.1;
    if (image == null) {
      _lastFrame = _clock.elapsed;
      if (changed) await _save();
      return;
    }
    final old = _image;
    setState(() {
      _error = null;
      _image = image;
      _frame = frame;
      _people = people;
      final seconds = (_clock.elapsed - _lastFrame).inMilliseconds / 1000;
      _rate = seconds <= 0 || _rate == 0 ? 1 / max(seconds, 0.1) : _rate * 0.9 + 0.1 / seconds;
      _lastFrame = _clock.elapsed;
    });
    old?.dispose();
    if (changed) await _save();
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
    _setDark(false);
    await Future<void>.delayed(_retry);
  }

  Future<void> _save() async {
    final station = _station;
    if (station == null) return;
    _saved = {
      ..._saved,
      'station': station.id,
      station.id: {...station.toJson(), 'since': _since.toIso8601String(), 'front': station.front},
    };
    await widget.device.save(jsonEncode(_saved));
  }

  Future<void> _clear() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Começar uma contagem nova?'),
        content: Text('Os números de agora (${_station?.summary}) são apagados. Anote antes, se precisar deles.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Começar do zero')),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    setState(() {
      _since = DateTime.now();
      _station?.clear();
    });
    await _save();
  }

  void _toggleEditing() {
    setState(() {
      _editing = !_editing;
      _station?.restart();
    });
    if (!_editing) unawaited(_save());
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: _dark ? null : (_) => _touched(),
    child: _dark ? _darkScreen() : _normalScreen(),
  );

  Widget _darkScreen() => GestureDetector(
    onTap: _touched,
    child: const ColoredBox(
      color: Colors.black,
      child: Center(
        child: Text(
          'Contando. Toque para ver.',
          style: TextStyle(color: Color(0xFF555555), fontSize: 14, decoration: TextDecoration.none),
        ),
      ),
    ),
  );

  Widget _normalScreen() => Scaffold(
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
          child: CustomPaint(size: constraints.biggest, painter: _PicturePainter(image, frame, _people, _station, _editing)),
        ),
      ),
    );
  }

  int _handle = 0;

  void _grab(Offset at, Size size) {
    var nearest = double.infinity;
    for (final (i, point) in (_station?.handles ?? const <Point<double>>[]).indexed) {
      final away = (Offset(point.x * size.width, point.y * size.height) - at).distance;
      if (away >= nearest) continue;
      nearest = away;
      _handle = i;
    }
  }

  void _drag(Offset at, Size size) {
    final to = Point((at.dx / size.width).clamp(0.0, 1.0), (at.dy / size.height).clamp(0.0, 1.0));
    setState(() => _station?.moveHandle(_handle, to));
  }

  Widget _panel(BuildContext context) {
    final small = Theme.of(context).textTheme.bodyMedium;
    String two(int value) => value.toString().padLeft(2, '0');
    final station = _station;
    if (station == null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Onde este celular vai ficar?', textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          for (final option in _stations)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: FilledButton(onPressed: _loaded ? () => _choose(option) : null, child: Text(option.title)),
            ),
        ],
      );
    }
    if (!station.counts) {
      return station.panel(
        context,
        StationActions(
          save: () {
            setState(() {});
            unawaited(_save());
          },
          leave: () => setState(() => _station = null),
        ),
      );
    }
    if (_editing) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...station.settings(context, () => setState(() {})),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: () => setState(() => station.front = !station.front),
            child: Text(station.front ? 'Usar a câmera de trás' : 'Usar a câmera da frente'),
          ),
          const SizedBox(height: 8),
          FilledButton(onPressed: _toggleEditing, child: const Text('Pronto, contar')),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: () {
              _toggleEditing();
              setState(() => _station = null);
            },
            child: Text('Este celular não fica mais aqui (${station.title})'),
          ),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_update case final update?) _updateNotice(update),
        Text(station.title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
        station.numbers(context),
        const SizedBox(height: 8),
        Text(
          'Desde ${two(_since.day)}/${two(_since.month)} às ${two(_since.hour)}:${two(_since.minute)} · '
          '${_people.length == 1 ? '1 pessoa' : '${_people.length} pessoas'} na imagem · ${_rate.toStringAsFixed(1).replaceAll('.', ',')} quadros por segundo',
          textAlign: TextAlign.center,
          style: small,
        ),
        if (_slow && _clock.elapsed > const Duration(seconds: 15))
          Text('⚠ Este celular está lento para contar: quem passa depressa pode não ser visto.', textAlign: TextAlign.center, style: small),
        const SizedBox(height: 12),
        OutlinedButton(onPressed: () => _setDark(true), child: const Text('Apagar a tela (continua contando)')),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: _loaded ? _toggleEditing : null, child: Text(station.adjustLabel)),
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
}

class _PicturePainter extends CustomPainter {
  _PicturePainter(this.image, this.frame, this.people, this.station, this.editing);

  final ui.Image image;
  final Frame frame;
  final List<PersonBox> people;
  final Station? station;
  final bool editing;

  @override
  void paint(Canvas canvas, Size size) {
    paintImage(canvas: canvas, rect: Offset.zero & size, image: image, fit: BoxFit.fill);
    final station = this.station;
    if (station == null) return;
    station.paint(canvas, size, frame, people, editing: editing);
    if (!editing) return;
    for (final point in station.handles) {
      final at = Offset(point.x * size.width, point.y * size.height);
      canvas
        ..drawCircle(at, 16, Paint()..color = Colors.white)
        ..drawCircle(at, 12, Paint()..color = brand);
    }
  }

  /// A função guarda as próprias marcas e elas mudam no lugar: redesenha a cada mudança da tela.
  @override
  bool shouldRepaint(_PicturePainter old) => true;
}

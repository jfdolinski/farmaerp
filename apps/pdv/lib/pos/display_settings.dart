import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../local/local_database.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import '../ui/pdv_theme.dart';

/// Tipo do terminal, com o nome, o ícone e o tom da cor base: orçamento claro, caixa médio e
/// autoatendimento forte. Assim a loja reconhece cada terminal de longe, e não só pela cor.
enum TerminalKind {
  quote('quote', 'Orçamento', Icons.assignment_outlined, 600),
  cashier('cashier', 'Caixa', Icons.point_of_sale, 600),
  selfService('self_service', 'Autoatendimento', Icons.person_outline, 600);

  const TerminalKind(this.code, this.label, this.icon, this.shade);

  final String code;
  final String label;
  final IconData icon;

  /// Tom dentro da cor base: o mesmo (600) em todos, para o orçamento e o autoatendimento ficarem
  /// com a cor da aplicação; o tipo aparece pelo nome na faixa do alto.
  final int shade;

  static TerminalKind of(String profile) => values.firstWhere((kind) => kind.code == profile, orElse: () => cashier);
}

/// Aparência do PDV: tamanho, tipo e peso da fonte e a cor base. Parâmetro de cada terminal,
/// guardado no banco local e aplicado na hora em todas as telas.
class DisplaySettings extends ChangeNotifier {
  DisplaySettings(this.database) {
    final scale = double.tryParse(database.setting(scaleKey) ?? '');
    _scale = scale != null && scales.contains(scale) ? scale : 1.0;
    final family = database.setting(familyKey);
    _family = families.containsKey(family) ? family! : '';
    _bold = database.setting(boldKey) == 'true';
    _color = colorOf(database);
  }

  static const scaleKey = 'font_scale';
  static const familyKey = 'font_family';
  static const boldKey = 'font_bold';
  static const colorKey = 'base_color';

  /// Tamanhos oferecidos (1,0 é o padrão).
  static const scales = [0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.6];

  /// Fontes do sistema. Vazio é a padrão do PDV; se a fonte faltar na máquina, cai na padrão.
  static const families = {
    '': 'Padrão',
    'Segoe UI': 'Segoe UI',
    'Arial': 'Arial',
    'Verdana': 'Verdana',
    'Tahoma': 'Tahoma',
    'Consolas': 'Consolas (largura fixa)',
  };

  /// Fonte usada de verdade. A padrão do Windows (Segoe UI) não existe no Android: lá entra a Selawik,
  /// que tem as mesmas medidas; a Consolas vira a de largura fixa do aparelho.
  static String? fontFor(String family) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      if (family.isEmpty || family == 'Segoe UI') return 'Selawik';
      if (family == 'Consolas') return 'monospace';
    }
    return family.isEmpty ? null : family;
  }

  /// Cores prontas (atalhos). Além delas vale qualquer cor em hexadecimal (#RRGGBB).
  static const colors = <String, (String, MaterialColor)>{
    'blue': ('Azul', Colors.blue),
    'green': ('Verde', Colors.green),
    'teal': ('Verde-água', Colors.teal),
    'purple': ('Roxo', Colors.deepPurple),
    'red': ('Vermelho', Colors.red),
    'orange': ('Laranja', Colors.orange),
    'grey': ('Cinza', Colors.blueGrey),
  };

  /// Cor base guardada no terminal (azul se nada foi escolhido ou se o valor não vale).
  static String colorOf(LocalDatabase database) => normalizeColor(database.setting(colorKey)) ?? 'blue';

  /// Valor que se guarda: o nome de uma cor pronta ou o hexadecimal em maiúsculas com # (aceita
  /// sem o # e em minúsculas). Null quando não é cor.
  static String? normalizeColor(String? value) {
    if (value == null) return null;
    if (colors.containsKey(value)) return value;
    final hex = value.trim().toUpperCase().replaceFirst('#', '');
    return RegExp(r'^[0-9A-F]{6}$').hasMatch(hex) ? '#$hex' : null;
  }

  /// Hexadecimal (#RRGGBB) de uma cor.
  static String hexOf(Color color) => '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  /// Tom do tipo de terminal: o da cor pronta ou a própria cor escolhida em hexadecimal.
  static Color toneOf(String color, TerminalKind kind) {
    final preset = colors[color];
    if (preset != null) return preset.$2[kind.shade]!;
    final hex = normalizeColor(color);
    if (hex != null) return Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));
    return colors['blue']!.$2[kind.shade]!;
  }

  /// Texto legível sobre o tom (preto no claro, branco no forte).
  static Color onTone(Color tone) =>
      ThemeData.estimateBrightnessForColor(tone) == Brightness.dark ? Colors.white : Colors.black87;

  final LocalDatabase database;
  late double _scale;
  late String _family;
  late bool _bold;
  late String _color;

  double get scale => _scale;
  String get family => _family;
  bool get bold => _bold;
  String get color => _color;

  void update({double? scale, String? family, bool? bold, String? color}) {
    if (scale != null && scales.contains(scale)) {
      _scale = scale;
      database.setSetting(scaleKey, scale.toString());
    }
    if (family != null && families.containsKey(family)) {
      _family = family;
      database.setSetting(familyKey, family.isEmpty ? null : family);
    }
    if (bold != null) {
      _bold = bold;
      database.setSetting(boldKey, bold ? 'true' : null);
    }
    final normalized = normalizeColor(color);
    if (normalized != null) {
      _color = normalized;
      database.setSetting(colorKey, normalized);
    }
    notifyListeners();
  }

  /// Tema com a fonte e a cor escolhidas, no tom do tipo do terminal.
  ThemeData theme([TerminalKind? kind]) =>
      themeFor(color: _color, kind: kind ?? TerminalKind.of(database.terminalProfile), family: _family, bold: _bold);

  /// Pinta um tema pronto com o tom do tipo do terminal (a tela do caixa usa o tipo que veio da central).
  static ThemeData tinted(ThemeData base, String color, TerminalKind kind) {
    final tone = toneOf(color, kind);
    final scheme = ColorScheme.fromSeed(seedColor: tone);
    return pdvDecorate(
      base.copyWith(
        colorScheme: scheme,
        appBarTheme: AppBarTheme(backgroundColor: tone, foregroundColor: onTone(tone)),
        cardTheme: cardThemeFor(scheme),
      ),
      tone,
    );
  }

  /// Cards com sombra forte e contorno leve: cada setor da tela se destaca do fundo.
  static CardThemeData cardThemeFor(ColorScheme scheme) => CardThemeData(
    elevation: 6,
    shadowColor: Colors.black.withValues(alpha: 0.45),
    surfaceTintColor: Colors.transparent,
    color: PdvColors.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(PdvShape.panel),
      side: const BorderSide(color: PdvColors.line),
    ),
  );

  /// Tema de um tipo de terminal: a cor base no tom dele, na barra do topo e nos destaques.
  static ThemeData themeFor({required String color, required TerminalKind kind, String family = '', bool bold = false}) {
    final tone = toneOf(color, kind);
    final scheme = ColorScheme.fromSeed(seedColor: tone);
    final base = ThemeData(
      fontFamily: fontFor(family),
      // Medidas do Windows em todo aparelho: sozinho, o Flutter deixaria botões, listas e campos mais
      // altos no Android, e as telas perderiam o arranjo.
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      splashFactory: InkRipple.splashFactory,
      colorScheme: scheme,
      appBarTheme: AppBarTheme(backgroundColor: tone, foregroundColor: onTone(tone)),
      cardTheme: cardThemeFor(scheme),
    );
    if (!bold) return pdvDecorate(base, tone);
    TextStyle? heavy(TextStyle? style) => style?.copyWith(fontWeight: FontWeight.bold);
    final text = base.textTheme;
    return pdvDecorate(base.copyWith(
      textTheme: text.copyWith(
        displayLarge: heavy(text.displayLarge),
        displayMedium: heavy(text.displayMedium),
        displaySmall: heavy(text.displaySmall),
        headlineLarge: heavy(text.headlineLarge),
        headlineMedium: heavy(text.headlineMedium),
        headlineSmall: heavy(text.headlineSmall),
        titleLarge: heavy(text.titleLarge),
        titleMedium: heavy(text.titleMedium),
        titleSmall: heavy(text.titleSmall),
        bodyLarge: heavy(text.bodyLarge),
        bodyMedium: heavy(text.bodyMedium),
        bodySmall: heavy(text.bodySmall),
        labelLarge: heavy(text.labelLarge),
        labelMedium: heavy(text.labelMedium),
        labelSmall: heavy(text.labelSmall),
      ),
    ), tone);
  }

  /// Aplica o tamanho escolhido sobre o tamanho do sistema.
  Widget apply(BuildContext context, Widget child) {
    final media = MediaQuery.of(context);
    // No Android a letra grande do aparelho quebraria as telas: vale só o tamanho escolhido no PDV.
    final system = defaultTargetPlatform == TargetPlatform.android ? 1.0 : media.textScaler.scale(1);
    return MediaQuery(
      data: media.copyWith(textScaler: TextScaler.linear(system * _scale)),
      child: child,
    );
  }
}

/// Janela da aparência do terminal: fonte (tamanho, tipo e negrito) e cor base, com uma prévia
/// dos três tons.
Future<void> showDisplaySettings(BuildContext context, DisplaySettings settings) {
  return showDialog<void>(
    context: context,
    routeSettings: const RouteSettings(name: 'aparencia'),
    builder: (context) => ListenableBuilder(
      listenable: settings,
      builder: (context, _) => PdvWindow(
      size: PdvWindowSize.compact,
        key: const Key('display-settings'),
        title: 'Aparência do PDV',
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<double>(
                key: const Key('font-scale'),
                initialValue: settings.scale,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Tamanho'),
                items: [
                  for (final scale in DisplaySettings.scales)
                    DropdownMenuItem(value: scale, child: Text('${(scale * 100).round()}%${scale == 1.0 ? ' (padrão)' : ''}')),
                ],
                onChanged: (value) => settings.update(scale: value),
              ),
              DropdownButtonFormField<String>(
                key: const Key('font-family'),
                initialValue: settings.family,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Fonte'),
                items: [
                  for (final entry in DisplaySettings.families.entries)
                    DropdownMenuItem(value: entry.key, child: Text(entry.value)),
                ],
                onChanged: (value) => settings.update(family: value),
              ),
              SwitchListTile(
                key: const Key('font-bold'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Negrito'),
                value: settings.bold,
                onChanged: (value) => settings.update(bold: value),
              ),
              const SizedBox(height: 8),
              BaseColorPicker(settings: settings),
              const SizedBox(height: 12),
              // Uma cor só para todos os terminais (orçamento, caixa e autoatendimento).
              for (final kind in [TerminalKind.cashier])
                Container(
                  key: const Key('tone-preview'),
                  margin: const EdgeInsets.only(bottom: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  color: DisplaySettings.toneOf(settings.color, kind),
                  child: Row(
                    children: [
                      Icon(kind.icon, color: DisplaySettings.onTone(DisplaySettings.toneOf(settings.color, kind))),
                      const SizedBox(width: 8),
                      Text(
                        'Barra do PDV',
                        style: TextStyle(color: DisplaySettings.onTone(DisplaySettings.toneOf(settings.color, kind))),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              const Text('Prévia: Dipirona Sódica 500 mg · R\$ 12,90', key: Key('font-preview')),
              const SizedBox(height: 8),
              const Text('Vale só para este terminal e fica guardado nele.'),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar'))],
      ),
    ),
  );
}

/// Cor base: as cores prontas como atalho e qualquer outra pelos controles de matiz, saturação e
/// brilho ou digitando o hexadecimal (#RRGGBB). Muda na hora em todas as telas.
class BaseColorPicker extends StatefulWidget {
  const BaseColorPicker({super.key, required this.settings});

  final DisplaySettings settings;

  @override
  State<BaseColorPicker> createState() => _BaseColorPickerState();
}

class _BaseColorPickerState extends State<BaseColorPicker> {
  late final TextEditingController _hex;
  String? _error;

  Color get _current => DisplaySettings.toneOf(widget.settings.color, TerminalKind.cashier);

  @override
  void initState() {
    super.initState();
    _hex = TextEditingController(text: DisplaySettings.hexOf(_current));
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _choose(String color) {
    widget.settings.update(color: color);
    setState(() {
      _error = null;
      _hex.text = DisplaySettings.hexOf(_current);
    });
  }

  void _typed(String text) {
    // Só hexadecimal aqui: o nome de uma cor pronta não vale no campo.
    final hex = DisplaySettings.normalizeColor(text);
    if (hex == null || !hex.startsWith('#')) {
      setState(() => _error = 'Use 6 dígitos de 0 a 9 e A a F, como #1E88E5.');
      return;
    }
    widget.settings.update(color: hex);
    setState(() => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final hsv = HSVColor.fromColor(_current);
    Widget slider(String label, String keyName, double value, double max, HSVColor Function(double) apply) => Row(
      children: [
        SizedBox(width: 90, child: Text(label)),
        Expanded(
          child: Slider(
            key: Key(keyName),
            value: value.clamp(0, max),
            max: max,
            onChanged: (next) => _choose(DisplaySettings.hexOf(apply(next).toColor())),
          ),
        ),
      ],
    );
    return Column(
      key: const Key('base-color'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Cor base'),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final entry in DisplaySettings.colors.entries)
              Tooltip(
                message: entry.value.$1,
                child: InkWell(
                  key: Key('base-color-${entry.key}'),
                  customBorder: const CircleBorder(),
                  onTap: () => _choose(entry.key),
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: entry.value.$2[600],
                      shape: BoxShape.circle,
                      boxShadow: PdvShape.shadow,
                      border: Border.all(color: widget.settings.color == entry.key ? PdvColors.ink : Colors.transparent, width: 3),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        slider('Matiz', 'base-color-hue', hsv.hue, 360, (value) => hsv.withHue(value)),
        slider('Saturação', 'base-color-saturation', hsv.saturation, 1, (value) => hsv.withSaturation(value)),
        slider('Brilho', 'base-color-value', hsv.value, 1, (value) => hsv.withValue(value)),
        TextField(
          key: const Key('base-color-hex'),
          controller: _hex,
          maxLength: 7,
          decoration: InputDecoration(
            labelText: 'Hexadecimal',
            counterText: '',
            errorText: _error,
            prefixIcon: Icon(Icons.circle, color: _current),
          ),
          onSubmitted: _typed,
          onChanged: (text) {
            // Aplica assim que o código fica completo; o erro só aparece no Enter.
            final clean = text.trim().replaceFirst('#', '');
            if (clean.length == 6 && DisplaySettings.normalizeColor(clean) != null) _typed('#$clean');
          },
        ),
      ],
    );
  }
}

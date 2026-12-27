import 'package:flutter/material.dart' hide Text;

import '../core/error_display.dart';
import '../core/server_clock.dart';
import '../ui/caps.dart';

/// Faixa do relógio errado do aparelho. Some sozinha quando alguém acerta a hora, ou no Entendi (volta
/// se a diferença mudar). Não pega o foco: o leitor continua no campo do produto.
class ClockAlert extends StatefulWidget {
  const ClockAlert({super.key, required this.clock});

  final ServerClock clock;

  @override
  State<ClockAlert> createState() => _ClockAlertState();
}

class _ClockAlertState extends State<ClockAlert> {
  /// Minutos de diferença que a pessoa já viu (nulo com o PDV sem conferência).
  ({String code, int? minutes})? _seen;

  @override
  void initState() {
    super.initState();
    widget.clock.addListener(_refresh);
  }

  @override
  void didUpdateWidget(ClockAlert old) {
    super.didUpdateWidget(old);
    if (old.clock == widget.clock) return;
    old.clock.removeListener(_refresh);
    widget.clock.addListener(_refresh);
  }

  @override
  void dispose() {
    widget.clock.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  static String _span(int minutes) {
    if (minutes < 120) return '$minutes minutos';
    if (minutes < 2880) return '${minutes ~/ 60} horas';
    return '${minutes ~/ 1440} dias';
  }

  @override
  Widget build(BuildContext context) {
    final clock = widget.clock;
    final minutes = clock.wrong ? (clock.drift.inSeconds / 60).round() : null;
    final code = clock.wrong
        ? 'FA441'
        : clock.behindHistory
        ? 'FA442'
        : null;
    if (code == null) return const SizedBox.shrink();
    final seen = _seen;
    if (seen != null && seen.code == code && ((seen.minutes ?? 0) - (minutes ?? 0)).abs() <= 1) return const SizedBox.shrink();
    final alert = ErrorDisplay.fromCode(code);
    final detail = minutes == null ? '' : ' Está ${_span(minutes.abs())} ${minutes > 0 ? 'adiantado' : 'atrasado'}.';
    final colors = Theme.of(context).colorScheme;
    final text = TextStyle(color: colors.onErrorContainer);
    return TextFieldTapRegion(
      child: ExcludeFocus(
        child: Material(
          key: const Key('clock-alert'),
          color: colors.errorContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              spacing: 12,
              children: [
                Icon(Icons.schedule, color: colors.onErrorContainer),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${alert.message}$detail', style: text.copyWith(fontWeight: FontWeight.bold)),
                      Text('${alert.action} ${alert.reference}', style: text),
                    ],
                  ),
                ),
                OutlinedButton(
                  key: const Key('clock-alert-seen'),
                  onPressed: () => setState(() => _seen = (code: code, minutes: minutes)),
                  child: const Text('Entendi'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

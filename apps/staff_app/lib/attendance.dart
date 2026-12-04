import 'package:flutter/material.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';
import 'screens.dart';

/// Comparecimento: a pessoa toca em "Registrar presença" quando está na filial. O celular lê a
/// posição naquele momento e a central confere se está dentro do raio. Não é ponto.
class AttendanceScreen extends StatefulWidget {
  const AttendanceScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<AttendanceScreen> createState() => _AttendanceScreenState();
}

class _AttendanceScreenState extends State<AttendanceScreen> {
  bool _sending = false;
  bool _loading = true;
  AppFailure? _failure;
  AppFailure? _historyFailure;

  /// Presença que acabou de ser registrada.
  Map<String, dynamic>? _registered;

  /// Fora do raio: a filial mais próxima e a distância.
  Map<String, dynamic>? _outside;
  List<Map<String, dynamic>> _entries = const [];

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  Future<void> _loadHistory() async {
    setState(() {
      _loading = true;
      _historyFailure = null;
    });
    try {
      final data = await controller.call(controller.api.myAttendance);
      if (!mounted) return;
      setState(() {
        _entries = [for (final item in data['entries'] as List? ?? const []) item as Map<String, dynamic>];
        _loading = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _historyFailure = failure;
        _loading = false;
      });
    }
  }

  Future<void> _register() async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _failure = null;
      _registered = null;
      _outside = null;
    });
    try {
      final result = await controller.registerPresence();
      if (!mounted) return;
      setState(() {
        if (result['status'] == 'registered') {
          _registered = result;
        } else {
          _outside = result;
          _failure = AppFailure.outsideBranch;
        }
        _sending = false;
      });
      if (result['status'] == 'registered') await _loadHistory();
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _sending = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final registered = _registered;
    final outside = _outside;
    final failure = _failure;
    return Scaffold(
      appBar: AppBar(title: const Text('Comparecimento')),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _loadHistory,
          child: ListView(
            padding: const EdgeInsets.all(16),
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              const Text(
                'Toque no botão quando estiver na filial. O app usa a localização do celular só neste momento, para '
                'conferir que você está na loja, e não guarda onde você esteve. Não é ponto.',
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('attendance-register'),
                onPressed: _sending ? null : _register,
                icon: const Icon(Icons.place_outlined),
                label: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(_sending ? 'Conferindo a localização...' : 'Registrar presença'),
                ),
              ),
              const SizedBox(height: 16),
              if (registered != null)
                Card(
                  key: const Key('attendance-result'),
                  color: theme.colorScheme.primaryContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      'Presença registrada na ${registered['branchName']} às ${clock(registered['occurredAt'] as String? ?? '')}.',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                ),
              if (failure != null) FailureBox(failure: failure),
              if (outside != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Você está a ${meters(outside['distanceM'] as num)} da ${outside['branchName']}. '
                    'A presença vale até ${meters(outside['radiusM'] as num)} da filial.',
                    key: const Key('attendance-distance'),
                  ),
                ),
              const SizedBox(height: 24),
              Text('Suas últimas presenças', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              if (_loading) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
              if (_historyFailure != null) FailureBox(failure: _historyFailure!, retry: _loadHistory),
              if (!_loading && _historyFailure == null && _entries.isEmpty)
                const Text('Você ainda não registrou presença.', key: Key('attendance-empty')),
              for (final entry in _entries)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.check_circle_outline),
                  title: Text('${dayTime(entry['occurredAt'] as String? ?? '')} · ${entry['branchName']}'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

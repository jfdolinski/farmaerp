import 'package:flutter/material.dart';

import 'app.dart';
import 'errors.dart';
import 'screens.dart';

const _weekdays = ['Segunda', 'Terça', 'Quarta', 'Quinta', 'Sexta', 'Sábado', 'Domingo'];

/// "2026-12-14" → "Segunda, 14/12".
String scheduleDayLabel(String date) {
  final day = DateTime.parse(date);
  return '${_weekdays[day.weekday - 1]}, ${date.substring(8, 10)}/${date.substring(5, 7)}';
}

/// A segunda-feira da semana do dia, como aaaa-mm-dd.
String scheduleWeekStart(String date) {
  final day = DateTime.parse('${date}T00:00:00Z');
  return day.subtract(Duration(days: day.weekday - 1)).toIso8601String().substring(0, 10);
}

/// O que a pessoa faz no dia: "Manhã · 08:00 às 14:00" ou "Folga".
String scheduleDayTitle(Map<String, dynamic> day) => switch (day['kind']) {
  'off' => 'Folga',
  'vacation' => 'Férias',
  'sick' => 'Atestado',
  _ => '${day['shift_name'] != null ? '${day['shift_name']} · ' : ''}${day['start_time']} às ${day['end_time']}',
};

/// Intervalo e filial do dia de trabalho: "Almoço de 60 min às 11:00 · Balcão · Loja Centro".
String scheduleDayDetail(Map<String, dynamic> day) {
  final minutes = (day['break_minutes'] as num?)?.toInt() ?? 0;
  return [
    if (day['kind'] == 'work' && minutes > 0) '${minutes >= 30 ? 'Almoço' : 'Descanso'} de $minutes min às ${day['break_start']}',
    if (day['kind'] == 'work' && day['role_name'] != null) day['role_name'] as String,
    day['branch_name'] as String? ?? '',
  ].where((part) => part.isNotEmpty).join(' · ');
}

/// Minha escala: os próximos dias publicados pelo gerente, semana a semana.
class ScheduleScreen extends StatefulWidget {
  const ScheduleScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen> {
  bool _loading = true;
  AppFailure? _failure;
  String? _today;
  List<Map<String, dynamic>> _days = const [];

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final data = await controller.call((token) => controller.api.mySchedule(token));
      if (!mounted) return;
      setState(() {
        _today = data['today'] as String?;
        _days = (data['days'] as List? ?? const []).cast<Map<String, dynamic>>();
        _loading = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failure = _failure;
    Widget body;
    if (failure != null) {
      body = ListView(padding: const EdgeInsets.all(16), children: [FailureBox(failure: failure, retry: _load)]);
    } else if (_loading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_days.isEmpty) {
      body = ListView(
        padding: const EdgeInsets.all(24),
        children: const [
          Text(
            'Sua escala das próximas semanas ainda não foi publicada. Quando o gerente publicar, ela aparece aqui e você recebe um aviso.',
            key: Key('schedule-empty'),
            textAlign: TextAlign.center,
          ),
        ],
      );
    } else {
      String? week;
      final children = <Widget>[];
      for (final day in _days) {
        final date = day['date'] as String;
        final start = scheduleWeekStart(date);
        if (start != week) {
          week = start;
          children.add(Padding(
            padding: EdgeInsets.only(top: children.isEmpty ? 0 : 12, bottom: 6),
            child: Text('Semana de ${start.substring(8, 10)}/${start.substring(5, 7)}', style: theme.textTheme.titleSmall),
          ));
        }
        final work = day['kind'] == 'work';
        final today = date == _today;
        children.add(Card(
          key: Key('schedule-day-$date'),
          color: today ? theme.colorScheme.primaryContainer : null,
          child: ListTile(
            leading: Icon(work ? Icons.schedule : day['kind'] == 'off' ? Icons.weekend_outlined : Icons.event_busy_outlined),
            title: Text('${scheduleDayLabel(date)}${today ? ' (hoje)' : ''}'),
            subtitle: Text('${scheduleDayTitle(day)}\n${scheduleDayDetail(day)}'),
            isThreeLine: true,
          ),
        ));
      }
      body = ListView(padding: const EdgeInsets.all(16), children: children);
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Minha escala')),
      body: RefreshIndicator(onRefresh: _load, child: body),
    );
  }
}

import 'package:flutter/material.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';
import 'schedule.dart';
import 'screens.dart';

/// "R$ 20,00 até as 15h, contra R$ 100,00 de um dia igual"; com chuva no dia, "... Choveu 22 mm no dia".
/// O clima do dia chega na madrugada seguinte: o alerta de hoje vem sem ele.
String salesAlertDetail(Map<String, dynamic> alert) {
  final detail =
      '${money(alert['so_far'] as num? ?? 0)} até as ${alert['hour']}h, contra ${money(alert['expected'] as num? ?? 0)} de um dia igual';
  final rain = alert['rain_mm'] as num?;
  return rain != null && rain >= 1 ? '$detail. Choveu ${rain.round()} mm no dia' : detail;
}

/// "80% abaixo do normal".
String salesAlertGap(Map<String, dynamic> alert) => '${percent((alert['pct'] as num? ?? 0).abs())} abaixo do normal';

/// Alertas de vendas: as filiais que venderam abaixo do normal para o horário nos últimos 7 dias.
class SalesAlertsScreen extends StatefulWidget {
  const SalesAlertsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<SalesAlertsScreen> createState() => _SalesAlertsScreenState();
}

class _SalesAlertsScreenState extends State<SalesAlertsScreen> {
  bool _loading = true;
  AppFailure? _failure;
  String? _today;
  List<Map<String, dynamic>> _alerts = const [];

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
      final data = await controller.call((token) => controller.api.mySalesAlerts(token));
      if (!mounted) return;
      setState(() {
        _today = data['today'] as String?;
        _alerts = (data['alerts'] as List? ?? const []).cast<Map<String, dynamic>>();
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
    } else if (_alerts.isEmpty) {
      body = ListView(
        padding: const EdgeInsets.all(24),
        children: const [
          Text(
            'Nenhum alerta nos últimos 7 dias. Quando uma filial vender bem abaixo do normal para o horário, ela aparece aqui e você recebe um aviso.',
            key: Key('sales-alerts-empty'),
            textAlign: TextAlign.center,
          ),
        ],
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: [
          for (final alert in _alerts)
            Card(
              key: Key('sales-alert-${alert['id']}'),
              color: alert['day'] == _today ? theme.colorScheme.errorContainer : null,
              child: ListTile(
                leading: const Icon(Icons.trending_down),
                title: Text('${alert['branch']} · ${scheduleDayLabel(alert['day'] as String)}${alert['day'] == _today ? ' (hoje)' : ''}'),
                subtitle: Text('${salesAlertGap(alert)}\n${salesAlertDetail(alert)}'),
                isThreeLine: true,
              ),
            ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Alertas de vendas')),
      body: RefreshIndicator(onRefresh: _load, child: body),
    );
  }
}

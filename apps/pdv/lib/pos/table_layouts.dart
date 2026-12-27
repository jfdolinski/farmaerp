import 'package:flutter/foundation.dart';

import '../core/server_clock.dart';
import '../local/local_database.dart';
import '../ui/table_layout.dart';
import 'pos_controller.dart';

/// Escolha de colunas de quem está no PDV (o operador, ou o vendedor no orçamento): lida do banco
/// local e guardada nele, subindo para a central pela outbox. Troca de pessoa redesenha as tabelas.
class PosTableLayouts extends TableLayoutStore {
  PosTableLayouts(PosController pos, LocalDatabase database, {DateTime Function()? clock})
    : this.of(changes: pos, person: () => pos.actor?.id, database: database, clock: clock);

  /// [person] diz quem está no PDV agora; [changes] avisa quando pode ter mudado.
  PosTableLayouts.of({
    required this.changes,
    required this.person,
    required this.database,
    DateTime Function()? clock,
  }) : _clock = clock ?? pdvNow {
    changes.addListener(_personChanged);
    _last = person();
  }

  final Listenable changes;
  final String? Function() person;
  final LocalDatabase database;
  final DateTime Function() _clock;
  String? _last;

  void _personChanged() {
    final now = person();
    if (now == _last) return;
    _last = now;
    notifyListeners();
  }

  @override
  bool get available => person() != null;

  @override
  TableLayout read(String tableKey) {
    final id = person();
    final saved = id == null ? null : database.tableLayout(id, tableKey);
    return saved == null ? TableLayout.standard : TableLayout(shown: saved.shown, hidden: saved.hidden);
  }

  @override
  void save(String tableKey, TableLayout layout) {
    final id = person();
    if (id == null) return;
    database.saveTableLayout(id, tableKey, shown: layout.shown, hidden: layout.hidden, now: _clock());
    notifyListeners();
  }

  @override
  void dispose() {
    changes.removeListener(_personChanged);
    super.dispose();
  }
}

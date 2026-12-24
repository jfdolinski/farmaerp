/// Fila de impressão do Windows deste computador: acompanhar e tirar um trabalho. Usada pelo PDV e
/// pelo Suri Impressão; fora do Windows não é chamada.
library;

import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'src/queue.dart';

const _jobControlDelete = 5; // JOB_CONTROL_DELETE do winspool.h

/// Trabalho [jobId] (o que o StartDocPrinter devolveu) da impressora [printer]. As consultas rodam
/// fora da tela: impressora de rede pode demorar a responder.
class WindowsQueueJob implements QueueJob {
  const WindowsQueueJob(this.printer, this.jobId);

  final String printer;
  final int jobId;

  @override
  Future<QueueReading> read() {
    final (name, id) = (printer, jobId);
    return Isolate.run(() => _read(name, id));
  }

  @override
  Future<bool> cancel() {
    final (name, id) = (printer, jobId);
    return Isolate.run(() => _cancel(name, id));
  }
}

T _open<T>(String printer, T fallback, T Function(PRINTER_HANDLE handle, Arena arena) action) => using((arena) {
  final pointer = arena<Pointer>();
  if (!OpenPrinter(printer.toPcwstr(allocator: arena), pointer, null).value) return fallback;
  final handle = PRINTER_HANDLE(pointer.value);
  try {
    return action(handle, arena);
  } finally {
    ClosePrinter(handle);
  }
});

QueueReading _read(String printer, int jobId) => _open(printer, const QueueReading(QueueState.unknown), (handle, arena) {
  final jobs = _jobs(handle, arena);
  if (jobs == null) return const QueueReading(QueueState.unknown);
  final status = jobs[jobId];
  if (status == null) return windowsReading(job: null);
  final (state, attributes) = _printer(handle, arena);
  return windowsReading(job: status, printer: state, attributes: attributes);
});

bool _cancel(String printer, int jobId) =>
    _open(printer, false, (handle, _) => SetJob(handle, jobId, 0, _jobControlDelete));

/// Situação de cada trabalho da fila, pelo id; null quando o Windows não respondeu. A lista inteira
/// (e não o GetJob) separa com certeza "não está mais na fila" de "não deu para ler".
Map<int, int>? _jobs(PRINTER_HANDLE handle, Arena arena) {
  final needed = arena<Uint32>();
  final returned = arena<Uint32>();
  const all = 0x7FFFFFFF;
  if (EnumJobs(handle, 0, all, 1, null, 0, needed, returned).value) return const {};
  if (needed.value == 0) return null;
  final size = needed.value;
  final buffer = arena<Uint8>(size);
  if (!EnumJobs(handle, 0, all, 1, buffer, size, needed, returned).value) return null;
  final infos = buffer.cast<JOB_INFO_1>();
  return {for (var i = 0; i < returned.value; i += 1) (infos + i).ref.JobId: (infos + i).ref.Status};
}

(int, int) _printer(PRINTER_HANDLE handle, Arena arena) {
  final needed = arena<Uint32>();
  GetPrinter(handle, 2, null, 0, needed);
  if (needed.value == 0) return (0, 0);
  final size = needed.value;
  final buffer = arena<Uint8>(size);
  if (!GetPrinter(handle, 2, buffer, size, needed).value) return (0, 0);
  final info = buffer.cast<PRINTER_INFO_2>().ref;
  return (info.Status, info.Attributes);
}

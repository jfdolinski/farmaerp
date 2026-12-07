import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Traz para a frente a janela do PDV que já está aberta (Windows). Falso se não houver ou não der:
/// quem chama mostra o aviso.
bool raiseOtherWindow() {
  if (!Platform.isWindows) return false;
  final user32 = DynamicLibrary.open('user32.dll');
  final findWindow = user32.lookupFunction<
      IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>),
      int Function(int, int, Pointer<Utf16>, Pointer<Utf16>)>('FindWindowExW');
  final processOf = user32.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>(
    'GetWindowThreadProcessId',
  );
  final isVisible = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsWindowVisible');
  final isIconic = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsIconic');
  final showWindow = user32.lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('ShowWindow');
  final setForeground = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('SetForegroundWindow');

  const restore = 9; // SW_RESTORE
  return using((arena) {
    // Os mesmos nomes do runner (win32_window.cpp e main.cpp).
    final className = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16(allocator: arena);
    final title = 'Suri PDV'.toNativeUtf16(allocator: arena);
    final process = arena<Uint32>();
    var window = 0;
    while ((window = findWindow(0, window, className, title)) != 0) {
      processOf(window, process);
      if (process.value == pid || isVisible(window) == 0) continue;
      if (isIconic(window) != 0) showWindow(window, restore);
      return setForeground(window) != 0;
    }
    return false;
  });
}

/// Traz para a frente a janela deste PDV (Windows), para o teclado ir direto para a tela de entrada
/// ao abrir o sistema. O Windows pode recusar (outro programa em uso): aí só pisca na barra de tarefas.
bool raiseOwnWindow() {
  if (!Platform.isWindows) return false;
  final user32 = DynamicLibrary.open('user32.dll');
  final findWindow = user32.lookupFunction<
      IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>),
      int Function(int, int, Pointer<Utf16>, Pointer<Utf16>)>('FindWindowExW');
  final processOf = user32.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>(
    'GetWindowThreadProcessId',
  );
  final isVisible = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsWindowVisible');
  final foreground = user32.lookupFunction<IntPtr Function(), int Function()>('GetForegroundWindow');
  final setForeground = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('SetForegroundWindow');

  return using((arena) {
    final className = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16(allocator: arena);
    final title = 'Suri PDV'.toNativeUtf16(allocator: arena);
    final process = arena<Uint32>();
    var window = 0;
    while ((window = findWindow(0, window, className, title)) != 0) {
      processOf(window, process);
      if (process.value != pid || isVisible(window) == 0) continue;
      if (foreground() == window) return true;
      return setForeground(window) != 0;
    }
    return false;
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'config.dart';
import 'icons.dart';
import 'patch.dart';

// What `flutter create` makes for Windows, made the app's own.

/// [s] in a C++ wide string, whatever encoding the compiler reads the file in.
String cppWide(String s) => [
      for (final c in s.runes)
        if (c == 0x22 || c == 0x5c)
          '\\${String.fromCharCode(c)}'
        else if (c >= 0x20 && c < 0x7f)
          String.fromCharCode(c)
        else if (c >= 0xa0)
          c > 0xffff ? '\\U${c.toRadixString(16).padLeft(8, '0')}' : '\\u${c.toRadixString(16).padLeft(4, '0')}'
    ].join();

/// A copy of the WebView plugin that waits until a frame is copied before
/// Flutter reads it, or null when the plugin no longer has that flaw (seen with
/// webview_all_windows 1.5.6). Without it a page that stands still can stay half
/// drawn: 4 times in 5 on a machine without a graphics card.
String? fixedWebView(String work) {
  final config = jsonDecode(File(p.join(work, '.dart_tool', 'package_config.json')).readAsStringSync()) as Map<String, Object?>;
  final package = (config['packages'] as List).cast<Map<String, Object?>>().firstWhere((e) => e['name'] == 'webview_all_windows');
  final from = Uri.parse(package['rootUri'] as String).toFilePath();
  final source = p.join('windows', 'src', 'rendering', 'texture_bridge_gpu.cc');
  if (!File(p.join(from, source)).existsSync()) return null;
  final text = File(p.join(from, source)).readAsStringSync().replaceAll('\r\n', '\n');
  const flaw = '  device_context->Flush();\n  return true;';
  if (!text.contains(flaw)) return null;
  final to = p.join(p.dirname(work), 'webview_all_windows');
  copyFolder(from, to);
  File(p.join(to, source)).writeAsStringSync(text.replaceFirst(flaw, '''
  winrt::com_ptr<ID3D11Query> copied;
  const D3D11_QUERY_DESC query = {D3D11_QUERY_EVENT, 0};
  if (SUCCEEDED(graphics_context_->d3d_device()->CreateQuery(&query, copied.put()))) {
    device_context->End(copied.get());
    device_context->Flush();
    BOOL done = FALSE;
    for (int i = 0; i < 500 && device_context->GetData(copied.get(), &done, sizeof(done), 0) == S_FALSE; i++) {
      Sleep(1);
    }
  }
  return true;'''));
  return to;
}

void copyFolder(String from, String to) {
  if (Directory(to).existsSync()) Directory(to).deleteSync(recursive: true);
  for (final f in Directory(from).listSync(recursive: true).whereType<File>()) {
    final copy = p.join(to, p.relative(f.path, from: from));
    Directory(p.dirname(copy)).createSync(recursive: true);
    f.copySync(copy);
  }
}

void patchWindows(PagurusConfig cfg, String work) {
  final runner = p.join(work, 'windows', 'runner');
  patchFile(p.join(runner, 'main.cpp'), 'window.Create(L"${cfg.projectName}"', 'window.Create(L"${cppWide(cfg.name)}"');
  // What Windows calls the program (the task manager, a firewall's question).
  // CompanyName and ProductName stay the id's: they name the folder of the
  // app's data, which has to outlive a change of name.
  patchFile(p.join(runner, 'Runner.rc'), 'VALUE "FileDescription", "${cfg.projectName}"',
      'VALUE "FileDescription", "${cfg.name.replaceAll(RegExp(r'[\x00-\x1f\\]'), ' ').replaceAll('"', '""')}"');

  // The WebView plugin is written with the coroutines from before C++20, which
  // Visual Studio 2026 refuses unless told.
  final lists = p.join(work, 'windows', 'CMakeLists.txt');
  patchFile(lists, 'include(flutter/generated_plugins.cmake)',
      'add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS)\ninclude(flutter/generated_plugins.cmake)');

  // The C++ runtime, which not every Windows has, beside the program.
  final cmake = File(lists);
  cmake.writeAsStringSync('''
${cmake.readAsStringSync()}
# pagurus: the C++ runtime beside the program
set(CMAKE_INSTALL_SYSTEM_RUNTIME_DESTINATION "\${INSTALL_BUNDLE_LIB_DIR}")
set(CMAKE_INSTALL_SYSTEM_RUNTIME_COMPONENT Runtime)
include(InstallRequiredSystemLibraries)
''');

  final icon = iconImage(cfg, cropped: false);
  if (icon != null) {
    File(p.join(runner, 'resources', 'app_icon.ico')).writeAsBytesSync(img.IcoEncoder().encodeImages([
      for (final size in [16, 24, 32, 48, 64, 128, 256]) img.decodePng(iconPng(icon, size))!,
    ]));
  }
}

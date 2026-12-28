/// Pure `dart:ffi` Windows Shell and Common Dialog integration (`shell32.dll`
/// and `comdlg32.dll`).
///
/// Launches media files, browser URLs, File Explorer highlights, and native
/// multi-select file dialogs without spawning `cmd.exe` or PowerShell windows.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

typedef _ShellExecuteWNative = IntPtr Function(
  Pointer<Void> hwnd,
  Pointer<Utf16> lpOperation,
  Pointer<Utf16> lpFile,
  Pointer<Utf16> lpParameters,
  Pointer<Utf16> lpDirectory,
  Int32 nShowCmd,
);

typedef _ShellExecuteWDart = int Function(
  Pointer<Void> hwnd,
  Pointer<Utf16> lpOperation,
  Pointer<Utf16> lpFile,
  Pointer<Utf16> lpParameters,
  Pointer<Utf16> lpDirectory,
  int nShowCmd,
);

typedef _GetOpenFileNameWNative = Int32 Function(Pointer<_OpenFileNameW> lpofn);
typedef _GetOpenFileNameWDart = int Function(Pointer<_OpenFileNameW> lpofn);

/// Exact Win32 `OPENFILENAMEW` struct layout (152 bytes on Windows x64).
final class _OpenFileNameW extends Struct {
  @Uint32()
  external int lStructSize;

  external Pointer<Void> hwndOwner;
  external Pointer<Void> hInstance;
  external Pointer<Utf16> lpstrFilter;
  external Pointer<Utf16> lpstrCustomFilter;

  @Uint32()
  external int nMaxCustFilter;

  @Uint32()
  external int nFilterIndex;

  external Pointer<Utf16> lpstrFile;

  @Uint32()
  external int nMaxFile;

  external Pointer<Utf16> lpstrFileTitle;

  @Uint32()
  external int nMaxFileTitle;

  external Pointer<Utf16> lpstrInitialDir;
  external Pointer<Utf16> lpstrTitle;

  @Uint32()
  external int flags;

  @Uint16()
  external int nFileOffset;

  @Uint16()
  external int nFileExtension;

  external Pointer<Utf16> lpstrDefExt;

  @IntPtr()
  external int lCustData;

  external Pointer<Void> lpfnHook;
  external Pointer<Utf16> lpTemplateName;
  external Pointer<Void> pvReserved;

  @Uint32()
  external int dwReserved;

  @Uint32()
  external int flagsEx;
}

/// Pure dart:ffi wrapper around Win32 `ShellExecuteW` (`shell32.dll`) and
/// `GetOpenFileNameW` (`comdlg32.dll`).
/// Zero terminal windows, zero scripts, zero third-party native plugins.
class WindowsShell {
  static const int _swShowNormal = 1;
  static const int _ofnAllowMultiselect = 0x00000200;
  static const int _ofnExplorer = 0x00080000;
  static const int _ofnFileMustExist = 0x00001000;
  static const int _ofnPathMustExist = 0x00000800;
  static const int _ofnNoChangeDir = 0x00000008;

  static _ShellExecuteWDart? _shellExecuteW;

  static _ShellExecuteWDart? _resolveShellExecute() {
    if (!Platform.isWindows) return null;
    if (_shellExecuteW != null) return _shellExecuteW;
    try {
      final shell32 = DynamicLibrary.open('shell32.dll');
      _shellExecuteW = shell32.lookupFunction<_ShellExecuteWNative, _ShellExecuteWDart>('ShellExecuteW');
      return _shellExecuteW;
    } catch (_) {
      return null;
    }
  }

  /// Opens a local file (e.g. `.mp4`, `.png`) in the default Windows app or a URL in the default browser.
  static bool open(String pathOrUrl) {
    final fn = _resolveShellExecute();
    if (fn == null) return false;
    final op = 'open'.toNativeUtf16();
    final file = pathOrUrl.toNativeUtf16();
    try {
      final result = fn(nullptr, op, file, nullptr, nullptr, _swShowNormal);
      return result > 32;
    } finally {
      calloc.free(op);
      calloc.free(file);
    }
  }

  /// Opens File Explorer highlighting [filePath] without spawning a console window.
  static bool revealInExplorer(String filePath) {
    final fn = _resolveShellExecute();
    if (fn == null) return false;
    final op = 'open'.toNativeUtf16();
    final exe = 'explorer.exe'.toNativeUtf16();
    final params = '/select,"$filePath"'.toNativeUtf16();
    try {
      final result = fn(nullptr, op, exe, params, nullptr, _swShowNormal);
      return result > 32;
    } finally {
      calloc.free(op);
      calloc.free(exe);
      calloc.free(params);
    }
  }

  /// Opens the native Windows File Browser dialog for selecting one or multiple image files.
  /// Runs in a background isolate so the Flutter UI and telemetry charts never freeze.
  static Future<List<String>> pickImageFiles({
    bool allowMultiple = true,
    String title = 'Select Reference Image(s)',
    String? initialDir,
  }) async {
    if (!Platform.isWindows) return const [];
    return Isolate.run(
      () => _pickImageFilesSync(
        allowMultiple: allowMultiple,
        title: title,
        initialDir: initialDir,
      ),
    );
  }

  static List<String> _pickImageFilesSync({
    required bool allowMultiple,
    required String title,
    String? initialDir,
  }) {
    final comdlg32 = DynamicLibrary.open('comdlg32.dll');
    final getOpenFileNameW = comdlg32.lookupFunction<_GetOpenFileNameWNative, _GetOpenFileNameWDart>('GetOpenFileNameW');

    const maxChars = 65536; // 128 KB UTF-16 buffer supports hundreds of multi-selected paths
    final ofn = calloc<_OpenFileNameW>();
    final fileBuf = calloc<Uint16>(maxChars);
    final titlePtr = title.toNativeUtf16();
    final initDirPtr = (initialDir != null && initialDir.isNotEmpty) ? initialDir.toNativeUtf16() : nullptr;

    // Double-null-terminated Win32 filter string
    const filterStr =
        'Image Files (*.png;*.jpg;*.jpeg;*.webp;*.bmp)\x00*.png;*.jpg;*.jpeg;*.webp;*.bmp\x00All Files (*.*)\x00*.*\x00\x00';
    final filterUnits = filterStr.codeUnits;
    final filterPtr = calloc<Uint16>(filterUnits.length);
    for (var i = 0; i < filterUnits.length; i++) {
      filterPtr[i] = filterUnits[i];
    }

    try {
      ofn.ref.lStructSize = sizeOf<_OpenFileNameW>();
      ofn.ref.hwndOwner = nullptr;
      ofn.ref.hInstance = nullptr;
      ofn.ref.lpstrFilter = filterPtr.cast<Utf16>();
      ofn.ref.nFilterIndex = 1;
      ofn.ref.lpstrFile = fileBuf.cast<Utf16>();
      ofn.ref.nMaxFile = maxChars;
      ofn.ref.lpstrInitialDir = initDirPtr;
      ofn.ref.lpstrTitle = titlePtr;
      ofn.ref.flags = _ofnExplorer |
          _ofnFileMustExist |
          _ofnPathMustExist |
          _ofnNoChangeDir |
          (allowMultiple ? _ofnAllowMultiselect : 0);

      final ok = getOpenFileNameW(ofn);
      if (ok == 0) return const [];

      final rawUnits = <int>[];
      for (var i = 0; i < maxChars; i++) {
        final u = fileBuf[i];
        rawUnits.add(u);
        if (u == 0 && i > 0 && fileBuf[i - 1] == 0) break;
      }
      return parseOpenFileNameBuffer(rawUnits);
    } finally {
      calloc.free(filterPtr);
      if (initDirPtr != nullptr) calloc.free(initDirPtr);
      calloc.free(titlePtr);
      calloc.free(fileBuf);
      calloc.free(ofn);
    }
  }

  /// Parses Win32 `OFN_EXPLORER | OFN_ALLOWMULTISELECT` double-null-terminated UTF-16 output.
  /// - Single selection: `['C:\dir\a.png']`
  /// - Multi selection: first segment is directory, subsequent segments are filenames.
  static List<String> parseOpenFileNameBuffer(List<int> codeUnits) {
    final segments = <String>[];
    var start = 0;
    for (var i = 0; i < codeUnits.length; i++) {
      if (codeUnits[i] == 0) {
        if (i == start) break; // double null terminates list
        segments.add(String.fromCharCodes(codeUnits.sublist(start, i)));
        start = i + 1;
      }
    }
    if (segments.isEmpty) return const [];
    if (segments.length == 1) return [segments.first];

    final dir = segments.first;
    return [
      for (var i = 1; i < segments.length; i++) p.join(dir, segments[i]),
    ];
  }

  /// Natural case-insensitive alphabetical ordering by filename:
  /// `0` before `1` before `2` before `10`, and `a` before `b` before `c`.
  static List<String> sortPathsNaturally(Iterable<String> paths) {
    final unique = <String>[];
    final seen = <String>{};
    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final key = trimmed.toLowerCase();
      if (seen.add(key)) unique.add(trimmed);
    }
    unique.sort((a, b) => compareNaturally(p.basename(a), p.basename(b)));
    return unique;
  }

  /// Compares [a] and [b] case-insensitively using natural alphanumeric order
  /// so embedded numbers sort numerically (`scene_2` before `scene_10`).
  static int compareNaturally(String a, String b) {
    final rx = RegExp(r'(\d+|\D+)');
    final ta = rx.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
    final tb = rx.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
    final len = ta.length < tb.length ? ta.length : tb.length;
    for (var i = 0; i < len; i++) {
      final sa = ta[i];
      final sb = tb[i];
      if (sa == sb) continue;
      final na = int.tryParse(sa);
      final nb = int.tryParse(sb);
      if (na != null && nb != null) {
        final cmp = na.compareTo(nb);
        if (cmp != 0) return cmp;
      }
      final cmp = sa.compareTo(sb);
      if (cmp != 0) return cmp;
    }
    return ta.length.compareTo(tb.length);
  }
}

/// @docImport 'telemetry_isolate.dart';

/// Pure `dart:ffi` Windows hardware telemetry collector querying `nvml.dll`,
/// `pdh.dll`, and `kernel32.dll` directly with zero third-party native plugins.
///
/// Designed to run inside [TelemetryIsolateService]'s background Dart isolate
/// so 1 Hz NVML and Windows PDH queries never stall Flutter UI rendering.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../models.dart';

// ---------------------------------------------------------------------------
// NVML C Structs (C:\Windows\System32\nvml.dll)
// ---------------------------------------------------------------------------

final class _NvmlUtilization extends Struct {
  @Uint32()
  external int gpu;
  @Uint32()
  external int memory;
}

final class _NvmlMemory extends Struct {
  @Uint64()
  external int total;
  @Uint64()
  external int free;
  @Uint64()
  external int used;
}

// ---------------------------------------------------------------------------
// Win32 Kernel32 Structs
// ---------------------------------------------------------------------------

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}

// ---------------------------------------------------------------------------
// Win32 PDH Structs (x64 ABI: 24 bytes per PDH_FMT_COUNTERVALUE_ITEM_W)
// ---------------------------------------------------------------------------

final class _PdhFmtCounterValueItemW extends Struct {
  external Pointer<Utf16> szName;
  @Uint32()
  external int cStatus;
  @Uint32()
  external int reservedPad;
  @Int64()
  external int largeValue;
}

// ---------------------------------------------------------------------------
// Native Telemetry Collector (Pure dart:ffi — zero third-party native plugins)
// ---------------------------------------------------------------------------

/// Collects native Windows GPU, per-process VRAM, system RAM/commit, and drive
/// space metrics directly through `nvml.dll`, `pdh.dll`, and `kernel32.dll`.
///
/// On Windows WDDM, `nvidia-smi --query-compute-apps` reports `[N/A]` for
/// per-process memory; this collector instead reads the PDH performance counter
/// `\GPU Process Memory(*)\Dedicated Usage` using `PDH_FMT_LARGE` (`0x400`) and
/// attributes each PID to `llama-server`, `sd-server`, `ComfyUI`, or `Desktop`.
class WindowsTelemetryCollector {
  static const int _nvmlSuccess = 0;
  static const int _nvmlTempGpu = 0;
  static const int _nvmlClockGraphics = 0;
  static const int _nvmlClockMem = 2;

  static const int _pdhFmtLarge = 0x00000400; // PDH_FMT_LARGE (0x200 is PDH_FMT_DOUBLE)
  static const int _pdhMoreData = 0x800007D2;
  static const int _processQueryLimitedInformation = 0x1000;

  bool _nvmlInitialized = false;
  Pointer<Void> _nvmlDevice = nullptr;
  String _gpuName = 'NVIDIA GPU';

  // NVML functions
  int Function()? _nvmlInit;
  int Function()? _nvmlShutdown;
  int Function(int, Pointer<Pointer<Void>>)? _nvmlGetHandleByIndex;
  int Function(Pointer<Void>, Pointer<Utf8>, int)? _nvmlGetName;
  int Function(Pointer<Void>, Pointer<_NvmlUtilization>)? _nvmlGetUtil;
  int Function(Pointer<Void>, Pointer<_NvmlMemory>)? _nvmlGetMem;
  int Function(Pointer<Void>, int, Pointer<Uint32>)? _nvmlGetTemp;
  int Function(Pointer<Void>, Pointer<Uint32>)? _nvmlGetPower;
  int Function(Pointer<Void>, Pointer<Uint32>)? _nvmlGetPowerLimit;
  int Function(Pointer<Void>, int, Pointer<Uint32>)? _nvmlGetClock;
  int Function(Pointer<Void>, Pointer<Uint32>)? _nvmlGetFan;

  // Kernel32 functions
  DynamicLibrary? _kernel32;
  int Function(Pointer<_MemoryStatusEx>)? _globalMemoryStatusEx;
  int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)? _getDiskFreeSpaceExW;
  Pointer<Void> Function(int, int, int)? _openProcess;
  int Function(Pointer<Void>, int, Pointer<Utf16>, Pointer<Uint32>)? _queryFullProcessImageNameW;
  int Function(Pointer<Void>)? _closeHandle;

  // PDH functions
  DynamicLibrary? _pdh;
  Pointer<Void> _pdhQuery = nullptr;
  Pointer<Void> _pdhGpuMemCounter = nullptr;
  int Function(Pointer<Utf16>, int, Pointer<Pointer<Void>>)? _pdhOpenQueryW;
  int Function(Pointer<Void>, Pointer<Utf16>, int, Pointer<Pointer<Void>>)? _pdhAddEnglishCounterW;
  int Function(Pointer<Void>)? _pdhCollectQueryData;
  int Function(Pointer<Void>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Void>)? _pdhGetFormattedCounterArrayW;
  int Function(Pointer<Void>)? _pdhCloseQuery;

  // Cached PID -> category map (refreshed cleanly on unknown PIDs)
  final Map<int, String> _pidBucketCache = {};
  DateTime _lastDiskPoll = DateTime.fromMillisecondsSinceEpoch(0);
  DiskSpaceInfo _cachedDiskC = const DiskSpaceInfo(drive: 'C:');
  DiskSpaceInfo _cachedDiskD = const DiskSpaceInfo(drive: 'D:');

  bool _initialized = false;

  /// Dynamically loads `kernel32.dll`, `nvml.dll`, and `pdh.dll` handles and
  /// primes the per-process GPU memory PDH query.
  ///
  /// Safe to call multiple times; subsequent calls are no-ops. On non-Windows
  /// hosts this method returns immediately without loading native libraries.
  void init() {
    if (_initialized || !Platform.isWindows) return;
    _initialized = true;
    _initKernel32();
    _initNvml();
    _initPdh();
  }

  void _initKernel32() {
    try {
      final k = DynamicLibrary.open('kernel32.dll');
      _kernel32 = k;
      _globalMemoryStatusEx = k.lookupFunction<Int32 Function(Pointer<_MemoryStatusEx>),
          int Function(Pointer<_MemoryStatusEx>)>('GlobalMemoryStatusEx');
      _getDiskFreeSpaceExW = k.lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
          int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)>('GetDiskFreeSpaceExW');
      _openProcess = k.lookupFunction<Pointer<Void> Function(Uint32, Int32, Uint32),
          Pointer<Void> Function(int, int, int)>('OpenProcess');
      _queryFullProcessImageNameW = k.lookupFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Utf16>, Pointer<Uint32>),
          int Function(Pointer<Void>, int, Pointer<Utf16>, Pointer<Uint32>)>('QueryFullProcessImageNameW');
      _closeHandle = k.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('CloseHandle');
    } catch (_) {
      _kernel32 = null;
    }
  }

  void _initNvml() {
    try {
      DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(r'C:\Windows\System32\nvml.dll');
      } catch (_) {
        lib = DynamicLibrary.open('nvml.dll');
      }
      _nvmlInit = lib.lookupFunction<Int32 Function(), int Function()>('nvmlInit_v2');
      _nvmlShutdown = lib.lookupFunction<Int32 Function(), int Function()>('nvmlShutdown');
      _nvmlGetHandleByIndex = lib.lookupFunction<Int32 Function(Uint32, Pointer<Pointer<Void>>),
          int Function(int, Pointer<Pointer<Void>>)>('nvmlDeviceGetHandleByIndex_v2');
      _nvmlGetName = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32),
          int Function(Pointer<Void>, Pointer<Utf8>, int)>('nvmlDeviceGetName');
      _nvmlGetUtil = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<_NvmlUtilization>),
          int Function(Pointer<Void>, Pointer<_NvmlUtilization>)>('nvmlDeviceGetUtilizationRates');
      _nvmlGetMem = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<_NvmlMemory>),
          int Function(Pointer<Void>, Pointer<_NvmlMemory>)>('nvmlDeviceGetMemoryInfo');
      _nvmlGetTemp = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint32, Pointer<Uint32>),
          int Function(Pointer<Void>, int, Pointer<Uint32>)>('nvmlDeviceGetTemperature');
      _nvmlGetPower = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint32>),
          int Function(Pointer<Void>, Pointer<Uint32>)>('nvmlDeviceGetPowerUsage');
      _nvmlGetPowerLimit = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint32>),
          int Function(Pointer<Void>, Pointer<Uint32>)>('nvmlDeviceGetPowerManagementLimit');
      _nvmlGetClock = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint32, Pointer<Uint32>),
          int Function(Pointer<Void>, int, Pointer<Uint32>)>('nvmlDeviceGetClockInfo');
      _nvmlGetFan = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint32>),
          int Function(Pointer<Void>, Pointer<Uint32>)>('nvmlDeviceGetFanSpeed');

      if (_nvmlInit!() == _nvmlSuccess) {
        _nvmlInitialized = true;
        final devPtr = calloc<Pointer<Void>>();
        try {
          if (_nvmlGetHandleByIndex!(0, devPtr) == _nvmlSuccess) {
            _nvmlDevice = devPtr.value;
            final nameBuf = calloc<Uint8>(96);
            try {
              if (_nvmlGetName!(_nvmlDevice, nameBuf.cast<Utf8>(), 96) == _nvmlSuccess) {
                final rawName = nameBuf.cast<Utf8>().toDartString().trim();
                if (rawName.isNotEmpty) {
                  _gpuName = rawName.replaceFirst('NVIDIA GeForce ', '');
                }
              }
            } finally {
              calloc.free(nameBuf);
            }
          }
        } finally {
          calloc.free(devPtr);
        }
      }
    } catch (_) {
      _nvmlInitialized = false;
    }
  }

  void _initPdh() {
    try {
      final p = DynamicLibrary.open('pdh.dll');
      _pdh = p;
      _pdhOpenQueryW = p.lookupFunction<Int32 Function(Pointer<Utf16>, IntPtr, Pointer<Pointer<Void>>),
          int Function(Pointer<Utf16>, int, Pointer<Pointer<Void>>)>('PdhOpenQueryW');
      _pdhAddEnglishCounterW = p.lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf16>, IntPtr, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Utf16>, int, Pointer<Pointer<Void>>)>('PdhAddEnglishCounterW');
      _pdhCollectQueryData = p.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('PdhCollectQueryData');
      _pdhGetFormattedCounterArrayW = p.lookupFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Uint32>, Pointer<Void>),
          int Function(Pointer<Void>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Void>)>('PdhGetFormattedCounterArrayW');
      _pdhCloseQuery = p.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('PdhCloseQuery');

      final qPtr = calloc<Pointer<Void>>();
      final cPtr = calloc<Pointer<Void>>();
      final counterPath = r'\GPU Process Memory(*)\Dedicated Usage'.toNativeUtf16();
      try {
        if (_pdhOpenQueryW!(nullptr, 0, qPtr) == 0) {
          _pdhQuery = qPtr.value;
          if (_pdhAddEnglishCounterW!(_pdhQuery, counterPath, 0, cPtr) == 0) {
            _pdhGpuMemCounter = cPtr.value;
            _pdhCollectQueryData!(_pdhQuery); // prime first sample
          }
        }
      } finally {
        calloc.free(qPtr);
        calloc.free(cPtr);
        calloc.free(counterPath);
      }
    } catch (_) {
      _pdh = null;
    }
  }

  /// Captures a single [NativeTelemetrySample] across GPU, PDH per-process
  /// VRAM, system RAM/commit charge, and logical disk space.
  ///
  /// Disk free-space queries are throttled to every 15 seconds unless
  /// [forceDisk] is `true`. Falls back to `nvidia-smi` automatically if
  /// `nvml.dll` is unavailable.
  NativeTelemetrySample sample({bool forceDisk = false}) {
    if (!_initialized) init();
    final now = DateTime.now();

    // 1. GPU via NVML (with graceful nvidia-smi fallback)
    var gpuAvail = false;
    var gpuName = _gpuName;
    var vramUsed = 0.0;
    var vramTotal = 16.0;
    var gpuUtil = 0.0;
    var memUtil = 0.0;
    var tempC = 0;
    var powerW = 0.0;
    var powerLimitW = 320.0;
    var gfxClk = 0;
    var memClk = 0;
    var fanPct = 0;

    if (_nvmlInitialized && _nvmlDevice != nullptr) {
      final util = calloc<_NvmlUtilization>();
      final mem = calloc<_NvmlMemory>();
      final u32 = calloc<Uint32>();
      try {
        const gib = 1024.0 * 1024.0 * 1024.0;
        if (_nvmlGetMem!(_nvmlDevice, mem) == _nvmlSuccess) {
          gpuAvail = true;
          vramUsed = mem.ref.used / gib;
          vramTotal = mem.ref.total / gib;
        }
        if (_nvmlGetUtil!(_nvmlDevice, util) == _nvmlSuccess) {
          gpuUtil = util.ref.gpu.toDouble();
          memUtil = util.ref.memory.toDouble();
        }
        if (_nvmlGetTemp!(_nvmlDevice, _nvmlTempGpu, u32) == _nvmlSuccess) {
          tempC = u32.value;
        }
        if (_nvmlGetPower!(_nvmlDevice, u32) == _nvmlSuccess) {
          powerW = u32.value / 1000.0;
        }
        if (_nvmlGetPowerLimit!(_nvmlDevice, u32) == _nvmlSuccess) {
          powerLimitW = u32.value / 1000.0;
        }
        if (_nvmlGetClock!(_nvmlDevice, _nvmlClockGraphics, u32) == _nvmlSuccess) {
          gfxClk = u32.value;
        }
        if (_nvmlGetClock!(_nvmlDevice, _nvmlClockMem, u32) == _nvmlSuccess) {
          memClk = u32.value;
        }
        if (_nvmlGetFan!(_nvmlDevice, u32) == _nvmlSuccess) {
          fanPct = u32.value;
        }
      } finally {
        calloc.free(util);
        calloc.free(mem);
        calloc.free(u32);
      }
    } else if (Platform.isWindows) {
      final fb = _nvidiaSmiFallback();
      if (fb != null) {
        gpuAvail = true;
        gpuName = fb.name;
        vramUsed = fb.vramUsedGiB;
        vramTotal = fb.vramTotalGiB;
        gpuUtil = fb.gpuUtil;
        tempC = fb.tempC;
        powerW = fb.powerW;
        powerLimitW = fb.powerLimitW;
        gfxClk = fb.gfxClock;
        memClk = fb.memClock;
        fanPct = fb.fanPct;
      }
    }

    // 2. Per-process GPU VRAM via Windows PDH (`\GPU Process Memory(*)\Dedicated Usage`)
    final buckets = _samplePerProcessGpuVram();

    // 3. System RAM & Pagefile/Commit via kernel32 GlobalMemoryStatusEx
    var ramTotal = 0.0, ramUsed = 0.0, ramAvail = 0.0, commitTotal = 0.0, commitAvail = 0.0;
    if (_kernel32 != null && _globalMemoryStatusEx != null) {
      final ms = calloc<_MemoryStatusEx>();
      try {
        ms.ref.dwLength = sizeOf<_MemoryStatusEx>();
        if (_globalMemoryStatusEx!(ms) != 0) {
          const gib = 1024.0 * 1024.0 * 1024.0;
          ramTotal = ms.ref.ullTotalPhys / gib;
          ramAvail = ms.ref.ullAvailPhys / gib;
          ramUsed = (ramTotal - ramAvail).clamp(0.0, ramTotal);
          commitTotal = ms.ref.ullTotalPageFile / gib;
          commitAvail = ms.ref.ullAvailPageFile / gib;
        }
      } finally {
        calloc.free(ms);
      }
    }

    // 4. Disk C:\ & D:\ every 15s
    if (forceDisk || now.difference(_lastDiskPoll).inSeconds >= 15) {
      _lastDiskPoll = now;
      _cachedDiskC = _sampleDisk(r'C:\', 'C:');
      _cachedDiskD = _sampleDisk(r'D:\', 'D:');
    }

    return NativeTelemetrySample(
      timestamp: now,
      gpuAvailable: gpuAvail,
      gpuName: gpuName,
      vramUsedGiB: vramUsed,
      vramTotalGiB: vramTotal,
      gpuCoreUtilPercent: gpuUtil,
      gpuMemCtrlPercent: memUtil,
      gpuTempC: tempC,
      gpuPowerW: powerW,
      gpuPowerLimitW: powerLimitW,
      gpuGraphicsClockMHz: gfxClk,
      gpuMemClockMHz: memClk,
      gpuFanPercent: fanPct,
      vramBuckets: buckets,
      ramTotalGiB: ramTotal,
      ramUsedGiB: ramUsed,
      ramAvailGiB: ramAvail,
      commitTotalGiB: commitTotal,
      commitAvailGiB: commitAvail,
      diskC: _cachedDiskC,
      diskD: _cachedDiskD,
    );
  }

  GpuProcessVramBuckets _samplePerProcessGpuVram() {
    if (_pdh == null || _pdhQuery == nullptr || _pdhGpuMemCounter == nullptr) {
      return const GpuProcessVramBuckets();
    }
    if (_pdhCollectQueryData!(_pdhQuery) != 0) {
      return const GpuProcessVramBuckets();
    }

    final bufSize = calloc<Uint32>();
    final itemCount = calloc<Uint32>();
    try {
      final status1 = _pdhGetFormattedCounterArrayW!(_pdhGpuMemCounter, _pdhFmtLarge, bufSize, itemCount, nullptr);
      final unsignedStatus1 = status1 & 0xFFFFFFFF;
      if (unsignedStatus1 != _pdhMoreData || bufSize.value == 0) {
        return const GpuProcessVramBuckets();
      }

      final buffer = calloc<Uint8>(bufSize.value);
      try {
        final status2 = _pdhGetFormattedCounterArrayW!(
          _pdhGpuMemCounter,
          _pdhFmtLarge,
          bufSize,
          itemCount,
          buffer.cast<Void>(),
        );
        if (status2 != 0) return const GpuProcessVramBuckets();

        final items = buffer.cast<_PdhFmtCounterValueItemW>();
        final count = itemCount.value;
        final pidBytes = <int, int>{};
        final pidRegex = RegExp(r'^pid_(\d+)_');

        for (var i = 0; i < count; i++) {
          final item = items[i];
          if (item.cStatus != 0 || item.largeValue <= 0 || item.szName == nullptr) continue;
          final instName = item.szName.toDartString();
          final m = pidRegex.firstMatch(instName);
          if (m == null) continue;
          final pid = int.tryParse(m.group(1)!) ?? 0;
          if (pid <= 0) continue;
          pidBytes[pid] = (pidBytes[pid] ?? 0) + item.largeValue;
        }

        // Prune exited PIDs from cache
        _pidBucketCache.removeWhere((pid, _) => !pidBytes.containsKey(pid));

        double llama = 0, sd = 0, comfy = 0, other = 0;
        const gib = 1024.0 * 1024.0 * 1024.0;
        for (final entry in pidBytes.entries) {
          final bucket = _pidBucketCache.putIfAbsent(entry.key, () => _classifyPid(entry.key));
          final g = entry.value / gib;
          switch (bucket) {
            case 'llama-server':
              llama += g;
            case 'sd-server':
              sd += g;
            case 'comfyui':
              comfy += g;
            default:
              other += g;
          }
        }
        return GpuProcessVramBuckets(
          llamaServerGiB: llama,
          sdServerGiB: sd,
          comfyUiGiB: comfy,
          desktopOtherGiB: other,
        );
      } finally {
        calloc.free(buffer);
      }
    } finally {
      calloc.free(bufSize);
      calloc.free(itemCount);
    }
  }

  String _classifyPid(int pid) {
    if (_openProcess == null || _queryFullProcessImageNameW == null || _closeHandle == null) {
      return 'other';
    }
    final h = _openProcess!(_processQueryLimitedInformation, 0, pid);
    if (h == nullptr) return 'other';
    final buf = calloc<Uint16>(512);
    final size = calloc<Uint32>()..value = 512;
    try {
      if (_queryFullProcessImageNameW!(h, 0, buf.cast<Utf16>(), size) != 0) {
        final fullPath = buf.cast<Utf16>().toDartString().toLowerCase();
        if (fullPath.contains('llama-server')) return 'llama-server';
        if (fullPath.contains('sd-server')) return 'sd-server';
        if (fullPath.contains('comfyui') ||
            (fullPath.contains(r'\ai\') && fullPath.endsWith('python.exe')) ||
            fullPath.contains('python_embeded')) {
          return 'comfyui';
        }
        if (fullPath.endsWith(r'\python.exe') || fullPath.endsWith(r'\pythonw.exe')) {
          // Windows venv shims spawn the base C:\Python312\python.exe; inspect CommandLine once (cached by PID).
          try {
            final res = Process.runSync('powershell.exe', [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              '(Get-CimInstance Win32_Process -Filter "ProcessId=$pid").CommandLine',
            ]);
            final cmd = (res.stdout as String).toLowerCase();
            if (cmd.contains('comfyui') || cmd.contains('main.py')) {
              return 'comfyui';
            }
          } catch (_) {}
        }
      }
    } finally {
      _closeHandle!(h);
      calloc.free(buf);
      calloc.free(size);
    }
    return 'other';
  }

  DiskSpaceInfo _sampleDisk(String path, String label) {
    if (_kernel32 == null || _getDiskFreeSpaceExW == null) {
      return DiskSpaceInfo(drive: label);
    }
    final p = path.toNativeUtf16();
    final freeAvail = calloc<Uint64>();
    final total = calloc<Uint64>();
    final freeTotal = calloc<Uint64>();
    try {
      if (_getDiskFreeSpaceExW!(p, freeAvail, total, freeTotal) != 0) {
        const gib = 1024.0 * 1024.0 * 1024.0;
        return DiskSpaceInfo(
          drive: label,
          totalGiB: total.value / gib,
          freeGiB: freeAvail.value / gib,
        );
      }
    } finally {
      calloc.free(p);
      calloc.free(freeAvail);
      calloc.free(total);
      calloc.free(freeTotal);
    }
    return DiskSpaceInfo(drive: label);
  }

  ({
    String name,
    double vramUsedGiB,
    double vramTotalGiB,
    double gpuUtil,
    int tempC,
    double powerW,
    double powerLimitW,
    int gfxClock,
    int memClock,
    int fanPct,
  })? _nvidiaSmiFallback() {
    try {
      final res = Process.runSync('nvidia-smi', const [
        '--query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw,power.limit,clocks.gr,clocks.mem,fan.speed',
        '--format=csv,noheader,nounits',
      ]);
      if (res.exitCode != 0) return null;
      final parts = (res.stdout as String).trim().split(',').map((e) => e.trim()).toList();
      if (parts.length < 10) return null;
      return (
        name: parts[0].replaceFirst('NVIDIA GeForce ', ''),
        vramUsedGiB: (double.tryParse(parts[1]) ?? 0) / 1024.0,
        vramTotalGiB: (double.tryParse(parts[2]) ?? 16384) / 1024.0,
        gpuUtil: double.tryParse(parts[3]) ?? 0,
        tempC: int.tryParse(parts[4]) ?? 0,
        powerW: double.tryParse(parts[5]) ?? 0,
        powerLimitW: double.tryParse(parts[6]) ?? 320,
        gfxClock: int.tryParse(parts[7]) ?? 0,
        memClock: int.tryParse(parts[8]) ?? 0,
        fanPct: int.tryParse(parts[9]) ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  /// Closes the Windows PDH query handle and shuts down NVML cleanly.
  void dispose() {
    if (_pdhQuery != nullptr && _pdhCloseQuery != null) {
      _pdhCloseQuery!(_pdhQuery);
      _pdhQuery = nullptr;
      _pdhGpuMemCounter = nullptr;
    }
    if (_nvmlInitialized && _nvmlShutdown != null) {
      _nvmlShutdown!();
      _nvmlInitialized = false;
      _nvmlDevice = nullptr;
    }
    _pdh = null;
    _kernel32 = null;
    _initialized = false;
  }
}

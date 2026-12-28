/// Background Dart [Isolate] runner that samples Windows native FFI hardware
/// telemetry at 1 Hz without blocking the Flutter UI thread.
library;

import 'dart:async';
import 'dart:isolate';

import '../models.dart';
import 'windows_telemetry_ffi.dart';

/// Spawns and manages a background [Isolate] executing [WindowsTelemetryCollector]
/// every second and maintains a 60-sample rolling history buffer.
class TelemetryIsolateService {
  /// Maximum number of 1-second samples retained in [history].
  static const int maxSamples = 60;

  final _controller = StreamController<NativeTelemetrySample>.broadcast();
  final List<NativeTelemetrySample> _history = [];

  Isolate? _isolate;
  ReceivePort? _receivePort;
  SendPort? _controlPort;
  bool _running = false;

  /// Broadcast stream emitting each decoded [NativeTelemetrySample] at 1 Hz.
  Stream<NativeTelemetrySample> get stream => _controller.stream;

  /// Unmodifiable rolling window of up to [maxSamples] recent samples.
  List<NativeTelemetrySample> get history => List.unmodifiable(_history);

  /// Most recent hardware sample, or `null` before the first tick arrives.
  NativeTelemetrySample? get latest => _history.isEmpty ? null : _history.last;

  /// Spawns the background telemetry isolate if it is not already running.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    final rx = ReceivePort();
    _receivePort = rx;

    rx.listen((msg) {
      if (msg is SendPort) {
        _controlPort = msg;
      } else if (msg is Map<String, Object?>) {
        final sample = _decodeSample(msg);
        _history.add(sample);
        if (_history.length > maxSamples) {
          _history.removeAt(0);
        }
        if (!_controller.isClosed) {
          _controller.add(sample);
        }
      }
    });

    _isolate = await Isolate.spawn(_isolateEntry, rx.sendPort, debugName: 'WinTelemetryIsolate');
  }

  /// Signals the telemetry isolate to release native NVML/PDH handles and exits.
  void dispose() {
    _running = false;
    _controlPort?.send('stop');
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _receivePort?.close();
    _receivePort = null;
    _controller.close();
  }

  static void _isolateEntry(SendPort mainPort) {
    final cmdPort = ReceivePort();
    mainPort.send(cmdPort.sendPort);

    final collector = WindowsTelemetryCollector()..init();
    var stopped = false;

    void emit({bool forceDisk = false}) {
      if (stopped) return;
      try {
        final s = collector.sample(forceDisk: forceDisk);
        mainPort.send(_encodeSample(s));
      } catch (_) {
        // Keep isolate alive on transient WDDM/PDH hiccups.
      }
    }

    emit(forceDisk: true);
    final timer = Timer.periodic(const Duration(seconds: 1), (_) => emit());

    cmdPort.listen((msg) {
      if (msg == 'stop') {
        stopped = true;
        timer.cancel();
        collector.dispose();
        cmdPort.close();
      }
    });
  }

  static Map<String, Object?> _encodeSample(NativeTelemetrySample s) => {
        'ts': s.timestamp.millisecondsSinceEpoch,
        'gpuAvail': s.gpuAvailable,
        'gpuName': s.gpuName,
        'vramUsed': s.vramUsedGiB,
        'vramTotal': s.vramTotalGiB,
        'gpuUtil': s.gpuCoreUtilPercent,
        'memCtrl': s.gpuMemCtrlPercent,
        'temp': s.gpuTempC,
        'power': s.gpuPowerW,
        'powerLimit': s.gpuPowerLimitW,
        'gfxClk': s.gpuGraphicsClockMHz,
        'memClk': s.gpuMemClockMHz,
        'fan': s.gpuFanPercent,
        'bLlama': s.vramBuckets.llamaServerGiB,
        'bSd': s.vramBuckets.sdServerGiB,
        'bComfy': s.vramBuckets.comfyUiGiB,
        'bOther': s.vramBuckets.desktopOtherGiB,
        'ramTotal': s.ramTotalGiB,
        'ramUsed': s.ramUsedGiB,
        'ramAvail': s.ramAvailGiB,
        'commitTotal': s.commitTotalGiB,
        'commitAvail': s.commitAvailGiB,
        'cTotal': s.diskC.totalGiB,
        'cFree': s.diskC.freeGiB,
        'dTotal': s.diskD.totalGiB,
        'dFree': s.diskD.freeGiB,
      };

  static NativeTelemetrySample _decodeSample(Map<String, Object?> m) => NativeTelemetrySample(
        timestamp: DateTime.fromMillisecondsSinceEpoch((m['ts'] as int?) ?? 0),
        gpuAvailable: (m['gpuAvail'] as bool?) ?? false,
        gpuName: (m['gpuName'] as String?) ?? 'RTX 4080 SUPER',
        vramUsedGiB: (m['vramUsed'] as double?) ?? 0,
        vramTotalGiB: (m['vramTotal'] as double?) ?? 16,
        gpuCoreUtilPercent: (m['gpuUtil'] as double?) ?? 0,
        gpuMemCtrlPercent: (m['memCtrl'] as double?) ?? 0,
        gpuTempC: (m['temp'] as int?) ?? 0,
        gpuPowerW: (m['power'] as double?) ?? 0,
        gpuPowerLimitW: (m['powerLimit'] as double?) ?? 320,
        gpuGraphicsClockMHz: (m['gfxClk'] as int?) ?? 0,
        gpuMemClockMHz: (m['memClk'] as int?) ?? 0,
        gpuFanPercent: (m['fan'] as int?) ?? 0,
        vramBuckets: GpuProcessVramBuckets(
          llamaServerGiB: (m['bLlama'] as double?) ?? 0,
          sdServerGiB: (m['bSd'] as double?) ?? 0,
          comfyUiGiB: (m['bComfy'] as double?) ?? 0,
          desktopOtherGiB: (m['bOther'] as double?) ?? 0,
        ),
        ramTotalGiB: (m['ramTotal'] as double?) ?? 0,
        ramUsedGiB: (m['ramUsed'] as double?) ?? 0,
        ramAvailGiB: (m['ramAvail'] as double?) ?? 0,
        commitTotalGiB: (m['commitTotal'] as double?) ?? 0,
        commitAvailGiB: (m['commitAvail'] as double?) ?? 0,
        diskC: DiskSpaceInfo(drive: 'C:', totalGiB: (m['cTotal'] as double?) ?? 0, freeGiB: (m['cFree'] as double?) ?? 0),
        diskD: DiskSpaceInfo(drive: 'D:', totalGiB: (m['dTotal'] as double?) ?? 0, freeGiB: (m['dFree'] as double?) ?? 0),
      );
}

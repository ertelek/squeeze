import 'dart:io';
import 'package:flutter/services.dart';
import 'package:squeeze_platform/squeeze_platform.dart';

class ResourceSample {
  const ResourceSample({
    this.availableMemory,
    this.memoryThreshold,
    this.lowMemory = false,
    this.thermalStatus,
    this.cpuHeadroom,
    this.availableStorage,
  });

  final int? availableMemory;
  final int? memoryThreshold;
  final bool lowMemory;
  final int? thermalStatus;
  final double? cpuHeadroom;
  final int? availableStorage;

  factory ResourceSample.fromMap(Map<dynamic, dynamic> map) {
    final cpu = (map['cpuHeadroom'] as num?)?.toDouble();
    return ResourceSample(
      availableMemory: (map['availableMemory'] as num?)?.toInt(),
      memoryThreshold: (map['memoryThreshold'] as num?)?.toInt(),
      lowMemory: map['lowMemory'] == true,
      thermalStatus: (map['thermalStatus'] as num?)?.toInt(),
      cpuHeadroom: cpu != null && cpu.isFinite && cpu >= 0 && cpu <= 100
          ? cpu
          : null,
      availableStorage: (map['availableStorage'] as num?)?.toInt(),
    );
  }
}

/// Hysteresis prevents oscillation. Idle-only baselines avoid treating the
/// encoder's own CPU demand as another app competing for resources.
class ResourceGuard {
  ResourceGuard({this.samplesToWait = 3, this.samplesToResume = 3});

  final int samplesToWait;
  final int samplesToResume;
  double? _idleCpu;
  double? _idleMemory;
  int _cpuSamples = 0;
  int _memorySamples = 0;
  int _bad = 0;
  int _good = 0;
  String? _waiting;

  String? get waitingReason => _waiting;
  bool get needsIdleConfirmation => _bad > 0;

  static String? hardPressure(ResourceSample sample) {
    if (sample.lowMemory ||
        (sample.availableMemory != null &&
            sample.memoryThreshold != null &&
            sample.memoryThreshold! > 0 &&
            sample.availableMemory! <= sample.memoryThreshold!)) {
      return 'Waiting until your phone has more memory';
    }
    // Android PowerManager.THERMAL_STATUS_SEVERE is 3.
    if ((sample.thermalStatus ?? 0) >= 3) {
      return 'Waiting for your phone to cool down';
    }
    return null;
  }

  /// During an encode, consider only hard OS pressure, not CPU headroom.
  String? observe(ResourceSample sample, {required bool encoding}) {
    final hard = hardPressure(sample);
    if (hard != null) {
      _waiting = hard;
      _bad = 0;
      _good = 0;
      return _waiting;
    }
    if (encoding) return _waiting;

    final cpu = sample.cpuHeadroom;
    final memory = sample.availableMemory?.toDouble();
    final threshold = sample.memoryThreshold;
    final cpuBusy = cpu != null &&
        _cpuSamples >= 3 &&
        _idleCpu != null &&
        cpu < 20 &&
        cpu < _idleCpu! - 20;
    final memoryBusy = memory != null &&
        threshold != null &&
        threshold > 0 &&
        _memorySamples >= 3 &&
        _idleMemory != null &&
        memory < threshold * 1.5 &&
        memory < _idleMemory! * 0.6;
    if (cpuBusy || memoryBusy) {
      _bad++;
      _good = 0;
      if (_bad >= samplesToWait) {
        _waiting = 'Waiting until your phone is less busy';
      }
      return _waiting;
    }

    _bad = 0;
    if (_waiting != null) {
      // Unavailable readings are not evidence of recovery.
      if (sample.thermalStatus == null && memory == null && cpu == null) {
        return _waiting;
      }
      _good++;
      if (_good < samplesToResume) return _waiting;
      _waiting = null;
      _good = 0;
    }
    if (cpu != null) {
      _idleCpu = _idleCpu == null ? cpu : _idleCpu! * 0.85 + cpu * 0.15;
      _cpuSamples++;
    }
    if (memory != null && memory >= 0) {
      _idleMemory = _idleMemory == null
          ? memory
          : _idleMemory! * 0.85 + memory * 0.15;
      _memorySamples++;
    }
    return null;
  }

  static bool hasStagingSpace(ResourceSample sample, int inputBytes) {
    const reserve = 64 * 1024 * 1024;
    final available = sample.availableStorage;
    return available == null || available >= inputBytes + reserve;
  }
}

class DeviceResourceMonitor {
  static const _channel = SqueezePlatform.resources;

  Future<ResourceSample> sample() async {
    if (!Platform.isAndroid) return const ResourceSample();
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('sample');
      return ResourceSample.fromMap(result ?? {});
    } on PlatformException {
      return const ResourceSample();
    } on MissingPluginException {
      return const ResourceSample();
    }
  }
}

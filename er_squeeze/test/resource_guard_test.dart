import 'package:er_squeeze/services/resource_guard.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('normal low CPU headroom does not cause a permanent pause', () {
    final guard = ResourceGuard();
    for (var i = 0; i < 10; i++) {
      expect(guard.observe(const ResourceSample(cpuHeadroom: 8),
          encoding: false), isNull);
    }
  });

  test('sustained unusual idle pressure pauses, recovery has hysteresis', () {
    final guard = ResourceGuard();
    for (var i = 0; i < 3; i++) {
      guard.observe(const ResourceSample(cpuHeadroom: 70), encoding: false);
    }
    const busy = ResourceSample(cpuHeadroom: 5);
    expect(guard.observe(busy, encoding: false), isNull);
    expect(guard.needsIdleConfirmation, isTrue);
    expect(guard.observe(busy, encoding: false), isNull);
    expect(guard.observe(busy, encoding: false), isNotNull);
    const recovered = ResourceSample(cpuHeadroom: 60);
    expect(guard.observe(recovered, encoding: false), isNotNull);
    expect(guard.observe(recovered, encoding: false), isNotNull);
    expect(guard.observe(recovered, encoding: false), isNull);
  });

  test('encoder CPU demand alone never cancels encoding', () {
    final guard = ResourceGuard();
    for (var i = 0; i < 4; i++) {
      guard.observe(const ResourceSample(cpuHeadroom: 80), encoding: false);
    }
    for (var i = 0; i < 10; i++) {
      expect(guard.observe(const ResourceSample(cpuHeadroom: 1),
          encoding: true), isNull);
    }
    expect(guard.observe(const ResourceSample(lowMemory: true),
        encoding: true), isNotNull);
  });

  test('hard thermal pressure overrides a normal baseline', () {
    final guard = ResourceGuard();
    expect(guard.observe(const ResourceSample(thermalStatus: 3),
        encoding: true), isNotNull);
    expect(guard.observe(const ResourceSample(), encoding: false), isNotNull);
  });

  test('storage preflight reserves additional space', () {
    expect(ResourceGuard.hasStagingSpace(
        const ResourceSample(availableStorage: 100), 100), isFalse);
    expect(ResourceGuard.hasStagingSpace(
        const ResourceSample(availableStorage: 128 * 1024 * 1024), 100), isTrue);
  });

  test('unsupported CPU readings are unknown, not zero capacity', () {
    expect(ResourceSample.fromMap({'cpuHeadroom': double.nan}).cpuHeadroom,
        isNull);
    expect(ResourceSample.fromMap({'cpuHeadroom': -1}).cpuHeadroom, isNull);
  });
}

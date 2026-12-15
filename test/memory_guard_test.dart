import 'package:lain_romaji_api/service/memory_guard.dart';
import 'package:test/test.dart';

void main() {
  group('memory snapshot', () {
    test('reads resident size and the host budget', () {
      final snapshot = parseMemorySnapshot(
        status: 'Name:\tdart\nVmRSS:\t  204800 kB\n',
        meminfo: 'MemTotal:       16384000 kB\n'
            'MemAvailable:    1048576 kB\n',
      );
      expect(snapshot.rssBytes, 200 * 1024 * 1024);
      expect(snapshot.availableBytes, 1024 * 1024 * 1024);
      expect(snapshot.limitBytes, 0);
    });

    test('a cgroup ceiling caps what is left of the host budget', () {
      final snapshot = parseMemorySnapshot(
        status: 'VmRSS:\t  1024 kB\n',
        meminfo: 'MemAvailable:    2097152 kB\n',
        cgroupMax: '1073741824',
        cgroupCurrent: '786432000',
      );
      expect(snapshot.limitBytes, 1024 * 1024 * 1024);
      expect(snapshot.availableBytes, 1024 * 1024 * 1024 - 786432000);
    });

    test('an unlimited cgroup keeps the host budget', () {
      final snapshot = parseMemorySnapshot(
        status: 'VmRSS:\t  1024 kB\n',
        meminfo: 'MemAvailable:     524288 kB\n',
        cgroupMax: 'max',
        cgroupCurrent: '1024',
      );
      expect(snapshot.limitBytes, 0);
      expect(snapshot.availableBytes, 512 * 1024 * 1024);
    });

    test('cgroup v1 reports unlimited as a huge number', () {
      final snapshot = parseMemorySnapshot(
        status: null,
        meminfo: null,
        cgroupMax: '9223372036854771712',
        cgroupCurrent: '0',
      );
      expect(snapshot.limitBytes, 0);
      expect(snapshot.availableBytes, 0);
      expect(snapshot.rssBytes, 0);
    });

    test('an exhausted cgroup reports nothing available', () {
      final snapshot = parseMemorySnapshot(
        status: 'VmRSS:\t  1024 kB\n',
        meminfo: 'MemAvailable:    2097152 kB\n',
        cgroupMax: '536870912',
        cgroupCurrent: '530000000',
      );
      expect(snapshot.availableBytes, 536870912 - 530000000);
      expect(snapshot.availableBytes, lessThan(16 * 1024 * 1024));
    });
  });
}

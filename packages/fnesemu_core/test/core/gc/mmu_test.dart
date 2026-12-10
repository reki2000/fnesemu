import 'package:fnesemu_core/src/core/gc/cpu/mmu.dart';
import 'package:test/test.dart';

void main() {
  test('a data BAT maps the locked cache at 0xe0000000', () {
    final mmu = GekkoMmu();
    mmu.bats[14] = 0xe00001fe; // DBAT3U: 0xe0000000, 16 MiB, supervisor
    mmu.bats[15] = 0xe0000002; // DBAT3L: physical 0xe0000000
    mmu.update(0x10); // data translation on, supervisor
    expect(mmu.data(0xe0000000), 0xe0000000);
    expect(mmu.data(0xe0003ffc), 0xe0003ffc);
    expect(mmu.data(0xd0000000), -1);
  });
}

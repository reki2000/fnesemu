// Runs programs of pseudo-random instructions of the EE on the PS2 cores of
// both packages, and compares what they leave in the memory.
import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/core_provider.dart';
import 'package:fnesemu_core_silica/fnesemu_core_silica.dart';
import 'package:test/test.dart';

const _entry = 0x100000;

// where the program works, and where it leaves its registers after the mark
const _work = 0x200000, _results = 0x201000;
const _mark = [0x51711ca0, 0x0badcafe, 0x7e57ab1e, 0x600dda7a];

const _base = 26, _temp = 27, _count = 25;

int _r(int s, int t, int d, int sa, int f) =>
    s << 21 | t << 16 | d << 11 | sa << 6 | f;
int _i(int code, int s, int t, int imm) =>
    code << 26 | s << 21 | t << 16 | imm.toUnsigned(16);

List<int> _constant(int reg, int value) =>
    [_i(15, 0, reg, value >>> 16), _i(13, reg, reg, value)];

/// a register that the instructions of the program use
int _reg(Random random) => 8 + random.nextInt(8);

int _integer(Random random) {
  final s = _reg(random), t = _reg(random), d = _reg(random);
  final imm = random.nextInt(65536), n = random.nextInt(32);
  const registers = [
    0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2a, 0x2b, 0x2d, 0x2f, //
    0x0a, 0x0b, 0x04, 0x06, 0x07, 0x14, 0x16, 0x17,
  ];
  const shifts = [0x00, 0x02, 0x03, 0x38, 0x3a, 0x3b, 0x3c, 0x3e, 0x3f];
  const immediates = [9, 10, 11, 12, 13, 14, 15, 25];
  const products = [0x18, 0x19, 0x1a, 0x1b];
  const moves = [0x10, 0x12];
  return switch (random.nextInt(6)) {
    0 || 1 => _r(s, t, d, 0, registers[random.nextInt(registers.length)]),
    2 => _r(0, t, d, n, shifts[random.nextInt(shifts.length)]),
    3 => _i(immediates[random.nextInt(immediates.length)], s, t, imm),
    4 => _r(s, t, 0, 0, products[random.nextInt(products.length)]),
    _ => _r(0, 0, d, 0, moves[random.nextInt(moves.length)]),
  };
}

int _memory(Random random) {
  final t = _reg(random), offset = random.nextInt(512);
  return switch (random.nextInt(16)) {
    0 => _i(32, _base, t, offset),
    1 => _i(36, _base, t, offset),
    2 => _i(33, _base, t, offset & ~1),
    3 => _i(37, _base, t, offset & ~1),
    4 => _i(35, _base, t, offset & ~3),
    5 => _i(39, _base, t, offset & ~3),
    6 => _i(55, _base, t, offset & ~7),
    7 => _i(30, _base, t, offset),
    8 => _i(40, _base, t, offset),
    9 => _i(41, _base, t, offset & ~1),
    10 => _i(43, _base, t, offset & ~3),
    11 => _i(63, _base, t, offset & ~7),
    12 => _i(31, _base, t, offset),
    // LDL, LDR, LWL, LWR, SDL, SDR, SWL and SWR
    13 => _i(const [26, 27, 34, 38][random.nextInt(4)], _base, t, offset),
    _ => _i(const [44, 45, 42, 46][random.nextInt(4)], _base, t, offset),
  };
}

int _packed(Random random) {
  final s = _reg(random), t = _reg(random), d = _reg(random);
  final n = random.nextInt(32);
  const forms = [
    // MMI0
    (0x12, 0x08), (0x13, 0x08), (0x16, 0x08), (0x17, 0x08), //
    (0x1a, 0x08), (0x1b, 0x08),
    // MMI1
    (0x12, 0x28), (0x16, 0x28), (0x1a, 0x28), (0x1b, 0x28),
    // MMI2 and MMI3
    (0x0e, 0x09), (0x12, 0x09), (0x13, 0x09), (0x08, 0x09), (0x09, 0x09), //
    (0x0e, 0x29), (0x12, 0x29), (0x13, 0x29), (0x08, 0x29), (0x09, 0x29),
    // MADD, MADDU, MULT1, MULTU1, MADD1 and MADDU1
    (0, 0x00), (0, 0x01), (0, 0x18), (0, 0x19), (0, 0x20), (0, 0x21),
  ];
  const shifts = [0x34, 0x36, 0x3c, 0x3e, 0x3f];
  final op = switch (random.nextInt(8)) {
    0 => _r(0, t, d, n, shifts[random.nextInt(shifts.length)]),
    1 => _r(s, 0, d, 0, 0x04),
    // PREVH and PCPYH
    2 => _r(0, t, d, 0x1b, random.nextBool() ? 0x09 : 0x29),
    _ => switch (forms[random.nextInt(forms.length)]) {
        (final sa, final f) => _r(s, t, d, sa, f)
      },
  };
  return 28 << 26 | op;
}

int _single(Random random) {
  final s = random.nextInt(8), t = random.nextInt(8), d = random.nextInt(8);
  const functions = [
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x16, 0x18, 0x19, //
    0x1a, 0x1c, 0x1d, 0x1e, 0x1f, 0x24, 0x28, 0x29, 0x30, 0x32, 0x34, 0x36,
  ];
  return 17 << 26 |
      switch (random.nextInt(8)) {
        // MTC1, MFC1, CFC1 of FCR31, and CVT.S.W
        0 => _r(4, _reg(random), s, 0, 0),
        1 => _r(0, _reg(random), s, 0, 0),
        2 => _r(2, _reg(random), 31, 0, 0),
        3 => _r(20, 0, s, d, 0x20),
        _ => _r(16, t, s, d, functions[random.nextInt(functions.length)]),
      };
}

int _vector(Random random) {
  final s = random.nextInt(8), t = random.nextInt(8), d = random.nextInt(8);
  final fields = 16 | random.nextInt(16);
  return 18 << 26 |
      switch (random.nextInt(10)) {
        // QMFC2, QMTC2, CFC2 of the status and of the MAC flags
        0 => _r(1, _reg(random), s, 0, 0),
        1 => _r(5, _reg(random), s, 0, 0),
        2 => _r(2, _reg(random), 16 + random.nextInt(2), 0, 0),
        // the upper instructions, of which OPMSUB has fixed fields
        3 || 4 || 5 => _r(fields, t, s, d, random.nextInt(0x2e)),
        6 => _r(30, t, s, d, 0x2e),
        // the forms that write the accumulator, the conversions and the moves
        7 || 8 => _r(fields, t, s, random.nextInt(8), 0x3c | random.nextInt(4)),
        _ => _r(fields, t, s, 12, 0x3c | random.nextInt(2)),
      };
}

Uint8List _elf(List<int> code) {
  final elf = ByteData(84 + code.length * 4);
  void word(int at, int v) => elf.setUint32(at, v, Endian.little);
  word(0, 0x464c457f);
  elf
    ..setUint8(4, 1)
    ..setUint8(5, 1)
    ..setUint16(16, 2, Endian.little)
    ..setUint16(18, 8, Endian.little)
    ..setUint16(42, 32, Endian.little)
    ..setUint16(44, 1, Endian.little);
  word(24, _entry);
  word(28, 52);
  word(52, 1);
  word(56, 84);
  word(60, _entry);
  word(68, code.length * 4);
  word(72, code.length * 4);
  for (final (i, op) in code.indexed) {
    word(84 + i * 4, op);
  }
  return elf.buffer.asUint8List();
}

/// a program that runs [body] 100 times and then stores the registers
Uint8List _program(Random random, List<int> body) {
  final code = [
    // COP0, COP1 and COP2 usable
    ..._constant(_temp, 0x70000000), _r(4, _temp, 12, 0, 0) | 16 << 26,
    ..._constant(_base, _work),
    for (var r = 8; r < 16; r++) ..._constant(r, random.nextInt(1 << 32)),
    for (var f = 0; f < 8; f++) ...[
      // a number of moderate size
      ..._constant(_temp, (0x3c000000 + random.nextInt(0x08000000))),
      _r(4, _temp, f, 0, 0) | 17 << 26,
      _i(57, _base, f, 0x200 + f * 4),
    ],
    for (var v = 1; v < 8; v++) _i(54, _base, v, 0x200 + (v & 1) * 16),
    _i(9, 0, _count, 100),
    ...body,
    _i(9, _count, _count, -1),
    _i(5, _count, 0, -(body.length + 2)),
    0,
    ..._constant(_base, _results),
    for (final (i, v) in _mark.indexed) ...[
      ..._constant(_temp, v),
      _i(43, _base, _temp, i * 4),
    ],
    for (var r = 8; r < 16; r++) _i(31, _base, r, 16 + (r - 8) * 16),
    for (final (i, f) in const [0x10, 0x12].indexed) ...[
      _r(0, 0, _temp, 0, f),
      _i(63, _base, _temp, 144 + i * 8),
    ],
    for (var f = 0; f < 8; f++) _i(57, _base, f, 160 + f * 4),
    for (var v = 0; v < 8; v++) _i(62, _base, v, 192 + v * 16),
    0x1000ffff, 0,
  ];
  return _elf(code);
}

const _resultWords = 80;

/// What [elf] leaves after the mark, and in the memory that it works on.
Uint32List _run(Core core, Uint8List elf) {
  addTearDown(core.dispose);
  core.setRom(elf);
  for (var i = 0; i < 2; i++) {
    expect(core.runFrame(core.scanlinesInFrame).stopped, isFalse);
  }
  final state = core.saveState();
  final mark = Uint8List.sublistView(Uint32List.fromList(_mark));
  for (var at = 0; at + _resultWords * 4 <= state.length; at++) {
    if (state[at] != mark[0]) continue;
    var n = 1;
    while (n < 16 && state[at + n] == mark[n]) {
      n++;
    }
    if (n < 16) continue;
    final work = at - (_results - _work);
    return Uint32List.sublistView(Uint8List.fromList(
        [...state.sublist(at, at + _resultWords * 4), ...state.sublist(work, work + 0x220)]));
  }
  throw StateError('the program did not end');
}

void main() {
  final dart = installedCoreModules
      .firstWhere((m) => m.systems.any((s) => s.id == 'ps2'));
  registerSilicaCores();
  final silica = installedCoreModules
      .firstWhere((m) => m.systems.any((s) => s.id == 'ps2'));

  test('the controller of the app runs, saves and loads a core', () async {
    final pictures = <ImageBuffer>[];
    final controller = CoreController((_) {}, (_) {}, pictures.add, Sram());
    controller.debugger.setDebugView(true);
    final elf = _program(Random(0), [_i(9, 8, 8, 1)]);
    await controller.init('ps2', rom: elf);
    expect((await controller.benchmark(warmup: 1, measure: 3)).frames, 3);
    final state = await controller.saveState();
    await controller.init('ps2', rom: elf);
    await controller.loadState(state);
    expect(await controller.saveState(), state);
    expect(pictures, isNotEmpty);
  });

  final kinds = <String, int Function(Random)>{
    'integer': _integer,
    'memory': _memory,
    'packed integer': _packed,
    'COP1': _single,
    'COP2': _vector,
  };
  for (final MapEntry(key: name, value: make) in kinds.entries) {
    test('$name programs give the results of the Dart core', () {
      for (var seed = 0; seed < 12; seed++) {
        final random = Random(seed);
        final elf = _program(random, [
          for (var i = 0; i < 60; i++)
            random.nextInt(4) == 0 ? _integer(random) : make(random)
        ]);
        expect(_run(silica.create('ps2'), elf), _run(dart.create('ps2'), elf),
            reason: 'seed $seed');
      }
    });
  }
}

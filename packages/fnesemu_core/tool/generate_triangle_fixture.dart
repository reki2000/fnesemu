import 'dart:io';
import 'dart:typed_data';

/// Generates direct-boot input for core_headless bench. The first frame
/// submits one display list and the CPU then idles indefinitely.
Uint8List triangleFixture(int count, {bool textured = false, int offset = 0}) {
  if (count < 1 ||
      count > 8192 ||
      offset < 0 ||
      offset > 4094 ||
      offset.isOdd) {
    throw ArgumentError(
        'Expected 1..8192 triangles and an even offset in 0..4094');
  }
  const entry = 0x400, vertices = 0x800, list = 0x1000;
  final target = 0x100000 + offset;
  final data = ByteData(0x1000 + list - entry + (count + 5) * 8);
  data.setUint32(0, 0x80371240);
  data.setUint32(8, 0x80000000 + entry);
  void word(int address, int value) =>
      data.setUint32(0x1000 + address - entry, value);

  final program = [
    0x3c08a440, // VI
    0x24090002, 0xad090000, // 16-bit pixels
    0x3c090010, 0x35290000 | offset, 0xad090004,
    0x24090140, 0xad090008, 0xad090024, // stride and horizontal end
    0x240901e0, 0xad090028, // vertical end
    0x24090400, 0xad090030, 0xad090034, // unit scale
    0x3c08a400, // task descriptor in DMEM
    0x24090001, 0xad090fc0, // graphics
    0x24090000 | list, 0xad090ff0,
    0x3c08a404, 0x24090001, 0xad090010, // clear HALT
  ];
  program.add(0x08000000 | (entry ~/ 4 + program.length));
  program.add(0);
  for (var i = 0; i < program.length; i++) {
    word(entry + 4 * i, program[i]);
  }

  // Identity transform and the default 320 by 240 viewport.
  const xy = [0xffff0001, 0x00010001, 0xffffffff];
  const rgba = [0xff0000ff, 0x00ff00ff, 0x0000ffff];
  for (var i = 0; i < 3; i++) {
    word(vertices + i * 16, xy[i]);
    word(vertices + i * 16 + 12, rgba[i]);
  }
  var pc = list;
  void command(int op, int arg) {
    word(pc, op);
    word(pc + 4, arg);
    pc += 8;
  }

  command(0xff10013f, target);
  command(0xfc000000, (4 << 15) | (4 << 9)); // shade color and alpha
  // Sample the default zero tile while keeping the same visible colors.
  command(textured ? 0xbb000001 : 0xbb000000, 0xffffffff);
  command(0x04200000, vertices);
  for (var i = 0; i < count; i++) {
    command(0xbf000000, 0x00000a14);
  }
  command(0xb8000000, 0);
  return data.buffer.asUint8List();
}

void main(List<String> args) {
  if (args.length != 4 || !const ['shade', 'sample'].contains(args[2])) {
    throw ArgumentError('Expected FILE COUNT shade|sample OFFSET');
  }
  File(args[0]).writeAsBytesSync(triangleFixture(int.parse(args[1]),
      textured: args[2] == 'sample', offset: int.parse(args[3])));
}

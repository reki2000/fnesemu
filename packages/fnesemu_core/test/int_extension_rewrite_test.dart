@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('rewrites resolved integer expressions and imports once in the library',
      () async {
    final root = await Directory.systemTemp.createTemp('int_rewrite_');
    addTearDown(() => root.delete(recursive: true));
    final src = Directory('${root.path}/lib/src')..createSync(recursive: true);
    Directory('${src.path}/util').createSync();
    File('lib/src/util/int.dart').copySync('${src.path}/util/int.dart');
    final library = File('${src.path}/sample.dart')
      ..writeAsStringSync("library;\n\npart 'rows.dart';\n");
    const original = '''
part of 'sample.dart';

const fixed = 300 & 255;
int field(int x) => (x & 0x1f00) >> 8;
int nested(int x) => ((x & 255) | 16) & 127;
int signed(int x) => ((x >> 16) & 255).toSigned(8);
bool flag(int x) => ((x >> 7) & 1) != 0;
bool high(int x) => (x & (1 << 7)) != 0;
bool set(int x) => x & 0x8000 == 0x8000;
bool clear(int x) => x & 0x80 != 0x80;
bool dynamicFlag(int x, int i) => x & (1 << i) != 0;
bool same(int x, int want) => x & 1 == want;
bool lowCheck(int x) => x & 3 == 3;
const flagMask = 1 << 10;
bool named(int x) => x & flagMask != 0;
int extract(int x) => (x >> 12).mask3;
int logical(int x) => x >>> 7;
int scale(int x) => x << 4;
int bitMask(int i) => 1 << i;
int low(int x) => x & ((1 << 12) - 1);
String byte(int x) => (x & 255).toRadixString(16).padLeft(2, '0');
String decimal(int x) => x.toString().padLeft(2, '0');
int annotated(int x) => x & /* byte */ 255;
''';
    final part = File('${src.path}/rows.dart')..writeAsStringSync(original);

    Future<void> run({bool write = false}) async {
      final result = await Process.run(
          Platform.resolvedExecutable,
          [
            '--packages=${File('.dart_tool/package_config.json').absolute.path}',
            File('tool/int_extension_rewrite.dart').absolute.path,
            if (write) '--write',
            if (write) '--shifts',
            '--details',
            'lib/src/rows.dart',
          ],
          workingDirectory: root.path);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      if (!write) {
        expect(result.stdout, contains('review fixed-shift'));
        expect(result.stdout, contains('named-bit-flag'));
      }
    }

    await run();
    expect(part.readAsStringSync(), original);
    expect(library.readAsStringSync(), isNot(contains('import')));
    await run(write: true);
    final output = part.readAsStringSync();
    for (final fragment in [
      'const fixed = 300 & 255;',
      '(x >> 8).mask5',
      '((x & 255) | 16).mask7',
      '(x >> 16).rel8',
      'x.bit7',
      'x.bit15',
      '!x.bit7',
      'x.bit(i)',
      'x.mask1 == want',
      'x.mask2 == 3',
      'x & flagMask != 0',
      'x.shr12.mask3',
      'x >>> 7',
      'x.shl4',
      '1 << i',
      'x.mask12',
      'x.x2',
      'x.d2z',
      'x & /* byte */ 255',
    ]) {
      expect(output, contains(fragment), reason: output);
    }
    expect('x.bit7'.allMatches(output), hasLength(3));
    expect(output, isNot(contains('import')));
    expect("import 'util/int.dart';".allMatches(library.readAsStringSync()),
        hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 2)));
}

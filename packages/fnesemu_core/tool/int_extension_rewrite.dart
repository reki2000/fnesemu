import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/diagnostic/diagnostic.dart';
import 'package:analyzer/file_system/overlay_file_system.dart';
import 'package:analyzer/file_system/physical_file_system.dart';

/// Finds conservative opportunities to use fnesemu_core's Int extensions.
/// Run from the core package. Use --details for individual expressions.
/// Fixed shifts are review-only unless --shifts is set. Pass --write to apply
/// a single non-overlapping pass, then run again to see newly exposed matches.
Future<void> main(List<String> args) async {
  final write = args.contains('--write');
  if (args.any((arg) =>
      arg.startsWith('--') &&
      !const ['--write', '--details', '--shifts'].contains(arg))) {
    throw ArgumentError(
        'Usage: int_extension_rewrite.dart [--write] [--details] [--shifts] [files...]');
  }
  final paths = args.where((arg) => !arg.startsWith('--')).toList();
  final pathContext = PhysicalResourceProvider.INSTANCE.pathContext;
  final root = Directory.current;
  final srcRoot = pathContext.normalize(pathContext.join(root.path, 'lib', 'src'));
  final intSource = pathContext.normalize(pathContext.join(srcRoot, 'util', 'int.dart'));
  final files = paths.isEmpty
      ? Directory(srcRoot)
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .map((file) => pathContext.normalize(file.absolute.path))
          .toList()
      : paths.map((path) => pathContext.normalize(File(path).absolute.path)).toList();
  files.removeWhere((path) => path == intSource);
  final collection = AnalysisContextCollection(includedPaths: [srcRoot]);
  final totals = <String, int>{};
  final reviews = <String, int>{};
  final skippedTotals = <String, int>{};
  final staged = <String, String>{};
  final importScheduled = <String>{};
  final libraryUnits = <String, ResolvedUnitResult>{};
  var changedFiles = 0;
  var candidateFiles = 0;
  for (final path in files) {
    final result =
        await collection.contextFor(path).currentSession.getResolvedUnit(path);
    if (result is! ResolvedUnitResult) continue;
    final libraryPath = result.libraryElement.firstFragment.source.fullName;
    final libraryResult = libraryPath == path
        ? result
        : await collection
            .contextFor(libraryPath)
            .currentSession
            .getResolvedUnit(libraryPath);
    if (libraryResult is! ResolvedUnitResult) {
      skippedTotals.update('library-unresolved', (value) => value + 1,
          ifAbsent: () => 1);
      continue;
    }
    libraryUnits[libraryPath] = libraryResult;
    final intImports = libraryResult.libraryFragment.libraryImports
        .where((directive) =>
            directive.importedLibrary?.firstFragment.source.fullName ==
            intSource)
        .toList();
    final blockedImport = intImports.any((directive) =>
        directive.prefix != null || directive.combinators.isNotEmpty);
    if (blockedImport) {
      skippedTotals.update(
          'int-import-prefixed-or-combined', (value) => value + 1,
          ifAbsent: () => 1);
      continue;
    }
    final importNeeded = intImports.isEmpty;
    if (importNeeded && libraryPath == intSource) {
      skippedTotals.update('utility-source', (value) => value + 1,
          ifAbsent: () => 1);
      continue;
    }
    if (args.contains('--details')) stdout.writeln(path);
    final visitor = _WithShifts(result.unit, result.content,
        args.contains('--shifts'), args.contains('--details'));
    result.unit.accept(visitor);
    for (final entry in visitor.reviews.entries) {
      reviews.update(entry.key, (v) => v + entry.value,
          ifAbsent: () => entry.value);
    }
    for (final entry in visitor.skipped.entries) {
      skippedTotals.update(entry.key, (value) => value + entry.value,
          ifAbsent: () => entry.value);
    }
    if (visitor.edits.isEmpty) continue;
    candidateFiles++;
    for (final entry in visitor.counts.entries) {
      totals.update(entry.key, (value) => value + entry.value,
          ifAbsent: () => entry.value);
    }
    stdout.writeln('$path: ${visitor.edits.length} candidate(s)');
    if (write) {
      final source = result.content;
      final edits = visitor.edits..sort((a, b) => b.offset.compareTo(a.offset));
      var updated = source;
      var limit = source.length;
      for (final edit in edits) {
        if (edit.offset + edit.length > limit) {
          throw StateError("Overlapping edits in $path");
        }
        limit = edit.offset;
        updated = updated.replaceRange(
            edit.offset, edit.offset + edit.length, edit.text);
      }
      staged[path] = updated;
      if (importNeeded) importScheduled.add(libraryPath);
    }
  }
  if (write) {
    for (final libraryPath in importScheduled) {
      final libraryResult = libraryUnits[libraryPath]!;
      final libSource = staged[libraryPath] ?? libraryResult.content;
      final relativeImport = _relativeImport(libraryPath, intSource);
      final importEdit =
          _importEdit(libraryResult.unit, libSource, relativeImport);
      staged[libraryPath] = libSource.replaceRange(
          importEdit.offset, importEdit.offset, importEdit.text);
    }
    if (!await _validate(staged, srcRoot)) {
      stderr.writeln('No files written.');
      exitCode = 1;
    } else {
      for (final entry in staged.entries) {
        await File(entry.key).writeAsString(entry.value);
        changedFiles++;
      }
    }
  }
  await collection.dispose();
  stdout.writeln(write
      ? 'Changed $changedFiles file(s)'
      : 'Found $candidateFiles file(s)');
  for (final entry in totals.entries) {
    stdout.writeln('${entry.key}: ${entry.value}');
  }
  for (final entry in reviews.entries) {
    stdout.writeln('review ${entry.key}: ${entry.value}');
  }
  for (final entry in skippedTotals.entries) {
    stdout.writeln('skipped ${entry.key}: ${entry.value}');
  }
}

String _relativeImport(String fromFile, String targetFile) {
  final sep = RegExp(r'[/\\]');
  final from = fromFile.split(sep)..removeLast();
  final target = targetFile.split(sep);
  var common = 0;
  while (common < from.length &&
      common < target.length &&
      from[common] == target[common]) {
    common++;
  }
  return List.filled(from.length - common, '..')
      .followedBy(target.skip(common))
      .join('/');
}

_Edit _importEdit(CompilationUnit unit, String source, String uri) {
  final imports = unit.directives.whereType<ImportDirective>().toList();
  ImportDirective? before;
  for (final directive in imports) {
    final value = directive.uri.stringValue;
    if (value != null &&
        !value.startsWith('dart:') &&
        !value.startsWith('package:') &&
        value.compareTo(uri) > 0) {
      before = directive;
      break;
    }
  }
  final line = "import '$uri';";
  if (before != null) return _Edit(before.offset, 0, '$line\n');
  if (imports.isNotEmpty) {
    final last = imports.last;
    final gap = last.uri.stringValue!.contains(':') ? '\n' : '';
    final end = source.indexOf('\n', last.end);
    if (end >= 0 && end < (last.endToken.next?.offset ?? source.length)) {
      return _Edit(end + 1, 0, '$gap$line\n');
    }
    return _Edit(last.end, 0, '\n$gap$line\n');
  }
  final first = unit.directives.firstOrNull;
  if (first is LibraryDirective) return _Edit(first.end, 0, '\n\n$line');
  return _Edit(first?.offset ?? unit.offset, 0, '$line\n\n');
}

// Resolve each changed library with all edits visible, including edits to parts.
// A new import can introduce an ambiguous extension in an untouched sibling.
Future<bool> _validate(Map<String, String> staged, String root) async {
  if (staged.isEmpty) return true;
  final overlay = OverlayResourceProvider(PhysicalResourceProvider.INSTANCE);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  for (final entry in staged.entries) {
    overlay.setOverlay(entry.key,
        content: entry.value, modificationStamp: stamp);
  }
  final check = AnalysisContextCollection(
    includedPaths: [root],
    resourceProvider: overlay,
  );
  try {
    final checked = <String>{};
    for (final path in staged.keys) {
      if (checked.contains(path)) continue;
      final session = check.contextFor(path).currentSession;
      final result = await session.getResolvedLibraryContaining(path);
      if (result is! ResolvedLibraryResult) {
        stderr.writeln('Cannot resolve $path');
        return false;
      }
      for (final unit in result.units) {
        checked.add(unit.path);
        for (final diagnostic in unit.diagnostics) {
          if (diagnostic.severity == Severity.error) {
            stderr.writeln(
                '${unit.path}:${unit.lineInfo.getLocation(diagnostic.offset)} ${diagnostic.message}');
            return false;
          }
        }
      }
    }
    return true;
  } finally {
    await check.dispose();
  }
}

class _Edit {
  const _Edit(this.offset, this.length, this.text);
  final int offset;
  final int length;
  final String text;
}

// Keep numeric shifts available for review even when they are not requested
// for writing. Prefer a larger extraction or bit test over a nested shift.
class _WithShifts extends _Candidates {
  _WithShifts(super.unit, super.source, this.includeShifts, this.details);
  final bool includeShifts;
  final bool details;
  final reviews = <String, int>{};

  void review(String reason, AstNode node, [String? replacement]) {
    reviews.update(reason, (v) => v + 1, ifAbsent: () => 1);
    if (details) {
      final line = unit.lineInfo.getLocation(node.offset).lineNumber;
      stdout.writeln(
          '  L$line [$reason] ${text(node)}${replacement == null ? '' : ' => $replacement'}');
    }
  }

  @override
  void add(String rule, AstNode node, String replacement) {
    if (details) {
      final line = unit.lineInfo.getLocation(node.offset).lineNumber;
      stdout.writeln('  L$line [$rule] ${text(node)} => $replacement');
    }
    super.add(rule, node, replacement);
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    final before = edits.length;
    super.visitBinaryExpression(node);
    final op = node.operator.lexeme;
    if (edits.length != before ||
        !const ['<<', '>>', '>>>'].contains(op) ||
        node.leftOperand.staticType?.isDartCoreInt != true) {
      return;
    }
    if (op == '>>>') {
      skip('logical-shift');
      return;
    }
    final left = node.leftOperand.unParenthesized;
    final right = node.rightOperand.unParenthesized;
    if (node.inConstantContext || !_noComments(node)) {
      skip(node.inConstantContext ? 'constant-shift' : 'comment-shift');
      return;
    }
    if (left is IntegerLiteral ||
        right is! IntegerLiteral ||
        right.value == null) {
      skip(left is IntegerLiteral ? 'literal-shift-base' : 'variable-shift');
      return;
    }
    final n = right.value!;
    final leftShift = op == '<<';
    if (n < 1 ||
        n > 31 ||
        n == 30 ||
        (leftShift && const [18, 26, 27].contains(n))) {
      skip('missing-shift-getter');
      return;
    }
    final getter = '${leftShift ? 'shl' : 'shr'}$n';
    final replacement = '${_receiver(left)}.$getter';
    final parent = node.parent;
    // Parentheses around the receiver of a mask getter become redundant.
    final target = parent is ParenthesizedExpression &&
            parent.parent is PropertyAccess &&
            _noComments(parent)
        ? parent
        : node;
    if (includeShifts) {
      add(getter, target, replacement);
    } else {
      review('fixed-shift', target, replacement);
    }
  }
}

class _Candidates extends RecursiveAstVisitor<void> {
  _Candidates(this.unit, this.source);
  final CompilationUnit unit;
  final String source;
  final edits = <_Edit>[];
  final counts = <String, int>{};

  final skipped = <String, int>{};

  void skip(String reason) =>
      skipped.update(reason, (value) => value + 1, ifAbsent: () => 1);

  void add(String rule, AstNode node, String replacement) {
    edits.add(_Edit(node.offset, node.length, replacement));
    counts.update(rule, (value) => value + 1, ifAbsent: () => 1);
  }

  String text(AstNode node) => source.substring(node.offset, node.end);

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (node.inConstantContext || !_noComments(node)) {
      if (node.operator.lexeme == '&') {
        skip(node.inConstantContext ? 'constant-mask' : 'comment-mask');
      }
      super.visitBinaryExpression(node);
      return;
    }
    // A masked bit test may use a constant expression such as (1 << 7).
    if ((node.operator.lexeme == '!=' || node.operator.lexeme == '==') &&
        node.leftOperand.unParenthesized is BinaryExpression) {
      final check = node.leftOperand.unParenthesized;
      if (check is BinaryExpression &&
          check.operator.lexeme == '&' &&
          check.leftOperand.staticType?.isDartCoreInt == true) {
        final mask = _integerValue(check.rightOperand);
        final compare = _integerValue(node.rightOperand);
        final dynamicShift = check.rightOperand.unParenthesized;
        if (mask == null &&
            compare == 0 &&
            dynamicShift is BinaryExpression &&
            dynamicShift.operator.lexeme == '<<' &&
            _integerValue(dynamicShift.leftOperand) == 1 &&
            dynamicShift.rightOperand.staticType?.isDartCoreInt == true) {
          final flag =
              '${_receiver(check.leftOperand)}.bit(${text(dynamicShift.rightOperand)})';
          add('bit-dynamic', node,
              node.operator.lexeme == '==' ? '!$flag' : flag);
          return;
        }
        if (check.rightOperand is SimpleIdentifier && mask == null) {
          final identifier = check.rightOperand as SimpleIdentifier;
          final element = identifier.element;
          final variable = element is GetterElement
              ? element.variable
              : element is VariableElement
                  ? element
                  : null;
          final constant = variable?.computeConstantValue()?.toIntValue();
          if (constant != null &&
              constant > 0 &&
              constant.bitLength <= 32 &&
              constant == 1 << (constant.bitLength - 1)) {
            skip('named-bit-flag');
          }
        }
        if (mask != null &&
            mask > 0 &&
            mask.bitLength <= 32 &&
            mask == 1 << (mask.bitLength - 1) &&
            (compare == 0 || compare == mask)) {
          var index = mask.bitLength - 1;
          var receiver = check.leftOperand.unParenthesized;
          if (receiver is BinaryExpression &&
              receiver.operator.lexeme == '>>' &&
              receiver.leftOperand.staticType?.isDartCoreInt == true) {
            final shift = _integerValue(receiver.rightOperand);
            if (shift != null && shift >= 0 && index + shift < 32) {
              index += shift;
              receiver = receiver.leftOperand;
            }
          }
          final flag = '${_receiver(receiver)}.bit$index';
          final setComparison = compare == mask;
          final positive =
              node.operator.lexeme == '!=' ? !setComparison : setComparison;
          add('bit$index', node, positive ? flag : '!$flag');
          return;
        }
      }
    }
    if (node.staticType?.isDartCoreInt != true) {
      super.visitBinaryExpression(node);
      return;
    }
    if (node.operator.lexeme == '>>' &&
        _integerValue(node.rightOperand) != null) {
      final shift = _integerValue(node.rightOperand)!;
      final masked = node.leftOperand.unParenthesized;
      if (masked is BinaryExpression &&
          masked.operator.lexeme == '<<' &&
          _integerValue(masked.rightOperand) == shift) {
        skip('shift-pair-platform');
      }
      if (shift > 0 &&
          shift <= 24 &&
          masked is BinaryExpression &&
          masked.operator.lexeme == '&' &&
          _integerValue(masked.rightOperand) != null &&
          masked.leftOperand.staticType?.isDartCoreInt == true &&
          !_hasParentComment(node)) {
        final mask = _integerValue(masked.rightOperand);
        final bits = mask == null ? null : _maskBits(mask >> shift);
        if (mask != null &&
            bits != null &&
            bits + shift <= 32 &&
            mask == ((1 << bits) - 1) << shift) {
          add('shift-mask$bits', node,
              '(${_receiver(masked.leftOperand)} >> $shift).mask$bits');
          return;
        }
      }
    }
    if (node.operator.lexeme == '-') {
      final lowExpression = node.leftOperand.unParenthesized;
      final signExpression = node.rightOperand.unParenthesized;
      if (lowExpression is! BinaryExpression ||
          signExpression is! BinaryExpression) {
        super.visitBinaryExpression(node);
        return;
      }
      final low = lowExpression;
      final sign = signExpression;
      if (low.operator.lexeme == '&' &&
          sign.operator.lexeme == '&' &&
          _integerValue(low.rightOperand) == 0x7f &&
          _integerValue(sign.rightOperand) == 0x80 &&
          low.leftOperand is SimpleIdentifier &&
          sign.leftOperand is SimpleIdentifier &&
          (low.leftOperand as SimpleIdentifier).element ==
              (sign.leftOperand as SimpleIdentifier).element &&
          ((low.leftOperand as SimpleIdentifier).element
                  is LocalVariableElement ||
              (low.leftOperand as SimpleIdentifier).element
                  is FormalParameterElement) &&
          low.leftOperand.staticType?.isDartCoreInt == true) {
        add('rel8', node, '${_receiver(low.leftOperand)}.rel8');
        return;
      }
    }
    final right = node.rightOperand;
    if (node.operator.lexeme == '&' && _integerValue(right) != null) {
      final mask = _integerValue(right);
      final left = node.leftOperand;
      if (mask != null && left.staticType?.isDartCoreInt == true) {
        final bits = _maskBits(mask);
        if (bits == null) skip('non-low-mask');
        if (bits != null) {
          add('mask$bits', node, '${_receiver(left)}.mask$bits');
          return;
        }
      }
    }
    super.visitBinaryExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    if (target != null &&
        !node.inConstantContext &&
        _noComments(node) &&
        !node.isCascaded &&
        !node.isNullAware) {
      final args = node.argumentList.arguments;
      final name = node.methodName.name;
      if (name == 'padLeft' &&
          args.length == 2 &&
          args.last is SimpleStringLiteral &&
          target is MethodInvocation &&
          !target.isCascaded &&
          !target.isNullAware &&
          target.target?.staticType?.isDartCoreInt == true) {
        final width = _integerValue(args.first);
        final fill = (args.last as SimpleStringLiteral).value;
        final value = target.target!.unParenthesized;
        final inner = target.argumentList.arguments;
        if (target.methodName.name == 'toString' &&
            inner.isEmpty &&
            (width == 2 || width == 3 || width == 4 && fill == ' ') &&
            (fill == '0' || fill == ' ')) {
          final getter = 'd$width${fill == '0' ? 'z' : ''}';
          add(getter, node, '${_receiver(value)}.$getter');
          return;
        }
        if (target.methodName.name == 'toRadixString' &&
            inner.length == 1 &&
            _integerValue(inner.first) == 16 &&
            fill == '0' &&
            width != null &&
            const [2, 4, 6, 8].contains(width) &&
            value is BinaryExpression &&
            value.operator.lexeme == '&' &&
            value.leftOperand.staticType?.isDartCoreInt == true &&
            _integerValue(value.rightOperand) == (1 << (width * 4)) - 1) {
          add('x$width', node, '${_receiver(value.leftOperand)}.x$width');
          return;
        }
      }
      if (target.staticType?.isDartCoreInt == true && args.length == 1) {
        final n = _integerValue(args.single);
        if (name == 'toRadixString' && n == 16) {
          add('hex', node, '${_receiver(target)}.hex');
          return;
        }
        if (name == 'toSigned') {
          if (n != null &&
              const [4, 8, 9, 10, 11, 12, 13, 14, 15, 16, 24, 28].contains(n)) {
            var value = target.unParenthesized;
            if (value is BinaryExpression &&
                value.operator.lexeme == '&' &&
                value.leftOperand.staticType?.isDartCoreInt == true &&
                _integerValue(value.rightOperand) == (1 << n) - 1) {
              value = value.leftOperand.unParenthesized;
            }
            add('rel$n', node, '${_receiver(value)}.rel$n');
            return;
          }
          skip('signed-width-or-platform');
        }
      }
    }
    super.visitMethodInvocation(node);
  }

  bool _noComments(AstNode node) => !RegExp(r'//|/\*').hasMatch(text(node));

  bool _hasParentComment(AstNode node) =>
      RegExp(r'//|/\*').hasMatch(text(node.parent!));

  int? _maskBits(int mask) {
    for (final bits in const [
      1,
      2,
      3,
      4,
      5,
      6,
      7,
      8,
      9,
      10,
      11,
      12,
      13,
      14,
      15,
      16,
      24,
      26,
      32
    ]) {
      if (mask == (1 << bits) - 1) return bits;
    }
    return null;
  }

  int? _integerValue(AstNode argument) {
    if (argument is! Expression) return null;
    final expression = argument.unParenthesized;
    if (expression is IntegerLiteral) return expression.value;
    if (expression is PrefixExpression && expression.operator.lexeme == '-') {
      final value = _integerValue(expression.operand);
      return value == null ? null : -value;
    }
    if (expression is BinaryExpression) {
      final left = _integerValue(expression.leftOperand);
      final right = _integerValue(expression.rightOperand);
      if (left == null ||
          right == null ||
          left < 0 ||
          right < 0 ||
          left > 0xffffffff ||
          right > 0xffffffff) {
        return null;
      }
      switch (expression.operator.lexeme) {
        case '<<':
          return right < 32 && left.bitLength + right <= 32
              ? left << right
              : null;
        case '|':
          return left | right;
        case '&':
          return left & right;
        case '+':
          return left + right;
        case '-':
          return left - right;
        case '*':
          return left.bitLength + right.bitLength <= 32 ? left * right : null;
      }
    }
    return null;
  }

  String _receiver(Expression expression) {
    final value = text(expression);
    if (expression is Identifier ||
        expression is PrefixedIdentifier ||
        expression is PropertyAccess ||
        expression is IndexExpression ||
        expression is MethodInvocation ||
        expression is ParenthesizedExpression) {
      return value;
    }
    return '($value)';
  }
}

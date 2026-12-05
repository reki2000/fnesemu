import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:fnesemu_core/app_api.dart';
import 'pad_binding.dart';
import 'pad_input.dart';

/// Floating action keys in the same staggered rows as a physical keyboard,
/// each showing the button of the core on its key ([PadBinding]). The start
/// and select keys (Enter and Shift) are shown to the left of Z when space
/// allows. A row ends at its last bound key.
class VirtualPadWidget extends StatelessWidget {
  final CoreController controller;
  final PadInput input;
  const VirtualPadWidget(
      {super.key, required this.controller, required this.input});
  static const rows = ['12345', 'QWERT', 'ASDFGH', 'ZXC'];
  static const keyWidth = 36.4;
  static const keyHeight = 57.2;
  static const gap = 12.0;

  @override
  Widget build(BuildContext context) {
    final buttons =
        PadBinding.buttonsByKey(controller.controls, controller.axes);
    // the keys of each row up to its last bound one
    String bound(String row) {
      var end = row.length;
      while (end > 0 && buttons[row[end - 1]] == null) {
        end--;
      }
      return row.substring(0, end);
    }

    final colors = Theme.of(context).colorScheme;
    Widget padKey(String caption, PadButton button) {
      return ListenableBuilder(
          listenable: input,
          builder: (_, __) => Tooltip(
                message: '$caption: ${button.name}',
                child: Material(
                  color: input.pressed.contains(button)
                      ? colors.primary
                      : colors.surfaceContainerHigh.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(6),
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) =>
                        input.setSource((button, event.pointer), {button}),
                    onPointerUp: (event) =>
                        input.setSource((button, event.pointer), {}),
                    onPointerCancel: (event) =>
                        input.setSource((button, event.pointer), {}),
                    child: Container(
                        key: ValueKey('action-key-$caption'),
                        constraints: const BoxConstraints(minWidth: keyWidth),
                        width: button.name.length == 1 ? keyWidth : null,
                        height: keyHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Stack(alignment: Alignment.center, children: [
                          Text(button.name,
                              style: TextStyle(
                                  fontSize: 15.6,
                                  color: input.pressed.contains(button)
                                      ? colors.onPrimary
                                      : colors.onSurface)),
                          Positioned(
                              top: 2,
                              left: 0,
                              child: Text(caption,
                                  style: TextStyle(
                                      fontSize: 11.7,
                                      color: input.pressed.contains(button)
                                          ? colors.onPrimary
                                          : colors.onSurfaceVariant))),
                        ])),
                  ),
                ),
              ));
    }

    Widget key(String letter) {
      final button = buttons[letter];
      if (button == null) {
        return const SizedBox(width: keyWidth, height: keyHeight);
      }
      return padKey(letter, button);
    }

    final systemKeys = <Widget>[
      for (final caption in ['Shift', 'Enter'])
        if (buttons[caption] != null) padKey(caption, buttons[caption]!),
    ];
    // Keep the Z row aligned with the staggered rows even when a core uses
    // a multi-letter action label that widens one of the upper rows.
    double rowWidth(String letters, int row) {
      var width = row * keyWidth / 2 + (letters.length - 1) * gap;
      for (final letter in letters.split('')) {
        final name = buttons[letter]?.name ?? '';
        if (name.length <= 1) {
          width += keyWidth;
        } else {
          final painter = TextPainter(
              text: TextSpan(
                  text: name,
                  style: DefaultTextStyle.of(context)
                      .style
                      .copyWith(fontSize: 15.6)),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context))
            ..layout();
          width += math.max(keyWidth, painter.width + 8);
          painter.dispose();
        }
      }
      return width;
    }

    final upper = [for (final row in rows.take(3)) bound(row)];
    final bottom = bound(rows[3]);
    final upperWidth = [
      for (final (i, row) in upper.indexed) rowWidth(row, i)
    ].reduce(math.max);
    final bottomInset = math.max(0.0, upperWidth - rowWidth(bottom, 3));
    return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ...upper.asMap().entries.map((row) => Padding(
                        padding: EdgeInsets.only(
                            left: row.key * keyWidth / 2,
                            top: row.key == 0 ? 0 : gap),
                        child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: gap,
                            children: row.value.split('').map(key).toList()))),
                  ])),
          Padding(
              padding: EdgeInsets.only(top: gap, right: bottomInset),
              child: Wrap(
                  textDirection: TextDirection.rtl,
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: gap,
                            children: bottom.split('').map(key).toList())),
                    if (systemKeys.isNotEmpty)
                      FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: gap,
                              children: systemKeys)),
                  ])),
        ]);
  }
}

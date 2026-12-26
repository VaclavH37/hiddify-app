import 'package:flutter/material.dart';
import 'package:hiddify/core/theme/rayn_palette.dart';
import 'package:hiddify/core/theme/rayn_spacing.dart';
import 'package:hiddify/core/theme/rayn_typography.dart';

/// Inline page title used by Settings, About, the location picker and the
/// inbox, in place of a Material [AppBar]. Scrolls with the content.
///
/// [leading] is an optional widget rendered to the left of the title (a back
/// arrow on sub-pages). [trailing] is a list of actions rendered as a Row on
/// the right. There is no subtitle slot any more: every page had one and
/// every one restated its title.
class RaynPageHeader extends StatelessWidget {
  const RaynPageHeader({
    super.key,
    required this.title,
    this.leading,
    this.trailing = const [],
    this.padding = const EdgeInsets.fromLTRB(RaynSpacing.xl, RaynSpacing.xl, RaynSpacing.xl, RaynSpacing.lg),
  });

  final String title;
  final Widget? leading;
  final List<Widget> trailing;

  /// Pages whose scroll view already carries the horizontal margin pass a
  /// vertical-only padding here.
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final palette = context.rayn;
    return Padding(
      padding: padding,
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: RaynSpacing.sm)],
          Expanded(
            child: _WholeWordTitle(title, style: RaynTypography.display.copyWith(color: palette.textPrimary)),
          ),
          if (trailing.isNotEmpty) ...[
            const SizedBox(width: RaynSpacing.md),
            // No gap between them: each action is a 48 dp button with its own
            // padding, and the title needs the room.
            Row(mainAxisSize: MainAxisSize.min, children: trailing),
          ],
        ],
      ),
    );
  }
}

/// A title that wraps between words but never inside one. Beside the location
/// picker's three actions, [Text] broke "Location" into "Locatio" and "n" on a
/// common phone. When the longest word doesn't fit, the title shrinks until it
/// does.
class _WholeWordTitle extends StatelessWidget {
  const _WholeWordTitle(this.title, {required this.style});

  final String title;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final text = Text(title, style: style);
    // Measured as Text will draw it: over the inherited style, at the user's
    // text size, and bold when the system asks for bold text.
    var measured = DefaultTextStyle.of(context).style.merge(style);
    if (MediaQuery.boldTextOf(context)) measured = measured.merge(const TextStyle(fontWeight: FontWeight.bold));
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: title, style: measured),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final longestWord = painter.minIntrinsicWidth.ceilToDouble();
        painter.dispose();
        if (longestWord <= constraints.maxWidth) return text;
        return FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: SizedBox(width: longestWord, child: text),
        );
      },
    );
  }
}

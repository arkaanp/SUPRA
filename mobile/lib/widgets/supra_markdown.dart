import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../theme/app_theme.dart';

/// Lightweight, scannable Markdown renderer for SUPRA assistant messages
/// and AI condition summaries.
///
/// Supports `#`–`####` headings, bullets (`-`, `*`, `•`, including indented
/// sub-bullets), numbered lists (`1.`), horizontal rules (`---`), inline
/// `**bold**`, `*italic*` / `_italic_`, `` `code` ``, and clickable
/// `[label](https://...)` links without leaking raw URLs or syntax tokens.
class SupraMarkdownBody extends StatelessWidget {
  const SupraMarkdownBody({
    super.key,
    required this.text,
    this.isLightOnDark = false,
    this.fontSize = 13.5,
  });

  final String text;
  final bool isLightOnDark;
  final double fontSize;

  static final RegExp _headingPattern = RegExp(r'^(#{1,4})\s+(.+)$');
  static final RegExp _bulletPattern = RegExp(r'^(\s*)[-*•]\s+(.+)$');
  static final RegExp _numberedPattern = RegExp(r'^(\s*)(\d+)\.\s+(.+)$');
  static final RegExp _rulePattern = RegExp(r'^\s*[-_*]{3,}\s*$');

  // Matches Markdown links, bold, inline code, or italic tokens in order.
  static final RegExp _inlineToken = RegExp(
    r'\[([^\]]+)\]\((https://[^\s)]+)\)'
    r'|\*\*(.+?)\*\*'
    r'|`([^`]+)`'
    r'|\*([^*\n]+)\*'
    r'|(?<![\w])_([^_\n]+)_(?![\w])',
  );

  @override
  Widget build(BuildContext context) {
    final baseColor = isLightOnDark ? Colors.white : const Color(0xFF0F172A);
    final mutedColor = isLightOnDark
        ? Colors.white.withValues(alpha: 0.8)
        : SupraTheme.textSecondary;
    final accentColor = isLightOnDark ? Colors.white : SupraTheme.brand;
    final lines = text.replaceAll('\r\n', '\n').split('\n');
    final children = <Widget>[];

    for (var i = 0; i < lines.length; i++) {
      final rawLine = lines[i];
      final trimmed = rawLine.trim();

      if (trimmed.isEmpty) {
        if (children.isNotEmpty) {
          children.add(const SizedBox(height: 6));
        }
        continue;
      }

      if (_rulePattern.hasMatch(trimmed)) {
        children.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Divider(
              height: 1,
              color: isLightOnDark
                  ? Colors.white.withValues(alpha: 0.25)
                  : const Color(0xFFE2E8F0),
            ),
          ),
        );
        continue;
      }

      final headingMatch = _headingPattern.firstMatch(trimmed);
      if (headingMatch != null) {
        final level = headingMatch.group(1)!.length;
        final title = headingMatch.group(2)!.trim();
        final headingSize = switch (level) {
          1 => fontSize + 2.5,
          2 => fontSize + 1.5,
          _ => fontSize + 0.5,
        };
        children.add(
          Padding(
            padding: EdgeInsets.only(top: children.isEmpty ? 0 : 6, bottom: 2),
            child: Text.rich(
              TextSpan(
                children: _parseInline(
                  context,
                  title,
                  baseColor: accentColor,
                  mutedColor: mutedColor,
                  accentColor: accentColor,
                  baseWeight: FontWeight.w800,
                ),
                style: TextStyle(
                  fontSize: headingSize,
                  fontWeight: FontWeight.w800,
                  height: 1.3,
                  color: accentColor,
                ),
              ),
            ),
          ),
        );
        continue;
      }

      final bulletMatch = _bulletPattern.firstMatch(rawLine);
      if (bulletMatch != null) {
        final indent = (bulletMatch.group(1)?.length ?? 0) >= 2 ? 16.0 : 4.0;
        final content = bulletMatch.group(2)!.trim();
        children.add(
          Padding(
            padding: EdgeInsets.only(left: indent, top: 2, bottom: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  indent > 4 ? '◦ ' : '• ',
                  style: TextStyle(
                    color: isLightOnDark ? Colors.white70 : accentColor,
                    fontWeight: FontWeight.w800,
                    fontSize: fontSize,
                    height: 1.35,
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: _parseInline(
                        context,
                        content,
                        baseColor: baseColor,
                        mutedColor: mutedColor,
                        accentColor: accentColor,
                      ),
                      style: TextStyle(
                        fontSize: fontSize,
                        height: 1.4,
                        color: baseColor,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }

      final numberedMatch = _numberedPattern.firstMatch(rawLine);
      if (numberedMatch != null) {
        final indent = (numberedMatch.group(1)?.length ?? 0) >= 2 ? 16.0 : 4.0;
        final numLabel = '${numberedMatch.group(2)}. ';
        final content = numberedMatch.group(3)!.trim();
        children.add(
          Padding(
            padding: EdgeInsets.only(left: indent, top: 2, bottom: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  numLabel,
                  style: TextStyle(
                    color: isLightOnDark ? Colors.white70 : accentColor,
                    fontWeight: FontWeight.w700,
                    fontSize: fontSize,
                    height: 1.4,
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: _parseInline(
                        context,
                        content,
                        baseColor: baseColor,
                        mutedColor: mutedColor,
                        accentColor: accentColor,
                      ),
                      style: TextStyle(
                        fontSize: fontSize,
                        height: 1.4,
                        color: baseColor,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }

      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text.rich(
            TextSpan(
              children: _parseInline(
                context,
                trimmed,
                baseColor: baseColor,
                mutedColor: mutedColor,
                accentColor: accentColor,
              ),
              style: TextStyle(
                fontSize: fontSize,
                height: 1.4,
                color: baseColor,
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  List<InlineSpan> _parseInline(
    BuildContext context,
    String line, {
    required Color baseColor,
    required Color mutedColor,
    required Color accentColor,
    FontWeight baseWeight = FontWeight.w400,
  }) {
    final spans = <InlineSpan>[];
    var cursor = 0;

    for (final match in _inlineToken.allMatches(line)) {
      if (match.start > cursor) {
        spans.add(
          TextSpan(
            text: line.substring(cursor, match.start),
            style: TextStyle(fontWeight: baseWeight, color: baseColor),
          ),
        );
      }

      final linkLabel = match.group(1);
      final linkUrl = match.group(2);
      final boldText = match.group(3);
      final codeText = match.group(4);
      final italicStar = match.group(5);
      final italicUnder = match.group(6);

      if (linkLabel != null && linkUrl != null) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: InkWell(
              onTap: () => _openHttpsLink(context, linkUrl),
              borderRadius: BorderRadius.circular(4),
              child: Text(
                linkLabel,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w600,
                  color: isLightOnDark ? Colors.white : SupraTheme.brand,
                  decoration: TextDecoration.underline,
                  decorationColor: isLightOnDark
                      ? Colors.white70
                      : SupraTheme.brand,
                ),
              ),
            ),
          ),
        );
      } else if (boldText != null) {
        spans.add(
          TextSpan(
            text: boldText,
            style: TextStyle(fontWeight: FontWeight.w700, color: baseColor),
          ),
        );
      } else if (codeText != null) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: isLightOnDark
                    ? Colors.white.withValues(alpha: 0.16)
                    : const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                codeText,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: fontSize - 1.5,
                  color: baseColor,
                ),
              ),
            ),
          ),
        );
      } else if (italicStar != null || italicUnder != null) {
        final italicContent = italicStar ?? italicUnder!;
        spans.add(
          TextSpan(
            text: italicContent,
            style: TextStyle(
              fontStyle: FontStyle.italic,
              fontSize: italicContent.startsWith('(')
                  ? fontSize - 1.5
                  : fontSize,
              color: mutedColor,
            ),
          ),
        );
      }

      cursor = match.end;
    }

    if (cursor < line.length) {
      spans.add(
        TextSpan(
          text: line.substring(cursor),
          style: TextStyle(fontWeight: baseWeight, color: baseColor),
        ),
      );
    }

    return spans;
  }

  Future<void> _openHttpsLink(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        messenger?.showSnackBar(
          const SnackBar(content: Text('Could not open article link.')),
        );
      }
    } catch (_) {
      messenger?.showSnackBar(
        const SnackBar(content: Text('Could not open article link.')),
      );
    }
  }
}

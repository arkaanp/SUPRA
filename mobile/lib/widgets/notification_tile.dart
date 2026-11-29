import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/notification.dart';
import '../theme/app_theme.dart';
import '../utils/formatters.dart';

/// One proactive notification row (Agent 2 output).
class NotificationTile extends StatelessWidget {
  final AppNotification notification;
  final VoidCallback? onTap;
  final VoidCallback? onReadNews;
  final VoidCallback? onToggleRead;
  final ValueChanged<bool>? onSelectionChanged;
  final bool selected, actionsEnabled;

  const NotificationTile({
    super.key,
    required this.notification,
    this.onTap,
    this.onReadNews,
    this.onToggleRead,
    this.onSelectionChanged,
    this.selected = false,
    this.actionsEnabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final severity = notification.severity;
    final isVerifiedNews =
        notification.sourceUrl != null &&
        notification.sourceUrl!.trim().isNotEmpty;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        leading: SizedBox(
          width: onSelectionChanged == null ? 10 : 58,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (onSelectionChanged != null)
                Semantics(
                  label: 'Select alert: ${notification.title}',
                  child: Checkbox(
                    value: selected,
                    onChanged: actionsEnabled
                        ? (v) => onSelectionChanged!(v ?? false)
                        : null,
                  ),
                ),
              Tooltip(
                message: notification.isRead ? 'Read' : 'Unread',
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: notification.isRead
                        ? const Color(0xFFCBD5E1)
                        : SupraTheme.brand,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ],
          ),
        ),
        title: Row(
          children: [
            if (isVerifiedNews) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                margin: const EdgeInsets.only(right: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFDCFCE7),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: const Color(0xFF86EFAC)),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.newspaper_outlined,
                      size: 11,
                      color: Color(0xFF15803D),
                    ),
                    SizedBox(width: 3),
                    Text(
                      'PUBLISHER NEWS',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF15803D),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            Expanded(
              child: Text(
                notification.title,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13.5,
                  color: notification.isRead
                      ? const Color(0xFF475569)
                      : const Color(0xFF0F172A),
                ),
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 4),
            Text(
              SupraFormatters.cleanNotificationPreview(
                notification.messageBody,
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                color: notification.isRead
                    ? const Color(0xFF64748B)
                    : const Color(0xFF334155),
                height: 1.35,
              ),
            ),
            const SizedBox(height: 6),
            if (notification.expiresAt?.isBefore(DateTime.now()) == true)
              const Padding(
                padding: EdgeInsets.only(bottom: 4),
                child: Text(
                  'Expired report — kept for history',
                  style: TextStyle(fontSize: 11, color: Colors.grey),
                ),
              ),
            Wrap(
              spacing: 4,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (onToggleRead != null)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    onPressed: actionsEnabled ? onToggleRead : null,
                    icon: Icon(
                      notification.isRead
                          ? Icons.mark_email_unread_outlined
                          : Icons.mark_email_read_outlined,
                      size: 15,
                    ),
                    label: Text(
                      notification.isRead ? 'Mark unread' : 'Mark read',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                if (isVerifiedNews && onReadNews != null)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    icon: const Icon(Icons.article_outlined, size: 14),
                    label: const Text(
                      'Read article',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onPressed: onReadNews,
                  ),
                if (isVerifiedNews)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    icon: const Icon(Icons.open_in_new, size: 13),
                    label: const Text(
                      'Open source',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    onPressed: () async {
                      final uri = Uri.tryParse(notification.sourceUrl!);
                      if (uri == null ||
                          uri.scheme != 'https' ||
                          uri.host.isEmpty) {
                        return;
                      }
                      final messenger = ScaffoldMessenger.maybeOf(context);
                      try {
                        if (!await launchUrl(
                          uri,
                          mode: LaunchMode.externalApplication,
                        )) {
                          throw StateError('Source could not open');
                        }
                      } catch (_) {
                        messenger?.showSnackBar(
                          const SnackBar(
                            content: Text('Could not open source link.'),
                          ),
                        );
                      }
                    },
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: severity.color().withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${severity.label()} severity',
                    style: TextStyle(
                      color: severity.color(),
                      fontWeight: FontWeight.w700,
                      fontSize: 10,
                    ),
                  ),
                ),
                const Spacer(),
                Text(
                  notification.timeLabel,
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF94A3B8),
                  ),
                ),
              ],
            ),
          ],
        ),
        trailing: notification.isRead
            ? const Icon(
                Icons.check_circle_outline,
                color: Color(0xFF94A3B8),
                size: 18,
              )
            : null,
        onTap: onTap,
        onLongPress: actionsEnabled && onSelectionChanged != null
            ? () => onSelectionChanged!(!selected)
            : null,
      ),
    );
  }
}

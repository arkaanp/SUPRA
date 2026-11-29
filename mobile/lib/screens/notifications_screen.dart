import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:supra_mobile_ui/models/notification.dart';

import '../models/notification_preference.dart';
import '../utils/formatters.dart';
import '../widgets/news_severity_selector.dart';
import 'commutes_screen.dart';

import 'package:supra_mobile_ui/services/supra_api_service.dart';
import 'package:supra_mobile_ui/theme/app_theme.dart';
import 'package:supra_mobile_ui/widgets/notification_tile.dart';

/// Notifications inbox: Agent 2 proactive alerts with severity and read state.
class NotificationsScreen extends StatefulWidget {
  const NotificationsScreen({
    super.key,
    this.loadNotifications,
    this.saveNewsSeverity,
    this.initialPreferences,
    this.preferenceChanges,
    this.deleteReadAlerts,
    this.setReadState,
    this.markSelectedUnread,
    this.markAllReadAlerts,
  });
  final Future<List<AppNotification>> Function(String)? loadNotifications;
  final Future<NotificationPreference> Function(String)? saveNewsSeverity;
  final NotificationPreference? initialPreferences;
  final ValueListenable<NotificationPreference>? preferenceChanges;
  final Future<int> Function()? deleteReadAlerts;
  final Future<void> Function(String, bool)? setReadState;
  final Future<int> Function(List<String>)? markSelectedUnread;
  final Future<int> Function()? markAllReadAlerts;

  @override
  State<NotificationsScreen> createState() => _NotificationsScreenState();
}

class _NotificationsScreenState extends State<NotificationsScreen> {
  List<AppNotification> _items = [];
  bool _loading = true;
  String? _error;
  bool _checking = false;
  String? _checkStatus;
  String _newsMinimum = 'low';
  bool _savingFilter = false;
  bool _mutatingAlerts = false;
  final Set<String> _selectedIds = {};
  void _pruneSelection() {
    final visible = _visibleItems.map((n) => n.id).toSet();
    _selectedIds.retainAll(visible);
  }

  late NotificationPreference _preferences;
  late NotificationPreference _observedPreferences;
  String? _observedUser;
  Listenable get _preferenceSource =>
      widget.preferenceChanges ?? SupraService.instance;
  NotificationPreference get _storedPreferences =>
      widget.preferenceChanges?.value ?? SupraService.instance.preferences;
  List<AppNotification> get _visibleItems =>
      _items.where(_preferences.allowsNotification).toList();
  int _generation = 0;
  String _selectedFilter = 'all'; // 'all' | 'verified_news' | 'hazard'

  @override
  void initState() {
    super.initState();
    _observedPreferences = _storedPreferences;
    _observedUser = SupraService.instance.currentUser?.id;
    _preferences = widget.initialPreferences ?? _observedPreferences;
    _newsMinimum = _preferences.newsMinSeverity;
    _preferenceSource.addListener(_onPreferencesChanged);
    _refresh();
  }

  void _onPreferencesChanged() {
    if (!mounted) return;
    final next = _storedPreferences;
    final user = SupraService.instance.currentUser?.id;
    final accountChanged = user != _observedUser;
    if (!accountChanged &&
        mapEquals(next.toJson(), _observedPreferences.toJson())) {
      return;
    }
    setState(() {
      _observedPreferences = next;
      _observedUser = user;
      _preferences = next;
      _newsMinimum = next.newsMinSeverity;
      _generation++;
      if (accountChanged) {
        _items = [];
        _selectedIds.clear();
      }
      _pruneSelection();
    });
    if (!_savingFilter &&
        (!accountChanged || user != null || widget.preferenceChanges != null)) {
      unawaited(_refresh(showLoading: false));
    }
  }

  @override
  void didUpdateWidget(covariant NotificationsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferenceChanges != widget.preferenceChanges) {
      (oldWidget.preferenceChanges ?? SupraService.instance).removeListener(
        _onPreferencesChanged,
      );
      _preferenceSource.addListener(_onPreferencesChanged);
      _onPreferencesChanged();
    }
  }

  @override
  void dispose() {
    _preferenceSource.removeListener(_onPreferencesChanged);
    super.dispose();
  }

  Future<void> _refresh({bool showLoading = true}) async {
    final generation = ++_generation;
    setState(() {
      if (showLoading) _loading = true;
      _error = null;
    });
    try {
      final items =
          await (widget.loadNotifications?.call(_newsMinimum) ??
              SupraService.instance.getNotifications(
                newsMinSeverity: _newsMinimum,
              ));
      if (mounted && generation == _generation) {
        setState(() {
          _items = List<AppNotification>.of(items);
          _pruneSelection();
        });
      }
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _error = '$error');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _saveSeverity(String severity) async {
    final previous = _preferences;
    setState(() {
      _newsMinimum = severity;
      _preferences = _preferences.copyWith(newsMinSeverity: severity);
      _savingFilter = true;
    });
    try {
      final prefs =
          await (widget.saveNewsSeverity ??
              SupraService.instance.updateNewsSeverity)(severity);
      if (mounted) {
        setState(() {
          _preferences = prefs;
          _newsMinimum = prefs.newsMinSeverity;
        });
        await _refresh();
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _preferences = previous;
          _newsMinimum = previous.newsMinSeverity;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save news filter: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _savingFilter = false);
    }
  }

  Future<void> _setReadState(String id, bool read) async {
    if (_mutatingAlerts) return;
    setState(() => _mutatingAlerts = true);
    try {
      if (widget.setReadState != null) {
        await widget.setReadState!(id, read);
      } else if (read) {
        await SupraService.instance.markNotificationRead(id);
      } else {
        await SupraService.instance.markNotificationUnread(id);
      }
      if (!mounted) return;
      setState(
        () => _items = _items
            .map((n) => n.id == id ? n.copyWith(isRead: read) : n)
            .toList(),
      );
      await _refresh(showLoading: false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Could not mark alert ${read ? "read" : "unread"}: $error',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _mutatingAlerts = false);
    }
  }

  Future<void> _markRead([String? id]) async {
    if (id != null) return _setReadState(id, true);
    if (_mutatingAlerts) return;
    setState(() => _mutatingAlerts = true);
    try {
      await (widget.markAllReadAlerts ?? SupraService.instance.markAllRead)();
      if (!mounted) return;
      setState(
        () => _items = _items
            .map(
              (n) => _preferences.allowsNotification(n)
                  ? n.copyWith(isRead: true)
                  : n,
            )
            .toList(),
      );
      await _refresh(showLoading: false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not mark all read: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _mutatingAlerts = false);
    }
  }

  Future<void> _markSelectedUnread() async {
    final ids = _visibleItems
        .where((n) => _selectedIds.contains(n.id))
        .map((n) => n.id)
        .toList();
    if (_mutatingAlerts || ids.isEmpty) return;
    setState(() => _mutatingAlerts = true);
    try {
      await (widget.markSelectedUnread ??
          SupraService.instance.markNotificationsUnread)(ids);
      if (!mounted) return;
      final selected = ids.toSet();
      setState(() {
        _items = _items
            .map((n) => selected.contains(n.id) ? n.copyWith(isRead: false) : n)
            .toList();
        _selectedIds.clear();
      });
      await _refresh(showLoading: false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not mark selected alerts unread: $error'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _mutatingAlerts = false);
    }
  }

  Future<void> _deleteRead() async {
    if (_mutatingAlerts) return;
    setState(() => _mutatingAlerts = true);
    try {
      final count =
          await (widget.deleteReadAlerts ??
              SupraService.instance.deleteReadNotifications)();
      if (!mounted) return;
      setState(() {
        _items = _items.where((item) => !item.isRead).toList();
        _pruneSelection();
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              count == 0
                  ? 'No read alerts to delete.'
                  : 'Deleted $count read alert${count == 1 ? "" : "s"}.',
            ),
          ),
        );
      await _refresh(showLoading: false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Could not delete read alerts: $error')),
          );
      }
    } finally {
      if (mounted) setState(() => _mutatingAlerts = false);
    }
  }

  void _showNotificationReader(AppNotification item) {
    if (!item.isRead) unawaited(_markRead(item.id));
    final isNews = item.sourceUrl != null && item.sourceUrl!.trim().isNotEmpty;
    final cleanBody = SupraFormatters.cleanNotificationPreview(
      item.messageBody,
    );
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFFCBD5E1),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: isNews
                            ? const Color(0xFFDCFCE7)
                            : item.severity.color().withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: isNews
                              ? const Color(0xFF86EFAC)
                              : item.severity.color().withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isNews
                                ? Icons.newspaper_outlined
                                : Icons.warning_amber_rounded,
                            size: 13,
                            color: isNews
                                ? const Color(0xFF15803D)
                                : item.severity.color(),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            isNews
                                ? 'PUBLISHER REPORT'
                                : '${item.severity.label().toUpperCase()} ALERT',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: isNews
                                  ? const Color(0xFF15803D)
                                  : item.severity.color(),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    Text(
                      item.timeLabel,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF64748B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  item.title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0F172A),
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Text(
                    cleanBody,
                    style: const TextStyle(
                      fontSize: 13,
                      color: Color(0xFF334155),
                      height: 1.45,
                    ),
                  ),
                ),
                if (isNews) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Icon(
                        Icons.link_rounded,
                        size: 15,
                        color: SupraTheme.brand,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Source: ${SupraFormatters.extractHost(item.sourceUrl!)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFF475569),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Close'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: SupraTheme.brand,
                            foregroundColor: Colors.white,
                          ),
                          icon: const Icon(Icons.open_in_new, size: 15),
                          label: const Text('Open Source'),
                          onPressed: () async {
                            final uri = Uri.tryParse(item.sourceUrl!);
                            if (uri == null ||
                                uri.scheme != 'https' ||
                                uri.host.isEmpty) {
                              return;
                            }
                            final messenger = ScaffoldMessenger.maybeOf(ctx);
                            try {
                              if (!await launchUrl(
                                uri,
                                mode: LaunchMode.externalApplication,
                              )) {
                                throw StateError('Could not launch');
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
                      ),
                    ],
                  ),
                ] else ...[
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Close'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showAlertPreferencesSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => const _AlertPreferencesSheet(),
    );
    if (mounted) {
      _onPreferencesChanged();
      await _refresh(showLoading: false);
    }
  }

  int get unreadCount => _visibleItems.where((n) => !n.isRead).length;

  Future<void> _checkNow() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final result = await SupraService.instance.evaluateAlerts();
      if (mounted) {
        setState(
          () => _checkStatus =
              'Due-trip check queued. Pull to refresh for completed alerts. '
              '${result['scheduler_enabled'] == true ? 'Scheduled checks enabled.' : 'Scheduled checks disabled on server.'} '
              '${result['news_configured'] == true ? '' : 'News feed not configured.'}',
        );
      }
      if (mounted) await _refresh();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleItems = _visibleItems;
    final verifiedNewsCount = visibleItems
        .where((n) => n.sourceUrl != null && n.sourceUrl!.trim().isNotEmpty)
        .length;
    final filteredItems = (switch (_selectedFilter) {
      'verified_news' =>
        visibleItems
            .where((n) => n.sourceUrl != null && n.sourceUrl!.trim().isNotEmpty)
            .toList(),
      'hazard' =>
        visibleItems
            .where((n) => n.sourceUrl == null || n.sourceUrl!.trim().isEmpty)
            .toList(),
      _ => visibleItems,
    }).where((n) => n.meetsNewsMinimum(_newsMinimum)).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Alerts & News'),
        actions: [
          IconButton(
            tooltip: 'Alert preferences',
            icon: const Icon(Icons.tune),
            onPressed: _showAlertPreferencesSheet,
          ),
          IconButton(
            tooltip: 'Check due trips & news now',
            onPressed: _checking ? null : _checkNow,
            icon: const Icon(Icons.radar),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _mutatingAlerts || unreadCount == 0
                        ? null
                        : () => unawaited(_markRead()),
                    icon: const Icon(Icons.done_all, size: 18),
                    label: const Text('Mark all read'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _mutatingAlerts
                        ? null
                        : () => unawaited(_deleteRead()),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: const Text('Delete read alerts'),
                  ),
                  if (_selectedIds.isNotEmpty) ...[
                    FilledButton.tonalIcon(
                      onPressed:
                          _mutatingAlerts ||
                              !visibleItems.any(
                                (n) => _selectedIds.contains(n.id) && n.isRead,
                              )
                          ? null
                          : () => unawaited(_markSelectedUnread()),
                      icon: const Icon(
                        Icons.mark_email_unread_outlined,
                        size: 18,
                      ),
                      label: const Text('Mark selected unread'),
                    ),
                    TextButton(
                      onPressed: _mutatingAlerts
                          ? null
                          : () => setState(() => _selectedIds.clear()),
                      child: Text('Clear (${_selectedIds.length} selected)'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: const BoxDecoration(
              color: Colors.white,
              border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  ChoiceChip(
                    selected: _selectedFilter == 'all',
                    label: Text(
                      'All (${visibleItems.length})',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _selectedFilter = 'all'),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    selected: _selectedFilter == 'verified_news',
                    avatar: const Icon(
                      Icons.newspaper_outlined,
                      size: 14,
                      color: Color(0xFF15803D),
                    ),
                    label: Text(
                      'Publisher News ($verifiedNewsCount)',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        setState(() => _selectedFilter = 'verified_news'),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    selected: _selectedFilter == 'hazard',
                    label: const Text(
                      'Weather & AQI',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        setState(() => _selectedFilter = 'hazard'),
                  ),
                ],
              ),
            ),
          ),
          if (_checkStatus != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(_checkStatus!, style: const TextStyle(fontSize: 12)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: NewsSeveritySelector(
              value: _newsMinimum,
              onChanged: _savingFilter ? null : _saveSeverity,
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 14),
            child: Text(
              'Filters news and saves your delivery preference. Weather/AQI alerts keep their own settings.',
              style: TextStyle(fontSize: 11),
            ),
          ),
          for (final trip in SupraService.instance.activeTrips.take(3))
            ListTile(
              dense: true,
              leading: const Icon(Icons.route, color: SupraTheme.brand),
              title: Text(
                trip.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: const Text('Active trip alerts (up to 4 hours)'),
              trailing: TextButton(
                child: const Text('End alerts'),
                onPressed: () async {
                  try {
                    await SupraService.instance.finishTrip(trip.id);
                    if (mounted) setState(() {});
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(SupraFormatters.cleanError(e))),
                      );
                    }
                  }
                },
              ),
            ),
          if (SupraService.instance.enabledRoutines.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.alarm_on_rounded,
                          size: 15,
                          color: SupraTheme.brand,
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'Monitored routines',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const CommutesScreen(),
                            ),
                          ),
                          child: const Text(
                            'Manage',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                    for (final r in SupraService.instance.enabledRoutines.take(
                      2,
                    ))
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '• ${r.label} — ${r.departureLabel} WIB (${SupraFormatters.weekdaySummary(r.weekdays)} · ${SupraFormatters.modeName(r.mode)})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFF475569),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? ListView(
                      children: [
                        ListTile(title: Text(_error!)),
                        TextButton(
                          onPressed: _refresh,
                          child: const Text('Retry'),
                        ),
                      ],
                    )
                  : filteredItems.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: const [
                        SizedBox(
                          height: 300,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.notifications_none,
                                  size: 64,
                                  color: Color(0xFFCBD5E1),
                                ),
                                SizedBox(height: 16),
                                Text(
                                  'No alerts yet',
                                  style: TextStyle(fontWeight: FontWeight.w700),
                                ),
                                Text(
                                  'Save a routine or confirm a trip. Check due trips with the radar button.',
                                  style: TextStyle(color: Color(0xFF64748B)),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 16),
                      itemCount: filteredItems.length,
                      itemBuilder: (context, i) {
                        final item = filteredItems[i];
                        final isNews =
                            item.sourceUrl != null &&
                            item.sourceUrl!.trim().isNotEmpty;
                        return NotificationTile(
                          notification: item,
                          selected: _selectedIds.contains(item.id),
                          actionsEnabled: !_mutatingAlerts,
                          onSelectionChanged: (selected) => setState(() {
                            if (selected) {
                              _selectedIds.add(item.id);
                            } else {
                              _selectedIds.remove(item.id);
                            }
                          }),
                          onToggleRead: () =>
                              unawaited(_setReadState(item.id, !item.isRead)),
                          onTap: () => _showNotificationReader(item),
                          onReadNews: isNews
                              ? () => _showNotificationReader(item)
                              : null,
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Focused Alert Preferences bottom sheet opened from the Alerts tune icon.
class _AlertPreferencesSheet extends StatefulWidget {
  const _AlertPreferencesSheet();

  @override
  State<_AlertPreferencesSheet> createState() => _AlertPreferencesSheetState();
}

class _AlertPreferencesSheetState extends State<_AlertPreferencesSheet> {
  late NotificationPreference _prefs;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _prefs = SupraService.instance.preferences;
  }

  Future<void> _update({
    bool? alertUnhealthyAqi,
    bool? alertHeavyRain,
    bool? alertSevereTraffic,
    bool? alertRelevantNews,
    String? newsMinSeverity,
  }) async {
    final previous = _prefs;
    final next = _prefs.copyWith(
      alertUnhealthyAqi: alertUnhealthyAqi,
      alertHeavyRain: alertHeavyRain,
      alertSevereTraffic: alertSevereTraffic,
      alertRelevantNews: alertRelevantNews,
      newsMinSeverity: newsMinSeverity,
    );
    setState(() {
      _prefs = next;
      _saving = true;
    });
    try {
      await SupraService.instance.updatePreferences(next);
      if (mounted) setState(() => _prefs = SupraService.instance.preferences);
    } catch (error) {
      if (mounted) {
        setState(() => _prefs = previous);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(SupraFormatters.cleanError(error))),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFCBD5E1),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(Icons.tune, color: SupraTheme.brand),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Alert preferences',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                  ),
                ),
                if (_saving)
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Unhealthy AQI alerts'),
              subtitle: const Text('Notify when air quality is unhealthy'),
              value: _prefs.alertUnhealthyAqi,
              onChanged: _saving ? null : (v) => _update(alertUnhealthyAqi: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Heavy rain alerts'),
              subtitle: const Text('Notify when rain affects your route'),
              value: _prefs.alertHeavyRain,
              onChanged: _saving ? null : (v) => _update(alertHeavyRain: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Severe traffic alerts'),
              subtitle: const Text('Notify on road closures or heavy delays'),
              value: _prefs.alertSevereTraffic,
              onChanged: _saving ? null : (v) => _update(alertSevereTraffic: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Relevant publisher news'),
              subtitle: const Text(
                'Commuter reports matched to your trips & routines',
              ),
              value: _prefs.alertRelevantNews,
              onChanged: _saving ? null : (v) => _update(alertRelevantNews: v),
            ),
            const SizedBox(height: 8),
            NewsSeveritySelector(
              value: _prefs.newsMinSeverity,
              onChanged: _saving || !_prefs.alertRelevantNews
                  ? null
                  : (v) => _update(newsMinSeverity: v),
            ),
          ],
        ),
      ),
    );
  }
}

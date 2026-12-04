import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import '../../data/database/local_database_helper.dart';
import '../../features/expiry/expiry_intelligence_engine.dart';

class NotificationService {
  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;
  final List<({int id, String title, String body, DateTime scheduledFor})> _scheduledLog = [];

  NotificationService({FlutterLocalNotificationsPlugin? plugin})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  List<({int id, String title, String body, DateTime scheduledFor})> get scheduledLog =>
      List.unmodifiable(_scheduledLog);

  Future<void> initialize() async {
    if (_initialized) return;

    try {
      tz_data.initializeTimeZones();
    } catch (_) {}

    const androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    const initSettings = InitializationSettings(android: androidSettings);

    try {
      await _plugin.initialize(settings: initSettings);
      final androidImpl = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      await androidImpl?.requestNotificationsPermission();
    } catch (e) {
      debugPrint('[NOTIFICATIONS] Initialization skipped/no-op in this environment: $e');
    }

    _initialized = true;
  }

  static int _stableNotificationId(String itemName, int suffix) {
    int hash = 0x811c9dc5;
    for (final unit in itemName.toLowerCase().trim().codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return (hash % 100000) * 10 + suffix;
  }

  /// Cancels scheduled and urgent reminders for a deleted or updated item.
  Future<void> cancelItemReminders(String itemName) async {
    final ids = [
      for (final offset in buildExpiryReminderOffsets())
        _stableNotificationId(itemName, offset.offsetDays),
      _stableNotificationId(itemName, 9),
    ];
    _scheduledLog.removeWhere((e) => ids.contains(e.id));
    for (final id in ids) {
      try {
        await _plugin.cancel(id: id);
      } catch (_) {}
    }
  }

  /// Computes reminder schedule offsets (3 days before, 1 day before, day of expiry at 9:00 AM).
  static List<({int offsetDays, String label})> buildExpiryReminderOffsets() {
    return const [
      (offsetDays: 3, label: 'expires in 3 days'),
      (offsetDays: 1, label: 'expires tomorrow'),
      (offsetDays: 0, label: 'expires today'),
    ];
  }

  Future<int> scheduleExpiryReminders({
    required String itemName,
    required String rawExpiryDate,
    DateTime? nowOverride,
  }) async {
    if (!_initialized) await initialize();

    final parsedDate = ExpiryIntelligenceEngine.parseExpiryDate(rawExpiryDate);
    if (parsedDate == null) return 0;

    final now = nowOverride ?? DateTime.now();
    int scheduledCount = 0;

    const androidDetails = AndroidNotificationDetails(
      'omnisense_expiry_alerts',
      'Expiry Reminders',
      channelDescription: 'Alerts for medicines and food items nearing expiration',
      importance: Importance.high,
      priority: Priority.high,
    );
    const details = NotificationDetails(android: androidDetails);

    for (final offset in buildExpiryReminderOffsets()) {
      final targetDate = parsedDate.subtract(Duration(days: offset.offsetDays));
      final scheduledAt = DateTime(targetDate.year, targetDate.month, targetDate.day, 9, 0);

      if (scheduledAt.isBefore(now)) continue;

      final notifId = _stableNotificationId(itemName, offset.offsetDays);
      final title = 'OmniSense Expiry Reminder';
      final body = '$itemName ${offset.label} (${ExpiryIntelligenceEngine.formatIsoDate(parsedDate)}).';

      _scheduledLog.add((
        id: notifId,
        title: title,
        body: body,
        scheduledFor: scheduledAt,
      ));
      scheduledCount++;

      try {
        final tzScheduled = tz.TZDateTime.from(scheduledAt, tz.local);
        await _plugin.zonedSchedule(
          id: notifId,
          title: title,
          body: body,
          scheduledDate: tzScheduled,
          notificationDetails: details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        );
      } catch (e) {
        debugPrint('[NOTIFICATIONS] Platform schedule skipped/fallback: $e');
      }
    }

    // If item is already expired or expires within 24 hours, trigger an immediate alert
    final daysLeft = parsedDate.difference(DateTime(now.year, now.month, now.day)).inDays;
    if (daysLeft <= 1) {
      final immediateId = _stableNotificationId(itemName, 9);
      final urgency = daysLeft < 0
          ? '$itemName expired ${-daysLeft} day(s) ago!'
          : (daysLeft == 0 ? '$itemName expires today!' : '$itemName expires tomorrow!');
      try {
        await _plugin.show(
          id: immediateId,
          title: 'OmniSense Urgent Expiry Alert',
          body: urgency,
          notificationDetails: details,
        );
      } catch (e) {
        debugPrint('[NOTIFICATIONS] Immediate alert skipped: $e');
      }
    }

    return scheduledCount;
  }

  Future<String?> checkAndNotifyExpiringItems({int withinDays = 7, DateTime? today}) async {
    final soon = await ExpiryIntelligenceEngine.getExpiringSoon(withinDays: withinDays, today: today);
    if (soon.isEmpty) return null;

    final ref = today ?? DateTime.now();
    final dayKey = '${ref.year}-${ref.month}-${ref.day}';
    final summary = soon.map((e) => '${e.item} (${e.expiryDate})').join(', ');
    final signature = '$dayKey|$summary';

    final lastSignature = await LocalDatabaseHelper.getSetting('last_expiry_alert_signature');
    if (lastSignature == signature) {
      // Avoid repeatedly announcing the exact same expiry alert unnecessarily on the same day
      return null;
    }

    if (!_initialized) await initialize();

    const androidDetails = AndroidNotificationDetails(
      'omnisense_expiry_alerts',
      'Expiry Reminders',
      channelDescription: 'Alerts for medicines and food items nearing expiration',
      importance: Importance.high,
      priority: Priority.high,
    );
    try {
      await _plugin.show(
        id: 999001,
        title: 'Items Expiring Soon',
        body: summary,
        notificationDetails: const NotificationDetails(android: androidDetails),
      );
    } catch (e) {
      debugPrint('[NOTIFICATIONS] Summary alert skipped: $e');
    }
    await LocalDatabaseHelper.setSetting('last_expiry_alert_signature', signature);
    return 'Expiry reminder: $summary.';
  }

  Future<void> cancelAll() async {
    _scheduledLog.clear();
    try {
      await _plugin.cancelAll();
    } catch (_) {}
  }
}

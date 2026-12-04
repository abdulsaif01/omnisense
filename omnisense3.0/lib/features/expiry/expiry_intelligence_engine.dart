import '../../data/database/local_database_helper.dart';

class ExpiryRecord {
  final int? id;
  final String item;
  final String category;
  final String expiryDate;
  final String? rawExpiryText;
  final double confidence;
  final String source;
  final String timestamp;

  ExpiryRecord({
    this.id,
    required this.item,
    required this.category,
    required this.expiryDate,
    this.rawExpiryText,
    required this.confidence,
    required this.source,
    required this.timestamp,
  });

  Map<String, dynamic> toMap() => {
        'id': id,
        'item': item,
        'category': category,
        'expiryDate': expiryDate,
        'rawExpiryText': rawExpiryText ?? expiryDate,
        'confidence': confidence,
        'source': source,
        'timestamp': timestamp,
      };

  factory ExpiryRecord.fromMap(Map<String, dynamic> map) {
    return ExpiryRecord(
      id: map['id'] as int?,
      item: map['item'] as String,
      category: (map['category'] as String?) ?? 'general',
      expiryDate: map['expiryDate'] as String,
      rawExpiryText: map['rawExpiryText'] as String?,
      confidence: (map['confidence'] as num?)?.toDouble() ?? 0.9,
      source: (map['source'] as String?) ?? 'OCR Extraction',
      timestamp: map['timestamp'] as String,
    );
  }
}

class ExpiryStatementExtraction {
  final String item;
  final String category;
  final String? expiryDate;
  final String rawExpiryText;
  final bool needsClarification;
  final bool isGenericName;

  const ExpiryStatementExtraction({
    required this.item,
    required this.category,
    required this.expiryDate,
    required this.rawExpiryText,
    required this.needsClarification,
    this.isGenericName = false,
  });
}

class ExpiryIntelligenceEngine {
  static const Set<String> genericItemWords = {
    'medicine', 'this medicine', 'my medicine', 'product', 'item', 'it', 'this', 'tablet', 'pill',
  };

  static const Map<String, int> _monthMap = {
    'jan': 1, 'january': 1,
    'feb': 2, 'february': 2,
    'mar': 3, 'march': 3,
    'apr': 4, 'april': 4,
    'may': 5,
    'jun': 6, 'june': 6,
    'jul': 7, 'july': 7,
    'aug': 8, 'august': 8,
    'sep': 9, 'sept': 9, 'september': 9,
    'oct': 10, 'october': 10,
    'nov': 11, 'november': 11,
    'dec': 12, 'december': 12,
  };

  static const Map<String, int> _weekdayMap = {
    'monday': DateTime.monday, 'mon': DateTime.monday,
    'tuesday': DateTime.tuesday, 'tue': DateTime.tuesday, 'tues': DateTime.tuesday,
    'wednesday': DateTime.wednesday, 'wed': DateTime.wednesday,
    'thursday': DateTime.thursday, 'thu': DateTime.thursday, 'thur': DateTime.thursday, 'thurs': DateTime.thursday,
    'friday': DateTime.friday, 'fri': DateTime.friday,
    'saturday': DateTime.saturday, 'sat': DateTime.saturday,
    'sunday': DateTime.sunday, 'sun': DateTime.sunday,
  };

  /// Computes exact expiry status category from current date:
  /// expired | expiring_7_days | expiring_30_days | valid
  static ({int daysRemaining, String status}) computeStatus(DateTime expiryDt, {DateTime? today}) {
    final now = today ?? DateTime.now();
    final refDate = DateTime(now.year, now.month, now.day);
    final expDate = DateTime(expiryDt.year, expiryDt.month, expiryDt.day);
    final days = expDate.difference(refDate).inDays;
    if (days < 0) return (daysRemaining: days, status: 'expired');
    if (days <= 7) return (daysRemaining: days, status: 'expiring_7_days');
    if (days <= 30) return (daysRemaining: days, status: 'expiring_30_days');
    return (daysRemaining: days, status: 'valid');
  }

  static DateTime? _safeDate(int year, int month, int day) {
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    final dt = DateTime(year, month, day);
    if (dt.year != year || dt.month != month || dt.day != day) return null;
    return dt;
  }

  /// Parses standard and natural-language packaging expiry date formats into a DateTime.
  static DateTime? parseExpiryDate(String rawText, {DateTime? today}) {
    final s = rawText.trim();
    if (s.isEmpty) return null;
    final refNow = today ?? DateTime.now();
    final ref = DateTime(refNow.year, refNow.month, refNow.day);
    final sLower = s.toLowerCase();

    if (RegExp(r'\btoday\b').hasMatch(sLower)) return ref;
    if (RegExp(r'\btomorrow\b').hasMatch(sLower)) return ref.add(const Duration(days: 1));
    if (RegExp(r'\bnext\s+week\b|\bin\s+a\s+week\b').hasMatch(sLower)) return ref.add(const Duration(days: 7));
    if (RegExp(r'\bnext\s+month\b|\bin\s+a\s+month\b').hasMatch(sLower)) {
      final totalMonths = (ref.year * 12 + (ref.month - 1)) + 1;
      final year = totalMonths ~/ 12;
      final month = totalMonths % 12 + 1;
      final lastDayOfMonth = DateTime(year, month + 1, 0).day;
      return DateTime(year, month, ref.day > lastDayOfMonth ? lastDayOfMonth : ref.day);
    }
    if (RegExp(r'\bend\s+of\s+(?:this\s+)?month\b').hasMatch(sLower)) {
      return DateTime(ref.year, ref.month + 1, 0);
    }
    if (RegExp(r'\bnext\s+year\b').hasMatch(sLower)) {
      final year = ref.year + 1;
      final lastDay = DateTime(year, ref.month + 1, 0).day;
      return DateTime(year, ref.month, ref.day > lastDay ? lastDay : ref.day);
    }

    final inMatch = RegExp(r'\bin\s+(\d+)\s+(day|days|week|weeks|month|months)\b').firstMatch(sLower);
    if (inMatch != null) {
      final qty = int.parse(inMatch.group(1)!);
      final unit = inMatch.group(2)!;
      if (unit.startsWith('day')) return ref.add(Duration(days: qty));
      if (unit.startsWith('week')) return ref.add(Duration(days: qty * 7));
      if (unit.startsWith('month')) {
        final totalMonths = (ref.year * 12 + (ref.month - 1)) + qty;
        final year = totalMonths ~/ 12;
        final month = totalMonths % 12 + 1;
        final lastDayOfMonth = DateTime(year, month + 1, 0).day;
        return DateTime(year, month, ref.day > lastDayOfMonth ? lastDayOfMonth : ref.day);
      }
    }

    final wdMatch = RegExp(
      r'\b(?:(?:next|this|on)\s+)?(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b',
    ).firstMatch(sLower);
    if (wdMatch != null) {
      final targetWd = _weekdayMap[wdMatch.group(1)!]!;
      int daysAhead = (targetWd - ref.weekday) % 7;
      if (daysAhead == 0) daysAhead = 7;
      return ref.add(Duration(days: daysAhead));
    }

    // YYYY-MM-DD, YYYY/MM/DD, YYYY.MM.DD
    final isoMatch = RegExp(r'\b(20\d{2})[-/.](0?[1-9]|1[0-2])[-/.](0?[1-9]|[12]\d|3[01])\b').firstMatch(s);
    if (isoMatch != null) {
      return _safeDate(
        int.parse(isoMatch.group(1)!),
        int.parse(isoMatch.group(2)!),
        int.parse(isoMatch.group(3)!),
      );
    }

    // DD-MMM-YYYY or DD MMM YY (e.g. 15-DEC-2026, 15 Dec 26)
    final dMonYMatch = RegExp(
      r'\b(0?[1-9]|[12]\d|3[01])[-\s]+([A-Za-z]{3,9})[-\s]+(20\d{2}|2[0-9]|3[0-9]|4[0-5])\b',
    ).firstMatch(s);
    if (dMonYMatch != null) {
      final mon = _monthMap[dMonYMatch.group(2)!.toLowerCase()];
      if (mon != null) {
        final yRaw = int.parse(dMonYMatch.group(3)!);
        final year = yRaw >= 2000 ? yRaw : 2000 + yRaw;
        return _safeDate(year, mon, int.parse(dMonYMatch.group(1)!));
      }
    }

    // DD/MM/YYYY, DD-MM-YYYY, DD.MM.YYYY or MM/DD/YYYY
    final dmyMatch = RegExp(r'\b(0?[1-9]|[12]\d|3[01])[-/.](0?[1-9]|[12]\d|3[01])[-/.](20\d{2})\b').firstMatch(s);
    if (dmyMatch != null) {
      final a = int.parse(dmyMatch.group(1)!);
      final b = int.parse(dmyMatch.group(2)!);
      final y = int.parse(dmyMatch.group(3)!);
      final int day = (a <= 12 && b > 12) ? b : a;
      final int month = (a <= 12 && b > 12) ? a : b;
      return _safeDate(y, month, day);
    }

    // MonthName DD[, YYYY] e.g. "December 5th", "January 20 2027"
    final mdMatch = RegExp(
      r'\b([A-Za-z]{3,9})\s+(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?(?:\s*,?\s*(20\d{2}))?\b',
    ).firstMatch(s);
    if (mdMatch != null) {
      final mon = _monthMap[mdMatch.group(1)!.toLowerCase()];
      if (mon != null) {
        final day = int.parse(mdMatch.group(2)!);
        int year = mdMatch.group(3) != null ? int.parse(mdMatch.group(3)!) : ref.year;
        if (mdMatch.group(3) == null) {
          final cand = _safeDate(year, mon, day);
          if (cand != null && cand.isBefore(ref)) year += 1;
        }
        final dt = _safeDate(year, mon, day);
        if (dt != null) return dt;
      }
    }

    // DD [of] MonthName[, YYYY] e.g. "15 December 2026", "20 January 2027"
    final dmMatch = RegExp(
      r'\b(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?\s+(?:of\s+)?([A-Za-z]{3,9})(?:\s*,?\s*(20\d{2}))?\b',
    ).firstMatch(s);
    if (dmMatch != null) {
      final mon = _monthMap[dmMatch.group(2)!.toLowerCase()];
      if (mon != null) {
        final day = int.parse(dmMatch.group(1)!);
        int year = dmMatch.group(3) != null ? int.parse(dmMatch.group(3)!) : ref.year;
        if (dmMatch.group(3) == null) {
          final cand = _safeDate(year, mon, day);
          if (cand != null && cand.isBefore(ref)) year += 1;
        }
        final dt = _safeDate(year, mon, day);
        if (dt != null) return dt;
      }
    }

    // YYYY-MM / YYYY/MM / YYYY.MM -> last day of that month
    final ymMatch = RegExp(r'\b(20\d{2})[-/.](0?[1-9]|1[0-2])\b').firstMatch(s);
    if (ymMatch != null) {
      final year = int.parse(ymMatch.group(1)!);
      final month = int.parse(ymMatch.group(2)!);
      return DateTime(year, month + 1, 0);
    }

    // MM/YYYY or MM.YYYY -> last day of that month
    final myMatch = RegExp(r'\b(0?[1-9]|1[0-2])[-/.](20\d{2})\b').firstMatch(s);
    if (myMatch != null) {
      final month = int.parse(myMatch.group(1)!);
      final year = int.parse(myMatch.group(2)!);
      return DateTime(year, month + 1, 0);
    }

    // MM/YY or MM.YY -> last day of that month in 20YY (20..45)
    final myShortMatch = RegExp(r'\b(0?[1-9]|1[0-2])[-/.](2[0-9]|3[0-9]|4[0-5])\b').firstMatch(s);
    if (myShortMatch != null) {
      final month = int.parse(myShortMatch.group(1)!);
      final year = 2000 + int.parse(myShortMatch.group(2)!);
      return DateTime(year, month + 1, 0);
    }

    // Month Name + YYYY / YY (e.g. "Dec 2027")
    final wordMatch = RegExp(r'\b([A-Za-z]{3,9})\s+(20\d{2}|2[0-9]|3[0-9]|4[0-5])\b').firstMatch(s);
    if (wordMatch != null) {
      final mon = _monthMap[wordMatch.group(1)!.toLowerCase()];
      if (mon != null) {
        final yRaw = int.parse(wordMatch.group(2)!);
        final year = yRaw >= 2000 ? yRaw : 2000 + yRaw;
        return DateTime(year, mon + 1, 0);
      }
    }

    return null;
  }

  static ExpiryStatementExtraction? extractExpiryStatement(
    String query, {
    String? detectedMedicineName,
    DateTime? today,
  }) {
    final q = query.trim();
    final qLower = q.toLowerCase();
    if (qLower.startsWith('when ') ||
        qLower.startsWith('what ') ||
        qLower.startsWith('which ') ||
        qLower.startsWith('are ') ||
        qLower.startsWith('is ') ||
        qLower.startsWith('check ') ||
        qLower.startsWith('do ') ||
        qLower.startsWith('tell me ')) {
      return null;
    }

    final mTrack = RegExp(
      r'(?:remember|track|register|save)\s+(?:the\s+(?:expiry(?:\s+date)?\s+)?(?:of|for)\s+)?(?:my\s+|the\s+|this\s+)?([a-z0-9\s]+?)(?:\s+expiry(?:\s+date)?|\s+expiration)?$',
      caseSensitive: false,
    ).firstMatch(q);
    if (mTrack != null &&
        !qLower.contains('expires') &&
        !qLower.contains('expire ') &&
        !qLower.contains('expiring') &&
        !qLower.contains('best before') &&
        !qLower.contains('use by') &&
        !qLower.contains(' on ') &&
        !qLower.contains(' to ')) {
      final rawCand = mTrack.group(1)!.trim();
      final cleaned = rawCand.replaceFirst(RegExp(r'^(?:this|my|the)\s+', caseSensitive: false), '').trim();
      final isMedContext = qLower.contains('medicine') ||
          qLower.contains('expiry') ||
          qLower.contains('expire') ||
          qLower.contains('paracetamol') ||
          qLower.contains('ibuprofen') ||
          qLower.contains('aspirin') ||
          qLower.contains('amoxicillin') ||
          qLower.contains('insulin') ||
          qLower.contains('pill') ||
          qLower.contains('tablet') ||
          qLower.contains('capsule');
      if (isMedContext && cleaned.isNotEmpty) {
        final nameCand = genericItemWords.contains(cleaned.toLowerCase())
            ? (detectedMedicineName ?? 'medicine')
            : cleaned;
        return ExpiryStatementExtraction(
          item: nameCand,
          category: 'medicine',
          expiryDate: null,
          rawExpiryText: '',
          needsClarification: true,
          isGenericName: genericItemWords.contains(nameCand.toLowerCase()),
        );
      }
    }

    if (!qLower.contains('expire') &&
        !qLower.contains('expiring') &&
        !qLower.contains('expiry') &&
        !qLower.contains('best before') &&
        !qLower.contains('use by')) {
      return null;
    }

    final m = RegExp(
      r'^(?:save|record|remember|log|add|set|update|correct|register|track|the|my|this)?\s*(.+?)\s+(?:expires?|expiring|expiry(?:\s+date)?(?:\s+is)?|best\s+before|use\s+by)\s*(?:on|at|is|to|as|for)?\s*(.+)$',
      caseSensitive: false,
    ).firstMatch(q);
    if (m == null) return null;

    var rawItem = m.group(1)!.trim().replaceFirst(RegExp(r'^(?:(?:that|the|my|this|a|an)\s+)+', caseSensitive: false), '').trim();
    final rawDatePart = m.group(2)!.trim().replaceAll(RegExp(r'[.!?]+$'), '');

    var isGeneric = rawItem.isEmpty || genericItemWords.contains(rawItem.toLowerCase());
    if (isGeneric &&
        detectedMedicineName != null &&
        !const {'scanned product', 'medicine', 'unknown medicine'}.contains(detectedMedicineName.toLowerCase())) {
      rawItem = detectedMedicineName;
      isGeneric = false;
    } else if (rawItem.isEmpty) {
      rawItem = 'medicine';
    }

    final parsed = parseExpiryDate(rawDatePart, today: today);
    final category = (qLower.contains('medicine') ||
            qLower.contains('paracetamol') ||
            qLower.contains('ibuprofen') ||
            qLower.contains('pill') ||
            qLower.contains('tablet') ||
            qLower.contains('syrup') ||
            qLower.contains('capsule'))
        ? 'medicine'
        : 'food_label';

    if (parsed == null) {
      return ExpiryStatementExtraction(
        item: rawItem,
        category: category,
        expiryDate: null,
        rawExpiryText: rawDatePart,
        needsClarification: true,
        isGenericName: isGeneric,
      );
    }

    return ExpiryStatementExtraction(
      item: rawItem,
      category: category,
      expiryDate: formatIsoDate(parsed),
      rawExpiryText: rawDatePart,
      needsClarification: false,
      isGenericName: isGeneric,
    );
  }

  static String formatIsoDate(DateTime dt) {
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '${dt.year}-$m-$d';
  }

  static Future<int> storeExpiryRecord({
    required String item,
    required String category,
    required String expiryDate,
    String source = 'OCR Extraction',
    DateTime? today,
  }) async {
    final parsed = parseExpiryDate(expiryDate, today: today);
    if (parsed == null) {
      return -1;
    }
    final normalized = formatIsoDate(parsed);

    final record = ExpiryRecord(
      item: item.trim(),
      category: category,
      expiryDate: normalized,
      rawExpiryText: expiryDate.trim(),
      confidence: 0.90,
      source: source,
      timestamp: DateTime.now().toIso8601String(),
    );

    try {
      final db = await LocalDatabaseHelper.instance;
      final existing = await db.query(
        'expiry_items',
        where: 'LOWER(item) = LOWER(?)',
        whereArgs: [item.trim()],
      );
      if (existing.isNotEmpty) {
        final id = existing.first['id'] as int;
        await db.update(
          'expiry_items',
          record.toMap()..remove('id'),
          where: 'id = ?',
          whereArgs: [id],
        );
        return id;
      }
      return await db.insert('expiry_items', record.toMap()..remove('id'));
    } catch (_) {
      return -1;
    }
  }

  static Future<List<ExpiryRecord>> listAllExpiryItems({DateTime? today}) async {
    try {
      final db = await LocalDatabaseHelper.instance;
      final records = await db.query('expiry_items', orderBy: 'expiryDate ASC');
      return records
          .map((r) => ExpiryRecord.fromMap(r))
          .where((r) => parseExpiryDate(r.expiryDate, today: today) != null)
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<List<ExpiryRecord>> getExpiringSoon({int withinDays = 30, DateTime? today}) async {
    final ref = today ?? DateTime.now();
    final refDate = DateTime(ref.year, ref.month, ref.day);
    final items = await listAllExpiryItems(today: refDate);
    return items.where((r) {
      final dt = parseExpiryDate(r.expiryDate, today: refDate);
      if (dt == null) return false;
      return dt.difference(refDate).inDays <= withinDays;
    }).toList();
  }

  static String formatStatus(ExpiryRecord item, {DateTime? today}) {
    final dt = parseExpiryDate(item.expiryDate, today: today);
    if (dt == null) return '${item.item} expires on ${item.expiryDate}';
    final st = computeStatus(dt, today: today);
    final days = st.daysRemaining;
    if (st.status == 'expired') {
      return 'Warning: ${item.item} is expired (${-days} day(s) ago on ${item.expiryDate})';
    }
    if (days == 0) {
      return 'Warning: ${item.item} expires today (${item.expiryDate})';
    }
    if (st.status == 'expiring_7_days') {
      return 'Alert: ${item.item} expires within 7 days ($days day(s) left, on ${item.expiryDate})';
    }
    if (st.status == 'expiring_30_days') {
      return 'Notice: ${item.item} expires within 30 days ($days day(s) left, on ${item.expiryDate})';
    }
    return '${item.item} is valid and expires on ${item.expiryDate} ($days days remaining)';
  }

  /// Answers user query regarding expiring or expired items.
  static Future<String> processExpiryQuery(String userQuery, {DateTime? today}) async {
    final queryLower = userQuery.toLowerCase();
    final ref = today ?? DateTime.now();
    final refDate = DateTime(ref.year, ref.month, ref.day);

    final items = await listAllExpiryItems(today: refDate);
    if (items.isEmpty) {
      return 'No recorded expiry dates found matching "$userQuery".';
    }

    final qTokens = RegExp(r'[a-z0-9]+')
        .allMatches(queryLower)
        .map((m) => m.group(0)!)
        .where((t) =>
            t.length > 2 &&
            !const {
              'the', 'this', 'that', 'when', 'does', 'what', 'which', 'expire', 'expires',
              'expired', 'expiring', 'expiry', 'date', 'dates', 'are', 'any', 'items', 'item',
              'medicine', 'medicines', 'registered', 'saved', 'stored', 'tell', 'soon',
              'within', 'days', 'check', 'show', 'list', 'find', 'please', 'give', 'have',
              'has', 'about', 'with', 'for', 'from', 'some', 'mine', 'your', 'detail',
              'details', 'status', 'week', 'month',
            }.contains(t))
        .toSet();

    final List<String> matchingSummaries = [];
    for (final item in items) {
      final itemLower = item.item.toLowerCase();
      final itemTokens = RegExp(r'[a-z0-9]+').allMatches(itemLower).map((m) => m.group(0)!).toSet();
      if (queryLower.contains(itemLower) || (qTokens.isNotEmpty && qTokens.intersection(itemTokens).isNotEmpty)) {
        matchingSummaries.add(formatStatus(item, today: refDate));
      }
    }

    if (matchingSummaries.isNotEmpty) {
      return 'Expiry details: ${matchingSummaries.join(", ")}.';
    }

    if (qTokens.isNotEmpty &&
        !queryLower.contains('soon') &&
        !queryLower.contains('all') &&
        !queryLower.contains('anything') &&
        !queryLower.contains('registered') &&
        !queryLower.contains('pantry')) {
      return 'No expiry record was found for "${qTokens.join(" ")}".';
    }

    if (queryLower.contains('expired') && !queryLower.contains('soon')) {
      final expired = items.where((r) {
        final dt = parseExpiryDate(r.expiryDate, today: refDate);
        return dt != null && computeStatus(dt, today: refDate).status == 'expired';
      }).toList();
      if (expired.isNotEmpty) {
        return 'Expired items: ${expired.map((e) => formatStatus(e, today: refDate)).join(", ")}.';
      }
      return 'None of your registered medicines or items are currently expired.';
    }

    if (queryLower.contains('soon') ||
        queryLower.contains('this week') ||
        queryLower.contains('7 day') ||
        queryLower.contains('this month') ||
        queryLower.contains('30 day')) {
      final threshold = (queryLower.contains('week') || queryLower.contains('7 day')) ? 7 : 30;
      final soon = await getExpiringSoon(withinDays: threshold, today: refDate);
      if (soon.isNotEmpty) {
        return 'Items expiring within $threshold days or already expired: ${soon.map((e) => formatStatus(e, today: refDate)).join(", ")}.';
      }
      return 'No registered items are expiring within the next $threshold days.';
    }

    if (queryLower.contains('medicine')) {
      final meds = items.where((i) => i.category == 'medicine').toList();
      final target = meds.isNotEmpty ? meds : items;
      return 'Registered expiry details: ${target.map((e) => formatStatus(e, today: refDate)).join(", ")}.';
    }

    return 'Registered expiry details: ${items.map((e) => formatStatus(e, today: refDate)).join(", ")}.';
  }

  static Future<({bool deleted, String responseText})> deleteExpiryByName(String itemQuery) async {
    try {
      final target = itemQuery.toLowerCase().trim();
      final items = await listAllExpiryItems();
      final db = await LocalDatabaseHelper.instance;
      for (final item in items) {
        if (item.item.toLowerCase() == target || item.item.toLowerCase().contains(target)) {
          if (item.id != null) {
            await db.delete('expiry_items', where: 'id = ?', whereArgs: [item.id]);
            return (deleted: true, responseText: 'Removed ${item.item} from expiry tracking.');
          }
        }
      }
      return (deleted: false, responseText: 'No registered expiry record found for $itemQuery.');
    } catch (_) {
      return (deleted: false, responseText: 'Failed to remove $itemQuery from expiry tracking.');
    }
  }

  static Future<int> clearAllExpiryItems() async {
    try {
      final db = await LocalDatabaseHelper.instance;
      return await db.delete('expiry_items');
    } catch (_) {
      return 0;
    }
  }
}

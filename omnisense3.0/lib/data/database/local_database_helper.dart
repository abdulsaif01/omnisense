import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

class LocalDatabaseHelper {
  static Database? _database;

  static Future<Database> get instance async {
    if (_database != null && _database!.isOpen) return _database!;
    _database = await _initDatabase();
    return _database!;
  }

  /// Allows unit tests to inject an isolated in-memory sqflite_common_ffi database.
  @visibleForTesting
  static void setTestDatabase(Database db) {
    _database = db;
  }

  @visibleForTesting
  static Future<void> closeForTests() async {
    if (_database != null && _database!.isOpen) {
      await _database!.close();
    }
    _database = null;
  }

  static Future<void> createTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS visual_memory (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        objectName TEXT NOT NULL,
        userDefinedName TEXT NOT NULL,
        locationContext TEXT,
        description TEXT DEFAULT '',
        timestamp TEXT NOT NULL,
        confidence REAL,
        embedding TEXT,
        historyJson TEXT DEFAULT '[]'
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS expiry_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        item TEXT NOT NULL,
        category TEXT,
        expiryDate TEXT NOT NULL,
        rawExpiryText TEXT,
        confidence REAL,
        source TEXT,
        timestamp TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS scene_baselines (
        sceneName TEXT PRIMARY KEY,
        objectsJson TEXT NOT NULL,
        gridSignatureJson TEXT NOT NULL,
        timestamp TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  static Future<Database> _initDatabase() async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, 'omnisense_local_memory.db');

    return await openDatabase(
      path,
      version: 3,
      onCreate: (db, version) async {
        await createTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        await createTables(db);
        if (oldVersion < 2) {
          try {
            await db.execute('ALTER TABLE expiry_items ADD COLUMN rawExpiryText TEXT');
          } catch (_) {}
        }
        if (oldVersion < 3) {
          try {
            await db.execute("ALTER TABLE visual_memory ADD COLUMN description TEXT DEFAULT ''");
          } catch (_) {}
          try {
            await db.execute("ALTER TABLE visual_memory ADD COLUMN historyJson TEXT DEFAULT '[]'");
          } catch (_) {}
        }
      },
    );
  }

  static Future<String?> getSetting(String key) async {
    try {
      final db = await instance;
      final rows = await db.query('app_settings', where: 'key = ?', whereArgs: [key], limit: 1);
      if (rows.isEmpty) return null;
      return rows.first['value'] as String?;
    } catch (_) {
      return null;
    }
  }

  static Future<void> setSetting(String key, String value) async {
    try {
      final db = await instance;
      await db.rawInsert(
        'INSERT OR REPLACE INTO app_settings (key, value) VALUES (?, ?)',
        [key, value],
      );
    } catch (_) {}
  }
}

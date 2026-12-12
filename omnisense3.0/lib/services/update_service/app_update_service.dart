import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class AppUpdateInfo {
  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final String releaseNotes;
  final String? downloadUrl;
  final String releasePageUrl;
  final String statusMessage;

  const AppUpdateInfo({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    this.releaseNotes = '',
    this.downloadUrl,
    this.releasePageUrl = AppUpdateService.githubReleasesPageUrl,
    required this.statusMessage,
  });
}

class AppUpdateInstallResult {
  final bool success;
  final bool permissionRequired;
  final String message;

  const AppUpdateInstallResult({
    required this.success,
    this.permissionRequired = false,
    required this.message,
  });
}

class AppUpdateService {
  static const String currentFallbackVersion = '3.0.0';
  static const String githubLatestReleaseApi =
      'https://api.github.com/repos/abdulsaif01/omnisense/releases/latest';
  static const String githubReleasesPageUrl =
      'https://github.com/abdulsaif01/omnisense/releases/latest';
  static const MethodChannel _updaterChannel =
      MethodChannel('com.omnisense.omnisense/updater');

  final http.Client _client;
  final Future<Directory> Function()? tempDirProvider;

  AppUpdateService({
    http.Client? client,
    this.tempDirProvider,
  }) : _client = client ?? http.Client();

  /// Compares two semantic version strings such as "v3.1.0" and "3.0.0+3".
  /// Returns positive if [remote] > [current], negative if smaller, 0 if equal.
  static int compareVersions(String remote, String current) {
    List<int> parseCore(String raw) {
      final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;
      final parts = cleaned.split('.');
      return [
        parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 0) : 0,
        parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0,
        parts.length > 2 ? (int.tryParse(parts[2]) ?? 0) : 0,
      ];
    }

    final a = parseCore(remote);
    final b = parseCore(current);
    for (int i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i].compareTo(b[i]);
    }
    return 0;
  }

  /// Reads installed app version from Android PackageManager (or fallback in tests).
  Future<String> getCurrentVersion() async {
    try {
      final info = await _updaterChannel.invokeMapMethod<String, dynamic>('getAppVersion');
      final name = info?['versionName']?.toString().trim();
      if (name != null && name.isNotEmpty) {
        return name;
      }
    } catch (_) {
      // Expected in headless unit tests or non-Android targets.
    }
    return currentFallbackVersion;
  }

  /// Checks GitHub Releases (and optional LAN backend /api/v1/app/version) for newer APK releases.
  Future<AppUpdateInfo> checkForUpdate({
    String? releaseApiUrl,
    String? backendBaseUrl,
  }) async {
    final currentVersion = await getCurrentVersion();
    final apiUrl = releaseApiUrl ?? githubLatestReleaseApi;

    try {
      final res = await _client
          .get(
            Uri.parse(apiUrl),
            headers: const {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'OmniSense-Android-Updater',
            },
          )
          .timeout(const Duration(seconds: 6));

      if (res.statusCode == 200) {
        final Map<String, dynamic> data = json.decode(res.body) as Map<String, dynamic>;
        final tag = (data['tag_name'] as String? ?? '').trim();
        final latestVersion = tag.isNotEmpty
            ? tag.replaceFirst(RegExp(r'^[vV]'), '')
            : currentVersion;
        final notes = (data['body'] as String? ?? '').trim();
        final pageUrl = (data['html_url'] as String? ?? githubReleasesPageUrl).trim();
        String? apkUrl;

        final assets = data['assets'];
        if (assets is List) {
          for (final item in assets) {
            if (item is Map) {
              final name = (item['name'] as String? ?? '').toLowerCase();
              final dl = item['browser_download_url'] as String?;
              if (dl != null && name.endsWith('.apk')) {
                apkUrl ??= dl;
                if (name.contains('release')) {
                  apkUrl = dl;
                  break;
                }
              }
            }
          }
        }

        final isNewer = compareVersions(latestVersion, currentVersion) > 0;
        if (isNewer && apkUrl != null && apkUrl.isNotEmpty) {
          return AppUpdateInfo(
            hasUpdate: true,
            currentVersion: currentVersion,
            latestVersion: latestVersion,
            releaseNotes: notes,
            downloadUrl: apkUrl,
            releasePageUrl: pageUrl,
            statusMessage: 'OmniSense update v$latestVersion is available online.',
          );
        }
        return AppUpdateInfo(
          hasUpdate: false,
          currentVersion: currentVersion,
          latestVersion: latestVersion,
          releaseNotes: notes,
          downloadUrl: apkUrl,
          releasePageUrl: pageUrl,
          statusMessage: 'OmniSense v$currentVersion is up to date.',
        );
      }
    } catch (e) {
      debugPrint('[UPDATER] GitHub release check failed: $e');
    }

    // Optional fallback: check configured LAN backend server if GitHub API was unreachable
    if (backendBaseUrl != null && backendBaseUrl.trim().isNotEmpty) {
      try {
        final normalized = backendBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
        final res = await _client
            .get(Uri.parse('$normalized/api/v1/app/version'))
            .timeout(const Duration(seconds: 3));
        if (res.statusCode == 200) {
          final Map<String, dynamic> data = json.decode(res.body) as Map<String, dynamic>;
          final latest = (data['version'] as String? ?? currentVersion).trim();
          final apkAvailable = data['apk_available'] == true;
          final apkRel = (data['apk_url'] as String? ?? '/apk').trim();
          final apkUrl = apkRel.startsWith('http') ? apkRel : '$normalized$apkRel';
          final isNewer = compareVersions(latest, currentVersion) > 0;
          if (isNewer && apkAvailable) {
            return AppUpdateInfo(
              hasUpdate: true,
              currentVersion: currentVersion,
              latestVersion: latest,
              downloadUrl: apkUrl,
              statusMessage: 'OmniSense update v$latest is available from your local server.',
            );
          }
        }
      } catch (e) {
        debugPrint('[UPDATER] Backend version check failed: $e');
      }
    }

    return AppUpdateInfo(
      hasUpdate: false,
      currentVersion: currentVersion,
      latestVersion: currentVersion,
      statusMessage: 'Could not reach the online update server right now.',
    );
  }

  /// Downloads the release APK with progress reporting and invokes Android installer.
  Future<AppUpdateInstallResult> downloadAndInstallUpdate(
    AppUpdateInfo info, {
    void Function(double progress)? onProgress,
  }) async {
    final url = info.downloadUrl;
    if (url == null || url.isEmpty) {
      return const AppUpdateInstallResult(
        success: false,
        message: 'No APK download link was provided for this release.',
      );
    }

    try {
      final request = http.Request('GET', Uri.parse(url));
      request.headers['User-Agent'] = 'OmniSense-Android-Updater';
      final streamed = await _client.send(request).timeout(const Duration(seconds: 60));

      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        return AppUpdateInstallResult(
          success: false,
          message: 'Download failed (HTTP ${streamed.statusCode}).',
        );
      }

      final baseTemp = tempDirProvider != null
          ? await tempDirProvider!()
          : await getTemporaryDirectory();
      final updatesDir = Directory(p.join(baseTemp.path, 'updates'));
      if (!await updatesDir.exists()) {
        await updatesDir.create(recursive: true);
      }
      final outFile = File(p.join(updatesDir.path, 'omnisense-update.apk'));
      final sink = outFile.openWrite();

      final totalBytes = streamed.contentLength ?? 0;
      int receivedBytes = 0;
      final List<int> magicBytes = [];

      await for (final chunk in streamed.stream) {
        if (magicBytes.length < 4) {
          magicBytes.addAll(chunk.take(4 - magicBytes.length));
        }
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (onProgress != null) {
          final pct = totalBytes > 0
              ? (receivedBytes / totalBytes).clamp(0.0, 1.0)
              : math.min(0.95, receivedBytes / (120 * 1024 * 1024));
          onProgress(pct);
        }
      }
      await sink.flush();
      await sink.close();

      // Verify APK ZIP magic header ('PK') so HTML error pages are never launched
      if (magicBytes.length < 2 || magicBytes[0] != 0x50 || magicBytes[1] != 0x4B) {
        return const AppUpdateInstallResult(
          success: false,
          message: 'Downloaded file was not a valid Android APK package.',
        );
      }

      onProgress?.call(1.0);
      final status = await _updaterChannel.invokeMethod<String>(
        'installApk',
        {'path': outFile.path},
      );

      if (status == 'permission_required') {
        return const AppUpdateInstallResult(
          success: false,
          permissionRequired: true,
          message:
              'Please allow "Install unknown apps" for OmniSense in Android settings, then tap Install again.',
        );
      }
      return const AppUpdateInstallResult(
        success: true,
        message: 'Update downloaded. Confirm installation on the Android prompt.',
      );
    } catch (e) {
      debugPrint('[UPDATER ERROR] Download/install failed: $e');
      return AppUpdateInstallResult(
        success: false,
        message: 'Failed to download update: $e',
      );
    }
  }
}

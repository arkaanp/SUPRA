/// Shared human-readable formatting helpers for SUPRA mobile UI.
class SupraFormatters {
  SupraFormatters._();

  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  /// Formats a timestamp as `HH:mm WIB` (UTC+7).
  static String wibClock(DateTime dt) {
    final wib = dt.toUtc().add(const Duration(hours: 7));
    final hh = wib.hour.toString().padLeft(2, '0');
    final mm = wib.minute.toString().padLeft(2, '0');
    return '$hh:$mm WIB';
  }

  /// Formats a timestamp as `23 Nov, 13:00 WIB` (UTC+7).
  static String wibDateTime(DateTime dt) {
    final wib = dt.toUtc().add(const Duration(hours: 7));
    final mon = _months[(wib.month - 1).clamp(0, 11)];
    final hh = wib.hour.toString().padLeft(2, '0');
    final mm = wib.minute.toString().padLeft(2, '0');
    return '${wib.day} $mon, $hh:$mm WIB';
  }

  /// Maps internal provider slugs to readable source names.
  static String providerName(String? source) {
    switch (source) {
      case 'openaq':
        return 'OpenAQ';
      case 'open_meteo_cams':
        return 'CAMS model';
      case 'open_meteo':
        return 'Open-Meteo';
      case 'tomtom':
        return 'TomTom';
      case 'bmkg':
        return 'BMKG';
      case 'commute_shiorilabs':
        return 'Commute / Shiori Labs';
      case 'osrm':
        return 'OSRM';
      case 'valhalla':
        return 'Valhalla';
      case null:
      case '':
        return 'Unavailable';
      default:
        return source.replaceAll('_', ' ');
    }
  }

  /// Maps internal travel mode strings to readable labels.
  static String modeName(String? mode) {
    switch (mode) {
      case 'car':
        return 'Car';
      case 'motorcycle':
        return 'Motorcycle';
      case 'walk':
        return 'Walking';
      case 'public_transit':
        return 'Public Transit';
      case null:
      case '':
        return 'Commute';
      default:
        return mode.replaceAll('_', ' ');
    }
  }

  /// Maps internal AI model identifiers to concise, user-friendly badges.
  static String modelDisplayLabel(String? model) {
    if (model == null || model.trim().isEmpty) return '';
    final lower = model.toLowerCase();
    if (lower.startsWith('gemini')) return 'Gemini AI';
    if (lower == 'supra-guardrail' || lower == 'supra-scope') {
      return 'Scope guide';
    }
    if (lower == 'supra-data-summary') return 'Verified data summary';
    if (lower == 'unavailable') return 'Unavailable';
    return 'SUPRA AI';
  }

  /// Strips raw Dart exception class prefixes from user-visible error strings.
  static String cleanError(Object error) {
    return error.toString().replaceFirst(
      RegExp(r'^(Exception|StateError|FormatException|AuthException):\s*'),
      '',
    );
  }

  /// Extracts a short publisher host name from a URL (e.g. `antaranews.com`).
  static String extractHost(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (host.isEmpty) return 'Publisher link';
    return host.startsWith('www.') ? host.substring(4) : host;
  }

  /// Summarizes a list of 0-based Monday..Sunday weekday indices concisely.
  static String weekdaySummary(List<int> days) {
    final valid = days.where((d) => d >= 0 && d < 7).toSet().toList()..sort();
    if (valid.isEmpty) return 'No days';
    if (valid.length == 7) return 'Daily';
    if (valid.length == 5 &&
        valid[0] == 0 &&
        valid[1] == 1 &&
        valid[2] == 2 &&
        valid[3] == 3 &&
        valid[4] == 4) {
      return 'Weekdays';
    }
    if (valid.length == 2 && valid[0] == 5 && valid[1] == 6) {
      return 'Weekends';
    }
    return valid.map((d) => _weekdays[d]).join(', ');
  }

  /// Removes redundant raw `Source: https://...` trailing lines from notification previews.
  static String cleanNotificationPreview(String body) {
    final cleanedLines = body
        .split('\n')
        .where((line) => !RegExp(r'^\s*Source:\s*https?://', caseSensitive: false).hasMatch(line))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    return cleanedLines.join('\n');
  }
}

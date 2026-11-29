import '../config/map_config.dart';
import '../models/location.dart';
import '../models/ml_forecast.dart';
import 'supra_api_service.dart';

class ForecastRepository {
  ForecastRepository({this.load, bool? useNetwork, DateTime Function()? now})
    : useNetwork = useNetwork ?? (load != null || !MapConfig.isTestEnvironment),
      now = now ?? DateTime.now;
  static final instance = ForecastRepository();
  final Future<Map<String, dynamic>> Function(LatLng)? load;
  final bool useNetwork;
  final DateTime Function() now;
  final _cache = <String, (DateTime, MlForecast)>{};
  final _pending = <String, Future<MlForecast>>{};
  Future<MlForecast> at(LatLng point, {bool refresh = false}) async {
    if (!useNetwork) throw StateError('ML service unavailable offline');
    final scope = load != null
        ? 'test'
        : SupraService.instance.currentUser?.id ?? 'signed-out';
    final key = '$scope:${point.latitude},${point.longitude}';
    final cached = _cache[key];
    final currentNow = now();
    if (!refresh &&
        cached != null &&
        currentNow.difference(cached.$1) >= Duration.zero &&
        currentNow.difference(cached.$1) < const Duration(minutes: 10) &&
        cached.$2.isCurrentAt(currentNow)) {
      return cached.$2;
    }
    if (_pending.containsKey(key)) return _pending[key]!;
    final future = () async {
      final result = MlForecast.fromJson(
        await (load ?? SupraService.instance.hourlyForecast)(point),
      );
      if (!result.isCurrentAt(now()) ||
          (result.latitude - point.latitude).abs() > 0.0001 ||
          (result.longitude - point.longitude).abs() > 0.0001) {
        throw const FormatException('Stale or mismatched ML forecast');
      }
      if (load == null && SupraService.instance.currentUser?.id != scope) {
        throw StateError('Account changed');
      }
      if (_cache.length >= 16) _cache.clear();
      _cache[key] = (now(), result);
      return result;
    }();
    _pending[key] = future;
    try {
      return await future;
    } finally {
      _pending.remove(key);
    }
  }
}

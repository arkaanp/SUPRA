import '../utils/display_text.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';

import '../widgets/source_info_button.dart';

import '../config/map_config.dart';
import '../models/current_conditions.dart';
import '../models/ml_forecast.dart';
import '../services/forecast_repository.dart';
import '../models/environmental_zone.dart';
import '../widgets/route_environment_samples.dart';
import '../models/location.dart';
import '../models/route_option.dart';
import '../models/saved_trip.dart';
import '../models/commute.dart';
import '../services/conditions_repository.dart';
import '../services/geocoding_service.dart';
import '../services/routing_service.dart';
import '../services/backend_api.dart';
import '../services/ai_assistant_service.dart';
import '../services/supra_api_service.dart';
import '../services/transit_network.dart';
import '../services/commute_recommendations.dart';
import 'commutes_screen.dart';
import '../theme/app_theme.dart';
import '../widgets/interactive_location_map.dart';
import '../widgets/current_location_button.dart';
import '../widgets/transit_journey_details.dart';

class NearbySnapOption {
  final String name;
  final LatLng point;
  final double distanceKm;
  const NearbySnapOption({
    required this.name,
    required this.point,
    required this.distanceKm,
  });
}

/// Driving-route planner with explicit place selection and provider provenance.
/// Features:
/// - Map and planner share a single vertical scroll surface.
/// - Clicking a name input opens the map view with search automatically focused in typing mode.
/// - Predictive search autocomplete matching specific venues (e.g., McDonald's, Cibinong, malls).
/// - Vertical "Lokasi terdekat:" list scrolling top to bottom.
/// - Explicit "Tampilkan rute" button to confirm both locations before route and modes are rendered.
/// - Only configured routing modes are offered; no synthetic offline routes.
class TripScreen extends StatefulWidget {
  const TripScreen({
    super.key,
    this.geocodingService,
    this.routingService,
    this.forecasts,
  });
  final GeocodingService? geocodingService;
  final RoutingService? routingService;
  final ForecastRepository? forecasts;

  @override
  State<TripScreen> createState() => TripScreenState();
}

class TripScreenState extends State<TripScreen> {
  final _start = TextEditingController();
  final _destination = TextEditingController();
  final _mapSearchController = TextEditingController();
  final _mapSearchFocusNode = FocusNode();

  late final GeocodingService _geocoder;
  late final RoutingService _routingService;
  final GlobalKey<InteractiveLocationMapState> _mapKey =
      GlobalKey<InteractiveLocationMapState>();

  bool _busy = false;

  // Single Map state: Current GPS anchor defaults to Monas (Central Jakarta)
  static const LatLng _defaultCurrentLocation = LatLng(
    latitude: -6.1754,
    longitude: 106.8272,
  );
  LatLng _startCoord = _defaultCurrentLocation;
  LatLng? _destCoord;

  // Bottom box full-screen expansion state (triggered only by swiping grey bar up)
  final _pageScroll = ScrollController();

  // Picking mode state ("Pilih Lewat Peta" with live search & teleport)
  bool _isPickingOnMap = false;
  bool _isPickingStart = false;
  LatLng? _tempTappedPoint;
  String _tempTappedName =
      'Ketuk peta atau ketik di atas untuk menentukan titik';
  List<NearbySnapOption> _nearestSnapOptions = [];
  List<GeocodedPlace> _mapSearchResults = [];
  Timer? _searchDebounce;
  int _searchGeneration = 0;

  // Search state for main screen
  List<GeocodedPlace> _searchResults = [];

  // Routes state evaluated against traffic, weather, and air pollution
  List<RouteOption> _calculatedRoutes = [];
  List<EnvironmentalZone> _routeSamples = [];
  RouteOption? _routeSelection;
  RouteOption? get _selectedRoute => _routeSelection;
  set _selectedRoute(RouteOption? route) {
    _routeSelection = route;
    if (route == null) {
      AiAssistantService.instance.selectRoute(null);
      return;
    }
    final path = route.waypoints;
    final indices = path.length <= 32
        ? List.generate(path.length, (i) => i)
        : List.generate(32, (i) => i * (path.length - 1) ~/ 31);
    AiAssistantService.instance.selectRoute({
      'origin': [_startCoord.latitude, _startCoord.longitude],
      'destination': [_destCoord!.latitude, _destCoord!.longitude],
      'origin_name': _start.text,
      'destination_name': _destination.text,
      'mode': route.mode.apiValue,
      'distance_km': route.distanceKm,
      'duration_seconds': route.estimatedDuration.inSeconds,
      'waypoints': [
        for (final i in indices) [path[i].latitude, path[i].longitude],
      ],
      'instructions': route.turnSteps
          .take(12)
          .map((s) => s.length > 150 ? s.substring(0, 150) : s)
          .toList(),
    });
  }

  bool _loadingRoutes = false;
  int _routeGeneration = 0;
  TransportMode _requestedMode = TransportMode.car;
  String? _routeKey;
  String? _activeTripId;
  StreamSubscription<Position>? _gps;
  LatLng? _livePoint;
  int _gpsGeneration = 0;

  void _stopGps() {
    _gpsGeneration++;
    _gps?.cancel();
    _gps = null;
    _livePoint = null;
  }

  Future<void> _startGps() async {
    _stopGps();
    final generation = _gpsGeneration;
    bool current() =>
        mounted && _isTrackingActive && generation == _gpsGeneration;
    void unavailable() {
      if (!current()) return;
      setState(_stopGps);
      _showTopNotification(
        message: 'GPS tidak tersedia. Periksa izin dan layanan lokasi. Pratinjau tetap tersedia.',
      );
    }

    try {
      var permission = await Geolocator.checkPermission();
      if (!current()) return;
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (!current()) return;
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever ||
          !await Geolocator.isLocationServiceEnabled()) {
        unavailable();
        return;
      }
      if (!current()) return;
      _gps =
          Geolocator.getPositionStream(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 10,
            ),
          ).listen(
            (position) {
              if (!current()) return;
              final point = LatLng(
                latitude: position.latitude,
                longitude: position.longitude,
              );
              setState(() => _livePoint = point);
              _mapKey.currentState?.animateToLocation(point);
            },
            onError: (Object _) => unavailable(),
            onDone: unavailable,
            cancelOnError: true,
          );
    } catch (_) {
      unavailable();
    }
  }

  // Trip History sorting state (Recent vs Frequency)
  TripHistorySort _historySort = TripHistorySort.recent;

  // Stale fallback conditions & ML prediction toggle for Trip screen
  CurrentConditions? _originConditions;
  bool _showMlPredictions = false;
  MlForecast? _mlForecast;
  bool _loadingMl = false;
  String? _mlError;
  int _mlGeneration = 0;
  Future<void> _refreshMlForecast(LatLng point) async {
    final generation = ++_mlGeneration;
    setState(() {
      _mlForecast = null;
      _loadingMl = true;
      _mlError = null;
    });
    try {
      final result = await (widget.forecasts ?? ForecastRepository.instance).at(
        point,
      );
      if (mounted && generation == _mlGeneration) {
        setState(() => _mlForecast = result);
      }
    } catch (error) {
      if (mounted && generation == _mlGeneration) {
        setState(() => _mlError = ForecastRepository.failureMessage(error));
      }
    } finally {
      if (mounted && generation == _mlGeneration) {
        setState(() => _loadingMl = false);
      }
    }
  }

  void _toggleMl(bool value) {
    setState(() => _showMlPredictions = value);
    if (value) unawaited(_refreshMlForecast(_startCoord));
  }

  @override
  void initState() {
    super.initState();
    _geocoder = widget.geocodingService ?? GeocodingService();
    _routingService = widget.routingService ?? RoutingService();
    _start.text = 'Monas (Jakarta Pusat)';
    if (widget.routingService != null || !MapConfig.isTestEnvironment) {
      _originConditions = ConditionsRepository.staleFallbackSnapshot(
        _defaultCurrentLocation,
        DateTime.now(),
      );
      unawaited(_refreshOriginConditions(_defaultCurrentLocation));
    }
    _updateSnapOptions(_defaultCurrentLocation);
    TripHistoryStore.instance.addListener(_onTripHistoryStoreChanged);
  }

  Future<void> _refreshOriginConditions(LatLng point) async {
    if (_showMlPredictions) unawaited(_refreshMlForecast(point));
    try {
      final cond = await _routingService.conditions.at(point);
      if (mounted && _startCoord == point) {
        setState(() => _originConditions = cond);
      }
    } catch (_) {
      if (mounted && _startCoord == point && !MapConfig.isTestEnvironment) {
        setState(
          () => _originConditions = ConditionsRepository.staleFallbackSnapshot(
            point,
            DateTime.now(),
          ),
        );
      }
    }
  }

  void _onTripHistoryStoreChanged() {
    if (mounted) setState(() {});
  }

  /// Loads start and destination for a trip, resolves their coordinates, and shows the route.
  Future<void> loadAndShowRoute({
    required String start,
    required String destination,
    LatLng? startPoint,
    LatLng? destPoint,
    String? mode,
  }) async {
    if (mode != null) {
      _requestedMode = TransportMode.values.firstWhere(
        (m) => m.apiValue == mode,
        orElse: () => TransportMode.car,
      );
    }
    _start.text = start;
    _destination.text = destination;

    if (startPoint == null || destPoint == null) {
      setState(() {
        _destCoord = null;
        _calculatedRoutes = [];
        _selectedRoute = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Koordinat perjalanan ini belum dikonfirmasi. Pilih lokasi awal dan tujuan terlebih dahulu.',
          ),
        ),
      );
      return;
    }
    _startCoord = startPoint;
    _destCoord = destPoint;

    if (mounted && _destCoord != null) {
      await _fetchRoutes();
    }
  }

  @override
  void dispose() {
    _stopGps();
    TripHistoryStore.instance.removeListener(_onTripHistoryStoreChanged);
    _topNotificationTimer?.cancel();
    _searchDebounce?.cancel();
    _searchGeneration++;
    _pageScroll.dispose();
    _start.dispose();
    _destination.dispose();
    _mapSearchController.dispose();
    _mapSearchFocusNode.dispose();
    super.dispose();
  }

  void _updateSnapOptions(LatLng tap, {String? customName}) {
    final candidates = <NearbySnapOption>[];
    for (final lm in greaterJakartaLandmarks) {
      candidates.add(
        NearbySnapOption(
          name: lm.name.split(' (').first,
          point: lm.point,
          distanceKm: tap.distanceTo(lm.point),
        ),
      );
    }
    for (final st in TransitNetwork.stations) {
      final cleanName = st.name
          .replaceAll('Halte Transjakarta ', 'Halte ')
          .replaceAll('Stasiun KRL ', 'Stasiun ')
          .replaceAll('Stasiun MRT ', 'Stasiun ');
      candidates.add(
        NearbySnapOption(
          name: cleanName,
          point: st.point,
          distanceKm: tap.distanceTo(st.point),
        ),
      );
    }
    candidates.sort((a, b) => a.distanceKm.compareTo(b.distanceKm));

    final unique = <NearbySnapOption>[];
    for (final c in candidates) {
      if (!unique.any(
        (u) => u.name == c.name || u.point.distanceTo(c.point) < 0.12,
      )) {
        unique.add(c);
      }
      if (unique.length >= 8) break;
    }
    setState(() {
      _nearestSnapOptions = unique;
      if (customName != null && customName.isNotEmpty) {
        _tempTappedName = customName;
      } else {
        _tempTappedName =
            'Titik (${tap.latitude.toStringAsFixed(5)}, ${tap.longitude.toStringAsFixed(5)})';
      }
    });
  }

  Future<void> _onMapTapped(LatLng tapCoord) async {
    _searchDebounce?.cancel();
    _searchGeneration++;
    setState(() {
      _tempTappedPoint = tapCoord;
      _mapSearchResults = [];
    });
    _updateSnapOptions(tapCoord);

    try {
      final realAddress = await _geocoder.reverseGeocode(tapCoord);
      if (mounted && _tempTappedPoint == tapCoord) {
        setState(() {
          _tempTappedName = realAddress;
          _mapSearchController.text = realAddress;
        });
      }
    } catch (_) {}
  }

  void _startPickingMode({required bool forStart, bool focusSearch = false}) {
    _searchDebounce?.cancel();
    _searchGeneration++;
    _routeGeneration++;
    _loadingRoutes = false;
    final initial = forStart ? _startCoord : (_destCoord ?? _startCoord);
    final initialName = forStart
        ? _start.text
        : (_destination.text.isNotEmpty ? _destination.text : '');
    setState(() {
      _isPickingOnMap = true;
      _isPickingStart = forStart;
      _tempTappedPoint = initial;
      _mapSearchController.text = initialName;
      _mapSearchResults = [];
      _selectedRoute = null;
      _calculatedRoutes = [];
      _updateSnapOptions(initial, customName: initialName);
    });
    if (_pageScroll.hasClients) _pageScroll.jumpTo(0);
    _mapKey.currentState?.animateToLocation(initial);
    if (focusSearch) {
      Future.delayed(const Duration(milliseconds: 150), () {
        if (mounted) _mapSearchFocusNode.requestFocus();
      });
    }
  }

  void _teleportToPoint(LatLng target, String name) {
    _searchDebounce?.cancel();
    _searchGeneration++;
    setState(() {
      _tempTappedPoint = target;
      _tempTappedName = name;
      _mapSearchResults = [];
      _mapSearchController.text = name;
      _updateSnapOptions(target, customName: name);
    });
    _mapKey.currentState?.animateToLocation(target);
  }

  void _choosePlaceAndConfirm(GeocodedPlace place) {
    _searchDebounce?.cancel();
    _searchGeneration++;
    setState(() {
      if (_isPickingStart) {
        _startCoord = place.point;
        _start.text = place.name;
      } else {
        _destCoord = place.point;
        _destination.text = place.name;
      }
      _isPickingOnMap = false;
      _mapSearchResults = [];
      _tempTappedPoint = place.point;
      _tempTappedName = place.name;
      _mapSearchController.text = place.name;
      _selectedRoute = null;
      _calculatedRoutes = [];
      _stopGps();
      _isTrackingActive = false;
    });
    if (_pageScroll.hasClients) _pageScroll.jumpTo(0);
    _mapKey.currentState?.animateToLocation(place.point);
  }

  Future<void> _chooseTypedPlaceAndConfirm(String query) async {
    if (query.trim().isEmpty) return;
    _searchDebounce?.cancel();
    final generation = ++_searchGeneration;
    try {
      final results = await _geocoder.searchPlaces(query);
      if (!mounted || generation != _searchGeneration || !_isPickingOnMap) {
        return;
      }
      setState(() => _mapSearchResults = results);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            results.isEmpty
                ? 'Tempat tidak ditemukan. Coba alamat yang lebih lengkap atau pilih di peta.'
                : 'Pilih hasil pencarian untuk mengonfirmasi lokasi.',
          ),
        ),
      );
    } catch (error) {
      if (mounted && generation == _searchGeneration) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(displayError(error))));
      }
    }
  }

  void _onMapSearchChanged(String query) {
    _searchDebounce?.cancel();
    final generation = ++_searchGeneration;
    setState(() {
      _mapSearchResults = [];
      _tempTappedPoint = null;
    });
    if (query.trim().isEmpty) return;
    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      final results = await _geocoder.searchPlaces(query, remote: false);
      if (mounted && generation == _searchGeneration && _isPickingOnMap) {
        setState(() => _mapSearchResults = results);
      }
    });
  }

  void _confirmPickedLocation() {
    final point = _tempTappedPoint;
    if (point == null) return;
    final originChanged = _isPickingStart && _startCoord != point;
    final resolved = _tempTappedName.split(' (~').first;
    setState(() {
      if (_isPickingStart) {
        _startCoord = point;
        _start.text = resolved;
        if (originChanged) _originConditions = null;
      } else {
        _destCoord = point;
        _destination.text = resolved;
      }
      _isPickingOnMap = false;
      _mapSearchResults = [];
      // Do not auto-calculate route here so user can freely adjust both locations
    });
    if (_pageScroll.hasClients) _pageScroll.jumpTo(0);
    if (originChanged && !MapConfig.isTestEnvironment) {
      unawaited(_refreshOriginConditions(point));
    }
  }

  void _selectDestination(String name, LatLng point) {
    setState(() {
      _destCoord = point;
      _destination.text = name;
      _searchResults = [];
    });
  }

  Future<void> _useSavedPlace(String kind) async {
    try {
      final List<SavedPlace> places = await SupraService.instance
          .getSavedPlaces();
      if (!mounted) return;
      final matches = places.where((p) => p.kind == kind);
      if (matches.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Simpan lokasi ${placeKindLabel(kind)} terlebih dahulu.',
            ),
          ),
        );
        await _openCommutes();
        return;
      }
      _selectDestination(matches.first.label, matches.first.point);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(displayError(e))));
      }
    }
  }

  Future<void> _openCommutes() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => CommutesScreen(
        onPlan: (origin, destination, mode) {
          _requestedMode = TransportMode.values.firstWhere(
            (m) => m.apiValue == mode,
            orElse: () => TransportMode.car,
          );
          loadAndShowRoute(
            start: origin.label,
            destination: destination.label,
            startPoint: origin.point,
            destPoint: destination.point,
          );
        },
      ),
    ),
  );

  Widget _modeSelector() => DropdownButton<TransportMode>(
    value: _requestedMode,
    isExpanded: true,
    underline: const SizedBox.shrink(),
    style: const TextStyle(fontSize: 12, color: SupraTheme.onSurface),
    items: [
      for (final mode in TransportMode.values)
        DropdownMenuItem(
          value: mode,
          child: Text(
            '${mode.iconEmoji} ${mode.shortName}',
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ],
    onChanged: _loadingRoutes || _busy
        ? null
        : (mode) {
            if (mode == null) return;
            final hadRoutes = _calculatedRoutes.isNotEmpty;
            setState(() => _requestedMode = mode);
            if (hadRoutes) _fetchRoutes();
          },
  );

  /// Selects a historical trip from Trip History and loads/renders its route
  void _selectTripHistoryItem(SavedTrip trip) {
    setState(() {
      _requestedMode = TransportMode.values.firstWhere(
        (m) => m.apiValue == trip.mode,
        orElse: () => TransportMode.car,
      );
      _start.text = trip.start;
      _startCoord = trip.startPoint;
      _destination.text = trip.destination;
      _destCoord = trip.destPoint;
      _searchResults = [];
    });
    _fetchRoutes();
  }

  /// Handles deleting or reducing frequency of a trip item
  void _handleDeleteTrip(SavedTrip trip) {
    if (_busy) return;
    if (trip.frequency > 1) {
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (ctx) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: const Color(0xFFCBD5E1),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    trip.routeLabel,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14,
                      color: SupraTheme.onSurface,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Frekuensi saat ini: ${trip.frequency} perjalanan tercatat',
                    style: const TextStyle(
                      fontSize: 12,
                      color: SupraTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  ListTile(
                    leading: const CircleAvatar(
                      backgroundColor: Color(0xFFEFF6FF),
                      child: Icon(
                        Icons.exposure_minus_1,
                        color: SupraTheme.brand,
                        size: 20,
                      ),
                    ),
                    title: const Text(
                      'Kurangi frekuensi (-1)',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    subtitle: Text(
                      'Kurangi jumlah dari ${trip.frequency}x menjadi ${trip.frequency - 1}x',
                      style: const TextStyle(
                        fontSize: 11,
                        color: SupraTheme.textSecondary,
                      ),
                    ),
                    onTap: () async {
                      Navigator.of(ctx).pop();
                      if (!await _deleteHistoryEvents(trip.eventIds.take(1))) {
                        return;
                      }
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            'Frekuensi perjalanan untuk "${trip.destination}" menjadi ${trip.frequency - 1}x',
                          ),
                          duration: const Duration(seconds: 2),
                        ),
                      );
                    },
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const CircleAvatar(
                      backgroundColor: Color(0xFFFEE2E2),
                      child: Icon(
                        Icons.delete_forever,
                        color: Color(0xFFDC2626),
                        size: 20,
                      ),
                    ),
                    title: const Text(
                      'Hapus perjalanan',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        color: Color(0xFFDC2626),
                      ),
                    ),
                    subtitle: const Text(
                      'Hapus rute ini dari riwayat perjalanan',
                      style: TextStyle(
                        fontSize: 11,
                        color: SupraTheme.textSecondary,
                      ),
                    ),
                    onTap: () async {
                      Navigator.of(ctx).pop();
                      if (!await _deleteHistoryEvents(trip.eventIds)) return;
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            'Perjalanan ke "${trip.destination}" dihapus dari riwayat',
                          ),
                          duration: const Duration(seconds: 3),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          );
        },
      );
    } else {
      _deleteHistoryEvents(trip.eventIds);
    }
  }

  Future<bool> _deleteHistoryEvents(Iterable<String> ids) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      for (final id in ids.toList()) {
        await SupraService.instance.deleteTrip(id);
      }
      return true;
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Perjalanan gagal dihapus: ${displayError(error)}'),
          ),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Calculates and confirms the route between Start and Destination.
  /// Only called when the user explicitly clicks "Tampilkan rute".
  Future<void> _fetchRoutes() async {
    if (_destCoord == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Pilih tujuan terlebih dahulu'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    if (_showMlPredictions) unawaited(_refreshMlForecast(_startCoord));
    final generation = ++_routeGeneration;
    final key =
        '${_startCoord.latitude},${_startCoord.longitude}:${_destCoord!.latitude},${_destCoord!.longitude}';
    final previous = _routeKey == key
        ? List<RouteOption>.of(_calculatedRoutes)
        : <RouteOption>[];
    setState(() {
      _routeSamples = [];
      _loadingRoutes = true;
      _stopGps();
      _isTrackingActive = false;
      _calculatedRoutes = [];
      _selectedRoute = null;
    });

    try {
      final fetched = await _routingService.calculateMode(
        start: _startCoord,
        destination: _destCoord!,
        mode: _requestedMode,
      );
      final routes = CommuteRecommendations.rank([
        ...previous.where((r) => r.mode != _requestedMode),
        ...fetched,
      ]);

      if (mounted && generation == _routeGeneration) {
        setState(() {
          _calculatedRoutes = routes;
          _routeKey = key;
          _selectedRoute = routes.firstWhere(
            (r) => r.mode == _requestedMode,
            orElse: () => routes.first,
          );
          _loadingRoutes = false;
        });

        if (_pageScroll.hasClients) _pageScroll.jumpTo(0);
        // When show route is finished, center and zoom in/out the view such that it shows the whole route
        final points = _selectedRoute?.waypoints ?? [_startCoord, _destCoord!];
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _mapKey.currentState?.fitToRoute(points);
        });
      }
    } catch (error) {
      if (mounted && generation == _routeGeneration) {
        setState(() {
          _loadingRoutes = false;
          _calculatedRoutes = previous;
          _selectedRoute = previous.isEmpty ? null : previous.first;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _requestedMode == TransportMode.publicTransit
                  ? error is ApiException && error.status == 404
                        ? 'Tidak ada jadwal transportasi umum ke tujuan ini dalam 6 jam ke depan. Periksa jam layanan dan stasiun terdekat.'
                        : 'Pencarian transportasi umum gagal. Layanan mungkin sedang memulai atau penyedia jadwal tidak tersedia. Coba lagi.'
                  : 'Rute tidak tersedia. Periksa koneksi dan coba lagi.',
            ),
          ),
        );
      }
    }
  }

  Color _getRouteColor(TransportMode mode) {
    switch (mode) {
      case TransportMode.car:
        return const Color(0xFF2563EB); // Royal Blue
      case TransportMode.motorcycle:
        return const Color(0xFFF59E0B); // Amber / Orange
      case TransportMode.publicTransit:
        return const Color(0xFF0F766E); // Teal
      case TransportMode.walk:
        return const Color(0xFF7C3AED);
    }
  }

  bool _isTrackingActive = false;

  // Floating top notification popup state (never blocks the bottom sheet/buttons)
  String? _topNotificationMessage;
  IconData? _topNotificationIcon;
  Color _topNotificationColor = SupraTheme.brand;
  Timer? _topNotificationTimer;

  void _showTopNotification({
    required String message,
    IconData icon = Icons.navigation_rounded,
    Color color = SupraTheme.brand,
    Duration duration = const Duration(seconds: 4),
  }) {
    _topNotificationTimer?.cancel();
    setState(() {
      _topNotificationMessage = message;
      _topNotificationIcon = icon;
      _topNotificationColor = color;
    });
    _topNotificationTimer = Timer(duration, () {
      if (mounted) {
        setState(() {
          _topNotificationMessage = null;
        });
      }
    });
  }

  void _dismissTopNotification() {
    _topNotificationTimer?.cancel();
    if (mounted) {
      setState(() {
        _topNotificationMessage = null;
      });
    }
  }

  /// Confirms the trip: saves to TripHistoryStore and backend, focuses map
  /// camera on the start location, and begins tracking user location towards destination.
  Future<void> _confirmTripAndStartTracking() async {
    if (_busy || _destCoord == null || _selectedRoute == null) return;
    setState(() {
      _busy = true;
    });
    final startName = _start.text;
    final destName = _destination.text;
    try {
      // Only a successful backend confirmation becomes history.
      final trip = await SupraService.instance.createTrip(
        start: startName,
        destination: destName,
        departure: DateTime.now(),
        startPoint: _startCoord,
        destPoint: _destCoord!,
        mode: _selectedRoute!.mode.apiValue,
        routeWaypoints: _selectedRoute!.waypoints,
      );
      _activeTripId = trip.id;
      if (!mounted) return;
      setState(() => _isTrackingActive = true);

      // 3. Focus on the start location to begin tracking location
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _mapKey.currentState?.animateToLocation(_startCoord);
      });

      // 4. Confirmation notification displayed on top (not blocking the bottom buttons)
      if (mounted) {
        _showTopNotification(
          message: 'Perjalanan tersimpan: $startName → $destName. Rute aktif.',
          icon: Icons.navigation_rounded,
          color: SupraTheme.brand,
        );
      }
      unawaited(_startGps());
    } catch (e) {
      if (mounted) {
        _showTopNotification(
          message: 'Perjalanan gagal disimpan: ${displayError(e)}',
          icon: Icons.error_outline,
          color: const Color(0xFFEF4444),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Prompts a confirmation dialog before cancelling live trip tracking to prevent accidental touches.
  Future<void> _promptCancelTrackingConfirmation() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          title: Row(
            children: const [
              Icon(
                Icons.warning_amber_rounded,
                color: Color(0xFFDC2626),
                size: 24,
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Tutup pratinjau rute?',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: SupraTheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            'Tutup pratinjau rute ke ${_destination.text}? Perjalanan yang dikonfirmasi tetap tersimpan di riwayat. Pelacakan lokasi akan berhenti.',
            style: const TextStyle(
              fontSize: 13,
              color: SupraTheme.textSecondary,
              height: 1.4,
            ),
          ),
          actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text(
                'Lanjutkan pratinjau',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: SupraTheme.textSecondary,
                  fontSize: 13,
                ),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
                minimumSize: const Size(128, 42),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                elevation: 0,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text(
                'Tutup pratinjau',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
              ),
            ),
          ],
        );
      },
    );

    if (confirmed == true && mounted) {
      _cancelTracking();
    }
  }

  /// Cancels active trip tracking, restoring the Confirm button and re-centering camera to full route.
  Future<void> _cancelTracking() async {
    if (_activeTripId != null) {
      try {
        await SupraService.instance.finishTrip(_activeTripId!);
      } catch (e) {
        if (mounted) {
          _showTopNotification(
            message: 'Peringatan perjalanan gagal diakhiri: ${displayError(e)}',
          );
        }
        return;
      }
      _activeTripId = null;
    }
    if (!mounted) return;
    setState(() {
      _stopGps();
      _isTrackingActive = false;
    });
    final routeWaypoints =
        _selectedRoute?.waypoints ??
        (_destCoord != null ? [_startCoord, _destCoord!] : [_startCoord]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapKey.currentState?.fitToRoute(routeWaypoints);
    });
    _showTopNotification(
      message: 'Pratinjau rute ditutup',
      icon: Icons.info_outline,
      color: const Color(0xFF475569),
    );
  }

  /// Builds a floating top notification popup that displays confirmations
  /// without obstructing or blocking the bottom sheet and action buttons.
  Widget _buildTopNotificationPopup() {
    if (_topNotificationMessage == null) return const SizedBox.shrink();

    return Positioned(
      top: 10,
      left: 12,
      right: 12,
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: _topNotificationColor,
            borderRadius: BorderRadius.circular(14),
            boxShadow: const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 10,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (_topNotificationIcon != null) ...[
                Icon(_topNotificationIcon, color: Colors.white, size: 20),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  _topNotificationMessage!,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              InkWell(
                onTap: _dismissTopNotification,
                child: const Padding(
                  padding: EdgeInsets.all(2),
                  child: Icon(Icons.close, color: Colors.white70, size: 18),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sortedTrips = TripHistoryStore.instance.getSortedTrips(_historySort);

    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, viewport) => Stack(
            children: [
              SingleChildScrollView(
                key: const ValueKey('trip-page-scroll'),
                controller: _pageScroll,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      height: (viewport.maxHeight * 0.42).clamp(220.0, 400.0),
                      child: Stack(
                        children: [
                          InteractiveLocationMap(
                            key: _mapKey,
                            height: double.infinity,
                            borderRadius: BorderRadius.zero,
                            selectedLocation: _isPickingOnMap
                                ? _tempTappedPoint
                                : (_destCoord ?? _startCoord),
                            secondaryLocation: _isPickingOnMap
                                ? null
                                : (_livePoint ??
                                      (_destCoord != null
                                          ? _startCoord
                                          : null)),
                            selectedLabel: _isPickingOnMap
                                ? (_isPickingStart ? 'S' : 'D')
                                : (_destCoord != null ? 'D' : 'S'),
                            secondaryLabel: _isPickingOnMap
                                ? null
                                : (_livePoint == null ? 'S' : 'GPS'),
                            routeWaypoints: _selectedRoute?.waypoints,
                            routeStartName: _start.text,
                            routeDestinationName: _destination.text,
                            onEnvironmentalSamplesChanged: (samples) {
                              if (mounted) {
                                setState(() => _routeSamples = samples);
                              }
                            },
                            routeColor: _selectedRoute != null
                                ? _getRouteColor(_selectedRoute!.mode)
                                : null,
                            isInteractive: _isPickingOnMap,
                            showFooter: false,
                            onLocationChanged: (tapCoord) {
                              if (_isPickingOnMap) {
                                _onMapTapped(tapCoord);
                              }
                            },
                          ),

                          // Map-Picking Top Search & Teleport Bar (positioned below top layer controls)
                          if (_isPickingOnMap)
                            Positioned(
                              top: 42,
                              left: 10,
                              right: 10,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.white,
                                      borderRadius: BorderRadius.circular(14),
                                      boxShadow: const [
                                        BoxShadow(
                                          color: Color(0x2E000000),
                                          blurRadius: 8,
                                          offset: Offset(0, 2),
                                        ),
                                      ],
                                      border: Border.all(
                                        color: const Color(0xFFE2E8F0),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        IconButton(
                                          icon: const Icon(
                                            Icons.arrow_back,
                                            color: SupraTheme.onSurface,
                                            size: 20,
                                          ),
                                          tooltip: 'Kembali',
                                          onPressed: () => setState(
                                            () => _isPickingOnMap = false,
                                          ),
                                          visualDensity: VisualDensity.compact,
                                        ),
                                        const SizedBox(width: 4),
                                        Expanded(
                                          child: TextField(
                                            controller: _mapSearchController,
                                            focusNode: _mapSearchFocusNode,
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                            ),
                                            decoration: InputDecoration(
                                              hintText: _isPickingStart
                                                  ? 'Cari lokasi awal (Enter untuk pencarian daring)'
                                                  : 'Cari tujuan (Enter untuk pencarian daring)',
                                              border: InputBorder.none,
                                              isDense: true,
                                              contentPadding:
                                                  const EdgeInsets.symmetric(
                                                    vertical: 8,
                                                  ),
                                            ),
                                            onChanged: _onMapSearchChanged,
                                            onSubmitted: (val) =>
                                                _chooseTypedPlaceAndConfirm(
                                                  val,
                                                ),
                                          ),
                                        ),
                                        if (_mapSearchController
                                            .text
                                            .isNotEmpty)
                                          IconButton(
                                            icon: const Icon(
                                              Icons.close,
                                              size: 16,
                                              color: SupraTheme.textSecondary,
                                            ),
                                            onPressed: () {
                                              _mapSearchController.clear();
                                              _onMapSearchChanged('');
                                            },
                                            visualDensity:
                                                VisualDensity.compact,
                                          )
                                        else
                                          const Padding(
                                            padding: EdgeInsets.only(right: 6),
                                            child: Icon(
                                              Icons.search,
                                              size: 20,
                                              color: SupraTheme.brand,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),

                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: Material(
                                      color: Colors.white,
                                      borderRadius: BorderRadius.circular(20),
                                      child: CurrentLocationButton(
                                        onSelected: (point, address) {
                                          _mapSearchFocusNode.unfocus();
                                          _teleportToPoint(point, address);
                                        },
                                      ),
                                    ),
                                  ),

                                  // Live Autocomplete Suggestions dropdown on Map
                                  if (_mapSearchResults.isNotEmpty)
                                    Container(
                                      margin: const EdgeInsets.only(top: 6),
                                      constraints: const BoxConstraints(
                                        maxHeight: 180,
                                      ),
                                      child: Material(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(12),
                                        elevation: 6,
                                        shadowColor: const Color(0x33000000),
                                        child: ListView.separated(
                                          shrinkWrap: true,
                                          padding: EdgeInsets.zero,
                                          itemCount: _mapSearchResults.length,
                                          separatorBuilder: (context, _) =>
                                              const Divider(height: 1),
                                          itemBuilder: (context, i) {
                                            final place = _mapSearchResults[i];
                                            return ListTile(
                                              dense: true,
                                              leading: const Icon(
                                                Icons.location_on,
                                                color: SupraTheme.brand,
                                                size: 18,
                                              ),
                                              title: Text(
                                                place.name,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              subtitle: Text(
                                                place.displayName,
                                                style: const TextStyle(
                                                  fontSize: 10,
                                                  color:
                                                      SupraTheme.textSecondary,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                              onTap: () {
                                                _choosePlaceAndConfirm(place);
                                              },
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),

                          if (!_isPickingOnMap)
                            Positioned(
                              top: 42,
                              left: 10,
                              child: FilledButton.tonalIcon(
                                onPressed: _showMapConditions,
                                icon: const Icon(
                                  Icons.sensors_rounded,
                                  size: 16,
                                ),
                                label: const Text('Kondisi lokasi awal'),
                                style: FilledButton.styleFrom(
                                  backgroundColor: Colors.white,
                                  foregroundColor: SupraTheme.onSurface,
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildBottomSheetContent(sortedTrips),
                  ],
                ),
              ),
              _buildTopNotificationPopup(),
            ],
          ),
        ),
      ),
    );
  }

  void _showMapConditions() {
    final now = DateTime.now();
    final conditions = (_selectedRoute?.conditions ?? _originConditions)
        ?.agedAt(now);
    final weather = conditions?.weather;
    final speed = conditions?.traffic.number('speed_kmh');
    final aqi = conditions?.aqiSignal.usAqi?.round();
    final pm25 =
        _selectedRoute?.pm25UgM3 ?? conditions?.airQuality.number('pm25_ug_m3');
    final rain =
        _selectedRoute?.rainfallMm ?? weather?.number('precipitation_mm');
    final rainLabel = weather?.kind == 'provider_forecast'
        ? 'Prakiraan hujan'
        : 'Hujan';
    final rainValue = rain == null
        ? (weather?.data?['description'] ?? 'tidak tersedia')
        : '${rain.toStringAsFixed(1)} mm';
    final hour = _showMlPredictions ? _mlForecast?.nextAt(now) : null;
    final readings = <(String, bool)>[
      if (_showMlPredictions)
        (
          hour != null
              ? 'Prakiraan ML · ${formatWib(hour.targetTime)}'
              : _loadingMl
              ? 'Memuat prakiraan…'
              : _mlError ?? 'Prakiraan ML kedaluwarsa',
          false,
        ),
      if (hour != null) ...[
        if (hour.displayAqi != null)
          (
            'AQI ${hour.displayAqi!.round()}${hour.providerAqi != null
                ? ' prakiraan'
                : hour.estimatedAqi != null
                ? ' perkiraan ML'
                : ''}',
            false,
          ),
        (
          'Hujan ${hour.precipitationMm.toStringAsFixed(1)} mm (${(hour.rainProbability * 100).round()}%)',
          false,
        ),
        ('Suhu ${hour.temperatureC.round()}°C', false),
      ] else ...[
        if (aqi != null) ('AQI $aqi', conditions?.aqiSignal.isStale == true),
        if (pm25 != null)
          (
            'PM2.5 ${pm25.toStringAsFixed(1)} µg/m³',
            conditions?.airQuality.isStale == true,
          ),
        ('$rainLabel $rainValue', weather?.isStale == true),
      ],
      (
        speed == null
            ? 'Lalu lintas: ${conditions?.traffic.unavailableLabel.toLowerCase() ?? 'tidak tersedia'}'
            : 'Lalu lintas ${speed.round()} km/h',
        speed != null && conditions?.traffic.isStale == true,
      ),
    ];
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Kondisi lokasi awal'),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final reading in readings)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _readingText([reading], const TextStyle(fontSize: 14)),
              ),
          ],
        ),
        actions: [
          SourceInfoButton(
            title: 'Sumber kondisi perjalanan',
            details: [
              if (_showMlPredictions && _mlForecast != null)
                '${_mlForecast!.modelId} · PyTorch\n${_mlForecast!.attribution}',
              conditions?.sourceDetails ?? 'Data sumber belum tersedia.',
            ].join('\n\n'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Tutup'),
          ),
        ],
      ),
    );
  }

  Widget _readingText(List<(String, bool)> readings, TextStyle style) =>
      Text.rich(
        TextSpan(
          style: style,
          children: [
            for (final (index, reading) in readings.indexed) ...[
              if (index > 0) const TextSpan(text: ' · '),
              TextSpan(text: reading.$1),
              if (reading.$2)
                TextSpan(
                  text: ' · data lama',
                  style: TextStyle(
                    color: const Color(0xFF64748B),
                    fontSize: ((style.fontSize ?? 14) - 2).clamp(9.0, 12.0),
                    fontWeight: FontWeight.w400,
                  ),
                ),
            ],
          ],
        ),
      );

  Widget _buildMlPredictionToggleChip() {
    return FilterChip(
      showCheckmark: false,
      selected: _showMlPredictions,
      label: Text(
        _showMlPredictions ? 'Prediksi ML: Aktif' : 'Prediksi ML',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: _showMlPredictions ? Colors.white : SupraTheme.onSurface,
        ),
      ),
      avatar: Icon(
        Icons.psychology_rounded,
        size: 14,
        color: _showMlPredictions ? Colors.white : SupraTheme.brand,
      ),
      selectedColor: SupraTheme.brand,
      checkmarkColor: Colors.white,
      backgroundColor: const Color(0xFFF1F5F9),
      side: BorderSide(
        color: _showMlPredictions ? SupraTheme.brand : const Color(0xFFE2E8F0),
      ),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
      onSelected: _toggleMl,
    );
  }

  Widget _buildBottomSheetContent(List<SavedTrip> sortedTrips) {
    // -------------------------------------------------------------------------
    // Mode A: "Pilih Lewat Peta" / Pick on Map Confirmation Sheet
    // -------------------------------------------------------------------------
    if (_isPickingOnMap) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Title
            Text(
              _isPickingStart
                  ? 'Pilih lokasi awal di peta'
                  : 'Pilih tujuan di peta',
              style: const TextStyle(
                fontWeight: FontWeight.w800,
                fontSize: 15,
                color: SupraTheme.onSurface,
              ),
            ),
            const SizedBox(height: 6),

            // Resolved address banner
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: SupraTheme.divider),
              ),
              child: Row(
                children: [
                  const Icon(Icons.place, color: SupraTheme.brand, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Terpilih: $_tempTappedName',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 12,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (_tempTappedPoint != null)
                          Text(
                            'Lat: ${_tempTappedPoint!.latitude.toStringAsFixed(4)}, Lon: ${_tempTappedPoint!.longitude.toStringAsFixed(4)}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: SupraTheme.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),

            // Nearest Locations Section Title (Only says "Lokasi terdekat:")
            const Text(
              'Lokasi terdekat:',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: SupraTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 4),

            // Vertical list of nearest locations scrolling from top to bottom
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              itemCount: _nearestSnapOptions.length,
              separatorBuilder: (context, _) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final opt = _nearestSnapOptions[i];
                final isCurrent = _tempTappedPoint == opt.point;
                final distMeters = (opt.distanceKm * 1000).round();
                return ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 0,
                  ),
                  leading: Icon(
                    Icons.place,
                    color: isCurrent
                        ? SupraTheme.brand
                        : SupraTheme.textSecondary,
                    size: 18,
                  ),
                  title: Text(
                    opt.name,
                    style: TextStyle(
                      fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
                      fontSize: 13,
                      color: isCurrent
                          ? SupraTheme.brand
                          : SupraTheme.onSurface,
                    ),
                  ),
                  subtitle: Text(
                    '$distMeters m dari titik',
                    style: const TextStyle(
                      fontSize: 11,
                      color: SupraTheme.textSecondary,
                    ),
                  ),
                  trailing: isCurrent
                      ? const Icon(
                          Icons.check,
                          size: 16,
                          color: SupraTheme.brand,
                        )
                      : null,
                  onTap: () {
                    _teleportToPoint(opt.point, opt.name);
                  },
                );
              },
            ),
            const SizedBox(height: 4),

            // Confirm Location Button
            SizedBox(
              width: double.infinity,
              height: 40,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.check_circle_outline, size: 18),
                label: const Text(
                  'Konfirmasi lokasi',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: SupraTheme.brand,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: _tempTappedPoint == null
                    ? null
                    : _confirmPickedLocation,
              ),
            ),
          ],
        ),
      );
    }

    // -------------------------------------------------------------------------
    // Mode B: Environmental Route Options (Traffic, Weather, Air Pollution Evaluation)
    // Only rendered when user explicitly clicked "Tampilkan rute"
    // -------------------------------------------------------------------------
    if (_calculatedRoutes.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _buildMlPredictionToggleChip(),
                const Spacer(),
                SizedBox(width: 130, child: _modeSelector()),
              ],
            ),
            const SizedBox(height: 4),
            // Route Header Bar (Origin ➔ Destination) with Change Button
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Color(0xFF00AA13),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _start.text,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 12,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          const Icon(
                            Icons.location_on,
                            size: 10,
                            color: Color(0xFFEE2737),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              _destination.text,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 12,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.edit, size: 14),
                  label: const Text('Ubah', style: TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    setState(() {
                      _calculatedRoutes = [];
                      _selectedRoute = null;
                      _stopGps();
                      _isTrackingActive = false;
                    });
                  },
                ),
              ],
            ),
            const Divider(height: 12),

            for (final option in _calculatedRoutes) ...[
              _buildRouteOptionCard(option, identical(option, _selectedRoute)),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 8),

            // Live Tracking Banner when tracking is active
            if (_isTrackingActive)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFBBF7D0)),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.my_location,
                      size: 15,
                      color: Color(0xFF16A34A),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _livePoint == null
                            ? 'Pratinjau rute: ${_destination.text}'
                            : 'GPS aktif · ${_livePoint!.distanceTo(_destCoord!).toStringAsFixed(1)} km garis lurus ke tujuan',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF15803D),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),

            // Dynamic Action Button: Confirm saves trip & starts tracking;
            // while tracking is active, it is replaced by "Cancel Tracking".
            SizedBox(
              width: double.infinity,
              height: 46,
              child: _isTrackingActive
                  ? ElevatedButton.icon(
                      icon: const Icon(Icons.cancel_outlined, size: 18),
                      label: const Text(
                        'Tutup pratinjau',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(
                          0xFFDC2626,
                        ), // Destructive red
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        elevation: 2,
                      ),
                      onPressed: _busy
                          ? null
                          : _promptCancelTrackingConfirmation,
                    )
                  : ElevatedButton.icon(
                      icon: _busy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.check_circle_outline, size: 18),
                      label: const Text(
                        'Konfirmasi',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: SupraTheme.brand,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        elevation: 2,
                      ),
                      onPressed: _busy ? null : _confirmTripAndStartTracking,
                    ),
            ),
            const SizedBox(height: 16),
            RouteEnvironmentSamples(samples: _routeSamples),
          ],
        ),
      );
    }

    // -------------------------------------------------------------------------
    // Mode C: Initial Origin & Destination Search (with Explicit "Tampilkan rute" button)
    // -------------------------------------------------------------------------
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Title + ML Prediction toggle in one clean non-overlapping header row
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Ke mana tujuan Anda?',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 15,
                    color: SupraTheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _buildMlPredictionToggleChip(),
            ],
          ),
          const SizedBox(height: 6),

          // Two-Row Location Box: Clicking name input opens map in typing mode!
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Column(
              children: [
                // Pick-up Row (Start)
                Row(
                  children: [
                    Container(
                      width: 12,
                      height: 12,
                      decoration: const BoxDecoration(
                        color: Color(0xFF00AA13), // Green
                        shape: BoxShape.circle,
                      ),
                      child: const Center(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                          ),
                          child: SizedBox(width: 4, height: 4),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _start,
                        readOnly: true,
                        onTap: () => _startPickingMode(
                          forStart: true,
                          focusSearch: true,
                        ),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        decoration: const InputDecoration(
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(vertical: 2),
                          hintText: 'Lokasi awal',
                          border: InputBorder.none,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.map_outlined,
                        size: 18,
                        color: SupraTheme.brand,
                      ),
                      tooltip: 'Pilih di peta',
                      onPressed: () =>
                          _startPickingMode(forStart: true, focusSearch: false),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),

                // Connector vertical dots
                Padding(
                  padding: const EdgeInsets.only(left: 5),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Column(
                      children: List.generate(
                        2,
                        (_) => Container(
                          width: 2,
                          height: 2.5,
                          margin: const EdgeInsets.symmetric(vertical: 1),
                          color: const Color(0xFF94A3B8),
                        ),
                      ),
                    ),
                  ),
                ),

                // Destination Row: Clicking name input opens map in typing mode!
                Row(
                  children: [
                    const Icon(
                      Icons.location_on,
                      size: 14,
                      color: Color(0xFFEE2737), // Red
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _destination,
                        readOnly: true,
                        onTap: () => _startPickingMode(
                          forStart: false,
                          focusSearch: true,
                        ),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        decoration: const InputDecoration(
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(vertical: 2),
                          hintText:
                              'Lokasi tujuan (misalnya Cibinong City Mall)',
                          border: InputBorder.none,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.map_outlined,
                        size: 18,
                        color: SupraTheme.brand,
                      ),
                      tooltip: 'Pilih di peta',
                      onPressed: () => _startPickingMode(
                        forStart: false,
                        focusSearch: false,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          // Real saved places and configured modes; no hardcoded Home/Work.
          Row(
            children: [
              _buildQuickActionChip(
                icon: Icons.home,
                label: 'Rumah',
                onTap: () => _useSavedPlace('home'),
              ),
              const SizedBox(width: 6),
              _buildQuickActionChip(
                icon: Icons.work,
                label: 'Kantor',
                onTap: () => _useSavedPlace('work'),
              ),
              IconButton(
                tooltip: 'Tempat dan rutinitas tersimpan',
                onPressed: _openCommutes,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                constraints: const BoxConstraints(),
                icon: const Icon(Icons.bookmarks_outlined, size: 18),
              ),
              const SizedBox(width: 6),
              Expanded(child: _modeSelector()),
            ],
          ),
          const SizedBox(height: 6),

          if (_loadingRoutes)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(
                      color: SupraTheme.brand,
                      strokeWidth: 3,
                    ),
                    SizedBox(height: 12),
                    Text(
                      'Menghitung pilihan rute…',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: SupraTheme.onSurface,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'Memuat rute dan kondisi lokasi awal',
                      style: TextStyle(
                        fontSize: 11,
                        color: SupraTheme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          // Live autocomplete search dropdown results
          else if (_searchResults.isNotEmpty)
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              itemCount: _searchResults.length,
              separatorBuilder: (context, _) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final place = _searchResults[i];
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const CircleAvatar(
                    radius: 14,
                    backgroundColor: Color(0xFFF1F5F9),
                    child: Icon(
                      Icons.location_on,
                      size: 14,
                      color: SupraTheme.brand,
                    ),
                  ),
                  title: Text(
                    place.name,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                  subtitle: Text(
                    place.displayName,
                    style: const TextStyle(
                      fontSize: 11,
                      color: SupraTheme.textSecondary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => _selectDestination(place.name, place.point),
                );
              },
            ),
          const SizedBox(height: 4),

          // Explicit "Tampilkan rute" Button: Erased while loading so it never appears in the middle
          if (!_loadingRoutes)
            SizedBox(
              width: double.infinity,
              height: 40,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.alt_route, size: 18),
                label: const Text(
                  'Tampilkan rute',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: SupraTheme.brand,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  elevation: 2,
                ),
                onPressed: _destCoord == null ? null : _fetchRoutes,
              ),
            ),
          if (!_loadingRoutes && _searchResults.isEmpty) ...[
            const SizedBox(height: 16),
            _buildTripHistoryHeader(sortedTrips.length),
            const SizedBox(height: 6),
            _buildTripHistoryList(sortedTrips),
          ],
        ],
      ),
    );
  }

  Widget _buildQuickActionChip({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return ActionChip(
      avatar: Icon(icon, size: 14, color: SupraTheme.onSurface),
      label: Text(
        label,
        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
      ),
      backgroundColor: const Color(0xFFF1F5F9),
      side: const BorderSide(color: Color(0xFFE2E8F0)),
      onPressed: onTap,
    );
  }

  Widget _buildTripHistoryHeader(int count) {
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Riwayat perjalanan',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: SupraTheme.onSurface,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: SupraTheme.brand.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '$count',
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  color: SupraTheme.brand,
                ),
              ),
            ),
          ],
        ),
        // Segmented Sort Selector on the right side: Recent vs Frequency
        Container(
          height: 28,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: const Color(0xFFF1F5F9),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFE2E8F0)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildSortSegment(
                title: 'Terbaru',
                icon: Icons.access_time_rounded,
                isSelected: _historySort == TripHistorySort.recent,
                onTap: () =>
                    setState(() => _historySort = TripHistorySort.recent),
              ),
              _buildSortSegment(
                title: 'Frekuensi',
                icon: Icons.local_fire_department_rounded,
                isSelected: _historySort == TripHistorySort.frequency,
                onTap: () =>
                    setState(() => _historySort = TripHistorySort.frequency),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSortSegment({
    required String title,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: isSelected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          boxShadow: isSelected
              ? const [
                  BoxShadow(
                    color: Color(0x14000000),
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 13,
              color: isSelected ? SupraTheme.brand : SupraTheme.textSecondary,
            ),
            const SizedBox(width: 4),
            Text(
              title,
              style: TextStyle(
                fontSize: 11,
                fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                color: isSelected ? SupraTheme.brand : SupraTheme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTripHistoryList(List<SavedTrip> trips) {
    if (trips.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(16.0),
          child: Text(
            'Belum ada perjalanan tersimpan.\nSimpan rute atau cari tujuan untuk menambahkannya.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: SupraTheme.textSecondary),
          ),
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: trips.length,
      separatorBuilder: (context, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final item = trips[i];
        final isHighFreq = item.frequency >= 4;
        return Material(
          color: Colors.transparent,
          child: ListTile(
            dense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 4,
              vertical: 2,
            ),
            leading: CircleAvatar(
              radius: 14,
              backgroundColor: _historySort == TripHistorySort.frequency
                  ? (isHighFreq
                        ? const Color(0xFFFEF3C7)
                        : const Color(0xFFF1F5F9))
                  : const Color(0xFFF1F5F9),
              child: Icon(
                _historySort == TripHistorySort.frequency
                    ? Icons.local_fire_department
                    : Icons.history,
                size: 14,
                color: _historySort == TripHistorySort.frequency
                    ? (isHighFreq ? const Color(0xFFEA580C) : SupraTheme.brand)
                    : SupraTheme.brand,
              ),
            ),
            title: Text(
              item.destination,
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 12.5,
                color: SupraTheme.onSurface,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              'Dari: ${item.start} • ${item.timeAgo}',
              style: const TextStyle(
                fontSize: 10.5,
                color: SupraTheme.textSecondary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: isHighFreq
                        ? const Color(0xFFFEF3C7)
                        : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${item.frequency}x',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: isHighFreq
                          ? const Color(0xFFB45309)
                          : SupraTheme.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: const Icon(
                    Icons.delete_outline,
                    size: 18,
                    color: SupraTheme.textSecondary,
                  ),
                  tooltip: 'Hapus atau kurangi frekuensi',
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(),
                  onPressed: () => _handleDeleteTrip(item),
                ),
              ],
            ),
            onTap: () => _selectTripHistoryItem(item),
          ),
        );
      },
    );
  }

  Widget _buildRouteOptionCard(RouteOption opt, bool isSelected) {
    IconData icon;
    Color iconColor;
    String modeLabel;
    String vehicleSub;

    switch (opt.mode) {
      case TransportMode.car:
        icon = Icons.directions_car;
        iconColor = const Color(0xFF2563EB);
        modeLabel = 'Mobil';
        vehicleSub =
            'Perkiraan waktu berkendara tanpa kondisi lalu lintas terkini';
        break;
      case TransportMode.motorcycle:
        icon = Icons.two_wheeler;
        iconColor = const Color(0xFFF59E0B);
        modeLabel = 'Motor';
        vehicleSub = 'Rute khusus motor';
        break;
      case TransportMode.publicTransit:
        icon = Icons.directions_bus;
        iconColor = const Color(0xFF0F766E);
        modeLabel = opt.title;
        vehicleSub = opt.transitJourney?.boardingSummary ?? 'Transportasi umum';
        break;
      case TransportMode.walk:
        icon = Icons.directions_walk;
        iconColor = const Color(0xFF7C3AED);
        modeLabel = 'Jalan kaki';
        vehicleSub = 'Rute pejalan kaki • Paparan luar ruangan';
        break;
    }

    final now = DateTime.now();
    final fallbackCond = (opt.conditions ?? _originConditions)?.agedAt(now);
    final mlHour = _showMlPredictions ? _mlForecast?.nextAt(now) : null;
    final effectiveSpeed = fallbackCond?.traffic.number('speed_kmh');
    final freeSpeed = fallbackCond?.traffic.number('free_flow_speed_kmh');
    final effectiveDensity =
        opt.trafficDensity ??
        (effectiveSpeed != null && freeSpeed != null && freeSpeed > 0
            ? (1.0 - effectiveSpeed / freeSpeed).clamp(0.0, 1.0)
            : null);
    final effectiveRain =
        opt.rainfallMm ?? fallbackCond?.weather.number('precipitation_mm');
    final effectivePm25 =
        opt.pm25UgM3 ?? fallbackCond?.airQuality.number('pm25_ug_m3');
    final effectiveAqi = fallbackCond?.aqiSignal.usAqi?.round();
    final trafficStale = fallbackCond?.traffic.isStale == true;
    String trafficDesc;
    if (effectiveDensity == null) {
      trafficDesc = effectiveSpeed == null
          ? 'Lalu lintas: ${fallbackCond?.traffic.unavailableLabel.toLowerCase() ?? "tidak tersedia"}'
          : 'Lalu lintas ${effectiveSpeed.round()} km/h';
    } else if (effectiveDensity < 0.35) {
      trafficDesc =
          'Lancar${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    } else if (effectiveDensity < 0.65) {
      trafficDesc =
          'Kemacetan sedang${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    } else {
      trafficDesc =
          'Kemacetan parah${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    }

    final String rainChipLabel;
    if (mlHour != null) {
      rainChipLabel =
          'ML lokasi awal · ${mlHour.precipitationMm.toStringAsFixed(1)} mm (${(mlHour.rainProbability * 100).round()}%)';
    } else if (effectiveRain != null) {
      final label = fallbackCond?.weather.kind == 'provider_forecast'
          ? 'Prakiraan hujan'
          : 'Curah hujan';
      rainChipLabel = '$label: ${effectiveRain.toStringAsFixed(1)} mm';
    } else {
      rainChipLabel =
          fallbackCond?.weather.data?['description'] as String? ??
          opt.rainLabel;
    }

    final List<(String, bool)> airReadings;
    if (mlHour?.aqi != null && mlHour?.pm25 != null) {
      airReadings = [
        (
          'ML lokasi awal · AQI AS ${mlHour!.aqi!.round()} · PM2.5 ${mlHour.pm25!.toStringAsFixed(1)} µg/m³',
          false,
        ),
      ];
    } else if (mlHour?.estimatedAqi != null) {
      airReadings = [
        (
          'Perkiraan ML · AQI ${mlHour!.estimatedAqi!.round()} · PM2.5 ${mlHour.estimatedPm25!.toStringAsFixed(1)} µg/m³',
          false,
        ),
      ];
    } else if (mlHour?.providerAqi != null) {
      airReadings = [
        ('Prakiraan AQI · ${mlHour!.providerAqi!.round()}', false),
      ];
    } else {
      airReadings = [
        if (effectiveAqi != null)
          ('AQI $effectiveAqi', fallbackCond?.aqiSignal.isStale == true),
        if (effectivePm25 != null)
          (
            'PM2.5: ${effectivePm25.toStringAsFixed(1)} µg/m³',
            fallbackCond?.airQuality.isStale == true,
          ),
        if (effectiveAqi == null && effectivePm25 == null)
          ('Kualitas udara tidak tersedia', false),
      ];
    }

    return InkWell(
      onTap: () {
        setState(() => _selectedRoute = opt);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (opt.waypoints.isNotEmpty) {
            _mapKey.currentState?.fitToRoute(opt.waypoints);
          }
        });
      },
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected
              ? SupraTheme.brand.withValues(alpha: 0.05)
              : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? SupraTheme.brand : const Color(0xFFE2E8F0),
            width: isSelected ? 2.0 : 1.0,
          ),
          boxShadow: isSelected
              ? const [
                  BoxShadow(
                    color: Color(0x14000000),
                    blurRadius: 4,
                    offset: Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 16,
                  backgroundColor: iconColor.withValues(alpha: 0.12),
                  child: Icon(icon, size: 18, color: iconColor),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              modeLabel,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (opt.isRecommended) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFDCFCE7),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                'DISARANKAN',
                                style: TextStyle(
                                  fontSize: 9,
                                  fontWeight: FontWeight.w800,
                                  color: Color(0xFF166534),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      Text(
                        vehicleSub,
                        style: const TextStyle(
                          fontSize: 10,
                          color: SupraTheme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      opt.formattedDuration,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                        color: isSelected
                            ? SupraTheme.brand
                            : SupraTheme.onSurface,
                      ),
                    ),
                    Text(
                      '${opt.distanceKm.toStringAsFixed(1)} km',
                      style: const TextStyle(
                        fontSize: 10,
                        color: SupraTheme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),

            // Environmental signals row (Traffic, Weather, Air Quality)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.traffic,
                        size: 11,
                        color: SupraTheme.textSecondary,
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: _readingText(
                          [
                            (
                              trafficDesc,
                              effectiveSpeed != null && trafficStale,
                            ),
                          ],
                          const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: SupraTheme.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: ((mlHour?.precipitationMm ?? effectiveRain ?? 0) > 0)
                        ? const Color(0xFFEFF6FF)
                        : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.water_drop_outlined,
                        size: 11,
                        color:
                            ((mlHour?.precipitationMm ?? effectiveRain ?? 0) >
                                0)
                            ? const Color(0xFF2563EB)
                            : SupraTheme.textSecondary,
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: _readingText(
                          [
                            (
                              rainChipLabel,
                              mlHour == null &&
                                  fallbackCond?.weather.isStale == true,
                            ),
                          ],
                          TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color:
                                ((mlHour?.precipitationMm ??
                                        effectiveRain ??
                                        0) >
                                    0)
                                ? const Color(0xFF1D4ED8)
                                : SupraTheme.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: (mlHour == null && effectivePm25 == null)
                        ? const Color(0xFFF1F5F9)
                        : (mlHour?.pm25 ?? effectivePm25 ?? 0) >= 35
                        ? const Color(0xFFFEF3C7)
                        : const Color(0xFFF0FDF4),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.air,
                        size: 11,
                        color: (mlHour == null && effectivePm25 == null)
                            ? Colors.grey
                            : (mlHour?.pm25 ?? effectivePm25 ?? 0) >= 35
                            ? const Color(0xFFD97706)
                            : const Color(0xFF16A34A),
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: _readingText(
                          airReadings,
                          TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: (mlHour == null && effectivePm25 == null)
                                ? Colors.grey
                                : (mlHour?.pm25 ?? effectivePm25 ?? 0) >= 35
                                ? const Color(0xFF92400E)
                                : const Color(0xFF15803D),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: SourceInfoButton(
                title: 'Sumber rute',
                details: opt.provenanceLabel,
              ),
            ),
            if (opt.transitJourney != null)
              TransitJourneyDetails(journey: opt.transitJourney!),
            // Anjuran kesehatan dan keselamatan
            if (opt.protectiveMeasures.isNotEmpty) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: opt.mode == TransportMode.motorcycle
                      ? const Color(0xFFFFFBEB)
                      : const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Icon(
                      opt.mode == TransportMode.motorcycle
                          ? Icons.warning_amber_rounded
                          : Icons.verified_user_outlined,
                      size: 14,
                      color: opt.mode == TransportMode.motorcycle
                          ? const Color(0xFFD97706)
                          : const Color(0xFF16A34A),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        opt.protectiveMeasures.first,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: opt.mode == TransportMode.motorcycle
                              ? const Color(0xFFB45309)
                              : const Color(0xFF15803D),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

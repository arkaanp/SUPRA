import 'dart:async';

import 'package:flutter/material.dart';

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
import '../services/ai_assistant_service.dart';
import '../services/supra_api_service.dart';
import '../services/transit_network.dart';
import '../services/commute_recommendations.dart';
import 'commutes_screen.dart';
import '../theme/app_theme.dart';
import '../widgets/interactive_location_map.dart';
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
/// - Persistent top map (at least half screen, always movable/zoomable even when read-only).
/// - Location input sheet with swipeable top grey bar to expand to full screen.
/// - Clicking a name input opens the map view with search automatically focused in typing mode.
/// - Predictive search autocomplete matching specific venues (e.g., McDonald's, Cibinong, malls).
/// - Vertical "Nearest Locations:" list scrolling top to bottom.
/// - Explicit "Show Route" button to confirm both locations before route and modes are rendered.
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
  bool _isSheetExpanded = false;

  // Picking mode state ("Pilih Lewat Peta" with live search & teleport)
  bool _isPickingOnMap = false;
  bool _isPickingStart = false;
  LatLng? _tempTappedPoint;
  String _tempTappedName = 'Tap on map or type above to place pin';
  List<NearbySnapOption> _nearestSnapOptions = [];
  List<GeocodedPlace> _mapSearchResults = [];
  Timer? _searchDebounce;
  int _searchGeneration = 0;

  // Routes state evaluated against traffic, weather, and air pollution
  List<RouteOption> _calculatedRoutes = [];
  List<EnvironmentalZone> _routeSamples = [];
  String? _routeError;
  TransportMode? _failedMode;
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
    } catch (_) {
      if (mounted && generation == _mlGeneration) {
        setState(() => _mlError = 'ML forecast unavailable');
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
    _start.text = 'Monas (Central Jakarta)';
    if (!MapConfig.isTestEnvironment) {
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
      final cond = await ConditionsRepository.instance.at(point);
      if (mounted) {
        setState(() => _originConditions = cond);
      }
    } catch (_) {
      if (mounted && !MapConfig.isTestEnvironment) {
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
            'This planned trip has no confirmed coordinates. Select both locations first.',
          ),
        ),
      );
      return;
    }
    _startCoord = startPoint;
    _destCoord = destPoint;
    if (!MapConfig.isTestEnvironment) {
      unawaited(_refreshOriginConditions(startPoint));
    }

    if (mounted && _destCoord != null) {
      await _fetchRoutes();
    }
  }

  @override
  void dispose() {
    TripHistoryStore.instance.removeListener(_onTripHistoryStoreChanged);
    _topNotificationTimer?.cancel();
    _searchDebounce?.cancel();
    _searchGeneration++;
    _start.dispose();
    _destination.dispose();
    _mapSearchController.dispose();
    _mapSearchFocusNode.dispose();
    super.dispose();
  }

  (List<NearbySnapOption>, String) _computeSnapOptions(
    LatLng tap, {
    String? customName,
  }) {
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
    var resolvedName = _tempTappedName;
    if (customName != null && customName.isNotEmpty) {
      resolvedName = customName;
    } else if (unique.isNotEmpty) {
      final closest = unique.first;
      final distMeters = (closest.distanceKm * 1000).round();
      resolvedName = distMeters < 50
          ? closest.name
          : '${closest.name} (~$distMeters m away)';
    }
    return (unique, resolvedName);
  }

  void _updateSnapOptions(LatLng tap, {String? customName}) {
    final (unique, resolvedName) = _computeSnapOptions(
      tap,
      customName: customName,
    );
    setState(() {
      _nearestSnapOptions = unique;
      _tempTappedName = resolvedName;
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
    final (snaps, resolvedName) = _computeSnapOptions(
      initial,
      customName: initialName,
    );
    setState(() {
      _isPickingOnMap = true;
      _isPickingStart = forStart;
      _tempTappedPoint = initial;
      _mapSearchController.text = initialName;
      _mapSearchResults = [];
      _isSheetExpanded = false;
      _selectedRoute = null;
      _calculatedRoutes = [];
      _routeError = null;
      _failedMode = null;
      _nearestSnapOptions = snaps;
      _tempTappedName = resolvedName;
    });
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
    final (snaps, resolvedName) = _computeSnapOptions(target, customName: name);
    setState(() {
      _tempTappedPoint = target;
      _tempTappedName = resolvedName;
      _mapSearchResults = [];
      _mapSearchController.text = name;
      _nearestSnapOptions = snaps;
    });
    _mapKey.currentState?.animateToLocation(target);
  }

  void _choosePlaceAndConfirm(GeocodedPlace place) {
    _searchDebounce?.cancel();
    _searchGeneration++;
    final changedStart = _isPickingStart;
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
      _routeError = null;
      _failedMode = null;
      _isTrackingActive = false;
    });
    if (changedStart && !MapConfig.isTestEnvironment) {
      unawaited(_refreshOriginConditions(place.point));
    }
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
                ? 'No matching places. Try a fuller address or choose on the map.'
                : 'Select a search result to confirm its location.',
          ),
        ),
      );
    } catch (error) {
      if (mounted && generation == _searchGeneration) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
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
    if (_tempTappedPoint == null) return;
    final resolved = _tempTappedName.split(' (~').first;
    final changedStart = _isPickingStart;
    final picked = _tempTappedPoint!;
    setState(() {
      if (_isPickingStart) {
        _startCoord = picked;
        _start.text = resolved;
      } else {
        _destCoord = picked;
        _destination.text = resolved;
      }
      _isPickingOnMap = false;
      _mapSearchResults = [];
      _routeError = null;
      _failedMode = null;
      // Do not auto-calculate route here so user can freely adjust both locations
    });
    if (changedStart && !MapConfig.isTestEnvironment) {
      unawaited(_refreshOriginConditions(picked));
    }
  }

  void _selectDestination(String name, LatLng point) {
    setState(() {
      _destCoord = point;
      _destination.text = name;
      _routeError = null;
      _failedMode = null;
    });
  }

  Future<void> _useSavedPlace(String kind) async {
    try {
      final List<SavedPlace> places = await SupraService.instance
          .getSavedPlaces();
      if (!mounted) return;
      final matches = places.where((p) => p.kind == kind);
      if (matches.isEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Save a $kind location first.')));
        await _openCommutes();
        return;
      }
      _selectDestination(matches.first.label, matches.first.point);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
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
      _routeError = null;
      _failedMode = null;
    });
    if (!MapConfig.isTestEnvironment) {
      unawaited(_refreshOriginConditions(trip.startPoint));
    }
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
                    'Current frequency: ${trip.frequency} trips recorded',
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
                      'Reduce frequency (-1)',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    subtitle: Text(
                      'Decrease count from ${trip.frequency}x to ${trip.frequency - 1}x',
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
                            'Reduced frequency for "${trip.destination}" to ${trip.frequency - 1}x',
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
                      'Delete trip completely',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        color: Color(0xFFDC2626),
                      ),
                    ),
                    subtitle: const Text(
                      'Remove this route entirely from Trip History',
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
                            'Deleted "${trip.destination}" from history',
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
          SnackBar(content: Text('Could not delete trip: $error')),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Calculates and confirms the route between Start and Destination.
  /// Only called when the user explicitly clicks "Show Route".
  Future<void> _fetchRoutes() async {
    if (_destCoord == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please select a destination first'),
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
      _isTrackingActive = false;
      _calculatedRoutes = [];
      _selectedRoute = null;
      _routeError = null;
      _failedMode = null;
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
          _routeError = null;
          _failedMode = null;
        });

        // When show route is finished, center and zoom in/out the view such that it shows the whole route
        final points = _selectedRoute?.waypoints ?? [_startCoord, _destCoord!];
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _mapKey.currentState?.fitToRoute(points);
        });
      }
    } catch (_) {
      if (mounted && generation == _routeGeneration) {
        final failedMode = _requestedMode;
        final reason = failedMode == TransportMode.publicTransit
            ? 'Route unavailable. No active transit itinerary was found within walking distance of these stops.'
            : 'Route unavailable. Could not reach the ${failedMode.displayName} routing provider right now.';
        setState(() {
          _loadingRoutes = false;
          _calculatedRoutes = previous;
          _selectedRoute = previous.isEmpty ? null : previous.first;
          _routeError = reason;
          _failedMode = failedMode;
        });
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
          message:
              'Trip saved: $startName → $destName. Route preview active (not live GPS navigation).',
          icon: Icons.navigation_rounded,
          color: SupraTheme.brand,
        );
      }
    } catch (e) {
      if (mounted) {
        _showTopNotification(
          message: 'Trip could not be saved: $e',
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
                  'Close Route Preview?',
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
            'Close this route preview to ${_destination.text}? Your confirmed trip remains in history. Live GPS navigation is not connected.',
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
                'Keep Preview',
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
                'Close Preview',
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
          _showTopNotification(message: 'Could not finish trip alerts: $e');
        }
        return;
      }
      _activeTripId = null;
    }
    if (!mounted) return;
    setState(() {
      _isTrackingActive = false;
    });
    final routeWaypoints =
        _selectedRoute?.waypoints ??
        (_destCoord != null ? [_startCoord, _destCoord!] : [_startCoord]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mapKey.currentState?.fitToRoute(routeWaypoints);
    });
    _showTopNotification(
      message: 'Route preview closed',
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

    // Flex layout: Map occupies at least half of the screen unless the user swipes
    // the grey bar area to expand the bottom box to full screen.
    final int mapFlex;
    final int sheetFlex;
    if (_isSheetExpanded) {
      mapFlex = 0;
      sheetFlex = 100;
    } else {
      mapFlex = 42;
      sheetFlex = 58;
    }

    return Scaffold(
      backgroundColor: const Color(0xFFF1F5F9),
      body: SafeArea(
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // =================================================================
                // 1. TOP MAP (Always movable/zoomable even when read-only)
                // =================================================================
                if (!_isSheetExpanded)
                  Expanded(
                    flex: mapFlex,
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
                              : (_destCoord != null ? _startCoord : null),
                          selectedLabel: _isPickingOnMap
                              ? (_isPickingStart ? 'S' : 'D')
                              : (_destCoord != null ? 'D' : 'S'),
                          secondaryLabel: _isPickingOnMap ? null : 'S',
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
                                        tooltip: 'Back',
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
                                                ? 'Search start (Enter to search online)'
                                                : 'Search destination (Enter to search online)',
                                            border: InputBorder.none,
                                            isDense: true,
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                  vertical: 8,
                                                ),
                                          ),
                                          onChanged: _onMapSearchChanged,
                                          onSubmitted: (val) =>
                                              _chooseTypedPlaceAndConfirm(val),
                                        ),
                                      ),
                                      if (_mapSearchController.text.isNotEmpty)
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
                                          visualDensity: VisualDensity.compact,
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
                                                color: SupraTheme.textSecondary,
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

                        // Environmental Status Header Badge (Traffic, Weather, PM2.5) positioned cleanly below top layer bar
                        if (!_isPickingOnMap &&
                            (_selectedRoute != null ||
                                _originConditions != null))
                          Positioned(
                            top: 42,
                            left: 10,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth:
                                    MediaQuery.of(context).size.width - 70,
                              ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.95),
                                  borderRadius: BorderRadius.circular(20),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Color(0x14000000),
                                      blurRadius: 4,
                                      offset: Offset(0, 2),
                                    ),
                                  ],
                                  border: Border.all(
                                    color: const Color(0xFFE2E8F0),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _showMlPredictions
                                          ? Icons.psychology_rounded
                                          : Icons.sensors_rounded,
                                      size: 13,
                                      color: SupraTheme.brand,
                                    ),
                                    const SizedBox(width: 5),
                                    Flexible(
                                      child: Text(
                                        _buildMapConditionsBadgeText(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: SupraTheme.onSurface,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),

                // =================================================================
                // 2. BOTTOM SHEET (Trip planner & Environmental Route selector)
                // =================================================================
                Expanded(
                  flex: sheetFlex,
                  child: Material(
                    color: Colors.white,
                    borderRadius: _isSheetExpanded
                        ? BorderRadius.zero
                        : const BorderRadius.vertical(top: Radius.circular(22)),
                    elevation: 6,
                    shadowColor: const Color(0x33000000),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Top Grey Area Swipe Handle Bar
                        _buildSwipeableGreyBar(),

                        // Sheet Body
                        Expanded(child: _buildBottomSheetContent(sortedTrips)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            // Floating top notification popup (does not block the bottom)
            _buildTopNotificationPopup(),
          ],
        ),
      ),
    );
  }

  /// Builds the top grey bar handle that only allows expanding to full screen
  /// when explicitly swiped up, or collapsing when swiped down.
  Widget _buildSwipeableGreyBar() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: (details) {
        if (details.primaryDelta != null) {
          if (details.primaryDelta! < -8 && !_isSheetExpanded) {
            setState(() => _isSheetExpanded = true);
          } else if (details.primaryDelta! > 8 && _isSheetExpanded) {
            setState(() => _isSheetExpanded = false);
          }
        }
      },
      onVerticalDragEnd: (details) {
        if (details.primaryVelocity != null) {
          if (details.primaryVelocity! < -100 && !_isSheetExpanded) {
            setState(() => _isSheetExpanded = true);
          } else if (details.primaryVelocity! > 100 && _isSheetExpanded) {
            setState(() => _isSheetExpanded = false);
          }
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        color: Colors.transparent,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 44,
              height: 5,
              decoration: BoxDecoration(
                color: const Color(0xFFCBD5E1),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
            if (_isSheetExpanded) ...[
              const SizedBox(width: 8),
              InkWell(
                onTap: () => setState(() => _isSheetExpanded = false),
                child: const Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                  color: SupraTheme.textSecondary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _buildMapConditionsBadgeText() {
    if (_showMlPredictions) {
      final h = _mlForecast?.nextAt(DateTime.now());
      if (h == null) {
        return _loadingMl
            ? 'Loading PyTorch forecast…'
            : _mlError ?? 'ML forecast unavailable';
      }
      final time = h.targetTime.toUtc().add(const Duration(hours: 7));
      return 'PyTorch · origin ${time.hour.toString().padLeft(2, '0')}:00 WIB · AQI ${h.aqi.round()} · Rain ${h.precipitationMm.toStringAsFixed(1)} mm (${(h.rainProbability * 100).round()}%) · ${h.temperatureC.round()}°C';
    }
    final cond = _selectedRoute?.conditions ?? _originConditions;
    final pm25 =
        _selectedRoute?.pm25UgM3 ?? cond?.airQuality.number('pm25_ug_m3');
    final aqi = cond?.airQuality.number('aqi')?.round();
    final rain =
        _selectedRoute?.rainfallMm ?? cond?.weather.number('precipitation_mm');
    final speed = cond?.traffic.number('speed_kmh');
    final stale =
        cond == null ||
        cond.airQuality.isStale ||
        cond.weather.isStale ||
        cond.traffic.isStale;
    return '${stale ? "STALE" : "Latest"}: ${aqi == null ? "AQI —" : "AQI $aqi"} · PM2.5 ${pm25?.toStringAsFixed(1) ?? "—"} · Rain ${rain?.toStringAsFixed(1) ?? "—"} mm · Traffic ${speed?.toStringAsFixed(0) ?? "—"} km/h';
  }

  Widget _buildMlPredictionToggleChip() {
    return FilterChip(
      selected: _showMlPredictions,
      label: Text(
        _showMlPredictions ? 'ML: On' : 'ML Forecast',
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

  /// Inline actionable error card for unavailable routes/transit (SYS-06).
  Widget _buildRouteUnavailableBanner() {
    if (_routeError == null) return const SizedBox.shrink();
    final alternatives = [
      if (_failedMode != TransportMode.car) TransportMode.car,
      if (_failedMode != TransportMode.motorcycle) TransportMode.motorcycle,
      if (_failedMode != TransportMode.publicTransit)
        TransportMode.publicTransit,
    ].take(2);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFECACA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(
                Icons.info_outline_rounded,
                size: 16,
                color: Color(0xFFB91C1C),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _routeError!,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF991B1B),
                    height: 1.35,
                  ),
                ),
              ),
              InkWell(
                onTap: () => setState(() {
                  _routeError = null;
                  _failedMode = null;
                }),
                child: const Icon(
                  Icons.close,
                  size: 16,
                  color: Color(0xFF991B1B),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed: _loadingRoutes ? null : _fetchRoutes,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  foregroundColor: const Color(0xFF991B1B),
                  side: const BorderSide(color: Color(0xFFFCA5A5)),
                ),
                icon: const Icon(Icons.refresh, size: 14),
                label: const Text('Retry', style: TextStyle(fontSize: 11)),
              ),
              for (final alt in alternatives)
                OutlinedButton(
                  onPressed: _loadingRoutes
                      ? null
                      : () {
                          setState(() => _requestedMode = alt);
                          _fetchRoutes();
                        },
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    foregroundColor: SupraTheme.brandDark,
                    side: BorderSide(
                      color: SupraTheme.brand.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Text(
                    'Try ${alt.shortName}',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
            ],
          ),
        ],
      ),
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
                  ? 'Select start location on map'
                  : 'Select destination on map',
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
                          'Selected: $_tempTappedName',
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

            // Nearest Locations Section Title (Only says "Nearest Locations:")
            const Text(
              'Nearest Locations:',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: SupraTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 4),

            // Vertical list of nearest locations scrolling from top to bottom
            Expanded(
              child: ListView.separated(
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
                        fontWeight: isCurrent
                            ? FontWeight.w800
                            : FontWeight.w600,
                        fontSize: 13,
                        color: isCurrent
                            ? SupraTheme.brand
                            : SupraTheme.onSurface,
                      ),
                    ),
                    subtitle: Text(
                      '$distMeters m away',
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
            ),
            const SizedBox(height: 4),

            // Confirm Location Button
            SizedBox(
              width: double.infinity,
              height: 40,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.check_circle_outline, size: 18),
                label: const Text(
                  'Confirm location',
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
    // Only rendered when user explicitly clicked "Show Route"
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
                  label: const Text('Change', style: TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    setState(() {
                      _calculatedRoutes = [];
                      _selectedRoute = null;
                      _isTrackingActive = false;
                    });
                  },
                ),
              ],
            ),
            const Divider(height: 12),
            _buildRouteUnavailableBanner(),

            // List of Environmental Route Options
            Expanded(
              child: ListView.separated(
                padding: EdgeInsets.zero,
                itemCount: _calculatedRoutes.length + 1,
                separatorBuilder: (context, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  if (index == _calculatedRoutes.length) {
                    return RouteEnvironmentSamples(
                      samples: _routeSamples,
                      loading: _loadingRoutes,
                    );
                  }
                  final opt = _calculatedRoutes[index];
                  final isSelected = identical(opt, _selectedRoute);
                  return _buildRouteOptionCard(opt, isSelected);
                },
              ),
            ),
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
                        'Route preview (not live GPS): ${_destination.text}',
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
                        'Close Preview',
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
                        'Confirm',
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
          ],
        ),
      );
    }

    // -------------------------------------------------------------------------
    // Mode C: Initial Origin & Destination Search (with Explicit "Show Route" button)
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
                  'Where do you want to go?',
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
                          hintText: 'Pick-up location',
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
                      tooltip: 'Select on map',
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
                          hintText: 'Where to? (e.g. Cibinong City Mall)',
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
                      tooltip: 'Select on map',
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
                label: 'Home',
                onTap: () => _useSavedPlace('home'),
              ),
              const SizedBox(width: 6),
              _buildQuickActionChip(
                icon: Icons.work,
                label: 'Work',
                onTap: () => _useSavedPlace('work'),
              ),
              IconButton(
                tooltip: 'Saved places & routines',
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

          // Loading indicator for route calculations: Expanded to fill the sheet area smoothly
          if (_loadingRoutes)
            const Expanded(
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
                      'Calculating optimal eco-routes...',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: SupraTheme.onSurface,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'Loading route and available origin conditions',
                      style: TextStyle(
                        fontSize: 11,
                        color: SupraTheme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          // Scrollable route error + Trip History section (never overflows compact sheets)
          else
            Expanded(
              child: CustomScrollView(
                slivers: [
                  if (_routeError != null)
                    SliverToBoxAdapter(child: _buildRouteUnavailableBanner()),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: _buildTripHistoryHeader(sortedTrips.length),
                    ),
                  ),
                  if (sortedTrips.isEmpty)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.all(16.0),
                        child: Text(
                          'No saved trips yet.\nSave a route or search a destination to add one!',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: SupraTheme.textSecondary,
                          ),
                        ),
                      ),
                    )
                  else
                    SliverList.separated(
                      itemCount: sortedTrips.length,
                      separatorBuilder: (context, _) =>
                          const Divider(height: 1),
                      itemBuilder: (context, i) =>
                          _buildTripHistoryTile(sortedTrips[i]),
                    ),
                ],
              ),
            ),

          const SizedBox(height: 4),

          // Explicit "Show Route" Button: Erased while loading so it never appears in the middle
          if (!_loadingRoutes)
            SizedBox(
              width: double.infinity,
              height: 40,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.alt_route, size: 18),
                label: const Text(
                  'Show Route',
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
    return Row(
      children: [
        const Text(
          'Trip History',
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
        const Spacer(),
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
                title: 'Recent',
                icon: Icons.access_time_rounded,
                isSelected: _historySort == TripHistorySort.recent,
                onTap: () =>
                    setState(() => _historySort = TripHistorySort.recent),
              ),
              _buildSortSegment(
                title: 'Frequency',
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

  Widget _buildTripHistoryTile(SavedTrip item) {
    final isHighFreq = item.frequency >= 4;
    return Material(
      color: Colors.transparent,
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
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
          'From: ${item.start} • ${item.timeAgo}',
          style: const TextStyle(fontSize: 10.5, color: SupraTheme.textSecondary),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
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
              tooltip: 'Delete or reduce frequency',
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
        modeLabel = 'Car (Automobile)';
        vehicleSub = 'Driving estimate, not live-traffic ETA';
        break;
      case TransportMode.motorcycle:
        icon = Icons.two_wheeler;
        iconColor = const Color(0xFFF59E0B);
        modeLabel = 'Motorcycle (Two-Wheeler)';
        vehicleSub = 'Mode-specific routing required';
        break;
      case TransportMode.publicTransit:
        icon = Icons.directions_bus;
        iconColor = const Color(0xFF0F766E);
        modeLabel = opt.title;
        vehicleSub = opt.transitJourney?.boardingSummary ?? 'Transit';
        break;
      case TransportMode.walk:
        icon = Icons.directions_walk;
        iconColor = const Color(0xFF7C3AED);
        modeLabel = 'Walking';
        vehicleSub = 'Pedestrian routing • Outdoor exposure';
        break;
    }

    final fallbackCond = (opt.conditions ?? _originConditions)?.agedAt(
      DateTime.now(),
    );
    final airStale = fallbackCond?.airQuality.isStale == true;
    final rainStale = fallbackCond?.weather.isStale == true;
    final trafficStale = fallbackCond?.traffic.isStale == true;
    final effectiveDensity =
        opt.trafficDensity ??
        (fallbackCond?.traffic.number('speed_kmh') != null
            ? (1.0 -
                      (fallbackCond!.traffic.number('speed_kmh')! /
                          (fallbackCond.traffic.number('free_flow_speed_kmh') ??
                              48.0)))
                  .clamp(0.05, 0.95)
            : null);
    final effectiveSpeed = fallbackCond?.traffic.number('speed_kmh');
    final effectiveRain =
        opt.rainfallMm ?? fallbackCond?.weather.number('precipitation_mm');
    final effectivePm25 =
        opt.pm25UgM3 ?? fallbackCond?.airQuality.number('pm25_ug_m3');
    final effectiveAqi =
        fallbackCond?.airQuality.number('aqi')?.round() ??
        (effectivePm25 != null
            ? ConditionsRepository.pm25ToUsEpaAqi(effectivePm25)
            : null);

    String trafficDesc;
    if (_showMlPredictions) {
      trafficDesc = 'Traffic ML unavailable';
    } else if (effectiveDensity == null) {
      trafficDesc = 'Route traffic unavailable';
    } else if (effectiveDensity < 0.35) {
      trafficDesc =
          '${trafficStale ? "STALE · " : ""}Smooth flow${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    } else if (effectiveDensity < 0.65) {
      trafficDesc =
          '${trafficStale ? "STALE · " : ""}Moderate congestion${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    } else {
      trafficDesc =
          '${trafficStale ? "STALE · " : ""}Heavy traffic delay${effectiveSpeed != null ? " (${effectiveSpeed.toStringAsFixed(0)} km/h)" : ""}';
    }

    final String rainChipLabel;
    if (_showMlPredictions) {
      final h = _mlForecast?.nextAt(DateTime.now());
      rainChipLabel = h == null
          ? 'ML rain unavailable'
          : 'ML · ${h.precipitationMm.toStringAsFixed(1)} mm (${(h.rainProbability * 100).round()}%)';
    } else if (effectiveRain != null) {
      rainChipLabel =
          '${rainStale ? "STALE · " : ""}Rain: ${effectiveRain.toStringAsFixed(1)} mm';
    } else {
      rainChipLabel = opt.rainLabel;
    }

    final String airChipLabel;
    if (_showMlPredictions) {
      final h = _mlForecast?.nextAt(DateTime.now());
      airChipLabel = h == null
          ? 'ML AQI unavailable'
          : 'ML · AQI ${h.aqi.round()} · PM2.5 ${h.pm25.toStringAsFixed(1)}';
    } else if (effectivePm25 != null) {
      airChipLabel =
          '${airStale ? "STALE · " : ""}${effectiveAqi != null ? "AQI $effectiveAqi · " : ""}PM2.5 ${effectivePm25.toStringAsFixed(1)} µg/m³';
    } else {
      airChipLabel = opt.pm25Label;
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
                                'RECOMMENDED',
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
                        child: Text(
                          trafficDesc,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 9.5,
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
                    color: ((effectiveRain ?? -1) > 0 || _showMlPredictions)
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
                        color: ((effectiveRain ?? -1) > 0 || _showMlPredictions)
                            ? const Color(0xFF2563EB)
                            : SupraTheme.textSecondary,
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: Text(
                          rainChipLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                            color:
                                ((effectiveRain ?? -1) > 0 ||
                                    _showMlPredictions)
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
                    color: (effectivePm25 == null && !_showMlPredictions)
                        ? const Color(0xFFF1F5F9)
                        : (effectivePm25 ?? 36) >= 35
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
                        color: (effectivePm25 == null && !_showMlPredictions)
                            ? Colors.grey
                            : (effectivePm25 ?? 36) >= 35
                            ? const Color(0xFFD97706)
                            : const Color(0xFF16A34A),
                      ),
                      const SizedBox(width: 3),
                      Flexible(
                        child: Text(
                          airChipLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color:
                                (effectivePm25 == null && !_showMlPredictions)
                                ? Colors.grey
                                : (effectivePm25 ?? 36) >= 35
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

            if (opt.transitJourney != null)
              TransitJourneyDetails(journey: opt.transitJourney!),
            // Health & Safety Advisory (shows ALL applicable measures concisely)
            if (opt.protectiveMeasures.isNotEmpty) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: opt.mode == TransportMode.motorcycle
                      ? const Color(0xFFFFFBEB)
                      : const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = 0; i < opt.protectiveMeasures.length; i++)
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 3),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              opt.mode == TransportMode.motorcycle
                                  ? Icons.warning_amber_rounded
                                  : Icons.verified_user_outlined,
                              size: 13,
                              color: opt.mode == TransportMode.motorcycle
                                  ? const Color(0xFFD97706)
                                  : const Color(0xFF16A34A),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                opt.protectiveMeasures[i],
                                style: TextStyle(
                                  fontSize: 10.5,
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
                ),
              ),
            ],
            // Collapsible source provenance (SYS-05)
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                dense: true,
                tilePadding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                title: Text(
                  'Sources · ${opt.compactSourcesLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10,
                    color: SupraTheme.textSecondary,
                  ),
                ),
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        opt.provenanceLabel,
                        style: const TextStyle(
                          fontSize: 10,
                          height: 1.35,
                          color: SupraTheme.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

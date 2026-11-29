import 'dart:async';

import 'package:flutter/material.dart' hide Route;
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' as supabase;

import '../config/app_config.dart';
import '../models/notification.dart';
import '../models/notification_preference.dart';
import '../models/trip.dart';
import '../models/location.dart';
import '../models/saved_trip.dart';
import 'ai_assistant_service.dart';
import '../models/user.dart';
import '../models/current_conditions.dart';
import '../models/commute.dart';
import 'authenticated_client.dart';
import 'backend_api.dart';

/// Supabase owns sessions; Axum owns profiles, trips, inbox and preferences.
/// No generated forecasts, routes or notifications are mixed with server data.
class SupraService extends ChangeNotifier {
  static final SupraService instance = SupraService();
  SupraService({
    this._apiBaseUrl = AppConfig.apiBaseUrl,
    this._httpClientFactory,
  });
  final String _apiBaseUrl;
  final http.Client Function()? _httpClientFactory;
  supabase.SupabaseClient? _supabase;
  StreamSubscription<supabase.AuthState>? _authSubscription;
  User? _currentUser;
  User? get currentUser => _currentUser;
  bool get isLoggedIn => _currentUser != null;
  bool _recoveringPassword = false;
  bool get recoveringPassword => _recoveringPassword;
  final List<Trip> _trips = [];
  List<Trip> get trips => List.unmodifiable(_trips);
  final Set<String> _finishedTripIds = {};
  List<Trip> get activeTrips => _trips
      .where(
        (t) =>
            t.activeUntil?.isAfter(DateTime.now()) == true &&
            !_finishedTripIds.contains(t.id),
      )
      .toList();
  final List<AppNotification> _notifications = [];
  List<AppNotification> get notifications =>
      List.unmodifiable(_notifications.where(_preferences.allowsNotification));
  final List<SavedPlace> _savedPlaces = [];
  List<SavedPlace> get savedPlaces => List.unmodifiable(_savedPlaces);
  final List<RoutineTrip> _routines = [];
  List<RoutineTrip> get routines => List.unmodifiable(_routines);
  List<RoutineTrip> get enabledRoutines =>
      List.unmodifiable(_routines.where((r) => r.enabled));
  NotificationPreference _preferences = const NotificationPreference();
  NotificationPreference get preferences => _preferences;
  bool _ready = false;
  bool get backendReady => _ready;

  void initializeAuth(supabase.SupabaseClient client) {
    _authSubscription?.cancel();
    _supabase = client;
    final initialUri = Uri.base;
    if (initialUri.queryParameters['type'] == 'recovery' ||
        initialUri.fragment.contains('type=recovery')) {
      _recoveringPassword = true;
    }
    _applySession(client.auth.currentSession);
    _authSubscription = client.auth.onAuthStateChange.listen(
      (event) {
        if (event.event == supabase.AuthChangeEvent.passwordRecovery) {
          _recoveringPassword = true;
        }
        _applySession(event.session);
      },
      onError: (Object error, StackTrace trace) {
        if (client.auth.currentSession == null) {
          _applySession(null);
        }
      },
    );
  }

  supabase.GoTrueClient get _auth {
    final client = _supabase;
    if (client == null) throw StateError('Supabase is not initialized.');
    return client.auth;
  }

  void _applySession(supabase.Session? session) {
    final previous = _currentUser?.id;
    final user = session?.user;
    if (user == null) _recoveringPassword = false;
    _currentUser = user == null
        ? null
        : User(
            id: user.id,
            fullName:
                (user.userMetadata?['full_name'] as String?) ??
                user.email?.split('@').first ??
                'Supra user',
            email: user.email ?? '',
            avatarUrl:
                (user.userMetadata?['avatar_url'] as String?) ??
                _currentUser?.avatarUrl,
            createdAt: DateTime.parse(user.createdAt),
          );
    if (previous != _currentUser?.id) {
      TripHistoryStore.instance.bindUser(_currentUser?.id);
      AiAssistantService.instance.bindUser(_currentUser?.id);
      _trips.clear();
      _finishedTripIds.clear();
      _notifications.clear();
      _savedPlaces.clear();
      _routines.clear();
      _preferences = const NotificationPreference();
      _ready = false;
    }
    notifyListeners();
  }

  void _requireSameUser(String id) {
    if (_currentUser?.id != id) {
      throw StateError('The signed-in user changed. Please try again.');
    }
  }

  Future<T> _withApi<T>(
    Future<T> Function(BackendApi api, String id) action,
  ) async {
    final id = _currentUser?.id;
    if (id == null) throw StateError('Please sign in first.');
    final client = AuthenticatedClient(
      baseUrl: Uri.parse(_apiBaseUrl),
      inner: _httpClientFactory?.call(),
      accessToken: () async {
        var session = _auth.currentSession;
        if (session == null) throw StateError('Please sign in first.');
        if (session.isExpired) session = (await _auth.refreshSession()).session;
        _requireSameUser(id);
        if (session == null || session.isExpired) {
          throw StateError('Please sign in again.');
        }
        return session.accessToken;
      },
    );
    try {
      return await action(BackendApi(client: client, baseUrl: _apiBaseUrl), id);
    } finally {
      client.close();
    }
  }

  Future<void> loadAccount() => _withApi((api, id) async {
    final user = _currentUser!;
    final profileResponse = await api.request('POST', '/api/users', {
      'full_name': user.fullName,
    });
    if (profileResponse is Map<String, dynamic> &&
        profileResponse.containsKey('id') &&
        profileResponse.containsKey('full_name')) {
      _requireSameUser(id);
      _currentUser = User.fromJson(profileResponse);
    }
    final trips = (await api.request('GET', '/api/trips') as List)
        .map((v) => Trip.fromJson(v as Map<String, dynamic>))
        .toList();
    try {
      await api.request('POST', '/api/alerts/evaluate');
    } catch (_) {}
    final alerts =
        (await api.request('GET', '/api/users/$id/notifications?limit=100')
                as List)
            .map((v) => AppNotification.fromJson(v as Map<String, dynamic>))
            .toList();
    // PUT {} creates defaults if absent and preserves existing preferences.
    final prefs = NotificationPreference.fromJson(
      await api.request('PUT', '/api/users/$id/preferences', {})
          as Map<String, dynamic>,
    );
    List<SavedPlace>? loadedPlaces;
    List<RoutineTrip>? loadedRoutines;
    try {
      final rawPlaces = await api.request('GET', '/api/places') as List;
      loadedPlaces = rawPlaces
          .map((v) => SavedPlace.fromJson(v as Map<String, dynamic>))
          .toList();
      final rawRoutines = await api.request('GET', '/api/routines') as List;
      loadedRoutines = rawRoutines
          .map((v) => RoutineTrip.fromJson(v as Map<String, dynamic>))
          .toList();
    } catch (_) {
      // Best-effort prefetch; commutes screen can still load on demand.
    }
    _requireSameUser(id);
    _trips
      ..clear()
      ..addAll(trips);
    TripHistoryStore.instance.syncWithServiceTrips(_trips);
    _notifications
      ..clear()
      ..addAll(alerts);
    if (loadedPlaces != null) {
      _savedPlaces
        ..clear()
        ..addAll(loadedPlaces);
    }
    if (loadedRoutines != null) {
      _routines
        ..clear()
        ..addAll(loadedRoutines);
    }
    _preferences = prefs;
    _ready = true;
    notifyListeners();
  });

  Future<User> updateProfile(String fullName) => _withApi((api, id) async {
    final trimmed = fullName.trim();
    if (trimmed.isEmpty) {
      throw StateError('Name cannot be empty.');
    }
    final updated = User.fromJson(
      await api.request('PUT', '/api/profile', {'full_name': trimmed})
          as Map<String, dynamic>,
    );
    _requireSameUser(id);
    _currentUser = updated;
    notifyListeners();
    try {
      await _auth.updateUser(
        supabase.UserAttributes(data: {'full_name': trimmed}),
      );
    } catch (_) {
      // Best-effort sync with Supabase Auth metadata; DB is source of truth.
    }
    return updated;
  });

  Future<User> uploadAvatar(List<int> bytes, String fileName) => _withApi((
    api,
    id,
  ) async {
    final updated = User.fromJson(
      await api.uploadBytes('/api/profile/avatar', bytes, fileName: fileName)
          as Map<String, dynamic>,
    );
    _requireSameUser(id);
    _currentUser = updated;
    notifyListeners();
    try {
      if (updated.avatarUrl != null) {
        await _auth.updateUser(
          supabase.UserAttributes(data: {'avatar_url': updated.avatarUrl}),
        );
      }
    } catch (_) {
      // Best-effort sync with Supabase Auth metadata; DB is source of truth.
    }
    return updated;
  });

  Future<void> deleteAccount() async {
    await _withApi((api, id) async {
      await api.request('DELETE', '/api/account');
    });
    await logout();
  }

  Future<CurrentConditions> getCurrentConditions(
    double latitude,
    double longitude, [
    String? adm4,
  ]) => _withApi((api, id) async {
    final query = Uri(
      queryParameters: {
        'latitude': '$latitude',
        'longitude': '$longitude',
        if (adm4 != null && adm4.trim().isNotEmpty) 'adm4': adm4.trim(),
      },
    ).query;
    final result = CurrentConditions.fromJson(
      await api.request('GET', '/api/conditions/current?$query')
          as Map<String, dynamic>,
    );
    _requireSameUser(id);
    return result;
  });

  Future<User> login(String email, String password) async {
    if (email.trim().isEmpty || password.isEmpty) {
      throw StateError('Please enter email and password.');
    }
    final result = await _auth.signInWithPassword(
      email: email.trim(),
      password: password,
    );
    if (result.session == null) {
      throw StateError('Sign-in did not create a session.');
    }
    _applySession(result.session);
    return _currentUser!;
  }

  Future<void> register(String fullName, String email, String password) async {
    if (fullName.trim().isEmpty || email.trim().isEmpty || password.isEmpty) {
      throw StateError('Please complete all fields.');
    }
    final result = await _auth.signUp(
      email: email.trim(),
      password: password,
      data: {'full_name': fullName.trim()},
    );
    if (result.session != null) _applySession(result.session);
  }

  Future<void> logout() async {
    await _auth.signOut();
    _applySession(null);
  }

  Future<void> requestPasswordRecovery(String email) async {
    final address = email.trim();
    if (!address.contains('@')) throw StateError('Enter your email address.');
    const redirect = String.fromEnvironment('RECOVERY_REDIRECT_URL');
    await _auth.resetPasswordForEmail(
      address,
      redirectTo: redirect.isEmpty ? null : redirect,
    );
  }

  Future<void> verifyRecoveryCode(String email, String code) async {
    final result = await _auth.verifyOTP(
      email: email.trim(),
      token: code.trim(),
      type: supabase.OtpType.recovery,
    );
    if (result.session == null) {
      throw StateError('Recovery code did not establish a session.');
    }
    _recoveringPassword = true;
    _applySession(result.session);
  }

  Future<void> completePasswordRecovery(String password) async {
    if (!_recoveringPassword || _auth.currentSession == null) {
      throw StateError('Verify your recovery link or code first.');
    }
    if (password.length < 8) throw StateError('Use at least 8 characters.');
    await _auth.updateUser(supabase.UserAttributes(password: password));
    _recoveringPassword = false;
    notifyListeners();
  }

  Future<Trip> createTrip({
    required String start,
    required String destination,
    required DateTime departure,
    required LatLng startPoint,
    required LatLng destPoint,
    String mode = 'car',
    List<LatLng> routeWaypoints = const [],
  }) => _withApi((api, id) async {
    final trip = Trip.fromJson(
      await api.request('POST', '/api/trips', {
        'name': '$start → $destination',
        'start_location': start,
        'destination': destination,
        'planned_departure': departure.toUtc().toIso8601String(),
        'start_latitude': startPoint.latitude,
        'start_longitude': startPoint.longitude,
        'destination_latitude': destPoint.latitude,
        'destination_longitude': destPoint.longitude,
        'confirmed': true,
        'transport_mode': mode,
        if (routeWaypoints.isNotEmpty)
          'route_waypoints': [
            for (var i = 0; i < routeWaypoints.length; i++)
              if (i == 0 ||
                  i == routeWaypoints.length - 1 ||
                  i %
                          ((routeWaypoints.length / 998).ceil().clamp(
                            1,
                            routeWaypoints.length,
                          )) ==
                      0)
                {
                  'lat': routeWaypoints[i].latitude,
                  'lng': routeWaypoints[i].longitude,
                },
          ],
      }) as Map<String, dynamic>,
    );
    _requireSameUser(id);
    _trips.insert(0, trip);
    TripHistoryStore.instance.syncWithServiceTrips(_trips);
    notifyListeners();
    return trip;
  });

  Future<void> deleteTrip(String tripId) => _withApi((api, id) async {
    await api.request('DELETE', '/api/trips/$tripId');
    _requireSameUser(id);
    _trips.removeWhere((trip) => trip.id == tripId);
    TripHistoryStore.instance.syncWithServiceTrips(_trips);
    notifyListeners();
  });

  Future<void> finishTrip(String tripId) => _withApi((api, id) async {
    await api.request('PUT', '/api/trips/$tripId/finish');
    _requireSameUser(id);
    _finishedTripIds.add(tripId);
    notifyListeners();
  });
  Future<List<SavedPlace>> getSavedPlaces() => _withApi((api, id) async {
    final values = await api.request('GET', '/api/places') as List;
    _requireSameUser(id);
    final loaded = values
        .map((v) => SavedPlace.fromJson(v as Map<String, dynamic>))
        .toList();
    _savedPlaces
      ..clear()
      ..addAll(loaded);
    notifyListeners();
    return savedPlaces;
  });
  Future<void> savePlace({
    String? placeId,
    required String label,
    required String kind,
    required LatLng point,
  }) => _withApi((api, id) async {
    final saved = SavedPlace.fromJson(
      await api.request(
        placeId == null ? 'POST' : 'PUT',
        placeId == null ? '/api/places' : '/api/places/$placeId',
        {
          'label': label.trim(),
          'kind': kind,
          'latitude': point.latitude,
          'longitude': point.longitude,
        },
      ) as Map<String, dynamic>,
    );
    _requireSameUser(id);
    final idx = _savedPlaces.indexWhere((p) => p.id == saved.id);
    if (idx >= 0) {
      _savedPlaces[idx] = saved;
    } else {
      _savedPlaces.add(saved);
    }
    notifyListeners();
  });
  Future<void> deletePlace(String placeId) => _withApi((api, id) async {
    await api.request('DELETE', '/api/places/$placeId');
    _requireSameUser(id);
    _savedPlaces.removeWhere((p) => p.id == placeId);
    _routines.removeWhere(
      (r) => r.originId == placeId || r.destinationId == placeId,
    );
    notifyListeners();
  });
  Future<List<RoutineTrip>> getRoutines() => _withApi((api, id) async {
    final values = await api.request('GET', '/api/routines') as List;
    _requireSameUser(id);
    final loaded = values
        .map((v) => RoutineTrip.fromJson(v as Map<String, dynamic>))
        .toList();
    _routines
      ..clear()
      ..addAll(loaded);
    notifyListeners();
    return routines;
  });
  Future<void> saveRoutine(Map<String, dynamic> payload, {String? routineId}) =>
      _withApi((api, id) async {
        final saved = RoutineTrip.fromJson(
          await api.request(
            routineId == null ? 'POST' : 'PUT',
            routineId == null ? '/api/routines' : '/api/routines/$routineId',
            payload,
          ) as Map<String, dynamic>,
        );
        _requireSameUser(id);
        final idx = _routines.indexWhere((r) => r.id == saved.id);
        if (idx >= 0) {
          _routines[idx] = saved;
        } else {
          _routines.add(saved);
        }
        notifyListeners();
      });
  Future<void> deleteRoutine(String routineId) => _withApi((api, id) async {
    await api.request('DELETE', '/api/routines/$routineId');
    _requireSameUser(id);
    _routines.removeWhere((r) => r.id == routineId);
    notifyListeners();
  });
  Future<Map<String, dynamic>> planMobility(
    LatLng start,
    LatLng destination,
    String mode,
  ) => _withApi((api, id) async {
    final result = await api.request('POST', '/api/mobility/plan', {
      'mode': mode,
      'origin': {'latitude': start.latitude, 'longitude': start.longitude},
      'destination': {
        'latitude': destination.latitude,
        'longitude': destination.longitude,
      },
    }) as Map<String, dynamic>;
    _requireSameUser(id);
    return result;
  });
  Future<Map<String, dynamic>> hourlyForecast(LatLng point) => _withApi((
    api,
    id,
  ) async {
    final result = await api.request(
      'GET',
      '/api/forecast/hourly?latitude=${point.latitude}&longitude=${point.longitude}',
    ) as Map<String, dynamic>;
    _requireSameUser(id);
    return result;
  });
  Future<Map<String, dynamic>> evaluateAlerts() => _withApi((api, id) async {
    final result = await api.request(
      'POST',
      '/api/alerts/evaluate',
    ) as Map<String, dynamic>;
    _requireSameUser(id);
    return result;
  });

  Future<List<AppNotification>> getNotifications({
    String? newsMinSeverity,
  }) => _withApi((api, id) async {
    final values = await api.request(
      'GET',
      '/api/users/$id/notifications?limit=100${newsMinSeverity == null ? '' : '&news_min_severity=${Uri.encodeQueryComponent(newsMinSeverity)}'}',
    ) as List;
    final alerts = values
        .map((v) => AppNotification.fromJson(v as Map<String, dynamic>))
        .toList();
    _requireSameUser(id);
    _notifications
      ..clear()
      ..addAll(alerts);
    notifyListeners();
    return notifications;
  });

  Future<void> markNotificationRead(String notificationId) =>
      _withApi((api, id) async {
        final alert = AppNotification.fromJson(
          await api.request('PUT', '/api/notifications/$notificationId/read')
              as Map<String, dynamic>,
        );
        _requireSameUser(id);
        final index = _notifications.indexWhere((n) => n.id == notificationId);
        if (index >= 0) _notifications[index] = alert;
        notifyListeners();
      });

  Future<void> markNotificationUnread(String notificationId) =>
      _withApi((api, id) async {
        final alert = AppNotification.fromJson(
          await api.request('PUT', '/api/notifications/$notificationId/unread')
              as Map<String, dynamic>,
        );
        _requireSameUser(id);
        final index = _notifications.indexWhere((n) => n.id == notificationId);
        if (index >= 0) _notifications[index] = alert;
        notifyListeners();
      });

  Future<int> markNotificationsUnread(List<String> ids) =>
      _withApi((api, id) async {
        final result = await api.request('PUT', '/api/notifications/unread', {
          'ids': ids,
        }) as Map<String, dynamic>;
        _requireSameUser(id);
        final selected = ids.toSet();
        for (var i = 0; i < _notifications.length; i++) {
          if (selected.contains(_notifications[i].id)) {
            _notifications[i] = _notifications[i].copyWith(isRead: false);
          }
        }
        notifyListeners();
        return result['updated'] as int;
      });

  Future<int> markAllRead() => _withApi((api, id) async {
    final result = await api.request(
      'PUT',
      '/api/notifications/read',
    ) as Map<String, dynamic>;
    _requireSameUser(id);
    for (var i = 0; i < _notifications.length; i++) {
      if (_preferences.allowsNotification(_notifications[i])) {
        _notifications[i] = _notifications[i].copyWith(isRead: true);
      }
    }
    notifyListeners();
    return result['updated'] as int;
  });

  Future<int> deleteReadNotifications() => _withApi((api, id) async {
    final result = await api.request(
      'DELETE',
      '/api/notifications/read',
    ) as Map<String, dynamic>;
    _requireSameUser(id);
    final deleted = result['deleted'] as int;
    _notifications.removeWhere((n) => n.isRead);
    notifyListeners();
    return deleted;
  });

  Future<void> updatePreferences(NotificationPreference preferences) =>
      _withApi((api, id) async {
        final saved = NotificationPreference.fromJson(
          await api.request(
            'PUT',
            '/api/users/$id/preferences',
            preferences.toJson(),
          ) as Map<String, dynamic>,
        );
        _requireSameUser(id);
        _preferences = saved;
        notifyListeners();
      });

  Future<NotificationPreference> updateNewsSeverity(String severity) =>
      _withApi((api, id) async {
        final saved = NotificationPreference.fromJson(
          await api.request('PUT', '/api/users/$id/preferences', {
            'news_min_severity': severity,
          }) as Map<String, dynamic>,
        );
        _requireSameUser(id);
        _preferences = saved;
        notifyListeners();
        return saved;
      });

  /// Sends a conversational message to Agent 1 via backend POST /api/agent/chat.
  Future<Map<String, dynamic>> sendAgentChat({
    required String message,
    List<Map<String, dynamic>>? history,
    Map<String, dynamic>? context,
  }) => _withApi((api, id) async {
    final payload = <String, dynamic>{
      'message': message,
      if (history != null && history.isNotEmpty) 'history': history,
      if (context != null && context.isNotEmpty) 'context': context,
    };
    final response = await api.request(
      'POST',
      '/api/agent/chat',
      payload,
    ) as Map<String, dynamic>;
    _requireSameUser(id);
    return response;
  });

  @visibleForTesting
  void setTripsForTesting(List<Trip> trips) {
    _trips
      ..clear()
      ..addAll(trips);
    notifyListeners();
  }

  @visibleForTesting
  void setCommutesForTesting({
    List<SavedPlace> places = const [],
    List<RoutineTrip> routines = const [],
  }) {
    _savedPlaces
      ..clear()
      ..addAll(places);
    _routines
      ..clear()
      ..addAll(routines);
    notifyListeners();
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}

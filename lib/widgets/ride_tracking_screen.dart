import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../app_constants.dart';
import '../models/trip_models.dart';
import '../services/location_service.dart';
import '../services/nominatim_service.dart';
import '../services/osrm_service.dart';
import '../utils/geo_utils.dart';
import 'trip_info_sheet.dart';

class RideTrackingScreen extends StatefulWidget {
  const RideTrackingScreen({super.key});

  @override
  State<RideTrackingScreen> createState() => _RideTrackingScreenState();
}

class _RideTrackingScreenState extends State<RideTrackingScreen> {
  final MapController _mapController = MapController();
  final LocationService _locationService = LocationService();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final List<PlaceSuggestion> _searchSuggestions = [];
  Timer? _searchDebounce;
  bool _isSearchingPlaces = false;
  int _searchRequestId = 0;

  // Positions
  LatLng _riderPosition = AppConstants.riderStart;
  double _riderBearing = 45.0;

  // Default user location (Dhaka near rider start)
  static const LatLng _defaultUserPosition = LatLng(23.828500, 90.368500);
  LatLng? _userPosition;

  // Destination
  LatLng? _destinationPosition;
  String? _destinationName;

  // Route & Animation
  List<LatLng> _routePoints = [];
  double _totalRouteDistanceKm = 0.0;
  double _totalDurationMin = 0.0;
  double _distanceTraveledKm = 0.0;
  double? _pickupDistanceKm;

  TripStatus _tripStatus = TripStatus.idle;
  Timer? _rideTimer;
  Timer? _pickupPauseTimer;
  bool _isLoadingRoute = false;
  bool _isWaitingAtPickup = false;

  // In-app notification state
  bool _showInAppNotification = false;
  String _notifTitle = '';
  String _notifSubtitle = '';
  bool _notifiedUserPickup = false;
  Timer? _notificationTimer;

  @override
  void initState() {
    super.initState();
    _userPosition = _defaultUserPosition;
    _initLiveLocation();
  }

  @override
  void dispose() {
    _rideTimer?.cancel();
    _pickupPauseTimer?.cancel();
    _notificationTimer?.cancel();
    _searchDebounce?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _initLiveLocation() async {
    try {
      final pos = await _locationService.getCurrentPosition();
      if (!mounted) return;
      setState(() {
        _userPosition = LatLng(pos.latitude, pos.longitude);
      });
    } catch (_) {
      // Fallback already assigned
    }
  }

  /// Sets destination and fetches the road polyline.
  Future<void> _setDestination(LatLng dest, {String? name}) async {
    setState(() {
      _destinationPosition = dest;
      _destinationName = name ?? 'Selected Location';
      _isLoadingRoute = true;
      _tripStatus = TripStatus.idle;
    });

    _rideTimer?.cancel();
    _pickupPauseTimer?.cancel();
    _distanceTraveledKm = 0.0;
    _pickupDistanceKm = null;
    _isWaitingAtPickup = false;

    final userLoc = _userPosition ?? _defaultUserPosition;
    final waypoints = [_riderPosition, userLoc, dest];

    OsrmRoute? route;
    try {
      route = await OsrmService.fetchRoute(waypoints: waypoints);
    } catch (_) {
      route = null;
    }

    if (!mounted) return;

    if (route != null && route.geometry.isNotEmpty) {
      final boundaries = route.legBoundariesKm;
      setState(() {
        _routePoints = route!.geometry;
        _totalRouteDistanceKm = route.distanceKm;
        _totalDurationMin = route.durationMin;
        _pickupDistanceKm = boundaries.isNotEmpty ? boundaries.first : null;
        _isLoadingRoute = false;
      });
    } else {
      // Fallback straight line to destination (do not draw off-road into house)
      final fallbackPoints = <LatLng>[_riderPosition, dest];
      setState(() {
        _routePoints = fallbackPoints;
        _totalRouteDistanceKm = polylineLengthKm(fallbackPoints);
        _totalDurationMin =
            (_totalRouteDistanceKm / AppConstants.riderSpeedKmh) * 60;
        _pickupDistanceKm = _totalRouteDistanceKm * 0.5;
        _isLoadingRoute = false;
      });
    }

    _fitRouteBounds();
  }

  /// Starts the rider's smooth animation along the polyline.
  void _startRide() {
    if (_routePoints.length < 2) return;

    _rideTimer?.cancel();
    _pickupPauseTimer?.cancel();

    setState(() {
      _tripStatus = TripStatus.inProgress;
      _distanceTraveledKm = 0.0;
      _notifiedUserPickup = false;
      _isWaitingAtPickup = false;
      _showInAppNotification = false;
    });

    _startRideTimer();
  }

  /// Runs the periodic movement timer along [_routePoints].
  void _startRideTimer() {
    _rideTimer?.cancel();

    // Rider travel increment per tick (~33ms)
    const intervalMs = 33;
    final speedKmh = AppConstants.riderSpeedKmh;
    final deltaKmPerTick = (speedKmh / 3600.0) * (intervalMs / 1000.0);

    _rideTimer = Timer.periodic(const Duration(milliseconds: intervalMs), (
      timer,
    ) {
      if (!mounted) {
        timer.cancel();
        return;
      }

      final nextDistance = _distanceTraveledKm + deltaKmPerTick;

      // Pause for 5-10s when the rider reaches the nearest road point to the user.
      final pickupDist = _pickupDistanceKm;
      if (!_notifiedUserPickup &&
          pickupDist != null &&
          nextDistance >= pickupDist) {
        timer.cancel();
        final pickupPoint = interpolateAlongPolyline(
          _routePoints,
          distanceKm: pickupDist,
        );
        setState(() {
          _notifiedUserPickup = true;
          _isWaitingAtPickup = true;
          _distanceTraveledKm = pickupDist;
          _riderPosition = pickupPoint.point;
          _riderBearing = pickupPoint.bearing;
        });
        _triggerInAppNotification(
          title: 'Rider Arrived Near You!',
          subtitle:
              '${AppConstants.driverName} (${AppConstants.carModel} • ${AppConstants.plateNumber}) has arrived at the nearest road to your location.',
        );
        _pickupPauseTimer?.cancel();
        _pickupPauseTimer = Timer(AppConstants.pickupWaitDuration, () {
          if (!mounted || _tripStatus != TripStatus.inProgress) return;
          setState(() {
            _isWaitingAtPickup = false;
          });
          _startRideTimer();
        });
        return;
      }

      if (nextDistance >= _totalRouteDistanceKm) {
        timer.cancel();
        _completeRide();
        return;
      }

      final interpolated = interpolateAlongPolyline(
        _routePoints,
        distanceKm: nextDistance,
      );

      final userLoc = _userPosition ?? _defaultUserPosition;
      final distToUserKm = haversineKm(interpolated.point, userLoc);

      setState(() {
        _distanceTraveledKm = nextDistance;
        _riderPosition = interpolated.point;
        _riderBearing = interpolated.bearing;
      });

      // Fallback proximity check if no leg boundary was available
      if (!_notifiedUserPickup && pickupDist == null && distToUserKm <= 0.08) {
        timer.cancel();
        setState(() {
          _notifiedUserPickup = true;
          _isWaitingAtPickup = true;
        });
        _triggerInAppNotification(
          title: 'Rider Arrived Near You!',
          subtitle:
              '${AppConstants.driverName} (${AppConstants.carModel} • ${AppConstants.plateNumber}) has arrived at the nearest road to your location.',
        );
        _pickupPauseTimer?.cancel();
        _pickupPauseTimer = Timer(AppConstants.pickupWaitDuration, () {
          if (!mounted || _tripStatus != TripStatus.inProgress) return;
          setState(() {
            _isWaitingAtPickup = false;
          });
          _startRideTimer();
        });
      }
    });
  }

  /// Completes the ride, resets the map/UI, and shows a completion dialog.
  void _completeRide() {
    _rideTimer?.cancel();
    _pickupPauseTimer?.cancel();
    _notificationTimer?.cancel();

    final completedDest = _destinationName ?? 'your destination';
    final completedDistKm = _totalRouteDistanceKm.toStringAsFixed(1);

    setState(() {
      _tripStatus = TripStatus.idle;
      _routePoints = [];
      _destinationPosition = null;
      _destinationName = null;
      _totalRouteDistanceKm = 0.0;
      _totalDurationMin = 0.0;
      _distanceTraveledKm = 0.0;
      _pickupDistanceKm = null;
      _isWaitingAtPickup = false;
      _showInAppNotification = false;
      _notifiedUserPickup = false;
      _riderPosition = AppConstants.riderStart;
    });

    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                color: const Color(0xFF10B981).withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.check_circle_rounded,
                color: Color(0xFF10B981),
                size: 38,
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              'Ride Completed!',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Color(0xFF111827),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'You have arrived at $completedDest.',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, color: Color(0xFF4B5563)),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFF3F4F6),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${AppConstants.driverName} • ${AppConstants.carModel}',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF1F2937),
                    ),
                  ),
                  Text(
                    '$completedDistKm km',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF007AFF),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  _centerOnUserOrRider();
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF10B981),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: const Text(
                  'Done',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Clears the marked destination and route.
  void _clearDestination() {
    _rideTimer?.cancel();
    _pickupPauseTimer?.cancel();
    _notificationTimer?.cancel();
    setState(() {
      _tripStatus = TripStatus.idle;
      _routePoints = [];
      _destinationPosition = null;
      _destinationName = null;
      _totalRouteDistanceKm = 0.0;
      _totalDurationMin = 0.0;
      _distanceTraveledKm = 0.0;
      _pickupDistanceKm = null;
      _isWaitingAtPickup = false;
      _showInAppNotification = false;
      _notifiedUserPickup = false;
    });
  }

  void _triggerInAppNotification({
    required String title,
    required String subtitle,
  }) {
    if (!mounted) return;
    setState(() {
      _notifTitle = title;
      _notifSubtitle = subtitle;
      _showInAppNotification = true;
    });
    _notificationTimer?.cancel();
    _notificationTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _showInAppNotification = false;
        });
      }
    });
  }

  void _showCancelConfirmationDialog() {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFDC2626).withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.cancel_outlined,
                color: Color(0xFFDC2626),
                size: 24,
              ),
            ),
            const SizedBox(width: 12),
            const Expanded(
              child: Text(
                'Cancel Ride?',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: const Text(
          'Are you sure you want to close and cancel this ride?',
          style: TextStyle(fontSize: 15, color: Color(0xFF374151)),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        actions: [
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    side: BorderSide(color: Colors.grey[300]!),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    'No, Keep Ride',
                    style: TextStyle(
                      color: Color(0xFF1F2937),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.of(dialogContext).pop();
                    _rideTimer?.cancel();
                    _pickupPauseTimer?.cancel();
                    _notificationTimer?.cancel();
                    setState(() {
                      _tripStatus = TripStatus.idle;
                      _routePoints = [];
                      _destinationPosition = null;
                      _destinationName = null;
                      _distanceTraveledKm = 0.0;
                      _pickupDistanceKm = null;
                      _isWaitingAtPickup = false;
                      _riderPosition = AppConstants.riderStart;
                      _showInAppNotification = false;
                      _notifiedUserPickup = false;
                    });
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Ride has been cancelled.')),
                    );
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFDC2626),
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    'Yes, Cancel',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Fits map bounds to encompass all active waypoints.
  void _fitRouteBounds() {
    final pointsToFit = <LatLng>[
      _riderPosition,
      _userPosition ?? _defaultUserPosition,
      ?_destinationPosition,
      ..._routePoints,
    ];

    if (pointsToFit.isEmpty) return;

    try {
      final bounds = LatLngBounds.fromPoints(pointsToFit);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.fromLTRB(40, 100, 40, 320),
        ),
      );
    } catch (_) {
      _mapController.move(_riderPosition, AppConstants.initialZoom);
    }
  }

  /// Centers map directly on current rider / user position.
  void _centerOnUserOrRider() {
    _mapController.move(
      _tripStatus == TripStatus.inProgress
          ? _riderPosition
          : (_userPosition ?? _riderPosition),
      15.5,
    );
  }

  void _onSearchChanged(String query) {
    _searchDebounce?.cancel();
    final requestId = ++_searchRequestId;
    setState(() {
      _searchSuggestions.clear();
      _isSearchingPlaces = query.trim().isNotEmpty;
    });
    if (query.trim().isEmpty) {
      setState(() => _isSearchingPlaces = false);
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 500), () async {
      final results = await NominatimService.search(query);
      if (!mounted || requestId != _searchRequestId) return;
      setState(() {
        _searchSuggestions
          ..clear()
          ..addAll(results);
        _isSearchingPlaces = false;
      });
    });
  }

  void _selectSearchSuggestion(PlaceSuggestion suggestion) {
    _searchFocusNode.unfocus();
    _searchDebounce?.cancel();
    setState(() {
      _searchController.text = suggestion.displayName;
      _searchSuggestions.clear();
    });
    _setDestination(suggestion.latLng, name: suggestion.displayName);
  }

  double get _remainingDistanceKm =>
      (_totalRouteDistanceKm - _distanceTraveledKm).clamp(
        0.0,
        _totalRouteDistanceKm,
      );

  double get _remainingDurationMin {
    if (_totalRouteDistanceKm <= 0) return 0.0;
    final ratio = _remainingDistanceKm / _totalRouteDistanceKm;
    return ratio * _totalDurationMin;
  }

  @override
  Widget build(BuildContext context) {
    final isRideActive =
        _tripStatus == TripStatus.inProgress ||
        _tripStatus == TripStatus.arrived;

    return Scaffold(
      body: Stack(
        children: [
          // 1. Full-screen OpenStreetMap
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCenter: _riderPosition,
              initialZoom: AppConstants.initialZoom,
              minZoom: 4.0,
              maxZoom: 18.5,
              cameraConstraint: CameraConstraint.contain(
                bounds: LatLngBounds(
                  const LatLng(-85.0, -180.0),
                  const LatLng(85.0, 180.0),
                ),
              ),
              onTap: (_, point) {
                if (_tripStatus != TripStatus.inProgress) {
                  _setDestination(point, name: 'Pinned Location');
                }
              },
            ),
            children: [
              // Tile Layer
              TileLayer(
                urlTemplate: AppConstants.osmTileUrl,
                userAgentPackageName:
                    'com.example.simple_real_time_ride_tracking_app',
              ),

              // Polyline Layer (Blue road route)
              if (_routePoints.isNotEmpty)
                PolylineLayer(
                  polylines: [
                    Polyline(
                      points: _routePoints,
                      strokeWidth: 5.0,
                      color: const Color(0xFF007AFF),
                    ),
                  ],
                ),

              // Marker Layer
              MarkerLayer(
                markers: [
                  // Rider Marker with green ring halo and car icon
                  Marker(
                    point: _riderPosition,
                    width: 54,
                    height: 54,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        // Light green outer halo
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFF10B981)
                                .withValues(alpha: 0.25),
                            border: Border.all(
                              color: const Color(0xFF10B981),
                              width: 2.2,
                            ),
                          ),
                        ),
                        // Inner white center circle
                        Container(
                          width: 16,
                          height: 16,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white,
                          ),
                        ),
                        // White car asset rotated to bearing
                        Transform.rotate(
                          angle: _riderBearing * (math.pi / 180.0),
                          child: Image.asset(
                            'assets/red_car.png',
                            width: 38,
                            height: 38,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ],
                    ),
                  ),

                  // User Pickup Location Marker
                  if (_userPosition != null)
                    Marker(
                      point: _userPosition!,
                      width: 36,
                      height: 36,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFF007AFF)
                                  .withValues(alpha: 0.25),
                            ),
                          ),
                          Container(
                            width: 14,
                            height: 14,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFF007AFF),
                              border: Border.all(
                                color: Colors.white,
                                width: 2.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                  // Destination Marker (double-tap to remove)
                  if (_destinationPosition != null)
                    Marker(
                      point: _destinationPosition!,
                      width: 48,
                      height: 48,
                      child: GestureDetector(
                        onTap: () {},
                        onDoubleTap: () {
                          if (_tripStatus != TripStatus.inProgress) {
                            _clearDestination();
                          }
                        },
                        child: const Icon(
                          Icons.location_on,
                          color: Color(0xFFDC2626),
                          size: 40,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),

          // 2. Top Banner or Search Bar
          Positioned(
            top: MediaQuery.of(context).padding.top + 10,
            left: 16,
            right: 16,
            child: isRideActive
                ? _buildTopRideStatusBanner()
                : _buildTopSearchBar(),
          ),

          // 3. Right Side Map Controls (Target & Fullscreen/Recenter)
          Positioned(
            right: 16,
            bottom: isRideActive
                ? 345
                : (_destinationPosition != null ? 140 : 36),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildCircularMapButton(
                  icon: Icons.my_location,
                  iconColor: const Color(0xFF007AFF),
                  onTap: _centerOnUserOrRider,
                ),
                const SizedBox(height: 12),
                _buildCircularMapButton(
                  icon: Icons.fullscreen_rounded,
                  iconColor: const Color(0xFF4B5563),
                  onTap: _fitRouteBounds,
                ),
              ],
            ),
          ),

          // 4. Destination Selected Prompt ("Start Ride" Button before ride begins)
          if (!isRideActive && _destinationPosition != null)
            Positioned(
              left: 16,
              right: 16,
              bottom: 24,
              child: _buildStartRideCard(),
            ),

          // 5. Bottom Info Dialog (Matches reference UI exactly when ride starts)
          if (isRideActive)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: TripInfoSheet(
                remainingDurationMin: _remainingDurationMin,
                remainingDistanceKm: _remainingDistanceKm,
                driverName: AppConstants.driverName,
                rating: AppConstants.rating,
                plateNumber: AppConstants.plateNumber,
                vehicleName: AppConstants.carModel,
                onEmergency: () {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text('Emergency alert sent to support!'),
                    ),
                  );
                },
                onShare: () {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Ride details link copied to share!'),
                    ),
                  );
                },
                onCancel: _showCancelConfirmationDialog,
              ),
            ),

          // 6. In-App Arrival Notification Banner
          AnimatedPositioned(
            duration: const Duration(milliseconds: 400),
            curve: Curves.easeOutBack,
            top: _showInAppNotification
                ? MediaQuery.of(context).padding.top + 10
                : -160,
            left: 16,
            right: 16,
            child: _buildInAppNotificationBanner(),
          ),
        ],
      ),
    );
  }

  /// Sleek in-app notification banner when rider arrives at user's location.
  Widget _buildInAppNotificationBanner() {
    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xFF111827),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: const Color(0xFF10B981).withValues(alpha: 0.6),
            width: 1.2,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.25),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF10B981), Color(0xFF059669)],
                ),
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF10B981).withValues(alpha: 0.4),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: const Icon(
                Icons.notifications_active_rounded,
                color: Colors.white,
                size: 22,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          _notifTitle,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF10B981)
                              .withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          'NOW',
                          style: TextStyle(
                            color: Color(0xFF34D399),
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    _notifSubtitle,
                    style: TextStyle(color: Colors.grey[300], fontSize: 12.5),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: () {
                setState(() {
                  _showInAppNotification = false;
                });
              },
              icon: Icon(
                Icons.close_rounded,
                color: Colors.grey[400],
                size: 20,
              ),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
            ),
          ],
        ),
      ),
    );
  }

  /// Top floating banner: "Your ride is on the way | Arrives in X min"
  Widget _buildTopRideStatusBanner() {
    final min = _remainingDurationMin.round();
    final titleText = _isWaitingAtPickup
        ? 'Rider arrived at pickup'
        : 'Your ride is on the way';
    final arrivesText = _tripStatus == TripStatus.arrived
        ? 'Arrived at destination'
        : _isWaitingAtPickup
        ? 'Waiting near you • Resuming shortly'
        : 'Arrives in ${min < 1 ? 1 : min} min';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 18,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: const Color(0xFFE8F8EE),
              borderRadius: BorderRadius.circular(12),
            ),
            child: const Icon(
              Icons.directions_car_rounded,
              color: Color(0xFF22C55E),
              size: 24,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  titleText,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF1F2937),
                    letterSpacing: -0.2,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Icon(
                      Icons.access_time_rounded,
                      size: 14,
                      color: Colors.grey[600],
                    ),
                    const SizedBox(width: 4),
                    Text(
                      arrivesText,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey[600],
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Top floating search bar before ride begins.
  Widget _buildTopSearchBar() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          height: 50,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.1),
                blurRadius: 16,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            children: [
              const Icon(Icons.search, color: Color(0xFF007AFF), size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  onChanged: _onSearchChanged,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText:
                        _destinationName ??
                        'Search or tap map for destination...',
                    hintStyle: TextStyle(fontSize: 14, color: Colors.grey[500]),
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                  style: const TextStyle(
                    fontSize: 14,
                    color: Color(0xFF1F2937),
                  ),
                  onSubmitted: (query) {
                    _searchDebounce?.cancel();
                    _onSearchChanged(query);
                  },
                ),
              ),
              if (_isSearchingPlaces)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (_searchController.text.isNotEmpty && !_isSearchingPlaces)
                GestureDetector(
                  onTap: () {
                    _searchController.clear();
                    _onSearchChanged('');
                  },
                  child: Icon(Icons.close, size: 20, color: Colors.grey[600]),
                ),
              if (_isLoadingRoute)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
        ),
        if (_searchSuggestions.isNotEmpty)
          Container(
            constraints: const BoxConstraints(maxHeight: 300),
            margin: const EdgeInsets.only(top: 8),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: _searchSuggestions.length,
              separatorBuilder: (_, __) =>
                  Divider(height: 1, color: Colors.grey[200]),
              itemBuilder: (_, index) {
                final suggestion = _searchSuggestions[index];
                return ListTile(
                  dense: true,
                  leading: const Icon(
                    Icons.location_on_outlined,
                    color: Color(0xFF007AFF),
                  ),
                  title: Text(
                    suggestion.displayName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  onTap: () => _selectSearchSuggestion(suggestion),
                );
              },
            ),
          ),
      ],
    );
  }

  /// Card with "Start Ride" button when destination has been selected.
  Widget _buildStartRideCard() {
    final estMin = _totalDurationMin.round();
    final distKm = _totalRouteDistanceKm.toStringAsFixed(1);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.15),
            blurRadius: 18,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.route_rounded,
                  color: Color(0xFF007AFF),
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _destinationName ?? 'Destination Marked',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                        color: Color(0xFF1F2937),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Est. $estMin min ($distKm km)',
                      style: TextStyle(fontSize: 13, color: Colors.grey[600]),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: ElevatedButton.icon(
              onPressed: _isLoadingRoute ? null : _startRide,
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF007AFF),
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              icon: const Icon(Icons.navigation_rounded, size: 20),
              label: const Text(
                'Start Ride',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Circular white button on the map right side.
  Widget _buildCircularMapButton({
    required IconData icon,
    required Color iconColor,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.15),
                blurRadius: 10,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Icon(icon, color: iconColor, size: 22),
        ),
      ),
    );
  }
}

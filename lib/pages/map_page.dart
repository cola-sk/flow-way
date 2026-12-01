import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:uuid/uuid.dart';
import '../models/camera.dart';
import '../models/route.dart';
import '../services/api_service.dart';
import '../utils/coordinate_transform.dart';
import '../widgets/contact_me_dialog.dart';
import '../widgets/jinjing_marker.dart';
import 'active_navigation_page.dart';
import 'beijing_pass_page.dart';
import 'save_route_dialog.dart';
import 'test_tools_page.dart';
import '../models/monitored_area.dart';
import '../services/monitored_area_service.dart';
import '../widgets/area_changes_summary_sheet.dart';
import '../widgets/monitored_area_management_sheet.dart';

enum _BottomTab { explore, plan, saved, recent, settings }

class _NavStopItem {
  final PlaceResult place;
  final bool fromMyLocation;

  const _NavStopItem({required this.place, this.fromMyLocation = false});

  String get id =>
      '${place.name}_${place.location.latitude}_${place.location.longitude}_$fromMyLocation';
}

class MapPage extends StatefulWidget {
  const MapPage({super.key});

  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> with WidgetsBindingObserver {
  static const Color _surface = Color(0xFFF9F9F8);
  static const Color _surfaceCard = Color(0xFFFAFAF7);
  static const Color _surfaceVariant = Color(0xFFE2E3E1);
  static const Color _primary = Color(0xFF6E5E0D);
  static const Color _primaryContainer = Color(0xFFFDE68A);
  static const Color _secondary = Color(0xFF855300);
  static const Color _onSurface = Color(0xFF1A1C1B);
  static const Color _onSurfaceVariant = Color(0xFF4B4738);

  final MapController _mapController = MapController();
  final ApiService _apiService = ApiService();
  final Distance _distance = const Distance();

  static const String _settingsIgnoreOutsideSixthOnAvoidKey =
      'settings_ignore_outside_sixth_on_avoid';
  static const String _settingsHideOutsideSixthMarkersKey =
      'settings_hide_outside_sixth_markers';
  static const String _settingsHideInsideFourthMarkersKey =
      'settings_hide_inside_fourth_markers';
  static const String _settingsHideInsideFifthMarkersKey =
      'settings_hide_inside_fifth_markers';
  static const String _settingsAllowBackgroundOperationsKey =
      'settings_allow_background_operations';
  static const String _settingsIgnoreLowRiskOnAvoidKey =
      'settings_ignore_low_risk_on_avoid';
  static const String _settingsUserTokenKey = ApiService.userTokenPrefsKey;
  static const String _settingsScopedMigrationFlagPrefix =
      'settings_scoped_migrated::';
  static const double _fourthRingRadiusMeters = 10000;
  static const double _fifthRingRadiusMeters = 15000;

  List<Camera> _cameras = [];
  List<WayPoint> _wayPoints = [];
  List<RiskPoint> _riskPoints = [];
  Set<String> _riskPointCoordKeys = {};
  bool _loading = true;
  String? _error;
  String _updatedAt = '';

  // 当前导航路线
  NavigationRoute? _currentRoute;
  bool _isNavigating = false;
  bool _stopPlanningRequested = false;
  CancelToken? _planningCancelToken;
  int _planningIteration = 0;
  static const int _planStepMaxIterations = 1000000000;
  static const int _minPlanStepIntervalMs = 500;
  int _lastPlanStepRequestAtMs = 0;
  String? _planningStatus;
  // 路线上无法绕开的摄像头索引（仅 avoidCameras=true 时有效）
  Set<int> _unavoidableCameraIndices = {};
  // 路线上无法绕开的手动风险点 ID（仅 avoidCameras=true 时有效）
  Set<String> _unavoidableRiskPointIds = {};
  // 之前已探索过的路线折线，用于"再尝试一次"时排除已知走廊
  List<List<LatLng>> _previousRoutePolylines = [];

  // 从服务端加载的摄像头标记集合（按坐标键索引，支持类型与备注）
  final Map<String, DismissedCamera> _cameraMarksByCoord = {};

  // 北京中心坐标 (GCJ-02)
  static const _beijingCenter = LatLng(39.9042, 116.4074);

  // 用户当前位置
  LatLng? _userPosition;
  StreamSubscription<Position>? _cruisePositionStream;
  bool _cruiseModeEnabled = false;
  List<LatLng> _cruisePath = [];
  double _cruiseHeading = 0.0;

  DateTime? _lastRouteHitTime;
  final LayerHitNotifier<NavigationRoute> _routeHitNotifier = ValueNotifier(
    null,
  );

  // 搜索状态
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  Timer? _suggestDebounce;
  List<PlaceResult> _suggestions = [];
  List<PlaceResult> _searchHistoryPlaces = [];
  bool _isSuggesting = false;
  bool _showSuggestions = false;
  PlaceResult? _selectedPlace;

  // 定位状态：定位完成（成功或失败）后才显示摄像头
  bool _locationResolved = false;
  // 防止并发：同时只允许一次定位请求
  bool _isLocating = false;

  // 导航模式状态
  // _navSearchTarget: null=普通搜索 / 'end'=搜索终点 / 'waypoint'=搜索途径点
  bool _navMode = false;
  bool _navStartIsMyLocation = true;
  PlaceResult? _navStartPlace;
  PlaceResult? _navEndPlace;
  final List<PlaceResult> _navWaypoints = [];
  bool _avoidCameras = true;
  String? _navSearchTarget;
  bool _navPanelCollapsed = false;
  _BottomTab _activeTab = _BottomTab.explore;

  List<SavedNavigationRouteRecord> _savedRoutes = [];
  List<SavedRoutePlanRecord> _savedRoutePlans = [];
  bool _loadingSaved = false;
  String? _savedError;
  String? _loadedSavedRouteId;
  String? _loadedSavedPlanId;
  bool _redetectingSavedRouteCameras = false;

  List<RecentNavigationRecord> _recentNavigations = [];
  bool _loadingRecent = false;
  String? _recentError;

  bool _ignoreOutsideSixthOnAvoid = true;
  bool _ignoreLowRiskOnAvoid = true;
  bool _hideOutsideSixthMarkers = true;
  bool _hideInsideFourthMarkers = true;
  bool _hideInsideFifthMarkers = false;
  bool _allowBackgroundOperations = true;
  String _userToken = '';
  String? _userTokenInputError;
  bool _savingUserToken = false;
  bool _tokenAccessDialogVisible = false;
  bool _loadingTokenProfile = false;
  String _tokenAccessState = 'unknown';
  String _tokenAccessReason = '';
  String _tokenExpireAtText = '--';
  String _tokenRemainingText = '--';
  final TextEditingController _userTokenController = TextEditingController();
  bool _updatingCameras = false;
  DateTime? _cruiseStartTime;

  // 区域监控与变动提醒状态
  final MonitoredAreaService _monitoredAreaService = MonitoredAreaService();
  List<MonitoredArea> _monitoredAreas = [];
  List<AreaChangeSummary> _unreadAreaChangeSummaries = [];
  Set<String> _dismissedAreaAlertIds = {};
  bool _isSelectingMonitoredArea = false;
  bool _showMonitoredAreasOnMap = true;
  String? _peekMonitoredAreaId;
  Timer? _areaOverlayPeekTimer;
  AreaShapeType _selectionShapeType = AreaShapeType.circle;
  LatLng _selectionCenter = const LatLng(39.9042, 116.4074);
  double _selectionRadiusMeters = 3000;
  LatLng? _selectionRectSW;
  LatLng? _selectionRectNE;
  final TextEditingController _areaNameController = TextEditingController();
  LatLng? _highlightedCameraLocation;
  String? _highlightedCameraName;
  CameraChangeType? _highlightedCameraType;
  Timer? _highlightTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _apiService.onTokenAccessDenied = _handleTokenAccessDenied;

    _searchFocusNode.addListener(() {
      if (_searchFocusNode.hasFocus && _searchController.text.trim().isEmpty) {
        _fetchSuggestions('');
      } else if (!_searchFocusNode.hasFocus &&
          _searchController.text.trim().isEmpty) {
        setState(() {
          _showSuggestions = false;
        });
      }
    });

    _routeHitNotifier.addListener(() {
      final hitValues = _routeHitNotifier.value?.hitValues ?? [];
      if (hitValues.isNotEmpty) {
        _lastRouteHitTime = DateTime.now();
        final r = hitValues.first;
        // avoidCameras is inferred roughly from the planner if not stored.
        // Actually, if it's hit, it was drawn, so we can just show it.
        _showRouteResult(r, true);
      }
    });

    _loadUserSettings();
    _loadCameras(preferRemote: true);
    _loadWayPoints();
    _loadDismissedCameras();
    _loadRiskPoints();
    _loadMonitoredAreas();
    _locateUser(forceRefresh: true);
    _apiService.checkAndReportFirstLaunch();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;

    if (_allowBackgroundOperations) {
      return;
    }

    _requestStopPlanning('应用切到后台，正在停止...');
    if (_cruiseModeEnabled) {
      unawaited(_stopCruiseMode(silent: true));
    }
  }

  @override
  void dispose() {
    _cancelActivePlanningRequest('页面销毁，取消规划请求');
    _apiService.onTokenAccessDenied = null;
    WidgetsBinding.instance.removeObserver(this);
    _suggestDebounce?.cancel();
    _cruisePositionStream?.cancel();
    if (_cruiseModeEnabled) {
      unawaited(WakelockPlus.disable());
    }
    _routeHitNotifier.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _userTokenController.dispose();
    _areaNameController.dispose();
    _highlightTimer?.cancel();
    _areaOverlayPeekTimer?.cancel();
    super.dispose();
  }

  void _handleTokenAccessDenied(TokenAccessDeniedError error) {
    if (!mounted || _tokenAccessDialogVisible) {
      return;
    }

    _tokenAccessDialogVisible = true;
    final isExpired = error.isExpired;
    final detail = error.message.trim().isEmpty
        ? (isExpired ? '用户标识有效期已到，请续费。' : '用户标识非法或未开通，请检查后重试。')
        : error.message;
    final currentToken = _userTokenController.text.trim().isNotEmpty
        ? _userTokenController.text.trim()
        : _userToken;

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(isExpired ? '有效期已到' : '用户标识无效'),
        content: Text('$detail\n\n你仍可查看地图和摄像头数据，其他功能需续费或更换有效用户标识。'),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: currentToken));
              if (mounted) {
                _showToast('当前 token 已复制');
              }
            },
            child: const Text('复制当前 token'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              if (!mounted) return;
              showContactMeDialog(context);
            },
            child: const Text('联系我'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
            },
            child: const Text('知道了'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              if (!mounted) return;
              _switchTab(_BottomTab.settings);
            },
            style: FilledButton.styleFrom(backgroundColor: _primary),
            child: const Text('去设置'),
          ),
        ],
      ),
    ).whenComplete(() {
      _tokenAccessDialogVisible = false;
    });
  }

  String _formatDateTimeDisplay(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  String _formatCrawledDate(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return '--';

    final parsed = DateTime.tryParse(trimmed);
    if (parsed != null) {
      String two(int n) => n.toString().padLeft(2, '0');
      return '${parsed.year}/${two(parsed.month)}/${two(parsed.day)}';
    }

    final match = RegExp(
      r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})',
    ).firstMatch(trimmed);
    if (match != null) {
      return '${match.group(1)}/${match.group(2)!.padLeft(2, '0')}/${match.group(3)!.padLeft(2, '0')}';
    }
    return trimmed;
  }

  Future<void> _refreshTokenProfile() async {
    if (!mounted) return;
    setState(() {
      _loadingTokenProfile = true;
    });

    try {
      final profile = await _apiService.getCurrentUserTokenProfile();
      if (!mounted) return;

      if (profile == null) {
        setState(() {
          _tokenAccessState = 'unknown';
          _tokenAccessReason = '未获取到 token 状态';
          _tokenExpireAtText = '--';
          _tokenRemainingText = '--';
          _loadingTokenProfile = false;
        });
        return;
      }

      String expireAtText = '永久';
      String remainingText = '--';

      if (profile.validity == 'until' && profile.expiresAt != null) {
        final expireAt = DateTime.tryParse(profile.expiresAt!);
        if (expireAt != null) {
          final now = DateTime.now().toUtc();
          final expireUtc = expireAt.toUtc();
          final diff = expireUtc.difference(now);
          final remainingDays = diff.inSeconds <= 0
              ? 0
              : (diff.inSeconds / Duration.secondsPerDay).ceil();

          expireAtText = _formatDateTimeDisplay(expireAt.toLocal());
          remainingText = diff.inSeconds <= 0 ? '已过期' : '$remainingDays 天';
        } else {
          expireAtText = profile.expiresAt!;
          remainingText = '未知';
        }
      }

      setState(() {
        _tokenAccessState = profile.accessState;
        _tokenAccessReason = profile.accessReason;
        _tokenExpireAtText = expireAtText;
        _tokenRemainingText = remainingText;
        _loadingTokenProfile = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _tokenAccessState = 'unknown';
        _tokenAccessReason = '获取失败: $e';
        _tokenExpireAtText = '--';
        _tokenRemainingText = '--';
        _loadingTokenProfile = false;
      });
    }
  }

  Future<void> _startCruiseMode() async {
    if (_cruiseModeEnabled) return;

    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      _showToast('请先开启设备定位服务（GPS）');
      return;
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      _showToast('请授予定位权限后再开启巡航');
      return;
    }

    final LocationSettings settings = kIsWeb
        ? const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 1,
          )
        : AndroidSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            distanceFilter: 1,
            intervalDuration: const Duration(milliseconds: 500),
            forceLocationManager: true,
          );

    await _cruisePositionStream?.cancel();
    _cruisePositionStream =
        Geolocator.getPositionStream(locationSettings: settings).listen(
          (position) {
            if (!mounted) return;
            final pos = CoordinateTransform.wgs84ToGcj02(
              position.latitude,
              position.longitude,
            );
            setState(() {
              _userPosition = pos;
              _locationResolved = true;
              if (position.speed > 1.0 && position.heading.isFinite) {
                _cruiseHeading = position.heading;
              }
              // 将走过的路标记为路线
              if (_cruiseModeEnabled) {
                _cruisePath.add(pos);
              }
            });

            if (_cruiseModeEnabled) {
              _mapController.move(pos, 17);
            }
          },
          onError: (_) {
            if (mounted) {
              _showToast('巡航定位中断，已自动关闭');
              unawaited(_stopCruiseMode(silent: true));
            }
          },
        );

    await WakelockPlus.enable();
    if (!mounted) return;
    setState(() {
      _cruiseModeEnabled = true;
      _cruisePath.clear(); // 开启时清空一次，防止残留
      if (_userPosition != null) {
        _cruisePath.add(_userPosition!);
      }
    });

    _cruiseStartTime = DateTime.now();
    _apiService.reportEvent('cruise_start', {
      'timestamp': _cruiseStartTime!.toIso8601String(),
    });

    _showToast('巡航模式已开启');
  }

  Future<void> _stopCruiseMode({bool silent = false}) async {
    await _cruisePositionStream?.cancel();
    _cruisePositionStream = null;
    await WakelockPlus.disable();
    if (!mounted) return;
    if (_cruiseModeEnabled) {
      setState(() {
        _cruiseModeEnabled = false;
        _cruiseHeading = 0.0;
        _cruisePath.clear(); // 清除历史路线记录
      });
    }
    if (!silent) {
      _showToast('巡航模式已关闭');
    }

    if (_cruiseStartTime != null) {
      final duration = DateTime.now().difference(_cruiseStartTime!);
      _apiService.reportEvent('cruise_end', {
        'duration_seconds': duration.inSeconds,
        'start_time': _cruiseStartTime!.toIso8601String(),
        'end_time': DateTime.now().toIso8601String(),
      });
      _cruiseStartTime = null;
    }
  }

  Future<void> _toggleCruiseMode() async {
    if (_cruiseModeEnabled) {
      await _stopCruiseMode();
    } else {
      await _startCruiseMode();
    }
  }

  Future<void> _locateUser({bool forceRefresh = false}) async {
    // 防止并发：如果已经在定位中，直接返回
    if (_isLocating) return;
    if (mounted) setState(() => _isLocating = true);
    try {
      // 先检查设备级定位服务开关
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (mounted) {
          _showToast('请先开启设备定位服务（GPS）');
          setState(() => _locationResolved = true);
        }
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted) setState(() => _locationResolved = true);
        return;
      }

      // 非强制刷新时优先用上次缓存位置快速定位（Web 不支持此 API）
      if (!kIsWeb && !forceRefresh) {
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && mounted) {
          final pos = CoordinateTransform.wgs84ToGcj02(
            lastKnown.latitude,
            lastKnown.longitude,
          );
          setState(() {
            _userPosition = pos;
            _locationResolved = true;
          });
          _mapController.move(pos, 17);
        }
      }

      // 获取精确位置
      final LocationSettings locationSettings;
      if (kIsWeb) {
        locationSettings = const LocationSettings(
          accuracy: LocationAccuracy.high,
        );
      } else if (forceRefresh) {
        // 强制刷新：直接用 getCurrentPosition + forceLocationManager，
        // 避免 getPositionStream().first 超时后 stream 未取消导致两个 GPS 请求并发。
        locationSettings = AndroidSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 0,
          forceLocationManager: true,
          timeLimit: const Duration(seconds: 30),
        );
      } else {
        locationSettings = AndroidSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 40),
          forceLocationManager: false,
        );
      }

      final Position position = await Geolocator.getCurrentPosition(
        locationSettings: locationSettings,
      );
      if (mounted) {
        final pos = CoordinateTransform.wgs84ToGcj02(
          position.latitude,
          position.longitude,
        );
        setState(() {
          _userPosition = pos;
          _locationResolved = true;
        });
        _mapController.move(pos, 17);
      }
    } catch (e) {
      // 定位失败时保持默认北京中心，仍然解锁摄像头显示
      print('定位失败: $e');
      if (mounted) setState(() => _locationResolved = true);
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  Future<void> _loadUserSettings() async {
    try {
      final userToken = await _apiService.ensureUserToken();
      final prefs = await SharedPreferences.getInstance();
      await _migrateLegacyScopedSettingsIfNeeded(prefs, userToken);

      if (!mounted) return;
      _userTokenController.text = userToken;
      setState(() {
        _userToken = userToken;
        _userTokenInputError = null;
        _ignoreOutsideSixthOnAvoid =
            prefs.getBool(
              _scopedSettingsKey(
                _settingsIgnoreOutsideSixthOnAvoidKey,
                userToken,
              ),
            ) ??
            true;
        _ignoreLowRiskOnAvoid =
            prefs.getBool(
              _scopedSettingsKey(_settingsIgnoreLowRiskOnAvoidKey, userToken),
            ) ??
            true;
        _hideOutsideSixthMarkers =
            prefs.getBool(
              _scopedSettingsKey(
                _settingsHideOutsideSixthMarkersKey,
                userToken,
              ),
            ) ??
            true;
        _hideInsideFourthMarkers =
            prefs.getBool(
              _scopedSettingsKey(
                _settingsHideInsideFourthMarkersKey,
                userToken,
              ),
            ) ??
            true;
        _hideInsideFifthMarkers =
            prefs.getBool(
              _scopedSettingsKey(_settingsHideInsideFifthMarkersKey, userToken),
            ) ??
            false;
        _allowBackgroundOperations =
            prefs.getBool(
              _scopedSettingsKey(
                _settingsAllowBackgroundOperationsKey,
                userToken,
              ),
            ) ??
            true;
      });
      await _loadSearchHistoryPlaces();
      await _refreshTokenProfile();
    } catch (e) {
      print('加载设置失败: $e');
    }
  }

  String _scopedSettingsKey(String baseKey, [String? userToken]) {
    final token = (userToken ?? _userToken).trim();
    if (token.isEmpty) {
      return baseKey;
    }
    return '$baseKey::$token';
  }

  bool _isValidUserToken(String value) {
    return ApiService.isValidUserToken(value);
  }

  Future<void> _migrateLegacyScopedSettingsIfNeeded(
    SharedPreferences prefs,
    String userToken,
  ) async {
    final migrationFlag = '$_settingsScopedMigrationFlagPrefix$userToken';
    if (prefs.getBool(migrationFlag) == true) {
      return;
    }

    Future<void> migrateBool(String baseKey) async {
      final scopedKey = _scopedSettingsKey(baseKey, userToken);
      if (!prefs.containsKey(scopedKey) && prefs.containsKey(baseKey)) {
        final legacy = prefs.getBool(baseKey);
        if (legacy != null) {
          await prefs.setBool(scopedKey, legacy);
        }
      }
    }

    await migrateBool(_settingsIgnoreOutsideSixthOnAvoidKey);
    await migrateBool(_settingsIgnoreLowRiskOnAvoidKey);
    await migrateBool(_settingsHideOutsideSixthMarkersKey);
    await migrateBool(_settingsHideInsideFourthMarkersKey);
    await migrateBool(_settingsHideInsideFifthMarkersKey);
    await migrateBool(_settingsAllowBackgroundOperationsKey);

    await prefs.setBool(migrationFlag, true);
  }

  Future<void> _saveUserSettings() async {
    try {
      if (_userToken.trim().isEmpty || !_isValidUserToken(_userToken)) {
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(
        _scopedSettingsKey(_settingsIgnoreOutsideSixthOnAvoidKey),
        _ignoreOutsideSixthOnAvoid,
      );
      await prefs.setBool(
        _scopedSettingsKey(_settingsIgnoreLowRiskOnAvoidKey),
        _ignoreLowRiskOnAvoid,
      );
      await prefs.setBool(
        _scopedSettingsKey(_settingsHideOutsideSixthMarkersKey),
        _hideOutsideSixthMarkers,
      );
      await prefs.setBool(
        _scopedSettingsKey(_settingsHideInsideFourthMarkersKey),
        _hideInsideFourthMarkers,
      );
      await prefs.setBool(
        _scopedSettingsKey(_settingsHideInsideFifthMarkersKey),
        _hideInsideFifthMarkers,
      );
      await prefs.setBool(
        _scopedSettingsKey(_settingsAllowBackgroundOperationsKey),
        _allowBackgroundOperations,
      );
    } catch (e) {
      print('保存设置失败: $e');
    }
  }

  Future<void> _saveUserTokenFromInput() async {
    final candidate = _userTokenController.text.trim();
    if (!_isValidUserToken(candidate)) {
      setState(() {
        _userTokenInputError = '用户标识需为16位字母、数字或下划线';
      });
      return;
    }

    if (candidate == _userToken) {
      setState(() {
        _userTokenInputError = null;
      });
      return;
    }

    setState(() {
      _savingUserToken = true;
      _userTokenInputError = null;
    });

    try {
      await _apiService.setUserToken(candidate);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_settingsUserTokenKey, candidate);

      if (!mounted) return;
      setState(() {
        _userToken = candidate;
      });

      await _loadUserSettings();
      await _loadDismissedCameras();
      await _loadRiskPoints();
      await _loadSavedData(silent: true);
      await _loadRecentData(silent: true);
      await _loadSearchHistoryPlaces();
      await _refreshTokenProfile();
      _showToast('已切换到新用户配置');

      await _apiService.reportEvent('token_change', {
        'oldToken': _userToken,
        'newToken': candidate,
        'timestamp': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _userTokenInputError = '保存用户标识失败: $e';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _savingUserToken = false;
        });
      }
    }
  }

  bool _isInsideRing(Camera cam, double ringRadiusMeters) {
    final cameraPoint = LatLng(cam.lat, cam.lng);
    final d = _distance(_beijingCenter, cameraPoint);
    return d <= ringRadiusMeters;
  }

  bool _shouldShowCameraMarker(Camera cam) {
    if (_hideOutsideSixthMarkers && cam.type == 6) {
      return false;
    }
    if (_hideInsideFifthMarkers && _isInsideRing(cam, _fifthRingRadiusMeters)) {
      return false;
    }
    if (_hideInsideFourthMarkers &&
        _isInsideRing(cam, _fourthRingRadiusMeters)) {
      return false;
    }
    if (_riskPointCoordKeys.contains(_cameraCoordKey(cam.lat, cam.lng))) {
      return false;
    }
    return true;
  }

  void _fetchSuggestions(String keyword) {
    _suggestDebounce?.cancel();
    if (keyword.trim().isEmpty) {
      final myLocationSuggestion = _buildMyLocationSuggestion();
      final historySuggestions = _searchHistoryPlaces
          .map(
            (place) => PlaceResult(
              name: place.name,
              address: place.address.isEmpty
                  ? '🕘 搜索历史'
                  : '🕘 搜索历史 · ${place.address}',
              location: place.location,
            ),
          )
          .toList();
      final favoriteSuggestions = _wayPoints
          .map(
            (wp) => PlaceResult(
              name: wp.name,
              address: '⭐ 保存的点位',
              location: wp.location,
            ),
          )
          .toList();

      final seen = <String>{};
      final merged = <PlaceResult>[];
      for (final item in [
        myLocationSuggestion,
        ...historySuggestions,
        ...favoriteSuggestions,
      ]) {
        final key =
            '${item.name}_${item.location.latitude.toStringAsFixed(6)}_${item.location.longitude.toStringAsFixed(6)}';
        if (seen.add(key)) {
          merged.add(item);
        }
      }

      setState(() {
        _suggestions = merged;
        _showSuggestions = _suggestions.isNotEmpty;
      });
      return;
    }
    _suggestDebounce = Timer(const Duration(milliseconds: 350), () async {
      if (!mounted) return;
      setState(() => _isSuggesting = true);

      final localMatches = _wayPoints
          .where((wp) => wp.name.toLowerCase().contains(keyword.toLowerCase()))
          .map(
            (wp) => PlaceResult(
              name: wp.name,
              address: '⭐ 保存的点位',
              location: wp.location,
            ),
          )
          .toList();

      final myLocationMatches =
          '我的位置'.contains(keyword.trim()) || keyword.trim().contains('我')
          ? <PlaceResult>[_buildMyLocationSuggestion()]
          : <PlaceResult>[];

      final historyMatches = _searchHistoryPlaces
          .where(
            (p) =>
                p.name.toLowerCase().contains(keyword.toLowerCase()) ||
                p.address.toLowerCase().contains(keyword.toLowerCase()),
          )
          .map(
            (p) => PlaceResult(
              name: p.name,
              address: p.address.isEmpty ? '🕘 搜索历史' : '🕘 搜索历史 · ${p.address}',
              location: p.location,
            ),
          )
          .toList();

      final results = await _apiService.suggestPlaces(
        keyword,
        nearBy: _userPosition,
      );

      if (mounted) {
        final seen = <String>{};
        final merged = <PlaceResult>[];
        for (final item in [
          ...myLocationMatches,
          ...historyMatches,
          ...localMatches,
          ...results,
        ]) {
          final key =
              '${item.name}_${item.location.latitude.toStringAsFixed(6)}_${item.location.longitude.toStringAsFixed(6)}';
          if (seen.add(key)) {
            merged.add(item);
          }
        }

        setState(() {
          _suggestions = merged;
          _isSuggesting = false;
          _showSuggestions = true;
        });
      }
    });
  }

  Future<void> _loadSearchHistoryPlaces() async {
    final list = await _apiService.getSearchHistoryPlaces();
    if (!mounted) return;
    setState(() {
      // 对已存储的数据也做前缀清理，修复历史脏数据
      _searchHistoryPlaces = list.map(_stripSuggestionDisplayAddress).toList();
    });
  }

  Future<void> _recordSearchHistoryPlace(PlaceResult place) async {
    await _apiService.saveSearchHistoryPlace(place);
    await _loadSearchHistoryPlaces();
    await _loadRecentData(silent: true);
  }

  /// 去除 suggestion 地址中的显示专用前缀，还原为原始地址后再保存。
  /// 使用循环以处理多次叠加保存导致的多层前缀脏数据。
  PlaceResult _stripSuggestionDisplayAddress(PlaceResult p) {
    const historyPrefix = '🕘 搜索历史 · ';
    const historyOnly = '🕘 搜索历史';
    const favoriteOnly = '⭐ 保存的点位';
    String address = p.address;
    // 循环剥除所有叠加的前缀层（修复历史脏数据）
    while (address.startsWith(historyPrefix)) {
      address = address.substring(historyPrefix.length);
    }
    if (address == historyOnly || address == favoriteOnly) {
      address = '';
    }
    if (address == p.address) return p;
    return PlaceResult(name: p.name, address: address, location: p.location);
  }

  PlaceResult _buildMyLocationSuggestion() {
    final pos = _userPosition ?? _beijingCenter;
    return PlaceResult(
      name: '我的位置',
      address: '📍 我的位置 · ${_formatLatLng(pos)}',
      location: pos,
    );
  }

  bool _isMyLocationSuggestion(PlaceResult place) {
    return place.name == '我的位置' && place.address.startsWith('📍 我的位置');
  }

  PlaceResult _buildMyLocationPlace(LatLng pos) {
    return PlaceResult(
      name: '我的位置',
      address: _formatLatLng(pos),
      location: pos,
    );
  }

  Future<PlaceResult?> _refreshMyLocationPlace() async {
    await _locateUser(forceRefresh: true);
    if (!mounted) return null;
    final pos = _userPosition;
    if (pos == null) {
      _showToast('定位失败，请稍后重试');
      return null;
    }
    return _buildMyLocationPlace(pos);
  }

  Future<void> _selectMyLocationSuggestion() async {
    _searchFocusNode.unfocus();
    setState(() {
      _showSuggestions = false;
      _suggestions = [];
    });

    final place = await _refreshMyLocationPlace();
    if (!mounted || place == null) return;

    if (_navSearchTarget == 'start') {
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navStartIsMyLocation = true;
        _navStartPlace = null;
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
      _mapController.move(place.location, 15);
      return;
    }

    if (_navSearchTarget == 'end') {
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navEndPlace = place;
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
      _mapController.move(place.location, 15);
      return;
    }

    if (_navSearchTarget == 'waypoint') {
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navWaypoints.add(place);
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
      _showToast('已添加途径点: ${place.name}');
      return;
    }

    _searchController.text = place.name;
    setState(() => _selectedPlace = place);
    _mapController.move(place.location, 16);
  }

  Future<void> _refreshMyLocationInInput() async {
    final place = await _refreshMyLocationPlace();
    if (!mounted || place == null) return;

    setState(() {
      if (_selectedPlace?.name == '我的位置') {
        _selectedPlace = place;
      }
      if (_navEndPlace?.name == '我的位置') {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navEndPlace = place;
      }
      for (var i = 0; i < _navWaypoints.length; i++) {
        if (_navWaypoints[i].name == '我的位置') {
          _loadedSavedRouteId = null;
          _currentRoute = null;
          _loadedSavedPlanId = null;
          _navWaypoints[i] = place;
        }
      }
      if (_searchController.text.trim() == '我的位置') {
        _showSuggestions = false;
        _suggestions = [];
      }
    });
    _showToast('已刷新我的位置坐标');
  }

  Future<void> _selectSuggestion(PlaceResult suggestion) async {
    if (_isMyLocationSuggestion(suggestion)) {
      await _selectMyLocationSuggestion();
      return;
    }

    _searchFocusNode.unfocus();
    setState(() {
      _showSuggestions = false;
      _suggestions = [];
    });
    // 直接使用已选中的 suggestion（含精确坐标），避免再次按 nearBy 搜索返回错误城市的同名地点
    // 去除 suggestion 地址中可能带有的显示前缀（如 "🕘 搜索历史 · "、"⭐ 保存的点位"），
    // 避免重复搜索同一地点时地址前缀被叠加保存。
    final place = _stripSuggestionDisplayAddress(suggestion);
    await _recordSearchHistoryPlace(place);
    if (!mounted) return;

    if (_navSearchTarget == 'start') {
      // 导航模式下选中起点
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navStartIsMyLocation = false;
        _navStartPlace = place;
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
      _mapController.move(place.location, 15);
    } else if (_navSearchTarget == 'end') {
      // 导航模式下选中终点
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navEndPlace = place;
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
      _mapController.move(place.location, 15);
    } else if (_navSearchTarget == 'waypoint') {
      // 导航模式下选中途径点
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navWaypoints.add(place);
        _navSearchTarget = null;
        _selectedPlace = null;
        _searchController.clear();
      });
    } else {
      // 普通搜索 -> 显示地点 marker
      _searchController.text = suggestion.name;
      setState(() => _selectedPlace = place);
      _mapController.move(place.location, 16);
    }
  }

  String _formatLatLng(LatLng point) {
    return '${point.longitude.toStringAsFixed(6)}, ${point.latitude.toStringAsFixed(6)}';
  }

  PlaceResult _buildMapPointPlace(LatLng point) {
    final coordName = _formatLatLng(point);
    return PlaceResult(name: coordName, address: '地图选点', location: point);
  }

  bool _isMyLocationPlace(PlaceResult place) {
    return place.name == '我的位置' || _isMyLocationSuggestion(place);
  }

  Future<PlaceResult> _resolvePlaceNameForSave(PlaceResult place) async {
    if (_isMyLocationPlace(place)) {
      final resolved = await _apiService.reverseGeocode(point: place.location);
      if (resolved != null && resolved.name.trim().isNotEmpty) {
        return resolved;
      }
    }
    if (_isMapPointLikePlace(place)) {
      return _resolveMapPointPlaceName(place);
    }
    return place;
  }

  Future<List<PlaceResult>> _resolvePlaceNamesForSave(
    List<PlaceResult> places,
  ) async {
    return Future.wait(places.map(_resolvePlaceNameForSave));
  }

  bool _isMapPointLikePlace(PlaceResult place) {
    final coordName = _formatLatLng(place.location);
    return place.name == '地图选点' ||
        place.name == coordName ||
        place.address == '地图选点' ||
        place.address == coordName;
  }

  PlaceResult _normalizeMapPointPlaceholder(PlaceResult place) {
    if (!_isMapPointLikePlace(place)) {
      return place;
    }
    final coordName = _formatLatLng(place.location);
    return PlaceResult(
      name: coordName,
      address: '地图选点',
      location: place.location,
    );
  }

  bool _samePlaceLocation(PlaceResult a, PlaceResult b) {
    return _formatLatLng(a.location) == _formatLatLng(b.location);
  }

  Future<void> _addNavWaypointFromPlace(PlaceResult place) async {
    final waypoint = _normalizeMapPointPlaceholder(place);

    if (!mounted) return;

    if (!_navMode) {
      _enterNavMode(startIsMyLocation: true, waypoints: [waypoint]);
    } else {
      setState(() {
        _loadedSavedRouteId = null;
        _currentRoute = null;
        _loadedSavedPlanId = null;
        _navWaypoints.add(waypoint);
        _navSearchTarget = null;
        _searchController.text = waypoint.name;
      });
    }

    _showToast('已添加途径点: ${waypoint.name}');
    unawaited(_backfillWaypointPlaceName(waypoint));
  }

  void _showMapPointActions(LatLng point) {
    _showPlaceActions(_buildMapPointPlace(point));
  }

  Future<PlaceResult> _resolveMapPointPlaceName(PlaceResult place) async {
    final normalized = _normalizeMapPointPlaceholder(place);
    if (!_isMapPointLikePlace(normalized)) {
      return normalized;
    }

    final resolved = await _apiService.reverseGeocode(
      point: normalized.location,
    );
    if (resolved == null || resolved.name.trim().isEmpty) {
      return normalized;
    }
    return resolved;
  }

  Future<void> _backfillEndPlaceName(PlaceResult placeholder) async {
    final resolved = await _resolveMapPointPlaceName(placeholder);
    if (!mounted) return;
    if (_samePlaceLocation(resolved, placeholder) &&
        resolved.name == placeholder.name) {
      return;
    }

    final currentEnd = _navEndPlace;
    if (currentEnd == null || !_samePlaceLocation(currentEnd, placeholder)) {
      return;
    }
    if (!_isMapPointLikePlace(currentEnd)) {
      return;
    }

    setState(() {
      _navEndPlace = resolved;
      if (_searchController.text == placeholder.name) {
        _searchController.text = resolved.name;
      }
    });
  }

  Future<void> _backfillStartPlaceName(PlaceResult placeholder) async {
    final resolved = await _resolveMapPointPlaceName(placeholder);
    if (!mounted) return;
    if (_samePlaceLocation(resolved, placeholder) &&
        resolved.name == placeholder.name) {
      return;
    }

    final currentStart = _navStartPlace;
    if (currentStart == null ||
        !_samePlaceLocation(currentStart, placeholder)) {
      return;
    }
    if (!_isMapPointLikePlace(currentStart)) {
      return;
    }

    setState(() {
      _navStartPlace = resolved;
      if (_searchController.text == placeholder.name) {
        _searchController.text = resolved.name;
      }
    });
  }

  Future<void> _backfillWaypointPlaceName(PlaceResult placeholder) async {
    final resolved = await _resolveMapPointPlaceName(placeholder);
    if (!mounted) return;
    if (_samePlaceLocation(resolved, placeholder) &&
        resolved.name == placeholder.name) {
      return;
    }

    final index = _navWaypoints.indexWhere(
      (wp) => _samePlaceLocation(wp, placeholder) && _isMapPointLikePlace(wp),
    );
    if (index < 0) {
      return;
    }

    setState(() {
      _navWaypoints[index] = resolved;
      if (_searchController.text == placeholder.name) {
        _searchController.text = resolved.name;
      }
    });
  }

  Future<void> _setEndPlaceFromAction(PlaceResult place) async {
    final immediatePlace = _normalizeMapPointPlaceholder(place);
    if (!mounted) return;

    final wasNavMode = _navMode;
    _searchController.text = immediatePlace.name;
    _searchFocusNode.unfocus();

    setState(() {
      _loadedSavedRouteId = null;
      _currentRoute = null;
      _loadedSavedPlanId = null;
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navEndPlace = immediatePlace;
      _navSearchTarget = null;

      if (!wasNavMode) {
        _navStartIsMyLocation = true;
        _navStartPlace = null;
        _navWaypoints.clear();
      }

      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
    });

    unawaited(_backfillEndPlaceName(immediatePlace));
  }

  Future<void> _setStartPlaceFromAction(PlaceResult place) async {
    final immediatePlace = _normalizeMapPointPlaceholder(place);
    if (!mounted) return;

    final wasNavMode = _navMode;
    _searchController.text = immediatePlace.name;
    _searchFocusNode.unfocus();

    setState(() {
      _loadedSavedRouteId = null;
      _currentRoute = null;
      _loadedSavedPlanId = null;
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navStartIsMyLocation = false;
      _navStartPlace = immediatePlace;
      _navSearchTarget = null;

      if (!wasNavMode) {
        _navEndPlace = null;
        _navWaypoints.clear();
      }

      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
    });

    unawaited(_backfillStartPlaceName(immediatePlace));
  }

  WayPoint? _savedWayPointAt(LatLng location) {
    for (final wayPoint in _wayPoints) {
      if ((wayPoint.location.latitude - location.latitude).abs() < 0.000001 &&
          (wayPoint.location.longitude - location.longitude).abs() < 0.000001) {
        return wayPoint;
      }
    }
    return null;
  }

  void _showPlaceActions(PlaceResult place) {
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        final bottomInset = MediaQuery.of(ctx).padding.bottom;
        final savedWayPoint = _savedWayPointAt(place.location);
        return Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset + 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.location_on, color: Colors.blue),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      place.name,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              if (place.address.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  place.address,
                  style: TextStyle(fontSize: 13, color: Colors.grey[600]),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _setEndPlaceFromAction(place);
                      },
                      style: FilledButton.styleFrom(
                        backgroundColor: _primary,
                        foregroundColor: Colors.white,
                      ),
                      icon: const Icon(Icons.directions, size: 16),
                      label: const Text('去这里'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _setStartPlaceFromAction(place);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.green.shade700,
                        side: BorderSide(
                          color: Colors.green.shade400,
                          width: 1.2,
                        ),
                      ),
                      icon: const Icon(Icons.navigation, size: 16),
                      label: const Text('从这里出发'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _addNavWaypointFromPlace(place);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.orange.shade700,
                        side: BorderSide(
                          color: Colors.orange.shade400,
                          width: 1.2,
                        ),
                      ),
                      icon: const Icon(Icons.add_road_rounded, size: 16),
                      label: const Text('作为途径点'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _promptSaveWayPoint(place);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blueGrey.shade600,
                        side: BorderSide(
                          color: Colors.blueGrey.shade300,
                          width: 1.2,
                        ),
                      ),
                      icon: const Icon(Icons.bookmark_add, size: 16),
                      label: const Text('收藏该点'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _promptSaveRiskPoint(
                          place,
                          initialType: RiskPointType.risk,
                        );
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFBA1A1A),
                        side: const BorderSide(color: Color(0xFFBA1A1A)),
                      ),
                      icon: const Icon(Icons.warning_amber_rounded, size: 16),
                      label: const Text('标记为风险点'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _promptSaveRiskPoint(
                          place,
                          initialType: RiskPointType.lowRisk,
                        );
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF2E7D32),
                        side: const BorderSide(color: Color(0xFF81C784)),
                      ),
                      icon: const Icon(Icons.eco_outlined, size: 16),
                      label: const Text('标记为低风险可尝试'),
                    ),
                  ),
                ],
              ),
              if (savedWayPoint != null) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      final ok = await _apiService.deleteWayPoint(
                        savedWayPoint.id,
                      );
                      if (ok) {
                        await _loadWayPoints();
                        if (mounted) {
                          _showToast('标记点已删除');
                        }
                      } else if (mounted) {
                        _showToast('删除失败');
                      }
                    },
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.red,
                      side: const BorderSide(color: Colors.red),
                    ),
                    icon: const Icon(Icons.delete_outline, size: 16),
                    label: const Text('删除收藏点'),
                  ),
                ),
              ],
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  void _enterNavMode({
    PlaceResult? startPlace,
    PlaceResult? endPlace,
    bool startIsMyLocation = true,
    List<PlaceResult>? waypoints,
  }) {
    if (_cruiseModeEnabled) {
      unawaited(_stopCruiseMode(silent: true));
    }
    _searchController.clear();
    _searchFocusNode.unfocus();
    setState(() {
      _loadedSavedRouteId = null;
      _currentRoute = null;
      _loadedSavedPlanId = null;
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navPanelCollapsed = false;
      _navStartIsMyLocation = startIsMyLocation;
      _navStartPlace = startPlace;
      _navEndPlace = endPlace;
      _navWaypoints
        ..clear()
        ..addAll(waypoints ?? const []);
      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
    });
  }

  void _exitNavMode({_BottomTab nextTab = _BottomTab.explore}) {
    setState(() {
      _navMode = false;
      _activeTab = nextTab;
      _navPanelCollapsed = false;
      _navStartPlace = null;
      _navEndPlace = null;
      _navWaypoints.clear();
      _navSearchTarget = null;
      _currentRoute = null;
      _unavoidableCameraIndices = {};
      _unavoidableRiskPointIds = {};
      _planningIteration = 0;
      _planningStatus = null;
      _searchController.clear();
    });
  }

  void _switchTab(_BottomTab tab) {
    if (tab != _BottomTab.explore && _cruiseModeEnabled) {
      unawaited(_stopCruiseMode(silent: true));
    }

    if (tab == _activeTab &&
        (tab == _BottomTab.explore ||
            tab == _BottomTab.plan ||
            tab == _BottomTab.saved ||
            tab == _BottomTab.recent ||
            tab == _BottomTab.settings)) {
      if (tab == _BottomTab.saved) {
        _loadSavedData(silent: true);
      } else if (tab == _BottomTab.recent) {
        _loadRecentData(silent: true);
      }
      return;
    }

    if (tab == _BottomTab.plan) {
      if (!_navMode) {
        _enterNavMode();
      } else {
        setState(() => _activeTab = tab);
      }
      return;
    }

    if (_navMode) {
      _exitNavMode(nextTab: tab);
    } else {
      setState(() => _activeTab = tab);
    }

    if (tab == _BottomTab.saved) {
      _loadSavedData();
    } else if (tab == _BottomTab.recent) {
      _loadRecentData();
    }
  }

  Future<void> _startNavigation() async {
    if (_isNavigating) return;

    if (_navEndPlace == null) {
      _showToast('请先设置终点');
      return;
    }

    // 如果起点是「我的位置」，先重新定位以获取最新坐标
    if (_navStartIsMyLocation) {
      _showToast('正在重新定位...');
      await _locateUser(forceRefresh: true);
      if (!mounted) return;
      if (_userPosition == null) {
        _showToast('定位失败，请稍后重试');
        return;
      }
    }

    final stopItems = _buildNavStopItems();
    final orderedPoints = stopItems.map((item) => item.place.location).toList();
    if (orderedPoints.length < 2) {
      _showToast('请至少设置起点和终点');
      return;
    }

    final start = stopItems.first.place;
    final end = stopItems.last.place;
    final waypoints = stopItems.length > 2
        ? stopItems
              .sublist(1, stopItems.length - 1)
              .map((e) => e.place)
              .toList()
        : <PlaceResult>[];
    unawaited(
      _recordRecentNavigation(
        start: start,
        end: end,
        waypoints: waypoints,
        avoidCameras: _avoidCameras,
        source: 'start_navigation',
      ),
    );

    _searchFocusNode.unfocus();
    setState(() {
      _navPanelCollapsed = true;
      _navSearchTarget = null;
      _showSuggestions = false;
      _suggestions = [];
    });

    _stopPlanningRequested = false;

    _apiService.reportEvent('route_plan_click', {
      'avoid_cameras': _avoidCameras,
      'has_waypoints': waypoints.isNotEmpty,
      'waypoint_count': waypoints.length,
    });

    await _planRouteWithStops(orderedPoints, _avoidCameras);
  }

  void _toggleNavPanelCollapsed() {
    final next = !_navPanelCollapsed;
    if (next) {
      _searchFocusNode.unfocus();
    }
    setState(() {
      _navPanelCollapsed = next;
      if (next) {
        _navSearchTarget = null;
        _showSuggestions = false;
        _suggestions = [];
      }
    });
  }

  String _navCompactSummary() {
    final startName = _resolvedNavStartPlace().name;
    final endName = _navEndPlace?.name ?? '未设置终点';
    final wpCount = _navWaypoints.length;
    final wpText = wpCount == 0 ? '' : ' · $wpCount个途径点';
    return '$startName -> $endName$wpText';
  }

  void _requestStopPlanning([String status = '正在停止...']) {
    if (!_isNavigating || _stopPlanningRequested) return;
    setState(() {
      _stopPlanningRequested = true;
      _planningStatus = status;
    });
    _cancelActivePlanningRequest(status);
  }

  void _cancelActivePlanningRequest(String reason) {
    final token = _planningCancelToken;
    if (token == null || token.isCancelled) return;
    token.cancel(reason);
  }

  bool _isRequestCancelled(Object error) {
    return error is DioException && error.type == DioExceptionType.cancel;
  }

  String _saveNameTimestamp() {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}';
  }

  String _formatRecentCreatedAt(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  Future<String?> _promptSaveName({
    required String title,
    required String initialValue,
  }) async {
    final controller = TextEditingController(text: initialValue);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '请输入名称',
            border: OutlineInputBorder(),
          ),
          textInputAction: TextInputAction.done,
          onSubmitted: (value) => Navigator.of(ctx).pop(value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            style: FilledButton.styleFrom(backgroundColor: _primary),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  String _savedWaypointSummary({
    required String startName,
    required String endName,
    required List<String> waypointNames,
  }) {
    if (waypointNames.isEmpty) {
      return '$startName -> $endName';
    }
    if (waypointNames.length == 1) {
      return '$startName -> ${waypointNames.first} -> $endName';
    }
    return '$startName -> ${waypointNames.first} -> .... -> $endName';
  }

  Future<void> _saveCurrentRoute() async {
    final route = _currentRoute;
    if (route == null) {
      _showToast('暂无可保存的导航线路，请先完成一次导航规划');
      return;
    }

    final rawStops = _buildNavStopItems().map((item) => item.place).toList();
    final stops = await _resolvePlaceNamesForSave(rawStops);
    if (!mounted) return;
    final startName = stops.isNotEmpty ? stops.first.name : '起点';
    final endName = stops.length >= 2 ? stops.last.name : '终点';
    final defaultName = '$startName -> $endName ${_saveNameTimestamp()}';
    final inputName = await _promptSaveName(
      title: '保存线路名称',
      initialValue: defaultName,
    );
    if (!mounted || inputName == null) return;
    final routeName = inputName.trim().isEmpty ? defaultName : inputName.trim();

    final ok = await _apiService.saveNavigationRoute(
      route: route,
      name: routeName,
      stops: stops,
    );
    if (!mounted) return;
    _showToast(ok ? '线路已保存' : '保存线路失败');
  }

  Future<void> _saveCurrentRoutePlanPoints() async {
    final end = _navEndPlace;
    if (end == null) {
      _showToast('请先设置终点后再保存点位方案');
      return;
    }

    final rawStart = _resolvedNavStartPlace();
    final rawWaypoints = List<PlaceResult>.from(_navWaypoints);
    final resolved = await _resolvePlaceNamesForSave([
      rawStart,
      end,
      ...rawWaypoints,
    ]);
    if (!mounted) return;
    final start = resolved[0];
    final resolvedEnd = resolved[1];
    final waypoints = resolved.sublist(2);
    final defaultName =
        '${start.name} -> ${resolvedEnd.name} ${_saveNameTimestamp()}';
    final inputName = await _promptSaveName(
      title: '保存点位方案名称',
      initialValue: defaultName,
    );
    if (!mounted || inputName == null) return;
    final planName = inputName.trim().isEmpty ? defaultName : inputName.trim();

    final ok = await _apiService.saveRoutePlanPoints(
      name: planName,
      start: start,
      end: resolvedEnd,
      waypoints: waypoints,
      avoidCameras: _avoidCameras,
    );
    if (!mounted) return;
    _showToast(ok ? '点位方案已保存' : '保存点位方案失败');
  }

  PlaceResult _placeFromSavedCoordinate(SavedCoordinate c) {
    return PlaceResult(name: c.name, address: c.address, location: c.location);
  }

  List<PlaceResult> _stopsFromSavedRoute(SavedNavigationRouteRecord record) {
    if (record.stops.isNotEmpty) {
      return record.stops.map(_placeFromSavedCoordinate).toList();
    }
    return [
      PlaceResult(
        name: '起点',
        address: _formatLatLng(record.route.startPoint),
        location: record.route.startPoint,
      ),
      PlaceResult(
        name: '终点',
        address: _formatLatLng(record.route.endPoint),
        location: record.route.endPoint,
      ),
    ];
  }

  Future<void> _loadSavedData({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loadingSaved = true;
        _savedError = null;
      });
    }

    try {
      final results = await Future.wait([
        _apiService.getSavedNavigationRoutes(),
        _apiService.getSavedRoutePlans(),
      ]);

      if (!mounted) return;
      setState(() {
        _savedRoutes = results[0] as List<SavedNavigationRouteRecord>;
        _savedRoutePlans = results[1] as List<SavedRoutePlanRecord>;
        _loadingSaved = false;
        _savedError = null;
      });
      await _loadWayPoints();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingSaved = false;
        _savedError = '加载保存列表失败: $e';
      });
    }
  }

  Future<void> _deleteSavedRoute(SavedNavigationRouteRecord record) async {
    final ok = await _apiService.deleteSavedNavigationRoute(record.id);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _savedRoutes.removeWhere((item) => item.id == record.id);
      });
      _showToast('已删除保存线路');
    } else {
      _showToast('删除保存线路失败');
    }
  }

  Future<void> _deleteSavedRoutePlan(SavedRoutePlanRecord plan) async {
    final ok = await _apiService.deleteSavedRoutePlan(plan.id);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _savedRoutePlans.removeWhere((item) => item.id == plan.id);
      });
      _showToast('已删除点位方案');
    } else {
      _showToast('删除点位方案失败');
    }
  }

  void _applySavedRouteToNavigation(SavedNavigationRouteRecord record) {
    final stops = _stopsFromSavedRoute(record);
    final start = stops.first;
    final end = stops.length >= 2 ? stops.last : start;
    final waypoints = stops.length > 2
        ? stops.sublist(1, stops.length - 1)
        : <PlaceResult>[];

    setState(() {
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navPanelCollapsed = false;
      _navStartIsMyLocation = false;
      _navStartPlace = start;
      _navEndPlace = end;
      _navWaypoints
        ..clear()
        ..addAll(waypoints);
      _avoidCameras = record.route.routeType == 'avoid_cameras';
      _currentRoute = record.route;
      _previousRoutePolylines = []; // 从保存的路线进入时，视为新的起点，清空原本的重试走廊
      _unavoidableCameraIndices = record.route.cameraIndicesOnRoute.toSet();
      _unavoidableRiskPointIds = record.route.riskPointIdsOnRoute.toSet();
      _navSearchTarget = null;
      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
      _searchController.clear();
      _loadedSavedRouteId = record.id;
      _loadedSavedPlanId = null;
    });
    unawaited(
      _recordRecentNavigation(
        start: start,
        end: end,
        waypoints: waypoints,
        avoidCameras: record.route.routeType == 'avoid_cameras',
        source: 'apply_saved_route',
      ),
    );
    _fitRouteToMap(record.route);
    _showToast('已将保存线路应用到导航模式');
  }

  Future<void> _redetectCurrentSavedRouteCameras() async {
    final route = _currentRoute;
    if (route == null || _redetectingSavedRouteCameras) return;

    setState(() {
      _redetectingSavedRouteCameras = true;
    });

    try {
      final cameraLoaded = await _loadCameras(
        showLoading: false,
        preferRemote: true,
      );
      if (!cameraLoaded) {
        if (mounted) {
          _showToast('刷新当前摄像头失败，请稍后重试');
        }
        return;
      }

      final result = await _apiService.detectCamerasOnRoute(
        route: route,
        avoidCameras: _avoidCameras,
        ignoreOutsideSixthRing: _ignoreOutsideSixthOnAvoid,
        ignoreLowRiskCameras: _ignoreLowRiskOnAvoid,
      );

      if (!mounted) return;
      if (result.errorMessage != null) {
        _showToast(result.errorMessage!);
        return;
      }

      final updatedRoute = route.copyWith(
        cameraIndicesOnRoute: result.cameraIndicesOnRoute,
        riskPointIdsOnRoute: result.riskPointIdsOnRoute,
      );
      setState(() {
        _currentRoute = updatedRoute;
        _unavoidableCameraIndices = result.cameraIndicesOnRoute.toSet();
        _unavoidableRiskPointIds = result.riskPointIdsOnRoute.toSet();
      });

      _apiService.reportEvent('saved_route_redetect_cameras', {
        'route_id': route.id,
        'saved_route_id': _loadedSavedRouteId,
        'camera_count': result.cameraIndicesOnRoute.length,
        'risk_point_count': result.riskPointIdsOnRoute.length,
        'avoid_cameras': _avoidCameras,
      });

      if (result.cameraIndicesOnRoute.isEmpty &&
          result.riskPointIdsOnRoute.isEmpty) {
        _showToast('当前线路未命中摄像头或风险点');
      } else {
        _showToast(
          '检测到 ${result.cameraIndicesOnRoute.length} 个摄像头、'
          '${result.riskPointIdsOnRoute.length} 个风险点命中，已高亮显示',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _redetectingSavedRouteCameras = false;
        });
      }
    }
  }

  void _applySavedRoutePlanToNavigation(SavedRoutePlanRecord plan) {
    final start = _placeFromSavedCoordinate(plan.start);
    final end = _placeFromSavedCoordinate(plan.end);
    final waypoints = plan.waypoints.map(_placeFromSavedCoordinate).toList();

    setState(() {
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navPanelCollapsed = false;
      _navStartIsMyLocation = false;
      _navStartPlace = start;
      _navEndPlace = end;
      _navWaypoints
        ..clear()
        ..addAll(waypoints);
      _avoidCameras = plan.avoidCameras;
      _currentRoute = null;
      _previousRoutePolylines = []; // 应用点位方案，清空历史走廊
      _unavoidableCameraIndices = {};
      _unavoidableRiskPointIds = {};
      _navSearchTarget = null;
      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
      _searchController.clear();
      _loadedSavedPlanId = plan.id;
      _loadedSavedRouteId = null;
      _currentRoute = null;
    });
    _fitPlacesToMap([start, ...waypoints, end]);
    unawaited(
      _recordRecentNavigation(
        start: start,
        end: end,
        waypoints: waypoints,
        avoidCameras: plan.avoidCameras,
        source: 'apply_saved_plan',
      ),
    );
    _showToast('已将点位方案应用到导航模式');
  }

  void _showSavedRouteDetail(SavedNavigationRouteRecord record) {
    final stops = _stopsFromSavedRoute(record);
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              record.name,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            _infoRow(
              '类型',
              record.route.routeType == 'avoid_cameras' ? '避开摄像头' : '普通',
            ),
            _infoRow(
              '里程',
              '${(record.route.distance / 1000).toStringAsFixed(1)} km',
            ),
            _infoRow('时长', '${(record.route.duration / 60).round()} 分钟'),
            _infoRow('点位', '${stops.length} 个'),
            const SizedBox(height: 10),
            ...stops
                .take(4)
                .map(
                  (p) => Text(
                    '• ${p.name}',
                    style: const TextStyle(
                      fontSize: 13,
                      color: _onSurfaceVariant,
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }

  void _showSavedRoutePlanDetail(SavedRoutePlanRecord plan) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              plan.name,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            _infoRow('起点', plan.start.name),
            _infoRow('终点', plan.end.name),
            _infoRow('途径点', '${plan.waypoints.length} 个'),
            _infoRow('避开摄像头', plan.avoidCameras ? '是' : '否'),
          ],
        ),
      ),
    );
  }

  Future<void> _loadRecentData({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loadingRecent = true;
        _recentError = null;
      });
    }

    try {
      final data = await _apiService.getRecentNavigations();
      if (!mounted) return;
      setState(() {
        _recentNavigations = data;
        _loadingRecent = false;
        _recentError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingRecent = false;
        _recentError = '加载最近记录失败: $e';
      });
    }
  }

  Future<void> _deleteRecentNavigation(RecentNavigationRecord record) async {
    final ok = await _apiService.deleteRecentNavigation(record.id);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _recentNavigations.removeWhere((item) => item.id == record.id);
      });
      _showToast('已删除最近记录');
    } else {
      _showToast('删除最近记录失败');
    }
  }

  Future<void> _recordRecentNavigation({
    required PlaceResult start,
    required PlaceResult end,
    required List<PlaceResult> waypoints,
    required bool avoidCameras,
    required String source,
  }) async {
    final resolved = await _resolvePlaceNamesForSave([
      start,
      end,
      ...waypoints,
    ]);
    final resolvedStart = resolved[0];
    final resolvedEnd = resolved[1];
    final resolvedWaypoints = resolved.sublist(2);
    final name =
        '${resolvedStart.name} -> ${resolvedEnd.name} ${_saveNameTimestamp()}';
    await _apiService.saveRecentNavigation(
      name: name,
      start: resolvedStart,
      end: resolvedEnd,
      waypoints: resolvedWaypoints,
      avoidCameras: avoidCameras,
      source: source,
    );
  }

  void _applyRecentNavigationToNavigation(RecentNavigationRecord record) {
    if (record.source == 'search_history') {
      final place = _placeFromSavedCoordinate(record.end);
      setState(() {
        _navMode = false;
        _activeTab = _BottomTab.explore;
        _navPanelCollapsed = false;
        _selectedPlace = place;
        _showSuggestions = false;
        _suggestions = [];
        _searchController.text = place.name;
      });
      _mapController.move(place.location, 16);
      _showToast('已恢复搜索地点');
      return;
    }

    setState(() {
      _navMode = true;
      _activeTab = _BottomTab.plan;
      _navPanelCollapsed = false;
      _navStartIsMyLocation = false;
      _navStartPlace = _placeFromSavedCoordinate(record.start);
      _navEndPlace = _placeFromSavedCoordinate(record.end);
      _navWaypoints
        ..clear()
        ..addAll(record.waypoints.map(_placeFromSavedCoordinate));
      _avoidCameras = record.avoidCameras;
      _currentRoute = null;
      _unavoidableCameraIndices = {};
      _unavoidableRiskPointIds = {};
      _navSearchTarget = null;
      _selectedPlace = null;
      _showSuggestions = false;
      _suggestions = [];
      _searchController.clear();
    });

    _showToast('已将最近记录应用到导航模式');
  }

  void _showRecentNavigationDetail(RecentNavigationRecord record) {
    if (record.source == 'search_history') {
      final place = record.end;
      showModalBottomSheet(
        context: context,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (ctx) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                record.name,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              _infoRow('类型', '搜索历史'),
              _infoRow('地点', place.name),
              _infoRow('地址', place.address.isEmpty ? '-' : place.address),
              _infoRow('记录时间', _formatRecentCreatedAt(record.createdAt)),
            ],
          ),
        ),
      );
      return;
    }

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              record.name,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            _infoRow('起点', record.start.name),
            _infoRow('终点', record.end.name),
            _infoRow('途径点', '${record.waypoints.length} 个'),
            _infoRow('避开摄像头', record.avoidCameras ? '是' : '否'),
            _infoRow('来源', _recentSourceLabel(record.source)),
            _infoRow('记录时间', _formatRecentCreatedAt(record.createdAt)),
          ],
        ),
      ),
    );
  }

  String _recentSourceLabel(String source) {
    return switch (source) {
      'apply_saved_route' => '已保存线路',
      'apply_saved_plan' => '已保存点位方案',
      'manual' => '手动规划',
      'search_history' => '搜索历史',
      '' => '未知',
      _ => source,
    };
  }

  PlaceResult _resolvedNavStartPlace() {
    if (_navStartIsMyLocation) {
      final pos = _userPosition ?? _beijingCenter;
      return PlaceResult(
        name: '我的位置',
        address: _formatLatLng(pos),
        location: pos,
      );
    }

    return _navStartPlace ??
        PlaceResult(
          name: '起点',
          address: _formatLatLng(_beijingCenter),
          location: _beijingCenter,
        );
  }

  List<_NavStopItem> _buildNavStopItems() {
    final items = <_NavStopItem>[
      _NavStopItem(
        place: _resolvedNavStartPlace(),
        fromMyLocation: _navStartIsMyLocation,
      ),
      ..._navWaypoints.map((wp) => _NavStopItem(place: wp)),
    ];

    if (_navEndPlace != null) {
      items.add(_NavStopItem(place: _navEndPlace!));
    }

    return items;
  }

  void _reverseNavStops() {
    final originalItems = _buildNavStopItems();
    if (originalItems.length < 2) return;

    setState(() {
      _loadedSavedRouteId = null;
      _currentRoute = null;
      _loadedSavedPlanId = null;
      final items = originalItems.reversed.toList();
      final hasEnd = _navEndPlace != null && items.length >= 2;
      final first = items.first;

      _navStartIsMyLocation = first.fromMyLocation;
      _navStartPlace = first.fromMyLocation ? null : first.place;

      if (hasEnd) {
        _navEndPlace = items.last.place;
      }

      final middle = hasEnd
          ? items.sublist(1, items.length - 1)
          : items.sublist(1);
      _navWaypoints
        ..clear()
        ..addAll(middle.map((e) => e.place));
    });
  }

  void _reorderNavStops(int oldIndex, int newIndex) {
    final items = _buildNavStopItems();
    if (items.length < 2) return;

    setState(() {
      _loadedSavedRouteId = null;
      _currentRoute = null;
      _loadedSavedPlanId = null;
      if (newIndex > oldIndex) newIndex -= 1;
      final moved = items.removeAt(oldIndex);
      items.insert(newIndex, moved);

      final hasEnd = _navEndPlace != null && items.length >= 2;
      final first = items.first;

      _navStartIsMyLocation = first.fromMyLocation;
      _navStartPlace = first.fromMyLocation ? null : first.place;

      if (hasEnd) {
        _navEndPlace = items.last.place;
      }

      final middle = hasEnd
          ? items.sublist(1, items.length - 1)
          : items.sublist(1);
      _navWaypoints
        ..clear()
        ..addAll(middle.map((e) => e.place));
    });
  }

  String _stopLabel(int index, int total) {
    final hasEnd = _navEndPlace != null;
    if (index == 0) return '起点';
    if (hasEnd && index == total - 1) return '终点';
    return '途径点';
  }

  Color _stopColor(int index, int total) {
    final hasEnd = _navEndPlace != null;
    if (index == 0) return Colors.green[700]!;
    if (hasEnd && index == total - 1) return const Color(0xFFBA1A1A);
    return _secondary;
  }

  IconData _stopIcon(int index, int total) {
    final hasEnd = _navEndPlace != null;
    if (index == 0) return Icons.my_location_rounded;
    if (hasEnd && index == total - 1) return Icons.location_on_rounded;
    return Icons.more_horiz_rounded;
  }

  int _routeHazardCount(NavigationRoute route) {
    return route.cameraIndicesOnRoute.length + route.riskPointIdsOnRoute.length;
  }

  NavigationRoute _mergeRoutes(
    List<NavigationRoute> segments,
    bool avoidCameras,
  ) {
    final mergedPoints = <LatLng>[];
    final mergedCameraIndices = <int>{};
    final mergedRiskPointIds = <String>{};
    final mergedSteps = <RouteStep>[];
    double distance = 0;
    int duration = 0;
    int currentPointOffset = 0;

    for (var i = 0; i < segments.length; i++) {
      final route = segments[i];
      if (i == 0) {
        mergedPoints.addAll(route.polylinePoints);
        if (route.steps != null) {
          mergedSteps.addAll(route.steps!);
        }
        currentPointOffset = mergedPoints.length - 1;
      } else {
        mergedPoints.addAll(route.polylinePoints.skip(1));
        if (route.steps != null) {
          final offsetSteps = route.steps!
              .map(
                (s) => RouteStep(
                  instruction: s.instruction,
                  distance: s.distance,
                  duration: s.duration,
                  polylineIdxStart: s.polylineIdxStart + currentPointOffset,
                  polylineIdxEnd: s.polylineIdxEnd + currentPointOffset,
                  action: s.action,
                  accessorialAction: s.accessorialAction,
                  direction: s.direction,
                ),
              )
              .toList();
          mergedSteps.addAll(offsetSteps);
        }
        currentPointOffset = mergedPoints.length - 1;
      }
      mergedCameraIndices.addAll(route.cameraIndicesOnRoute);
      mergedRiskPointIds.addAll(route.riskPointIdsOnRoute);
      distance += route.distance;
      duration += route.duration;
    }

    return NavigationRoute(
      id: 'merged-${DateTime.now().millisecondsSinceEpoch}',
      startPoint: segments.first.startPoint,
      endPoint: segments.last.endPoint,
      polylinePoints: mergedPoints,
      distance: distance,
      duration: duration,
      routeType: avoidCameras ? 'avoid_cameras' : 'normal',
      cameraIndicesOnRoute: mergedCameraIndices.toList()..sort(),
      riskPointIdsOnRoute: mergedRiskPointIds.toList()..sort(),
      steps: mergedSteps.isNotEmpty ? mergedSteps : null,
      createdAt: DateTime.now(),
    );
  }

  OverlayEntry? _toastEntry;
  Timer? _toastTimer;

  void _showToast(String message) {
    if (!mounted) return;

    _toastEntry?.remove();
    _toastTimer?.cancel();

    final topInset = MediaQuery.of(context).padding.top;

    _toastEntry = OverlayEntry(
      builder: (context) => Positioned(
        top: topInset + 16.0,
        left: 24.0,
        right: 24.0,
        child: SafeArea(
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 16.0,
                vertical: 12.0,
              ),
              decoration: BoxDecoration(
                color: const Color(0xFF323232),
                borderRadius: BorderRadius.circular(12.0),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 4,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: Text(
                message,
                style: const TextStyle(color: Colors.white, fontSize: 14.0),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      ),
    );

    Overlay.of(context).insert(_toastEntry!);

    _toastTimer = Timer(const Duration(milliseconds: 1500), () {
      if (_toastEntry != null && mounted) {
        _toastEntry!.remove();
        _toastEntry = null;
      }
    });
  }

  Future<bool> _loadCameras({
    bool forceRefresh = false,
    bool showLoading = true,
    bool preferRemote = false,
  }) async {
    if (showLoading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final response = await _apiService.getCameras(
        forceRefresh: forceRefresh,
        preferRemote: preferRemote,
      );
      if (!mounted) return true;
      setState(() {
        _cameras = response.cameras;
        _updatedAt = response.updatedAt;
        if (showLoading) {
          _loading = false;
        }
      });
      unawaited(_checkMonitoredAreaChanges());
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _error = '加载摄像头数据失败: $e';
        if (showLoading) {
          _loading = false;
        }
      });
      return false;
    }
  }

  Future<void> _refreshCamerasManually() async {
    if (_updatingCameras) return;
    setState(() => _updatingCameras = true);
    final ok = await _loadCameras(forceRefresh: true, showLoading: false);
    if (mounted) {
      setState(() => _updatingCameras = false);
      _showToast(ok ? '摄像头数据已更新' : '手动更新失败');
    }
  }

  Future<void> _loadWayPoints() async {
    try {
      final waypoints = await _apiService.getWayPoints();
      setState(() {
        _wayPoints = waypoints;
      });
    } catch (e) {
      print('加载标记点失败: $e');
    }
  }

  Future<void> _loadDismissedCameras() async {
    try {
      final list = await _apiService.getDismissedCameras();
      setState(() {
        _cameraMarksByCoord.clear();
        for (final c in list) {
          _cameraMarksByCoord[_cameraCoordKey(c.lat, c.lng)] = c;
        }
      });
    } catch (e) {
      print('加载废弃摄像头失败: $e');
    }
  }

  Future<void> _loadRiskPoints() async {
    try {
      final riskPoints = await _apiService.getRiskPoints();
      if (!mounted) return;
      setState(() {
        _riskPoints = riskPoints;
        _riskPointCoordKeys = riskPoints
            .map(
              (p) => _cameraCoordKey(
                p.location.latitude,
                p.location.longitude,
              ),
            )
            .toSet();
      });
    } catch (e) {
      print('加载风险点失败: $e');
    }
  }

  Future<void> _loadMonitoredAreas() async {
    try {
      final areas = await _monitoredAreaService.getAreas();
      final unread = await _monitoredAreaService.getUnreadSummaries();
      final dismissed = await _monitoredAreaService.getDismissedAlertIds();
      final showOnMap = await _monitoredAreaService.isShowAreasOnMap();
      if (!mounted) return;
      setState(() {
        _monitoredAreas = areas;
        _unreadAreaChangeSummaries = unread;
        _dismissedAreaAlertIds = dismissed;
        _showMonitoredAreasOnMap = showOnMap;
      });
    } catch (e) {
      print('加载监控区域失败: $e');
    }
  }

  Future<void> _checkMonitoredAreaChanges() async {
    if (_cameras.isEmpty) return;
    try {
      await _monitoredAreaService.checkChanges(_cameras);
      final unread = await _monitoredAreaService.getUnreadSummaries();
      final areas = await _monitoredAreaService.getAreas();
      if (!mounted) return;
      setState(() {
        _monitoredAreas = areas;
        _unreadAreaChangeSummaries = unread;
      });
    } catch (e) {
      print('检查监控区域变动失败: $e');
    }
  }

  void _startAreaSelection({MonitoredArea? editArea}) {
    LatLng center;
    if (editArea != null && editArea.shapeType == AreaShapeType.circle) {
      center = LatLng(editArea.centerLat!, editArea.centerLng!);
      _selectionRadiusMeters = editArea.radiusMeters ?? 3000;
      _selectionShapeType = AreaShapeType.circle;
      _areaNameController.text = editArea.name;
    } else if (editArea != null && editArea.shapeType == AreaShapeType.rectangle) {
      _selectionShapeType = AreaShapeType.rectangle;
      _selectionRectSW = LatLng(editArea.southWestLat!, editArea.southWestLng!);
      _selectionRectNE = LatLng(editArea.northEastLat!, editArea.northEastLng!);
      center = LatLng(
        (editArea.southWestLat! + editArea.northEastLat!) / 2,
        (editArea.southWestLng! + editArea.northEastLng!) / 2,
      );
      _areaNameController.text = editArea.name;
    } else {
      center = _userPosition ?? _mapController.camera.center;
      _selectionRadiusMeters = 3000;
      _selectionShapeType = AreaShapeType.circle;
      _selectionRectSW = LatLng(center.latitude - 0.015, center.longitude - 0.02);
      _selectionRectNE = LatLng(center.latitude + 0.015, center.longitude + 0.02);
      _areaNameController.text = '监控区域 ${_monitoredAreas.length + 1}';
    }

    _selectionCenter = center;
    setState(() {
      _isSelectingMonitoredArea = true;
    });

    _mapController.move(center, 12.5);
  }

  void _cancelAreaSelection() {
    setState(() {
      _isSelectingMonitoredArea = false;
    });
  }

  void _handleSelectionMapTap(LatLng point) {
    if (_selectionShapeType == AreaShapeType.circle) {
      setState(() {
        _selectionCenter = point;
      });
    } else {
      if (_selectionRectSW == null || _selectionRectNE == null) {
        _selectionRectSW = LatLng(point.latitude - 0.015, point.longitude - 0.02);
        _selectionRectNE = LatLng(point.latitude + 0.015, point.longitude + 0.02);
      } else {
        final latSpan = (_selectionRectNE!.latitude - _selectionRectSW!.latitude) / 2;
        final lngSpan = (_selectionRectNE!.longitude - _selectionRectSW!.longitude) / 2;
        _selectionRectSW = LatLng(point.latitude - latSpan, point.longitude - lngSpan);
        _selectionRectNE = LatLng(point.latitude + latSpan, point.longitude + lngSpan);
      }
      setState(() {});
    }
  }

  int _countCamerasInCurrentSelection() {
    if (_selectionShapeType == AreaShapeType.circle) {
      return _cameras.where((c) {
        final d = _distance(_selectionCenter, LatLng(c.lat, c.lng));
        return d <= _selectionRadiusMeters;
      }).length;
    } else {
      if (_selectionRectSW == null || _selectionRectNE == null) return 0;
      final minLat = math.min(_selectionRectSW!.latitude, _selectionRectNE!.latitude);
      final maxLat = math.max(_selectionRectSW!.latitude, _selectionRectNE!.latitude);
      final minLng = math.min(_selectionRectSW!.longitude, _selectionRectNE!.longitude);
      final maxLng = math.max(_selectionRectSW!.longitude, _selectionRectNE!.longitude);
      return _cameras.where((c) =>
          c.lat >= minLat && c.lat <= maxLat && c.lng >= minLng && c.lng <= maxLng).length;
    }
  }

  Future<void> _saveCurrentSelectedArea() async {
    final name = _areaNameController.text.trim().isEmpty
        ? '监控区域 ${_monitoredAreas.length + 1}'
        : _areaNameController.text.trim();

    MonitoredArea area;
    if (_selectionShapeType == AreaShapeType.circle) {
      area = MonitoredArea.circle(
        id: const Uuid().v4(),
        name: name,
        centerLat: _selectionCenter.latitude,
        centerLng: _selectionCenter.longitude,
        radiusMeters: _selectionRadiusMeters,
      );
    } else {
      final minLat = math.min(_selectionRectSW!.latitude, _selectionRectNE!.latitude);
      final maxLat = math.max(_selectionRectSW!.latitude, _selectionRectNE!.latitude);
      final minLng = math.min(_selectionRectSW!.longitude, _selectionRectNE!.longitude);
      final maxLng = math.max(_selectionRectSW!.longitude, _selectionRectNE!.longitude);
      area = MonitoredArea.rectangle(
        id: const Uuid().v4(),
        name: name,
        southWestLat: minLat,
        southWestLng: minLng,
        northEastLat: maxLat,
        northEastLng: maxLng,
      );
    }

    await _monitoredAreaService.saveArea(area, initialCameras: _cameras);
    final updated = await _monitoredAreaService.getAreas();
    if (!mounted) return;
    setState(() {
      _monitoredAreas = updated;
      _isSelectingMonitoredArea = false;
    });
    _showToast('监控区域【$name】已保存并开启变动监控');
  }

  void _openAreaManagement() {
    MonitoredAreaManagementSheet.show(
      context: context,
      areas: _monitoredAreas,
      onAddNewArea: () => _startAreaSelection(),
      onLocateArea: (area) => _locateMonitoredArea(area),
      onSimulateTest: (areaId) => _simulateTestChange(areaId),
      onRefresh: () async => await _loadMonitoredAreas(),
      onShowOnMapChanged: (show) {
        if (!mounted) return;
        _areaOverlayPeekTimer?.cancel();
        setState(() {
          _showMonitoredAreasOnMap = show;
          if (!show) _peekMonitoredAreaId = null;
        });
      },
    );
  }

  bool _shouldDrawMonitoredArea(MonitoredArea area) {
    if (!area.enabled) return false;
    return _showMonitoredAreasOnMap || area.id == _peekMonitoredAreaId;
  }

  Future<void> _toggleMonitoredAreasOnMap() async {
    final next = !_showMonitoredAreasOnMap;
    await _monitoredAreaService.setShowAreasOnMap(next);
    if (!mounted) return;
    _areaOverlayPeekTimer?.cancel();
    setState(() {
      _showMonitoredAreasOnMap = next;
      _peekMonitoredAreaId = null;
    });
    _showToast(next ? '已在地图上显示监控区域' : '已隐藏区域范围，变动提醒仍会继续');
  }

  void _openAreaChangesSummary() {
    if (_unreadAreaChangeSummaries.isEmpty) {
      _openAreaManagement();
      return;
    }
    AreaChangesSummarySheet.show(
      context: context,
      summaries: _unreadAreaChangeSummaries,
      onDismissAll: () async {
        await _monitoredAreaService.markAllSummariesAsRead();
        if (mounted) {
          setState(() {
            _unreadAreaChangeSummaries = [];
            _dismissedAreaAlertIds = {};
          });
          _showToast('已将所有变动标记为已读');
        }
      },
      onLocateCamera: (lat, lng, name, type) {
        _locateMonitoredCamera(lat, lng, name, type);
      },
      onSimulateTest: (areaId) async {
        await _simulateTestChange(areaId);
      },
    );
  }

  void _locateMonitoredArea(MonitoredArea area) {
    if (area.shapeType == AreaShapeType.circle) {
      final center = LatLng(area.centerLat!, area.centerLng!);
      double zoom = 13.0;
      if (area.radiusMeters != null) {
        if (area.radiusMeters! > 10000) zoom = 10.5;
        else if (area.radiusMeters! > 5000) zoom = 11.5;
        else if (area.radiusMeters! > 2000) zoom = 12.8;
        else zoom = 14.0;
      }
      _mapController.move(center, zoom);
    } else {
      final center = LatLng(
        (area.southWestLat! + area.northEastLat!) / 2,
        (area.southWestLng! + area.northEastLng!) / 2,
      );
      _mapController.move(center, 12.5);
    }
    if (!_showMonitoredAreasOnMap) {
      _areaOverlayPeekTimer?.cancel();
      setState(() => _peekMonitoredAreaId = area.id);
      _areaOverlayPeekTimer = Timer(const Duration(seconds: 8), () {
        if (!mounted) return;
        setState(() => _peekMonitoredAreaId = null);
      });
      _showToast('已定位至【${area.name}】，范围暂时显示 8 秒');
      return;
    }
    _showToast('已定位至监控区域【${area.name}】');
  }

  void _locateMonitoredCamera(
    double lat,
    double lng,
    String name,
    CameraChangeType type,
  ) {
    final pos = LatLng(lat, lng);
    _highlightTimer?.cancel();
    setState(() {
      _highlightedCameraLocation = pos;
      _highlightedCameraName = name;
      _highlightedCameraType = type;
    });

    _mapController.move(pos, 15.5);

    _highlightTimer = Timer(const Duration(seconds: 12), () {
      if (mounted) {
        setState(() {
          _highlightedCameraLocation = null;
          _highlightedCameraName = null;
          _highlightedCameraType = null;
        });
      }
    });

    String typeLabel = '探头';
    switch (type) {
      case CameraChangeType.added: typeLabel = '新增探头'; break;
      case CameraChangeType.removed: typeLabel = '已下线探头'; break;
      case CameraChangeType.typeChanged: typeLabel = '规则调整探头'; break;
      case CameraChangeType.infoChanged: typeLabel = '信息更新探头'; break;
    }
    _showToast('正在查看 $typeLabel: $name');
  }

  Future<void> _simulateTestChange(String areaId) async {
    final summary = await _monitoredAreaService.simulateTestChanges(areaId, _cameras);
    if (summary != null) {
      await _loadMonitoredAreas();
      if (mounted) {
        _showToast('已向【${summary.areaName}】注入模拟变动数据，汇总提醒已生成！');
        _openAreaChangesSummary();
      }
    }
  }

  List<AreaChangeSummary> get _pendingAreaAlerts => _unreadAreaChangeSummaries
      .map((summary) => AreaChangeSummary(
            areaId: summary.areaId,
            areaName: summary.areaName,
            detectedAt: summary.detectedAt,
            records: summary.records
                .where((record) => !_dismissedAreaAlertIds.contains(record.id))
                .toList(),
          ))
      .where((summary) => summary.records.isNotEmpty)
      .toList();

  Widget _buildMonitoredAreaAlertBanner() {
    final pending = _pendingAreaAlerts;
    if (pending.isEmpty) {
      return const SizedBox.shrink();
    }
    final first = pending.first;
    final totalChanges = pending.fold<int>(
      0,
      (sum, s) => sum + s.totalChanges,
    );

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF7ED),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFFDBA74), width: 1.2),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1F7C2D12),
            blurRadius: 10,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: const BoxDecoration(
              color: Color(0xFFFFEDD5),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.radar_rounded,
              color: Color(0xFFEA580C),
              size: 20,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        '监控区域【${first.areaName}】探头变动',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF9A3412),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEA580C),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '$totalChanges 处更新',
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${first.addedCount > 0 ? "新增 ${first.addedCount} · " : ""}${first.typeChangedCount > 0 ? "规则调整 ${first.typeChangedCount} · " : ""}${first.removedCount > 0 ? "下线 ${first.removedCount}" : "数据更新"}',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFFC2410C),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          FilledButton(
            onPressed: _openAreaChangesSummary,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFEA580C),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              visualDensity: VisualDensity.compact,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('查看汇总', style: TextStyle(fontSize: 12)),
          ),
          IconButton(
            icon: const Icon(Icons.close_rounded, size: 16),
            color: const Color(0xFF9A3412),
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(),
            tooltip: '关闭提醒',
            onPressed: () {
              final ids = pending.expand((s) => s.records).map((r) => r.id).toSet();
              setState(() {
                _dismissedAreaAlertIds.addAll(ids);
              });
              unawaited(_monitoredAreaService.dismissAlerts(ids));
            },
          ),
        ],
      ),
    );
  }

  Widget _buildMonitoredAreaSelectionOverlay() {
    final cameraCount = _countCamerasInCurrentSelection();
    final isCircle = _selectionShapeType == AreaShapeType.circle;

    return Positioned(
      left: 16,
      right: 16,
      bottom: 24,
      child: _buildGlassPanel(
        borderRadius: BorderRadius.circular(20),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.edit_location_alt_rounded,
                  color: Color(0xFF0F766E),
                  size: 22,
                ),
                const SizedBox(width: 8),
                const Text(
                  '选定监控范围',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: cameraCount > 0
                        ? const Color(0xFFDCFCE7)
                        : const Color(0xFFF3F4F6),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: cameraCount > 0
                          ? const Color(0xFF86EFAC)
                          : const Color(0xFFE5E7EB),
                    ),
                  ),
                  child: Text(
                    '包含摄像头: $cameraCount 个',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: cameraCount > 0
                          ? const Color(0xFF166534)
                          : Colors.grey[700],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),

            // 形状切换 Tab
            SegmentedButton<AreaShapeType>(
              segments: const [
                ButtonSegment(
                  value: AreaShapeType.circle,
                  icon: Icon(Icons.circle_outlined, size: 16),
                  label: Text('圆形圈选'),
                ),
                ButtonSegment(
                  value: AreaShapeType.rectangle,
                  icon: Icon(Icons.crop_square_rounded, size: 16),
                  label: Text('矩形框选'),
                ),
              ],
              selected: {_selectionShapeType},
              onSelectionChanged: (val) {
                setState(() {
                  _selectionShapeType = val.first;
                  if (_selectionShapeType == AreaShapeType.rectangle &&
                      (_selectionRectSW == null || _selectionRectNE == null)) {
                    _selectionRectSW = LatLng(
                        _selectionCenter.latitude - 0.015,
                        _selectionCenter.longitude - 0.02);
                    _selectionRectNE = LatLng(
                        _selectionCenter.latitude + 0.015,
                        _selectionCenter.longitude + 0.02);
                  }
                });
              },
            ),

            const SizedBox(height: 10),

            // 圆形半径调节或矩形调节
            if (isCircle) ...[
              Row(
                children: [
                  const Text('范围半径:', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text(
                    _selectionRadiusMeters >= 1000
                        ? '${(_selectionRadiusMeters / 1000).toStringAsFixed(1)} km'
                        : '${_selectionRadiusMeters.toStringAsFixed(0)} m',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF0F766E),
                    ),
                  ),
                  const Spacer(),
                  for (final r in [1000.0, 3000.0, 5000.0, 10000.0]) ...[
                    InkWell(
                      onTap: () => setState(() => _selectionRadiusMeters = r),
                      child: Container(
                        margin: const EdgeInsets.only(left: 4),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: (_selectionRadiusMeters - r).abs() < 100
                              ? const Color(0xFF0F766E)
                              : Colors.grey.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${(r / 1000).toInt()}km',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: (_selectionRadiusMeters - r).abs() < 100
                                ? Colors.white
                                : Colors.black87,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  activeTrackColor: const Color(0xFF0F766E),
                  thumbColor: const Color(0xFF0F766E),
                  overlayShape: SliderComponentShape.noOverlay,
                ),
                child: Slider(
                  value: _selectionRadiusMeters,
                  min: 500,
                  max: 15000,
                  divisions: 29,
                  onChanged: (val) => setState(() => _selectionRadiusMeters = val),
                ),
              ),
              const Text(
                '💡 提示：点击地图任意位置可更换圆心位置',
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ] else ...[
              Row(
                children: [
                  const Text('框选预设:', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  const Spacer(),
                  for (final span in [
                    {'name': '小 (2km)', 'lat': 0.01, 'lng': 0.012},
                    {'name': '中 (4km)', 'lat': 0.02, 'lng': 0.025},
                    {'name': '大 (8km)', 'lat': 0.04, 'lng': 0.05},
                  ]) ...[
                    InkWell(
                      onTap: () {
                        final latDelta = span['lat'] as double;
                        final lngDelta = span['lng'] as double;
                        setState(() {
                          _selectionRectSW = LatLng(
                              _selectionCenter.latitude - latDelta,
                              _selectionCenter.longitude - lngDelta);
                          _selectionRectNE = LatLng(
                              _selectionCenter.latitude + latDelta,
                              _selectionCenter.longitude + lngDelta);
                        });
                      },
                      child: Container(
                        margin: const EdgeInsets.only(left: 6),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE0F2FE),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFBAE6FD)),
                        ),
                        child: Text(
                          span['name'] as String,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0369A1),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                '💡 提示：点击地图任意位置可移动框选中心',
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],

            const SizedBox(height: 10),

            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _areaNameController,
                    decoration: InputDecoration(
                      labelText: '监控区域名称',
                      hintText: '如：家周边、公司常驻区',
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            Row(
              children: [
                OutlinedButton(
                  onPressed: _cancelAreaSelection,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _saveCurrentSelectedArea,
                    icon: const Icon(Icons.check_circle_outline_rounded, size: 18),
                    label: const Text('保存并开启监控'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF0F766E),
                      padding: const EdgeInsets.symmetric(vertical: 11),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHighlightedCameraMarker() {
    Color ringColor;
    String badgeText;
    switch (_highlightedCameraType) {
      case CameraChangeType.added:
        ringColor = const Color(0xFF16A34A);
        badgeText = '新增';
        break;
      case CameraChangeType.removed:
        ringColor = const Color(0xFFDC2626);
        badgeText = '下线';
        break;
      case CameraChangeType.typeChanged:
        ringColor = const Color(0xFFD97706);
        badgeText = '规则变动';
        break;
      case CameraChangeType.infoChanged:
      default:
        ringColor = const Color(0xFF2563EB);
        badgeText = '更新';
        break;
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: ringColor,
            borderRadius: BorderRadius.circular(10),
            boxShadow: const [
              BoxShadow(
                color: Colors.black26,
                blurRadius: 4,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: Text(
            badgeText,
            style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
        ),
        const SizedBox(height: 2),
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
            border: Border.all(color: ringColor, width: 3),
            boxShadow: [
              BoxShadow(
                color: ringColor.withValues(alpha: 0.5),
                blurRadius: 10,
                spreadRadius: 3,
              ),
            ],
          ),
          child: Icon(
            Icons.videocam_rounded,
            color: ringColor,
            size: 20,
          ),
        ),
      ],
    );
  }

  String _cameraCoordKey(double lat, double lng) {
    return '${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}';
  }

  DismissedCamera? _cameraMarkOf(Camera camera) {
    return _cameraMarksByCoord[_cameraCoordKey(camera.lat, camera.lng)];
  }

  Uri? _cameraDetailUri(String href) {
    final trimmed = href.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return Uri.tryParse(trimmed);
    }

    final normalized = trimmed.startsWith('/') ? trimmed : '/$trimmed';
    return Uri.tryParse('https://www.jinjing365.com$normalized');
  }

  Future<void> _openCameraSourcePage(Camera camera) async {
    final uri = _cameraDetailUri(camera.href);
    if (uri == null) {
      _showToast('该摄像头暂无详情链接');
      return;
    }

    final ok = await launchUrl(uri, mode: LaunchMode.platformDefault);
    if (!ok && mounted) {
      _showToast('打开链接失败');
    }
  }

  int _visibleCameraCount() {
    return _cameras.where(_shouldShowCameraMarker).length;
  }

  void _fitRouteToMap(NavigationRoute route) {
    final points = route.polylinePoints;
    if (points.isEmpty) return;

    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds.fromPoints(
          points.length > 1 ? points : [route.startPoint, route.endPoint],
        ),
        padding: const EdgeInsets.all(100),
      ),
    );
  }

  void _fitPlacesToMap(List<PlaceResult> places) {
    final points = places.map((e) => e.location).toList();
    if (points.isEmpty) return;
    if (points.length == 1) {
      _mapController.move(points.first, 15);
      return;
    }

    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds.fromPoints(points),
        padding: const EdgeInsets.all(100),
      ),
    );
  }

  Future<NavigationRoute?> _planRouteIteratively(
    LatLng start,
    LatLng end, {
    String? legLabel,
    List<LatLng>? userWaypoints,
    int? legIndex,
    int? totalLegs,
    List<List<LatLng>>? excludePolylines,
    CancelToken? cancelToken,
  }) async {
    NavigationRoute? bestRoute;
    NavigationRoute? currentRoute;
    double? anchorDistance;

    var i = 0;
    while (mounted && !_stopPlanningRequested) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final elapsed = now - _lastPlanStepRequestAtMs;
      if (elapsed < _minPlanStepIntervalMs) {
        await Future.delayed(
          Duration(milliseconds: _minPlanStepIntervalMs - elapsed),
        );
      }
      _lastPlanStepRequestAtMs = DateTime.now().millisecondsSinceEpoch;

      if (!mounted || _stopPlanningRequested) return bestRoute ?? currentRoute;

      setState(() {
        _planningIteration = i + 1;
        final prefix = legLabel == null ? '' : '$legLabel · ';
        _planningStatus = '$prefix第${i + 1}轮规划中...';
      });

      final step = await _apiService.planRouteStep(
        start: start,
        end: end,
        iteration: i,
        maxIterations: _planStepMaxIterations,
        ignoreOutsideSixthRing: _ignoreOutsideSixthOnAvoid,
        ignoreLowRiskCameras: _ignoreLowRiskOnAvoid,
        bestRoute: bestRoute,
        anchorDistance: anchorDistance,
        waypoints: userWaypoints,
        legIndex: legIndex,
        totalLegs: totalLegs,
        excludePolylines: excludePolylines,
        cancelToken: cancelToken,
      );

      if (step.errorMessage != null) {
        if (mounted) {
          _showToast(step.errorMessage!);
        }
        break;
      }

      if (step.currentRoute == null || step.bestRoute == null) {
        if (mounted) {
          _showToast('单步路线规划返回数据不完整');
        }
        break;
      }

      currentRoute = step.currentRoute!;
      bestRoute = step.bestRoute!;
      anchorDistance = step.anchorDistance ?? anchorDistance;
      final currentRouteValue = currentRoute;
      final bestRouteValue = bestRoute;

      final anchor = anchorDistance ?? bestRouteValue.distance;
      final bool shouldDrawCurrent =
          currentRouteValue.distance <= anchor * 1.20 ||
          _routeHazardCount(currentRouteValue) <
              _routeHazardCount(bestRouteValue);
      final NavigationRoute displayRoute = shouldDrawCurrent
          ? currentRouteValue
          : bestRouteValue;

      if (!mounted) return bestRoute;

      // 每轮先绘制当前轮次路线，让用户看到迭代进度
      setState(() {
        _currentRoute = displayRoute;
        _unavoidableCameraIndices = displayRoute.cameraIndicesOnRoute.toSet();
        _unavoidableRiskPointIds = displayRoute.riskPointIdsOnRoute.toSet();
        final prefix = legLabel == null ? '' : '$legLabel · ';
        _planningStatus =
            '$prefix第${i + 1}轮：当前${_routeHazardCount(currentRouteValue)}个风险，最优${_routeHazardCount(bestRouteValue)}个风险';
      });
      _fitRouteToMap(displayRoute);

      if (step.done) {
        break;
      }

      i += 1;
    }

    if (bestRoute != null && mounted) {
      final bestRouteValue = bestRoute;
      setState(() {
        _currentRoute = bestRouteValue;
        _unavoidableCameraIndices = bestRouteValue.cameraIndicesOnRoute.toSet();
        _unavoidableRiskPointIds = bestRouteValue.riskPointIdsOnRoute.toSet();
        _planningStatus = '规划完成：剩余${_routeHazardCount(bestRouteValue)}个风险';
      });
      _fitRouteToMap(bestRouteValue);
    }

    return bestRoute ?? currentRoute;
  }

  Future<void> _planRoute(LatLng start, LatLng end, bool avoidCameras) async {
    await _planRouteWithStops([start, end], avoidCameras);
  }

  Future<void> _planRouteWithStops(
    List<LatLng> orderedStops,
    bool avoidCameras, {
    List<List<LatLng>>? excludePolylines,
  }) async {
    if (orderedStops.length < 2) return;

    _cancelActivePlanningRequest('开始新的路线规划');
    final planningToken = CancelToken();
    _planningCancelToken = planningToken;

    final userWaypoints = orderedStops.length > 2
        ? orderedStops.sublist(1, orderedStops.length - 1)
        : <LatLng>[];

    final totalLegs = orderedStops.length - 1;

    // 首次规划时清空历史路线；重试时保留
    if (excludePolylines == null) {
      _previousRoutePolylines = [];
    }

    // 规划前优先拉一次远端摄像头快照，降低 cameraIndices 与本地缓存错位的概率。
    await _loadCameras(showLoading: false, preferRemote: true);

    setState(() {
      _isNavigating = true;
      _stopPlanningRequested = false;
      _planningIteration = 0;
      _planningStatus = avoidCameras
          ? (excludePolylines != null ? '再尝试一次...' : '准备路线规划...')
          : null;
      _cruisePath.clear(); // 当开启下一个导航或者规划时，清除历史路线记录
    });

    try {
      final segmentRoutes = <NavigationRoute>[];

      for (var i = 0; i < totalLegs; i++) {
        if (!mounted || _stopPlanningRequested) break;

        final start = orderedStops[i];
        final end = orderedStops[i + 1];
        final legLabel = '路段 ${i + 1}/$totalLegs';

        setState(() {
          _planningIteration = 0;
          _planningStatus = '$legLabel 规划中...';
        });

        if (avoidCameras) {
          final legRoute = await _planRouteIteratively(
            start,
            end,
            legLabel: legLabel,
            userWaypoints: userWaypoints,
            legIndex: i + 1,
            totalLegs: totalLegs,
            excludePolylines: excludePolylines,
            cancelToken: planningToken,
          );
          if (legRoute == null) {
            throw Exception('$legLabel 规划失败');
          }
          segmentRoutes.add(legRoute);
        } else {
          final response = await _apiService.planRoute(
            start: start,
            end: end,
            avoidCameras: false,
            ignoreOutsideSixthRing: false,
            cancelToken: planningToken,
          );
          if (response.route == null) {
            throw Exception(response.errorMessage ?? '$legLabel 规划失败');
          }
          segmentRoutes.add(response.route!);
        }
      }

      if (segmentRoutes.isNotEmpty && mounted) {
        final merged = _mergeRoutes(segmentRoutes, avoidCameras);

        // 将本次规划结果加入历史，供下次重试排除
        if (avoidCameras && merged.polylinePoints.isNotEmpty) {
          _previousRoutePolylines = [
            ..._previousRoutePolylines,
            merged.polylinePoints,
          ];
        }

        setState(() {
          _currentRoute = merged;
          _unavoidableCameraIndices = merged.cameraIndicesOnRoute.toSet();
          _unavoidableRiskPointIds = merged.riskPointIdsOnRoute.toSet();
        });
        _fitRouteToMap(merged);
        if (_stopPlanningRequested) {
          _showToast('已暂停/停止重试');
        } else {
          _apiService.reportEvent('route_plan_result', {
            'success': true,
            'avoid_cameras': avoidCameras,
            'camera_count': merged.cameraIndicesOnRoute.length,
            'distance': merged.distance,
            'duration': merged.duration,
            'is_retry': excludePolylines != null,
          });
          _showRouteResult(merged, avoidCameras);
        }
      }
    } catch (e) {
      _apiService.reportEvent('route_plan_result', {
        'success': false,
        'error': e.toString(),
        'is_retry': excludePolylines != null,
      });
      if (_isRequestCancelled(e)) {
        if (mounted && _stopPlanningRequested) {
          _showToast('已停止当前规划');
        }
      } else if (mounted) {
        _showToast('路线规划异常: $e');
      }
    } finally {
      if (identical(_planningCancelToken, planningToken)) {
        _planningCancelToken = null;
      }
      if (mounted) {
        setState(() {
          _isNavigating = false;
          _stopPlanningRequested = false;
          _planningIteration = 0;
          _planningStatus = null;
        });
      }
    }
  }

  /// 重新规划：如果当前路线未能完全避开摄像头（失败），则尝试屏蔽之前路线再次规划；
  /// 如果当前路线已成功避开，或者从保存路线进入，则清空历史执行全新规划。
  void _handleReplanOrRetry() {
    final stops = _buildNavStopItems();
    if (stops.length < 2) return;

    if (_unavoidableCameraIndices.isEmpty && _unavoidableRiskPointIds.isEmpty) {
      // 成功避开了所有摄像头，或者根本没有需要避开的，这里应当作全新规划
      _previousRoutePolylines.clear();
    }

    _apiService.reportEvent('route_retry_click', {
      'previous_attempt_count': _previousRoutePolylines.length,
    });

    final orderedStops = stops.map((e) => e.place.location).toList();
    _planRouteWithStops(
      orderedStops,
      _avoidCameras,
      excludePolylines: _previousRoutePolylines.isNotEmpty
          ? _previousRoutePolylines
          : null,
    );
  }

  void _retryRouteWithDifferentCorridor() {
    _handleReplanOrRetry();
  }

  /// 路线规划结果弹窗：告知用户绕开了几个摄像头、哪些无法绕开
  void _showRouteResult(NavigationRoute route, bool avoidCameras) {
    final cameraOnRouteCount = route.cameraIndicesOnRoute.length;
    final riskPointOnRouteCount = route.riskPointIdsOnRoute.length;
    final onRouteCount = cameraOnRouteCount + riskPointOnRouteCount;
    final planningFailed = avoidCameras && onRouteCount > 0;
    // 本次规划绕开的摄像头数（与总数对比无意义，与路线直线对比也难算，
    // 直接告诉用户"路线上仍有 N 个"以及"具体是哪些"）
    final unavoidableCameras = route.cameraIndicesOnRoute
        .where((i) => i < _cameras.length)
        .map((i) => _cameras[i])
        .toList();
    final unavoidableRiskPoints = _riskPoints
        .where((point) => route.riskPointIdsOnRoute.contains(point.id))
        .toList();
    final stopItems = _buildNavStopItems();

    _apiService.reportEvent('route_result_sheet_show', {
      'avoid_cameras': avoidCameras,
      'planning_failed': planningFailed,
      'camera_count': onRouteCount,
      'risk_point_count': riskPointOnRouteCount,
      'distance': route.distance,
      'duration': route.duration,
      'waypoint_count': stopItems.length > 2 ? stopItems.length - 2 : 0,
      'previous_attempt_count': _previousRoutePolylines.length,
    });

    var dismissReason = 'tap_outside_or_system';

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 标题行
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: onRouteCount == 0
                          ? Colors.green.withValues(alpha: 0.12)
                          : const Color(0xFFBA1A1A).withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      onRouteCount == 0
                          ? Icons.verified_rounded
                          : Icons.warning_amber_rounded,
                      color: onRouteCount == 0
                          ? Colors.green[700]
                          : const Color(0xFFBA1A1A),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          avoidCameras
                              ? (onRouteCount == 0 ? '已完全绕开所有风险！' : '路线规划完成')
                              : '路线规划完成',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: _onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${(route.distance / 1000).toStringAsFixed(1)} km · '
                          '约 ${(route.duration / 60).round()} 分钟',
                          style: const TextStyle(
                            fontSize: 13,
                            color: _onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),

              // 摄像头和手动风险点绕行结果
              if (avoidCameras) ...[
                if (onRouteCount == 0)
                  _routeResultRow(
                    icon: Icons.check_circle_outline_rounded,
                    iconColor: Colors.green[700]!,
                    text: '路线未命中摄像头或风险点，已完全绕开',
                  )
                else ...[
                  if (cameraOnRouteCount > 0) ...[
                    _routeResultRow(
                      icon: Icons.videocam_off_rounded,
                      iconColor: const Color(0xFFBA1A1A),
                      text: '路线上仍有 $cameraOnRouteCount 个摄像头无法绕开（已标红）',
                    ),
                    const SizedBox(height: 8),
                    ...unavoidableCameras.map(
                      (cam) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          '• ${cam.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ],
                  if (riskPointOnRouteCount > 0) ...[
                    if (cameraOnRouteCount > 0) const SizedBox(height: 8),
                    _routeResultRow(
                      icon: Icons.warning_amber_rounded,
                      iconColor: const Color(0xFFBA1A1A),
                      text: '路线仍命中 $riskPointOnRouteCount 个风险点（已标红）',
                    ),
                    const SizedBox(height: 8),
                    ...unavoidableRiskPoints.map(
                      (point) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          point.type == RiskPointType.risk
                              ? '• ${point.name} · ${point.direction.label}'
                              : '• ${point.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ],
                ],
              ] else
                _routeResultRow(
                  icon: Icons.videocam_rounded,
                  iconColor: _onSurfaceVariant,
                  text:
                      '普通路线，途经 $cameraOnRouteCount 个摄像头、$riskPointOnRouteCount 个风险点',
                ),

              const SizedBox(height: 16),

              // "再尝试一次"按钮：仅在规划失败时显示
              if (planningFailed) ...[
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      dismissReason = 'click_replan_failure_banner';
                      _apiService.reportEvent('route_result_click_replan', {
                        'source': 'failure_banner',
                        'avoid_cameras': avoidCameras,
                        'camera_count': onRouteCount,
                        'distance': route.distance,
                        'duration': route.duration,
                        'previous_attempt_count':
                            _previousRoutePolylines.length,
                      });
                      Navigator.pop(ctx);
                      _retryRouteWithDifferentCorridor();
                    },
                    icon: const Icon(Icons.alt_route_rounded, size: 18),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF1565C0),
                      side: const BorderSide(
                        color: Color(0xFF1565C0),
                        width: 1.2,
                      ),
                      minimumSize: const Size.fromHeight(42),
                    ),
                    label: const Text(
                      '找不到路线？点击重试（添加途径点成功率会变高）',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],

              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        _apiService.reportEvent('route_result_click_save', {
                          'source': 'footer',
                          'avoid_cameras': avoidCameras,
                          'planning_failed': planningFailed,
                          'camera_count': onRouteCount,
                          'distance': route.distance,
                          'duration': route.duration,
                          'previous_attempt_count':
                              _previousRoutePolylines.length,
                        });
                        final rawStops = _buildNavStopItems()
                            .map((e) => e.place)
                            .toList();
                        final resolvedStops = await _resolvePlaceNamesForSave(
                          rawStops,
                        );
                        if (!mounted) return;
                        showDialog(
                          context: context,
                          builder: (context) => SaveRouteDialog(
                            route: route,
                            apiService: _apiService,
                            stops: resolvedStops,
                          ),
                        );
                      },
                      icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(42),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      label: const Text(
                        '保存路线',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        dismissReason = 'click_replan_footer';
                        _apiService.reportEvent('route_result_click_replan', {
                          'source': 'footer',
                          'avoid_cameras': avoidCameras,
                          'camera_count': onRouteCount,
                          'distance': route.distance,
                          'duration': route.duration,
                          'previous_attempt_count':
                              _previousRoutePolylines.length,
                        });
                        Navigator.pop(ctx);
                        _retryRouteWithDifferentCorridor();
                      },
                      icon: const Icon(Icons.alt_route_rounded, size: 16),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _onSurfaceVariant,
                        side: BorderSide(
                          color: _onSurfaceVariant.withValues(alpha: 0.35),
                          width: 1,
                        ),
                        minimumSize: const Size.fromHeight(42),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      label: const Text(
                        '重新规划',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () async {
                        dismissReason = 'click_navigate';
                        _apiService.reportEvent('route_result_click_navigate', {
                          'source': 'footer',
                          'avoid_cameras': avoidCameras,
                          'planning_failed': planningFailed,
                          'camera_count': onRouteCount,
                          'distance': route.distance,
                          'duration': route.duration,
                          'previous_attempt_count':
                              _previousRoutePolylines.length,
                        });
                        Navigator.pop(ctx);
                        await _openActiveNavigation(route);
                      },
                      icon: const Icon(Icons.navigation, size: 16),
                      style: FilledButton.styleFrom(
                        backgroundColor: _primary,
                        foregroundColor: Colors.white,
                        minimumSize: const Size.fromHeight(42),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      label: const Text(
                        '导航',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      _apiService.reportEvent('route_result_sheet_dismiss', {
        'dismiss_reason': dismissReason,
        'avoid_cameras': avoidCameras,
        'planning_failed': planningFailed,
        'camera_count': onRouteCount,
        'distance': route.distance,
        'duration': route.duration,
        'previous_attempt_count': _previousRoutePolylines.length,
      });
    });
  }

  Future<void> _openActiveNavigation(
    NavigationRoute route, {
    List<PlaceResult>? stops,
  }) async {
    if (_cruiseModeEnabled) {
      await _stopCruiseMode(silent: true);
    }
    if (!mounted) return;

    final result = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (ctx) => ActiveNavigationPage(
          stops: stops ?? _buildNavStopItems().map((e) => e.place).toList(),
          route: route,
          apiService: _apiService,
          cameraMarksByCoord: Map<String, DismissedCamera>.from(
            _cameraMarksByCoord,
          ),
          camerasOnRoute: route.cameraIndicesOnRoute
              .where((i) => i < _cameras.length)
              .map((i) => _cameras[i])
              .toList(),
          allCameras: _cameras,
        ),
      ),
    );
    if (result == 'reroute' && mounted) {
      await _startNavigation();
    }
  }

  Widget _routeResultRow({
    required IconData icon,
    required Color iconColor,
    required String text,
  }) {
    return Row(
      children: [
        Icon(icon, size: 18, color: iconColor),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontSize: 14, color: _onSurface),
          ),
        ),
      ],
    );
  }

  void _deleteWayPoint(WayPoint wayPoint) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除标记点'),
        content: Text('确定删除标记点 "${wayPoint.name}" 吗?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      final success = await _apiService.deleteWayPoint(wayPoint.id);
      if (success) {
        await _loadWayPoints();
        if (mounted) {
          _showToast('标记点已删除');
        }
      } else if (mounted) {
        _showToast('删除失败');
      }
    }
  }

  Color _cameraColor(int type) {
    switch (type) {
      case 1:
        return const Color(0xFFBA1A1A);
      case 2:
        return const Color(0xFFB96A00);
      case 4:
        return const Color(0xFF7C7766);
      case 6:
        return const Color(0xFF9E9E9E);
      default:
        return const Color(0xFFBA1A1A);
    }
  }

  /// 最近 7 天新增的摄像头：白底+蓝色边框，同六环内风格但更显眼，试用期加"试"角标
  Widget _buildNewlyAddedMarker(Camera cam) {
    const newColor = Color(0xFF0277BD);
    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: [
        Container(
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.95),
            shape: BoxShape.circle,
            border: Border.all(color: newColor, width: 2.0),
            boxShadow: [
              BoxShadow(
                color: newColor.withValues(alpha: 0.35),
                blurRadius: 8,
                spreadRadius: 1,
              ),
            ],
          ),
          child: const Icon(Icons.videocam_rounded, color: newColor, size: 18),
        ),
        if (cam.isPilot)
          Positioned(
            top: -4,
            right: -4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.orange,
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Text(
                '试',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 8,
                  fontWeight: FontWeight.bold,
                  height: 1,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildUnavoidableCameraMarker(Camera cam) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFBA1A1A),
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2.5),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFBA1A1A).withValues(alpha: 0.55),
            blurRadius: 10,
            spreadRadius: 2,
          ),
        ],
      ),
      child: const Icon(Icons.videocam_rounded, color: Colors.white, size: 18),
    );
  }

  Widget _buildType12MarkedCameraMarker() {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFE8F5E9),
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xFF81C784), width: 1.6),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF81C784).withValues(alpha: 0.28),
            blurRadius: 6,
            spreadRadius: 0.8,
          ),
        ],
      ),
      child: const Icon(
        Icons.videocam_rounded,
        color: Color(0xFF2E7D32),
        size: 16,
      ),
    );
  }

  Future<bool> _promptEditCameraMarkNote({
    required Camera camera,
    required String initialNote,
  }) async {
    final controller = TextEditingController(text: initialNote);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑摄像头备注'),
        content: TextField(
          controller: controller,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: '输入备注（留空表示删除备注）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            style: FilledButton.styleFrom(backgroundColor: _primary),
            child: const Text('保存'),
          ),
        ],
      ),
    );

    controller.dispose();
    if (result == null) {
      return false;
    }

    final ok = await _apiService.updateCameraDismissedNote(
      lat: camera.lat,
      lng: camera.lng,
      note: result.trim(),
    );
    if (ok && mounted) {
      await _loadDismissedCameras();
    }
    return ok;
  }

  void _showCameraInfo(Camera camera) {
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        final mark = _cameraMarkOf(camera);
        final isMarked = mark != null;
        final isDismissed = mark?.type == 6;
        final isType12 = mark?.type == 12;
        final tagText = isDismissed ? '已废弃' : (isType12 ? '低风险可尝试' : '已标记');
        final tagColor = isDismissed ? Colors.grey : const Color(0xFF2E7D32);
        final noteText = mark?.note.trim() ?? '';
        final sourceUri = _cameraDetailUri(camera.href);
        final bottomInset = MediaQuery.of(ctx).padding.bottom;
        return Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset + 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.videocam,
                    color: isMarked ? tagColor : _cameraColor(camera.type),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      camera.name,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: isMarked ? tagColor : null,
                        decoration: isDismissed
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                  ),
                  if (isMarked)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: tagColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        tagText,
                        style: TextStyle(color: tagColor, fontSize: 11),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              _infoRow('类型', camera.typeLabel),
              _infoRow('坐标', '${camera.lng}, ${camera.lat}'),
              _infoRow('更新日期', camera.localDateDisplay),
              if (isMarked) _infoRow('标记类型', '${mark.type}'),
              if (isMarked) _infoRow('备注', noteText.isEmpty ? '-' : noteText),
              const SizedBox(height: 12),
              if (sourceUri != null)
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.open_in_new_rounded),
                    label: const Text('查看进京网原始页面'),
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await _openCameraSourcePage(camera);
                    },
                  ),
                ),
              if (sourceUri != null) const SizedBox(height: 8),
              if (isMarked) ...[
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.restore),
                        label: const Text('取消标记'),
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final ok = await _apiService.unmarkCameraDismissed(
                            lat: camera.lat,
                            lng: camera.lng,
                          );
                          if (ok && mounted) {
                            await _loadDismissedCameras();
                            _showToast('已取消摄像头标记');
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        icon: const Icon(Icons.edit_note_rounded),
                        label: const Text('编辑备注'),
                        style: FilledButton.styleFrom(
                          backgroundColor: _primary,
                        ),
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final ok = await _promptEditCameraMarkNote(
                            camera: camera,
                            initialNote: noteText,
                          );
                          if (ok && mounted) {
                            _showToast('备注已更新');
                          }
                        },
                      ),
                    ),
                  ],
                ),
                if (noteText.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.backspace_outlined),
                      label: const Text('删除备注'),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        final ok = await _apiService.updateCameraDismissedNote(
                          lat: camera.lat,
                          lng: camera.lng,
                          note: '',
                        );
                        if (ok && mounted) {
                          await _loadDismissedCameras();
                          _showToast('备注已删除');
                        }
                      },
                    ),
                  ),
                ],
              ] else ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('标记为废弃'),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.grey.shade600,
                    ),
                    onPressed: () async {
                      Navigator.pop(ctx);
                      final ok = await _apiService.markCameraDismissed(
                        lat: camera.lat,
                        lng: camera.lng,
                        name: camera.name,
                        type: 6,
                      );
                      if (ok && mounted) {
                        await _loadDismissedCameras();
                        _showToast('已标记为废弃，路线规划将自动排除此摄像头');
                      }
                    },
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.warning_amber_rounded, size: 16),
                      label: const Text('标记为风险点'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFBA1A1A),
                        side: const BorderSide(color: Color(0xFFBA1A1A)),
                      ),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _promptSaveRiskPoint(
                          PlaceResult(
                            name: camera.name,
                            address: camera.typeLabel,
                            location: LatLng(camera.lat, camera.lng),
                          ),
                          initialType: RiskPointType.risk,
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.eco_outlined, size: 16),
                      label: const Text('标记为低风险可尝试'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF2E7D32),
                        side: const BorderSide(color: Color(0xFF81C784)),
                      ),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _promptSaveRiskPoint(
                          PlaceResult(
                            name: camera.name,
                            address: camera.typeLabel,
                            location: LatLng(camera.lat, camera.lng),
                          ),
                          initialType: RiskPointType.lowRisk,
                        );
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Future<void> _promptSaveWayPoint(PlaceResult place) async {
    final nameCtrl = TextEditingController(text: place.name);
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('收藏该点'),
        content: TextField(
          controller: nameCtrl,
          decoration: const InputDecoration(labelText: '点位名称'),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final ok = await _apiService.saveWayPoint(
                name: nameCtrl.text.trim().isEmpty
                    ? place.name
                    : nameCtrl.text.trim(),
                location: place.location,
              );
              if (ok) {
                _loadWayPoints();
                if (mounted) {
                  _showToast('点位已收藏');
                }
              } else {
                if (mounted) {
                  _showToast('收藏失败');
                }
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  void _showWayPointInfo(WayPoint wayPoint) {
    final place = PlaceResult(
      name: wayPoint.name,
      location: wayPoint.location,
      address: '收藏点',
    );
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        final bottomInset = MediaQuery.of(ctx).padding.bottom;
        return Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset + 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.bookmark_rounded, color: Colors.amber),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      wayPoint.name,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      '已收藏',
                      style: TextStyle(color: Colors.amber, fontSize: 11),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _infoRow(
                '坐标',
                '${wayPoint.location.longitude.toStringAsFixed(6)}, ${wayPoint.location.latitude.toStringAsFixed(6)}',
              ),
              _infoRow(
                '创建时间',
                wayPoint.createdAt.toLocal().toString().split('.')[0],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _setEndPlaceFromAction(place);
                      },
                      style: FilledButton.styleFrom(
                        backgroundColor: _primary,
                        foregroundColor: Colors.white,
                      ),
                      icon: const Icon(Icons.directions, size: 16),
                      label: const Text('去这里'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _setStartPlaceFromAction(place);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.green.shade700,
                        side: BorderSide(
                          color: Colors.green.shade400,
                          width: 1.2,
                        ),
                      ),
                      icon: const Icon(Icons.navigation, size: 16),
                      label: const Text('从这里出发'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await _addNavWaypointFromPlace(place);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.orange.shade700,
                        side: BorderSide(
                          color: Colors.orange.shade400,
                          width: 1.2,
                        ),
                      ),
                      icon: const Icon(Icons.add_road_rounded, size: 16),
                      label: const Text('作为途径点'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        final ok = await _apiService.deleteWayPoint(wayPoint.id);
                        if (ok) {
                          await _loadWayPoints();
                          if (mounted) {
                            _showToast('标记点已删除');
                          }
                        } else if (mounted) {
                          _showToast('删除失败');
                        }
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red,
                        side: const BorderSide(color: Colors.red),
                      ),
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: const Text('删除标记点'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  String _riskPointTypeLabel(RiskPointType type) {
    switch (type) {
      case RiskPointType.risk:
        return '风险点';
      case RiskPointType.lowRisk:
        return '低风险可尝试';
      case RiskPointType.lowRiskAccessRoad:
        return '低风险可尝试 · 走辅路';
    }
  }

  Color _riskPointColor(RiskPointType type) {
    return type == RiskPointType.risk
        ? const Color(0xFFB96A00)
        : const Color(0xFF2E7D32);
  }

  Widget _buildRiskPointMarker(
    RiskPoint riskPoint, {
    bool isUnavoidable = false,
  }) {
    final isLowRisk = riskPoint.type != RiskPointType.risk;
    final isAccessRoad = riskPoint.type == RiskPointType.lowRiskAccessRoad;
    final color = _riskPointColor(riskPoint.type);
    final displayColor = isUnavoidable ? const Color(0xFFBA1A1A) : color;
    return Container(
      decoration: BoxDecoration(
        // 未命中时用浅橙色区分普通风险；命中后与摄像头统一红底白标。
        color: isUnavoidable
            ? displayColor
            : (isLowRisk ? const Color(0xFFE8F5E9) : const Color(0xFFFFF3E0)),
        shape: BoxShape.circle,
        border: Border.all(
          color: isUnavoidable
              ? Colors.white
              : (isLowRisk ? const Color(0xFF81C784) : color),
          width: isUnavoidable ? 2.5 : (isLowRisk ? 1.6 : 1.6),
        ),
        boxShadow: [
          BoxShadow(
            color: displayColor.withValues(alpha: isUnavoidable ? 0.55 : 0.28),
            blurRadius: isUnavoidable ? 10 : 7,
            spreadRadius: isUnavoidable ? 2 : 1,
          ),
        ],
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (isAccessRoad)
            Text(
              '辅',
              style: TextStyle(
                color: isUnavoidable ? Colors.white : color,
                fontSize: isUnavoidable ? 16 : 12,
                fontWeight: FontWeight.w900,
                height: 1,
              ),
            )
          else if (isLowRisk)
            Icon(
              Icons.videocam_rounded,
              color: isUnavoidable ? Colors.white : color,
              size: isUnavoidable ? 18 : 16,
            )
          else
            Icon(
              Icons.warning_rounded,
              color: isUnavoidable ? Colors.white : color,
              size: isUnavoidable ? 18 : 19,
            ),
        ],
      ),
    );
  }

  Future<void> _promptSaveRiskPoint(
    PlaceResult place, {
    required RiskPointType initialType,
  }) async {
    if (initialType != RiskPointType.risk) {
      final config = await _promptLowRiskConfig(
        initialName: place.name,
        initialNote: '',
      );
      if (config == null) return;
      final ok = await _apiService.saveRiskPoint(
        name: config.name.isEmpty ? place.name : config.name,
        location: place.location,
        type: config.type,
        direction: RiskPointDirection.both,
        note: config.note,
      );
      if (!mounted) return;
      if (ok) {
        await _loadRiskPoints();
        if (mounted) _showToast('风险点已标记');
      } else {
        _showToast('风险点标记失败');
      }
      return;
    }

    final nameCtrl = TextEditingController(text: place.name);
    final noteCtrl = TextEditingController();
    RiskPointDirection selectedDirection = RiskPointDirection.both;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('标记为风险点'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '标记名称'),
                  autofocus: true,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: noteCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 12),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('风险方向'),
                ),
                const SizedBox(height: 6),
                DropdownButtonFormField<RiskPointDirection>(
                  initialValue: selectedDirection,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(horizontal: 12),
                  ),
                  items: RiskPointDirection.values
                      .map(
                        (direction) => DropdownMenuItem(
                          value: direction,
                          child: Text(direction.label),
                        ),
                      )
                      .toList(),
                  onChanged: (direction) {
                    if (direction != null) {
                      setDialogState(() => selectedDirection = direction);
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(backgroundColor: _primary),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    if (result == true) {
      final ok = await _apiService.saveRiskPoint(
        name: nameCtrl.text.trim().isEmpty ? place.name : nameCtrl.text.trim(),
        location: place.location,
        type: RiskPointType.risk,
        direction: selectedDirection,
        note: noteCtrl.text.trim(),
      );
      if (ok) {
        await _loadRiskPoints();
        if (mounted) {
          _showToast('风险点已标记');
        }
      } else if (mounted) {
        _showToast('风险点标记失败');
      }
    }
    nameCtrl.dispose();
    noteCtrl.dispose();
  }

  Future<void> _promptEditRiskPointNote(RiskPoint riskPoint) async {
    final controller = TextEditingController(text: riskPoint.note);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑风险点备注'),
        content: TextField(
          controller: controller,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: '输入备注（留空表示删除备注）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            style: FilledButton.styleFrom(backgroundColor: _primary),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null) return;
    final ok = await _apiService.updateRiskPoint(
      riskPoint.id,
      note: result.trim(),
    );
    if (ok) {
      await _loadRiskPoints();
      if (!mounted) return;
      _showToast(result.trim().isEmpty ? '备注已删除' : '备注已更新');
    }
  }

  Future<void> _promptMakeRiskPointLowRisk(RiskPoint riskPoint) async {
    final config = await _promptLowRiskConfig(
      initialName: riskPoint.name,
      initialNote: riskPoint.note,
    );
    if (config == null) return;
    final ok = await _apiService.updateRiskPoint(
      riskPoint.id,
      name: config.name.isEmpty ? riskPoint.name : config.name,
      note: config.note,
      type: config.type,
    );
    if (ok) {
      await _loadRiskPoints();
      if (!mounted) return;
      _showToast(
        config.type == RiskPointType.lowRiskAccessRoad
            ? '已标记低风险可尝试（走辅路）'
            : '已标记为低风险可尝试',
      );
    }
  }

  Future<({RiskPointType type, String name, String note})?>
  _promptLowRiskConfig({
    required String initialName,
    required String initialNote,
  }) async {
    final nameCtrl = TextEditingController(text: initialName);
    final noteCtrl = TextEditingController(text: initialNote);
    var selectedType = RiskPointType.lowRisk;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('标记为低风险可尝试'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '标记名称'),
                  autofocus: true,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: noteCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 12),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('是否走辅路？'),
                ),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('否'),
                        selected: selectedType == RiskPointType.lowRisk,
                        onSelected: (_) => setDialogState(
                          () => selectedType = RiskPointType.lowRisk,
                        ),
                      ),
                      ChoiceChip(
                        label: const Text('是，走辅路'),
                        selected:
                            selectedType == RiskPointType.lowRiskAccessRoad,
                        onSelected: (_) => setDialogState(
                          () => selectedType = RiskPointType.lowRiskAccessRoad,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(backgroundColor: _primary),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final config = result == true
        ? (
            type: selectedType,
            name: nameCtrl.text.trim(),
            note: noteCtrl.text.trim(),
          )
        : null;
    nameCtrl.dispose();
    noteCtrl.dispose();
    return config;
  }

  void _showRiskPointInfo(RiskPoint riskPoint) {
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        final isRisk = riskPoint.type == RiskPointType.risk;
        final note = riskPoint.note.trim();
        final color = _riskPointColor(riskPoint.type);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            16,
            16,
            16 + MediaQuery.of(ctx).padding.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isRisk
                        ? Icons.warning_rounded
                        : (riskPoint.type == RiskPointType.lowRiskAccessRoad
                            ? Icons.alt_route_rounded
                            : Icons.videocam_rounded),
                    color: color,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      riskPoint.name,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      _riskPointTypeLabel(riskPoint.type),
                      style: TextStyle(color: color, fontSize: 11),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _infoRow('坐标', _formatLatLng(riskPoint.location)),
              if (isRisk) _infoRow('风险方向', riskPoint.direction.label),
              _infoRow('备注', note.isEmpty ? '-' : note),
              _infoRow(
                '创建时间',
                riskPoint.createdAt.toLocal().toString().split('.')[0],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.delete_outline),
                      label: Text(isRisk ? '删除风险点' : '删除标记点'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red,
                      ),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        final ok = await _apiService.deleteRiskPoint(
                          riskPoint.id,
                        );
                        if (ok) {
                          await _loadRiskPoints();
                          if (!mounted) return;
                          _showToast('风险点已删除');
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      icon: const Icon(Icons.edit_note_rounded),
                      label: const Text('编辑备注'),
                      style: FilledButton.styleFrom(backgroundColor: _primary),
                      onPressed: () {
                        Navigator.pop(ctx);
                        _promptEditRiskPointNote(riskPoint);
                      },
                    ),
                  ),
                ],
              ),
              if (isRisk) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.eco_outlined),
                    label: const Text('标记为低风险可尝试'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF81C784),
                    ),
                    onPressed: () {
                      Navigator.pop(ctx);
                      _promptMakeRiskPointLowRisk(riskPoint);
                    },
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: 70,
            child: Text(
              label,
              style: const TextStyle(
                color: _onSurfaceVariant,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: _onSurface,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGlassPanel({
    required Widget child,
    BorderRadius borderRadius = const BorderRadius.all(Radius.circular(24)),
    EdgeInsetsGeometry padding = const EdgeInsets.all(12),
  }) {
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: _surfaceCard.withValues(alpha: 0.97),
            borderRadius: borderRadius,
            border: Border.all(
              color: _surfaceVariant.withValues(alpha: 0.9),
              width: 1.2,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.18),
                blurRadius: 16,
                spreadRadius: 0,
                offset: const Offset(0, 4),
              ),
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 40,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: child,
        ),
      ),
    );
  }

  Widget _buildSearchBar() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: _buildGlassPanel(
            borderRadius: BorderRadius.circular(999),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            child: TextField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              onChanged: (value) {
                _fetchSuggestions(value);
                setState(() {});
              },
              style: const TextStyle(
                color: _onSurface,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.2,
              ),
              decoration: InputDecoration(
                hintText: '今天想去哪里？',
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  color: _primary,
                  size: 22,
                ),
                suffixIcon: _searchController.text.trim() == '我的位置'
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(
                              Icons.my_location_rounded,
                              size: 18,
                            ),
                            color: _primary,
                            onPressed: _refreshMyLocationInInput,
                            tooltip: '刷新定位',
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 18),
                            color: _onSurfaceVariant,
                            onPressed: () {
                              _searchController.clear();
                              setState(() {
                                _showSuggestions = false;
                                _suggestions = [];
                                _selectedPlace = null;
                              });
                              _searchFocusNode.unfocus();
                            },
                          ),
                        ],
                      )
                    : (_showSuggestions || _selectedPlace != null
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 18),
                              color: _onSurfaceVariant,
                              onPressed: () {
                                _searchController.clear();
                                setState(() {
                                  _showSuggestions = false;
                                  _suggestions = [];
                                  _selectedPlace = null;
                                });
                                _searchFocusNode.unfocus();
                              },
                            )
                          : IconButton(
                              onPressed: () {},
                              icon: const Icon(
                                Icons.mic_none_rounded,
                                size: 18,
                              ),
                              color: _onSurfaceVariant.withValues(alpha: 0.5),
                            )),
                border: InputBorder.none,
                focusedBorder: InputBorder.none,
                enabledBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                filled: false,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 2,
                  vertical: 14,
                ),
              ),
            ),
          ),
        ),
        if (_showSuggestions && (_suggestions.isNotEmpty || _isSuggesting))
          _buildSuggestionList(margin: const EdgeInsets.fromLTRB(16, 8, 16, 0)),
      ],
    );
  }

  Widget _buildSavedPanel({bool standalone = false}) {
    final Widget content = _loadingSaved
        ? const Center(
            child: Padding(
              padding: EdgeInsets.all(18),
              child: CircularProgressIndicator(color: _primary),
            ),
          )
        : (_savedError != null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _savedError!,
                      style: const TextStyle(color: Color(0xFFBA1A1A)),
                    ),
                    const SizedBox(height: 8),
                    FilledButton(
                      onPressed: _loadSavedData,
                      style: FilledButton.styleFrom(backgroundColor: _primary),
                      child: const Text('重试加载'),
                    ),
                  ],
                )
              : (_savedRoutes.isEmpty &&
                        _savedRoutePlans.isEmpty &&
                        _wayPoints.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(18),
                          child: Text(
                            '暂无保存内容\n先在导航页点击“保存线路 / 保存点位”',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: _onSurfaceVariant),
                          ),
                        ),
                      )
                    : SingleChildScrollView(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Text(
                                  '已保存',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    color: _onSurface,
                                  ),
                                ),
                                const Spacer(),
                                IconButton(
                                  icon: const Icon(Icons.refresh_rounded),
                                  onPressed: () => _loadSavedData(silent: true),
                                ),
                              ],
                            ),
                            if (_savedRoutes.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              const Text(
                                '线路',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: _onSurfaceVariant,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 6),
                              ..._savedRoutes.map((item) {
                                final stops = _stopsFromSavedRoute(item);
                                final start = stops.first;
                                final end = stops.length >= 2
                                    ? stops.last
                                    : start;
                                final waypoints = stops.length > 2
                                    ? stops
                                          .sublist(1, stops.length - 1)
                                          .map((e) => e.name)
                                          .toList()
                                    : <String>[];
                                final summary = _savedWaypointSummary(
                                  startName: start.name,
                                  endName: end.name,
                                  waypointNames: waypoints,
                                );

                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: _buildNavRow(
                                    icon: Icons.alt_route_rounded,
                                    iconColor: _primary,
                                    label: item.name,
                                    subtitle: summary,
                                    isPlaceholder: false,
                                    onTap: () =>
                                        _applySavedRouteToNavigation(item),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          padding: EdgeInsets.zero,
                                          constraints:
                                              const BoxConstraints.tightFor(
                                                width: 26,
                                                height: 26,
                                              ),
                                          visualDensity: VisualDensity.compact,
                                          splashRadius: 16,
                                          icon: const Icon(
                                            Icons.visibility_outlined,
                                            size: 15,
                                            color: _onSurfaceVariant,
                                          ),
                                          onPressed: () =>
                                              _showSavedRouteDetail(item),
                                        ),
                                        const SizedBox(width: 2),
                                        IconButton(
                                          padding: EdgeInsets.zero,
                                          constraints:
                                              const BoxConstraints.tightFor(
                                                width: 26,
                                                height: 26,
                                              ),
                                          visualDensity: VisualDensity.compact,
                                          splashRadius: 16,
                                          icon: const Icon(
                                            Icons.delete_outline_rounded,
                                            size: 15,
                                            color: Color(0xFFBA1A1A),
                                          ),
                                          onPressed: () =>
                                              _deleteSavedRoute(item),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }),
                            ],
                            if (_savedRoutePlans.isNotEmpty) ...[
                              const SizedBox(height: 8),
                              const Text(
                                '起终点与途径点方案',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: _onSurfaceVariant,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 6),
                              ..._savedRoutePlans.map((item) {
                                final waypointNames = item.waypoints
                                    .map((e) => e.name)
                                    .toList();
                                final summary = _savedWaypointSummary(
                                  startName: item.start.name,
                                  endName: item.end.name,
                                  waypointNames: waypointNames,
                                );

                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: _buildNavRow(
                                    icon: Icons
                                        .playlist_add_check_circle_outlined,
                                    iconColor: _secondary,
                                    label: item.name,
                                    subtitle: summary,
                                    isPlaceholder: false,
                                    onTap: () =>
                                        _applySavedRoutePlanToNavigation(item),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          icon: const Icon(
                                            Icons.visibility_outlined,
                                            size: 16,
                                            color: _onSurfaceVariant,
                                          ),
                                          onPressed: () =>
                                              _showSavedRoutePlanDetail(item),
                                        ),
                                        const SizedBox(width: 8),
                                        IconButton(
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          icon: const Icon(
                                            Icons.delete_outline_rounded,
                                            size: 16,
                                            color: Color(0xFFBA1A1A),
                                          ),
                                          onPressed: () =>
                                              _deleteSavedRoutePlan(item),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }),
                            ],
                            if (_wayPoints.isNotEmpty) ...[
                              const SizedBox(height: 8),
                              const Text(
                                '点位',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: _onSurfaceVariant,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 6),
                              ..._wayPoints.map((item) {
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: _buildNavRow(
                                    icon: Icons.bookmark,
                                    iconColor: Colors.amber,
                                    label: item.name,
                                    subtitle:
                                        '${item.location.latitude.toStringAsFixed(6)}, ${item.location.longitude.toStringAsFixed(6)}',
                                    isPlaceholder: false,
                                    onTap: () {
                                      setState(
                                        () => _activeTab = _BottomTab.explore,
                                      );
                                      _mapController.move(item.location, 16);
                                      _showPlaceActions(
                                        PlaceResult(
                                          name: item.name,
                                          location: item.location,
                                          address: '收藏点',
                                        ),
                                      );
                                    },
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          icon: const Icon(
                                            Icons.delete_outline_rounded,
                                            size: 16,
                                            color: Color(0xFFBA1A1A),
                                          ),
                                          onPressed: () =>
                                              _deleteWayPoint(item),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }),
                            ],
                          ],
                        ),
                      )));

    final panel = Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, standalone ? 8 : 0),
      child: _buildGlassPanel(
        borderRadius: BorderRadius.circular(24),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: standalone
            ? content
            : ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 430),
                child: content,
              ),
      ),
    );

    if (standalone) return panel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [panel],
    );
  }

  Widget _buildRecentPanel({bool standalone = false}) {
    final Widget content = _loadingRecent
        ? const Center(
            child: Padding(
              padding: EdgeInsets.all(18),
              child: CircularProgressIndicator(color: _primary),
            ),
          )
        : (_recentError != null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _recentError!,
                      style: const TextStyle(color: Color(0xFFBA1A1A)),
                    ),
                    const SizedBox(height: 8),
                    FilledButton(
                      onPressed: _loadRecentData,
                      style: FilledButton.styleFrom(backgroundColor: _primary),
                      child: const Text('重试加载'),
                    ),
                  ],
                )
              : (_recentNavigations.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(18),
                          child: Text(
                            '暂无最近记录\n开始导航或应用保存项后会自动记录',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: _onSurfaceVariant),
                          ),
                        ),
                      )
                    : SingleChildScrollView(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Text(
                                  '最近记录',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    color: _onSurface,
                                  ),
                                ),
                                const Spacer(),
                                IconButton(
                                  icon: const Icon(Icons.refresh_rounded),
                                  onPressed: () =>
                                      _loadRecentData(silent: true),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            ..._recentNavigations.map(
                              (item) => Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: _buildNavRow(
                                  icon: Icons.history_rounded,
                                  iconColor: _secondary,
                                  label:
                                      '${item.name} · ${_formatRecentCreatedAt(item.createdAt)}',
                                  isPlaceholder: false,
                                  onTap: () =>
                                      _applyRecentNavigationToNavigation(item),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(),
                                        icon: const Icon(
                                          Icons.visibility_outlined,
                                          size: 16,
                                          color: _onSurfaceVariant,
                                        ),
                                        onPressed: () =>
                                            _showRecentNavigationDetail(item),
                                      ),
                                      const SizedBox(width: 8),
                                      IconButton(
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(),
                                        icon: const Icon(
                                          Icons.delete_outline_rounded,
                                          size: 16,
                                          color: Color(0xFFBA1A1A),
                                        ),
                                        onPressed: () =>
                                            _deleteRecentNavigation(item),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      )));

    final panel = Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, standalone ? 8 : 0),
      child: _buildGlassPanel(
        borderRadius: BorderRadius.circular(24),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: standalone
            ? content
            : ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 430),
                child: content,
              ),
      ),
    );

    if (standalone) return panel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [panel],
    );
  }

  Widget _buildSettingsPanel({bool standalone = false}) {
    final Widget content = SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '设置',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: _onSurface,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '用户标识（16位）',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: _onSurface,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _userTokenController,
            maxLength: 16,
            decoration: InputDecoration(
              hintText: '请输入16位字母、数字或下划线',
              counterText: '',
              errorText: _userTokenInputError,
              suffixIcon: _savingUserToken
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : null,
            ),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _saveUserTokenFromInput(),
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _savingUserToken ? null : _saveUserTokenFromInput,
              icon: const Icon(Icons.verified_user_outlined, size: 18),
              label: const Text('保存并切换用户配置'),
            ),
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: _surface.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _surfaceVariant.withValues(alpha: 0.9)),
            ),
            child: _loadingTokenProfile
                ? const SizedBox(
                    height: 20,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '当前状态: ${_tokenAccessState == 'active' ? '有效' : (_tokenAccessState == 'expired' ? '已过期' : (_tokenAccessState == 'invalid' ? '无效' : '未知'))}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: _onSurface,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '到期时间: $_tokenExpireAtText',
                        style: const TextStyle(
                          fontSize: 12,
                          color: _onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '剩余天数: $_tokenRemainingText',
                        style: const TextStyle(
                          fontSize: 12,
                          color: _onSurfaceVariant,
                        ),
                      ),
                      if (_tokenAccessReason.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          '说明: $_tokenAccessReason',
                          style: const TextStyle(
                            fontSize: 12,
                            color: _onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          const Divider(height: 20),
          Card(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: Colors.grey.withValues(alpha: 0.2)),
            ),
            elevation: 0,
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
              leading: Container(
                padding: const EdgeInsets.all(8),
                decoration: const BoxDecoration(
                  color: Color(0xFFCCFBF1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.fence_rounded,
                  color: Color(0xFF0F766E),
                  size: 22,
                ),
              ),
              title: const Text(
                '区域监控与变动提醒',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              subtitle: Text(
                '已设定 ${_monitoredAreas.length} 个区域 · 支持圈选范围与汇总提醒',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_unreadAreaChangeSummaries.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(right: 6),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${_unreadAreaChangeSummaries.fold<int>(0, (sum, s) => sum + s.totalChanges)} 变动',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  const Icon(Icons.chevron_right_rounded),
                ],
              ),
              onTap: _openAreaManagement,
            ),
          ),
          const Divider(height: 20),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => showContactMeDialog(context),
              icon: const Icon(Icons.contact_mail_outlined, size: 18),
              label: const Text('联系我'),
            ),
          ),
          const Divider(height: 20),
          SwitchListTile.adaptive(
            value: _allowBackgroundOperations,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '允许后台继续运行',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              '默认开启。开启后，应用切到后台不会自动停止路线规划和巡航。',
              style: TextStyle(fontSize: 12),
            ),
            onChanged: (value) {
              setState(() => _allowBackgroundOperations = value);
              unawaited(_saveUserSettings());
            },
          ),
          const Divider(height: 20),
          SwitchListTile.adaptive(
            value: _ignoreOutsideSixthOnAvoid,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '避让导航时忽略六环外摄像头',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              '默认开启。开启后，避让算法不会把六环外摄像头作为避让目标。',
              style: TextStyle(fontSize: 12),
            ),
            onChanged: (value) {
              setState(() => _ignoreOutsideSixthOnAvoid = value);
              unawaited(_saveUserSettings());
            },
          ),
          const Divider(height: 20),
          SwitchListTile.adaptive(
            value: _ignoreLowRiskOnAvoid,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '避让导航时忽略标记为低风险摄像头',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              '默认开启。开启后，避让算法不会把标记为“低风险可尝试”的摄像头作为避让目标。',
              style: TextStyle(fontSize: 12),
            ),
            onChanged: (value) {
              setState(() => _ignoreLowRiskOnAvoid = value);
              unawaited(_saveUserSettings());
            },
          ),
          const Divider(height: 20),
          SwitchListTile.adaptive(
            value: _hideOutsideSixthMarkers,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '地图隐藏六环外摄像头',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text('默认开启。', style: TextStyle(fontSize: 12)),
            onChanged: (value) {
              setState(() => _hideOutsideSixthMarkers = value);
              unawaited(_saveUserSettings());
            },
          ),
          SwitchListTile.adaptive(
            value: _hideInsideFourthMarkers,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '地图隐藏四环内摄像头',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text('默认开启。', style: TextStyle(fontSize: 12)),
            onChanged: (value) {
              setState(() => _hideInsideFourthMarkers = value);
              unawaited(_saveUserSettings());
            },
          ),
          SwitchListTile.adaptive(
            value: _hideInsideFifthMarkers,
            contentPadding: EdgeInsets.zero,
            title: const Text(
              '地图隐藏五环内摄像头',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              '默认关闭。开启后会同时隐藏四环内。',
              style: TextStyle(fontSize: 12),
            ),
            onChanged: (value) {
              setState(() => _hideInsideFifthMarkers = value);
              unawaited(_saveUserSettings());
            },
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _updatingCameras ? null : _refreshCamerasManually,
              style: FilledButton.styleFrom(backgroundColor: _primary),
              icon: _updatingCameras
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.sync_rounded, size: 18),
              label: Text(_updatingCameras ? '刷新中...' : '刷新摄像头显示'),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '当前显示: ${_visibleCameraCount()}/${_cameras.length} · 最后爬取 $_updatedAt',
            style: const TextStyle(
              fontSize: 12,
              color: _onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Divider(height: 24),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: _primaryContainer.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.badge_outlined, color: _primary),
            ),
            title: const Text(
              '进京证助手',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
            subtitle: const Text(
              '状态查询 / 预填信息 / 一键续签',
              style: TextStyle(fontSize: 12),
            ),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const BeijingPassPage()),
            ),
          ),
          const Divider(height: 24),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: _primaryContainer.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.science_outlined, color: _primary),
            ),
            title: const Text(
              '测试工具',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
            subtitle: const Text('音频播放诊断等设备测试', style: TextStyle(fontSize: 12)),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const TestToolsPage()),
            ),
          ),
        ],
      ),
    );

    final panel = Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, standalone ? 8 : 0),
      child: _buildGlassPanel(
        borderRadius: BorderRadius.circular(24),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: standalone
            ? content
            : ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 430),
                child: content,
              ),
      ),
    );

    if (standalone) return panel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [panel],
    );
  }

  Widget _buildNavPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: _buildGlassPanel(
            borderRadius: BorderRadius.circular(28),
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
            child: Column(
              children: [
                Row(
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: _primaryContainer.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      padding: const EdgeInsets.all(6),
                      child: const Icon(
                        Icons.route_rounded,
                        color: _primary,
                        size: 18,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      '路线规划',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 15,
                        color: _onSurface,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const Spacer(),
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: _toggleNavPanelCollapsed,
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          _navPanelCollapsed
                              ? Icons.keyboard_arrow_down_rounded
                              : Icons.keyboard_arrow_up_rounded,
                          size: 20,
                          color: _onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: _exitNavMode,
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(
                          Icons.close_rounded,
                          size: 20,
                          color: _onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_navPanelCollapsed) ...[
                  _buildNavRow(
                    icon: Icons.route_rounded,
                    iconColor: _primary,
                    label: '导航已折叠',
                    subtitle: _navCompactSummary(),
                    isPlaceholder: false,
                    onTap: _toggleNavPanelCollapsed,
                  ),
                  const SizedBox(height: 12),
                ] else ...[
                  if (_navSearchTarget == 'start')
                    _buildNavInputRow(
                      icon: Icons.my_location_rounded,
                      iconColor: Colors.green[700]!,
                      hintText: '搜索起点...',
                    )
                  else if (_navSearchTarget == 'end')
                    _buildNavInputRow(
                      icon: Icons.location_on_rounded,
                      iconColor: const Color(0xFFBA1A1A),
                      hintText: '搜索终点...',
                    )
                  else if (_navSearchTarget == 'waypoint')
                    _buildNavInputRow(
                      icon: Icons.more_horiz_rounded,
                      iconColor: _secondary,
                      hintText: '搜索途径点...',
                    )
                  else ...[
                    Builder(
                      builder: (context) {
                        final stops = _buildNavStopItems();
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: ReorderableListView.builder(
                                shrinkWrap: true,
                                physics: const NeverScrollableScrollPhysics(),
                                buildDefaultDragHandles: false,
                                itemCount: stops.length,
                                onReorder: _reorderNavStops,
                                itemBuilder: (context, index) {
                                  final item = stops[index];
                                  final total = stops.length;
                                  final hasEnd = _navEndPlace != null;
                                  final isStart = index == 0;
                                  final isEnd = hasEnd && index == total - 1;
                                  final isWaypoint = !isStart && !isEnd;

                                  final waypointIndex = index - 1;

                                  return Padding(
                                    key: ValueKey(item.id),
                                    padding: EdgeInsets.only(
                                      bottom: index == total - 1 ? 0 : 8,
                                    ),
                                    child: _buildNavRow(
                                      icon: _stopIcon(index, total),
                                      iconColor: _stopColor(index, total),
                                      label:
                                          '${_stopLabel(index, total)} · ${item.place.name}',
                                      subtitle: item.place.address.isNotEmpty
                                          ? item.place.address
                                          : _formatLatLng(item.place.location),
                                      isPlaceholder: false,
                                      onTap: isStart
                                          ? () {
                                              if (_navStartIsMyLocation) {
                                                unawaited(
                                                  _locateUser(
                                                    forceRefresh: true,
                                                  ),
                                                );
                                              }
                                              setState(
                                                () =>
                                                    _navSearchTarget = 'start',
                                              );
                                              _searchController.clear();
                                              _searchFocusNode.requestFocus();
                                            }
                                          : (isEnd
                                                ? () {
                                                    setState(
                                                      () => _navSearchTarget =
                                                          'end',
                                                    );
                                                    _searchController.clear();
                                                    _searchFocusNode
                                                        .requestFocus();
                                                  }
                                                : null),
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (isWaypoint)
                                            IconButton(
                                              padding: EdgeInsets.zero,
                                              constraints:
                                                  const BoxConstraints(),
                                              icon: const Icon(
                                                Icons.close_rounded,
                                                size: 16,
                                                color: _onSurfaceVariant,
                                              ),
                                              onPressed: () {
                                                if (waypointIndex < 0 ||
                                                    waypointIndex >=
                                                        _navWaypoints.length) {
                                                  return;
                                                }
                                                setState(() {
                                                  _loadedSavedRouteId = null;
                                                  _currentRoute = null;
                                                  _loadedSavedPlanId = null;
                                                  _navWaypoints.removeAt(
                                                    waypointIndex,
                                                  );
                                                });
                                              },
                                            ),
                                          const SizedBox(width: 4),
                                          ReorderableDragStartListener(
                                            index: index,
                                            child: const Padding(
                                              padding: EdgeInsets.symmetric(
                                                horizontal: 2,
                                              ),
                                              child: Icon(
                                                Icons.drag_indicator_rounded,
                                                size: 18,
                                                color: _onSurfaceVariant,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                            if (stops.length >= 2)
                              Padding(
                                padding: const EdgeInsets.only(left: 8),
                                child: IconButton(
                                  icon: const Icon(
                                    Icons.swap_vert_rounded,
                                    size: 24,
                                    color: _secondary,
                                  ),
                                  onPressed: _reverseNavStops,
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                    if (_navEndPlace == null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: _buildNavRow(
                          icon: Icons.location_on_rounded,
                          iconColor: const Color(0xFFBA1A1A),
                          label: '选择终点',
                          subtitle: '可搜索地点或地图点选',
                          isPlaceholder: true,
                          onTap: () {
                            setState(() => _navSearchTarget = 'end');
                            _searchController.clear();
                            _searchFocusNode.requestFocus();
                          },
                        ),
                      ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '拖拽右侧手柄可调整起点 / 途径点 / 终点顺序',
                        style: TextStyle(
                          fontSize: 12,
                          color: _onSurfaceVariant.withValues(alpha: 0.8),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      TextButton.icon(
                        onPressed: _navSearchTarget == null
                            ? () {
                                setState(() => _navSearchTarget = 'waypoint');
                                _searchController.clear();
                                _searchFocusNode.requestFocus();
                              }
                            : null,
                        icon: const Icon(
                          Icons.add_rounded,
                          size: 16,
                          color: _secondary,
                        ),
                        label: const Text(
                          '添加途径点',
                          style: TextStyle(fontSize: 13, color: _secondary),
                        ),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 34),
                        ),
                      ),
                      const Spacer(),
                      const Text(
                        '避开摄像头',
                        style: TextStyle(
                          fontSize: 13,
                          color: _onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Switch(
                        value: _avoidCameras,
                        activeThumbColor: _primary,
                        onChanged: (value) => setState(() {
                          _loadedSavedRouteId = null;
                          _currentRoute = null;
                          _loadedSavedPlanId = null;
                          _avoidCameras = value;
                        }),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (_loadedSavedRouteId == null || _loadedSavedPlanId == null)
                    Row(
                      children: [
                        if (_loadedSavedRouteId == null)
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _currentRoute != null
                                  ? _saveCurrentRoute
                                  : null,
                              icon: const Icon(
                                Icons.bookmark_add_outlined,
                                size: 16,
                              ),
                              label: const Text('保存线路'),
                            ),
                          ),
                        if (_loadedSavedRouteId == null &&
                            _loadedSavedPlanId == null)
                          const SizedBox(width: 8),
                        if (_loadedSavedPlanId == null)
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _navEndPlace != null
                                  ? _saveCurrentRoutePlanPoints
                                  : null,
                              icon: const Icon(
                                Icons.playlist_add_rounded,
                                size: 16,
                              ),
                              label: const Text('保存点位'),
                            ),
                          ),
                      ],
                    ),
                  if (_loadedSavedRouteId != null && _currentRoute != null) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed:
                            (_isNavigating || _redetectingSavedRouteCameras)
                            ? null
                            : _redetectCurrentSavedRouteCameras,
                        icon: _redetectingSavedRouteCameras
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.radar_rounded, size: 16),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _primary,
                          side: const BorderSide(color: _primary, width: 1.2),
                          minimumSize: const Size.fromHeight(40),
                        ),
                        label: Text(
                          _redetectingSavedRouteCameras ? '检测中...' : '重新检测',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
                if (_isNavigating && _planningStatus != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _planningStatus ??
                            (_planningIteration > 0
                                ? '第$_planningIteration轮规划中...'
                                : '规划中...'),
                        style: TextStyle(
                          fontSize: 12,
                          color: _onSurfaceVariant.withValues(alpha: 0.9),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                SizedBox(
                  width: double.infinity,
                  child: _currentRoute != null && !_isNavigating
                      ? Row(
                          children: [
                            Expanded(
                              child: FilledButton(
                                onPressed: () =>
                                    _openActiveNavigation(_currentRoute!),
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFF34C759),
                                  foregroundColor: Colors.white,
                                  minimumSize: const Size.fromHeight(42),
                                ),
                                child: const Text(
                                  '开始导航',
                                  style: TextStyle(fontWeight: FontWeight.w700),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _isNavigating
                                    ? null
                                    : _retryRouteWithDifferentCorridor,
                                icon: const Icon(
                                  Icons.alt_route_rounded,
                                  size: 18,
                                ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _primary,
                                  side: const BorderSide(
                                    color: _primary,
                                    width: 1.2,
                                  ),
                                  minimumSize: const Size.fromHeight(42),
                                ),
                                label: const Text(
                                  '重新规划',
                                  style: TextStyle(fontWeight: FontWeight.w700),
                                ),
                              ),
                            ),
                          ],
                        )
                      : FilledButton(
                          onPressed: _isNavigating
                              ? _requestStopPlanning
                              : (_navEndPlace != null
                                    ? _startNavigation
                                    : null),
                          style: FilledButton.styleFrom(
                            backgroundColor: _isNavigating
                                ? const Color(0xFFBA1A1A)
                                : _primary,
                            disabledBackgroundColor: _surfaceVariant,
                            foregroundColor: Colors.white,
                            minimumSize: const Size.fromHeight(42),
                          ),
                          child: Text(
                            _isNavigating
                                ? (_stopPlanningRequested ? '正在停止...' : '暂停/停止')
                                : '开始规划',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
        if (_navSearchTarget != null &&
            (_suggestions.isNotEmpty || _isSuggesting))
          _buildSuggestionList(margin: const EdgeInsets.fromLTRB(16, 8, 16, 0)),
      ],
    );
  }

  Widget _buildNavInputRow({
    required IconData icon,
    required Color iconColor,
    required String hintText,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: _primary.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _primary.withValues(alpha: 0.35), width: 1.2),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: iconColor),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              autofocus: true,
              onChanged: (value) {
                _fetchSuggestions(value);
                setState(() {});
              },
              style: const TextStyle(
                fontSize: 14,
                color: _onSurface,
                fontWeight: FontWeight.w600,
              ),
              decoration: InputDecoration(
                hintText: hintText,
                hintStyle: TextStyle(
                  color: _onSurfaceVariant.withValues(alpha: 0.55),
                  fontWeight: FontWeight.normal,
                ),
                border: InputBorder.none,
                focusedBorder: InputBorder.none,
                enabledBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
            ),
          ),
          if (_searchController.text.trim() == '我的位置')
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: const Icon(Icons.my_location_rounded, size: 16),
              color: _primary,
              tooltip: '刷新定位',
              onPressed: _refreshMyLocationInInput,
            ),
          if (_searchController.text.trim() == '我的位置') const SizedBox(width: 6),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            icon: const Icon(Icons.close_rounded, size: 16),
            color: _onSurfaceVariant,
            onPressed: () {
              _searchController.clear();
              setState(() {
                _navSearchTarget = null;
                _showSuggestions = false;
                _suggestions = [];
              });
              _searchFocusNode.unfocus();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCruiseVehicleMarker() {
    return Transform.rotate(
      angle: _cruiseHeading * (math.pi / 180),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: Colors.blue.withValues(alpha: 0.3),
              shape: BoxShape.circle,
            ),
          ),
          Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.blue, width: 3),
            ),
          ),
          Positioned(
            top: 0,
            child: Icon(Icons.arrow_upward, size: 16, color: Colors.blue[800]),
          ),
        ],
      ),
    );
  }

  Widget _buildNavRow({
    required IconData icon,
    required Color iconColor,
    required String label,
    String? subtitle,
    required bool isPlaceholder,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: _surface.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.7)),
        ),
        child: Row(
          children: [
            Icon(icon, size: 16, color: iconColor),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      color: isPlaceholder
                          ? _onSurfaceVariant.withValues(alpha: 0.55)
                          : _onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (subtitle != null && subtitle.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11,
                          color: isPlaceholder
                              ? _onSurfaceVariant.withValues(alpha: 0.52)
                              : _onSurfaceVariant.withValues(alpha: 0.82),
                          fontWeight: FontWeight.w500,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
            if (trailing case final action?) action,
          ],
        ),
      ),
    );
  }

  Widget _buildSuggestionList({EdgeInsetsGeometry? margin}) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 270),
      child: Container(
        margin: margin,
        child: _buildGlassPanel(
          borderRadius: BorderRadius.circular(22),
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: _isSuggesting
              ? const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: _primary,
                    ),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: _suggestions.length,
                  separatorBuilder: (context, index) => Divider(
                    height: 1,
                    indent: 18,
                    endIndent: 18,
                    color: _surfaceVariant.withValues(alpha: 0.6),
                  ),
                  itemBuilder: (context, index) {
                    final suggestion = _suggestions[index];
                    final isMyLocation = _isMyLocationSuggestion(suggestion);
                    final isSearchHistory = suggestion.address.startsWith(
                      '🕘 搜索历史',
                    );
                    final isFavorite = suggestion.address.startsWith('⭐ 保存的点位');
                    return ListTile(
                      dense: true,
                      leading: Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: isMyLocation
                              ? const Color(0xFFE8F5E9)
                              : (isSearchHistory
                                    ? const Color(0xFFE8F0FE)
                                    : (isFavorite
                                          ? const Color(0xFFFFF3CD)
                                          : _primaryContainer.withValues(
                                              alpha: 0.7,
                                            ))),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Icon(
                          isMyLocation
                              ? Icons.my_location_rounded
                              : (isSearchHistory
                                    ? Icons.history_rounded
                                    : (isFavorite
                                          ? Icons.bookmark_rounded
                                          : Icons.place_outlined)),
                          size: 16,
                          color: isMyLocation
                              ? const Color(0xFF2E7D32)
                              : (isSearchHistory
                                    ? const Color(0xFF1A73E8)
                                    : (isFavorite
                                          ? const Color(0xFFB96A00)
                                          : _primary)),
                        ),
                      ),
                      title: Text(
                        suggestion.name,
                        style: const TextStyle(
                          fontSize: 14,
                          color: _onSurface,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      subtitle: suggestion.address.isNotEmpty
                          ? Text(
                              suggestion.address,
                              style: const TextStyle(
                                fontSize: 12,
                                color: _onSurfaceVariant,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            )
                          : null,
                      onTap: () => _selectSuggestion(suggestion),
                    );
                  },
                ),
        ),
      ),
    );
  }

  Widget _buildBottomNavigationBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: _buildGlassPanel(
        borderRadius: BorderRadius.circular(32),
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
        child: Row(
          children: [
            _buildBottomTab(
              tab: _BottomTab.explore,
              icon: Icons.explore_rounded,
              label: '探索',
            ),
            _buildBottomTab(
              tab: _BottomTab.plan,
              icon: Icons.route_rounded,
              label: '规划',
            ),
            _buildBottomTab(
              tab: _BottomTab.saved,
              icon: Icons.bookmark_outline_rounded,
              label: '已保存',
            ),
            _buildBottomTab(
              tab: _BottomTab.recent,
              icon: Icons.history_rounded,
              label: '最近',
            ),
            _buildBottomTab(
              tab: _BottomTab.settings,
              icon: Icons.tune_rounded,
              label: '设置',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomTab({
    required _BottomTab tab,
    required IconData icon,
    required String label,
  }) {
    final bool active = _activeTab == tab;
    return Expanded(
      child: GestureDetector(
        onTap: () => _switchTab(tab),
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          decoration: BoxDecoration(
            color: active
                ? _primaryContainer.withValues(alpha: 0.9)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 19,
                color: active
                    ? _primary
                    : _onSurfaceVariant.withValues(alpha: 0.75),
              ),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  letterSpacing: 0.6,
                  fontWeight: FontWeight.w700,
                  color: active
                      ? _primary
                      : _onSurfaceVariant.withValues(alpha: 0.75),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStandaloneTabBody() {
    final Widget panel = switch (_activeTab) {
      _BottomTab.saved => _buildSavedPanel(standalone: true),
      _BottomTab.recent => _buildRecentPanel(standalone: true),
      _BottomTab.settings => _buildSettingsPanel(standalone: true),
      _ => const SizedBox.shrink(),
    };

    return Container(
      color: _surface,
      child: SafeArea(
        bottom: false,
        child: Column(children: [Expanded(child: panel)]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final canShowCruiseButton =
        (_activeTab == _BottomTab.explore && !_navMode) ||
        (_navMode && _currentRoute != null && !_isNavigating);
    final isStandaloneTab =
        _activeTab == _BottomTab.saved ||
        _activeTab == _BottomTab.recent ||
        _activeTab == _BottomTab.settings;

    if (isStandaloneTab) {
      return Scaffold(
        resizeToAvoidBottomInset: true,
        body: _buildStandaloneTabBody(),
        bottomNavigationBar: SafeArea(
          top: false,
          child: _buildBottomNavigationBar(),
        ),
      );
    }

    // 底部安全区高度 + 导航栏估算高度（icon+label+padding ≈ 72，外层 Padding bottom:8）
    final bottomInset = MediaQuery.of(context).padding.bottom;
    final navBarHeight = 72.0 + bottomInset + 8;
    final showAreaVisibilityButton = !_isSelectingMonitoredArea &&
        _monitoredAreas.any((a) => a.enabled);
    final fenceBottom = navBarHeight + (canShowCruiseButton ? 112 : 60);
    final areaVisibilityBottom = fenceBottom + 52;
    final betaBottom =
        (showAreaVisibilityButton ? areaVisibilityBottom : fenceBottom) + 56;
    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          // 地图层
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCenter: _beijingCenter,
              initialZoom: 11,
              minZoom: 5,
              maxZoom: 18,
              onTap: (tapPosition, point) {
                if (_isSelectingMonitoredArea) {
                  _handleSelectionMapTap(point);
                  return;
                }
                Future.delayed(const Duration(milliseconds: 150), () {
                  if (!mounted) return;
                  if (_lastRouteHitTime != null &&
                      DateTime.now()
                              .difference(_lastRouteHitTime!)
                              .inMilliseconds
                              .abs() <
                          500) {
                    // Ignore map tap if a route tap occurred around the same time
                    return;
                  }
                  _showMapPointActions(point);
                });
              },
              onLongPress: (tapPosition, point) {
                _showMapPointActions(point);
              },
            ),
            children: [
              // 高德瓦片图层 (GCJ-02 坐标系，与摄像头坐标一致)
              TileLayer(
                urlTemplate:
                    'https://rt{s}.map.gtimg.com/tile?z={z}&x={x}&y={y}&styleid=1000&scene=0&version=347',
                subdomains: const ['0', '1', '2', '3'],
                tms: true,
                userAgentPackageName: 'com.flowway.app',
                maxZoom: 20,
              ),
              // 监控区域圆形图层
              CircleLayer(
                circles: [
                  ..._monitoredAreas
                      .where((a) =>
                          _shouldDrawMonitoredArea(a) &&
                          a.shapeType == AreaShapeType.circle)
                      .map((a) => CircleMarker(
                            point: LatLng(a.centerLat!, a.centerLng!),
                            radius: a.radiusMeters!,
                            useRadiusInMeter: true,
                            color: const Color(0x180F766E),
                            borderColor: const Color(0xFF0F766E),
                            borderStrokeWidth: 1.5,
                          )),
                  if (_isSelectingMonitoredArea &&
                      _selectionShapeType == AreaShapeType.circle)
                    CircleMarker(
                      point: _selectionCenter,
                      radius: _selectionRadiusMeters,
                      useRadiusInMeter: true,
                      color: const Color(0x3300897B),
                      borderColor: const Color(0xFF00897B),
                      borderStrokeWidth: 2.5,
                    ),
                ],
              ),
              // 监控区域矩形图层
              PolygonLayer(
                polygons: [
                  ..._monitoredAreas
                      .where((a) =>
                          _shouldDrawMonitoredArea(a) &&
                          a.shapeType == AreaShapeType.rectangle)
                      .map((a) {
                    final minLat =
                        math.min(a.southWestLat!, a.northEastLat!);
                    final maxLat =
                        math.max(a.southWestLat!, a.northEastLat!);
                    final minLng =
                        math.min(a.southWestLng!, a.northEastLng!);
                    final maxLng =
                        math.max(a.southWestLng!, a.northEastLng!);
                    return Polygon(
                      points: [
                        LatLng(minLat, minLng),
                        LatLng(minLat, maxLng),
                        LatLng(maxLat, maxLng),
                        LatLng(maxLat, minLng),
                      ],
                      color: const Color(0x180284C7),
                      borderColor: const Color(0xFF0284C7),
                      borderStrokeWidth: 1.5,
                    );
                  }),
                  if (_isSelectingMonitoredArea &&
                      _selectionShapeType == AreaShapeType.rectangle &&
                      _selectionRectSW != null &&
                      _selectionRectNE != null)
                    Polygon(
                      points: [
                        LatLng(_selectionRectSW!.latitude,
                            _selectionRectSW!.longitude),
                        LatLng(_selectionRectSW!.latitude,
                            _selectionRectNE!.longitude),
                        LatLng(_selectionRectNE!.latitude,
                            _selectionRectNE!.longitude),
                        LatLng(_selectionRectNE!.latitude,
                            _selectionRectSW!.longitude),
                      ],
                      color: const Color(0x330284C7),
                      borderColor: const Color(0xFF0284C7),
                      borderStrokeWidth: 2.5,
                    ),
                ],
              ),
              // 路线图层
              if (_currentRoute != null)
                PolylineLayer(
                  hitNotifier: _routeHitNotifier,
                  polylines: [
                    Polyline(
                      points: _currentRoute!.polylinePoints,
                      color: _secondary.withValues(alpha: 0.9),
                      strokeWidth: 4.5,
                      hitValue: _currentRoute,
                    ),
                  ],
                ),
              // 巡航轨迹图层
              if (_cruisePath.length >= 2)
                PolylineLayer(
                  polylines: [
                    Polyline(
                      points: _cruisePath,
                      color: Colors.blueAccent.withValues(alpha: 0.8),
                      strokeWidth: 5.0,
                    ),
                  ],
                ),
              // 路线起点和终点标记
              if (_currentRoute != null)
                MarkerLayer(
                  markers: [
                    Marker(
                      point: _currentRoute!.startPoint,
                      width: 40,
                      height: 40,
                      child: const Icon(
                        Icons.location_on,
                        color: Colors.green,
                        size: 30,
                      ),
                    ),
                    Marker(
                      point: _currentRoute!.endPoint,
                      width: 40,
                      height: 40,
                      child: const Icon(
                        Icons.location_on,
                        color: Colors.red,
                        size: 30,
                      ),
                    ),
                  ],
                ),
              // 摄像头标记层
              MarkerLayer(
                markers: _cameras
                    .asMap()
                    .entries
                    .where(
                      (entry) =>
                          _unavoidableCameraIndices.contains(entry.key) ||
                          _shouldShowCameraMarker(entry.value),
                    )
                    .map((entry) {
                      final idx = entry.key;
                      final cam = entry.value;
                      final isUnavoidable = _unavoidableCameraIndices.contains(
                        idx,
                      );
                      final mark = _cameraMarkOf(cam);
                      final isDismissed = mark?.type == 6;
                      final isType12 = mark?.type == 12;
                      return Marker(
                        point: LatLng(cam.lat, cam.lng),
                        width: isUnavoidable
                            ? 38
                            : (cam.isNewlyAdded ? 36 : 30),
                        height: isUnavoidable
                            ? 38
                            : (cam.isNewlyAdded ? 36 : 30),
                        child: GestureDetector(
                          onTap: () => _showCameraInfo(cam),
                          child: isDismissed
                              ? Opacity(
                                  opacity: 0.55,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: Colors.white.withValues(
                                        alpha: 0.92,
                                      ),
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: const Color(0xFF7C7766),
                                        width: 1.3,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                            alpha: 0.08,
                                          ),
                                          blurRadius: 4,
                                        ),
                                      ],
                                    ),
                                    child: const Icon(
                                      Icons.videocam_off_rounded,
                                      color: Color(0xFF7C7766),
                                      size: 16,
                                    ),
                                  ),
                                )
                              : isType12
                              ? _buildType12MarkedCameraMarker()
                              : isUnavoidable
                              ? _buildUnavoidableCameraMarker(cam)
                              : cam.isNewlyAdded
                              ? _buildNewlyAddedMarker(cam)
                              : Container(
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: _cameraColor(cam.type),
                                      width: 1.3,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withValues(
                                          alpha: 0.12,
                                        ),
                                        blurRadius: 8,
                                      ),
                                    ],
                                  ),
                                  child: Icon(
                                    Icons.videocam_rounded,
                                    color: _cameraColor(cam.type),
                                    size: 16,
                                  ),
                                ),
                        ),
                      );
                    })
                    .toList(),
              ),
              // 用户标记点层
              MarkerLayer(
                markers: _wayPoints.map((wayPoint) {
                  return Marker(
                    point: wayPoint.location,
                    width: 32,
                    height: 32,
                    child: GestureDetector(
                      onTap: () => _showWayPointInfo(wayPoint),
                      child: Container(
                        decoration: BoxDecoration(
                          color: _secondary,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2),
                        ),
                        child: const Icon(
                          Icons.bookmark_rounded,
                          color: Colors.white,
                          size: 18,
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
              // 用户标记的风险点层
              MarkerLayer(
                markers: _riskPoints.map((riskPoint) {
                  final isUnavoidable = _unavoidableRiskPointIds.contains(
                    riskPoint.id,
                  );
                  final markerSize = isUnavoidable ? 42.0 : 30.0;
                  return Marker(
                    point: riskPoint.location,
                    width: markerSize,
                    height: markerSize,
                    child: GestureDetector(
                      onTap: () => _showRiskPointInfo(riskPoint),
                      child: _buildRiskPointMarker(
                        riskPoint,
                        isUnavoidable: isUnavoidable,
                      ),
                    ),
                  );
                }).toList(),
              ),
              // 导航模式地点标记
              if (_navMode)
                MarkerLayer(
                  markers: [
                    if (_navEndPlace != null)
                      Marker(
                        point: _navEndPlace!.location,
                        width: 48,
                        height: 48,
                        child: const JinjingMarker(size: 48),
                      ),
                    ..._navWaypoints.map(
                      (wp) => Marker(
                        point: wp.location,
                        width: 40,
                        height: 40,
                        child: const JinjingMarker(size: 40),
                      ),
                    ),
                    if (!_navStartIsMyLocation && _navStartPlace != null)
                      Marker(
                        point: _navStartPlace!.location,
                        width: 40,
                        height: 40,
                        child: const JinjingMarker(size: 40),
                      ),
                  ],
                ),
              // 搜索选中地点标记（仅非导航模式）
              if (_selectedPlace != null && !_navMode)
                MarkerLayer(
                  markers: [
                    Marker(
                      point: _selectedPlace!.location,
                      width: 48,
                      height: 48,
                      child: GestureDetector(
                        onTap: () => _showPlaceActions(_selectedPlace!),
                        child: const JinjingMarker(size: 48),
                      ),
                    ),
                  ],
                ),
              // 用户定位标记（置顶，避免被导航标记遮挡）
              if (_userPosition != null)
                MarkerLayer(
                  markers: [
                    Marker(
                      point: _userPosition!,
                      width: 48,
                      height: 48,
                      child: _cruiseModeEnabled
                          ? _buildCruiseVehicleMarker()
                          : const JinjingMarker(size: 48),
                    ),
                  ],
                ),
              // 监控区域名称标牌与变动高亮标记层
              MarkerLayer(
                markers: [
                  if (!_isSelectingMonitoredArea)
                    ..._monitoredAreas.where(_shouldDrawMonitoredArea).map((a) {
                      final center = a.shapeType == AreaShapeType.circle
                          ? LatLng(a.centerLat!, a.centerLng!)
                          : LatLng(
                              (a.southWestLat! + a.northEastLat!) / 2,
                              (a.southWestLng! + a.northEastLng!) / 2,
                            );
                      return Marker(
                        point: center,
                        width: 140,
                        height: 32,
                        child: GestureDetector(
                          onTap: () => _openAreaManagement(),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.92),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: a.shapeType == AreaShapeType.circle
                                    ? const Color(0xFF0F766E)
                                    : const Color(0xFF0284C7),
                                width: 1.2,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black12,
                                  blurRadius: 4,
                                  offset: Offset(0, 1),
                                ),
                              ],
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.fence_rounded,
                                  size: 13,
                                  color: a.shapeType == AreaShapeType.circle
                                      ? const Color(0xFF0F766E)
                                      : const Color(0xFF0284C7),
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    '${a.name} (${a.lastCameraCount})',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFF1E293B),
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                  if (_isSelectingMonitoredArea)
                    Marker(
                      point: _selectionCenter,
                      width: 40,
                      height: 40,
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF0F766E),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2.5),
                          boxShadow: const [
                            BoxShadow(
                              color: Colors.black26,
                              blurRadius: 6,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.adjust_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                    ),
                  if (_highlightedCameraLocation != null)
                    Marker(
                      point: _highlightedCameraLocation!,
                      width: 90,
                      height: 70,
                      child: _buildHighlightedCameraMarker(),
                    ),
                ],
              ),
            ],
          ),

          Positioned.fill(
            child: IgnorePointer(
              child: Container(
                decoration: BoxDecoration(
                  color: _surface.withValues(alpha: 0.10),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      _surface.withValues(alpha: 0.02),
                      _surface.withValues(alpha: 0.18),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // 顶部搜索框 / 导航面板
          if (!_isSelectingMonitoredArea)
            SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _activeTab == _BottomTab.saved
                      ? _buildSavedPanel()
                      : (_activeTab == _BottomTab.recent
                            ? _buildRecentPanel()
                            : (_activeTab == _BottomTab.settings
                                  ? _buildSettingsPanel()
                                  : (_navMode
                                        ? _buildNavPanel()
                                        : _buildSearchBar()))),
                  if (!_navMode && _activeTab == _BottomTab.explore)
                    _buildMonitoredAreaAlertBanner(),
                ],
              ),
            ),

          // 加载指示器
          if (_loading)
            Center(
              child: _buildGlassPanel(
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 18,
                ),
                child: const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: _primary),
                    SizedBox(height: 10),
                    Text('正在加载摄像头数据...'),
                  ],
                ),
              ),
            ),

          // 错误提示
          if (_error != null)
            Center(
              child: _buildGlassPanel(
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      color: Color(0xFFBA1A1A),
                      size: 38,
                    ),
                    const SizedBox(height: 8),
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 10),
                    FilledButton(
                      onPressed: () => _loadCameras(),
                      style: FilledButton.styleFrom(backgroundColor: _primary),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),

          // 底部信息栏
          if (!_loading && _error == null)
            Positioned(
              bottom: navBarHeight + 8,
              left: 16,
              right: 84,
              child: _buildGlassPanel(
                borderRadius: BorderRadius.circular(14),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Text(
                  '摄像头 ${_visibleCameraCount()}/${_cameras.length} · 最后爬取 ${_formatCrawledDate(_updatedAt)}${_cruiseModeEnabled ? ' · 巡航中' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: _onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),

          // 导航进度指示器
          if (_isNavigating)
            Center(
              child: _buildGlassPanel(
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 18,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(color: _primary),
                    const SizedBox(height: 10),
                    Text(_planningStatus ?? '正在规划路线...'),
                  ],
                ),
              ),
            ),

          if (_apiService.isBeta)
            Positioned(
              right: 16,
              bottom: betaBottom,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.purple.withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 4,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: const Text(
                  '测试版',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                    letterSpacing: 1.2,
                  ),
                ),
              ),
            ),

          if (showAreaVisibilityButton)
            Positioned(
              right: 16,
              bottom: areaVisibilityBottom,
              child: FloatingActionButton.small(
                heroTag: 'area-visibility-btn',
                backgroundColor: _showMonitoredAreasOnMap
                    ? _primaryContainer
                    : Colors.white,
                foregroundColor: _showMonitoredAreasOnMap
                    ? _primary
                    : const Color(0xFF94A3B8),
                elevation: 2,
                tooltip:
                    _showMonitoredAreasOnMap ? '隐藏监控区域范围' : '显示监控区域范围',
                onPressed: _toggleMonitoredAreasOnMap,
                child: Icon(
                  _showMonitoredAreasOnMap
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_rounded,
                ),
              ),
            ),

          // 区域监控与变动提醒按钮
          if (!_isSelectingMonitoredArea)
            Positioned(
              right: 16,
              bottom: fenceBottom,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  FloatingActionButton.small(
                    heroTag: 'area-monitor-btn',
                    backgroundColor: _pendingAreaAlerts.isNotEmpty
                        ? const Color(0xFFEA580C)
                        : _primaryContainer,
                    foregroundColor: _pendingAreaAlerts.isNotEmpty
                        ? Colors.white
                        : _primary,
                    elevation: 2,
                    tooltip: '区域监控与变动提醒',
                    onPressed: () {
                      if (_unreadAreaChangeSummaries.isNotEmpty) {
                        _openAreaChangesSummary();
                      } else {
                        _openAreaManagement();
                      }
                    },
                    child: const Icon(Icons.fence_rounded),
                  ),
                  if (_pendingAreaAlerts.isNotEmpty)
                    Positioned(
                      top: -4,
                      right: -4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.red,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Colors.white, width: 1.5),
                        ),
                        child: Text(
                          '${_pendingAreaAlerts.fold<int>(0, (sum, s) => sum + s.totalChanges)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

          if (canShowCruiseButton)
            Positioned(
              right: 16,
              bottom: navBarHeight + 60,
              child: FloatingActionButton.small(
                heroTag: 'cruise-btn',
                backgroundColor: _cruiseModeEnabled
                    ? const Color(0xFF2E7D32)
                    : _primaryContainer,
                foregroundColor: _cruiseModeEnabled ? Colors.white : _primary,
                elevation: 2,
                onPressed: _toggleCruiseMode,
                child: Icon(
                  _cruiseModeEnabled
                      ? Icons.directions_car_filled_rounded
                      : Icons.directions_car_outlined,
                ),
              ),
            ),

          Positioned(
            right: 16,
            bottom: navBarHeight + 8,
            child: FloatingActionButton.small(
              heroTag: 'locate-btn',
              backgroundColor: _primaryContainer,
              foregroundColor: _primary,
              elevation: 2,
              onPressed: () async {
                await _locateUser(forceRefresh: true);
              },
              child: _isLocating
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.my_location_rounded),
            ),
          ),

          if (!_isSelectingMonitoredArea)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(top: false, child: _buildBottomNavigationBar()),
            ),

          if (_isSelectingMonitoredArea)
            _buildMonitoredAreaSelectionOverlay(),
        ],
      ),
    );
  }
}

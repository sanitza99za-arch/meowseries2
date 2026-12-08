// lib/video_player_screen.dart
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'app_theme.dart';
import 'fallback_media_kit_player.dart';
import 'models.dart';
import 'widgets/vip_packages_sheet.dart';
import 'widgets/video_locked_screen.dart';
import 'widgets/video_volume_indicator.dart';
import 'widgets/video_controls_overlay.dart';
import 'widgets/video_keyboard_handler.dart';
import 'widgets/video_loading_view.dart';
import 'vip_service.dart';
import 'watch_history_manager.dart';

class VideoPlayerScreen extends StatefulWidget {
  final String videoUrl;
  final Map<String, String>? headers;
  final String? movieTitle;
  final String? imageUrl;
  final VoidCallback? onNextPressed;
  final int? initialPositionMillis;
  final List<Station>? episodes;
  final int? currentEpisodeIndex;
  final String? seriesGroupName;
  final List<dynamic>? sequelItems;
  final List<dynamic>? recommendedItems;
  final AppThemeOption? theme;
  final bool isShortMode;
  final ValueChanged<bool>? onControlsVisibilityChanged;

  const VideoPlayerScreen({
    super.key,
    required this.videoUrl,
    this.headers,
    this.movieTitle,
    this.imageUrl,
    this.onNextPressed,
    this.initialPositionMillis,
    this.episodes,
    this.currentEpisodeIndex,
    this.seriesGroupName,
    this.sequelItems,
    this.recommendedItems,
    this.theme,
    this.isShortMode = false,
    this.onControlsVisibilityChanged,
  });

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen> {
  static const int _minMoveDeltaMillis = 30000;
  static const Duration _saveCooldown = Duration(seconds: 60);
  static const Duration _fallbackCheckDelay = Duration(seconds: 4);

  VideoPlayerController? _controller;
  final FallbackMediaKitPlayer _fallbackPlayer = FallbackMediaKitPlayer();
  Timer? _fallbackTimer;

  bool _useFallbackPlayer = false;
  bool _primaryListenerAttached = false;
  int _targetPositionMillis = 0;
  double _currentVolume = 1.0;

  bool _isInitialized = false;
  bool _showControls = true;
  bool _isSaving = false;
  bool _isRestoringPosition = true;
  bool _isFullScreen = false;
  BoxFit _currentFit = BoxFit.contain;
  String _fitModeName = 'Contain';
  bool _isAdjusting = false;
  double _adjustValue = 0.0;

  bool _isCheckingVip = true;
  bool _isUserVip = false;
  DateTime? _vipExpireDate;

  int? _lastSavedPositionMillis;
  DateTime? _lastSavedAt;

  final FocusNode _playerFocusNode = FocusNode();

  bool get _isPlaying {
    if (_useFallbackPlayer) return _fallbackPlayer.isPlaying;
    return _controller?.value.isPlaying ?? false;
  }

  Duration get _currentPosition {
    if (_useFallbackPlayer) return _fallbackPlayer.position;
    return _controller?.value.position ?? Duration.zero;
  }

  Duration get _totalDuration {
    if (_useFallbackPlayer) return _fallbackPlayer.duration;
    return _controller?.value.duration ?? Duration.zero;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.onControlsVisibilityChanged?.call(_showControls);
    });
    _checkVipAndInitialize();
  }

  void _setControlsVisible(bool visible) {
    setState(() {
      _showControls = visible;
    });
    widget.onControlsVisibilityChanged?.call(_showControls);
  }

  bool _shouldSkipSave(int positionMillis) {
    if (_isRestoringPosition) return true;
    if (positionMillis <= 1000) return true;

    final currentPosition = _currentPosition;
    final totalDuration = _totalDuration;
    if (totalDuration.inSeconds > 0 &&
        (totalDuration - currentPosition).inSeconds <= 3) {
      return true;
    }

    if (_lastSavedPositionMillis != null) {
      final int movedMillis =
          (positionMillis - _lastSavedPositionMillis!).abs();
      if (movedMillis < _minMoveDeltaMillis) {
        return true;
      }
    }

    if (_lastSavedAt != null) {
      final elapsed = DateTime.now().difference(_lastSavedAt!);
      if (elapsed < _saveCooldown) {
        return true;
      }
    }

    return false;
  }

  Future<void> _saveWatchHistory(
    int positionMillis, {
    bool trimAfterSave = false,
  }) async {
    if (_shouldSkipSave(positionMillis)) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null || _isSaving) return;

    _isSaving = true;
    try {
      final title = widget.movieTitle ?? 'meowseries';
      await WatchHistoryManager.addHistory(
        {
          'title': title,
          'image': widget.imageUrl ?? '',
          'imageUrl': widget.imageUrl ?? '',
          'videoUrl': widget.videoUrl,
          'type': 'station',
        },
        positionMillis: positionMillis,
        trimAfterSave: trimAfterSave,
      );
      _lastSavedPositionMillis = positionMillis;
      _lastSavedAt = DateTime.now();
    } catch (e) {
      debugPrint('🔥 FIRESTORE SAVE ERROR: $e');
    } finally {
      _isSaving = false;
    }
  }

  Future<void> _seekToPosition(Duration position) async {
    if (_useFallbackPlayer) {
      await _fallbackPlayer.seekTo(position);
      return;
    }
    if (_controller != null && _controller!.value.isInitialized) {
      await _controller!.seekTo(position);
    }
  }

  void _togglePlayPause() {
    if (!_isInitialized) return;
    final int currentPos = _currentPosition.inMilliseconds;

    if (_useFallbackPlayer) {
      final bool wasPlaying = _fallbackPlayer.isPlaying;
      _fallbackPlayer.togglePlayPause();
      if (wasPlaying) {
        _saveWatchHistory(currentPos);
      }
      return;
    }

    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final bool wasPlaying = c.value.isPlaying;

    setState(() {
      if (wasPlaying) {
        c.pause();
      } else {
        c.play();
      }
    });

    if (wasPlaying) {
      _saveWatchHistory(currentPos);
    }
  }

  Future<void> _checkVipAndInitialize() async {
    final VipStatusResult status = await VipService.getVipStatus();
    if (!mounted) return;

    setState(() {
      _isUserVip = status.isVip;
      _vipExpireDate = status.expireDate;
      _isCheckingVip = false;
    });

    if (!_isUserVip) return;

    if (!kIsWeb) {
      WakelockPlus.enable();
    }

    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeRight,
      DeviceOrientation.landscapeLeft,
    ]);

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    if (!_isInitialized) {
      await _initVideoPlayer();
    }
  }

  void _showVipModal() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => const VipPackagesSheet(),
    ).then((_) async {
      await _checkVipAndInitialize();
    });
  }

  void _cycleFitMode() {
    setState(() {
      if (_currentFit == BoxFit.contain) {
        _currentFit = BoxFit.cover;
        _fitModeName = 'Cover (ซูมเต็มจอ)';
      } else if (_currentFit == BoxFit.cover) {
        _currentFit = BoxFit.fill;
        _fitModeName = 'Fill (ยืดเต็มจอ)';
      } else if (_currentFit == BoxFit.fill) {
        _currentFit = BoxFit.fitWidth;
        _fitModeName = 'Fit Width (เต็มกว้าง)';
      } else if (_currentFit == BoxFit.fitWidth) {
        _currentFit = BoxFit.fitHeight;
        _fitModeName = 'Fit Height (เต็มสูง)';
      } else {
        _currentFit = BoxFit.contain;
        _fitModeName = 'Contain (ปกติ)';
      }
    });

    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'โหมดแสดงผล: $_fitModeName',
          style: const TextStyle(color: Colors.white54, fontSize: 12),
        ),
        backgroundColor: Colors.black.withValues(alpha: 0.15),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(40, 0, 40, 55),
        duration: const Duration(milliseconds: 800),
      ),
    );
  }

  void _toggleFullScreen() {
    setState(() {
      _isFullScreen = !_isFullScreen;
    });

    if (_isFullScreen) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeRight,
        DeviceOrientation.landscapeLeft,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
  }

  bool _hasPrimaryVideoSize() {
    final c = _controller;
    if (c == null || !c.value.isInitialized || c.value.hasError) {
      return false;
    }
    return c.value.size.width > 0 && c.value.size.height > 0;
  }

  void _scheduleFallbackCheck() {
    _fallbackTimer?.cancel();
    _fallbackTimer = Timer(_fallbackCheckDelay, () async {
      if (!mounted || _useFallbackPlayer) return;
      if (!_hasPrimaryVideoSize()) {
        await _switchToFallbackMediaKit();
      }
    });
  }

  Future<void> _switchToFallbackMediaKit() async {
    if (!mounted || _useFallbackPlayer) return;
    _fallbackTimer?.cancel();

    final resumeMillis = _currentPosition.inMilliseconds > 1000
        ? _currentPosition.inMilliseconds
        : _targetPositionMillis;

    final oldController = _controller;
    _controller = null;
    if (oldController != null && _primaryListenerAttached) {
      oldController.removeListener(_videoListener);
      _primaryListenerAttached = false;
    }

    setState(() {
      _useFallbackPlayer = true;
      _isInitialized = false;
    });

    await oldController?.dispose();

    try {
      await _fallbackPlayer.start(
        url: widget.videoUrl,
        headers: widget.headers,
        startPosition:
            resumeMillis > 1000 ? Duration(milliseconds: resumeMillis) : null,
        onStateChanged: () {
          if (mounted) setState(() {});
        },
      );

      if (!mounted) return;
      setState(() => _isInitialized = true);

      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted) {
          setState(() {
            _isRestoringPosition = false;
          });
        }
      });
    } catch (e) {
      debugPrint('🔥 FALLBACK MEDIA_KIT ERROR: $e');
      if (!mounted) return;
      setState(() => _isInitialized = true);
      _isRestoringPosition = false;
    }
  }

  Future<void> _initVideoPlayer() async {
    int targetPosition = widget.initialPositionMillis ?? 0;
    final user = FirebaseAuth.instance.currentUser;

    if (targetPosition <= 0 && user != null) {
      try {
        final String docId = widget.videoUrl.hashCode.abs().toString();
        final docSnapshot = await FirebaseFirestore.instance
            .collection('users')
            .doc(user.uid)
            .collection('watch_history')
            .doc(docId)
            .get();

        if (docSnapshot.exists) {
          final data = docSnapshot.data();
          final rawPos = data?['positionMillis'] ??
              data?['position'] ??
              data?['time'] ??
              data?['currentTime'] ??
              data?['durationMillis'];

          if (rawPos != null) {
            targetPosition = (rawPos is num)
                ? rawPos.toInt()
                : int.tryParse(rawPos.toString()) ?? 0;
          }
        }
      } catch (e) {
        debugPrint('🔥 FIRESTORE QUERY ERROR: $e');
      }
    }

    _targetPositionMillis = targetPosition;

    final controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.videoUrl),
      httpHeaders: widget.headers ?? {},
    );
    _controller = controller;

    try {
      await controller.initialize();

      if (targetPosition > 1000) {
        await controller.seekTo(Duration(milliseconds: targetPosition));
        _lastSavedPositionMillis = targetPosition;
      }

      if (!mounted || _useFallbackPlayer) return;
      setState(() => _isInitialized = true);

      await controller.play();
      controller.addListener(_videoListener);
      _primaryListenerAttached = true;

      if (!_hasPrimaryVideoSize()) {
        _scheduleFallbackCheck();
      }

      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted) {
          setState(() {
            _isRestoringPosition = false;
          });
        }
      });
    } catch (e) {
      debugPrint('🔥 VIDEO PLAYER INITIALIZE ERROR: $e');
      if (!mounted) return;
      await _switchToFallbackMediaKit();
    }
  }

  void _videoListener() {
    if (!mounted || _useFallbackPlayer) return;
    if (_hasPrimaryVideoSize()) {
      _fallbackTimer?.cancel();
    }
    setState(() {});
  }

  @override
  void dispose() {
    _fallbackTimer?.cancel();
    _playerFocusNode.dispose();
    if (!_isUserVip) {
      super.dispose();
      return;
    }

    if (!kIsWeb) {
      WakelockPlus.disable();
    }

    if (_isInitialized) {
      final currentPos = _currentPosition.inMilliseconds;
      _saveWatchHistory(currentPos, trimAfterSave: true);
    }

    final oldController = _controller;
    _controller = null;
    if (oldController != null && _primaryListenerAttached) {
      oldController.removeListener(_videoListener);
      _primaryListenerAttached = false;
    }

    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

    oldController?.dispose();
    _fallbackPlayer.dispose();
    super.dispose();
  }

  Future<void> _handleVerticalDragUpdate(
      DragUpdateDetails details, double screenWidth) async {
    if (widget.isShortMode) return;
    final double dx = details.localPosition.dx;
    final double delta = -details.delta.dy;

    if (dx >= screenWidth / 2) {
      setState(() {
        _isAdjusting = true;
      });

      double newVolume = (_currentVolume + (delta / 300)).clamp(0.0, 1.0);
      _currentVolume = newVolume;

      if (_useFallbackPlayer) {
        await _fallbackPlayer.setVolume(newVolume);
      } else {
        await _controller?.setVolume(newVolume);
      }

      if (mounted) {
        setState(() {
          _adjustValue = newVolume;
        });
      }
    }
  }

  void _handleVerticalDragEnd(DragEndDetails details) {
    if (widget.isShortMode) return;
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) {
        setState(() {
          _isAdjusting = false;
        });
      }
    });
  }

  Widget _buildVideoSurface() {
    if (_useFallbackPlayer) {
      return SizedBox.expand(
        child: _fallbackPlayer.buildView(fit: _currentFit),
      );
    }

    final c = _controller;
    if (c == null) {
      return const SizedBox.shrink();
    }

    return SizedBox.expand(
      child: FittedBox(
        fit: _currentFit,
        child: SizedBox(
          width: c.value.size.width > 0 ? c.value.size.width : 16,
          height: c.value.size.height > 0 ? c.value.size.height : 9,
          child: VideoPlayer(c),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final titleToShow = widget.movieTitle ?? 'meowseries';

    if (_isCheckingVip) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            onPressed: () => Navigator.pop(context),
          ),
        ),
        body: const Center(
          child: CircularProgressIndicator(color: Colors.amber),
        ),
      );
    }

    if (!_isUserVip) {
      return VideoLockedScreen(
        title: titleToShow,
        onBack: () => Navigator.pop(context),
        onUpgrade: _showVipModal,
      );
    }

    final double screenWidth = MediaQuery.of(context).size.width;

    return Scaffold(
      backgroundColor: Colors.black,
      body: VideoKeyboardHandler(
        focusNode: _playerFocusNode,
        onSelectOrPlayPause: () {
          _setControlsVisible(!_showControls);
          _togglePlayPause();
        },
        onArrowLeft: () {
          if (_isInitialized) {
            _seekToPosition(_currentPosition - const Duration(seconds: 10));
          }
        },
        onArrowRight: () {
          if (_isInitialized) {
            _seekToPosition(_currentPosition + const Duration(seconds: 10));
          }
        },
        child: Center(
          child: _isInitialized
              ? GestureDetector(
                  onTap: () => _setControlsVisible(!_showControls),
                  onVerticalDragUpdate: widget.isShortMode
                      ? null
                      : (details) =>
                          _handleVerticalDragUpdate(details, screenWidth),
                  onVerticalDragEnd:
                      widget.isShortMode ? null : _handleVerticalDragEnd,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      _buildVideoSurface(),
                      if (!widget.isShortMode && _isAdjusting)
                        VideoVolumeIndicator(
                          title: 'ระดับเสียง',
                          value: _adjustValue,
                        ),
                      if (_showControls)
                        VideoControlsOverlay(
                          title: titleToShow,
                          isPlaying: _isPlaying,
                          position: _currentPosition,
                          duration: _totalDuration,
                          onBackPressed: () => Navigator.pop(context),
                          onPlayPauseToggle: _togglePlayPause,
                          onRewind10: () => _seekToPosition(
                              _currentPosition - const Duration(seconds: 10)),
                          onForward10: () => _seekToPosition(
                              _currentPosition + const Duration(seconds: 10)),
                          onNextPressed: widget.onNextPressed,
                          onSeekChanged: (v) => _seekToPosition(
                              Duration(milliseconds: v.toInt())),
                          onCycleFitMode: _cycleFitMode,
                          onToggleFullScreen: _toggleFullScreen,
                          isFullScreen: _isFullScreen,
                        ),
                    ],
                  ),
                )
              : VideoLoadingView(movieTitle: widget.movieTitle),
        ),
      ),
    );
  }
}
